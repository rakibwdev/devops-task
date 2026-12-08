#!/usr/bin/env bash
# system_health.sh - collect basic host health metrics, log them, and exit with a status
# suitable for monitoring tools (0 = healthy, 1 = warning, 2 = critical, 3 = usage/runtime error).
set -euo pipefail

readonly VERSION="1.0.0"

# ---- defaults (override with flags) ----
CPU_WARN=90
MEM_WARN=85
DISK_WARN=80
LOAD_WARN=""            # default: number of CPU cores
CRIT=95                 # critical level for cpu/mem/disk (never lower than the warning level)
LOG_FILE="./health_log.txt"
MAX_KB=1024             # rotate when the log exceeds this size
KEEP=5                  # number of rotated files to keep
JSON=0
QUIET=0

usage() {
  cat <<USAGE
Usage: $(basename "$0") [options]

Collects CPU, memory, disk (all mounted filesystems), load average and the top 5 processes
by memory. Appends a timestamped entry to the log file.

Options:
  --cpu N        CPU usage warning threshold in %        (default: ${CPU_WARN})
  --mem N        Memory usage warning threshold in %     (default: ${MEM_WARN})
  --disk N       Disk usage warning threshold in %       (default: ${DISK_WARN})
  --load N       1-min load average warning threshold    (default: number of cores)
  --crit N       Critical level in % for cpu/mem/disk    (default: ${CRIT})
  --log FILE     Log file path                           (default: ${LOG_FILE})
  --max-kb N     Rotate the log above N KiB              (default: ${MAX_KB})
  --keep N       Rotated log files to keep               (default: ${KEEP})
  --json         Output (and log) a JSON object per run instead of text
  -q, --quiet    Do not print to stdout (still logs); handy for cron
  -h, --help     Show this help
  -v, --version  Show version

Environment:
  HEALTH_WEBHOOK_URL  If set, a Slack/Discord-compatible alert is POSTed on warning/critical.

Exit codes: 0 healthy, 1 warning, 2 critical, 3 usage or runtime error.

Examples:
  $(basename "$0") --disk 80 --cpu 90 --mem 85
  $(basename "$0") --json --log /var/log/system_health.log
USAGE
}

die() {
  echo "[ERROR] $*" >&2
  exit 3
}

is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

need_value() { # flag value
  [ -n "${2:-}" ] || die "option $1 requires a value (see --help)"
}

need_uint() { # flag value
  need_value "$1" "${2:-}"
  is_uint "$2" || die "option $1 expects a non-negative integer, got '$2'"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --cpu) need_uint "$1" "${2:-}"; CPU_WARN=$2; shift 2 ;;
    --mem) need_uint "$1" "${2:-}"; MEM_WARN=$2; shift 2 ;;
    --disk) need_uint "$1" "${2:-}"; DISK_WARN=$2; shift 2 ;;
    --load) need_uint "$1" "${2:-}"; LOAD_WARN=$2; shift 2 ;;
    --crit) need_uint "$1" "${2:-}"; CRIT=$2; shift 2 ;;
    --max-kb) need_uint "$1" "${2:-}"; MAX_KB=$2; shift 2 ;;
    --keep) need_uint "$1" "${2:-}"; KEEP=$2; shift 2 ;;
    --log) need_value "$1" "${2:-}"; LOG_FILE=$2; shift 2 ;;
    --json) JSON=1; shift ;;
    -q | --quiet) QUIET=1; shift ;;
    -h | --help) usage; exit 0 ;;
    -v | --version) echo "$VERSION"; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

[ -r /proc/stat ] && [ -r /proc/meminfo ] || die "/proc is not readable; Linux only"
command -v df >/dev/null 2>&1 || die "df not found"
command -v ps >/dev/null 2>&1 || die "ps not found"

CORES=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
[ -n "$LOAD_WARN" ] || LOAD_WARN=$CORES
KEEP=$((KEEP < 1 ? 1 : KEEP))

