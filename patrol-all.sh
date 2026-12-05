#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MOCK=0
LOCAL_HOST=0
FORMAT="markdown"
OUT_FILE=""
HOSTS_FILE=""
THRESHOLDS_FILE=""
NAMESPACE=""
KUBECONFIG_PATH=""
FAIL_ON=""

usage() {
  cat <<'EOF'
Usage: patrol-all.sh [OPTIONS]
  --mock                    Run host-patrol and k8s-diag in deterministic mock mode
  --local-host              Run host-patrol against localhost instead of SSH inventory
  --hosts <file>            Host inventory file for host-patrol
  --thresholds <file>       Thresholds config file for host-patrol
  -n, --namespace <ns>      Kubernetes namespace scope for k8s-diag
  --kubeconfig <file>       Kubeconfig path for k8s-diag
  --format markdown|json    Output format (default: markdown)
  --out <file>              Write report to file in addition to stdout
  --fail-on warn|crit       Exit 2 (after writing the report) if any finding is at or above this level
  -h, --help                Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mock)
      MOCK=1
      shift
      ;;
    --local-host)
      LOCAL_HOST=1
      shift
      ;;
    --hosts)
      HOSTS_FILE="${2:-}"
      shift 2
      ;;
    --thresholds)
      THRESHOLDS_FILE="${2:-}"
      shift 2
      ;;
    -n|--namespace)
      NAMESPACE="${2:-}"
      shift 2
      ;;
    --kubeconfig)
      KUBECONFIG_PATH="${2:-}"
      shift 2
      ;;
    --format)
      FORMAT="${2:-markdown}"
      shift 2
      ;;
    --out)
      OUT_FILE="${2:-}"
      shift 2
      ;;
    --fail-on)
      FAIL_ON="${2:-}"
      shift 2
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

if [[ "$FORMAT" != "markdown" && "$FORMAT" != "json" ]]; then
  echo "Invalid --format: $FORMAT (expected markdown or json)" >&2
  exit 1
fi

if [[ -n "$FAIL_ON" && "$FAIL_ON" != "warn" && "$FAIL_ON" != "crit" ]]; then
  echo "Invalid --fail-on: $FAIL_ON (expected warn or crit)" >&2
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "jq is required by patrol-all.sh" >&2
  exit 1
fi

HOST_ARGS=(--format json)
if [[ "$MOCK" -eq 1 ]]; then
  HOST_ARGS+=(--mock)
elif [[ "$LOCAL_HOST" -eq 1 ]]; then
  HOST_ARGS+=(--local)
fi
if [[ -n "$HOSTS_FILE" ]]; then
  HOST_ARGS+=(--hosts "$HOSTS_FILE")
fi
if [[ -n "$THRESHOLDS_FILE" ]]; then
  HOST_ARGS+=(--thresholds "$THRESHOLDS_FILE")
fi

HOST_JSON="$(bash "${SCRIPT_DIR}/host-patrol/patrol.sh" "${HOST_ARGS[@]}")"

K8S_BIN="${SCRIPT_DIR}/bin/k8s-diag"
if [[ ! -x "$K8S_BIN" ]]; then
  if command -v go >/dev/null 2>&1; then
    mkdir -p "${SCRIPT_DIR}/bin"
    (cd "${SCRIPT_DIR}/k8s-diag" && go build -o "$K8S_BIN" ./cmd/k8s-diag)
  else
    echo "k8s-diag binary not found at $K8S_BIN and go compiler is unavailable" >&2
    exit 1
  fi
fi

K8S_ARGS=(scan --all -o json)
if [[ "$MOCK" -eq 1 ]]; then
  K8S_ARGS+=(--mock)
fi
if [[ -n "$NAMESPACE" ]]; then
  K8S_ARGS+=(-n "$NAMESPACE")
fi
if [[ -n "$KUBECONFIG_PATH" ]]; then
  K8S_ARGS+=(--kubeconfig "$KUBECONFIG_PATH")
fi

# A K8s API outage must not discard the host-layer results; report it as a finding instead.
K8S_ERR_FILE="$(mktemp)"
trap 'rm -f "$K8S_ERR_FILE"' EXIT
if ! K8S_JSON="$("$K8S_BIN" "${K8S_ARGS[@]}" 2>"$K8S_ERR_FILE")"; then
  K8S_ERR="$(head -n 1 "$K8S_ERR_FILE")"
  K8S_JSON="$(jq -n --arg msg "k8s-diag failed: ${K8S_ERR:-unknown error}" '{
    source: "k8s-diag",
    summary: {ok: 0, warn: 0, crit: 1},
    findings: [{layer: "k8s", target: "cluster", category: "api", severity: "CRIT",
                code: "K8S_API_UNREACHABLE", message: $msg, runbook_id: ""}]
  }')"
