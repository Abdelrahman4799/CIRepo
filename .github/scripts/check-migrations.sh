#!/usr/bin/env bash
# Task 2.14: SQL migrations added by a PR must be expand-only.
# Fails when a new migration's Up() drops/renames/alters schema, or when an
# existing migration file is edited. Usage: check-migrations.sh <base-sha> <head-sha>
set -euo pipefail
base="$1"; head="$2"
pattern='migrationBuilder\.(DropColumn|DropTable|RenameColumn|RenameTable|RenameIndex|DropIndex|AlterColumn|DropForeignKey|DropPrimaryKey|DropUniqueConstraint|DropCheckConstraint|DropSchema|DropSequence)|\b(DROP|TRUNCATE)[[:space:]]+(TABLE|COLUMN|INDEX|CONSTRAINT|SCHEMA)\b|\bsp_rename\b'
violations=0

is_migration() { [[ "$1" == */Migrations/*.cs && "$1" != *.Designer.cs && "$1" != *ModelSnapshot.cs ]]; }

while IFS=$'\t' read -r status path; do
  [[ -z "${path:-}" ]] && continue
  is_migration "$path" || continue
  if [[ "$status" != A* ]]; then
    echo "::error file=${path}::Existing migration was changed (${status}). Add a new migration instead."
    violations=$((violations + 1))
    continue
  fi
  # Only the Up() body matters; Down() normally drops what Up() created.
  up_body=$(awk '/override void Up\(/{f=1} /override void Down\(/{f=0} f' "$path")
  if hits=$(grep -nE "$pattern" <<<"$up_body"); then
    while IFS= read -r line; do
      echo "::error file=${path}::Contract (non expand-only) change in Up(): ${line#*:}"
    done <<<"$hits"
    violations=$((violations + 1))
  fi
done < <(git diff --name-status --no-renames "${base}...${head}")

if (( violations > 0 )); then
  echo "Found ${violations} migration problem(s)."
  exit 1
fi
echo "All new migrations are expand-only."
