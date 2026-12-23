#!/usr/bin/env bash
# M3 / Tasks 3.6 and 3.8: build ONE offline Windows package from the checked commit.
#   <APP_NAME>-build-<N>-<sha7>/
#     app/                 self-contained win-x64 .NET backend (no .NET install needed on the server)
#     web/                 built web files
#     db/migrations.sql    idempotent SQL Server script (tested on SQL Server in the 'migrations' job)
#     config/              config templates: connection strings and secret-like values blanked
#     compatibility.json   server/client compatibility by build number
#     manifest.json        name, build, SHA, entry point, toolchain
#     install.ps1          offline installer (local files only)
#     SHA256SUMS           checksum of every file
# Env: NUMBER (0 = dry run), APP_NAME, API_DIR, API_PROJECT, WEB_DIST_DIR, MIGRATIONS_SQL, GITLEAKS, OUT_DIR, GITHUB_SHA,
#      ENV_SETTINGS (optional, comma list of per-environment plain settings)
set -euo pipefail
: "${NUMBER:?}" "${APP_NAME:?}" "${API_DIR:?}" "${API_PROJECT:?}" "${WEB_DIST_DIR:?}" "${MIGRATIONS_SQL:?}" "${GITLEAKS:?}" "${OUT_DIR:?}"
sha="$GITHUB_SHA"; label="build-$NUMBER"; [[ "$NUMBER" == "0" ]] && label="dryrun"
name="${APP_NAME}-${label}-${sha:0:7}"
work="$RUNNER_TEMP/pkgwork"; stage="$work/$name"
rm -rf "$work" "$OUT_DIR"; mkdir -p "$stage"/{app,web,db,config} "$OUT_DIR"
echo "Package: $name"

# --- Backend: self-contained win-x64 publish.
# Runtime packs for win-x64 are not in packages.lock.json unless the repo lists RuntimeIdentifiers,
# so this restore runs unlocked on the runner copy only. It must not change any locked dependency:
# the dependency sections of every packages.lock.json are compared before and after.
mapfile -t locks < <(git ls-files "*packages.lock.json")
deps() { jq -S '.dependencies | with_entries(select(.key | contains("/") | not))' "$1"; }
for f in "${locks[@]}"; do deps "$f" > "$work/$(echo "$f" | tr / _).before"; done
# Run from API_DIR so its global.json picks the pinned SDK.
(cd "$API_DIR" && dotnet publish "$GITHUB_WORKSPACE/$API_PROJECT" --configuration Release --runtime win-x64 --self-contained true \
  -p:RestoreLockedMode=false -p:OpenApiGenerateDocuments=false -p:DebugType=None -p:GenerateDocumentationFile=false --output "$stage/app")
for f in "${locks[@]}"; do
  if ! diff -q <(deps "$f") "$work/$(echo "$f" | tr / _).before" >/dev/null; then
    echo "::error::Publishing changed locked dependencies in $f. The package would not match the lockfile."
    diff <(deps "$f") "$work/$(echo "$f" | tr / _).before" | head -20
    exit 1
  fi
