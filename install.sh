#!/bin/sh
# rtr-subs: unofficial add-on for Podkop 0.7.24 on OpenWrt
#   1. auto-installs Podkop 0.7.24 directly from GitHub releases if missing;
#   2. adds subscription support (URL, HWID, update interval) in the Podkop UI;
#   3. installs the podkop-engine sing-box core (REALITY compatible with modern Xray servers).
#
# Usage:
#   sh install.sh               interactive menu (or default install/update if non-interactive)
#   sh install.sh --clean       clean reinstall: full removal + fresh install (asks about keeping config)
#   sh install.sh --purge       full removal of Podkop + add-on (asks about keeping config)
#   sh install.sh --keep-config with --clean or --purge: keep /etc/config/podkop and filled fields
#   sh install.sh --purge-config with --clean or --purge: delete /etc/config/podkop too
#   sh install.sh --no-core     add-on only (keep the current sing-box)
#   sh install.sh --core-only   core only
#   sh install.sh --uninstall   restore the files from the oldest (original) backup
#   sh install.sh -y | --yes    non-interactive mode (accept defaults)
#
# Variables: PE_VERSION (core version), PE_FLAVOR (podkop-engine | podkop-engine-full),
#            PE_ALLOW_UNVERIFIED=1 (default: 0; install a core whose SHA256 is unknown, after checking it yourself)
#
# resolve_real_ip_for_routing is ON by default in this add-on (the router resolves the domains itself); set the option
# to 0 in a section to turn it off there.

set -eu

ADDON_VERSION="1.5.0"
RAW_BASE="${RTR_SUBS_RAW:-https://raw.githubusercontent.com/FoolTrigger/sub-podkop/main}"
PODKOP_REPO="itdoginfo/podkop"
PODKOP_TAG="${PODKOP_TAG:-0.7.24}"
PE_VERSION="${PE_VERSION:-1.13.21-r15}"
PE_FLAVOR="${PE_FLAVOR:-podkop-engine}"
PE_REPO="podkop-net/podkop-engine"
PE_ALLOW_UNVERIFIED="${PE_ALLOW_UNVERIFIED:-0}"
ROOT="${ROOT:-}"

BIN="$ROOT/usr/bin/podkop"
LIB="$ROOT/usr/lib/podkop"
VIEW="$ROOT/www/luci-static/resources/view/podkop"
I18N="$ROOT/usr/lib/lua/luci/i18n"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="$ROOT/root/rtr-subs-backup-$STAMP"
CFG_BACKUP="$ROOT/root/podkop-config-backup-$STAMP"
WORK="${TMPDIR:-/tmp}/rtr-subs.$$"


say() { printf '%s\n' "$*"; }
warn() { printf '! %s\n' "$*" >&2; }
die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

FETCH_ERR=""
_run_fetch() {
    _rf_proxy="$1"
    _rf_out="$2"
    shift 2
    _rf_err="$WORK/fetch.err"
    rm -f "$_rf_out" "$_rf_err"
    if [ -n "$_rf_proxy" ]; then
        http_proxy="$_rf_proxy" https_proxy="$_rf_proxy" "$@" 2> "$_rf_err"
    else
        "$@" 2> "$_rf_err"
    fi
    _rf_rc=$?
    if [ "$_rf_rc" -eq 0 ] && [ -s "$_rf_out" ]; then
        rm -f "$_rf_err"
        return 0
    fi
    if [ -s "$_rf_err" ]; then
        FETCH_ERR="$(tail -n 2 "$_rf_err" | tr '\r\n' '  ' | sed 's/[[:space:]]\{1,\}/ /g; s/^ //; s/ $//')"
    fi
    rm -f "$_rf_out" "$_rf_err"
    return 1
}

fetch_file() {
    _ff_url="$1"
    _ff_out="$2"
    FETCH_ERR=""

    if command -v curl > /dev/null 2>&1; then
        _run_fetch "" "$_ff_out" curl -fsSL --connect-timeout 15 --max-time 120 -o "$_ff_out" "$_ff_url" && return 0
        _run_fetch "" "$_ff_out" curl -4 -fsSL --connect-timeout 15 --max-time 120 -o "$_ff_out" "$_ff_url" && return 0
    fi
    if command -v wget > /dev/null 2>&1; then
        _run_fetch "" "$_ff_out" wget -O "$_ff_out" "$_ff_url" && return 0
    fi
    if (ss -lnt 2> /dev/null || netstat -lnt 2> /dev/null) | grep -q '127\.0\.0\.1:4534'; then
        if command -v curl > /dev/null 2>&1; then
            _run_fetch "" "$_ff_out" curl -x http://127.0.0.1:4534 -fsSL --connect-timeout 15 --max-time 120 -o "$_ff_out" "$_ff_url" && return 0
        fi
        if command -v wget > /dev/null 2>&1; then
            _run_fetch "http://127.0.0.1:4534" "$_ff_out" wget -O "$_ff_out" "$_ff_url" && return 0
        fi
    fi
    return 1
}

DO_ADDON=1
DO_CORE=1
DO_UNINSTALL=0
DO_CLEAN=0
DO_PURGE=0
KEEP_CONFIG=""
NON_INTERACTIVE=0
HAS_MODE_ARG=0

for arg in "$@"; do
    case "$arg" in
    --no-core)
        DO_CORE=0
        HAS_MODE_ARG=1
        ;;
    --core-only)
        DO_ADDON=0
        HAS_MODE_ARG=1
        ;;
    --uninstall)
        DO_UNINSTALL=1
        HAS_MODE_ARG=1
        ;;
    --clean)
        DO_CLEAN=1
        HAS_MODE_ARG=1
        ;;
    --purge)
        DO_PURGE=1
        HAS_MODE_ARG=1
        ;;
    --keep-config) KEEP_CONFIG=1 ;;
    --purge-config) KEEP_CONFIG=0 ;;
    -y | --yes) NON_INTERACTIVE=1 ;;
    -h | --help) sed -n '2,20p' "$0"; exit 0 ;;
    *) die "неизвестный параметр: $arg" ;;
    esac
done

mkdir -p "$WORK"

[ "$(id -u)" = "0" ] || die "нужны права root"
command -v curl > /dev/null 2>&1 || command -v wget > /dev/null 2>&1 || die "не найден ни curl, ни wget"

# Reads a line from /dev/tty (works even with "wget -O - ... | sh") or stdin
prompt_read() {
    local var_name="$1"
    local prompt_text="$2"
    local val=""

    printf '%s' "$prompt_text"
    if [ -t 0 ]; then
        IFS= read -r val || true
    elif [ -r /dev/tty ]; then
        IFS= read -r val < /dev/tty || true
    fi
    eval "$var_name=\"\$val\""
}

can_prompt() {
    [ "$NON_INTERACTIVE" -eq 0 ] && { [ -t 0 ] || [ -r /dev/tty ]; }
}

