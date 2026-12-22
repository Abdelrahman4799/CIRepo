#!/usr/bin/env bash
# M3 / Task 3.7: reserve the next build number for a commit by creating tag build-<N>.
# N = highest existing build-<N> tag + 1. Creating the tag is atomic: if another run took N
# first, GitHub answers 422 and this script tries N+1. Writes number= and tag= to $GITHUB_OUTPUT.
# Usage: release-number.sh <commit sha>   (needs GH_TOKEN with contents:write, GITHUB_REPOSITORY)
set -euo pipefail
sha="$1"; repo="$GITHUB_REPOSITORY"
refs=$(gh api --paginate "repos/$repo/git/matching-refs/tags/build-" --jq '.[] | "\(.ref) \(.object.sha)"')

# One package per merge: refuse a second package for the same commit (for example a re-run).
existing=$(awk -v s="$sha" '$2 == s {sub("refs/tags/", "", $1); print $1}' <<<"$refs" | head -1)
if [[ -n "$existing" ]]; then
  echo "::error::Commit $sha already has build tag $existing. A merge makes exactly one package."
  exit 1
fi

max=$(sed -nE 's#^refs/tags/build-([0-9]+) .*#\1#p' <<<"$refs" | sort -n | tail -1)
n=$(( ${max:-0} + 1 ))
for _ in $(seq 1 20); do
  if gh api -X POST "repos/$repo/git/refs" -f ref="refs/tags/build-$n" -f sha="$sha" --silent 2>/dev/null; then
    echo "Reserved build-$n for $sha"
    { echo "number=$n"; echo "tag=build-$n"; } >> "$GITHUB_OUTPUT"
    exit 0
  fi
  n=$((n + 1))
done
echo "::error::Could not reserve a build number."
exit 1
