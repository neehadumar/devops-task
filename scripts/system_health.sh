#!/usr/bin/env bash
#
# system_health.sh - lightweight host health check for Linux servers.
#
# Collects CPU, memory, per-filesystem disk usage, load average and the top 5
# processes by memory; appends a timestamped entry to a log file (text or
# JSON lines); prints [WARNING]/[CRITICAL] lines when thresholds are crossed;
# and exits with a monitoring-friendly status code.
#
# Exit codes (Nagios/Icinga compatible):
#   0 = healthy   1 = warning   2 = critical   3 = unknown (bad usage / error)
#
# Optional: export HEALTH_WEBHOOK_URL=<Slack or Discord webhook> to receive a
# notification whenever the status is warning or critical.

set -euo pipefail
shopt -s inherit_errexit  # keep set -e active inside $(...) as well

readonly SCRIPT_NAME="${0##*/}"
readonly VERSION="1.0.0"

readonly EXIT_OK=0
readonly EXIT_WARNING=1
readonly EXIT_CRITICAL=2
readonly EXIT_UNKNOWN=3

# ----------------------------------------------------------------- defaults --
CPU_WARN=90;  CPU_CRIT=95
MEM_WARN=85;  MEM_CRIT=95
DISK_WARN=80; DISK_CRIT=90
LOG_FILE="${HEALTH_LOG_FILE:-./health_log.txt}"
MAX_LOG_BYTES=$((1024 * 1024))   # rotate at 1 MiB
KEEP_LOGS=5                      # keep health_log.txt.1 .. .5
CPU_SAMPLE_SECONDS=1
OUTPUT_JSON=false
QUIET=false
WEBHOOK_URL="${HEALTH_WEBHOOK_URL:-}"

# Pseudo/virtual filesystems that are never interesting for capacity alerts.
readonly EXCLUDED_FS_TYPES="tmpfs,devtmpfs,overlay,squashfs,proc,sysfs,cgroup,cgroup2,devpts,mqueue,debugfs,tracefs,securityfs,pstore,bpf,configfs,fusectl,hugetlbfs,autofs,nsfs,efivarfs,ramfs"

usage() {
  cat <<EOF
Usage: ${SCRIPT_NAME} [options]

Collect host health metrics, log them and alert on thresholds.

Thresholds (percent, integers 1-100):
  --cpu N            CPU usage warning threshold          (default: ${CPU_WARN})
  --mem N            Memory usage warning threshold       (default: ${MEM_WARN})
  --disk N           Disk usage warning threshold, any FS (default: ${DISK_WARN})
  --cpu-crit N       CPU usage critical threshold         (default: ${CPU_CRIT})
  --mem-crit N       Memory usage critical threshold      (default: ${MEM_CRIT})
  --disk-crit N      Disk usage critical threshold        (default: ${DISK_CRIT})

Output:
  --json             Print and log the result as a single JSON object (JSON Lines)
  --log-file PATH    Log file to append to (default: ${LOG_FILE}; env HEALTH_LOG_FILE)
  --max-log-size N   Rotate the log when it exceeds N bytes (default: ${MAX_LOG_BYTES})
  --keep N           Number of rotated logs to keep (default: ${KEEP_LOGS})
  --quiet            Only print [WARNING]/[CRITICAL] lines (useful from cron)

Other:
  --sample N         Seconds to sample CPU over (default: ${CPU_SAMPLE_SECONDS})
  -h, --help         Show this help and exit
  -V, --version      Show version and exit

Environment:
  HEALTH_WEBHOOK_URL Slack/Discord incoming-webhook URL; notified on warning/critical.

Exit codes: 0 healthy, 1 warning, 2 critical, 3 unknown/usage error.

Examples:
  ${SCRIPT_NAME}
  ${SCRIPT_NAME} --disk 80 --cpu 90 --mem 85
  ${SCRIPT_NAME} --json --log-file /var/log/system_health/health_log.txt
EOF
}

