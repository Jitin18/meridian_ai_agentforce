#!/usr/bin/env bash
# Check-only deployment of force-app with Meridian Apex tests. Nothing is persisted in the org.
# Usage: demo/scripts/validate_salesforce.sh <org-alias> [out.json]
set -euo pipefail
ORG="${1:?org alias required}"
OUT="${2:-evaluation/reports/salesforce-validate.json}"
mkdir -p "$(dirname "$OUT")"
TESTS=(NxOpsEventIngestionTest NxOpsOrchestratorTest NxOpsExecutionTest NxOpsUnitTest NxOpsAgentActionsTest)
ARGS=(); for t in "${TESTS[@]}"; do ARGS+=(--tests "$t"); done
sf project deploy validate --source-dir force-app -o "$ORG" --test-level RunSpecifiedTests "${ARGS[@]}" \
  --coverage-formatters json-summary --wait 30 --json > "$OUT" 2>/dev/null || true
python3 "$(dirname "$0")/summarize_deploy.py" "$OUT"