# ---- helpers ----
gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }

max_of() { # integer max
  if [ "$1" -ge "$2" ]; then echo "$1"; else echo "$2"; fi
}

json_escape() {
  # Escape backslash, quote and control characters for safe embedding in JSON strings.
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' | tr -d '\000-\037'
}

STATUS=0
MSGS=()

raise() { # new level
  if [ "$1" -gt "$STATUS" ]; then
    STATUS=$1
  fi
}

check() { # label value warn crit
  if gt "$2" "$4"; then
    MSGS+=("[CRITICAL] $1 is $2 (critical above $4)")
    raise 2
  elif gt "$2" "$3"; then
    MSGS+=("[WARNING] $1 is $2 (warning above $3)")
    raise 1
  fi
}

# ---- collectors ----
cpu_usage() {
  # Two samples of /proc/stat one second apart => real utilisation, not since-boot average.
  local u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2
  read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ </proc/stat
  sleep 1
  read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ </proc/stat
  local total=$(((u2 + n2 + s2 + i2 + w2 + q2 + sq2 + st2) - (u1 + n1 + s1 + i1 + w1 + q1 + sq1 + st1)))
  local idle=$(((i2 + w2) - (i1 + w1)))
  if [ "$total" -le 0 ]; then
    echo "0.0"
  else
    awk -v t="$total" -v i="$idle" 'BEGIN { printf "%.1f", (t - i) * 100 / t }'
  fi
}

mem_usage() {
  awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2}
       END { if (t > 0) printf "%.1f %d %d\n", (t-a)*100/t, (t-a)/1024, t/1024; else print "0.0 0 0" }' /proc/meminfo
}

collect() {
  TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  HOST=$(hostname)
  CPU=$(cpu_usage)
  read -r MEM MEM_USED_MB MEM_TOTAL_MB < <(mem_usage)
  read -r L1 L5 L15 _ < /proc/loadavg

  CRIT_CPU=$(max_of "$CRIT" "$CPU_WARN")
  CRIT_MEM=$(max_of "$CRIT" "$MEM_WARN")
  CRIT_DISK=$(max_of "$CRIT" "$DISK_WARN")
  CRIT_LOAD=$((LOAD_WARN * 2))

  check "CPU usage %" "$CPU" "$CPU_WARN" "$CRIT_CPU"
  check "Memory usage %" "$MEM" "$MEM_WARN" "$CRIT_MEM"
  check "Load average (1m)" "$L1" "$LOAD_WARN" "$CRIT_LOAD"

  DISKS=()
  local pct mount
  # Real filesystems only; every mount point is checked.
  while read -r pct mount; do
    pct=${pct%\%}
    [ -n "$mount" ] || continue
    DISKS+=("${pct}|${mount}")
    check "Disk usage % on ${mount}" "$pct" "$DISK_WARN" "$CRIT_DISK"
  done < <(df --output=pcent,target -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | tail -n +2)

  TOP=()
  local pid comm pmem
  while read -r pid comm pmem; do
    TOP+=("${pid}|${comm}|${pmem}")
  done < <(ps -eo pid=,comm=,%mem= --sort=-%mem | awk 'NR <= 5')
}

# ---- formatting ----
format_text() {
  echo "=== ${TS} ${HOST} ==="
  echo "CPU: ${CPU}%  MEM: ${MEM}% (${MEM_USED_MB}/${MEM_TOTAL_MB} MiB)  LOAD: ${L1} ${L5} ${L15} (cores: ${CORES})"
  echo "DISK:"
  local d
  for d in "${DISKS[@]+"${DISKS[@]}"}"; do
    echo "  ${d%%|*}%  ${d#*|}"
  done
  echo "TOP 5 BY MEMORY:"
  local t pid rest comm pmem
  for t in "${TOP[@]+"${TOP[@]}"}"; do
    pid=${t%%|*}; rest=${t#*|}; comm=${rest%%|*}; pmem=${rest#*|}
    echo "  pid=${pid} ${comm} ${pmem}%"
  done
  local m
  for m in "${MSGS[@]+"${MSGS[@]}"}"; do
    echo "$m"
  done
  case $STATUS in
    0) echo "STATUS: HEALTHY" ;;
    1) echo "STATUS: WARNING" ;;
    *) echo "STATUS: CRITICAL" ;;
  esac
}

