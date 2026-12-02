# shellcheck shell=ash
# Subscription support: a section with proxy_config_type 'subscription' gets its
# proxy links from a subscription URL. The links are cached on flash, so podkop
# can start while the subscription server is unreachable.

# Result of subscription_resolve (space-separated links)
SUBSCRIPTION_LINKS=""
# Set to 1 by subscription_update: the cache is already fresh, do not download again
SUBSCRIPTION_NO_FETCH=0
# Set to 1 when a download changed the cached links
SUBSCRIPTION_CHANGED=0
# Section limiting subscription_update (all sections when empty)
SUBSCRIPTION_TARGET=""
# Last parsed subscription-userinfo header from _subscription_download
SUBSCRIPTION_LAST_USERINFO=""
# Counters for subscription_update reporting
SUBSCRIPTION_UPDATE_OK=0
SUBSCRIPTION_UPDATE_FAIL=0

_SUBSCRIPTION_LOCK_FILE="/var/lock/podkop_subscription.lock"
_SUBSCRIPTION_LOCK_HELD=0

_subscription_lock() {
    local waited=0

    mkdir -p /var/lock 2> /dev/null || true
    if command -v lock > /dev/null 2>&1; then
        lock "$_SUBSCRIPTION_LOCK_FILE"
        _SUBSCRIPTION_LOCK_HELD=1
        return 0
    fi

    while ! mkdir "${_SUBSCRIPTION_LOCK_FILE}.d" 2> /dev/null; do
        waited=$((waited + 1))
        [ "$waited" -ge 30 ] && return 1
        sleep 1
    done
    _SUBSCRIPTION_LOCK_HELD=2
    return 0
}

_subscription_unlock() {
    case "$_SUBSCRIPTION_LOCK_HELD" in
    1)
        lock -u "$_SUBSCRIPTION_LOCK_FILE" 2> /dev/null || true
        ;;
    2)
        rmdir "${_SUBSCRIPTION_LOCK_FILE}.d" 2> /dev/null || true
        ;;
    esac
    _SUBSCRIPTION_LOCK_HELD=0
}

# Returns the path of the links cache of the section
subscription_cache_file() {
    echo "$SUBSCRIPTION_CACHE_DIR/$1.links"
}

subscription_info_file() {
    echo "$SUBSCRIPTION_CACHE_DIR/$1.info"
}

subscription_meta_file() {
    echo "$SUBSCRIPTION_CACHE_DIR/$1.filter"
}

subscription_nodes_file() {
    echo "$SUBSCRIPTION_CACHE_DIR/$1.nodes"
}

# Generates a stable HWID of this router
subscription_generate_hwid() {
    local mac

    mac="$(cat /sys/class/net/br-lan/address 2> /dev/null)"
    [ -z "$mac" ] && mac="$(cat /sys/class/net/eth0/address 2> /dev/null)"
    [ -z "$mac" ] && mac="$(cat /sys/class/net/*/address 2> /dev/null | grep -v '^00:00:00:00:00:00$' | head -n 1)"
    [ -z "$mac" ] && mac="$(cat /tmp/sysinfo/model 2> /dev/null)"

    printf 'podkop:%s' "$mac" | sha256sum | cut -c1-32
}

# Prints the HWID the section sends to the subscription server (nothing if disabled)
subscription_get_hwid() {
    local section="$1"
    local mode hwid

    config_get mode "$section" "subscription_hwid_mode" "auto"
    case "$mode" in
    off) ;;
    custom)
        config_get hwid "$section" "subscription_hwid"
        echo "$hwid"
        ;;
    *)
        subscription_generate_hwid
        ;;
    esac
}

# Device identity sent together with the HWID (see subscription_hwid_mode). Filled by
# subscription_resolve_identity: the configured value, or sanitized router value.
SUBSCRIPTION_DEVICE_OS=""
SUBSCRIPTION_OS_VERSION=""
SUBSCRIPTION_DEVICE_MODEL=""
_SUBSCRIPTION_CUSTOM_OS=0
_SUBSCRIPTION_CUSTOM_VER=0
_SUBSCRIPTION_CUSTOM_MODEL=0

_subscription_sanitize_device_value() {
    printf '%s' "$1" | tr -cd 'A-Za-z0-9._() /+:,-' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | cut -c1-64
}

subscription_resolve_identity() {
    local section="$1"

    config_get SUBSCRIPTION_DEVICE_OS "$section" "subscription_device_os"
    config_get SUBSCRIPTION_OS_VERSION "$section" "subscription_os_version"
    config_get SUBSCRIPTION_DEVICE_MODEL "$section" "subscription_device_model"

    _SUBSCRIPTION_CUSTOM_OS=0
    _SUBSCRIPTION_CUSTOM_VER=0
    _SUBSCRIPTION_CUSTOM_MODEL=0

    if [ -n "$SUBSCRIPTION_DEVICE_OS" ]; then
        _SUBSCRIPTION_CUSTOM_OS=1
    else
        SUBSCRIPTION_DEVICE_OS="OpenWrt"
    fi

    if [ -n "$SUBSCRIPTION_OS_VERSION" ]; then
        _SUBSCRIPTION_CUSTOM_VER=1
    else
        SUBSCRIPTION_OS_VERSION="$(grep OPENWRT_RELEASE /etc/os-release 2> /dev/null | cut -d'"' -f2)"
        SUBSCRIPTION_OS_VERSION="$(_subscription_sanitize_device_value "$SUBSCRIPTION_OS_VERSION")"
        [ -n "$SUBSCRIPTION_OS_VERSION" ] || SUBSCRIPTION_OS_VERSION="OpenWrt"
    fi

    if [ -n "$SUBSCRIPTION_DEVICE_MODEL" ]; then
        _SUBSCRIPTION_CUSTOM_MODEL=1
    else
        SUBSCRIPTION_DEVICE_MODEL="$(cat /tmp/sysinfo/model 2> /dev/null)"
        SUBSCRIPTION_DEVICE_MODEL="$(_subscription_sanitize_device_value "$SUBSCRIPTION_DEVICE_MODEL")"
        [ -n "$SUBSCRIPTION_DEVICE_MODEL" ] || SUBSCRIPTION_DEVICE_MODEL="router"
    fi
}

# Succeeds when the HWID is safe to put into a header (letters, digits, . _ -; 1..128)
_subscription_valid_hwid() {
    printf '%s' "$1" | grep -Eq '^[A-Za-z0-9._-]{1,128}$'
}

# Succeeds when a device header value is safe (letters, digits, space and . _ ( ) / + : , -; 1..64)
_subscription_valid_device_value() {
    printf '%s' "$1" | grep -Eq '^[A-Za-z0-9._() /+:,-]{1,64}$'
}

_subscription_valid_http_url() {
    printf '%s' "$1" | grep -Eq '^https?://[^[:space:]]+$'
}

# Checks whether the local service mixed proxy is actually listening right now
_subscription_proxy_reachable() {
    local proxy="$1"
    [ -n "$proxy" ] || return 1

    if command -v netstat > /dev/null 2>&1; then
        netstat -ln 2> /dev/null | grep -qF "$proxy" && return 0
    elif command -v ss > /dev/null 2>&1; then
        ss -ln 2> /dev/null | grep -qF "$proxy" && return 0
    fi
    return 1
}

# Downloads the subscription into a file; prints the first line of curl's error, if any
# Writes the subscription-userinfo response header (if any) to "$output.userinfo".
# Arguments: url, output file, hwid (may be empty), user agent, timeout, proxy address (may be empty)
_subscription_download() {
    local url="$1"
    local output="$2"
    local hwid="$3"
    local user_agent="$4"
    local timeout="$5"
    local proxy="$6"

    local error_file headers_file userinfo_file status
    error_file="$output.err"
    headers_file="$output.hdr"
    userinfo_file="$output.userinfo"
    : > "$userinfo_file"

    set -- -fsSL --connect-timeout 8 --max-time "$timeout" -A "$user_agent" -D "$headers_file" -o "$output"
    if [ -n "$hwid" ]; then
        set -- "$@" -H "x-hwid: $hwid" -H "x-device-os: ${SUBSCRIPTION_DEVICE_OS:-OpenWrt}" \
            -H "x-ver-os: ${SUBSCRIPTION_OS_VERSION:-OpenWrt}" -H "x-device-model: ${SUBSCRIPTION_DEVICE_MODEL:-router}"
    fi
    [ -n "$proxy" ] && set -- "$@" -x "http://$proxy"

    curl "$@" -- "$url" 2> "$error_file"
    status=$?

    if [ "$status" -eq 0 ] && [ -s "$headers_file" ]; then
        tr -d '\r' < "$headers_file" | grep -i '^subscription-userinfo:' | tail -n 1 | sed 's/^[^:]*:[[:space:]]*//' > "$userinfo_file"
    fi

    head -n 1 "$error_file" 2> /dev/null || true
    rm -f "$error_file" "$headers_file"

    return "$status"
}

