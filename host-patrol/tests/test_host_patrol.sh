#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

echo "[1/11] Checking bash -n syntax on all shell scripts..."
SHELL_SCRIPTS=(
  "${REPO_ROOT}/patrol-all.sh"
  "${REPO_ROOT}/host-patrol/patrol.sh"
  "${REPO_ROOT}/host-patrol/collector.sh"
  "${REPO_ROOT}/host-patrol/tests/test_host_patrol.sh"
)
for script in "${SHELL_SCRIPTS[@]}"; do
  bash -n "$script"
done

echo "[2/11] Verifying zero CRLF bytes in all .sh files..."
for script in "${SHELL_SCRIPTS[@]}"; do
  if grep -q $'\r' "$script"; then
    echo "FAIL: CRLF detected in $script" >&2
    exit 1
  fi
done

echo "[3/11] Testing host-patrol/patrol.sh --mock --format json..."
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

echo "[4/11] Testing host-patrol/patrol.sh --local --format json..."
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

echo "[5/11] Testing that a hung SSH session is bounded by SSH_CMD_TIMEOUT..."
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

echo "[6/11] Testing patrol-all.sh keeps host results when the K8s API is unreachable..."
if [[ -x "${REPO_ROOT}/bin/k8s-diag" ]] || command -v go >/dev/null 2>&1; then
  ALL_JSON="$(bash "${REPO_ROOT}/patrol-all.sh" --local-host --kubeconfig "${STUB_DIR}/missing-kubeconfig" --format json)"
  printf '%s\n' "$ALL_JSON" | jq -e '
    ([.findings[] | select(.layer == "host")] | length >= 1) and
    ([.findings[] | select(.code == "K8S_API_UNREACHABLE" and .severity == "CRIT")] | length == 1)
  ' >/dev/null
else
  echo "SKIP: neither bin/k8s-diag nor go is available"
fi

echo "[7/11] Testing that mount points containing spaces are reported intact..."
DF_STUB_DIR="${STUB_DIR}/df-stub"
mkdir -p "$DF_STUB_DIR"
cat > "${DF_STUB_DIR}/df" <<'STUB'
#!/usr/bin/env bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/sdb1 1000 950 50 95% /mnt/my disk"
STUB
chmod +x "${DF_STUB_DIR}/df"
SPACE_JSON="$(PATH="${DF_STUB_DIR}:${PATH}" bash "${REPO_ROOT}/host-patrol/patrol.sh" --local --format json)"
printf '%s\n' "$SPACE_JSON" | jq -e '[.findings[] | select(.code == "HOST_DISK_HIGH" and (.message | contains("on /mnt/my disk >=")))] | length == 1' >/dev/null

echo "[8/11] Testing that a CRLF host inventory does not leak carriage returns into ssh args..."
REC_DIR="${STUB_DIR}/rec-stub"
mkdir -p "$REC_DIR"
printf '#!/usr/bin/env bash\nprintf "%%s\n" "$@" > "%s/args"\nexit 255\n' "$REC_DIR" > "${REC_DIR}/ssh"
chmod +x "${REC_DIR}/ssh"
printf 'crlf-01 127.0.0.1 2222\r\n' > "${REC_DIR}/hosts.conf"
PATH="${REC_DIR}:${PATH}" bash "${REPO_ROOT}/host-patrol/patrol.sh" --hosts "${REC_DIR}/hosts.conf" --format json >/dev/null
if ! grep -qx '2222' "${REC_DIR}/args" || ! grep -qx 'root@127.0.0.1' "${REC_DIR}/args"; then
  echo "FAIL: ssh received malformed args from CRLF inventory: $(tr '\r' '^' < "${REC_DIR}/args" | tr '\n' ' ')" >&2
  exit 1
fi

echo "[9/11] Testing that the thresholds file is parsed as data, never executed..."
THR_DIR="${STUB_DIR}/thr"
mkdir -p "$THR_DIR"
cat > "${THR_DIR}/thr.conf" <<STUB
MEM_WARN_PCT = 10   # spaces and comments are fine
MEM_CRIT_PCT=20
LOAD_PER_CORE_WARN=0.5
touch ${THR_DIR}/pwned
DISK_WARN_PCT=\$(touch ${THR_DIR}/pwned2)
PATH=/nonexistent
STUB
THR_JSON="$(bash "${REPO_ROOT}/host-patrol/patrol.sh" --mock --format json --thresholds "${THR_DIR}/thr.conf" 2>"${THR_DIR}/stderr")"
if [[ -e "${THR_DIR}/pwned" || -e "${THR_DIR}/pwned2" ]]; then
  echo "FAIL: thresholds file content was executed" >&2
  exit 1
