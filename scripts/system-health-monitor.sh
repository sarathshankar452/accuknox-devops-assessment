#!/usr/bin/env bash
#
# system-health-monitor.sh - checks CPU, memory, disk and processes on a Linux machine.
# Prints a report, writes timestamped lines to a log file, and raises an ALERT
# when a metric is above its threshold.
#
# Exit codes: 0 = all healthy, 1 = at least one ALERT, 2 = script error / bad usage

set -u -o pipefail

# ---------- Settings (override with environment variables or options) ----------
CPU_THRESHOLD="${CPU_THRESHOLD:-80}"        # percent
MEM_THRESHOLD="${MEM_THRESHOLD:-80}"        # percent
DISK_THRESHOLD="${DISK_THRESHOLD:-80}"      # percent
PROC_THRESHOLD="${PROC_THRESHOLD:-500}"     # maximum number of running processes
DISK_PATH="${DISK_PATH:-/}"                 # file system to check
LOG_FILE="${LOG_FILE:-./system-health.log}" # where to save the log
INTERVAL="${INTERVAL:-0}"                   # seconds between checks (0 = run once)
COUNT="${COUNT:-0}"                         # number of checks when INTERVAL > 0 (0 = forever)

usage() {
    cat <<USAGE
Usage: $0 [options]
  -c PCT    CPU threshold in percent      (default $CPU_THRESHOLD)
  -m PCT    memory threshold in percent   (default $MEM_THRESHOLD)
  -d PCT    disk threshold in percent     (default $DISK_THRESHOLD)
  -p NUM    maximum process count         (default $PROC_THRESHOLD)
  -P PATH   file system path to check     (default $DISK_PATH)
  -l FILE   log file                      (default $LOG_FILE)
  -i SEC    repeat every SEC seconds      (default: run once)
  -n NUM    stop after NUM checks when -i is used (default: forever)
  -h        show this help
USAGE
}

while getopts ":c:m:d:p:P:l:i:n:h" opt; do
    case "$opt" in
        c) CPU_THRESHOLD="$OPTARG" ;;
        m) MEM_THRESHOLD="$OPTARG" ;;
        d) DISK_THRESHOLD="$OPTARG" ;;
        p) PROC_THRESHOLD="$OPTARG" ;;
        P) DISK_PATH="$OPTARG" ;;
        l) LOG_FILE="$OPTARG" ;;
        i) INTERVAL="$OPTARG" ;;
        n) COUNT="$OPTARG" ;;
        h) usage; exit 0 ;;
        :) echo "Option -$OPTARG needs a value" >&2; usage >&2; exit 2 ;;
        *) echo "Unknown option -$OPTARG" >&2; usage >&2; exit 2 ;;
    esac
done

# ---------- Helpers ----------
timestamp() { date '+%Y-%m-%d %H:%M:%S'; }

# Write a line to the screen and to the log file.
log() {
    local level="$1"; shift
    local line
    line="$(timestamp) [$level] $*"
    echo "$line"
    echo "$line" >> "$LOG_FILE" 2>/dev/null || true
}

die() { echo "$(timestamp) [ERROR] $*" >&2; exit 2; }

is_number() { [[ "$1" =~ ^[0-9]+$ ]]; }

# ---------- Validation ----------
for v in CPU_THRESHOLD MEM_THRESHOLD DISK_THRESHOLD PROC_THRESHOLD INTERVAL COUNT; do
    is_number "${!v}" || die "$v must be a whole number, got '${!v}'"
done
[ -r /proc/stat ] && [ -r /proc/meminfo ] || die "/proc/stat or /proc/meminfo not readable (is this Linux?)"
[ -d "$DISK_PATH" ] || die "Disk path '$DISK_PATH' does not exist"
command -v df >/dev/null 2>&1 || die "'df' command not found"
command -v ps >/dev/null 2>&1 || die "'ps' command not found"

log_dir="$(dirname "$LOG_FILE")"
mkdir -p "$log_dir" 2>/dev/null || die "Cannot create log directory '$log_dir'"
touch "$LOG_FILE" 2>/dev/null || die "Cannot write to log file '$LOG_FILE'"

