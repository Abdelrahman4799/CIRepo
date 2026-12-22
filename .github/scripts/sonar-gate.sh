#!/usr/bin/env bash
# Task 2.11: SonarQube quality gate for bugs, security hotspots and duplication,
# with NO coverage block (Req 3). The free SonarQube Cloud plan only allows the
# built-in "Sonar way" gate, so this script reads that gate's result and ignores
# every coverage condition. Usage: sonar-gate.sh <report-task.txt>
set -euo pipefail
: "${SONAR_TOKEN:?}"
report="$1"
# Token goes to curl via a config stream: not on the command line, not in the process list.
api() { printf 'user = "%s:"\n' "$SONAR_TOKEN" | curl --proto '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 -sSf --config - "$1"; }

ce_url=$(grep '^ceTaskUrl=' "$report" | cut -d= -f2-)
server=$(grep '^serverUrl=' "$report" | cut -d= -f2-)
[[ -n "$ce_url" && -n "$server" ]] || { echo "::error::report-task.txt has no ceTaskUrl/serverUrl."; exit 1; }

# Wait for SonarQube to finish processing the analysis (max 5 minutes).
for _ in $(seq 1 60); do
  status=$(api "$ce_url" | jq -r '.task.status')
  case "$status" in
    SUCCESS) break ;;
    FAILED|CANCELED) echo "::error::Sonar background task ${status}."; exit 1 ;;
  esac
  sleep 5
done
[[ "$status" == "SUCCESS" ]] || { echo "::error::Sonar analysis did not finish in time."; exit 1; }

analysis_id=$(api "$ce_url" | jq -r '.task.analysisId // empty')
[[ -n "$analysis_id" ]] || { echo "::error::Sonar analysisId missing."; exit 1; }
result=$(api "${server}/api/qualitygates/project_status?analysisId=${analysis_id}")

# Never pass vacuously: the gate must return at least one condition.
if ! echo "$result" | jq -e '(.projectStatus.conditions // []) | length > 0' >/dev/null; then
  echo "::error::Sonar quality gate returned no conditions."
  exit 1
fi

echo "Quality gate conditions:"
echo "$result" | jq -r '.projectStatus.conditions[] | "  \(.metricKey): \(.status) (actual \(.actualValue // "-"), limit \(.errorThreshold // "-"))"'

failed=$(echo "$result" | jq -r '[.projectStatus.conditions[] | select(.status == "ERROR") | select(.metricKey | test("coverage") | not) | .metricKey] | join(", ")')
if [[ -n "$failed" ]]; then
  echo "::error::SonarQube quality gate failed on: ${failed}"
  exit 1
fi
echo "SonarQube quality gate passed (coverage conditions ignored by policy)."
