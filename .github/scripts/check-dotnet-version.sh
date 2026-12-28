#!/usr/bin/env bash
# Is the .NET runtime inside our release package missing security fixes? No package scan sees it: the package is
# self-contained and its runtime comes with the SDK pinned in global.json.
# Compares that SDK with Microsoft's official release list. An old version is written to <output folder>/dotnet.md
# and does not fail the run. It fails only when the comparison could not be done.
# Usage: check-dotnet-version.sh <output folder>      Env: API_DIR
set -euo pipefail
out="$1"; : "${API_DIR:?}"; mkdir -p "$out"; rm -f "$out/dotnet.md"
fail() { echo "::error::$1"; exit 1; }
file="$API_DIR/global.json"
sdk=$(jq -er '.sdk.version' "$file") || fail "No SDK version in $file."
channel=$(cut -d. -f1,2 <<<"$sdk"); band="${sdk%??}"      # 10.0.405 -> 10.0 and 10.0.4 (same SDK series)
list=$(mktemp)
curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-all-errors -o "$list" \
  "https://builds.dotnet.microsoft.com/dotnet/release-metadata/$channel/releases.json" \
  && jq -e '.releases | length > 0' "$list" > /dev/null || fail "Microsoft's .NET release list could not be read. Re-run the job later."

# The list is sorted newest first: everything before our own release is newer.
result=$(jq -e --arg sdk "$sdk" --arg band "$band" '
  def sdks: [.sdk?.version, (.sdks // [])[].version] | map(select(.)) | unique;
  .releases as $r
  | ([$r | to_entries[] | select(.value | sdks | index($sdk)) | .key][0]) as $i
  | if $i == null then error("unknown") else . end
  | [$r[:$i][] | select(.security)] as $fixes
  | { ours: $r[$i].runtime.version, eol: (."support-phase" == "eol"), eolDate: ."eol-date",
      behind: ($fixes | length), cves: ([$fixes[]."cve-list"[]?."cve-id"] | unique | length),
      latest: $r[0].runtime.version,
      sdk: (([$r[0] | sdks[] | select(startswith($band) and length == ($sdk | length))] | last) // ."latest-sdk") }' "$list") \
  || fail "SDK $sdk of $file is not in Microsoft's release list."
get() { jq -r ".$1" <<<"$result"; }
echo "We ship .NET $(get ours) (SDK $sdk). Newest: $(get latest)."
{
  if [[ $(get behind) -gt 0 ]]; then
    echo "### .NET is missing security fixes"
    echo
    echo "We ship .NET $(get ours). Since then Microsoft released $(get behind) security update(s) that fix $(get cves) known problem(s)."
    echo "Change \`version\` in \`$file\` from \`$sdk\` to \`$(get sdk)\` (.NET $(get latest)) in a PR."
    echo
  fi
  if [[ $(get eol) == true ]]; then
    echo "### .NET $channel is no longer supported"
    echo
    echo "Support ended on $(get eolDate), so new problems are not fixed any more. Move to a newer .NET version."
    echo
  fi
} > "$out/dotnet.md"
if [[ -s "$out/dotnet.md" ]]; then tee -a "$GITHUB_STEP_SUMMARY" < "$out/dotnet.md"
else rm "$out/dotnet.md"; echo "OK: no .NET security fix is missing."; fi