# Removes an optional UTF-8 BOM from stdin
_subscription_strip_bom() {
    awk 'NR == 1 { sub(/^\357\273\277/, "") } { print }'
}

# Prints the first non-whitespace character of a file (ignoring UTF-8 BOM)
_subscription_first_char() {
    _subscription_strip_bom < "$1" | sed -n '/[^[:space:]]/{s/^[[:space:]]*\(.\).*/\1/p;q}'
}

# Prints the links found in a downloaded subscription, one per line.
# Understands plain text, base64 and JSON ("links" / "ssConfLinks" arrays) subscriptions.
_subscription_extract_links() {
    local file="$1"
    local clean_file first data pad

    clean_file="${file}.clean"
    _subscription_strip_bom < "$file" > "$clean_file"

    first="$(sed -n '/[^[:space:]]/{s/^[[:space:]]*\(.\).*/\1/p;q}' "$clean_file")"
    case "$first" in
    '{' | '[')
        jq -r 'if type == "object" then ((.links // []) + ((.ssConfLinks // {}) | to_entries | map(.value))) else . end
            | if type == "array" then .[] else empty end
            | select(type == "string")' "$clean_file" 2> /dev/null
        ;;
    *)
        if grep -qE '^[[:space:]]*(vless|trojan|ss|hy2|hysteria2)://' "$clean_file"; then
            cat "$clean_file"
            printf '\n'
        else
            data="$(tr -d ' \t\r\n' < "$clean_file" | tr '_-' '/+')"
            pad=$(((4 - ${#data} % 4) % 4))
            while [ "$pad" -gt 0 ]; do
                data="${data}="
                pad=$((pad - 1))
            done
            printf '%s' "$data" | base64 -d 2> /dev/null
            printf '\n'
        fi
        ;;
    esac

    rm -f "$clean_file"
}

# Reads links from stdin and prints the ones podkop can use, one per line.
# Validation and deduplication run in a single awk pass for fast execution on routers.
_subscription_filter_links() {
    local has_decode_link=0 tag msg
    local tab

    sing_box_has_feature "tools.decode-link" && has_decode_link=1
    tab="$(printf '\t')"

    tr -d '\r' | awk -v has_decode="$has_decode_link" '
    function valid_port(port) {
        if (port == "" || port !~ /^[0-9]+$/) return 0
        if (length(port) > 5) return 0
        return (port + 0 >= 1 && port + 0 <= 65535)
    }
    function valid_ipv4(host,    n, oct, i) {
        if (host !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) return 0
        n = split(host, oct, ".")
        if (n != 4) return 0
        for (i = 1; i <= 4; i++) {
            if (length(oct[i]) > 3 || (oct[i] + 0) > 255) return 0
        }
        if ((oct[1] + 0) == 0 || (oct[1] + 0) == 127) return 0
        return 1
    }
    function valid_hostname(host,    n, lbl, i) {
        if (length(host) > 253) return 0
        if (index(host, ".") == 0) return 0
        n = split(host, lbl, ".")
        if (n < 2) return 0
        for (i = 1; i <= n; i++) {
            if (lbl[i] == "") return 0
            if (lbl[i] !~ /^[A-Za-z0-9_]([A-Za-z0-9_-]*[A-Za-z0-9_])?$/) return 0
        }
        if (lbl[n] ~ /^[0-9]+$/) return 0
        return 1
    }
    function valid_server(host, port,    inner) {
        if (!valid_port(port) || host == "") return 0
        if (substr(host, 1, 1) == "[" && substr(host, length(host), 1) == "]") {
            inner = substr(host, 2, length(host) - 2)
            if (inner !~ /^[0-9A-Fa-f:.]+$/) return 0
            if (index(inner, ":") == 0) return 0
            if (inner == "::" || inner == "::1") return 0
            return 1
        }
        if (host ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) return valid_ipv4(host)
        return valid_hostname(host)
    }
    function get_type_param(link,    nofrag, hpos, qpos, query, n, parts, i, eq) {
        hpos = index(link, "#")
        nofrag = (hpos > 0) ? substr(link, 1, hpos - 1) : link
        qpos = index(nofrag, "?")
        if (qpos == 0) return ""
        query = substr(nofrag, qpos + 1)
        n = split(query, parts, "&")
        for (i = 1; i <= n; i++) {
            eq = index(parts[i], "=")
            if (eq > 1 && substr(parts[i], 1, eq - 1) == "type") {
                return substr(parts[i], eq + 1)
            }
        }
        return ""
    }
    {
        line = $0
        sub(/^[ \t]+/, "", line)
        sub(/[ \t]+$/, "", line)
        if (line == "") next
        gsub(/[ \t]/, "%20", line)
        if (seen[line]++) next

        spos = index(line, "://")
        if (spos <= 1) {
            print "DEBUG\tSkipped a subscription link: unsupported protocol \x27\x27"
            next
        }
        scheme = substr(line, 1, spos - 1)
        if (scheme != "vless" && scheme != "trojan" && scheme != "ss" && scheme != "hysteria2" && scheme != "hy2") {
            print "DEBUG\tSkipped a subscription link: unsupported protocol \x27" scheme "\x27"
            next
        }

        rest = substr(line, spos + 3)
        endpos = length(rest) + 1
        for (i = 1; i <= length(rest); i++) {
            ch = substr(rest, i, 1)
            if (ch == "/" || ch == "?" || ch == "#") {
                endpos = i
                break
            }
        }
        auth = substr(rest, 1, endpos - 1)

        atpos = 0
        for (i = length(auth); i >= 1; i--) {
            if (substr(auth, i, 1) == "@") {
                atpos = i
                break
            }
        }
        if (atpos <= 1 || atpos >= length(auth)) {
            print "DEBUG\tSkipped a subscription link: unsupported " scheme " link format"
            next
        }
        hostport = substr(auth, atpos + 1)

        cpos = 0
        for (i = length(hostport); i >= 1; i--) {
            if (substr(hostport, i, 1) == ":") {
                cpos = i
                break
            }
        }
        if (cpos <= 1 || cpos >= length(hostport)) {
            print "DEBUG\tSkipped a subscription link: unsupported " scheme " link format"
            next
        }
        host = substr(hostport, 1, cpos - 1)
        port = substr(hostport, cpos + 1)
        if (port !~ /^[0-9]+$/) {
            print "DEBUG\tSkipped a subscription link: unsupported " scheme " link format"
            next
        }

        if (!valid_server(host, port)) {
            print "WARN\tSkipped a subscription node: invalid server address \x27" host "\x27 (" scheme ", port " port ")"
            next
        }

        if (scheme == "vless" || scheme == "trojan") {
            transport = get_type_param(line)
            if (transport != "" && transport != "tcp" && transport != "raw" && transport != "ws" && transport != "grpc") {
                if (transport == "xhttp" || transport == "splithttp") {
                    if (has_decode != 1) {
                        print "DEBUG\tSkipped a subscription link: the installed sing-box does not support the xhttp transport"
                        next
                    }
                } else {
                    print "DEBUG\tSkipped a subscription link: unsupported transport \x27" transport "\x27"
                    next
                }
            }
        }

        print "OK\t" line
    }' | while IFS="$tab" read -r tag msg; do
        case "$tag" in
        OK) printf '%s\n' "$msg" ;;
        WARN) log "$msg" "warn" ;;
        DEBUG) log "$msg" "debug" ;;
        esac
    done
}

# Succeeds when the extended regular expression is valid and non-degenerate (empty = valid)
_subscription_valid_regex() {
    [ -z "$1" ] && return 0

    case "$1" in
    '|'* | *'|' | *'||'*) return 1 ;;
    esac

    printf '\n' | grep -Eq -e "$1" 2> /dev/null
    case $? in
    1) return 0 ;; # valid regex and does not match empty string
    0 | 2) return 1 ;; # 0 = matches empty string (degenerate), 2 = syntax error
    esac
    return 1
}

