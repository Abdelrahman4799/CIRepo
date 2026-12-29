#!/usr/bin/env bash
# Task 2.14: SQL migrations added by a PR must be expand-only, so the previous release keeps working.
# Checks the RESULT, not the text: applies main's migrations to a throwaway SQL Server, then the PR's,
# and compares the two schemas. How the SQL is written does not matter.
# Data changes (DELETE, UPDATE, ...) leave no trace in a schema: those are found by words in the new SQL.
#
# Usage: check-migrations.sh <main folder> <PR folder>      Env: API_DIR, API_PROJECT, DB_CONTEXT (optional)
# Exit:  0 = expand-only   1 = needs an Engineering approval   2 = the check itself could not run
set -euo pipefail
base=$(cd "$1" && pwd); head=$(cd "$2" && pwd)
: "${API_DIR:?}" "${API_PROJECT:?}"
work=$(mktemp -d); box="migcheck-$$"
trap 'docker rm -f "$box" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
broken() { echo "::error::$1"; exit 2; }

# 1. The full SQL script of each side (idempotent, the same kind the release package contains).
ef_version=$(grep -ohE 'Microsoft\.EntityFrameworkCore[.A-Za-z]*" Version="[^"]+' "$head/$API_PROJECT" | head -1 | sed 's/.*Version="//' || true)
[[ -n "$ef_version" ]] || broken "No Microsoft.EntityFrameworkCore package version in $API_PROJECT."
dotnet tool install dotnet-ef --version "$ef_version" --tool-path "$work/ef" >/dev/null || broken "Could not install dotnet-ef $ef_version."
script() { # script <repo folder> <out file>
  local ctx=(); [[ -z "${DB_CONTEXT:-}" ]] || ctx=(--context "$DB_CONTEXT")
  (cd "$1/$API_DIR" && dotnet restore "$1/$API_PROJECT" &&
    "$work/ef/dotnet-ef" migrations script --idempotent --project "$1/$API_PROJECT" "${ctx[@]}" --output "$2") >"$2.log" 2>&1
}
script "$base" "$work/base.sql" & base_job=$!
script "$head" "$work/head.sql" || { tail -30 "$work/head.sql.log"; broken "Could not create the SQL script of this PR."; }
wait "$base_job" || { tail -30 "$work/base.sql.log"; broken "Could not create the SQL script of main."; }
sed -i 's/^\xEF\xBB\xBF//; s/\r$//' "$work/base.sql" "$work/head.sql"

diff -d "$work/base.sql" "$work/head.sql" > "$work/changes" || true
if [[ ! -s "$work/changes" ]]; then echo "This PR does not change any migration."; exit 0; fi
problems=0
problem() { echo "::error::$1"; problems=$((problems + 1)); }

# 2. SQL that is already on main must not change: it has already run on qa and staging.
if grep -q '^<' "$work/changes"; then
  problem "A migration that is already on main was changed or removed. Add a new migration instead. First changed line: $(grep -m1 '^<' "$work/changes" | cut -c3-160)"
fi

# 3. Data changes in the new SQL (any case; comments and ON DELETE / ON UPDATE rules of foreign keys are skipped).
data=$(sed -n 's/^> //p' "$work/changes" | sed -E 's/--.*$//; s/\b(ON|AFTER|FOR|OF)[[:space:]]+(DELETE|UPDATE)\b//Ig; s/\bUPDATE[[:space:]]+STATISTICS\b//Ig' \
  | grep -iE '\b(DELETE|UPDATE|TRUNCATE|MERGE)\b' || true)
if [[ -n "$data" ]]; then
  while IFS= read -r line; do problem "The migration changes or deletes existing data: $(sed -E 's/^[[:space:]]+//' <<<"$line" | cut -c1-160)"; done <<<"$data"
fi

# 4. Apply both to a real SQL Server and compare.
pw="Ci-$(openssl rand -hex 16)-Aa1!"; echo "::add-mask::$pw"
docker run -d --name "$box" -e ACCEPT_EULA=Y -e "MSSQL_SA_PASSWORD=$pw" mcr.microsoft.com/mssql/server:2022-latest >/dev/null || broken "SQL Server did not start."
sql() { docker exec -e "SQLCMDPASSWORD=$pw" "$box" /opt/mssql-tools18/bin/sqlcmd -C -b -I -S localhost -U sa "$@"; }
up=""
for _ in $(seq 1 60); do if sql -Q "SELECT 1" >/dev/null 2>&1; then up=1; break; fi; sleep 2; done
[[ -n "$up" ]] || { docker logs "$box" | tail -20; broken "SQL Server did not start."; }
sql -Q "CREATE DATABASE migcheck" || broken "Could not create the test database."

