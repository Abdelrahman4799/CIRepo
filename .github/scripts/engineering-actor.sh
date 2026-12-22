#!/usr/bin/env bash
# Exit 0 when ACTOR (the person who started the run) is in the Engineering group.
# Trial repo: repo variable ENGINEERING_REVIEWERS (space-separated logins).
# Real repo: replace with a membership check of @enspct/engineering.
set -euo pipefail
: "${ACTOR:?}" "${ENGINEERING_REVIEWERS:?ENGINEERING_REVIEWERS is not set}"
for eng in $ENGINEERING_REVIEWERS; do
  if [[ "${ACTOR,,}" == "${eng,,}" ]]; then echo "Started by Engineering member ${ACTOR}."; exit 0; fi
done
echo "::error::${ACTOR} is not in the Engineering group (allowed: ${ENGINEERING_REVIEWERS})."
exit 1
