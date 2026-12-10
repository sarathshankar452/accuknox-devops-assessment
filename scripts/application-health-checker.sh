#!/usr/bin/env bash
#
# application-health-checker.sh - checks whether a web application is UP or DOWN.
# For every check it prints and logs: timestamp, URL, HTTP status code, response time, UP/DOWN.
#
# UP   = the HTTP status code is in the "good" list (default: 2xx and 3xx)
# DOWN = any other status code, a timeout, a refused connection, a DNS or TLS failure
#
# Exit codes: 0 = every check was UP, 1 = at least one check was DOWN, 2 = bad usage

set -u -o pipefail

URL=""
INTERVAL=0                      # seconds between checks (0 = check once)
COUNT=1                         # number of checks (0 = forever when interval > 0)
TIMEOUT=10                      # seconds before a request is given up
LOG_FILE="./app-health.log"
EXPECTED="2xx,3xx"              # comma list: exact codes (200) or classes (2xx)
INSECURE=0                      # 1 = accept self-signed certificates (curl -k)

usage() {
    cat <<USAGE
Usage: $0 -u URL [options]
  -u URL    application URL to check (required), e.g. http://localhost:4499
  -i SEC    wait SEC seconds between checks (default: check once)
  -n NUM    number of checks; 0 = forever (default: 1, or forever if -i is given without -n)
  -t SEC    timeout per request in seconds (default $TIMEOUT)
  -l FILE   log file (default $LOG_FILE)
  -e LIST   status codes counted as UP, e.g. "200,301" or "2xx" (default $EXPECTED)
  -k        accept self-signed TLS certificates
  -h        show this help
USAGE
}

COUNT_SET=0
while getopts ":u:i:n:t:l:e:kh" opt; do
    case "$opt" in
        u) URL="$OPTARG" ;;
        i) INTERVAL="$OPTARG" ;;
        n) COUNT="$OPTARG"; COUNT_SET=1 ;;
        t) TIMEOUT="$OPTARG" ;;
        l) LOG_FILE="$OPTARG" ;;
        e) EXPECTED="$OPTARG" ;;
        k) INSECURE=1 ;;
        h) usage; exit 0 ;;
        :) echo "Option -$OPTARG needs a value" >&2; usage >&2; exit 2 ;;
        *) echo "Unknown option -$OPTARG" >&2; usage >&2; exit 2 ;;
    esac
done

# ---------- Validation ----------
command -v curl >/dev/null 2>&1 || { echo "ERROR: curl is not installed" >&2; exit 2; }
[ -n "$URL" ] || { echo "ERROR: -u URL is required" >&2; usage >&2; exit 2; }
case "$URL" in
    http://*|https://*) ;;
    *) echo "ERROR: URL must start with http:// or https://" >&2; exit 2 ;;
esac
for v in INTERVAL COUNT TIMEOUT; do
    [[ "${!v}" =~ ^[0-9]+$ ]] || { echo "ERROR: $v must be a whole number" >&2; exit 2; }
done
[ "$TIMEOUT" -gt 0 ] || { echo "ERROR: timeout must be greater than 0" >&2; exit 2; }
# "-i 5" with no "-n" means "keep checking every 5 seconds"
if [ "$INTERVAL" -gt 0 ] && [ "$COUNT_SET" -eq 0 ]; then COUNT=0; fi

log_dir="$(dirname "$LOG_FILE")"
mkdir -p "$log_dir" 2>/dev/null && touch "$LOG_FILE" 2>/dev/null \
    || { echo "ERROR: cannot write to log file '$LOG_FILE'" >&2; exit 2; }

# ---------- Helpers ----------
is_expected() {          # is_expected 204  -> true if 204 matches the EXPECTED list
    local code="$1" item
    IFS=',' read -ra items <<< "$EXPECTED"
    for item in "${items[@]}"; do
        item="${item// /}"
        if [[ "$item" =~ ^[0-9]xx$ ]]; then
            [ "${code:0:1}" = "${item:0:1}" ] && return 0
        else
            [ "$code" = "$item" ] && return 0
        fi
    done
    return 1
}

curl_reason() {          # turn a curl exit code into a plain-English reason
    case "$1" in
        6)  echo "DNS lookup failed (unknown host)" ;;
        7)  echo "connection refused or host unreachable" ;;
        28) echo "timed out after ${TIMEOUT}s" ;;
        35|51|58|60) echo "TLS/SSL problem (try -k for self-signed certificates)" ;;
        52) echo "server returned an empty reply" ;;
        56) echo "connection reset by server" ;;
        *)  echo "curl error code $1" ;;
    esac
}

check_once() {
    local ts out rc code time_s reason status curl_opts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    curl_opts=(-s -o /dev/null --max-time "$TIMEOUT" --connect-timeout "$TIMEOUT" -w '%{http_code} %{time_total}')
    [ "$INSECURE" -eq 1 ] && curl_opts+=(-k)

    out="$(curl "${curl_opts[@]}" "$URL" 2>/dev/null)"
    rc=$?
    code="${out%% *}"
    time_s="${out##* }"
    [ -n "$time_s" ] || time_s="0"
    local ms
    ms="$(awk -v t="$time_s" 'BEGIN { printf "%d", t * 1000 }')"

    if [ "$rc" -ne 0 ]; then
        status="DOWN"; reason="$(curl_reason "$rc")"; code="000"
    elif is_expected "$code"; then
        status="UP";   reason="status $code is healthy"
    else
        status="DOWN"; reason="unexpected HTTP status $code"
    fi

    local line="$ts | $status | $URL | HTTP $code | ${ms}ms | $reason"
    echo "$line"
    echo "$line" >> "$LOG_FILE"
    [ "$status" = "UP" ]
}

# ---------- Main ----------
trap 'echo; echo "Stopped. Summary: $total checks, $failed DOWN"; [ "$failed" -eq 0 ] && exit 0 || exit 1' INT TERM

total=0
failed=0
while true; do
    total=$((total + 1))
    check_once || failed=$((failed + 1))
    if [ "$COUNT" -gt 0 ] && [ "$total" -ge "$COUNT" ]; then break; fi
    [ "$INTERVAL" -gt 0 ] || break
    sleep "$INTERVAL"
done

echo "Summary: $total check(s), $((total - failed)) UP, $failed DOWN. Log: $LOG_FILE"
[ "$failed" -eq 0 ]