ask_keep_config() {
    local default_ans="$1"
    local reply

    [ -n "$KEEP_CONFIG" ] && return 0

    if ! can_prompt; then
        if [ "$default_ans" = "y" ]; then KEEP_CONFIG=1; else KEEP_CONFIG=0; fi
        return 0
    fi

    if [ "$default_ans" = "y" ]; then
        prompt_read reply "Сохранить пользовательские настройки и все заполненные поля (/etc/config/podkop)? [Y/n]: "
        case "$reply" in
        [nN] | [nN][oO] | [нН] | [нН][еЕ][тТ]) KEEP_CONFIG=0 ;;
        *) KEEP_CONFIG=1 ;;
        esac
    else
        prompt_read reply "Сохранить пользовательские настройки (/etc/config/podkop) на случай повторной установки? [y/N]: "
        case "$reply" in
        [yY] | [yY][eE][sS] | [дД] | [дД][аА]) KEEP_CONFIG=1 ;;
        *) KEEP_CONFIG=0 ;;
        esac
    fi
}

# Interactive startup menu when launched without mode flags
if [ "$HAS_MODE_ARG" -eq 0 ] && can_prompt; then
    say "============================================================"
    say "  rtr-subs $ADDON_VERSION — установщик для Podkop $PODKOP_TAG"
    say "============================================================"
    say "  1) Установить / обновить дополнение и ядро (настройки сохраняются)"
    say "  2) Чистая установка (полное удаление Podkop и установка с нуля)"
    say "  3) Полное удаление Podkop и дополнения с роутера"
    say "  4) Откатить только дополнение (оставить базовый Podkop $PODKOP_TAG)"
    say "  0) Выход"
    say ""
    prompt_read choice "Выберите действие [1]: "
    case "${choice:-1}" in
    1) ;;
    2) DO_CLEAN=1 ;;
    3) DO_PURGE=1 ;;
    4) DO_UNINSTALL=1 ;;
    0 | q | Q)
        say "Отменено."
        exit 0
        ;;
    *) die "неверный выбор: $choice" ;;
    esac
fi

if [ "$DO_UNINSTALL" = "1" ]; then
    last=""
    for d in $(ls -d "$ROOT"/root/rtr-subs-backup-* 2> /dev/null | sort); do
        if [ -f "$d/podkop" ]; then
            last="$d"
            break
        fi
    done
    [ -n "$last" ] || die "резервная копия не найдена в /root"
    say "Восстанавливаю файлы из $last"
    [ -f "$last/podkop" ] && cp "$last/podkop" "$BIN" && chmod 755 "$BIN"
    [ -f "$last/constants.sh" ] && cp "$last/constants.sh" "$LIB/constants.sh"
    [ -f "$last/main.js" ] && cp "$last/main.js" "$VIEW/main.js"
    [ -f "$last/section.js" ] && cp "$last/section.js" "$VIEW/section.js"
    [ -f "$last/podkop.ru.lmo" ] && cp "$last/podkop.ru.lmo" "$I18N/podkop.ru.lmo"

    rm -f "$LIB/subscription.sh"
    rm -rf "$ROOT/etc/podkop/subscriptions"

    if [ -f "$ROOT/etc/crontabs/root" ]; then
        sed -i '/\/usr\/bin\/podkop subscription_update/d' "$ROOT/etc/crontabs/root" 2> /dev/null || true
        [ -x "$ROOT/etc/init.d/cron" ] && "$ROOT/etc/init.d/cron" restart > /dev/null 2>&1 || true
    fi

    if [ -f "$ROOT/etc/config/podkop" ] && grep -q "proxy_config_type[[:space:]]*'subscription'" "$ROOT/etc/config/podkop" 2> /dev/null; then
        warn "В /etc/config/podkop остались секции с proxy_config_type 'subscription'. Переключите их на 'urltest' или 'url', иначе базовый Podkop 0.7.24 не запустится."
    fi

    rm -rf "$last"
    rm -f "$ROOT"/tmp/luci-indexcache* 2> /dev/null || true
    rm -rf "$ROOT"/tmp/luci-modulecache 2> /dev/null || true
    [ -x "$ROOT/etc/init.d/podkop" ] && "$ROOT/etc/init.d/podkop" restart || true
    say "Готово."
    exit 0
fi

save_user_config() {
    [ "$KEEP_CONFIG" = "1" ] || return 0
    if [ ! -f "$ROOT/etc/config/podkop" ] && [ ! -d "$ROOT/etc/podkop/subscriptions" ]; then
        warn "Пользовательский конфиг /etc/config/podkop не найден — нечего сохранять"
        return 0
    fi
    mkdir -p "$CFG_BACKUP"
    if [ -f "$ROOT/etc/config/podkop" ]; then
        cp -p "$ROOT/etc/config/podkop" "$CFG_BACKUP/podkop.uci"
        say "Настройки сохранены в $CFG_BACKUP/podkop.uci"
    fi
    if [ -d "$ROOT/etc/podkop/subscriptions" ]; then
        cp -r "$ROOT/etc/podkop/subscriptions" "$CFG_BACKUP/subscriptions"
        say "Кэш подписок сохранён в $CFG_BACKUP/subscriptions"
    fi
}

restore_user_config() {
    [ "$KEEP_CONFIG" = "1" ] || return 0
    [ -d "$CFG_BACKUP" ] || return 0
    if [ -f "$CFG_BACKUP/podkop.uci" ]; then
        mkdir -p "$ROOT/etc/config"
        cp -p "$CFG_BACKUP/podkop.uci" "$ROOT/etc/config/podkop"
        rm -f "$ROOT/etc/config/podkop-opkg" "$ROOT/etc/config/podkop.apk-new"
        say "Восстановлены настройки пользователя (/etc/config/podkop)"
    fi
    if [ -d "$CFG_BACKUP/subscriptions" ]; then
        mkdir -p "$ROOT/etc/podkop"
        rm -rf "$ROOT/etc/podkop/subscriptions"
        cp -r "$CFG_BACKUP/subscriptions" "$ROOT/etc/podkop/subscriptions"
        chmod 700 "$ROOT/etc/podkop/subscriptions" 2> /dev/null || true
        say "Восстановлен кэш подписок (/etc/podkop/subscriptions)"
    fi
    rm -rf "$CFG_BACKUP"
}

