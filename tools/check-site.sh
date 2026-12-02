#!/bin/sh
# check-site.sh: open one URL through every node of a section and compare the answers,
# or check real exit IPs and GeoIP countries against the node names.
#
# Use it to find out on which nodes a service (for example Gemini) is available, or whether a node's
# exit country actually matches the flag/country in its name. It pins each node in the section's selector
# through the Clash API, requests the URL through the local mixed inbound (127.0.0.1:4534 or the
# section's mixed proxy) and prints the results. The previous selection is restored at the end (also on Ctrl+C).
#
# Run it ON THE ROUTER. Requirements: curl, jq, and a local mixed inbound ("download_lists_via_proxy"
# enabled in Settings with the section chosen, OR "mixed_proxy_enabled" on the section).
#
# Usage: sh check-site.sh [options]
#   -s SECTION   section name (default: main)
#   -u URL       page to open (default: https://gemini.google.com/app); "none" skips the page check
#   -g           GeoIP mode: check real exit IP, country, city/ISP and compare with the node name
#   -r NODE_TAG  reference node known to work, e.g. main-12-out; the others are compared with it
#   -n "TAGS"    only these nodes, space separated (default: every node of <section>-urltest-out)
#   -l FILE      links cache to show node names (default: /etc/podkop/subscriptions/<section>.links if present)
#   -a API       Clash API base URL (default: auto-detected from podkop/lan/127.0.0.1:9090)
#   -S SECRET    Clash API Bearer secret (default: auto-read from podkop.settings.yacd_secret_key)
#   -p PROXY     local mixed proxy (default: auto-detected 127.0.0.1:4534 or section mixed_proxy_port)
#   -t SECONDS   timeout per node (default: 15)
#   -c COOKIE    Cookie header value to send (for example a consent cookie copied from your browser)
#   -i IP_URL    also ask this URL for the exit IP of every node; it must answer with the bare address, for
#                example https://api.ipify.org (a third-party service: it sees the exit IPs of your nodes)
#   -k N         with -i: ask N times per node, each on a new connection (default: 1). Shows whether a node
#                always leaves from one IP or rotates; the last lines list the IPs shared by several nodes
#   -h           this help
#
# Examples:
#   sh check-site.sh -s main -u none -g
#   sh check-site.sh -s main -u none -i https://api.ipify.org -k 3
#
# How to read the result: the page can answer differently in a blocked region (another final URL, another
# title). Calibrate with -r on a node where the service works in your browser; "DIFFERENT" nodes then
# behave unlike the reference. Query strings are ignored in the comparison. The tool reports facts only: the
# browser remains the final judge. Pinning nodes briefly changes the exit of ALL routed traffic.

set -u
set -f

SECTION="main"
URL="https://gemini.google.com/app"
API=""
SECRET=""
SECRET_SET=0
PROXY=""
TIMEOUT=15
REF=""
NODES=""
LINKS=""
COOKIE=""
IPURL=""
REPEAT=1
GEO=0

while getopts "s:u:a:S:p:t:r:n:l:c:i:k:gh" opt; do
    case "$opt" in
    s) SECTION="$OPTARG" ;;
    u) URL="$OPTARG" ;;
    a) API="$OPTARG" ;;
    S)
        SECRET="$OPTARG"
        SECRET_SET=1
        ;;
    p) PROXY="$OPTARG" ;;
    t) TIMEOUT="$OPTARG" ;;
    r) REF="$OPTARG" ;;
    n) NODES="$OPTARG" ;;
    l) LINKS="$OPTARG" ;;
    c) COOKIE="$OPTARG" ;;
    i) IPURL="$OPTARG" ;;
    k) REPEAT="$OPTARG" ;;
    g) GEO=1 ;;
    h)
        sed -n '2,39p' "$0"
        exit 0
        ;;
    *) exit 2 ;;
    esac
done

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