done
(( ${#locks[@]} )) && echo "Locked dependencies unchanged by the publish (${#locks[@]} lockfile(s) compared)."
git checkout -- $(git ls-files "*packages.lock.json") 2>/dev/null || true

entry="$(basename "$API_PROJECT" .csproj).exe"
if [[ ! -f "$stage/app/$entry" ]]; then
  entry=$(cd "$stage/app" && for e in *.exe; do [[ -f "${e%.exe}.dll" ]] && echo "$e"; done | head -1)
fi
[[ -n "$entry" && -f "$stage/app/$entry" ]] || { echo "::error::No app executable found in the publish output."; exit 1; }

# --- Config: no secrets in the package. Development settings are dropped. Every connection string and
# every secret-like key becomes a ${NAME} variable, in the app copy AND in the template. Each server fills
# them from its own environment credentials file at deploy time (CI-Kit M4, .github/deploy/deploy.ps1):
#   ConnectionStrings:*  -> Server=${DB_SERVER};Database=${DB_NAME};User Id=${DB_APP_USER};Password=${DB_APP_PASSWORD};...
#   Jwt:Secret           -> ${JWT__SECRET}   (the setting's path in capitals, joined with __)
rm -f "$stage/app"/appsettings.Development.json
scrub='def var($p): "${" + ($p | map(tostring | ascii_upcase) | join("__")) + "}";
  reduce (paths(type == "string")) as $p (.;
    if ($p | length) == 2 and $p[0] == "ConnectionStrings" then
      setpath($p; "Server=${DB_SERVER};Database=${DB_NAME};User Id=${DB_APP_USER};Password=${DB_APP_PASSWORD};TrustServerCertificate=True")
    elif ($p[-1] | tostring | test("password|passwd|pwd|secret|token|apikey|api_key|clientsecret|privatekey|connectionstring"; "i")) then
      setpath($p; var($p))
    else . end)'
for f in "$stage/app"/appsettings*.json; do
  [[ -f "$f" ]] || continue
  jq "$scrub" "$f" > "$f.tmp" && mv "$f.tmp" "$f"
done
src="$stage/app/appsettings.Production.json"; [[ -f "$src" ]] || src="$stage/app/appsettings.json"
if [[ -f "$src" ]]; then
  # The template never carries build information: that belongs to each release, not to server config.
  jq 'del(.Build)' "$src" > "$stage/config/appsettings.Production.template.json"
fi
# Plain settings that differ per environment (ENV_SETTINGS, e.g. "App:PublicUrl,Cors:Origins") become
# ${APP__PUBLICURL}-style variables in the template; each server fills them from its own
# <env>\config\settings.json at deploy time. Keys missing from appsettings are added.
if [[ -n "${ENV_SETTINGS:-}" ]]; then
  [[ -f "$stage/config/appsettings.Production.template.json" ]] || echo '{}' > "$stage/config/appsettings.Production.template.json"
  IFS=',' read -ra keys <<< "$ENV_SETTINGS"
  for k in "${keys[@]}"; do
    k="${k//[[:space:]]/}"; [[ -n "$k" ]] || continue
    var="$(tr '[:lower:]' '[:upper:]' <<< "${k//:/__}")"
    jq --arg k "$k" --arg v "\${$var}" 'setpath($k | split(":"); $v)' "$stage/config/appsettings.Production.template.json" > "$work/t.json"
    mv "$work/t.json" "$stage/config/appsettings.Production.template.json"
    echo "Per-environment setting: $k -> \${$var}"
  done
fi
# Build identity inside the app (the health page reads Build:Sha when the app supports it).
if [[ -f "$stage/app/appsettings.json" ]] && jq -e 'has("Build")' "$stage/app/appsettings.json" >/dev/null; then
  jq --arg s "$sha" --argjson n "$NUMBER" '.Build.Sha = $s | .Build.Number = $n' "$stage/app/appsettings.json" > "$work/a.json"
  mv "$work/a.json" "$stage/app/appsettings.json"
fi
jq -n --arg s "$sha" --argjson n "$NUMBER" '{build: $n, sha: $s}' > "$stage/app/build-info.json"

# --- Web files and migrations
cp -R "$WEB_DIST_DIR"/. "$stage/web/"
cp "$MIGRATIONS_SQL" "$stage/db/migrations.sql"

# --- Compatibility (server and client come from the same build). Optional repo override:
# release/compatibility.json with {"client": {"minServerBuild": <n>}}.
min_server="$NUMBER"
if [[ -f release/compatibility.json ]]; then min_server=$(jq -r ".client.minServerBuild // $NUMBER" release/compatibility.json); fi
jq -n --argjson n "$NUMBER" --arg s "$sha" --argjson m "$min_server" \
  '{build: $n, sha: $s, server: {build: $n}, client: {build: $n, minServerBuild: $m},
    rule: "A client build works with a server build >= client.minServerBuild."}' > "$stage/compatibility.json"

cp .github/release/install.ps1 "$stage/install.ps1"
jq -n --arg name "$name" --argjson n "$NUMBER" --arg s "$sha" --arg e "$entry" \
  --arg sdk "$(cd "$API_DIR" && dotnet --version)" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{name: $name, build: $n, sha: $s, entryPoint: $e, runtime: "win-x64 self-contained",
    dotnetSdk: $sdk, created: $created,
    contents: ["app/", "web/", "db/migrations.sql", "config/", "compatibility.json", "install.ps1", "SHA256SUMS"]}' \
  > "$stage/manifest.json"

# --- No secrets (Task 3.8): scan every file of the package.
"$GITLEAKS" dir "$stage" --no-banner --redact --exit-code 1
echo "Secret scan of the package: clean."

(cd "$stage" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
(cd "$work" && zip -qrX "$OUT_DIR/$name.zip" "$name")
(cd "$OUT_DIR" && sha256sum "$name.zip" > "$name.zip.sha256")
cp "$stage/manifest.json" "$OUT_DIR/manifest.json"
echo "name=$name" >> "$GITHUB_OUTPUT"
ls -la "$OUT_DIR"
