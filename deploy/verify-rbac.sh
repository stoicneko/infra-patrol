#!/usr/bin/env bash
# Verify deploy/rbac.yaml on the current kubectl cluster (needs admin to apply it):
#   1. the k8s-diag ServiceAccount has exactly the LIST access it needs, and no
#      access to secrets or any write verb;
#   2. a full k8s-diag scan succeeds when authenticated as that ServiceAccount.
# Usage: deploy/verify-rbac.sh [expected-finding-code ...]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SA_USER="system:serviceaccount:infra-patrol:k8s-diag"
K8S_BIN="${REPO_ROOT}/bin/k8s-diag"

kubectl apply -f "${REPO_ROOT}/deploy/rbac.yaml" >/dev/null

failures=0
expect() {
  local want="$1"
  shift
  local got
  got="$(kubectl auth can-i "$@" --all-namespaces --as="$SA_USER" 2>/dev/null || true)"
  if [[ "$got" == "$want" ]]; then
    echo "ok    can-i $* -> $got"
  else
    echo "FAIL  can-i $* -> ${got:-error} (want $want)" >&2
    failures=$((failures + 1))
  fi
}

for resource in nodes pods events deployments.apps statefulsets.apps daemonsets.apps; do
  expect yes list "$resource"
done
for check in "get secrets" "list secrets" "list configmaps" "get pods --subresource=log" "create pods --subresource=exec" \
             "delete pods" "patch deployments.apps" "create deployments.apps" "patch nodes"; do
  # shellcheck disable=SC2086
  expect no $check
done

SA_CFG="$(mktemp)"
SCAN_OUT="$(mktemp)"
trap 'rm -f "$SA_CFG" "$SCAN_OUT"' EXIT
kubectl config view --raw --minify > "$SA_CFG"
kubectl --kubeconfig "$SA_CFG" config set-credentials k8s-diag \
  --token="$(kubectl create token k8s-diag -n infra-patrol --duration=10m)" >/dev/null
kubectl --kubeconfig "$SA_CFG" config set-context --current --user=k8s-diag >/dev/null

if "$K8S_BIN" scan --all -o json --kubeconfig "$SA_CFG" > "$SCAN_OUT"; then
  echo "ok    k8s-diag scan --all as the ServiceAccount: $(jq -c .summary "$SCAN_OUT")"
else
  echo "FAIL  k8s-diag scan --all as the ServiceAccount exited non-zero" >&2
  failures=$((failures + 1))
fi
for code in "$@"; do
  if jq -e --arg code "$code" '[.findings[].code] | index($code) != null' "$SCAN_OUT" >/dev/null; then
    echo "ok    scan reported $code"
  else
    echo "FAIL  scan did not report $code" >&2
    failures=$((failures + 1))
  fi
done
if command -v check-jsonschema >/dev/null 2>&1; then
  check-jsonschema --schemafile "${REPO_ROOT}/schema/report.schema.json" "$SCAN_OUT"
fi

if [[ "$failures" -gt 0 ]]; then
  echo "$failures RBAC check(s) failed" >&2
  exit 1
fi
echo "RBAC VERIFIED"
