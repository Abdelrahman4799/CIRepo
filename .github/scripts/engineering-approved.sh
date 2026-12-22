#!/usr/bin/env bash
# Exit 0 when the PR has an APPROVED review (on any commit) from a member of the
# Engineering group listed in ENGINEERING_REVIEWERS (space-separated GitHub logins).
# Trial repo: a repo variable. Real repo: the @enspct/engineering team members.
set -euo pipefail
: "${REPO:?}" "${PR_NUMBER:?}" "${ENGINEERING_REVIEWERS:?ENGINEERING_REVIEWERS is not set}"
approvers=$(gh api --paginate "repos/${REPO}/pulls/${PR_NUMBER}/reviews" \
  --jq '[.[] | {u: .user.login, s: .state}] | group_by(.u) | map(last) | .[] | select(.s == "APPROVED") | .u')
for login in $approvers; do
  for eng in $ENGINEERING_REVIEWERS; do
    if [[ "${login,,}" == "${eng,,}" ]]; then
      echo "Engineering approval found: ${login}"
      exit 0
    fi
  done
done
echo "No Engineering approval yet (allowed: ${ENGINEERING_REVIEWERS})."
exit 1
