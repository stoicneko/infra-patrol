#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

HOSTS_FILE="${REPO_ROOT}/configs/hosts.example.conf"
THRESHOLDS_FILE="${REPO_ROOT}/configs/thresholds.example.conf"
CONCURRENCY=20
FORMAT="table"
MODE="ssh"
SSH_CMD_TIMEOUT="${SSH_CMD_TIMEOUT:-60}"

LOAD_PER_CORE_WARN=1.0
LOAD_PER_CORE_CRIT=2.0
MEM_WARN_PCT=80
MEM_CRIT_PCT=90
DISK_WARN_PCT=80
DISK_CRIT_PCT=90
INODE_WARN_PCT=80
INODE_CRIT_PCT=90
ZOMBIE_WARN_COUNT=1
ZOMBIE_CRIT_COUNT=5
TIME_WAIT_WARN=500
TIME_WAIT_CRIT=2000
CLOSE_WAIT_WARN=50
CLOSE_WAIT_CRIT=200

usage() {
  cat <<'EOF'
Usage: patrol.sh [OPTIONS]
  --hosts <file>        Host inventory file (default: configs/hosts.example.conf)
  --thresholds <file>   Thresholds config file (default: configs/thresholds.example.conf)
  --concurrency <N>     Max parallel SSH jobs (default: 20)
  --format table|json   Output format (default: table)
  --local               Run collector locally instead of SSH
  --mock                Generate deterministic mock findings for 3 hosts
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hosts)
      HOSTS_FILE="${2:-}"
      shift 2
      ;;
    --thresholds)
      THRESHOLDS_FILE="${2:-}"
      shift 2
      ;;
    --concurrency)
      CONCURRENCY="${2:-20}"
      shift 2
      ;;
    --format)
      FORMAT="${2:-table}"
      shift 2
      ;;
    --local)
      MODE="local"
      shift
      ;;
    --mock)
      MODE="mock"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "$FORMAT" != "table" && "$FORMAT" != "json" ]]; then
  echo "Invalid --format: $FORMAT (expected table or json)" >&2
  exit 1
fi

if ! [[ "$CONCURRENCY" =~ ^[0-9]+$ ]] || [[ "$CONCURRENCY" -lt 1 ]]; then
  echo "Invalid --concurrency: $CONCURRENCY (expected positive integer)" >&2
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "jq is required by host-patrol/patrol.sh" >&2
  exit 1
fi

# Parse KEY=number lines only: the thresholds file is data and is never executed.
# LOAD_PER_CORE_* may be decimal (compared in awk); the rest are compared as integers.
load_thresholds() {
  local line key value pattern
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line//[[:space:]]/}"
    [[ -z "$line" ]] && continue
    key="${line%%=*}"
    value="${line#*=}"
    case "$key" in
      LOAD_PER_CORE_WARN|LOAD_PER_CORE_CRIT) pattern='^[0-9]+(\.[0-9]+)?$' ;;
      MEM_WARN_PCT|MEM_CRIT_PCT|DISK_WARN_PCT|DISK_CRIT_PCT|INODE_WARN_PCT|INODE_CRIT_PCT|\
      ZOMBIE_WARN_COUNT|ZOMBIE_CRIT_COUNT|TIME_WAIT_WARN|TIME_WAIT_CRIT|CLOSE_WAIT_WARN|CLOSE_WAIT_CRIT)
        pattern='^[0-9]+$' ;;
      *) pattern='' ;;
    esac
    if [[ "$line" == *=* && -n "$pattern" && "$value" =~ $pattern ]]; then
      printf -v "$key" '%s' "$value"
    else
      echo "WARN: ignoring invalid threshold line in $1: ${line}" >&2
    fi
  done < <(tr -d '\r' < "$1")
}

if [[ -f "$THRESHOLDS_FILE" ]]; then
  load_thresholds "$THRESHOLDS_FILE"
fi

emit_finding() {
  local target="$1"
  local category="$2"
  local severity="$3"
  local code="$4"
  local message="$5"
  local runbook_id="$6"
  jq -cn \
    --arg target "$target" \
    --arg category "$category" \
    --arg severity "$severity" \
    --arg code "$code" \
    --arg message "$message" \
    --arg runbook_id "$runbook_id" \
    '{
      layer: "host",
      target: $target,
      category: $category,
      severity: $severity,
      code: $code,
      message: $message,
      runbook_id: $runbook_id
    }'
}

to_int() {
  local val="${1:-0}"
  if [[ "$val" =~ ^[0-9]+$ ]]; then
    echo "$val"
  else
    echo "0"
  fi
}