command -v curl > /dev/null 2>&1 || die "curl is required"
command -v jq > /dev/null 2>&1 || die "jq is required"
case "$REPEAT" in '' | *[!0-9]* | 0) die "-k needs a positive number" ;; esac
[ "$URL" != "none" ] || [ -n "$IPURL" ] || [ "$GEO" -eq 1 ] || die "nothing to do: -u none needs -g or -i"

if [ -z "$LINKS" ] && [ -r "/etc/podkop/subscriptions/${SECTION}.links" ]; then
    LINKS="/etc/podkop/subscriptions/${SECTION}.links"
fi

if [ "$SECRET_SET" -eq 0 ] && command -v uci > /dev/null 2>&1; then
    yacd_enabled="$(uci -q get podkop.settings.enable_yacd 2> /dev/null || true)"
    if [ "$yacd_enabled" = "1" ]; then
        SECRET="$(uci -q get podkop.settings.yacd_secret_key 2> /dev/null || true)"
    fi
fi

listen_addr=""
if command -v uci > /dev/null 2>&1; then
    listen_addr="$(uci -q get podkop.settings.service_listen_address 2> /dev/null || true)"
    if [ -z "$listen_addr" ] && command -v ubus > /dev/null 2>&1; then
        listen_addr="$(ubus call network.interface.lan status 2> /dev/null | jq -r '.["ipv4-address"][0].address // empty' 2> /dev/null || true)"
    fi
    if [ -z "$listen_addr" ]; then
        listen_addr="$(uci -q get network.lan.ipaddr 2> /dev/null | head -n 1 || true)"
        listen_addr="${listen_addr%%/*}"
    fi
fi

if [ -z "$PROXY" ]; then
    if command -v uci > /dev/null 2>&1; then
        sec_mixed="$(uci -q get "podkop.${SECTION}.mixed_proxy_enabled" 2> /dev/null || true)"
        sec_mport="$(uci -q get "podkop.${SECTION}.mixed_proxy_port" 2> /dev/null || true)"
        if [ "$sec_mixed" = "1" ] && [ -n "$sec_mport" ]; then
            PROXY="http://${listen_addr:-127.0.0.1}:$sec_mport"
        fi
    fi
    [ -n "$PROXY" ] || PROXY="http://127.0.0.1:4534"
fi

if [ -z "$API" ]; then
    for cand in "$listen_addr" "127.0.0.1" "192.168.1.1"; do
        [ -n "$cand" ] || continue
        if [ -n "$SECRET" ]; then
            curl -fs -m 3 -H "Authorization: Bearer $SECRET" "http://$cand:9090/version" > /dev/null 2>&1 && { API="http://$cand:9090"; break; }
        else
            curl -fs -m 3 "http://$cand:9090/version" > /dev/null 2>&1 && { API="http://$cand:9090"; break; }
        fi
    done
    [ -n "$API" ] || API="http://${listen_addr:-127.0.0.1}:9090"
fi

SELECTOR="${SECTION}-out"
GROUP="${SECTION}-urltest-out"
BODY="${TMPDIR:-/tmp}/check-site.$$.html"
IPLIST="${TMPDIR:-/tmp}/check-site.$$.ips"
: > "$IPLIST"

api_get() {
    if [ -n "$SECRET" ]; then
        curl -fs -m 10 -H "Authorization: Bearer $SECRET" "$API$1"
    else
        curl -fs -m 10 "$API$1"
    fi
}

api_select() {
    local payload
    payload="$(jq -nc --arg name "$1" '{name: $name}')"
    if [ -n "$SECRET" ]; then
        curl -fs -m 10 -X PUT "$API/proxies/$SELECTOR" \
            -H 'Content-Type: application/json' \
            -H "Authorization: Bearer $SECRET" \
            -d "$payload" > /dev/null
    else
        curl -fs -m 10 -X PUT "$API/proxies/$SELECTOR" \
            -H 'Content-Type: application/json' \
            -d "$payload" > /dev/null
    fi
}

