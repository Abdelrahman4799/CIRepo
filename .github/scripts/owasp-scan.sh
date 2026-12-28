#!/usr/bin/env bash
# Weekly second opinion on our dependencies with OWASP Dependency-Check: the published .NET backend and all npm packages.
# Findings are only reported (and written to <output folder>/owasp.md for the issue), because OWASP matches packages by name and gives false alarms. The run fails only when the
# scan itself could not be done, so "nothing found" always means that everything was really checked.
# Usage: owasp-scan.sh <output folder>      Env: API_DIR, API_PROJECT, OWASP_VERSION, OWASP_SHA256
set -euo pipefail
out="$1"; : "${API_DIR:?}" "${API_PROJECT:?}" "${OWASP_VERSION:?}" "${OWASP_SHA256:?}"
work="$RUNNER_TEMP/owasp"; mkdir -p "$work" "$out"; rm -f "$out/owasp.md"
fail() { echo "::error::$1"; exit 1; }

echo "--- Tool $OWASP_VERSION"
curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-all-errors -o "$work/tool.zip" \
  "https://github.com/dependency-check/DependencyCheck/releases/download/v$OWASP_VERSION/dependency-check-$OWASP_VERSION-release.zip"
echo "$OWASP_SHA256  $work/tool.zip" | sha256sum -c -
unzip -q "$work/tool.zip" -d "$work"
owasp() { "$work/dependency-check/bin/dependency-check.sh" --data "$work/data" "$@"; }

echo "--- Vulnerability database (official NVD files, no API key needed)"
feed='https://nvd.nist.gov/feeds/json/cve/2.0/nvdcve-2.0-{0}.json.gz'
for try in 1 2 3; do
  owasp --updateonly --nvdDatafeed "${NVD_FEED:-$feed}" && break
  (( try < 3 )) || fail "The vulnerability database could not be downloaded from NVD. Re-run the job later."
  echo "::warning::Database download failed, trying again."; sleep "${RETRY_WAIT:-60}"
done

echo "--- Publish the backend"
# From API_DIR, so that its global.json picks the SDK.
(cd "$API_DIR" && dotnet publish "$GITHUB_WORKSPACE/$API_PROJECT" --configuration Release \
  -p:NuGetAudit=false -p:OpenApiGenerateDocuments=false --output "$work/app")

echo "--- Scan"
owasp --noupdate --project "$GITHUB_REPOSITORY" --scan "$work/app" --scan "$GITHUB_WORKSPACE/pnpm-lock.yaml" \
  --suppression .github/owasp-suppressions.xml --disableOssIndex --disableCentral \
  --format HTML --format JSON --prettyPrint --out "$out" --log "$work/scan.log" \
  || fail "OWASP could not finish the scan (see above)."

report="$out/dependency-check-report.json"
[[ $(jq '[.scanInfo.analysisExceptions[]?] | length' "$report") -eq 0 ]] || fail "Part of the scan failed (see above)."
dlls=$(jq '[.dependencies[] | select((.fileName | endswith(".dll")) and (.packages // [] | length > 0))] | length' "$report")
(( dlls > 0 )) || fail "No .NET package was recognised, so the backend was not scanned."

list=$(jq -r '[.dependencies[] | select(.vulnerabilities) | .fileName as $f | .vulnerabilities[]
         | {s: (.severity | ascii_upcase), f: $f, n: .name}] | unique
         | sort_by({"CRITICAL": 0, "HIGH": 1, "MEDIUM": 2, "MODERATE": 2, "LOW": 3}[.s] // 4)[] | "| \(.s) | \(.f) | \(.n) |"' "$report")
if [[ -z "$list" ]]; then
  printf '### Weekly OWASP scan\n\nNothing found.\n' | tee -a "$GITHUB_STEP_SUMMARY"
else
  {
    echo "### Weekly OWASP scan"
    echo
    echo "$(wc -l <<<"$list") finding(s). Check each one: OWASP can match the wrong package. Hide false alarms in \`.github/owasp-suppressions.xml\`."
    echo
    echo "| Severity | Package | Vulnerability |"
    echo "|---|---|---|"
    head -200 <<<"$list"
    echo
  } | tee "$out/owasp.md" | tee -a "$GITHUB_STEP_SUMMARY"
fi