# check_threshold VALUE WARN CRIT CATEGORY CODE RUNBOOK MSG_PREFIX UNIT
# Emits a CRIT or WARN finding ("<prefix> >= <threshold><unit>") and returns 0, or returns 1 if healthy.
# Uses the caller's $target and $out_file (bash dynamic scoping inside evaluate_metrics_kv).
check_threshold() {
  local value="$1" warn="$2" crit="$3" category="$4" code="$5" runbook="$6" prefix="$7" unit="$8"
  local severity threshold
  if [[ "$value" -ge "$crit" ]]; then
    severity="CRIT" threshold="$crit"
  elif [[ "$value" -ge "$warn" ]]; then
    severity="WARN" threshold="$warn"
  else
    return 1
  fi
  emit_finding "$target" "$category" "$severity" "$code" \
    "${prefix} >= ${threshold}${unit}" "$runbook" >> "$out_file"
}

evaluate_metrics_kv() {
  local target="$1"
  local kv_data="$2"
  local out_file="$3"

  local CPU_CORES=1 LOAD_1M="0.00" LOAD_5M="0.00" LOAD_15M="0.00"
  local MEM_USED_PCT=0 DISK_MAX_PCT=0 DISK_MAX_MOUNT="/"
  local INODE_MAX_PCT=0 INODE_MAX_MOUNT="/" ZOMBIE_COUNT=0
  local TCP_ESTABLISHED=0 TCP_TIME_WAIT=0 TCP_CLOSE_WAIT=0 TCP_LISTEN=0
  local PORTS_DOWN="none"

  while IFS='=' read -r k v; do
    case "$k" in
      CPU_CORES) CPU_CORES="$v" ;;
      LOAD_1M) LOAD_1M="$v" ;;
      LOAD_5M) LOAD_5M="$v" ;;
      LOAD_15M) LOAD_15M="$v" ;;
      MEM_USED_PCT) MEM_USED_PCT="$v" ;;
      DISK_MAX_PCT) DISK_MAX_PCT="$v" ;;
      DISK_MAX_MOUNT) DISK_MAX_MOUNT="$v" ;;
      INODE_MAX_PCT) INODE_MAX_PCT="$v" ;;
      INODE_MAX_MOUNT) INODE_MAX_MOUNT="$v" ;;
      ZOMBIE_COUNT) ZOMBIE_COUNT="$v" ;;
      TCP_ESTABLISHED) TCP_ESTABLISHED="$v" ;;
      TCP_TIME_WAIT) TCP_TIME_WAIT="$v" ;;
      TCP_CLOSE_WAIT) TCP_CLOSE_WAIT="$v" ;;
      TCP_LISTEN) TCP_LISTEN="$v" ;;
      PORTS_DOWN) PORTS_DOWN="$v" ;;
    esac
  done <<< "$kv_data"

  CPU_CORES="$(to_int "$CPU_CORES")"
  [[ "$CPU_CORES" -lt 1 ]] && CPU_CORES=1
  MEM_USED_PCT="$(to_int "$MEM_USED_PCT")"
  DISK_MAX_PCT="$(to_int "$DISK_MAX_PCT")"
  INODE_MAX_PCT="$(to_int "$INODE_MAX_PCT")"
  ZOMBIE_COUNT="$(to_int "$ZOMBIE_COUNT")"
  TCP_TIME_WAIT="$(to_int "$TCP_TIME_WAIT")"
  TCP_CLOSE_WAIT="$(to_int "$TCP_CLOSE_WAIT")"

  local issues=0

  local load_status load_ratio
  read -r load_status load_ratio <<< "$(
    awk -v l="$LOAD_1M" -v c="$CPU_CORES" -v w="$LOAD_PER_CORE_WARN" -v cr="$LOAD_PER_CORE_CRIT" '
      BEGIN {
        if (c <= 0) c = 1
        r = (l + 0) / c
        if (r >= (cr + 0)) printf "CRIT %.2f\n", r
        else if (r >= (w + 0)) printf "WARN %.2f\n", r
        else printf "OK %.2f\n", r
      }
    '
  )"
  if [[ "$load_status" != "OK" ]]; then
    emit_finding "$target" "cpu_load" "$load_status" "HOST_CPU_LOAD_HIGH" \
      "load1m=${LOAD_1M} on ${CPU_CORES} cores (ratio=${load_ratio})" "RB-HOST-CPU" >> "$out_file"
    issues=$((issues + 1))
  fi

  check_threshold "$MEM_USED_PCT" "$MEM_WARN_PCT" "$MEM_CRIT_PCT" memory HOST_MEM_HIGH RB-HOST-MEM \
    "memory usage ${MEM_USED_PCT}%" "%" && issues=$((issues + 1))
  check_threshold "$DISK_MAX_PCT" "$DISK_WARN_PCT" "$DISK_CRIT_PCT" disk HOST_DISK_HIGH RB-HOST-DISK \
    "disk usage ${DISK_MAX_PCT}% on ${DISK_MAX_MOUNT}" "%" && issues=$((issues + 1))
  check_threshold "$INODE_MAX_PCT" "$INODE_WARN_PCT" "$INODE_CRIT_PCT" inode HOST_INODE_HIGH RB-HOST-INODE \
    "inode usage ${INODE_MAX_PCT}% on ${INODE_MAX_MOUNT}" "%" && issues=$((issues + 1))
  check_threshold "$ZOMBIE_COUNT" "$ZOMBIE_WARN_COUNT" "$ZOMBIE_CRIT_COUNT" zombie HOST_ZOMBIE_PROC RB-HOST-ZOMBIE \
    "zombie process count ${ZOMBIE_COUNT}" "" && issues=$((issues + 1))
  check_threshold "$TCP_TIME_WAIT" "$TIME_WAIT_WARN" "$TIME_WAIT_CRIT" tcp_state HOST_TCP_TIME_WAIT RB-HOST-TCP-TIME-WAIT \
    "TCP TIME-WAIT count ${TCP_TIME_WAIT}" "" && issues=$((issues + 1))
  check_threshold "$TCP_CLOSE_WAIT" "$CLOSE_WAIT_WARN" "$CLOSE_WAIT_CRIT" tcp_state HOST_TCP_CLOSE_WAIT RB-HOST-TCP-CLOSE-WAIT \
    "TCP CLOSE-WAIT count ${TCP_CLOSE_WAIT}" "" && issues=$((issues + 1))

  if [[ -n "$PORTS_DOWN" && "$PORTS_DOWN" != "none" ]]; then
    emit_finding "$target" "port" "CRIT" "HOST_PORT_DOWN" \
      "required port(s) down: ${PORTS_DOWN}" "RB-HOST-PORT" >> "$out_file"
    issues=$((issues + 1))
  fi

  if [[ "$issues" -eq 0 ]]; then
    emit_finding "$target" "cpu_load" "OK" "HOST_OK" \
      "all host checks healthy (load1m=${LOAD_1M}, mem=${MEM_USED_PCT}%, disk=${DISK_MAX_PCT}%, inode=${INODE_MAX_PCT}%)" "" >> "$out_file"
  fi
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