die() {
  printf '%s: error: %s\n' "${SCRIPT_NAME}" "$*" >&2
  exit "${EXIT_UNKNOWN}"
}

# Validate an integer percentage.
require_pct() {
  local name="$1" value="$2"
  [[ "${value}" =~ ^[0-9]+$ ]] || die "${name} must be an integer, got '${value}'"
  ((value >= 1 && value <= 100)) || die "${name} must be between 1 and 100, got '${value}'"
}

require_int() {
  local name="$1" value="$2"
  if [[ ! "${value}" =~ ^[0-9]+$ ]] || ((value == 0)); then
    die "${name} must be a positive integer, got '${value}'"
  fi
}

parse_args() {
  while (($# > 0)); do
    case "$1" in
      --cpu)          require_pct "$1" "${2:-}"; CPU_WARN="$2"; shift 2 ;;
      --mem)          require_pct "$1" "${2:-}"; MEM_WARN="$2"; shift 2 ;;
      --disk)         require_pct "$1" "${2:-}"; DISK_WARN="$2"; shift 2 ;;
      --cpu-crit)     require_pct "$1" "${2:-}"; CPU_CRIT="$2"; shift 2 ;;
      --mem-crit)     require_pct "$1" "${2:-}"; MEM_CRIT="$2"; shift 2 ;;
      --disk-crit)    require_pct "$1" "${2:-}"; DISK_CRIT="$2"; shift 2 ;;
      --json)         OUTPUT_JSON=true; shift ;;
      --log-file)     [[ -n "${2:-}" ]] || die "--log-file needs a path"; LOG_FILE="$2"; shift 2 ;;
      --max-log-size) require_int "$1" "${2:-}"; MAX_LOG_BYTES="$2"; shift 2 ;;
      --keep)         require_int "$1" "${2:-}"; KEEP_LOGS="$2"; shift 2 ;;
      --sample)       require_int "$1" "${2:-}"; CPU_SAMPLE_SECONDS="$2"; shift 2 ;;
      --quiet)        QUIET=true; shift ;;
      -h | --help)    usage; exit "${EXIT_OK}" ;;
      -V | --version) echo "${SCRIPT_NAME} ${VERSION}"; exit "${EXIT_OK}" ;;
      *)              usage >&2; die "unknown option: $1" ;;
    esac
  done

  # A critical threshold below its warning threshold is almost certainly a typo.
  ((CPU_CRIT >= CPU_WARN))   || die "--cpu-crit (${CPU_CRIT}) must be >= --cpu (${CPU_WARN})"
  ((MEM_CRIT >= MEM_WARN))   || die "--mem-crit (${MEM_CRIT}) must be >= --mem (${MEM_WARN})"
  ((DISK_CRIT >= DISK_WARN)) || die "--disk-crit (${DISK_CRIT}) must be >= --disk (${DISK_WARN})"
}

check_dependencies() {
  [[ -r /proc/stat && -r /proc/meminfo && -r /proc/loadavg ]] \
    || die "this script needs Linux /proc (stat, meminfo, loadavg)"
  local cmd
  for cmd in df ps awk sort head; do
    command -v "${cmd}" >/dev/null 2>&1 || die "required command not found: ${cmd}"
  done
}

# ------------------------------------------------------------------ helpers --
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\r'/\\r}"
  printf '%s' "${s}"
}

# ------------------------------------------------------------------ metrics --

# CPU usage: two samples of /proc/stat, busy = total - idle - iowait.
collect_cpu() {
  local _cpu u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2 _rest
  read -r _cpu u1 n1 s1 i1 w1 q1 sq1 st1 _rest </proc/stat
  sleep "${CPU_SAMPLE_SECONDS}"
  read -r _cpu u2 n2 s2 i2 w2 q2 sq2 st2 _rest </proc/stat

  local idle=$(((i2 + w2) - (i1 + w1)))
  local total=$(((u2 + n2 + s2 + i2 + w2 + q2 + sq2 + st2) - (u1 + n1 + s1 + i1 + w1 + q1 + sq1 + st1)))
  if ((total <= 0)); then
    CPU_PCT="0.0"
  else
    CPU_PCT="$(awk -v t="${total}" -v i="${idle}" 'BEGIN { printf "%.1f", (t - i) * 100 / t }')"
  fi
}