fi
if [[ "$(grep -c 'ignoring invalid threshold line' "${THR_DIR}/stderr")" -ne 3 ]]; then
  echo "FAIL: expected 3 ignored-line warnings, got: $(cat "${THR_DIR}/stderr")" >&2
  exit 1
fi
printf '%s\n' "$THR_JSON" | jq -e '[.findings[] | select(.code == "HOST_MEM_HIGH" and .severity == "CRIT")] | length >= 1' >/dev/null

echo "[10/11] Testing patrol-all.sh --fail-on exit codes and filled runbook commands..."
if [[ -x "${REPO_ROOT}/bin/k8s-diag" ]] || command -v go >/dev/null 2>&1; then
  set +e
  bash "${REPO_ROOT}/patrol-all.sh" --mock --format json > "${STUB_DIR}/all.json"; rc_default=$?
  bash "${REPO_ROOT}/patrol-all.sh" --mock --format json --fail-on crit >/dev/null; rc_crit=$?
  bash "${REPO_ROOT}/patrol-all.sh" --mock --fail-on bogus >/dev/null 2>&1; rc_bad=$?
  set -e
  if [[ "$rc_default" -ne 0 || "$rc_crit" -ne 2 || "$rc_bad" -ne 1 ]]; then
    echo "FAIL: exit codes default=$rc_default fail-on-crit=$rc_crit bogus=$rc_bad (want 0/2/1)" >&2
    exit 1
  fi
  jq -e '
    ([.findings[] | select(.layer == "k8s") | .runbook_commands[] | select(test("<(namespace|pod-name|node-name)>"))] | length == 0) and
    ([.findings[] | select(.target == "default/worker-crash") | .runbook_commands[]
      | select(. == "kubectl logs worker-crash -n default --previous --tail=100")] | length == 1) and
    ([.findings[] | select(.target == "node-02") | .runbook_commands[] | select(startswith("kubectl describe node node-02 "))] | length == 1)
  ' "${STUB_DIR}/all.json" >/dev/null
else
  echo "SKIP: neither bin/k8s-diag nor go is available"
fi

echo "[11/11] Validating every JSON output against schema/report.schema.json..."
SCHEMA="${REPO_ROOT}/schema/report.schema.json"
SCHEMA_DIR="${STUB_DIR}/schema-out"
mkdir -p "$SCHEMA_DIR"
printf '%s\n' "$MOCK_JSON" > "${SCHEMA_DIR}/host-mock.json"
printf '%s\n' "$LOCAL_JSON" > "${SCHEMA_DIR}/host-local.json"
printf '%s\n' "$HUNG_JSON" > "${SCHEMA_DIR}/host-unreachable.json"
if [[ -f "${STUB_DIR}/all.json" ]]; then
  cp "${STUB_DIR}/all.json" "${SCHEMA_DIR}/patrol-all-mock.json"
  printf '%s\n' "$ALL_JSON" > "${SCHEMA_DIR}/patrol-all-api-down.json"
  "${REPO_ROOT}/bin/k8s-diag" scan --mock -o json > "${SCHEMA_DIR}/k8s-diag-mock.json"
  # A WARN/CRIT runbook_id missing from runbook/index.json would silently lose its commands.
  jq -e '[.findings[] | select(.severity != "OK" and .runbook_id != "" and .runbook_title == null)] | length == 0' \
    "${SCHEMA_DIR}/patrol-all-mock.json" >/dev/null
fi
if command -v check-jsonschema >/dev/null 2>&1; then
  check-jsonschema --schemafile "$SCHEMA" "${SCHEMA_DIR}"/*.json
  # The validator must actually reject drift, e.g. a severity outside the enum.
  jq '.findings[0].severity = "INFO"' "${SCHEMA_DIR}/host-mock.json" > "${STUB_DIR}/drift.json"
  if check-jsonschema --schemafile "$SCHEMA" "${STUB_DIR}/drift.json" >/dev/null 2>&1; then
    echo "FAIL: schema accepted an invalid severity" >&2
    exit 1
  fi
elif [[ "${CI:-}" == "true" ]]; then
  echo "FAIL: check-jsonschema is required in CI" >&2
  exit 1
else
  echo "SKIP: check-jsonschema not installed (pipx install check-jsonschema)"
fi

echo "ALL HOST-PATROL SHELL TESTS PASSED"
