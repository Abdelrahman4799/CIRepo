#!/usr/bin/env bash
# M3 / Task 3.9: keep at most RELEASE_KEEP build releases (default 10).
# Never deletes: the newest build, or any build whose commit is one of the last 2 successful
# deployments of any GitHub environment (the deployed build and its rollback target).
set -euo pipefail
repo="$GITHUB_REPOSITORY"; keep="${RELEASE_KEEP:-}"; keep="${keep:-10}"
[[ "$keep" =~ ^[0-9]+$ && "$keep" -ge 1 ]] || { echo "::error::RELEASE_KEEP must be a number >= 1."; exit 1; }

protected=""
for env in $(gh api "repos/$repo/environments" --jq '.environments[].name' 2>/dev/null || true); do
  n=0
  for d in $(gh api "repos/$repo/deployments?environment=$env&per_page=50" --jq '.[] | "\(.id):\(.sha)"'); do
    state=$(gh api "repos/$repo/deployments/${d%%:*}/statuses?per_page=1" --jq '.[0].state // ""')
    if [[ "$state" == "success" ]]; then
      protected+=" ${d##*:}"; echo "Protected: ${d##*:} (environment $env)"
      n=$((n + 1)); (( n >= 2 )) && break
    fi
  done
done

mapfile -t builds < <(gh release list -R "$repo" --limit 1000 --json tagName --jq '.[].tagName' \
  | sed -nE 's/^build-([0-9]+)$/\1/p' | sort -rn)
echo "Build releases: ${#builds[@]}, keep: $keep"
i=0
for n in "${builds[@]}"; do
  i=$((i + 1)); tag="build-$n"
  if (( i <= keep )); then echo "KEEP    $tag (newest $keep)"; continue; fi
  sha=$(gh api "repos/$repo/git/ref/tags/$tag" --jq '.object.sha')
  if [[ " $protected " == *" $sha "* ]]; then echo "KEEP    $tag (deployed or rollback target)"; continue; fi
  gh release delete "$tag" -R "$repo" --yes
  echo "DELETED $tag (release and package; the tag stays as a record)"
done