if [[ "$MODE" == "mock" ]]; then
  evaluate_metrics_kv "web-01" "$(cat <<'EOF'
CPU_CORES=4
LOAD_1M=0.45
LOAD_5M=0.40
LOAD_15M=0.35
MEM_USED_PCT=42
DISK_MAX_PCT=48
DISK_MAX_MOUNT=/
INODE_MAX_PCT=18
INODE_MAX_MOUNT=/
ZOMBIE_COUNT=0
TCP_ESTABLISHED=120
TCP_TIME_WAIT=45
TCP_CLOSE_WAIT=2
TCP_LISTEN=6
PORTS_DOWN=none
EOF
)" "${TMP_DIR}/001_web-01.ndjson"

  evaluate_metrics_kv "db-01" "$(cat <<'EOF'
CPU_CORES=8
LOAD_1M=1.60
LOAD_5M=1.40
LOAD_15M=1.20
MEM_USED_PCT=68
DISK_MAX_PCT=72
DISK_MAX_MOUNT=/var/lib/mysql
INODE_MAX_PCT=92
INODE_MAX_MOUNT=/var/lib/mysql
ZOMBIE_COUNT=2
TCP_ESTABLISHED=310
TCP_TIME_WAIT=180
TCP_CLOSE_WAIT=140
TCP_LISTEN=8
PORTS_DOWN=none
EOF
)" "${TMP_DIR}/002_db-01.ndjson"

  evaluate_metrics_kv "app-02" "$(cat <<'EOF'
CPU_CORES=4
LOAD_1M=1.20
LOAD_5M=1.00
LOAD_15M=0.90
MEM_USED_PCT=61
DISK_MAX_PCT=88
DISK_MAX_MOUNT=/data
INODE_MAX_PCT=34
INODE_MAX_MOUNT=/data
ZOMBIE_COUNT=0
TCP_ESTABLISHED=210
TCP_TIME_WAIT=920
TCP_CLOSE_WAIT=5
TCP_LISTEN=5
PORTS_DOWN=8080
EOF
)" "${TMP_DIR}/003_app-02.ndjson"

