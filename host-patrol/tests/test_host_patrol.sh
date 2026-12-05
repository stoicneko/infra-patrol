#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

echo "[1/6] Checking bash -n syntax on all shell scripts..."
SHELL_SCRIPTS=(
  "${REPO_ROOT}/patrol-all.sh"
  "${REPO_ROOT}/host-patrol/patrol.sh"
  "${REPO_ROOT}/host-patrol/collector.sh"
  "${REPO_ROOT}/host-patrol/tests/test_host_patrol.sh"
)
for script in "${SHELL_SCRIPTS[@]}"; do
  bash -n "$script"
done

echo "[2/6] Verifying zero CRLF bytes in all .sh files..."
for script in "${SHELL_SCRIPTS[@]}"; do
  if grep -q $'\r' "$script"; then
    echo "FAIL: CRLF detected in $script" >&2
    exit 1
  fi
done

echo "[3/6] Testing host-patrol/patrol.sh --mock --format json..."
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

echo "[4/6] Testing host-patrol/patrol.sh --local --format json..."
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

echo "[5/6] Testing that a hung SSH session is bounded by SSH_CMD_TIMEOUT..."
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT
printf '#!/usr/bin/env bash\nsleep 30\n' > "${STUB_DIR}/ssh"
chmod +x "${STUB_DIR}/ssh"
printf 'hung-01 192.0.2.1 22 ops - -\n' > "${STUB_DIR}/hosts.conf"
start_ts="$(date +%s)"
HUNG_JSON="$(PATH="${STUB_DIR}:${PATH}" SSH_CMD_TIMEOUT=2 bash "${REPO_ROOT}/host-patrol/patrol.sh" --hosts "${STUB_DIR}/hosts.conf" --format json)"
elapsed=$(( $(date +%s) - start_ts ))
if [[ "$elapsed" -ge 15 ]]; then
  echo "FAIL: hung SSH host blocked patrol for ${elapsed}s" >&2
  exit 1
fi
printf '%s\n' "$HUNG_JSON" | jq -e '[.findings[] | select(.target == "hung-01" and .code == "HOST_SSH_UNREACHABLE")] | length == 1' >/dev/null

echo "[6/6] Testing patrol-all.sh keeps host results when the K8s API is unreachable..."
if [[ -x "${REPO_ROOT}/bin/k8s-diag" ]] || command -v go >/dev/null 2>&1; then
  ALL_JSON="$(bash "${REPO_ROOT}/patrol-all.sh" --local-host --kubeconfig "${STUB_DIR}/missing-kubeconfig" --format json)"
  printf '%s\n' "$ALL_JSON" | jq -e '
    ([.findings[] | select(.layer == "host")] | length >= 1) and
    ([.findings[] | select(.code == "K8S_API_UNREACHABLE" and .severity == "CRIT")] | length == 1)
  ' >/dev/null
else
  echo "SKIP: neither bin/k8s-diag nor go is available"
fi

echo "ALL HOST-PATROL SHELL TESTS PASSED"