# ---------- Metric functions (each prints a whole number percentage) ----------

# CPU: read /proc/stat twice, 1 second apart, and compare busy time with total time.
get_cpu_usage() {
    local cpu user nice system idle iowait irq softirq steal rest
    local idle1 total1 idle2 total2
    read -r cpu user nice system idle iowait irq softirq steal rest < /proc/stat || return 1
    idle1=$((idle + iowait)); total1=$((user + nice + system + idle + iowait + irq + softirq + steal))
    sleep 1
    read -r cpu user nice system idle iowait irq softirq steal rest < /proc/stat || return 1
    idle2=$((idle + iowait)); total2=$((user + nice + system + idle + iowait + irq + softirq + steal))
    local dt=$((total2 - total1)) di=$((idle2 - idle1))
    [ "$dt" -gt 0 ] || { echo 0; return 0; }
    echo $(( (100 * (dt - di)) / dt ))
}

# Memory: used = (MemTotal - MemAvailable) / MemTotal
get_mem_usage() {
    awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2}
         END { if (t > 0) printf "%d", ((t - a) * 100) / t; else exit 1 }' /proc/meminfo
}

# Disk: the "Use%" column of df for the chosen path, without the % sign.
get_disk_usage() {
    df -P "$DISK_PATH" | awk 'NR==2 {gsub("%","",$5); print $5}'
}

get_proc_count() { ps -e --no-headers | wc -l; }

# ---------- One complete health check ----------
alerts=0

check_metric() {   # name value threshold unit
    local name="$1" value="$2" threshold="$3" unit="$4"
    if [ "$value" -gt "$threshold" ]; then
        log "ALERT" "$name is ${value}${unit}, above the threshold of ${threshold}${unit}"
        alerts=$((alerts + 1))
    else
        log "OK" "$name is ${value}${unit} (threshold ${threshold}${unit})"
    fi
}

run_check() {
    alerts=0
    local cpu mem disk procs zombies

    log "INFO" "===== System health check on $(hostname) ====="
    log "INFO" "Uptime: $(uptime -p 2>/dev/null || uptime)"

    cpu="$(get_cpu_usage)"       || { log "ERROR" "Could not read CPU usage"; return 2; }
    mem="$(get_mem_usage)"       || { log "ERROR" "Could not read memory usage"; return 2; }
    disk="$(get_disk_usage)"     || { log "ERROR" "Could not read disk usage for $DISK_PATH"; return 2; }
    procs="$(get_proc_count)"    || { log "ERROR" "Could not count processes"; return 2; }
    is_number "$disk" || { log "ERROR" "Unexpected disk value '$disk'"; return 2; }

    check_metric "CPU usage"             "$cpu"   "$CPU_THRESHOLD"  "%"
    check_metric "Memory usage"          "$mem"   "$MEM_THRESHOLD"  "%"
    check_metric "Disk usage ($DISK_PATH)" "$disk" "$DISK_THRESHOLD" "%"
    check_metric "Running processes"     "$procs" "$PROC_THRESHOLD" ""

    zombies="$(ps -eo stat --no-headers | grep -c '^Z' || true)"
    log "INFO" "Zombie processes: $zombies"

    log "INFO" "Top 5 processes by CPU:"
    ps -eo pid,user,%cpu,%mem,comm --sort=-%cpu --no-headers | head -5 | while read -r line; do
        log "INFO" "   $line"
    done

    if [ "$alerts" -gt 0 ]; then
        log "SUMMARY" "$alerts ALERT(S) raised"
        return 1
    fi
    log "SUMMARY" "System healthy"
    return 0
}

# ---------- Main ----------
trap 'echo; log "INFO" "Stopped by user"; exit 0' INT TERM

if [ "$INTERVAL" -eq 0 ]; then
    run_check
    exit $?
fi

runs=0
worst=0
while true; do
    run_check
    rc=$?
    [ "$rc" -gt "$worst" ] && worst=$rc
    runs=$((runs + 1))
    if [ "$COUNT" -gt 0 ] && [ "$runs" -ge "$COUNT" ]; then break; fi
    sleep "$INTERVAL"
done
exit "$worst"