format_json() {
  local names=(healthy warning critical)
  local out first d t pid rest comm pmem m
  out="{\"timestamp\":\"${TS}\",\"host\":\"$(json_escape "$HOST")\",\"status\":\"${names[$STATUS]}\",\"exit_code\":${STATUS},"
  out+="\"cpu_percent\":${CPU},\"memory_percent\":${MEM},\"memory_used_mb\":${MEM_USED_MB},\"memory_total_mb\":${MEM_TOTAL_MB},"
  out+="\"load\":{\"1m\":${L1},\"5m\":${L5},\"15m\":${L15},\"cores\":${CORES}},\"disks\":["
  first=1
  for d in "${DISKS[@]+"${DISKS[@]}"}"; do
    [ "$first" -eq 1 ] || out+=","
    first=0
    out+="{\"mount\":\"$(json_escape "${d#*|}")\",\"used_percent\":${d%%|*}}"
  done
  out+="],\"top_memory_processes\":["
  first=1
  for t in "${TOP[@]+"${TOP[@]}"}"; do
    pid=${t%%|*}; rest=${t#*|}; comm=${rest%%|*}; pmem=${rest#*|}
    [ "$first" -eq 1 ] || out+=","
    first=0
    out+="{\"pid\":${pid},\"command\":\"$(json_escape "$comm")\",\"memory_percent\":${pmem}}"
  done
  out+="],\"alerts\":["
  first=1
  for m in "${MSGS[@]+"${MSGS[@]}"}"; do
    [ "$first" -eq 1 ] || out+=","
    first=0
    out+="\"$(json_escape "$m")\""
  done
  out+="]}"
  echo "$out"
}

# ---- log rotation ----
rotate_log() {
  [ -f "$LOG_FILE" ] || return 0
  local size i
  size=$(stat -c %s "$LOG_FILE")
  if [ "$size" -ge $((MAX_KB * 1024)) ]; then
    for ((i = KEEP - 1; i >= 1; i--)); do
      if [ -f "${LOG_FILE}.${i}" ]; then
        mv -f "${LOG_FILE}.${i}" "${LOG_FILE}.$((i + 1))"
      fi
    done
    mv -f "$LOG_FILE" "${LOG_FILE}.1"
  fi
}

notify() {
  [ -n "${HEALTH_WEBHOOK_URL:-}" ] || return 0
  [ "$STATUS" -gt 0 ] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  local text
  text="$(json_escape "system_health on ${HOST}: $(printf '%s; ' "${MSGS[@]}")")"
  # "text" is read by Slack, "content" by Discord.
  curl -fsS -m 10 -X POST -H 'Content-Type: application/json' \
    -d "{\"text\":\"${text}\",\"content\":\"${text}\"}" "$HEALTH_WEBHOOK_URL" >/dev/null || \
    echo "[ERROR] webhook notification failed" >&2
}

# ---- main ----
collect

if [ "$JSON" -eq 1 ]; then
  OUTPUT=$(format_json)
else
  OUTPUT=$(format_text)
fi

log_dir=$(dirname "$LOG_FILE")
if [ -d "$log_dir" ] && [ -w "$log_dir" ]; then
  rotate_log
  printf '%s\n' "$OUTPUT" >>"$LOG_FILE" || die "cannot write to ${LOG_FILE}"
else
  die "log directory ${log_dir} does not exist or is not writable"
fi

if [ "$QUIET" -eq 0 ]; then
  printf '%s\n' "$OUTPUT"
fi

notify
exit "$STATUS"