api_get /version > /dev/null 2>&1 || die "Clash API is not reachable or unauthorized at $API (use -a / -S)"

ORIGINAL="$(api_get "/proxies/$SELECTOR" | jq -r '.now // empty')"
[ -n "$ORIGINAL" ] || die "selector $SELECTOR not found: check the section name (-s)"

if [ -z "$NODES" ]; then
    NODES="$(api_get "/proxies/$GROUP" | jq -r '.all[]?')"
    [ -n "$NODES" ] || die "group $GROUP has no nodes: check the section name (-s)"
fi

restore() {
    api_select "$ORIGINAL" > /dev/null 2>&1 || true
    rm -f "$BODY" "$IPLIST"
}
trap restore EXIT
trap 'exit 130' INT TERM

decode_name() {
    escaped="$(printf '%s' "$1" | awk '
        BEGIN { hex = "0123456789abcdef" }
        {
            s = $0; n = length(s); out = ""
            for (i = 1; i <= n; i++) {
                c = substr(s, i, 1)
                if (c == "%" && i + 2 <= n) {
                    hi = index(hex, tolower(substr(s, i + 1, 1))) - 1
                    lo = index(hex, tolower(substr(s, i + 2, 1))) - 1
                    if (hi >= 0 && lo >= 0) {
                        out = out sprintf("\\0%03o", hi * 16 + lo)
                        i += 2
                        continue
                    }
                }
                if (c == "\\") c = "\\\\"
                out = out c
            }
            print out
        }')"
    printf '%b' "$escaped"
}

node_name() {
    [ -n "$LINKS" ] && [ -r "$LINKS" ] || return 0
    n="${1#"$SECTION"-}"
    n="${n%-out}"
    case "$n" in '' | *[!0-9]*) return 0 ;; esac
    line="$(sed -n "${n}p" "$LINKS")"
    case "$line" in
    *'#'*) decode_name "${line#*#}" ;;
    *) return 0 ;;
    esac
}