# Reads links from stdin and prints those whose node name passes the filters.
# Percent-decodes fragments in a single awk pass before matching with grep -Eiq.
# Arguments: include regex (empty = all), exclude regex (empty = none); case-insensitive.
_subscription_filter_by_name() {
    local include="$1"
    local exclude="$2"
    local tab link name

    tab="$(printf '\t')"

    awk '
    BEGIN { hex = "0123456789abcdef" }
    function decode_frag(s,    n, i, c, hi, lo, code, out) {
        n = length(s)
        out = ""
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1)
            if (c == "%" && i + 2 <= n) {
                hi = index(hex, tolower(substr(s, i + 1, 1))) - 1
                lo = index(hex, tolower(substr(s, i + 2, 1))) - 1
                if (hi >= 0 && lo >= 0) {
                    code = hi * 16 + lo
                    if (code == 9 || code == 10 || code == 13) {
                        out = out " "
                    } else if (code > 0) {
                        out = out sprintf("%c", code)
                    }
                    i += 2
                    continue
                }
            }
            out = out c
        }
        return out
    }
    {
        hpos = index($0, "#")
        frag = (hpos > 0) ? substr($0, hpos + 1) : ""
        print decode_frag(frag) "\t" $0
    }' | while IFS="$tab" read -r name link; do
        if [ -n "$include" ] && ! printf '%s\n' "$name" | grep -Eiq -e "$include"; then
            continue
        fi
        if [ -n "$exclude" ] && printf '%s\n' "$name" | grep -Eiq -e "$exclude"; then
            continue
        fi
        printf '%s\n' "$link"
    done
}

