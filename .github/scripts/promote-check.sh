#!/usr/bin/env bash
# M4 / Tasks 4.3 and 4.4: may this build be promoted to staging?
#   - the build's package exists (deploys never rebuild);
#   - "qa passed": the build was deployed to qa and its health check passed (a qa deployment of the
#     build's SHA reached "success"), and, when QA_SIGNOFF_REQUIRED=true, QA set the commit status
#     "qa-signoff" to success on that SHA.
# TAG empty = the build qa runs now. Writes tag=<build-N> to GITHUB_OUTPUT.
set -euo pipefail
repo="$GITHUB_REPOSITORY"; tag="${TAG:-}"

if [[ -z "$tag" ]]; then
  for d in $(gh api "repos/$repo/deployments?environment=qa&per_page=50" --jq '.[] | "\(.id):\(.ref)"'); do
    latest=$(gh api "repos/$repo/deployments/${d%%:*}/statuses?per_page=1" --jq '.[0].state // ""')
    if [[ "$latest" == "success" && "${d#*:}" =~ ^build-[0-9]+$ ]]; then tag="${d#*:}"; break; fi
  done
  [[ -n "$tag" ]] || { echo "::error::No build is deployed on qa. Give the build to promote (build-<N>)."; exit 1; }
  echo "No build given: promoting the build qa runs now, $tag."
fi
[[ "$tag" =~ ^build-[0-9]+$ ]] || { echo "::error::'$tag' is not a build tag (build-<N>)."; exit 1; }

dir=$(mktemp -d)
if ! gh release download "$tag" -R "$repo" -p manifest.json -D "$dir" 2>/dev/null; then
  echo "::error::No release package for $tag. Deploys never rebuild: only published builds can be promoted."; exit 1
fi
# (Outputs are captured before grep -q: with pipefail an early grep exit could fail the pipe.)
assets=$(gh release view "$tag" -R "$repo" --json assets --jq '.assets[].name')
grep -q '\.zip$' <<<"$assets" || { echo "::error::Release $tag has no package zip."; exit 1; }
sha=$(jq -r .sha "$dir/manifest.json")
echo "$tag = $(jq -r .name "$dir/manifest.json") ($sha)"

passed=""
for id in $(gh api "repos/$repo/deployments?environment=qa&sha=$sha&per_page=50" --jq '.[].id'); do
  states=$(gh api "repos/$repo/deployments/$id/statuses?per_page=100" --jq '.[].state')
  if grep -qx success <<<"$states"; then passed=1; break; fi
done
[[ -n "$passed" ]] || { echo "::error::$tag has not passed qa (no successful qa deploy of $sha). Deploy it to qa first."; exit 1; }
echo "qa passed: $tag was deployed to qa and its health check passed."

if [[ "${QA_SIGNOFF_REQUIRED:-false}" == "true" ]]; then
  state=$(gh api "repos/$repo/commits/$sha/status" --jq '[.statuses[] | select(.context == "qa-signoff")][0].state // ""')
  [[ "$state" == "success" ]] || { echo "::error::QA has not signed off $tag (commit status qa-signoff on $sha is '${state:-missing}')."; exit 1; }
  echo "QA signed off $tag."
fi
echo "tag=$tag" >> "$GITHUB_OUTPUT"
