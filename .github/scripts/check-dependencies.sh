#!/usr/bin/env bash
# Fails on dependencies with known vulnerabilities. Low ones do not count.
#   PR gate (Req 3):        check-dependencies.sh <main folder> <PR folder>    what the PR adds: Medium, High, Critical
#   Release build (Req 4):  check-dependencies.sh --all <folder>               everything: High, Critical (Medium: warning)
# Releases do not stop for Medium: a new one in a package that we already use would block every release until it has a fix.
# Env: API_DIR, API_SOLUTION (paths relative to the repo root)
#
# Free replacement for GitHub's dependency review, which needs GitHub Code Security on private repos.
#
# Tools: `pnpm audit` for npm and `dotnet list package --vulnerable` for NuGet, transitive and dev packages
# included. For a PR, both versions are scanned now. What is already on main is listed but does not block: the
# full scan of the release build covers it.
# A version that cannot be scanned fails the check. Only a main version that cannot be scanned counts as
# "nothing known", so everything found in the PR is treated as new.
set -euo pipefail
usage='usage: check-dependencies.sh <main folder> <PR folder> | --all <folder>'
base=${1:?$usage}; head=${2:?$usage}; all=false; of=' of this PR'
if [[ $base == --all ]]; then all=true; of=''; fi
: "${API_DIR:?}" "${API_SOLUTION:?}"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# Each scan prints: ecosystem, severity, package, version, advisory (tab separated).
scan_npm() {
  local dir=$1 json="$tmp/npm.json"
  [[ -f "$dir/package.json" || -f "$dir/pnpm-lock.yaml" ]] || return 0
  # The exit code is 1 both for "found something" and for "could not scan": look at the answer instead.
  (cd "$dir" && pnpm audit --json) > "$json" 2> "$tmp/npm.err" || true
  if ! jq -e '(.advisories | type) == "object" and (.metadata | type) == "object"' "$json" > /dev/null 2>&1; then
    echo "pnpm audit gave no result:" >&2; head -c 1000 "$json" >&2; head -c 1000 "$tmp/npm.err" >&2
    return 1
  fi
  jq -r '.advisories[] | . as $a | .findings[]
         | ["npm", $a.severity, $a.module_name, .version, $a.url] | @tsv' "$json"
}
scan_nuget() {
  local dir=$1 json="$tmp/nuget.json"
  if [[ ! -f "$dir/$API_SOLUTION" ]]; then echo "$API_SOLUTION not found." >&2; return 1; fi
  local locked=false; [[ -z "$(cd "$dir" && git ls-files '*packages.lock.json')" ]] || locked=true
  # Run from API_DIR so its global.json picks the pinned SDK. NuGetAudit is off for the restore only: with
  # warnings as errors it would stop here, before main and the PR can be compared. For the same reason the
  # list command gets --no-restore: it would otherwise restore again, with NuGetAudit on.
  if ! (cd "$dir/$API_DIR" && dotnet restore "$dir/$API_SOLUTION" -p:NuGetAudit=false -p:RestoreLockedMode="$locked") > "$tmp/nuget.log" 2>&1; then
    echo "dotnet restore failed:" >&2; tail -n 15 "$tmp/nuget.log" >&2; return 1
  fi
  # Always ask nuget.org: for a feed without vulnerability data the command says "no vulnerable packages",
  # with no warning.
  if ! (cd "$dir/$API_DIR" && dotnet list "$dir/$API_SOLUTION" package --vulnerable --include-transitive --no-restore \
          --source https://api.nuget.org/v3/index.json --format json) > "$json" 2> "$tmp/nuget.err" \
     || ! jq -e '(.projects | type) == "array" and (.projects | length) > 0
                 and ([.problems[]? | select(.level == "error")] | length) == 0' "$json" > /dev/null 2>&1; then
    echo "dotnet list package gave no result:" >&2; head -c 1500 "$json" >&2; head -c 1000 "$tmp/nuget.err" >&2
    return 1
  fi
  jq -r '.projects[].frameworks[]? | (.topLevelPackages // []) + (.transitivePackages // []) | .[]
         | . as $p | .vulnerabilities[]?
         | ["nuget", (.severity | ascii_downcase), $p.id, $p.resolvedVersion, .advisoryurl] | @tsv' "$json"
}

head=$(cd "$head" && pwd); $all || base=$(cd "$base" && pwd)
: > "$tmp/base"; : > "$tmp/head"
for kind in npm nuget; do
  if ! "scan_$kind" "$head" > "$tmp/one"; then
    echo "::error::The $kind packages$of could not be scanned (see above). Fix the error, or re-run the job if the service was down."
    exit 1
  fi
  cat "$tmp/one" >> "$tmp/head"
  if $all; then continue; fi
  if "scan_$kind" "$base" > "$tmp/one"; then cat "$tmp/one" >> "$tmp/base"
  else echo "::warning::The $kind packages of main could not be scanned: everything found in the PR counts as new."; fi
done

# npm and NuGet call Medium "moderate".
serious() { sed -E 's/^(\w+\t)moderate\t/\1medium\t/' "$1" | { grep -P '^\w+\t(medium|high|critical)\t' || true; } | sort -u; }
serious "$tmp/base" > "$tmp/base.s"; serious "$tmp/head" > "$tmp/head.s"
comm -13 "$tmp/base.s" "$tmp/head.s" > "$tmp/new"; comm -12 "$tmp/base.s" "$tmp/head.s" > "$tmp/old"

if [[ -s "$tmp/old" ]]; then
  echo "Already on main, not added by this PR (not blocking here; the release build stops for High/Critical):"
  sed 's/^/  /' "$tmp/old"
fi
new='New '; levels='Medium/High/Critical'
if $all; then
  new=''; levels='High/Critical'
  while IFS=$'\t' read -r kind severity name version url; do
    [[ $severity != medium ]] || echo "::warning::MEDIUM vulnerability, not blocking the release: $name $version ($kind) $url"
  done < "$tmp/new"
  sed -i -E '/^\w+\tmedium\t/d' "$tmp/new"
fi
if [[ -s "$tmp/new" ]]; then
  while IFS=$'\t' read -r kind severity name version url; do
    echo "::error::$new${severity^^} vulnerability: $name $version ($kind) $url"
  done < "$tmp/new"
  echo "Found $(wc -l < "$tmp/new") ${new,,}$levels vulnerability(ies). Use a fixed version or another package."
  exit 1
fi
if $all; then echo "OK: no dependency has a $levels vulnerability."
else echo "OK: this PR adds no dependency with a $levels vulnerability."; fi