# Extracts subscription-userinfo fallback from JSON body or #Subscription-Userinfo comment
_subscription_extract_body_userinfo() {
    local file="$1"
    local first json_ui

    [ -s "$file" ] || return 0
    first="$(_subscription_first_char "$file")"
    if [ "$first" = "{" ]; then
        json_ui="$(_subscription_strip_bom < "$file" | jq -r '
            (.expire // .user.expire // .response.expireAt // .expireAt // .subscription_expire // "") as $exp |
            (.data_limit // .user.data_limit // .trafficLimitBytes // .response.trafficLimitBytes // 0) as $tot |
            (.used_traffic // .user.used_traffic // .usedTrafficBytes // .response.usedTrafficBytes // 0) as $used |
            "\($exp)\t\($tot)\t\($used)"
        ' 2> /dev/null | awk -F'\t' '
            function iso_to_epoch(s,    y, m, d, H, M, S, a, y2, m2, days) {
                if (s ~ /^[0-9]+$/) {
                    v = s + 0
                    return (v > 1000000000000) ? int(v / 1000) : v
                }
                if (s ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/) {
                    y = substr(s, 1, 4) + 0
                    m = substr(s, 6, 2) + 0
                    d = substr(s, 9, 2) + 0
                    H = (length(s) >= 13) ? substr(s, 12, 2) + 0 : 0
                    M = (length(s) >= 16) ? substr(s, 15, 2) + 0 : 0
                    S = (length(s) >= 19) ? substr(s, 18, 2) + 0 : 0
                    a = int((14 - m) / 12)
                    y2 = y + 4800 - a
                    m2 = m + 12 * a - 3
                    days = d + int((153 * m2 + 2) / 5) + 365 * y2 + int(y2 / 4) - int(y2 / 100) + int(y2 / 400) - 2472633
                    return days * 86400 + H * 3600 + M * 60 + S
                }
                return 0
            }
            {
                exp = iso_to_epoch($1)
                tot = ($2 ~ /^[0-9.]+$/) ? $2 + 0 : 0
                used = ($3 ~ /^[0-9.]+$/) ? $3 + 0 : 0
                if (exp > 0 || tot > 0 || used > 0) {
                    printf "upload=0; download=%.0f; total=%.0f; expire=%.0f\n", used, tot, exp
                }
            }' || true)"
        if [ -n "$json_ui" ]; then
            printf '%s\n' "$json_ui"
            return 0
        fi
    fi

    _subscription_extract_links "$file" 2> /dev/null | tr -d '\r' | grep -i '^#[[:space:]]*subscription-userinfo:' | head -n 1 | sed 's/^#[^:]*:[[:space:]]*//'
}

# Writes section metadata (.info) atomically from userinfo string and counts
_subscription_write_info() {
    local section="$1"
    local node_count="$2"
    local total_nodes="$3"
    local userinfo_str="$4"
    local info info_tmp now json_line

    info="$(subscription_info_file "$section")"
    info_tmp="$info.tmp"
    now="$(date +%s 2> /dev/null || echo 0)"

    # Use awk floating-point (53-bit exact) so >2GB byte counts or ms timestamps never overflow 32-bit ash
    json_line="$(printf '%s' "$userinfo_str" | awk -F';' -v now="$now" -v ncnt="$node_count" -v tcnt="$total_nodes" '
        BEGIN { upload = 0; download = 0; total = 0; expire = 0; has = 0 }
        {
            for (i = 1; i <= NF; i++) {
                gsub(/^[ \t]+|[ \t]+$/, "", $i)
                eq = index($i, "=")
                if (eq > 1) {
                    k = tolower(substr($i, 1, eq - 1))
                    v = substr($i, eq + 1)
                    gsub(/[^0-9]/, "", v)
                    if (v != "") {
                        val = v + 0
                        if (k == "upload") { upload = val; has = 1 }
                        else if (k == "download") { download = val; has = 1 }
                        else if (k == "total") { total = val; has = 1 }
                        else if (k == "expire") {
                            if (val > 1000000000000) val = int(val / 1000)
                            expire = val
                            has = 1
                        }
                    }
                }
            }
        }
        END {
            printf "{\"exists\":true,\"updated_at\":%.0f,\"node_count\":%d,\"total_nodes\":%d,\"has_userinfo\":%s,\"upload\":%.0f,\"download\":%.0f,\"total\":%.0f,\"expire\":%.0f}\n",
                now + 0, ncnt + 0, tcnt + 0, (has ? "true" : "false"), upload, download, total, expire
        }')"

    mkdir -p "$SUBSCRIPTION_CACHE_DIR"
    chmod 700 "$SUBSCRIPTION_CACHE_DIR"
    printf '%s\n' "$json_line" > "$info_tmp" \
        && chmod 600 "$info_tmp" && mv "$info_tmp" "$info" || rm -f "$info_tmp"
}

# Downloads the subscription of the section and refreshes its links cache.
# Returns 0 when the subscription was downloaded and has usable links.
subscription_refresh() {
    local section="$1"
    local url user_agent timeout hwid proxy_address raw links cache cache_tmp count total
    local include exclude max_nodes filtered new_sig old_sig filter_sig prev_filter_sig meta_file

    config_get url "$section" "subscription_url"
    config_get user_agent "$section" "subscription_user_agent" "$SUBSCRIPTION_DEFAULT_USER_AGENT"
    timeout="${2:-$SUBSCRIPTION_FETCH_TIMEOUT}"

    if [ -z "$url" ]; then
        log "Subscription URL of the $section section is not set" "error"
        return 1
    fi

    hwid="$(subscription_get_hwid "$section")"
    subscription_resolve_identity "$section"
    if [ -n "$hwid" ]; then
        # fail closed: a wrong identity would use up a device slot at the provider
        local bad=""
        _subscription_valid_hwid "$hwid" || bad="$bad subscription_hwid"
        [ "$_SUBSCRIPTION_CUSTOM_OS" -eq 1 ] && { _subscription_valid_device_value "$SUBSCRIPTION_DEVICE_OS" || bad="$bad subscription_device_os"; }
        [ "$_SUBSCRIPTION_CUSTOM_VER" -eq 1 ] && { _subscription_valid_device_value "$SUBSCRIPTION_OS_VERSION" || bad="$bad subscription_os_version"; }
        [ "$_SUBSCRIPTION_CUSTOM_MODEL" -eq 1 ] && { _subscription_valid_device_value "$SUBSCRIPTION_DEVICE_MODEL" || bad="$bad subscription_device_model"; }
        if [ -n "$bad" ]; then
            log "Invalid value in the $section section, nothing was requested:$bad" "error"
            return 1
        fi
    fi

    proxy_address="$(get_service_proxy_address)"
    if [ -n "$proxy_address" ] && ! _subscription_proxy_reachable "$proxy_address"; then
        log "Service proxy $proxy_address is not listening, downloading $section subscription directly" "debug"
        proxy_address=""
    fi

    raw="$(mktemp)"
    links="$(mktemp)"

    local attempt error downloaded=1 userinfo_str=""
    for attempt in "$proxy_address" ""; do
        [ -z "$attempt" ] && [ -n "$proxy_address" ] && log "Retrying the subscription of $section without proxy" "debug"
        : > "$raw"
        error="$(_subscription_download "$url" "$raw" "$hwid" "$user_agent" "$timeout" "$attempt")"
        if [ -s "$raw" ]; then
            downloaded=0
            userinfo_str="$(cat "$raw.userinfo" 2> /dev/null || true)"
            break
        fi
        log "Cannot download the subscription of $section: ${error:-empty response}" "warn"
        [ -z "$proxy_address" ] && break
    done

    if [ "$downloaded" -ne 0 ]; then
        rm -f "$raw" "$raw.userinfo" "$links"
        return 1
    fi

    [ -n "$userinfo_str" ] || userinfo_str="$(_subscription_extract_body_userinfo "$raw")"
    _subscription_extract_links "$raw" | _subscription_filter_links > "$links"

    # A JSON page of a panel may only point to the real subscription URL
    if [ ! -s "$links" ] && [ "$(_subscription_first_char "$raw")" = "{" ]; then
        local real_url
        real_url="$(jq -r '.subscriptionUrl // empty' "$raw" 2> /dev/null)"
        if [ -n "$real_url" ] && [ "$real_url" != "$url" ] && _subscription_valid_http_url "$real_url"; then
            : > "$raw"
            error="$(_subscription_download "$real_url" "$raw" "$hwid" "$user_agent" "$timeout" "$proxy_address")"
            if [ ! -s "$raw" ] && [ -n "$proxy_address" ]; then
                error="$(_subscription_download "$real_url" "$raw" "$hwid" "$user_agent" "$timeout" "")"
            fi
            if [ -s "$raw" ]; then
                local real_ui
                real_ui="$(cat "$raw.userinfo" 2> /dev/null || true)"
                [ -n "$real_ui" ] && userinfo_str="$real_ui"
                [ -n "$userinfo_str" ] || userinfo_str="$(_subscription_extract_body_userinfo "$raw")"
                _subscription_extract_links "$raw" | _subscription_filter_links > "$links"
            fi
        fi
    fi

    rm -f "$raw.userinfo"

    cache="$(subscription_cache_file "$section")"
    meta_file="$(subscription_meta_file "$section")"

    count="$(wc -l < "$links" | tr -d ' ')"
    if [ "$count" -eq 0 ]; then
        log "The subscription of $section contains no supported links (vless, trojan, ss, hysteria2). Check the subscription URL, HWID and User-Agent settings" "error"
        rm -f "$raw" "$links"
        return 1
    fi
    total="$count"

    config_get include "$section" "subscription_include"
    config_get exclude "$section" "subscription_exclude"
    config_get max_nodes "$section" "subscription_max_nodes" "0"
    case "$max_nodes" in '' | *[!0-9]*) max_nodes=0 ;; esac

    filter_sig="$(printf '%s\n%s\n%s\n' "$include" "$exclude" "$max_nodes" | md5sum | cut -d' ' -f1)"
    prev_filter_sig="$(cat "$meta_file" 2> /dev/null || true)"

    if [ -n "$include$exclude" ]; then
        if ! _subscription_valid_regex "$include" || ! _subscription_valid_regex "$exclude"; then
            log "Invalid regular expression in the node filter of $section (include: '$include', exclude: '$exclude')" "error"
            rm -f "$raw" "$links" "$cache" "$meta_file"
            return 1
        fi
        filtered="$(mktemp)"
        _subscription_filter_by_name "$include" "$exclude" < "$links" > "$filtered"
        mv "$filtered" "$links"
        count="$(wc -l < "$links" | tr -d ' ')"
        if [ "$count" -eq 0 ]; then
            log "None of the $total nodes of the subscription of $section matches the node filter (include: '$include', exclude: '$exclude')" "error"
            # Drop cache if filter changed (so unfiltered/old-filter nodes aren't used);
            # if filter didn't change, keep the already-filtered cache against transient provider glitches.
            if [ "$filter_sig" != "$prev_filter_sig" ]; then
                rm -f "$cache" "$meta_file"
            fi
            rm -f "$raw" "$links"
            return 1
        fi
        log "Subscription of $section: $count of $total nodes match the node filter" "info"
    fi

    if [ "$max_nodes" -gt 0 ] && [ "$count" -gt "$max_nodes" ]; then
        filtered="$(mktemp)"
        head -n "$max_nodes" "$links" > "$filtered"
        mv "$filtered" "$links"
        log "Subscription of $section: limited to $max_nodes of $count nodes" "info"
        count="$max_nodes"
    elif [ "$count" -gt 50 ]; then
        log "Subscription of $section has $count nodes; consider using node filters or subscription_max_nodes on low-memory routers" "warn"
    fi

    mkdir -p "$SUBSCRIPTION_CACHE_DIR"
    chmod 700 "$SUBSCRIPTION_CACHE_DIR"

    if [ "$(md5sum < "$links")" != "$({ md5sum < "$cache"; } 2> /dev/null)" ]; then
        # The node names (the part after '#') only matter for the dashboard: providers put changing
        # counters (used traffic, ping) into them. Only a change of the links themselves needs a
        # reload, which would reset every open connection.
        new_sig="$(sed 's/#.*$//' "$links" | md5sum)"
        old_sig="$({ sed 's/#.*$//' "$cache" | md5sum; } 2> /dev/null)"

        cache_tmp="$cache.tmp"
        if cp "$links" "$cache_tmp" && chmod 600 "$cache_tmp" && mv "$cache_tmp" "$cache"; then
            printf '%s\n' "$filter_sig" > "$meta_file" 2> /dev/null || true
            chmod 600 "$meta_file" 2> /dev/null || true
        else
            rm -f "$cache_tmp" "$raw" "$links"
            log "Failed to write subscription cache for $section (check free flash space)" "error"
            return 1
        fi

        if [ "$new_sig" != "$old_sig" ]; then
            SUBSCRIPTION_CHANGED=1
            log "Subscription of $section updated: $count links" "info"
        else
            log "Subscription of $section: only node names changed, no reload needed" "debug"
        fi
    else
        [ "$filter_sig" != "$prev_filter_sig" ] && printf '%s\n' "$filter_sig" > "$meta_file" 2> /dev/null || true
        log "Subscription of $section is up to date: $count links" "debug"
    fi

    _subscription_write_info "$section" "$count" "$total" "$userinfo_str"

    rm -f "$raw" "$links"
    return 0
}

# Fills SUBSCRIPTION_LINKS with the links of the section.
# Downloads the subscription first; falls back to the cache when it is unreachable.
subscription_resolve() {
    local section="$1"
    local cache

    SUBSCRIPTION_LINKS=""

    cache="$(subscription_cache_file "$section")"

    if [ "$SUBSCRIPTION_NO_FETCH" -ne 1 ]; then
        if ! subscription_refresh "$section" 10 && [ -s "$cache" ]; then
            log "Using the cached links of the $section section subscription" "warn"
        fi
    fi

    [ -s "$cache" ] || return 1

    SUBSCRIPTION_LINKS="$(tr '\n' ' ' < "$cache")"
}

# Prints the cached links of the section as a JSON array (used by LuCI)
subscription_get_links_json() {
    local section="$1"
    local cache

    case "$section" in
    '' | */* | *..*)
        echo "[]"
        return 0
        ;;
    esac

    cache="$(subscription_cache_file "$section")"
    if [ -s "$cache" ]; then
        jq -R -s -c 'split("\n") | map(select(length > 0))' "$cache"
    else
        echo "[]"
    fi
}

# Prints subscription metadata (.info) in JSON format (used by LuCI)
subscription_get_info_json() {
    local section="$1"
    local info

    case "$section" in
    '' | */* | *..*)
        echo '{"exists":false}'
        return 0
        ;;
    esac

    info="$(subscription_info_file "$section")"
    if [ -s "$info" ]; then
        cat "$info"
    else
        echo '{"exists":false}'
    fi
}

_subscription_check_cache_section() {
    local section="$1"
    local connection_type proxy_config_type cache

    config_get connection_type "$section" "connection_type"
    config_get proxy_config_type "$section" "proxy_config_type"
    [ "$connection_type" = "proxy" ] && [ "$proxy_config_type" = "subscription" ] || return 0

    cache="$(subscription_cache_file "$section")"
    if [ ! -s "$cache" ]; then
        _SUBSCRIPTION_MISSING_CACHE="$_SUBSCRIPTION_MISSING_CACHE $section"
    fi
}

_subscription_update_section() {
    local section="$1"
    local connection_type proxy_config_type

    [ -n "$SUBSCRIPTION_TARGET" ] && [ "$SUBSCRIPTION_TARGET" != "$section" ] && return 0

    config_get connection_type "$section" "connection_type"
    config_get proxy_config_type "$section" "proxy_config_type"
    [ "$connection_type" = "proxy" ] && [ "$proxy_config_type" = "subscription" ] || return 0

    echolog "🔄 Updating the subscription of the $section section..."
    if subscription_refresh "$section"; then
        SUBSCRIPTION_UPDATE_OK=$((SUBSCRIPTION_UPDATE_OK + 1))
        echolog "✅ Subscription of $section downloaded"
    else
        SUBSCRIPTION_UPDATE_FAIL=$((SUBSCRIPTION_UPDATE_FAIL + 1))
        echolog "❌ Subscription of $section was not updated" "error"
    fi
}

# Updates the subscriptions (of one section or of all) and reloads podkop if the links changed
subscription_update() {
    local _SUBSCRIPTION_MISSING_CACHE=""

    if ! _subscription_lock; then
        echolog "❌ Another subscription update is already running" "error"
        return 1
    fi
    trap '_subscription_unlock' EXIT INT TERM

    SUBSCRIPTION_TARGET="$1"
    SUBSCRIPTION_CHANGED=0
    SUBSCRIPTION_UPDATE_OK=0
    SUBSCRIPTION_UPDATE_FAIL=0

    config_foreach _subscription_update_section "section"

    if [ "$SUBSCRIPTION_CHANGED" -eq 1 ]; then
        config_foreach _subscription_check_cache_section "section"
        if [ -n "$_SUBSCRIPTION_MISSING_CACHE" ]; then
            echolog "❌ Skipping reload: missing subscription cache for:$_SUBSCRIPTION_MISSING_CACHE" "error"
        else
            echolog "Subscription links changed. Reloading podkop"
            SUBSCRIPTION_NO_FETCH=1
            reload
        fi
    else
        echolog "Subscription links are unchanged"
    fi

    _subscription_unlock
    trap - EXIT INT TERM

    [ "$SUBSCRIPTION_UPDATE_FAIL" -eq 0 ]
}

# Deterministic minute 0..59 per section/router so cron jobs don't collide at the same minute
_subscription_cron_minute() {
    local section="$1"
    local seed sum

    seed="$(cat /sys/class/net/br-lan/address 2> /dev/null || cat /tmp/sysinfo/model 2> /dev/null || echo router)"
    sum="$(printf '%s:%s' "$seed" "$section" | cksum | awk '{print $1}')"
    echo $((sum % 60))
}

add_subscription_cron_job() {
    local section="$1"
    local connection_type proxy_config_type interval schedule minute

    config_get connection_type "$section" "connection_type"
    config_get proxy_config_type "$section" "proxy_config_type"
    [ "$connection_type" = "proxy" ] && [ "$proxy_config_type" = "subscription" ] || return 0

    config_get interval "$section" "subscription_update_interval" "12h"
    minute="$(_subscription_cron_minute "$section")"
    case "$interval" in
    "1h") schedule="$minute * * * *" ;;
    "3h") schedule="$minute */3 * * *" ;;
    "12h") schedule="$minute */12 * * *" ;;
    "1d") schedule="$minute 9 * * *" ;;
    *)
        log "Invalid subscription_update_interval value of $section: $interval" "warn"
        return 0
        ;;
    esac

    (
        crontab -l 2> /dev/null | grep -v "/usr/bin/podkop subscription_update $section\$" || true
        echo "$schedule /usr/bin/podkop subscription_update $section"
    ) | crontab -
    log "The subscription cron job of $section has been created: $schedule" "info"
}

