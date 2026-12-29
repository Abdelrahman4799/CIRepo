#!/usr/bin/env bash
# Exit 0 when the PR has an APPROVED review from a member of the Engineering team.
# The team is .github/engineering-team.txt on main (HEAD^1 of the PR merge commit), not the PR's own copy.
set -euo pipefail
: "${REPO:?}" "${PR_NUMBER:?}"
team=$(git show 'HEAD^1:.github/engineering-team.txt' | sed 's/#.*//' | tr -s '[:space:],' ' ') || { echo "::error::.github/engineering-team.txt is missing on main."; exit 1; }
approvers=$(gh api --paginate "repos/${REPO}/pulls/${PR_NUMBER}/reviews" \
  --jq '[.[] | {u: .user.login, s: .state}] | group_by(.u) | map(last) | .[] | select(.s == "APPROVED") | .u')
for login in $approvers; do
  for eng in $team; do
    if [[ "${login,,}" == "${eng,,}" ]]; then
      echo "Engineering approval found: ${login}"
      exit 0
    fi
  done
done
echo "No Engineering approval yet (allowed: ${team})."
exit 1