# Memory usage based on MemAvailable (what's really available to new work,
# including reclaimable cache), not MemFree.
collect_memory() {
  local total avail
  total="$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)"
  avail="$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)"
  MEM_TOTAL_MB=$((total / 1024))
  MEM_USED_MB=$(((total - avail) / 1024))
  MEM_PCT="$(awk -v t="${total}" -v a="${avail}" 'BEGIN { printf "%.1f", (t - a) * 100 / t }')"
}

collect_load() {
  read -r LOAD_1 LOAD_5 LOAD_15 _ _ </proc/loadavg
  CPU_CORES="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
}

# Disk usage for every real mounted filesystem.
# DISKS is an array of "mountpoint|fstype|size_kb|used_kb|pct".
collect_disks() {
  DISKS=()
  local excl_args=() fs line
  IFS=',' read -r -a fs <<<"${EXCLUDED_FS_TYPES}"
  local t
  for t in "${fs[@]}"; do excl_args+=("-x" "${t}"); done

  # -P: POSIX output (one line per FS, no wrapping). -T: fs type. -k: 1K blocks.
  # `|| true`: df exits non-zero if *one* mount is unreadable (stale NFS, etc.)
  # but still prints the rest - we don't want that to abort the whole check.
  while IFS= read -r line; do
    DISKS+=("${line}")
  done < <(df -PTk "${excl_args[@]}" 2>/dev/null | awk 'NR > 1 {
      pct = $6; sub(/%/, "", pct)
      # Mount points can contain spaces: rejoin fields 7..NF.
      mp = $7; for (i = 8; i <= NF; i++) mp = mp " " $i
      print mp "|" $2 "|" $3 "|" $4 "|" pct
    }' || true)
}

# Top 5 processes by resident memory.
# TOP_PROCS is an array of "pid|user|mem_pct|rss_kb|command".
collect_top_processes() {
  TOP_PROCS=()
  local line
  while IFS= read -r line; do
    TOP_PROCS+=("${line}")
  done < <(ps -eo pid=,user=,%mem=,rss=,comm= --sort=-rss 2>/dev/null | head -n 5 \
    | awk '{ cmd = $5; for (i = 6; i <= NF; i++) cmd = cmd " " $i; print $1 "|" $2 "|" $3 "|" $4 "|" cmd }' || true)
}

# --------------------------------------------------------------- evaluation --
STATUS=${EXIT_OK}
MESSAGES=()

# raise LEVEL MESSAGE - record a finding and escalate the overall status.
raise() {
  local level="$1" msg="$2"
  MESSAGES+=("[${level}] ${msg}")
  if [[ "${level}" == "CRITICAL" ]]; then
    STATUS=${EXIT_CRITICAL}
  elif ((STATUS < EXIT_WARNING)); then
    STATUS=${EXIT_WARNING}
  fi
}

# check NAME VALUE WARN CRIT - compare a (possibly decimal) value.
check() {
  local name="$1" value="$2" warn="$3" crit="$4"
  if awk -v v="${value}" -v c="${crit}" 'BEGIN { exit !(v >= c) }'; then
    raise CRITICAL "${name} at ${value}% (critical threshold ${crit}%)"
  elif awk -v v="${value}" -v w="${warn}" 'BEGIN { exit !(v >= w) }'; then
    raise WARNING "${name} at ${value}% (threshold ${warn}%)"
  fi
}

evaluate() {
  check "CPU usage" "${CPU_PCT}" "${CPU_WARN}" "${CPU_CRIT}"
  check "Memory usage" "${MEM_PCT}" "${MEM_WARN}" "${MEM_CRIT}"
  local d mp pct
  for d in "${DISKS[@]+"${DISKS[@]}"}"; do
    IFS='|' read -r mp _ _ _ pct <<<"${d}"
    check "Disk usage on ${mp}" "${pct}" "${DISK_WARN}" "${DISK_CRIT}"
  done
}