remove_subscription_cron_job() {
    (crontab -l 2> /dev/null | grep -v "/usr/bin/podkop subscription_update" || true) | crontab -
}

# Extracts ISO 3166-1 alpha-2 country code from a node name (flag emoji, RU/EN country/city, or ISO token).
# Prints 2-letter uppercase code or empty string.
_subscription_expected_country() {
    printf '%s\n' "$1" | awk '
    BEGIN {
        for (b = 1; b <= 255; b++) ord[sprintf("%c", b)] = b
        az = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
    }
    function flag_cc(s,    n, i, b1, b2, b3, b4, c2) {
        n = length(s)
        for (i = 1; i + 7 <= n; i++) {
            b1 = ord[substr(s, i, 1)]
            b2 = ord[substr(s, i+1, 1)]
            b3 = ord[substr(s, i+2, 1)]
            b4 = ord[substr(s, i+3, 1)]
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
        cc = flag_cc($0)
        if (cc != "") { print cc; exit }

        low = tolower($0)
        # UTF-8 Cyrillic is case-sensitive in C locale, so match both cases explicitly
        if ($0 ~ /Германия|ФРГ|Франкфурт|Берлин|Мюнхен/ || low ~ /germany|deutschland|frankfurt|berlin|munich|dusseldorf|nuremberg/) { print "DE"; exit }
        if ($0 ~ /Нидерланды|Голландия|Амстердам|Роттердам/ || low ~ /netherlands|holland|amsterdam|rotterdam/) { print "NL"; exit }
        if ($0 ~ /Россия|Москва|Санкт-Петербург|Новосибирск|Екатеринбург|Казань/ || low ~ /russia|moscow|petersburg|novosibirsk/) { print "RU"; exit }
        if ($0 ~ /США|Америка|Нью-Йорк|Майами|Лос-Анджелес|Даллас|Чикаго|Сиэтл/ || low ~ /united states|america|new york|los angeles|miami|dallas|chicago|seattle|ashburn|atlanta/) { print "US"; exit }
        if ($0 ~ /Великобритания|Англия|Британия|Лондон|Манчестер/ || low ~ /united kingdom|britain|england|london|manchester/) { print "GB"; exit }
        if ($0 ~ /Польша|Варшава|Гданьск|Краков/ || low ~ /poland|polska|warsaw|gdansk|krakow/) { print "PL"; exit }
        if ($0 ~ /Финляндия|Хельсинки/ || low ~ /finland|suomi|helsinki/) { print "FI"; exit }
        if ($0 ~ /Франция|Париж|Марсель/ || low ~ /france|paris|marseille|strasbourg/) { print "FR"; exit }
        if ($0 ~ /Турция|Стамбул|Анкара|Измир/ || low ~ /turkey|turkiye|istanbul|ankara|izmir/) { print "TR"; exit }
        if ($0 ~ /Казахстан|Алматы|Астана/ || low ~ /kazakhstan|almaty|astana/) { print "KZ"; exit }
        if ($0 ~ /Швеция|Стокгольм/ || low ~ /sweden|sverige|stockholm/) { print "SE"; exit }
        if ($0 ~ /Швейцария|Цюрих|Женева/ || low ~ /switzerland|zurich|geneva/) { print "CH"; exit }
        if ($0 ~ /Норвегия|Осло/ || low ~ /norway|oslo/) { print "NO"; exit }
        if ($0 ~ /Эстония|Таллин/ || low ~ /estonia|tallinn/) { print "EE"; exit }
        if ($0 ~ /Латвия|Рига/ || low ~ /latvia|riga/) { print "LV"; exit }
        if ($0 ~ /Литва|Вильнюс/ || low ~ /lithuania|vilnius/) { print "LT"; exit }
        if ($0 ~ /Австрия|Вена/ || low ~ /austria|vienna|wien/) { print "AT"; exit }
        if ($0 ~ /Чехия|Прага/ || low ~ /czech|prague|praha/) { print "CZ"; exit }
        if ($0 ~ /Италия|Милан|Рим/ || low ~ /italy|italia|milan|rome|palermo/) { print "IT"; exit }
        if ($0 ~ /Испания|Мадрид|Барселона/ || low ~ /spain|espana|madrid|barcelona/) { print "ES"; exit }
        if ($0 ~ /ОАЭ|Эмираты|Дубай/ || low ~ /emirates|dubai/) { print "AE"; exit }
        if ($0 ~ /Сингапур/ || low ~ /singapore/) { print "SG"; exit }
        if ($0 ~ /Гонконг/ || low ~ /hong kong|hongkong/) { print "HK"; exit }
        if ($0 ~ /Япония|Токио|Осака/ || low ~ /japan|tokyo|osaka/) { print "JP"; exit }
        if ($0 ~ /Канада|Торонто|Монреаль|Ванкувер/ || low ~ /canada|toronto|montreal|vancouver/) { print "CA"; exit }
        if ($0 ~ /Украина|Киев/ || low ~ /ukraine|kyiv|kiev/) { print "UA"; exit }
        if ($0 ~ /Молдова|Кишин/ || low ~ /moldova|chisinau/) { print "MD"; exit }
        if ($0 ~ /Болгария|София/ || low ~ /bulgaria|sofia/) { print "BG"; exit }
        if ($0 ~ /Румыния|Бухарест/ || low ~ /romania|bucharest/) { print "RO"; exit }
        if ($0 ~ /Венгрия|Будапешт/ || low ~ /hungary|budapest/) { print "HU"; exit }
        if ($0 ~ /Ирландия|Дублин/ || low ~ /ireland|dublin/) { print "IE"; exit }
        if ($0 ~ /Португалия|Лиссабон/ || low ~ /portugal|lisbon/) { print "PT"; exit }
        if ($0 ~ /Израиль|Тель-Авив/ || low ~ /israel|tel aviv/) { print "IL"; exit }
        if ($0 ~ /Армения|Ереван/ || low ~ /armenia|yerevan/) { print "AM"; exit }
        if ($0 ~ /Грузия|Тбилиси/ || low ~ /georgia|tbilisi/) { print "GE"; exit }
        if ($0 ~ /Сербия|Белград/ || low ~ /serbia|belgrade/) { print "RS"; exit }
        if ($0 ~ /Индия|Мумбаи/ || low ~ /india|mumbai|bangalore/) { print "IN"; exit }
        if ($0 ~ /Корея|Сеул/ || low ~ /korea|seoul/) { print "KR"; exit }
        if ($0 ~ /Бразилия|Сан-Паулу/ || low ~ /brazil|sao paulo/) { print "BR"; exit }
        if ($0 ~ /Австралия|Сидней/ || low ~ /australia|sydney|melbourne/) { print "AU"; exit }
        if ($0 ~ /Беларусь|Минск/ || low ~ /belarus|minsk/) { print "BY"; exit }
        if ($0 ~ /Кипр|Никосия/ || low ~ /cyprus|limassol/) { print "CY"; exit }
        if ($0 ~ /Греция|Афины/ || low ~ /greece|athens/) { print "GR"; exit }
        if ($0 ~ /Бельгия|Брюссель/ || low ~ /belgium|brussels/) { print "BE"; exit }
        if ($0 ~ /Дания|Копенгаген/ || low ~ /denmark|copenhagen/) { print "DK"; exit }
        if ($0 ~ /Словакия|Братислава/ || low ~ /slovakia|bratislava/) { print "SK"; exit }
        if ($0 ~ /РФ/) { print "RU"; exit }

        up = toupper($0)
        if (has_token(up, "USA")) { print "US"; exit }
        if (has_token(up, "UAE")) { print "AE"; exit }
        if (has_token(up, "UK")) { print "GB"; exit }
        codes = "DE NL RU US GB PL FI FR TR KZ SE CH NO EE LV LT AT CZ IT ES AE SG HK JP CA UA MD BG RO HU IE PT IL AM GE RS IN KR BR AU BY CY GR BE DK SK"
        n = split(codes, arr, " ")
        for (i = 1; i <= n; i++) {
            if (has_token(up, arr[i])) { print arr[i]; exit }
        }
    }'
}

# Probes exit IP and GeoIP info through an HTTP/SOCKS mixed proxy.
# Outputs tab-separated: ip<TAB>cc<TAB>country<TAB>city<TAB>isp
_subscription_geo_probe() {
    local proxy="$1"
    local timeout="${2:-4}"
    local raw out rc

    raw="$(curl -fsS --connect-timeout 3 --max-time "$timeout" -x "http://$proxy" "https://ipwho.is/" 2> /dev/null)"
    rc=$?
    if [ "$rc" -eq 0 ] && [ -n "$raw" ]; then
        out="$(printf '%s' "$raw" | jq -r '
            def clean: tostring | split("\t") | join(" ") | split("\r") | join(" ") | split("\n") | join(" ");
            if .success == true then
                [
                    (.ip // ""),
                    (.country_code // ""),
                    (.country // ""),
                    (.city // ""),
                    (.connection.isp // .isp // "")
                ] | map(clean) | join("\t")
            else empty end' 2> /dev/null || true)"
        if [ -n "$out" ]; then
            printf '%s\n' "$out"
            return 0
        fi
    elif [ "$rc" -ne 0 ] && [ "$rc" -ne 22 ]; then
        # Proxy/TLS/timeout error (anything other than HTTP >=400): node is unreachable, fail fast
        return 1
    fi

    raw="$(curl -fsS --connect-timeout 3 --max-time "$timeout" -x "http://$proxy" "http://ip-api.com/json/?fields=status,country,countryCode,city,isp,query" 2> /dev/null || true)"
    if [ -n "$raw" ]; then
        out="$(printf '%s' "$raw" | jq -r '
            def clean: tostring | split("\t") | join(" ") | split("\r") | join(" ") | split("\n") | join(" ");
            if .status == "success" then
                [
                    (.query // ""),
                    (.countryCode // ""),
                    (.country // ""),
                    (.city // ""),
                    (.isp // "")
                ] | map(clean) | join("\t")
            else empty end' 2> /dev/null || true)"
        if [ -n "$out" ]; then
            printf '%s\n' "$out"
            return 0
        fi
    fi

    raw="$(curl -fsS --connect-timeout 3 --max-time "$timeout" -x "http://$proxy" "https://api.ipify.org" 2> /dev/null | tr -d ' \t\r\n' | cut -c1-45 || true)"
    if [ -n "$raw" ]; then
        printf '%s\t\t\t\t\n' "$raw"
        return 0
    fi

    return 1
}

_subscription_probe_write_json() {
    local section="$1"
    local running="$2"
    local checked="$3"
    local total="$4"
    local nodes_ndjson="$5"
    local err_msg="$6"
    local out_file tmp_file now

    out_file="$(subscription_nodes_file "$section")"
    tmp_file="$out_file.tmp"
    now="$(date +%s 2> /dev/null || echo 0)"

    mkdir -p "$SUBSCRIPTION_CACHE_DIR"
    chmod 700 "$SUBSCRIPTION_CACHE_DIR"

    jq -s -c \
        --argjson running "$running" \
        --argjson checked "$checked" \
        --argjson total "$total" \
        --argjson checked_at "$now" \
        --arg err "$err_msg" \
        '{
            exists: true,
            running: $running,
            checked: $checked,
            total: $total,
            checked_at: $checked_at,
            error: (if $err != "" then $err else null end),
            mismatches: ([.[] | select(.match == "mismatch")] | length),
            shared_ips: (
                [.[] | select(.ip != "")]
                | group_by(.ip)
                | map(select(length > 1) | {ip: .[0].ip, country_code: .[0].country_code, nodes: map(.tag)})
            ),
            nodes: .
        }' "$nodes_ndjson" > "$tmp_file" \
        && chmod 600 "$tmp_file" && mv "$tmp_file" "$out_file" || rm -f "$tmp_file"
}

# Probes every cached node of a subscription section for real exit IP, country, and name match.
# Uses an isolated temporary sing-box instance when possible so live router traffic is unaffected,
# falling back to the running Clash API + mixed inbound if available.
subscription_check_nodes() {
    local section="$1"
    local cache sing_box_config_path probe_cfg probe_pid probe_api probe_proxy
    local live_mode=0 orig_selected="" auth_header="" clash_url=""
    local ndjson total count=0 tab
    local decoded_file line idx tag name expected_cc res ip cc country city isp match_state

    case "$section" in
    '' | */* | *..*)
        echo '{"exists":false,"running":false,"error":"Invalid section"}'
        return 1
        ;;
    esac

    cache="$(subscription_cache_file "$section")"
    if [ ! -s "$cache" ]; then
        printf '{"exists":false,"running":false,"error":"Subscription cache is empty"}\n'
        return 1
    fi

    config_get sing_box_config_path "settings" "config_path"
    [ -s "$sing_box_config_path" ] || sing_box_config_path="$(uci_get "sing-box" "main" "conffile" 2> /dev/null || true)"
    [ -s "$sing_box_config_path" ] || sing_box_config_path="/etc/sing-box/config.json"
    [ -s "$sing_box_config_path" ] || sing_box_config_path="/tmp/sing-box/config.json"
    tab="$(printf '\t')"
    ndjson="$(mktemp)"
    probe_cfg="$(mktemp)"
    probe_err_file="$(mktemp)"
    decoded_file="$(mktemp)"
    probe_pid=""
    probe_err=""
    mkdir -p "$SUBSCRIPTION_CACHE_DIR"
    chmod 700 "$SUBSCRIPTION_CACHE_DIR"
    echo $$ > "$(subscription_nodes_file "$section").pid"

    _probe_cleanup() {
        if [ -n "$probe_pid" ]; then
            kill "$probe_pid" 2> /dev/null || true
            wait "$probe_pid" 2> /dev/null || true
        fi
        if [ "$live_mode" -eq 1 ] && [ -n "$orig_selected" ] && [ -n "$clash_url" ]; then
            local p
            p="$(jq -nc --arg n "$orig_selected" '{name: $n}')"
            if [ -n "$auth_header" ]; then
                curl -fs -m 5 -X PUT "$clash_url/proxies/${section}-out" -H "$auth_header" -H 'Content-Type: application/json' -d "$p" > /dev/null 2>&1 || true
            else
                curl -fs -m 5 -X PUT "$clash_url/proxies/${section}-out" -H 'Content-Type: application/json' -d "$p" > /dev/null 2>&1 || true
            fi
        fi
        rm -f "$ndjson" "$probe_cfg" "$probe_err_file" "$decoded_file" "$(subscription_nodes_file "$section").pid"
    }
    trap '_probe_cleanup' EXIT INT TERM

    # Try Method 1: isolated sing-box on 127.0.0.1:14600 + clash_api 127.0.0.1:14690 (pure jq, no Oniguruma)
    if [ -s "$sing_box_config_path" ] && command -v sing-box > /dev/null 2>&1; then
        local mode
        for mode in copied minimal; do
            jq --arg sec "$section" --arg mode "$mode" '
                def is_digits:
                    (length > 0) and (explode | all(. >= 48 and . <= 57));
                def is_sec_node($s):
                    ((.tag // "") | startswith($s + "-") and endswith("-out") and (ltrimstr($s + "-") | rtrimstr("-out") | is_digits));
                (.outbounds // []) as $all |
                ($all | map(select(is_sec_node($sec)))) as $sec_nodes |
                ($sec_nodes | map(.tag)) as $probe_tags |
                if ($probe_tags | length) == 0 then empty else
                ([$all[] | select(.type == "direct") | .tag][0] // "direct-out") as $direct_tag |
                ([ $sec_nodes[] | .detour? // empty ] ) as $detours |
                (
                    [ $all[] | select(.type == "direct" or is_sec_node($sec) or (.tag as $t | ($detours | index($t) != null))) ]
                    | if any(.[]; .type == "direct") then . else . + [{type: "direct", tag: $direct_tag}] end
                    | if $mode == "minimal" then map(del(.domain_resolver)) else . end
                    | unique_by(.tag)
                ) as $kept_outbounds |
                (
                    if $mode == "minimal" then
                        [{tag: "probe-dns", type: "udp", server: "1.1.1.1", server_port: 53}]
                    else
                        ((.dns.servers // [])
                            | map(select((.type? // "") != "fakeip" and (.address? // "") != "fakeip"))
                            | map(del(.detour)))
                    end
                ) as $dns_servers |
                ($dns_servers | map(.tag // empty)) as $dns_tags |
                (if $mode == "minimal" then "probe-dns" else ($dns_tags[0] // "") end) as $dns_final |
                {
                    log: { level: "error" },
                    dns: (if ($dns_servers | length) > 0 then {
                        servers: $dns_servers,
                        final: $dns_final,
                        strategy: "ipv4_only"
                    } else {} end),
                    inbounds: [{
                        type: "mixed",
                        tag: "probe-in",
                        listen: "127.0.0.1",
                        listen_port: 14600
                    }],
                    outbounds: ($kept_outbounds + [{
                        type: "selector",
                        tag: "probe-out",
                        outbounds: $probe_tags,
                        default: $probe_tags[0]
                    }]),
                    route: (
                        ({
                            final: $direct_tag,
                            rules: [{ inbound: ["probe-in"], outbound: "probe-out" }]
                        })
                        + (if $mode == "minimal" then { default_domain_resolver: "probe-dns" }
                           elif .route.default_domain_resolver? then
                               (if (.route.default_domain_resolver | type) == "string" and ($dns_tags | index(.route.default_domain_resolver) != null) then
                                    { default_domain_resolver: .route.default_domain_resolver }
                                elif (.route.default_domain_resolver | type) == "object" and ($dns_tags | index(.route.default_domain_resolver.server // "") != null) then
                                    { default_domain_resolver: .route.default_domain_resolver }
                                elif $dns_final != "" then
                                    { default_domain_resolver: $dns_final }
                                else {} end)
                           else {} end)
                        + (if .route.auto_detect_interface? != null then { auto_detect_interface: .route.auto_detect_interface } else {} end)
                        + (if .route.default_interface? then { default_interface: .route.default_interface } else {} end)
                    ),
                    experimental: {
                        clash_api: {
                            external_controller: "127.0.0.1:14690"
                        }
                    }
                }
                end
            ' "$sing_box_config_path" > "$probe_cfg" 2> "$probe_err_file" || : > "$probe_cfg"

            if [ ! -s "$probe_cfg" ]; then
                probe_err="$(head -n 2 "$probe_err_file" 2> /dev/null | awk '{gsub(/\033\[[0-9;]*m/, "")}1' | tr '\n' ' ')"
                continue
            fi

            if sing-box -c "$probe_cfg" check > "$probe_err_file" 2>&1; then
                sing-box -c "$probe_cfg" run > "$probe_err_file" 2>&1 &
                probe_pid=$!
                local wait_i=0
                while [ "$wait_i" -lt 20 ]; do
                    if curl -fs -m 1 "http://127.0.0.1:14690/version" > /dev/null 2>&1; then
                        probe_api="http://127.0.0.1:14690"
                        probe_proxy="127.0.0.1:14600"
                        break
                    fi
                    if ! kill -0 "$probe_pid" 2> /dev/null; then
                        wait "$probe_pid" 2> /dev/null || true
                        probe_pid=""
                        probe_err="$(head -n 2 "$probe_err_file" 2> /dev/null | awk '{gsub(/\033\[[0-9;]*m/, "")}1' | tr '\n' ' ')"
                        break
                    fi
                    sleep 1
                    wait_i=$((wait_i + 1))
                done
                if [ -n "$probe_api" ]; then
                    break
                fi
                if [ -n "$probe_pid" ]; then
                    kill "$probe_pid" 2> /dev/null || true
                    wait "$probe_pid" 2> /dev/null || true
                    probe_pid=""
                    probe_err="probe clash_api did not respond on 127.0.0.1:14690"
                fi
            else
                probe_err="$(head -n 2 "$probe_err_file" 2> /dev/null | awk '{gsub(/\033\[[0-9;]*m/, "")}1' | tr '\n' ' ')"
            fi
        done
    else
        probe_err="sing-box config not found ($sing_box_config_path)"
    fi

    # Fallback Method 2: live Clash API + local mixed inbound for this section
    if [ -z "$probe_api" ]; then
        local mixed_en mixed_port dl_via dl_sec listen_addr enable_yacd secret_key cand_api
        config_get_bool mixed_en "$section" "mixed_proxy_enabled" 0
        config_get mixed_port "$section" "mixed_proxy_port"
        config_get_bool dl_via "settings" "download_lists_via_proxy" 0
        config_get dl_sec "settings" "download_lists_via_proxy_section"
        listen_addr="$(get_service_listen_address 2> /dev/null | tail -n 1 || echo "127.0.0.1")"
        [ -n "$listen_addr" ] || listen_addr="127.0.0.1"

        if [ "$mixed_en" -eq 1 ] && [ -n "$mixed_port" ]; then
            probe_proxy="$listen_addr:$mixed_port"
        elif [ "$dl_via" -eq 1 ] && [ "$dl_sec" = "$section" ]; then
            probe_proxy="${SB_SERVICE_MIXED_INBOUND_ADDRESS:-127.0.0.1}:${SB_SERVICE_MIXED_INBOUND_PORT:-4534}"
        fi

        if [ -n "$probe_proxy" ]; then
            config_get_bool enable_yacd "settings" "enable_yacd" 0
            config_get secret_key "settings" "yacd_secret_key"
            [ "$enable_yacd" -eq 1 ] && [ -n "$secret_key" ] && auth_header="Authorization: Bearer $secret_key"
            for cand_api in "http://${listen_addr}:${SB_CLASH_API_CONTROLLER_PORT:-9090}" "http://127.0.0.1:${SB_CLASH_API_CONTROLLER_PORT:-9090}"; do
                if [ -n "$auth_header" ]; then
                    orig_selected="$(curl -fs -m 3 -H "$auth_header" "$cand_api/proxies/${section}-out" 2> /dev/null | jq -r '.now // empty' || true)"
                else
                    orig_selected="$(curl -fs -m 3 "$cand_api/proxies/${section}-out" 2> /dev/null | jq -r '.now // empty' || true)"
                fi
                if [ -n "$orig_selected" ]; then
                    clash_url="$cand_api"
                    live_mode=1
                    probe_api="$cand_api"
                    break
                fi
            done
        fi
    fi

    if [ -z "$probe_api" ] || [ -z "$probe_proxy" ]; then
        _subscription_probe_write_json "$section" "false" "0" "0" "$ndjson" "Cannot start probe: ${probe_err:-ensure Podkop is running (or enable Mixed Proxy)}"
        cat "$(subscription_nodes_file "$section")"
        _probe_cleanup
        trap - EXIT INT TERM
        return 1
    fi

    # Pre-decode all link fragments in a single awk pass
    awk '
    BEGIN { hex = "0123456789abcdef" }
    function decode_frag(s,    n, i, c, hi, lo, code, out) {
        n = length(s); out = ""
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1)
            if (c == "%" && i + 2 <= n) {
                hi = index(hex, tolower(substr(s, i + 1, 1))) - 1
                lo = index(hex, tolower(substr(s, i + 2, 1))) - 1
                if (hi >= 0 && lo >= 0) {
                    code = hi * 16 + lo
                    if (code == 9 || code == 10 || code == 13) out = out " "
                    else if (code > 0) out = out sprintf("%c", code)
                    i += 2; continue
                }
            }
            out = out c
        }
        return out
    }
    {
        hpos = index($0, "#")
        frag = (hpos > 0) ? substr($0, hpos + 1) : ""
        print NR "\t" decode_frag(frag)
    }' "$cache" > "$decoded_file"

    total="$(wc -l < "$decoded_file" | tr -d ' ')"
    _subscription_probe_write_json "$section" "true" "0" "$total" "$ndjson" ""

    local sel_name="probe-out"
    [ "$live_mode" -eq 1 ] && sel_name="${section}-out"

    while IFS="$tab" read -r idx name; do
        tag="${section}-${idx}-out"
        expected_cc="$(_subscription_expected_country "$name")"

        local payload
        payload="$(jq -nc --arg n "$tag" '{name: $n}')"
        if [ "$live_mode" -eq 1 ] && [ -n "$auth_header" ]; then
            curl -fs -m 3 -X PUT "$probe_api/proxies/$sel_name" -H "$auth_header" -H 'Content-Type: application/json' -d "$payload" > /dev/null 2>&1 || true
        else
            curl -fs -m 3 -X PUT "$probe_api/proxies/$sel_name" -H 'Content-Type: application/json' -d "$payload" > /dev/null 2>&1 || true
        fi

        ip=""; cc=""; country=""; city=""; isp=""
        if res="$(_subscription_geo_probe "$probe_proxy" 4)"; then
            IFS="$tab" read -r ip cc country city isp << EOF
$res
EOF
        fi

        if [ -z "$ip" ]; then
            match_state="error"
        elif [ -z "$expected_cc" ] || [ -z "$cc" ]; then
            match_state="unknown"
        elif [ "$expected_cc" = "$cc" ]; then
            match_state="match"
        else
            match_state="mismatch"
        fi

        jq -nc \
            --arg tag "$tag" \
            --arg name "${name:-$tag}" \
            --arg expected_cc "$expected_cc" \
            --arg ip "$ip" \
            --arg cc "$cc" \
            --arg country "$country" \
            --arg city "$city" \
            --arg isp "$isp" \
            --arg match "$match_state" \
            '{tag:$tag,name:$name,expected_cc:$expected_cc,ip:$ip,country_code:$cc,country:$country,city:$city,isp:$isp,match:$match}' >> "$ndjson"

        count=$((count + 1))
        _subscription_probe_write_json "$section" "true" "$count" "$total" "$ndjson" ""
    done < "$decoded_file"

    _subscription_probe_write_json "$section" "false" "$count" "$total" "$ndjson" ""
    cat "$(subscription_nodes_file "$section")"

    _probe_cleanup
    trap - EXIT INT TERM
    return 0
}

# Launches subscription_check_nodes fully detached in the background for LuCI (avoids rpcd/XHR timeouts)
subscription_start_node_check() {
    local section="$1"
    local pid_file existing_pid cache total out_file now

    case "$section" in
    '' | */* | *..*)
        echo '{"started":false,"error":"Invalid section"}'
        return 1
        ;;
    esac

    cache="$(subscription_cache_file "$section")"
    if [ ! -s "$cache" ]; then
        echo '{"started":false,"error":"Subscription cache is empty"}'
        return 1
    fi

    mkdir -p "$SUBSCRIPTION_CACHE_DIR"
    chmod 700 "$SUBSCRIPTION_CACHE_DIR"
    out_file="$(subscription_nodes_file "$section")"
    pid_file="$out_file.pid"

    if [ -s "$pid_file" ]; then
        existing_pid="$(cat "$pid_file" 2> /dev/null || true)"
        if [ -n "$existing_pid" ] && [ "$existing_pid" != "starting" ] && kill -0 "$existing_pid" 2> /dev/null; then
            echo '{"started":false,"already_running":true}'
            return 0
        fi
    fi

    total="$(wc -l < "$cache" | tr -d ' ')"
    now="$(date +%s 2> /dev/null || echo 0)"
    echo "starting" > "$pid_file"
    printf '{"exists":true,"running":true,"checked":0,"total":%s,"checked_at":%s,"error":null,"mismatches":0,"shared_ips":[],"nodes":[]}\n' \
        "$total" "$now" > "$out_file"

    # Double-fork and close all inherited FDs > 2 so rpcd/uhttpd returns immediately
    (
        (
            for fd in /proc/self/fd/*; do
                fd="${fd##*/}"
                case "$fd" in '' | *[!0-9]* | 0 | 1 | 2) ;; *) eval "exec ${fd}>&-" 2> /dev/null || true ;; esac
            done
            if command -v setsid > /dev/null 2>&1; then
                exec setsid /usr/bin/podkop check_subscription_nodes "$section" < /dev/null > /dev/null 2>&1
            else
                exec /usr/bin/podkop check_subscription_nodes "$section" < /dev/null > /dev/null 2>&1
            fi
        ) &
    )

    echo '{"started":true}'
}

# Prints the latest node GeoIP/IP check JSON for LuCI
subscription_get_node_check_json() {
    local section="$1"
    local out_file pid_file existing_pid checked_at now

    case "$section" in
    '' | */* | *..*)
        echo '{"exists":false,"running":false}'
        return 0
        ;;
    esac

    out_file="$(subscription_nodes_file "$section")"
    pid_file="$out_file.pid"

    if [ -s "$out_file" ]; then
        if grep -q '"running":true' "$out_file" 2> /dev/null; then
            existing_pid="$(cat "$pid_file" 2> /dev/null || true)"
            if [ "$existing_pid" = "starting" ]; then
                checked_at="$(jq -r '.checked_at // 0' "$out_file" 2> /dev/null || echo 0)"
                now="$(date +%s 2> /dev/null || echo 0)"
                if [ $((now - checked_at)) -le 5 ]; then
                    cat "$out_file"
                    return 0
                fi
            fi
            if [ -z "$existing_pid" ] || [ "$existing_pid" = "starting" ] || ! kill -0 "$existing_pid" 2> /dev/null; then
                jq -c '.running = false | .error = (.error // "Check process stopped unexpectedly")' "$out_file" 2> /dev/null || cat "$out_file"
                return 0
            fi
        fi
        cat "$out_file"
    else
        echo '{"exists":false,"running":false}'
    fi
}