fi

GENERATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
RUNBOOK_INDEX="${SCRIPT_DIR}/runbook/index.json"

MERGED_JSON="$(
  jq -n \
    --slurpfile rb "$RUNBOOK_INDEX" \
    --argjson host "$HOST_JSON" \
    --argjson k8s "$K8S_JSON" \
    --arg ts "$GENERATED_AT" '
    # Fill runbook placeholders from a k8s target: "node", "ns/pod" or "ns/Kind/name".
    # K8s object names are DNS-1123 labels, so they are safe to paste into a shell command.
    def fill($f):
      ($f.target | split("/")) as $p |
      (if $f.layer != "k8s" then {}
       elif ($p | length) == 1 then {"<node-name>": $p[0]}
       elif ($p | length) == 2 then {"<namespace>": $p[0], "<pod-name>": $p[1]}
       else {"<namespace>": $p[0]} + (if $p[1] == "Pod" then {"<pod-name>": $p[2]} else {} end)
       end) as $vals |
      reduce ($vals | to_entries[]) as $e (.; gsub($e.key; $e.value));
    ($rb[0]) as $index |
    (($host.findings // []) + ($k8s.findings // [])) |
    map(
      . as $f |
      if ($f.severity == "WARN" or $f.severity == "CRIT") and ($f.runbook_id != "") and ($index[$f.runbook_id] != null) then
        $f + {
          runbook_title: $index[$f.runbook_id].title,
          runbook_commands: (($index[$f.runbook_id].commands // []) | map(fill($f)))
        }
      else
        $f + {
          runbook_commands: []
        }
      end
    ) as $enriched |
    {
      source: "infra-patrol",
      generated_at: $ts,
      sources: [
        { source: ($host.source // "host-patrol"), summary: ($host.summary // {ok: 0, warn: 0, crit: 0}) },
        { source: ($k8s.source // "k8s-diag"), summary: ($k8s.summary // {ok: 0, warn: 0, crit: 0}) }
      ],
      summary: {
        ok: ([$enriched[] | select(.severity == "OK")] | length),
        warn: ([$enriched[] | select(.severity == "WARN")] | length),
        crit: ([$enriched[] | select(.severity == "CRIT")] | length)
      },
      findings: $enriched
    }
  '
)"

if [[ "$FORMAT" == "json" ]]; then
  RENDERED_OUT="$MERGED_JSON"
else
  RENDERED_OUT="$(
    printf '%s\n' "$MERGED_JSON" | jq -r '
      "# Infra-Patrol Unified Diagnostic Report\n\n" +
      "- **Generated At**: `\(.generated_at)`\n" +
      "- **Summary**: OK=\(.summary.ok) | WARN=\(.summary.warn) | CRIT=\(.summary.crit)\n\n" +
      "## Findings\n\n" +
      "| Severity | Layer | Target | Category | Code | Runbook | Message |\n" +
      "| --- | --- | --- | --- | --- | --- | --- |\n" +
      (
        [.findings[] | "| \(.severity) | \(.layer) | `\(.target)` | \(.category) | `\(.code)` | \(if .runbook_id == "" then "-" else "`\(.runbook_id)`" end) | \(.message | gsub("[\\r\\n]+"; " ") | gsub("\\|"; "\\|")) |"]
        | join("\n")
      ) +
      "\n\n## Actionable Runbook Commands\n" +
      (
        [.findings[] | select(.severity == "WARN" or .severity == "CRIT") |
          "\n### [\(.severity)] `\(.target)` — `\(.code)` (\(.runbook_id))\n" +
          (if .runbook_title then "**\(.runbook_title)**\n\n" else "\n" end) +
          "```bash\n" + ((.runbook_commands // []) | join("\n")) + "\n```"
        ] | join("\n")
      )
    '
  )"
fi

if [[ -n "$OUT_FILE" ]]; then
  mkdir -p "$(dirname "$OUT_FILE")"
  printf '%s\n' "$RENDERED_OUT" > "$OUT_FILE"
fi

printf '%s\n' "$RENDERED_OUT"

# Exit 2 = findings at/above --fail-on (exit 1 stays reserved for usage/runtime errors).
if [[ -n "$FAIL_ON" ]] && printf '%s\n' "$MERGED_JSON" |
  jq -e --arg lvl "$FAIL_ON" '.summary.crit > 0 or ($lvl == "warn" and .summary.warn > 0)' >/dev/null; then
  exit 2
fi
