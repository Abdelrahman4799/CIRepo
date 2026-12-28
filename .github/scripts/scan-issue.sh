#!/usr/bin/env bash
# Tells one person about the result of the weekly scan, with a single GitHub issue:
# findings -> open it and assign it to OWASP_OWNER, or update it and comment; nothing found -> close it.
# Usage: scan-issue.sh <report folder>      Env: GH_TOKEN, REPO, RUN_URL, OWASP_OWNER (GitHub login)
set -euo pipefail
dir="$1"; : "${REPO:?}" "${RUN_URL:?}"
title="Weekly security scan: action needed"; label=security-scan
# A complete scan always leaves its report here. Without it, "no findings" would mean nothing.
[[ -s "$dir/dependency-check-report.json" ]] || { echo "::error::No scan report found."; exit 1; }
# Normally there is one open issue at most. The list can lag a few seconds behind, so the real state of each issue is
# checked: findings must never go into an issue that was just closed.
# If GitHub does not answer, stop here (set -e) instead of opening a second issue.
list=$(gh issue list -R "$REPO" --label "$label" --state open --limit 100 --json number,title)
open=()
for n in $(jq -r --arg t "$title" '.[] | select(.title == $t) | .number' <<<"$list"); do
  state=$(gh api "repos/$REPO/issues/$n" --jq .state)
  [[ $state != open ]] || open+=("$n")
done
body=$(mktemp)
cat "$dir"/dotnet.md "$dir"/owasp.md > "$body" 2>/dev/null || true

if [[ ! -s "$body" ]]; then
  (( ${#open[@]} )) || echo "Nothing found and no open issue."
  for n in "${open[@]}"; do
    gh issue close "$n" -R "$REPO" --reason completed --comment "Resolved: the [latest scan]($RUN_URL) found nothing."
  done
  exit 0
fi
{ echo "---"; echo "[Open the scan]($RUN_URL) and download \`owasp-report\` for the details. This issue closes by itself after a scan without findings."; } >> "$body"
head -c 60000 "$body" > "$body.cut"      # GitHub allows 65536 characters

n="${open[0]:-}"
if [[ -n "$n" ]]; then
  gh issue edit "$n" -R "$REPO" --body-file "$body.cut" > /dev/null
  gh issue comment "$n" -R "$REPO" --body "Still open after the [latest scan]($RUN_URL). The list above is up to date."
else
  gh label create "$label" -R "$REPO" --color B60205 --description "Findings of the weekly security scan" 2>/dev/null || true
  n=$(gh issue create -R "$REPO" --title "$title" --label "$label" --body-file "$body.cut" | grep -oE '[0-9]+$')
fi
echo "Issue #$n is up to date."
if [[ -z "${OWASP_OWNER:-}" ]]; then
  echo "::warning::Nobody is assigned: set the repository variable OWASP_OWNER to a GitHub login."
elif ! gh issue edit "$n" -R "$REPO" --add-assignee "$OWASP_OWNER" > /dev/null; then
  echo "::warning::Could not assign '$OWASP_OWNER'. Check the variable OWASP_OWNER: the person needs access to this repository."
fi
