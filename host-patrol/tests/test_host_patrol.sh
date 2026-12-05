#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

echo "[1/4] Checking bash -n syntax on all shell scripts..."
SHELL_SCRIPTS=(
  "${REPO_ROOT}/patrol-all.sh"
  "${REPO_ROOT}/host-patrol/patrol.sh"
  "${REPO_ROOT}/host-patrol/collector.sh"
  "${REPO_ROOT}/host-patrol/tests/test_host_patrol.sh"
)
for script in "${SHELL_SCRIPTS[@]}"; do
  bash -n "$script"
done

echo "[2/4] Verifying zero CRLF bytes in all .sh files..."
for script in "${SHELL_SCRIPTS[@]}"; do
  if grep -q $'\r' "$script"; then
    echo "FAIL: CRLF detected in $script" >&2
    exit 1
  fi
done

echo "[3/4] Testing host-patrol/patrol.sh --mock --format json..."
MOCK_JSON="$(bash "${REPO_ROOT}/host-patrol/patrol.sh" --mock --format json)"
printf '%s\n' "$MOCK_JSON" | jq -e '
  .source == "host-patrol" and
  (.generated_at | type == "string") and
  (.findings | type == "array") and
  (.summary.ok == ([.findings[] | select(.severity == "OK")] | length)) and
  (.summary.warn == ([.findings[] | select(.severity == "WARN")] | length)) and
  (.summary.crit == ([.findings[] | select(.severity == "CRIT")] | length))
' >/dev/null

REQUIRED_CODES=(
  "HOST_INODE_HIGH"
  "HOST_TCP_CLOSE_WAIT"
  "HOST_ZOMBIE_PROC"
  "HOST_PORT_DOWN"
  "HOST_TCP_TIME_WAIT"
  "HOST_DISK_HIGH"
)
for code in "${REQUIRED_CODES[@]}"; do
  if ! printf '%s\n' "$MOCK_JSON" | jq -e --arg code "$code" '[.findings[].code] | index($code) != null' >/dev/null; then
    echo "FAIL: expected finding code $code missing in mock output" >&2
    exit 1
  fi
done

echo "[4/4] Testing host-patrol/patrol.sh --local --format json..."
LOCAL_JSON="$(bash "${REPO_ROOT}/host-patrol/patrol.sh" --local --format json)"
printf '%s\n' "$LOCAL_JSON" | jq -e '
  .source == "host-patrol" and
  (.generated_at | type == "string") and
  (.findings | type == "array") and
  (.findings | length >= 1) and
  (.summary.ok == ([.findings[] | select(.severity == "OK")] | length)) and
  (.summary.warn == ([.findings[] | select(.severity == "WARN")] | length)) and
  (.summary.crit == ([.findings[] | select(.severity == "CRIT")] | length))
' >/dev/null

echo "ALL HOST-PATROL SHELL TESTS PASSED"
