#!/bin/sh
# check-site.sh: open one URL through every node of a section and compare the answers.
#
# Use it to find out on which nodes a service (for example Gemini) is available. It pins each node in the
# section's selector through the Clash API, requests the URL through the local mixed inbound
# (127.0.0.1:4534) and prints the HTTP code, the final URL and the page title. The previous selection is
# restored at the end (also on Ctrl+C).
#
# Run it ON THE ROUTER. Requirements: curl, jq, and the local mixed inbound, which exists only when
# "download_lists_via_proxy" is enabled in Settings with the section chosen in "download_lists_via_proxy_section".
#
# Usage: sh check-site.sh [options]
#   -s SECTION   section name (default: main)
#   -u URL       page to open (default: https://gemini.google.com/app); "none" skips the page check
#   -r NODE_TAG  reference node known to work, e.g. main-12-out; the others are compared with it
#   -n "TAGS"    only these nodes, space separated (default: every node of <section>-urltest-out)
#   -l FILE      links cache to show node names (gangway: /etc/gangway/subscriptions/<section>.links,
#                podkop add-on: /etc/podkop/subscriptions/<section>.links)
#   -a API       Clash API base URL (default: auto-detected from podkop/lan/127.0.0.1:9090)
#   -S SECRET    Clash API Bearer secret (default: auto-read from podkop.settings.yacd_secret_key)
#   -p PROXY     local mixed proxy (default: http://127.0.0.1:4534)
#   -t SECONDS   timeout per node (default: 15)
#   -c COOKIE    Cookie header value to send (for example a consent cookie copied from your browser)
#   -i IP_URL    also ask this URL for the exit IP of every node; it must answer with the bare address, for
#                example https://api.ipify.org (a third-party service: it sees the exit IPs of your nodes)
#   -k N         with -i: ask N times per node, each on a new connection (default: 1). Shows whether a node
#                always leaves from the same IP or rotates; the last lines list the IPs shared by several nodes
#   -h           this help
#
# Exit IPs: to answer "does this node always leave from one IP, and do several nodes share it?" use
#   sh check-site.sh -u none -i https://api.ipify.org -k 3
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
PROXY="http://127.0.0.1:4534"
TIMEOUT=15
REF=""
NODES=""
LINKS=""
COOKIE=""
IPURL=""
REPEAT=1

while getopts "s:u:a:S:p:t:r:n:l:c:i:k:h" opt; do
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
    h)
        sed -n '2,36p' "$0"
        exit 0
        ;;
    *) exit 2 ;;
    esac
done

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

command -v curl > /dev/null 2>&1 || die "curl is required"
command -v jq > /dev/null 2>&1 || die "jq is required"
case "$REPEAT" in '' | *[!0-9]* | 0) die "-k needs a positive number" ;; esac
[ "$URL" != "none" ] || [ -n "$IPURL" ] || die "nothing to do: -u none needs -i"

if [ "$SECRET_SET" -eq 0 ] && command -v uci > /dev/null 2>&1; then
    yacd_enabled="$(uci -q get podkop.settings.enable_yacd 2> /dev/null || true)"
    if [ "$yacd_enabled" = "1" ]; then
        SECRET="$(uci -q get podkop.settings.yacd_secret_key 2> /dev/null || true)"
    fi
fi

if [ -z "$API" ]; then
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

# Prints a percent-decoded copy of $1. Portable: awk turns %XX into octal escapes that printf '%b' understands
# in every shell (the \xHH escape is missing in some).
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

# Name of the node (the fragment of its link) from line N of the links cache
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

# Requests the page through the proxy; prints "code|final-url-without-query|title|size"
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

# Asks the IP echo URL REPEAT times (a new connection each time); prints the distinct answers, comma separated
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

signature() { # drop the size: it differs between nodes even for identical pages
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

if [ "$URL" != "none" ]; then
    printf 'URL: %s   (section %s, timeout %ss)\n\n' "$URL" "$SECTION" "$TIMEOUT"
else
    printf 'Exit IPs   (section %s, %s request(s) per node, timeout %ss)\n\n' "$SECTION" "$REPEAT" "$TIMEOUT"
fi
if [ "$URL" != "none" ]; then
    printf '%-14s %-5s %-34s %-24s %-8s %-18s %s\n' "NODE" "CODE" "FINAL URL" "TITLE" "SIZE" "EXIT IP(S)" "NAME / VERDICT"
else
    printf '%-14s %-40s %s\n' "NODE" "EXIT IP(S)" "NAME"
fi

for tag in $NODES; do
    api_select "$tag"
    sleep 1
    ips=""
    if [ -n "$IPURL" ]; then
        ips="$(exit_ips)"
        for one in $(printf '%s' "$ips" | tr ',' ' '); do
            [ "$one" = "?" ] || printf '%s %s\n' "$one" "$tag" >> "$IPLIST"
        done
    fi
    if [ "$URL" = "none" ]; then
        printf '%-14s %-40s %s\n' "$tag" "$ips" "$(node_name "$tag")"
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
        "$(printf '%s' "$title" | cut -c1-24)" "${size:-0}" "$ips" "$verdict" "$(node_name "$tag")"
done

if [ -n "$IPURL" ]; then
    printf '\nExit IPs shared by several nodes (choosing between them does not change the exit):\n'
    shared="$(awk '{ nodes[$1] = nodes[$1] " " $2; n[$1]++ } END { for (ip in nodes) if (n[ip] > 1) print "  " ip ":" nodes[ip] }' "$IPLIST" | sort)"
    if [ -n "$shared" ]; then printf '%s\n' "$shared"; else printf '  none\n'; fi
    printf 'Distinct exit IPs seen: %s\n' "$(cut -d' ' -f1 "$IPLIST" | sort -u | wc -l | tr -d ' ')"
fi

printf '\nSelection restored to %s.\n' "$ORIGINAL"