elif [[ "$MODE" == "local" ]]; then
  LOCAL_NAME="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo localhost)"
  KV_OUT="$(bash "${SCRIPT_DIR}/collector.sh")"
  evaluate_metrics_kv "$LOCAL_NAME" "$KV_OUT" "${TMP_DIR}/001_${LOCAL_NAME}.ndjson"

else
  if [[ ! -f "$HOSTS_FILE" ]]; then
    echo "Hosts file not found: $HOSTS_FILE" >&2
    exit 1
  fi

  run_host_ssh() {
    local name="$1"
    local host="$2"
    local port="$3"
    local user="$4"
    local key_path="$5"
    local ports_csv="$6"
    local out_file="$7"

    if [[ "$key_path" == ~/* ]]; then
      key_path="${HOME}/${key_path#~/}"
    fi

    local ssh_opts=(
      -o BatchMode=yes
      -o ConnectTimeout=5
      -o StrictHostKeyChecking=accept-new
      -p "$port"
    )
    if [[ -n "$key_path" && "$key_path" != "-" && -f "$key_path" ]]; then
      ssh_opts+=(-i "$key_path")
    fi

    # Bound the whole session: ConnectTimeout alone does not stop a remote command that hangs (e.g. df on a stale NFS mount).
    local timeout_cmd=()
    if command -v timeout >/dev/null 2>&1; then
      timeout_cmd=(timeout "$SSH_CMD_TIMEOUT")
    fi

    local kv_out=""
    if kv_out="$(${timeout_cmd[@]+"${timeout_cmd[@]}"} ssh "${ssh_opts[@]}" "${user}@${host}" "bash -s -- \"${ports_csv}\"" < "${SCRIPT_DIR}/collector.sh" 2>/dev/null)" && [[ -n "$kv_out" ]]; then
      evaluate_metrics_kv "$name" "$kv_out" "$out_file"
    else
      emit_finding "$name" "port" "CRIT" "HOST_SSH_UNREACHABLE" \
        "SSH connection failed or timed out (${SSH_CMD_TIMEOUT}s) for ${user}@${host}:${port}" "RB-HOST-PORT" > "$out_file"
    fi
  }

  idx=0
  while read -r name host port user key_path ports_csv _rest; do
    [[ -z "${name:-}" || "${name:0:1}" == "#" ]] && continue
    idx=$((idx + 1))
    padded="$(printf '%04d' "$idx")"
    port="${port:-22}"
    user="${user:-root}"
    key_path="${key_path:--}"
    ports_csv="${ports_csv:--}"

    while [[ "$(jobs -pr | wc -l)" -ge "$CONCURRENCY" ]]; do
      sleep 0.05
    done

    run_host_ssh "$name" "$host" "$port" "$user" "$key_path" "$ports_csv" "${TMP_DIR}/${padded}_${name}.ndjson" &
  done < <(tr -d '\r' < "$HOSTS_FILE")  # tolerate inventories saved with CRLF line endings

  wait
fi

GENERATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
shopt -s nullglob
NDJSON_FILES=("${TMP_DIR}"/*.ndjson)
shopt -u nullglob

if [[ "${#NDJSON_FILES[@]}" -eq 0 ]]; then
  REPORT_JSON="$(jq -n --arg ts "$GENERATED_AT" '{source: "host-patrol", generated_at: $ts, summary: {ok: 0, warn: 0, crit: 0}, findings: []}')"
else
  REPORT_JSON="$(
    cat "${NDJSON_FILES[@]}" | jq -s --arg ts "$GENERATED_AT" '{
      source: "host-patrol",
      generated_at: $ts,
      summary: {
        ok: ([.[] | select(.severity == "OK")] | length),
        warn: ([.[] | select(.severity == "WARN")] | length),
        crit: ([.[] | select(.severity == "CRIT")] | length)
      },
      findings: .
    }'
  )"
fi

if [[ "$FORMAT" == "json" ]]; then
  printf '%s\n' "$REPORT_JSON"
else
  {
    printf 'SEVERITY\tTARGET\tCATEGORY\tCODE\tRUNBOOK\tMESSAGE\n'
    printf '%s\n' "$REPORT_JSON" | jq -r '.findings[] | [.severity, .target, .category, .code, (if .runbook_id == "" then "-" else .runbook_id end), .message] | @tsv'
  } | (column -t -s $'\t' 2>/dev/null || cat)
  printf '%s\n' "$REPORT_JSON" | jq -r '"Summary: ok=\(.summary.ok) warn=\(.summary.warn) crit=\(.summary.crit)"'
fi
