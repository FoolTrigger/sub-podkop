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
# Sets SUBSCRIPTION_LAST_USERINFO from the response header if present.
# Arguments: url, output file, hwid (may be empty), user agent, timeout, proxy address (may be empty)
_subscription_download() {
    local url="$1"
    local output="$2"
    local hwid="$3"
    local user_agent="$4"
    local timeout="$5"
    local proxy="$6"

    local error_file headers_file status
    error_file="$output.err"
    headers_file="$output.hdr"
    SUBSCRIPTION_LAST_USERINFO=""

    set -- -fsSL --connect-timeout 8 --max-time "$timeout" -A "$user_agent" -D "$headers_file" -o "$output"
    if [ -n "$hwid" ]; then
        set -- "$@" -H "x-hwid: $hwid" -H "x-device-os: ${SUBSCRIPTION_DEVICE_OS:-OpenWrt}" \
            -H "x-ver-os: ${SUBSCRIPTION_OS_VERSION:-OpenWrt}" -H "x-device-model: ${SUBSCRIPTION_DEVICE_MODEL:-router}"
    fi
    [ -n "$proxy" ] && set -- "$@" -x "http://$proxy"

    curl "$@" -- "$url" 2> "$error_file"
    status=$?

    if [ "$status" -eq 0 ] && [ -s "$headers_file" ]; then
        SUBSCRIPTION_LAST_USERINFO="$(tr -d '\r' < "$headers_file" | grep -i '^subscription-userinfo:' | tail -n 1 | sed 's/^[^:]*:[[:space:]]*//')"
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

# Writes section metadata (.info) atomically from SUBSCRIPTION_LAST_USERINFO and counts
_subscription_write_info() {
    local section="$1"
    local node_count="$2"
    local total_nodes="$3"
    local info info_tmp now upload download total expire has_userinfo

    info="$(subscription_info_file "$section")"
    info_tmp="$info.tmp"
    now="$(date +%s 2> /dev/null || echo 0)"
    upload=0
    download=0
    total=0
    expire=0
    has_userinfo=false

    if [ -n "$SUBSCRIPTION_LAST_USERINFO" ]; then
        eval "$(printf '%s' "$SUBSCRIPTION_LAST_USERINFO" | awk -F';' '
            {
                for (i = 1; i <= NF; i++) {
                    gsub(/^[ \t]+|[ \t]+$/, "", $i)
                    eq = index($i, "=")
                    if (eq > 1) {
                        k = tolower(substr($i, 1, eq - 1))
                        v = substr($i, eq + 1)
                        gsub(/[^0-9]/, "", v)
                        if (v != "" && (k == "upload" || k == "download" || k == "total" || k == "expire")) {
                            printf "%s=%s\n", k, v
                            found = 1
                        }
                    }
                }
                if (found) printf "has_userinfo=true\n"
            }')"
    fi

    mkdir -p "$SUBSCRIPTION_CACHE_DIR"
    chmod 700 "$SUBSCRIPTION_CACHE_DIR"
    printf '{"exists":true,"updated_at":%s,"node_count":%s,"total_nodes":%s,"has_userinfo":%s,"upload":%s,"download":%s,"total":%s,"expire":%s}\n' \
        "$now" "$node_count" "$total_nodes" "$has_userinfo" "$upload" "$download" "$total" "$expire" > "$info_tmp" \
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

    local attempt error downloaded=1
    for attempt in "$proxy_address" ""; do
        [ -z "$attempt" ] && [ -n "$proxy_address" ] && log "Retrying the subscription of $section without proxy" "debug"
        : > "$raw"
        error="$(_subscription_download "$url" "$raw" "$hwid" "$user_agent" "$timeout" "$attempt")"
        if [ -s "$raw" ]; then
            downloaded=0
            break
        fi
        log "Cannot download the subscription of $section: ${error:-empty response}" "warn"
        [ -z "$proxy_address" ] && break
    done

    if [ "$downloaded" -ne 0 ]; then
        rm -f "$raw" "$links"
        return 1
    fi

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
            [ -s "$raw" ] && _subscription_extract_links "$raw" | _subscription_filter_links > "$links"
        fi
    fi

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

    _subscription_write_info "$section" "$count" "$total"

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