purge_podkop_all() {
    say "Выполняю полное удаление Podkop, ядра и остаточных файлов..."

    if [ -x "$ROOT/etc/init.d/podkop" ]; then
        "$ROOT/etc/init.d/podkop" stop > /dev/null 2>&1 || true
        "$ROOT/etc/init.d/podkop" disable > /dev/null 2>&1 || true
    fi
    if [ -x "$ROOT/etc/init.d/podkop-engine" ]; then
        "$ROOT/etc/init.d/podkop-engine" stop > /dev/null 2>&1 || true
        "$ROOT/etc/init.d/podkop-engine" disable > /dev/null 2>&1 || true
    fi
    if [ -x "$ROOT/etc/init.d/sing-box" ]; then
        "$ROOT/etc/init.d/sing-box" stop > /dev/null 2>&1 || true
        "$ROOT/etc/init.d/sing-box" disable > /dev/null 2>&1 || true
    fi

    if [ -f "$ROOT/var/run/podkop_list_update.pid" ]; then
        kill "$(cat "$ROOT/var/run/podkop_list_update.pid" 2> /dev/null || true)" 2> /dev/null || true
        rm -f "$ROOT/var/run/podkop_list_update.pid"
    fi
    if command -v killall > /dev/null 2>&1; then
        killall sing-box 2> /dev/null || true
    fi

    if [ -z "$ROOT" ] && command -v nft > /dev/null 2>&1; then
        nft delete table inet PodkopTable > /dev/null 2>&1 || true
    fi
    if [ -z "$ROOT" ] && command -v ip > /dev/null 2>&1; then
        while ip rule list 2> /dev/null | grep -q "podkop"; do
            ip rule del lookup podkop > /dev/null 2>&1 || break
        done
        ip route flush table podkop > /dev/null 2>&1 || true
    fi

    if [ -f "$ROOT/etc/crontabs/root" ]; then
        sed -i '/\/usr\/bin\/podkop list_update/d; /\/usr\/bin\/podkop subscription_update/d' "$ROOT/etc/crontabs/root" 2> /dev/null || true
        [ -x "$ROOT/etc/init.d/cron" ] && "$ROOT/etc/init.d/cron" restart > /dev/null 2>&1 || true
    fi

    if command -v apk > /dev/null 2>&1; then
        for pkg in luci-i18n-podkop-ru luci-app-podkop podkop podkop-engine-full podkop-engine sing-box sing-box-tiny; do
            apk info -e "$pkg" > /dev/null 2>&1 && apk del "$pkg" > /dev/null 2>&1 || true
        done
    elif command -v opkg > /dev/null 2>&1; then
        for pkg in luci-i18n-podkop-ru luci-app-podkop podkop podkop-engine-full podkop-engine sing-box sing-box-tiny; do
            opkg list-installed 2> /dev/null | grep -q "^${pkg} " && opkg remove --force-depends "$pkg" > /dev/null 2>&1 || true
        done
    fi

    rm -f "$BIN" "$ROOT/etc/init.d/podkop" "$ROOT/etc/init.d/podkop-engine" "$ROOT/etc/init.d/sing-box" "$ROOT/usr/bin/sing-box"
    rm -f "$I18N/podkop.ru.lmo" "$ROOT/usr/share/rpcd/acl.d/luci-app-podkop.json"
    rm -rf "$LIB" "$VIEW" "$ROOT/tmp/sing-box" "$ROOT/tmp/podkop"* "$ROOT/var/lock/podkop"*
    rm -rf "$ROOT"/root/rtr-subs-backup-*
    rm -f "$ROOT"/tmp/luci-indexcache* 2> /dev/null || true
    rm -rf "$ROOT"/tmp/luci-modulecache 2> /dev/null || true

    if [ "$KEEP_CONFIG" = "0" ]; then
        rm -f "$ROOT/etc/config/podkop" "$ROOT/etc/config/podkop-opkg" "$ROOT/etc/config/podkop.apk-new"
        rm -f "$ROOT/etc/config/sing-box" "$ROOT/etc/config/sing-box-opkg" "$ROOT/etc/config/sing-box.apk-new"
        rm -rf "$ROOT/etc/podkop"
        say "Конфигурация и кэш подписок удалены."
    else
        rm -f "$ROOT/etc/config/podkop-opkg" "$ROOT/etc/config/podkop.apk-new"
    fi

    say "Полное удаление завершено."
}

detect_arch() {
    arch=""
    if [ -f "$ROOT/etc/openwrt_release" ]; then
        arch="$(sed -n "s/^DISTRIB_ARCH=['\"]*\([^'\"]*\)['\"]*/\1/p" "$ROOT/etc/openwrt_release" | head -n 1)"
    fi
    if [ -z "$arch" ] && [ -f "$ROOT/etc/os-release" ]; then
        arch="$(sed -n 's/^OPENWRT_ARCH=["'\'']*\([^"'\'']*\)["'\'']*/\1/p' "$ROOT/etc/os-release" | head -n 1)"
    fi
    if [ -z "$arch" ] && command -v opkg > /dev/null 2>&1; then
        arch="$(opkg print-architecture 2> /dev/null | awk '$1=="arch" && $2!="all" && $2!="noarch" {print $3, $2}' | sort -n | tail -n 1 | cut -d' ' -f2)"
    fi
    if [ -z "$arch" ] && command -v apk > /dev/null 2>&1; then
        arch="$(apk --print-arch 2> /dev/null)"
    fi
    printf '%s' "$arch"
}

prepare_podkop_base() {
    PK_WORK="$WORK/pk_pkgs"
    [ -d "$PK_WORK" ] && [ -s "$PK_WORK/.ready" ] && return 0
    mkdir -p "$PK_WORK"

    # В репозитории itdoginfo/podkop тег называется "0.7.24" (без "v")
    TAG_CLEAN="${PODKOP_TAG#v}"
    BASE_DL="https://github.com/$PODKOP_REPO/releases/download/$TAG_CLEAN"

    if command -v apk > /dev/null 2>&1; then
        PKG_EXT="apk"
        say "Обновляю списки пакетов (apk update)..."
        apk update || warn "apk update завершился с предупреждением"
        PKGS="
podkop-${TAG_CLEAN}-r1.apk
luci-app-podkop-${TAG_CLEAN}-r1.apk
luci-i18n-podkop-ru-${TAG_CLEAN}.apk
"
    elif command -v opkg > /dev/null 2>&1; then
        PKG_EXT="ipk"
        say "Обновляю списки пакетов (opkg update)..."
        opkg update || warn "opkg update завершился с предупреждением"
        PKGS="
podkop-v${TAG_CLEAN}-r1-all.ipk
luci-app-podkop-v${TAG_CLEAN}-r1-all.ipk
luci-i18n-podkop-ru-${TAG_CLEAN}.ipk
"
    else
        die "не найден ни opkg, ни apk"
    fi

    for fname in $PKGS; do
        url="$BASE_DL/$fname"
        say "Скачиваю $fname..."
        fetch_file "$url" "$PK_WORK/$fname" || die "не удалось скачать $url${FETCH_ERR:+ ($FETCH_ERR)}"
        [ -s "$PK_WORK/$fname" ] || die "скачанный файл $fname пуст"
    done
    : > "$PK_WORK/.ready"
}