expected_country() {
    printf '%s\n' "$1" | awk '
    BEGIN {
        for (b = 1; b <= 255; b++) ord[sprintf("%c", b)] = b
        az = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
    }
    function flag_cc(s,    n, i, b1, b2, b3, b4, c2) {
        n = length(s)
        for (i = 1; i + 7 <= n; i++) {
            b1 = ord[substr(s, i, 1)]; b2 = ord[substr(s, i+1, 1)]; b3 = ord[substr(s, i+2, 1)]; b4 = ord[substr(s, i+3, 1)]
            if (b1 == 240 && b2 == 159 && b3 == 135 && b4 >= 166 && b4 <= 191) {
                if (ord[substr(s, i+4, 1)] == 240 && ord[substr(s, i+5, 1)] == 159 && ord[substr(s, i+6, 1)] == 135) {
                    c2 = ord[substr(s, i+7, 1)]
                    if (c2 >= 166 && c2 <= 191) {
                        return substr(az, b4 - 165, 1) substr(az, c2 - 165, 1)
                    }
                }
            }
        }
        return ""
    }
    function has_token(up, tok) {
        return ((" " up " ") ~ ("[^A-Z0-9]" tok "[^A-Z0-9]"))
    }
    {
        cc = flag_cc($0); if (cc != "") { print cc; exit }
        low = tolower($0)
        if ($0 ~ /Германия|ФРГ|Франкфурт|Берлин|Мюнхен/ || low ~ /germany|frankfurt|berlin|munich/) { print "DE"; exit }
        if ($0 ~ /Нидерланды|Голландия|Амстердам/ || low ~ /netherlands|holland|amsterdam/) { print "NL"; exit }
        if ($0 ~ /Россия|Москва|Санкт-Петербург|РФ/ || low ~ /russia|moscow|petersburg/) { print "RU"; exit }
        if ($0 ~ /США|Америка/ || low ~ /united states|america|new york|los angeles|miami|dallas|chicago/) { print "US"; exit }
        if ($0 ~ /Великобритания|Англия|Лондон/ || low ~ /united kingdom|britain|england|london/) { print "GB"; exit }
        if ($0 ~ /Польша|Варшава/ || low ~ /poland|warsaw/) { print "PL"; exit }
        if ($0 ~ /Финляндия|Хельсинки/ || low ~ /finland|helsinki/) { print "FI"; exit }
        if ($0 ~ /Франция|Париж/ || low ~ /france|paris/) { print "FR"; exit }
        if ($0 ~ /Турция|Стамбул/ || low ~ /turkey|turkiye|istanbul/) { print "TR"; exit }
        if ($0 ~ /Казахстан|Алматы|Астана/ || low ~ /kazakhstan|almaty|astana/) { print "KZ"; exit }
        if ($0 ~ /Швеция|Стокгольм/ || low ~ /sweden|stockholm/) { print "SE"; exit }
        if ($0 ~ /Швейцария|Цюрих/ || low ~ /switzerland|zurich/) { print "CH"; exit }
        if ($0 ~ /Норвегия|Осло/ || low ~ /norway|oslo/) { print "NO"; exit }
        if ($0 ~ /Эстония|Таллин/ || low ~ /estonia|tallinn/) { print "EE"; exit }
        if ($0 ~ /Латвия|Рига/ || low ~ /latvia|riga/) { print "LV"; exit }
        if ($0 ~ /Литва|Вильнюс/ || low ~ /lithuania|vilnius/) { print "LT"; exit }
        if ($0 ~ /Австрия|Вена/ || low ~ /austria|vienna/) { print "AT"; exit }
        if ($0 ~ /Чехия|Прага/ || low ~ /czech|prague/) { print "CZ"; exit }
        if ($0 ~ /Италия|Милан|Рим/ || low ~ /italy|milan|rome/) { print "IT"; exit }
        if ($0 ~ /Испания|Мадрид|Барселона/ || low ~ /spain|madrid|barcelona/) { print "ES"; exit }
        if ($0 ~ /ОАЭ|Дубай/ || low ~ /emirates|dubai/) { print "AE"; exit }
        if ($0 ~ /Сингапур/ || low ~ /singapore/) { print "SG"; exit }
        if ($0 ~ /Гонконг/ || low ~ /hong kong/) { print "HK"; exit }
        if ($0 ~ /Япония|Токио/ || low ~ /japan|tokyo/) { print "JP"; exit }
        if ($0 ~ /Канада|Торонто/ || low ~ /canada|toronto/) { print "CA"; exit }
        if ($0 ~ /Украина|Киев/ || low ~ /ukraine|kyiv|kiev/) { print "UA"; exit }
        up = toupper($0)
        if (has_token(up, "USA")) { print "US"; exit }
        if (has_token(up, "UAE")) { print "AE"; exit }
        if (has_token(up, "UK")) { print "GB"; exit }
        codes = "DE NL RU US GB PL FI FR TR KZ SE CH NO EE LV LT AT CZ IT ES AE SG HK JP CA UA MD BG RO HU IE PT IL AM GE RS IN KR BR AU BY CY GR BE DK SK"
        n = split(codes, arr, " ")
        for (i = 1; i <= n; i++) if (has_token(up, arr[i])) { print arr[i]; exit }
    }'
}