# One line per object: kind <tab> name <tab> definition. object_id / column_id reveal "drop and add again".
cat > "$work/schema.sql" <<'SQL'
SET NOCOUNT ON;
WITH t AS (SELECT object_id, CONCAT(SCHEMA_NAME(schema_id), '.', name) AS name FROM sys.tables WHERE is_ms_shipped = 0 AND name <> '__EFMigrationsHistory')
SELECT CONVERT(nvarchar(4000), line) FROM (
  SELECT CONCAT('table', CHAR(9), name, CHAR(9), object_id) AS line FROM t
  UNION ALL
  SELECT CONCAT('column', CHAR(9), t.name, '.', c.name, CHAR(9), c.column_id, ' ', TYPE_NAME(c.user_type_id), '(', c.max_length, ',', c.precision, ',', c.scale, ') ',
    IIF(c.is_nullable = 1, 'optional', 'required'), IIF(c.is_identity = 1, ' identity', ''), IIF(c.is_computed = 1, ' computed', ''), ' ', c.collation_name)
    FROM sys.columns c JOIN t ON t.object_id = c.object_id
  UNION ALL
  SELECT CONCAT('default', CHAR(9), t.name, '.', c.name, CHAR(9)) FROM sys.columns c JOIN t ON t.object_id = c.object_id WHERE c.default_object_id <> 0
  UNION ALL
  SELECT CONCAT('index', CHAR(9), t.name, '.', i.name, CHAR(9), IIF(i.is_unique = 1, 'unique ', ''),
    (SELECT STRING_AGG(CONCAT('[', COL_NAME(k.object_id, k.column_id), ']'), ',') FROM sys.index_columns k WHERE k.object_id = i.object_id AND k.index_id = i.index_id AND k.is_included_column = 0))
    FROM sys.indexes i JOIN t ON t.object_id = i.object_id WHERE i.name IS NOT NULL
  UNION ALL
  SELECT CONCAT('foreign key', CHAR(9), t.name, '.', f.name, CHAR(9),
    (SELECT STRING_AGG(CONCAT('[', COL_NAME(k.parent_object_id, k.parent_column_id), ']'), ',') FROM sys.foreign_key_columns k WHERE k.constraint_object_id = f.object_id))
    FROM sys.foreign_keys f JOIN t ON t.object_id = f.parent_object_id
  UNION ALL
  SELECT CONCAT('check rule', CHAR(9), t.name, '.', k.name, CHAR(9)) FROM sys.check_constraints k JOIN t ON t.object_id = k.parent_object_id
  UNION ALL
  SELECT CONCAT(CASE o.type WHEN 'V' THEN 'view' WHEN 'P' THEN 'procedure' WHEN 'SO' THEN 'sequence' WHEN 'SN' THEN 'synonym' WHEN 'TR' THEN 'trigger' ELSE 'function' END,
    CHAR(9), SCHEMA_NAME(o.schema_id), '.', o.name, CHAR(9)) FROM sys.objects o WHERE o.is_ms_shipped = 0 AND o.type IN ('V','P','SO','SN','TR','FN','IF','TF')
) x ORDER BY line;
SQL
docker cp "$work/." "$box:/tmp/mig" >/dev/null
docker exec -u 0 "$box" chmod -R a+rX /tmp/mig
apply() { sql -d migcheck -i "/tmp/mig/$1.sql" >"$work/$1.out" 2>&1 || { tail -20 "$work/$1.out"; broken "The migrations of $2 fail on SQL Server."; }; }
schema() { sql -d migcheck -h -1 -W -w 65535 -i /tmp/mig/schema.sql | tr -d '\r' | grep -v '^$' > "$1" || true; }
apply base main; schema "$work/before"
apply head "this PR"; schema "$work/after"
[[ -s "$work/after" ]] || broken "The test database has no tables after the migrations of this PR."

awk -F'\t' '
  NR == FNR { old[$1 FS $2] = $3; next }
  { new[$1 FS $2] = $3 }
  END {
    for (k in old) { split(k, p, FS); kind = p[1]; name = p[2]; table = name; sub(/\.[^.]*$/, "", table)
      if (!(k in new)) {
        if (kind != "table" && !(("table" FS table) in new) && (("table" FS table) in old)) continue   # reported with its table
        if (kind == "default" && !(("column" FS name) in new)) continue                                 # reported with its column
        print kind " " name " was removed or renamed"
      } else if (old[k] != new[k]) {
        if (kind == "table") print "table " name " was dropped and created again (its data is lost)"
        else if (kind == "column") {
          if (old["table" FS table] != new["table" FS table]) continue
          split(old[k], a, " "); split(new[k], b, " ")
          if (a[1] != b[1]) print "column " name " was dropped and added again (its data is lost)"
          else { x = old[k]; y = new[k]; sub(/^[0-9]+ /, "", x); sub(/^[0-9]+ /, "", y); print "column " name " was changed from \"" x "\" to \"" y "\"" }
        }
        else if (kind == "index" && new[k] !~ /^unique/) continue
        else print kind " " name " was changed from \"" old[k] "\" to \"" new[k] "\""
      }
    }
    for (k in new) { if (k in old) continue
      split(k, p, FS); kind = p[1]; name = p[2]; table = name; sub(/\.[^.]*$/, "", table)
      if (!(("table" FS table) in old)) continue                                                         # new table: always fine
      if (kind == "column" && new[k] ~ / required/ && new[k] !~ / (identity|computed|timestamp)/ && !(("default" FS name) in new))
        print "new column " name " is required and has no default: the previous release cannot insert rows any more"
      if (kind == "check rule") print "new check rule " name " on an existing table can refuse data of the previous release"
      if (kind == "foreign key" || (kind == "index" && new[k] ~ /^unique/)) {
        n = split(new[k], c, /[\[\]]/)
        for (i = 2; i <= n; i += 2) if (("column" FS table "." c[i]) in old) { print "new " (kind == "index" ? "unique index" : kind) " " name " on an existing column can refuse data of the previous release"; break }
      }
    }
  }' "$work/before" "$work/after" | sort > "$work/found"
while IFS= read -r line; do problem "Not expand-only: $line."; done < "$work/found"

echo "Schema changes of this PR (< main, > PR):"; diff "$work/before" "$work/after" | grep '^[<>]' | tr '\t' ' ' || echo "(none)"
if (( problems > 0 )); then echo "Found $problems problem(s)."; exit 1; fi
echo "All new migrations are expand-only."