install_podkop_base() {
    say "Устанавливаю базовый Podkop ($PODKOP_TAG)..."
    prepare_podkop_base
    TAG_CLEAN="${PODKOP_TAG#v}"

    say "Устанавливаю пакеты Podkop $TAG_CLEAN..."
    if [ "$PKG_EXT" = "apk" ]; then
        if apk list --installed 2> /dev/null | grep -q '^dnsmasq-[0-9]'; then
            say "Заменяю стандартный dnsmasq на dnsmasq-full..."
            mkdir -p "$PK_WORK/dnsmasq"
            if apk fetch --recursive -o "$PK_WORK/dnsmasq" dnsmasq-full; then
                apk del dnsmasq || die "не удалось удалить dnsmasq"
                apk add --allow-untrusted "$PK_WORK/dnsmasq"/*.apk || die "не удалось установить dnsmasq-full"
            else
                die "не удалось скачать dnsmasq-full"
            fi
        fi
        apk add --allow-untrusted \
            "$PK_WORK/podkop-${TAG_CLEAN}-r1.apk" \
            "$PK_WORK/luci-app-podkop-${TAG_CLEAN}-r1.apk" \
            "$PK_WORK/luci-i18n-podkop-ru-${TAG_CLEAN}.apk" \
            || die "ошибка установки пакетов Podkop через apk"
    else
        # В OpenWrt 23.05/24.10 с opkg пакет dnsmasq нужно заменить на dnsmasq-full, если этого требует podkop
        if opkg list-installed | grep -q '^dnsmasq '; then
            say "Заменяю стандартный dnsmasq на dnsmasq-full..."
            mkdir -p "$PK_WORK/dnsmasq"
            opkg install dnsmasq-full --download-only --cache "$PK_WORK/dnsmasq" \
                || die "не удалось скачать dnsmasq-full"
            opkg remove dnsmasq || die "не удалось удалить dnsmasq"
            opkg install dnsmasq-full --cache "$PK_WORK/dnsmasq" \
                || die "не удалось установить dnsmasq-full"
        fi
        opkg install \
            "$PK_WORK/podkop-v${TAG_CLEAN}-r1-all.ipk" \
            "$PK_WORK/luci-app-podkop-v${TAG_CLEAN}-r1-all.ipk" \
            "$PK_WORK/luci-i18n-podkop-ru-${TAG_CLEAN}.ipk" \
            || die "ошибка установки пакетов Podkop через opkg"
    fi
}

get_payload() {
    PAYLOAD="$WORK/payload"
    [ -s "$PAYLOAD/.ready" ] && return 0
    mkdir -p "$PAYLOAD"
    if [ -f "$0" ] && grep -q '^#PAYLOAD#$' "$0" 2> /dev/null; then
        sed '1,/^#PAYLOAD#$/d' "$0" | base64 -d | tar xzf - -C "$PAYLOAD" || die "не удалось распаковать встроенные файлы"
        : > "$PAYLOAD/.ready"
        return
    fi
    case "$RAW_BASE" in *OWNER/REPO*) die "RTR_SUBS_RAW не задан" ;; esac
    for f in podkop subscription.sh main.js section.js podkop.ru.lmo; do
        fetch_file "$RAW_BASE/files/$f" "$PAYLOAD/$f" || die "не удалось скачать $f из $RAW_BASE/files/$f${FETCH_ERR:+ ($FETCH_ERR)}"
        [ -s "$PAYLOAD/$f" ] || die "скачанный файл $f пуст"
    done
    : > "$PAYLOAD/.ready"
}

install_addon() {
    if [ ! -f "$LIB/constants.sh" ]; then
        warn "Podkop не найден на устройстве. Запускаю установку $PODKOP_TAG..."
        install_podkop_base
    fi

    version="$(sed -n 's/^PODKOP_VERSION="\(.*\)"/\1/p' "$LIB/constants.sh" 2> /dev/null || true)"
    case "$version" in
    v0.7.24* | 0.7.24*) ;;
    *)
        warn "Обнаружен Podkop '$version', но требуется 0.7.24. Устанавливаю $PODKOP_TAG..."
        install_podkop_base
        version="$(sed -n 's/^PODKOP_VERSION="\(.*\)"/\1/p' "$LIB/constants.sh" 2> /dev/null || true)"
        case "$version" in
        v0.7.24* | 0.7.24*) ;;
        *) die "после установки версия Podkop '$version' всё ещё не совпадает с 0.7.24" ;;
        esac
        ;;
    esac

    get_payload

    if grep -q 'subscription.sh' "$BIN" 2> /dev/null; then
        say "Дополнение уже установлено, обновляю файлы"
    else
        mkdir -p "$BACKUP"
        for f in "$BIN" "$LIB/constants.sh" "$VIEW/main.js" "$VIEW/section.js" "$I18N/podkop.ru.lmo"; do
            [ -f "$f" ] && cp "$f" "$BACKUP/"
        done
        say "Резервная копия: $BACKUP"
    fi

    cp "$PAYLOAD/podkop" "$BIN" && chmod 755 "$BIN"
    cp "$PAYLOAD/subscription.sh" "$LIB/subscription.sh" && chmod 644 "$LIB/subscription.sh"

    if ! grep -q SUBSCRIPTION_CACHE_DIR "$LIB/constants.sh"; then
        cat >> "$LIB/constants.sh" << 'EOT'

## Subscriptions
SUBSCRIPTION_CACHE_DIR="/etc/podkop/subscriptions"
SUBSCRIPTION_DEFAULT_USER_AGENT="v2rayN/7.0"
SUBSCRIPTION_FETCH_TIMEOUT=20
EOT
    fi

    luci_version="$(sed -n 's/^var PODKOP_LUCI_APP_VERSION = "\(.*\)";/\1/p' "$VIEW/main.js" 2> /dev/null || true)"
    cp "$PAYLOAD/main.js" "$VIEW/main.js" && chmod 644 "$VIEW/main.js"
    cp "$PAYLOAD/section.js" "$VIEW/section.js" && chmod 644 "$VIEW/section.js"
    ver_esc="$(printf '%s' "${luci_version:-$version}" | sed 's/[\/&]/\\&/g')"
    sed -i "s/__COMPILED_VERSION_VARIABLE__/$ver_esc/g" "$VIEW/main.js"

    if [ -f "$I18N/podkop.ru.lmo" ] || [ -d "$I18N" ]; then
        mkdir -p "$I18N"
        cp "$PAYLOAD/podkop.ru.lmo" "$I18N/podkop.ru.lmo"
    fi

    rm -f "$ROOT"/tmp/luci-indexcache* 2> /dev/null || true
    rm -rf "$ROOT"/tmp/luci-modulecache 2> /dev/null || true
    say "Дополнение подписок установлено"
}

# SHA-256 of every package of the pinned core release (podkop-engine v1.13.21-r15).
# Taken from the release page; five entries were also verified by downloading and hashing the files.
core_known_sha256() {
    case "$1" in
    SHA256SUMS) printf %s "cc08d5283c21d5ec03464f09116389490d45d88a6ee883fc35cc1863c282e8a8" ;;
    podkop-engine-full_1.13.21-r15_openwrt_aarch64_cortex-a53.apk) printf %s "dd83faa935dcd66c3061c46d97ae73f275369e381549731090e3983d0e6ad5e5" ;;
    podkop-engine-full_1.13.21-r15_openwrt_aarch64_cortex-a53.ipk) printf %s "bb43035df06313ae001c04125ca16d2e074bbcde50a7735e8ca165a3e00c62f1" ;;
    podkop-engine-full_1.13.21-r15_openwrt_aarch64_cortex-a72.apk) printf %s "93ea6b28e87e7797d2c9048e752e65b93eaed150943b0f985d16fd22b2b4140b" ;;
    podkop-engine-full_1.13.21-r15_openwrt_aarch64_cortex-a72.ipk) printf %s "17cdcc05886bf26bcc0afa1bb8786647947e411342976c98f67fe37723650d58" ;;
    podkop-engine-full_1.13.21-r15_openwrt_aarch64_cortex-a76.apk) printf %s "c39050b5e9e59f814873aeb6a666751c6c88ef70306786ede20463dc7ee8c22d" ;;
    podkop-engine-full_1.13.21-r15_openwrt_aarch64_cortex-a76.ipk) printf %s "deb13392729aa68fa012732bad9d30584f11d3a06c4e0007160c71b3a6a12c3d" ;;
    podkop-engine-full_1.13.21-r15_openwrt_aarch64_generic.apk) printf %s "dbcf5e014f87aa5c262d414f676a0afdc258c9aa1e44f7419cbcf6f56ca3f653" ;;
    podkop-engine-full_1.13.21-r15_openwrt_aarch64_generic.ipk) printf %s "18547b6aa34f34466d6a699399603240aa3ca98202cd3b40f64e4a1520acfac5" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_arm1176jzf-s_vfp.apk) printf %s "27035d6037242da837de455af1856aa3659b67e68fd8742ae6c0d726b920e9cb" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_arm1176jzf-s_vfp.ipk) printf %s "608e700c8f3c865ec39d22f8e3c56e65002d2a7eaa3767637621e026a08cc4d9" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_arm926ej-s.apk) printf %s "9f83b7ce90e86cdb628693d957dca4927e2a279a56c6ba7241415dea4bc5d771" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_arm926ej-s.ipk) printf %s "bb05e0090dae36b2b89e05da5c3e4bcc688bee5bf1ba35a79ecde36dd656e5cb" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a15_neon-vfpv4.apk) printf %s "16754a71d16fb05783eedd51b5b9f61a2f39561ce596915b2c3a080e9e166e74" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a15_neon-vfpv4.ipk) printf %s "52304e7b0168ac32d3435efbc7f11f86454e03f3d3682643afdb4c182d8bf561" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a5_vfpv4.apk) printf %s "570acb5ef022f9464418cd5b11d8ce6cddcaedd1294d6777eafe0e4f8c1f024e" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a5_vfpv4.ipk) printf %s "9ff649ef21b961157239a3011d1afb013dbef8a49e712b36fe1f1edd1906dd32" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a7.apk) printf %s "fee804f9cbbe3104d86aaeff9291e1e895129ed9707a1e051d1c0ea0add59ef6" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a7.ipk) printf %s "a7b5ba3ec34588bc69c2f00fc389f0cce24ff580e25b7ceb935e2e257b327043" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a7_neon-vfpv4.apk) printf %s "d41b7db3979a7330bf332faefee92fa695df06759d58cb3cc099b718590e9579" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a7_neon-vfpv4.ipk) printf %s "83e0d622b8bef9cd655643732843581257968ccf59a34accfc8f219d64536fb7" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a7_vfpv4.apk) printf %s "5b42e9a4b6e2bd43d28c94f52474128f3f6f1626b04685d26cc4a6f1550973c9" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a7_vfpv4.ipk) printf %s "c5fd76fe55c0652a33ccb4e77bba333b4030672e4c690f13480fa837bcd0b297" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a8_vfpv3.apk) printf %s "e5a68f22a666cae3f1d1fa5168bb025b5205b6cf31fa05b3ce0a03ab66fd195a" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a8_vfpv3.ipk) printf %s "1c09f14230b8c0d808b2143a72551638f946515a8c3328ca957ee392ae0a7af9" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a9.apk) printf %s "1dc03c43d582636646e0b70c839bb7087eb01e5ce58229eb64df268b05391a3d" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a9.ipk) printf %s "7d0f67710c05067bb91be06a4ec137d5014dba4cb8f83e5cfb8490e9a8fab07f" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a9_neon.apk) printf %s "371486df1fbdc0299c9e758f4bef2885a8299a9624996785b93e4f0d7c59aab9" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a9_neon.ipk) printf %s "3ed9a578197cec66a63892eb0d4da1fb28002876606852fc869d9ebeac8cce92" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a9_vfpv3-d16.apk) printf %s "8d322552385549b8400ba4fac51d88c71702ce1463a3ce3ac7f0470f106c89cd" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_cortex-a9_vfpv3-d16.ipk) printf %s "c7631d961a19097777d74b26f297990f3cb64905745bc4c0417fb1c36bfc530a" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_fa526.apk) printf %s "f90acf2e98d562c95372ccbb7354f2b179f4f1ee8c981e75ca020c43f61deab1" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_fa526.ipk) printf %s "5a4bb43d556d6cd68512010325ebbccf41114ce735da36e82c7ca2c2eed92e77" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_xscale.apk) printf %s "61d9855d0dec8119fbdfc9796119fa0a24c900d4110683457c4439088b811cc0" ;;
    podkop-engine-full_1.13.21-r15_openwrt_arm_xscale.ipk) printf %s "8d5809b1d80ffcc09e3735a0ceddd7f599e608e0f9d8ecefe276ad3681e3c6b3" ;;
    podkop-engine-full_1.13.21-r15_openwrt_i386_pentium-mmx.apk) printf %s "86c4b04a7e3cb108ba1cdc301d6b68b9d103e2e81ecdc1f5110ac3295a5be63a" ;;
    podkop-engine-full_1.13.21-r15_openwrt_i386_pentium-mmx.ipk) printf %s "c5047ab6e100f1493ad24fc3a8b07673b8cb2f2a10ba4ce0b05826af44f6b770" ;;
    podkop-engine-full_1.13.21-r15_openwrt_i386_pentium4.apk) printf %s "debe280c17fa24794351d6e1e576ae3e420dab6bc9a4bdd735fcfc898b909f19" ;;
    podkop-engine-full_1.13.21-r15_openwrt_i386_pentium4.ipk) printf %s "f2a5e9c4f1a878f7c98e9a82799e0a0d2fe8209fa37cb78dde829286aa4dc1f9" ;;
    podkop-engine-full_1.13.21-r15_openwrt_loongarch64_generic.apk) printf %s "67fd97f38bde6fc315c976315b563be0b5da33db740448cec14dd5e41b46852a" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mips64_mips64r2.apk) printf %s "a14e2e52846dcc1009a90ec26c803be1d25e1870f841cd1bec761ed19f3a9ce5" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mips64_mips64r2.ipk) printf %s "48923b86d397b9d0cc1cfe3bb238556f8305879db43eb5717d1079653e15f8b7" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mips64_octeonplus.apk) printf %s "1ad75e9d626dbc0217b85fe89b99d861bcc3c75666bfe61649b217221f1fefae" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mips64_octeonplus.ipk) printf %s "10b29f559b133cad8599b27ba06a663729e9b01b2f070a8164e1c238b6873f73" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mips64el_mips64r2.apk) printf %s "6abf257e008545101d2c6747deba859a4958a3ad5ef96c1a8a9122d4574e7ebe" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mips64el_mips64r2.ipk) printf %s "a5a355b20227ca4371284b8d05accb14a6b11ec32c1c00c40c999b05973277dc" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mips_24kc.apk) printf %s "068d05dcd88fb54c304d33438c7f413a826041add2e60674b321df274b41cc93" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mips_24kc.ipk) printf %s "ce29b1760b48f08dc5e80cdf643f231bf0ff448fb69391ea4dcf1e6ad944136a" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mips_4kec.ipk) printf %s "7b2c9ecc1a13c623578ad662d43660b28070a64734ea1ef6799d59c4400de865" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mips_mips32.apk) printf %s "4da34f322211d81ee33083f9d3547ca7d2dd3fc7695ae4b5e1c776069a7611d7" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mips_mips32.ipk) printf %s "531b23f2fa85c1a7cfd5fd4811a6ffd9794e2218b4bb6e638370040f46f901ce" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mipsel_24kc.apk) printf %s "c430d7e3c614efb7780f2e44242c9ee6be8708eaf67272029df4fdcd7a1f89dc" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mipsel_24kc.ipk) printf %s "ed8bebe54316da8558aef317cc401558d47277e829fe2f4340bac7ef3c0b49c4" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mipsel_24kc_24kf.apk) printf %s "5af866a7fbfc9b5d2ac3844425c8a333b0b4cb96ac85c12d89b4287ae61f2439" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mipsel_24kc_24kf.ipk) printf %s "d872c3ed080627fb83551fd42bb34d86e9cf15f73b6a57aed38344ad57deae15" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mipsel_74kc.apk) printf %s "cfa6e5b12bd6b545c8be93b5899faf31392dd09f9141a6fcdcc80fa26cc29539" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mipsel_74kc.ipk) printf %s "2db0a5accc0e9fa0c206cfb165929716924e8c5cac9a87e3ca98198ad5febf25" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mipsel_mips32.apk) printf %s "37fa5674d9b191c55446dc2c9d6aaa832e94f490d4fb1ccc585cc00a23c4502b" ;;
    podkop-engine-full_1.13.21-r15_openwrt_mipsel_mips32.ipk) printf %s "00771d87103ee48d82affe3110343e5522a89f0f92e055c2aaf86a11c155e973" ;;
    podkop-engine-full_1.13.21-r15_openwrt_riscv64_generic.apk) printf %s "d734c646bd38d9e41e5a8fc8fec4c367ed57bc66220bf78a0332fe8ec4c15665" ;;
    podkop-engine-full_1.13.21-r15_openwrt_riscv64_riscv64.ipk) printf %s "68434fbb991893120311e79f72b2f60bed13c779174f92933e87a03a326b36b4" ;;
    podkop-engine-full_1.13.21-r15_openwrt_x86_64.apk) printf %s "411d8b36767c4f4945979d9baf306ba800fc226241a7cba9f544a68b6efac846" ;;
    podkop-engine-full_1.13.21-r15_openwrt_x86_64.ipk) printf %s "590fab386545f19d322c855d8ca03fd36946f6108e6be1c7e3b38cb3ea3b2900" ;;
    podkop-engine_1.13.21-r15_openwrt_aarch64_cortex-a53.apk) printf %s "03af1f6e0a661b7b09e2df087d655ae3a2091d98b66f48d72acf3f02c1508f1c" ;;
    podkop-engine_1.13.21-r15_openwrt_aarch64_cortex-a53.ipk) printf %s "c93ceb551f92e16a30e401c8d0211d5cf56e1561262e567f09964984b5625229" ;;
    podkop-engine_1.13.21-r15_openwrt_aarch64_cortex-a72.apk) printf %s "ce1fc156b61a267ad073e5bad567d52eaadd8e1032ccf54de541da9b7237ccbc" ;;
    podkop-engine_1.13.21-r15_openwrt_aarch64_cortex-a72.ipk) printf %s "2a9938cee3ff9846dd21356e6e5da7866a071311cc00a25f991ff15463643e0a" ;;
    podkop-engine_1.13.21-r15_openwrt_aarch64_cortex-a76.apk) printf %s "209404fe5f2c780f4d137fe38b6cc94b45b380feabdb366bd1ac209cf5d98da6" ;;
    podkop-engine_1.13.21-r15_openwrt_aarch64_cortex-a76.ipk) printf %s "83bb394fd3fbc3b7717ac98e1cc73dc77371e9a9dfa5c99a953bc4585b89905e" ;;
    podkop-engine_1.13.21-r15_openwrt_aarch64_generic.apk) printf %s "883f9ad260527779d799fb8fa8e57b5b27f9ab74eadbc8cc32979bc239ba4a12" ;;
    podkop-engine_1.13.21-r15_openwrt_aarch64_generic.ipk) printf %s "fb49638c1c7da487c619f0155d784ff86845c21ee6607e9ee0b4f4f9ee76133e" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_arm1176jzf-s_vfp.apk) printf %s "293c93853f79673265bf6dc7f93d18f04ac99fc34df02cad9109f5f81e0af871" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_arm1176jzf-s_vfp.ipk) printf %s "8246bb4c3a59b9590c5b6a26cbf164ee3b3fa29aaf9ad24afcbfc2105d1c7e18" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_arm926ej-s.apk) printf %s "3ff0516b179e1d45d2fcf7021f546e1d1fcd810ec028fb48554703aa7f0616b8" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_arm926ej-s.ipk) printf %s "87b8e456352a1be69deaa963a8daf5e7a6e75d70e06f67f2767ab5c0911c8d13" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a15_neon-vfpv4.apk) printf %s "f3f182d7f9a46ffeee40b842bfb9cfc62ec5dc4903a69cf80f41f2c67b79146c" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a15_neon-vfpv4.ipk) printf %s "a217f2f4d6155a226ca26602ed6382200c153ade89239b0983759cdb73876d7b" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a5_vfpv4.apk) printf %s "d2ca7bf781e8adb1c9335e11fef472ececa99a61be632cb06c58604b0102fcdf" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a5_vfpv4.ipk) printf %s "775098574703608ae5836af8b333baddb8c29f46bce13ba5895455c72df12197" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a7.apk) printf %s "2e5a7888973b0a96ffc366c13ba01cf761b158194a59ac1a3774ec118e90a5e7" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a7.ipk) printf %s "e115dc81249311ca3a45cb610aea5be4941d855959b04be18242f103b5d671a7" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a7_neon-vfpv4.apk) printf %s "dd23a8ecd6e675cf7a52fad3d1c110cd2e6a91b12060ae683f4c28b42415b7c7" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a7_neon-vfpv4.ipk) printf %s "5d41fcdce93b8cb58ee18a68030f1149bf1131ce13d2ea14e16dc802c9a83f94" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a7_vfpv4.apk) printf %s "5e3272f542fe293c8216ad92071f389af88a4b672eaded2f2dd0ae319c234f03" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a7_vfpv4.ipk) printf %s "56eb5c343476c018c1bc18a55ff1d96d39ec0cd4935a9626102f982744aac15a" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a8_vfpv3.apk) printf %s "5f0686b3a80a5a228dc6ca661a24bc277e5fa111e38d167676f9558cd3e8336d" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a8_vfpv3.ipk) printf %s "ef5b872ed0b43876052a83115b69c88d573168196a754e458667559558326634" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a9.apk) printf %s "983673f7ed82173e3534283708169fcf60fb3d6cb9a254756cb2e7653b33e0d0" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a9.ipk) printf %s "162bf2a884f8a0cee411757c058d06409b8381c96a477ea30c7abe5ecbf55579" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a9_neon.apk) printf %s "84bba6c33c180f602eb4a9a3cbc8bc8ef862a44fb0b10bf674ee08f1af4c3f8f" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a9_neon.ipk) printf %s "4a1fc1d18e19fe91170909cba0ebd1758f88a471e835606ea485eb14390e2889" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a9_vfpv3-d16.apk) printf %s "bdbfb3045d63ea2fbb3224d34f27452acc39e4460f1c6196a3503c28a795d001" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_cortex-a9_vfpv3-d16.ipk) printf %s "ebf5dbfa23198cf2ac1bd86034b7786f3d9c68bf603a2358597c7ae64075daad" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_fa526.apk) printf %s "eb44e47c78ddd84ac7fb8b933bb6c6d54d20a0b79da0d56040fd1292234b081b" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_fa526.ipk) printf %s "489f7457c8b2426ef35722e85d75056bc4a1b766aff77008b949056017160c1b" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_xscale.apk) printf %s "4428badb6a49911038f6d82f910d366c2473a8fa8cc30272cc6b5a9be230eb95" ;;
    podkop-engine_1.13.21-r15_openwrt_arm_xscale.ipk) printf %s "254cf704e391b8343f4a2484150c6fde99e41722aca37d196da626cd70829519" ;;
    podkop-engine_1.13.21-r15_openwrt_i386_pentium-mmx.apk) printf %s "af86377a699fd3cdf444e948081e7cbe07687712cd6739b7cf902105d1c02df9" ;;
    podkop-engine_1.13.21-r15_openwrt_i386_pentium-mmx.ipk) printf %s "df0faf3e76ce27ec28497f8f853e0af10b6f8d4e9a02805984d774f48ef4be3c" ;;
    podkop-engine_1.13.21-r15_openwrt_i386_pentium4.apk) printf %s "af777f53a41195d895dc008665fc837ac5d2be135efaa569c665c52c05ed9191" ;;
    podkop-engine_1.13.21-r15_openwrt_i386_pentium4.ipk) printf %s "1a1b05816096364fbaf8d3e63309b9252a62e2b8833c7f9837eb7c6b247aed82" ;;
    podkop-engine_1.13.21-r15_openwrt_loongarch64_generic.apk) printf %s "647be7244e80f8866b4f32a91ef44a1dfa09a924d6ce2857a46b2f7bc590786d" ;;
    podkop-engine_1.13.21-r15_openwrt_mips64_mips64r2.apk) printf %s "ce695b8c39815f0b0ce507dbc67284862aae6149e89731e26f62d78b4bef1320" ;;
    podkop-engine_1.13.21-r15_openwrt_mips64_mips64r2.ipk) printf %s "5ec6797b451ef39ba0c94a61cd5ce995cca87693056bd5d39d89d153b6b38cc4" ;;
    podkop-engine_1.13.21-r15_openwrt_mips64_octeonplus.apk) printf %s "abbe05a69c21db0202d064a573b39efab1ae6891d1e4c11db75e193397148e85" ;;
    podkop-engine_1.13.21-r15_openwrt_mips64_octeonplus.ipk) printf %s "bbccdb65617b221fb36337382d2889e9fc1dfa83f18e722ce85631f921616ec0" ;;
    podkop-engine_1.13.21-r15_openwrt_mips64el_mips64r2.apk) printf %s "48d4ac54f572e662c12293ec53e00d009ac1e5e0d38d59c4a2f973724a3b5a2f" ;;
    podkop-engine_1.13.21-r15_openwrt_mips64el_mips64r2.ipk) printf %s "db227c5f18c686470bdb91315fcc2c2cc7911832ede8c1065e130786b69db9ea" ;;
    podkop-engine_1.13.21-r15_openwrt_mips_24kc.apk) printf %s "fe0975cce8bf60734de48696176704289946dceb48438f111c541661c3d8a97c" ;;
    podkop-engine_1.13.21-r15_openwrt_mips_24kc.ipk) printf %s "dee277568e1211cbcea3a6d17e062a2362ae794318d1ceedfcd1c271051fe9d0" ;;
    podkop-engine_1.13.21-r15_openwrt_mips_4kec.ipk) printf %s "aae357c172f3ba7b98a6073fbca3ff23a54055ec8936c53cc6ef1e8e78bb2653" ;;
    podkop-engine_1.13.21-r15_openwrt_mips_mips32.apk) printf %s "69f039c5bcc2609cef48b6f65f70f6e86af8a380d4baa0d0cefc34d334697f5d" ;;
    podkop-engine_1.13.21-r15_openwrt_mips_mips32.ipk) printf %s "e3d944653c2b699d6c9c050931cf34e7d6dce438d78e8fcad4e918268cd1c225" ;;
    podkop-engine_1.13.21-r15_openwrt_mipsel_24kc.apk) printf %s "5b43f5e10cb8df6fd1f5f0a059087bdf38cadcb755229b50b2632dc8ab11bfa4" ;;
    podkop-engine_1.13.21-r15_openwrt_mipsel_24kc.ipk) printf %s "04d35416764a7f93e4cb169d8797c9a6de0c898facfd6945182e7f142d154437" ;;
    podkop-engine_1.13.21-r15_openwrt_mipsel_24kc_24kf.apk) printf %s "b1491463ea7988a5e77ce55b899aab57a2a50d47a5533f437d902e3ccdc59cd8" ;;
    podkop-engine_1.13.21-r15_openwrt_mipsel_24kc_24kf.ipk) printf %s "1bdccab9c179d8e983e4d972467fc6e420b8521c21391ade00ed5fb1dbc1d841" ;;
    podkop-engine_1.13.21-r15_openwrt_mipsel_74kc.apk) printf %s "7151843fec18a71d35f1f9bc432faa1fbfee51180bec1d317eee96089c2b66f5" ;;
    podkop-engine_1.13.21-r15_openwrt_mipsel_74kc.ipk) printf %s "cf928e625487051486d714af8bed483da0512a8df92adb809b43b30efa7b280d" ;;
    podkop-engine_1.13.21-r15_openwrt_mipsel_mips32.apk) printf %s "e437ff5c3f86ee15f59706ae3710bd97468e32aad00708b547b4d7629ba48f77" ;;
    podkop-engine_1.13.21-r15_openwrt_mipsel_mips32.ipk) printf %s "7ec73b04d1fb7dd5dfb84c4bccf110190c469c7a755be4228dbcdd6a6221a69e" ;;
    podkop-engine_1.13.21-r15_openwrt_riscv64_generic.apk) printf %s "451a7162774ff3752089c1a4eff344f5c197dc042225d64d4b530b541792ad3f" ;;
    podkop-engine_1.13.21-r15_openwrt_riscv64_riscv64.ipk) printf %s "8c39bb539fc0b45a098f7e5d41df80ea4368c40c4dd14d97cade3eb690179df5" ;;
    podkop-engine_1.13.21-r15_openwrt_x86_64.apk) printf %s "3c914473664e3b49385a1dfece2d296087b549695654f1daeed6b3c8d1f244c2" ;;
    podkop-engine_1.13.21-r15_openwrt_x86_64.ipk) printf %s "ffa23dfc2f6e6b27eb70ec9ad3a6ee77796a90e9c40da4881219df93cb2a1ea0" ;;
    esac
}

expected_sha256() {
    known="$(core_known_sha256 "$1")"
    if [ -n "$known" ]; then
        printf '%s' "$known"
        return
    fi
    # a version other than the pinned one: ask the release metadata
    fetch_file "https://api.github.com/repos/$PE_REPO/releases/tags/v$PE_VERSION" "$WORK/release.json" || return 0
    if command -v jq > /dev/null 2>&1; then
        jq -r --arg n "$1" '.assets[]? | select(.name == $n) | .digest // empty' "$WORK/release.json" 2> /dev/null | sed 's/^sha256://'
    elif command -v jsonfilter > /dev/null 2>&1; then
        jsonfilter -i "$WORK/release.json" -e "@.assets[@.name='$1'].digest" 2> /dev/null | sed 's/^sha256://'
    fi
}

core_installed() {
    if command -v opkg > /dev/null 2>&1 && opkg list-installed 2> /dev/null | grep -q '^podkop-engine'; then
        return 0
    fi
    if command -v apk > /dev/null 2>&1 && apk info -e podkop-engine > /dev/null 2>&1; then
        return 0
    fi
    return 1
}

CORE_FILE=""
CORE_EXT=""
CORE_ARCH=""

prepare_core() {
    [ -n "$CORE_FILE" ] && [ -s "$WORK/$CORE_FILE" ] && return 0

    if command -v apk > /dev/null 2>&1; then
        CORE_EXT="apk"
    elif command -v opkg > /dev/null 2>&1; then
        CORE_EXT="ipk"
    else
        die "не найден ни opkg, ни apk"
    fi

    CORE_ARCH="$(detect_arch)"
    [ -n "$CORE_ARCH" ] || die "не удалось определить архитектуру устройства"
    CORE_FILE="${PE_FLAVOR}_${PE_VERSION}_openwrt_${CORE_ARCH}.${CORE_EXT}"
    url="https://github.com/$PE_REPO/releases/download/v$PE_VERSION/$CORE_FILE"

    say "Архитектура: $CORE_ARCH. Скачиваю $CORE_FILE"
    if ! fetch_file "$url" "$WORK/$CORE_FILE"; then
        if [ "$CORE_EXT" = "apk" ]; then
            SHORT_ARCH="$(apk --print-arch 2> /dev/null || true)"
            if [ -n "$SHORT_ARCH" ] && [ "$SHORT_ARCH" != "$CORE_ARCH" ]; then
                warn "пакет для $CORE_ARCH не найден, пробую $SHORT_ARCH"
                CORE_ARCH="$SHORT_ARCH"
                CORE_FILE="${PE_FLAVOR}_${PE_VERSION}_openwrt_${CORE_ARCH}.${CORE_EXT}"
                url="https://github.com/$PE_REPO/releases/download/v$PE_VERSION/$CORE_FILE"
                fetch_file "$url" "$WORK/$CORE_FILE" || die "не удалось скачать $url${FETCH_ERR:+ ($FETCH_ERR)}"
            else
                die "не удалось скачать $url${FETCH_ERR:+ ($FETCH_ERR)}"
            fi
        else
            die "не удалось скачать $url${FETCH_ERR:+ ($FETCH_ERR)}"
        fi
    fi

    want="$(expected_sha256 "$CORE_FILE")"
    have="$(sha256sum "$WORK/$CORE_FILE" | cut -d' ' -f1)"
    if [ -n "$want" ]; then
        [ "$want" = "$have" ] || die "контрольная сумма не совпала: ожидалась $want, получена $have"
        say "Контрольная сумма совпала: $have"
    elif [ "$PE_ALLOW_UNVERIFIED" = "1" ]; then
        warn "контрольная сумма в базе не найдена ($have), продолжаю установку"
    else
        die "контрольная сумма $CORE_FILE неизвестна ($have). Запустите с PE_ALLOW_UNVERIFIED=1"
    fi
}

install_core() {
    if core_installed; then
        say "Ядро podkop-engine уже установлено: $(sing-box version 2> /dev/null | head -n 1)"
        return
    fi

    prepare_core

    mkdir -p "$BACKUP"
    [ -f "$ROOT/usr/bin/sing-box" ] && cp "$ROOT/usr/bin/sing-box" "$BACKUP/sing-box.orig"

    if [ "$CORE_EXT" = "ipk" ]; then
        opkg update > /dev/null 2>&1 || true
    fi

    [ -x "$ROOT/etc/init.d/podkop" ] && "$ROOT/etc/init.d/podkop" stop || true

    if [ "$CORE_EXT" = "ipk" ]; then
        opkg remove --force-depends sing-box sing-box-tiny > /dev/null 2>&1 || true
        opkg install "$WORK/$CORE_FILE" || die "установка ядра ($CORE_FILE) через opkg не удалась"
    else
        APK_SYS_ARCH="$(apk --print-arch 2> /dev/null || true)"
        if [ -n "$APK_SYS_ARCH" ] && [ "$APK_SYS_ARCH" != "$CORE_ARCH" ]; then
            mkdir -p "$ROOT/etc/apk"
            if [ ! -f "$ROOT/etc/apk/arch" ]; then
                printf '%s\n' "$APK_SYS_ARCH" > "$ROOT/etc/apk/arch"
            fi
            if ! grep -qx "$CORE_ARCH" "$ROOT/etc/apk/arch" 2> /dev/null; then
                printf '%s\n' "$CORE_ARCH" >> "$ROOT/etc/apk/arch"
            fi
        fi

        apk del sing-box sing-box-tiny > /dev/null 2>&1 || true
        apk add --allow-untrusted --force-overwrite "$WORK/$CORE_FILE" 2> /dev/null \
            || apk add --allow-untrusted --force-overwrite --arch "$CORE_ARCH" "$WORK/$CORE_FILE" 2> /dev/null \
            || apk add --allow-untrusted "$WORK/$CORE_FILE" \
            || die "установка ядра ($CORE_FILE) через apk не удалась"
    fi

    say "Ядро установлено: $(sing-box version 2> /dev/null | head -n 1)"
}

if [ "$DO_PURGE" = "1" ]; then
    ask_keep_config "n"
    purge_podkop_all
    say ""
    say "Готово: Podkop и дополнение rtr-subs полностью удалены."
    exit 0
fi

if [ "$DO_CLEAN" = "1" ]; then
    ask_keep_config "y"
    # Download all required files BEFORE backing up or removing the current installation
    prepare_podkop_base
    get_payload
    [ "$DO_CORE" = "1" ] && prepare_core
    save_user_config
    purge_podkop_all
    install_podkop_base
    install_addon
    [ "$DO_CORE" = "1" ] && install_core
    restore_user_config
else
    [ "$DO_ADDON" = "1" ] && install_addon
    [ "$DO_CORE" = "1" ] && install_core
fi

if [ -x "$ROOT/etc/init.d/podkop" ]; then
    "$ROOT/etc/init.d/podkop" enable > /dev/null 2>&1 || true
    say "Перезапускаю Podkop"
    "$ROOT/etc/init.d/podkop" restart || warn "не удалось перезапустить Podkop"
fi

say ""
say "Готово (rtr-subs $ADDON_VERSION)."
exit 0