geo_probe() {
    raw="$(curl -fsS -m "$TIMEOUT" -x "$PROXY" "https://ipwho.is/" 2> /dev/null || true)"
    if [ -n "$raw" ]; then
        out="$(printf '%s' "$raw" | jq -r 'if .success == true then [(.ip // ""), (.country_code // ""), (.country // ""), (.city // ""), (.connection.isp // .isp // "")] | join("|") else empty end' 2> /dev/null || true)"
        [ -n "$out" ] && { printf '%s' "$out"; return 0; }
    fi
    raw="$(curl -fsS -m "$TIMEOUT" -x "$PROXY" "http://ip-api.com/json/?fields=status,country,countryCode,city,isp,query" 2> /dev/null || true)"
    if [ -n "$raw" ]; then
        out="$(printf '%s' "$raw" | jq -r 'if .status == "success" then [(.query // ""), (.countryCode // ""), (.country // ""), (.city // ""), (.isp // "")] | join("|") else empty end' 2> /dev/null || true)"
        [ -n "$out" ] && { printf '%s' "$out"; return 0; }
    fi
    ip="$(curl -fsS -m "$TIMEOUT" -x "$PROXY" "https://api.ipify.org" 2> /dev/null | tr -d ' \r\n' | cut -c1-45 || true)"
    [ -n "$ip" ] && { printf '%s||||' "$ip"; return 0; }
    printf '?||||'
}

probe() {
    set -- -s -m "$TIMEOUT" -x "$PROXY" -L -o "$BODY" -w '%{http_code}|%{url_effective}|%{size_download}'
    [ -n "$COOKIE" ] && set -- "$@" -H "Cookie: $COOKIE"
    out="$(curl "$@" -- "$URL" 2> /dev/null)"
    code="${out%%|*}"
    rest="${out#*|}"
    final="${rest%%|*}"
    size="${rest##*|}"
    final="${final%%\?*}"
    title=""
    if [ -s "$BODY" ]; then
        title="$(tr '\n\r' '  ' < "$BODY" | awk '
            {
                low = tolower($0)
                s = index(low, "<title")
                if (s > 0) {
                    rest = substr($0, s)
                    gt = index(rest, ">")
                    if (gt > 0) {
                        after = substr(rest, gt + 1)
                        e = index(tolower(after), "</title>")
                        if (e > 0) {
                            t = substr(after, 1, e - 1)
                            gsub(/^[ \t]+|[ \t]+$/, "", t)
                            print substr(t, 1, 48)
                        }
                    }
                }
                exit
            }')"
    fi
    [ -n "$code" ] || code="000"
    printf '%s|%s|%s|%s' "$code" "$final" "$title" "$size"
}

exit_ips() {
    ips=""
    k=0
    while [ "$k" -lt "$REPEAT" ]; do
        ip="$(curl -s -m "$TIMEOUT" -x "$PROXY" -- "$IPURL" 2> /dev/null | tr -d ' \r\n' | cut -c1-45)"
        [ -n "$ip" ] || ip="?"
        case " $ips " in *" $ip "*) ;; *) ips="$ips $ip" ;; esac
        k=$((k + 1))
    done
    printf '%s' "$ips" | sed 's/^ //; s/ /,/g'
}

signature() {
    printf '%s' "$1" | cut -d'|' -f1-3
}

REF_SIG=""
if [ -n "$REF" ] && [ "$URL" != "none" ]; then
    api_select "$REF"
    sleep 1
    REF_RESULT="$(probe)"
    REF_SIG="$(signature "$REF_RESULT")"
    printf 'Reference %s: %s\n\n' "$REF" "$REF_SIG"
fi

if [ "$GEO" -eq 1 ] && [ "$URL" = "none" ]; then
    printf 'GeoIP & Country check   (section %s, proxy %s, timeout %ss)\n\n' "$SECTION" "$PROXY" "$TIMEOUT"
    printf '%-14s %-16s %-4s %-18s %-14s %s\n' "NODE" "EXIT IP" "CC" "CITY / ISP" "GEO MATCH" "NAME"
elif [ "$URL" != "none" ]; then
    printf 'URL: %s   (section %s, proxy %s, timeout %ss)\n\n' "$URL" "$SECTION" "$PROXY" "$TIMEOUT"
    printf '%-14s %-5s %-34s %-24s %-8s %-18s %s\n' "NODE" "CODE" "FINAL URL" "TITLE" "SIZE" "EXIT IP(S)" "NAME / VERDICT"