status_name() {
  case "$1" in
    "${EXIT_OK}") echo "OK" ;;
    "${EXIT_WARNING}") echo "WARNING" ;;
    "${EXIT_CRITICAL}") echo "CRITICAL" ;;
    *) echo "UNKNOWN" ;;
  esac
}

# ---------------------------------------------------------------- rendering --
render_text() {
  local d p mp fstype size used pct pid user mpct rss cmd
  printf '=== %s | host=%s | status=%s ===\n' "${TIMESTAMP}" "${HOSTNAME_SHORT}" "$(status_name "${STATUS}")"
  printf 'CPU:     %s%% (%s cores)\n' "${CPU_PCT}" "${CPU_CORES}"
  printf 'Memory:  %s%% (%s / %s MB)\n' "${MEM_PCT}" "${MEM_USED_MB}" "${MEM_TOTAL_MB}"
  printf 'Load:    %s %s %s (1m 5m 15m)\n' "${LOAD_1}" "${LOAD_5}" "${LOAD_15}"
  printf 'Disks:\n'
  for d in "${DISKS[@]+"${DISKS[@]}"}"; do
    IFS='|' read -r mp fstype size used pct <<<"${d}"
    printf '  %-30s %-6s %5s%%  (%s / %s MB)\n' "${mp}" "${fstype}" "${pct}" "$((used / 1024))" "$((size / 1024))"
  done
  printf 'Top 5 processes by memory:\n'
  printf '  %-8s %-12s %6s %10s  %s\n' "PID" "USER" "%MEM" "RSS(MB)" "COMMAND"
  for p in "${TOP_PROCS[@]+"${TOP_PROCS[@]}"}"; do
    IFS='|' read -r pid user mpct rss cmd <<<"${p}"
    printf '  %-8s %-12s %6s %10s  %s\n' "${pid}" "${user}" "${mpct}" "$((rss / 1024))" "${cmd}"
  done
  local m
  for m in "${MESSAGES[@]+"${MESSAGES[@]}"}"; do printf '%s\n' "${m}"; done
}

render_json() {
  local d p mp fstype size used pct pid user mpct rss cmd first
  printf '{"timestamp":"%s","host":"%s","status":"%s","exit_code":%d,' \
    "${TIMESTAMP}" "$(json_escape "${HOSTNAME_SHORT}")" "$(status_name "${STATUS}")" "${STATUS}"
  printf '"cpu":{"usage_pct":%s,"cores":%s},' "${CPU_PCT}" "${CPU_CORES}"
  printf '"memory":{"usage_pct":%s,"used_mb":%s,"total_mb":%s},' "${MEM_PCT}" "${MEM_USED_MB}" "${MEM_TOTAL_MB}"
  printf '"load":{"1m":%s,"5m":%s,"15m":%s},' "${LOAD_1}" "${LOAD_5}" "${LOAD_15}"
  printf '"thresholds":{"cpu":[%s,%s],"memory":[%s,%s],"disk":[%s,%s]},' \
    "${CPU_WARN}" "${CPU_CRIT}" "${MEM_WARN}" "${MEM_CRIT}" "${DISK_WARN}" "${DISK_CRIT}"

  printf '"disks":['
  first=true
  for d in "${DISKS[@]+"${DISKS[@]}"}"; do
    IFS='|' read -r mp fstype size used pct <<<"${d}"
    "${first}" || printf ','
    first=false
    printf '{"mount":"%s","fstype":"%s","size_kb":%s,"used_kb":%s,"usage_pct":%s}' \
      "$(json_escape "${mp}")" "$(json_escape "${fstype}")" "${size}" "${used}" "${pct}"
  done
  printf '],'

  printf '"top_processes":['
  first=true
  for p in "${TOP_PROCS[@]+"${TOP_PROCS[@]}"}"; do
    IFS='|' read -r pid user mpct rss cmd <<<"${p}"
    "${first}" || printf ','
    first=false
    printf '{"pid":%s,"user":"%s","mem_pct":%s,"rss_kb":%s,"command":"%s"}' \
      "${pid}" "$(json_escape "${user}")" "${mpct}" "${rss}" "$(json_escape "${cmd}")"
  done
  printf '],'

  printf '"alerts":['
  first=true
  local m
  for m in "${MESSAGES[@]+"${MESSAGES[@]}"}"; do
    "${first}" || printf ','
    first=false
    printf '"%s"' "$(json_escape "${m}")"
  done
  printf ']}\n'
}