else
    printf 'Exit IPs   (section %s, %s request(s) per node, timeout %ss)\n\n' "$SECTION" "$REPEAT" "$TIMEOUT"
    printf '%-14s %-40s %s\n' "NODE" "EXIT IP(S)" "NAME"
fi

for tag in $NODES; do
    api_select "$tag"
    sleep 1
    nname="$(node_name "$tag")"
    ips=""

    if [ "$GEO" -eq 1 ]; then
        gres="$(geo_probe)"
        gip="$(printf '%s' "$gres" | cut -d'|' -f1)"
        gcc="$(printf '%s' "$gres" | cut -d'|' -f2)"
        gcity="$(printf '%s' "$gres" | cut -d'|' -f4)"
        gisp="$(printf '%s' "$gres" | cut -d'|' -f5)"
        [ "$gip" = "?" ] || [ -z "$gip" ] || printf '%s %s %s\n' "$gip" "$tag" "$gcc" >> "$IPLIST"
        exp_cc="$(expected_country "$nname")"
        if [ -z "$gip" ] || [ "$gip" = "?" ]; then
            gmatch="NO ANSWER"
        elif [ -z "$exp_cc" ] || [ -z "$gcc" ]; then
            gmatch="-"
        elif [ "$exp_cc" = "$gcc" ]; then
            gmatch="OK ($gcc)"
        else
            gmatch="MISMATCH ($exp_cc!=$gcc)"
        fi
        ips="${gip:-?}${gcc:+ ($gcc)}"
        if [ "$URL" = "none" ]; then
            city_isp="${gcity}${gisp:+ / $gisp}"
            printf '%-14s %-16s %-4s %-18s %-14s %s\n' "$tag" "${gip:-?}" "${gcc:-?}" "$(printf '%s' "$city_isp" | cut -c1-18)" "$gmatch" "$nname"
            continue
        fi
    elif [ -n "$IPURL" ]; then
        ips="$(exit_ips)"
        for one in $(printf '%s' "$ips" | tr ',' ' '); do
            [ "$one" = "?" ] || printf '%s %s\n' "$one" "$tag" >> "$IPLIST"
        done
    fi

    if [ "$URL" = "none" ]; then
        printf '%-14s %-40s %s\n' "$tag" "$ips" "$nname"
        continue
    fi
    result="$(probe)"
    code="$(printf '%s' "$result" | cut -d'|' -f1)"
    final="$(printf '%s' "$result" | cut -d'|' -f2)"
    title="$(printf '%s' "$result" | cut -d'|' -f3)"
    size="$(printf '%s' "$result" | cut -d'|' -f4)"
    verdict=""
    if [ "$code" = "000" ]; then
        verdict="NO ANSWER"
    elif [ -n "$REF_SIG" ]; then
        if [ "$(signature "$result")" = "$REF_SIG" ]; then verdict="same as reference"; else verdict="DIFFERENT"; fi
    fi
    printf '%-14s %-5s %-34s %-24s %-8s %-18s %s %s\n' "$tag" "$code" "$(printf '%s' "$final" | cut -c1-34)" \
        "$(printf '%s' "$title" | cut -c1-24)" "${size:-0}" "$ips" "$verdict" "$nname"
done

if [ -n "$IPURL" ] || [ "$GEO" -eq 1 ]; then
    printf '\nExit IPs shared by several nodes (choosing between them does not change the exit):\n'
    shared="$(awk '{ nodes[$1] = nodes[$1] " " $2; n[$1]++ } END { for (ip in nodes) if (n[ip] > 1) print "  " ip ":" nodes[ip] }' "$IPLIST" | sort)"
    if [ -n "$shared" ]; then printf '%s\n' "$shared"; else printf '  none\n'; fi
    printf 'Distinct exit IPs seen: %s\n' "$(cut -d' ' -f1 "$IPLIST" | sort -u | wc -l | tr -d ' ')"
fi

printf '\nSelection restored to %s.\n' "$ORIGINAL"