# ------------------------------------------------------------- log handling --

# Size-based rotation: health_log.txt -> .1 -> .2 ... -> .KEEP (oldest dropped).
rotate_log() {
  [[ -f "${LOG_FILE}" ]] || return 0
  local size
  size="$(wc -c <"${LOG_FILE}")"
  ((size >= MAX_LOG_BYTES)) || return 0

  local i
  rm -f "${LOG_FILE}.${KEEP_LOGS}"
  for ((i = KEEP_LOGS - 1; i >= 1; i--)); do
    [[ -f "${LOG_FILE}.${i}" ]] && mv -f "${LOG_FILE}.${i}" "${LOG_FILE}.$((i + 1))"
  done
  mv -f "${LOG_FILE}" "${LOG_FILE}.1"
}

write_log() {
  local entry="$1" dir
  dir="$(dirname "${LOG_FILE}")"
  [[ -d "${dir}" ]] || mkdir -p "${dir}" || die "cannot create log directory ${dir}"

  # Serialise rotation + append so overlapping runs (slow cron) can't corrupt
  # the file. flock is part of util-linux and present on every mainstream distro.
  if command -v flock >/dev/null 2>&1; then
    (
      flock -w 10 9 || die "could not lock ${LOG_FILE}.lock"
      rotate_log
      printf '%s\n' "${entry}" >>"${LOG_FILE}"
    ) 9>"${LOG_FILE}.lock"
  else
    rotate_log
    printf '%s\n' "${entry}" >>"${LOG_FILE}"
  fi
}

# --------------------------------------------------------------- webhook ----
notify_webhook() {
  [[ -n "${WEBHOOK_URL}" ]] || return 0
  ((STATUS != EXIT_OK)) || return 0
  command -v curl >/dev/null 2>&1 || { echo "[INFO] curl not found, skipping webhook" >&2; return 0; }

  local text m
  text="$(status_name "${STATUS}") on ${HOSTNAME_SHORT} at ${TIMESTAMP}"
  for m in "${MESSAGES[@]}"; do text+=$'\n'"${m}"; done
  text="$(json_escape "${text}")"

  # "text" is read by Slack, "content" by Discord - sending both works for either.
  # Failure to notify must never change the health result.
  curl -fsS -m 10 -H 'Content-Type: application/json' \
    -d "{\"text\":\"${text}\",\"content\":\"${text}\"}" \
    "${WEBHOOK_URL}" >/dev/null 2>&1 \
    || echo "[INFO] webhook notification failed" >&2
}

# --------------------------------------------------------------------- main --
main() {
  parse_args "$@"
  check_dependencies

  TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  HOSTNAME_SHORT="$(hostname 2>/dev/null || echo unknown)"

  collect_cpu
  collect_memory
  collect_load
  collect_disks
  collect_top_processes
  evaluate

  local report
  if "${OUTPUT_JSON}"; then
    report="$(render_json)"
  else
    report="$(render_text)"
  fi

  write_log "${report}"

  if "${QUIET}"; then
    local m
    for m in "${MESSAGES[@]+"${MESSAGES[@]}"}"; do printf '%s\n' "${m}"; done
  else
    printf '%s\n' "${report}"
  fi

  notify_webhook
  exit "${STATUS}"
}

main "$@"
