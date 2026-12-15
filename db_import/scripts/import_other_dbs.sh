#!/bin/bash
# Imports a multi-database dump (mysqldump --databases / --all-databases,
# e.g. full_dbs_DD-MM-YYYY_HHMMSS.sql) into the docker MySQL.
#
# Usage: import_other_dbs.sh /PATH/TO/full_dbs.sql [--dry-run]
#
# Each database section ("-- Current Database: `name`") is imported as-is
# (the dump's own CREATE DATABASE / USE statements pick the target).
# These sections are always SKIPPED for safety:
#   - $MYSQL_DATABASE (flow_api; imported separately by import_chunks.sh)
#   - mysql, sys, information_schema, performance_schema (system DBs: would
#     overwrite users/passwords)
# Extra databases to skip: SKIP_DATABASES="db1,db2" in .env or environment.
#
# --dry-run only lists which databases would be imported / skipped.
set -uo pipefail

. "$(cd "$(dirname "$0")" && pwd)/load_env.sh"
DOCKER_CONTAINER="${DOCKER_CONTAINER:-mysql}"
MYSQL_USER="${MYSQL_USER:-root}"
MYSQL_PASSWORD="${MYSQL_PASSWORD:-password}"
MYSQL_DATABASE="${MYSQL_DATABASE:-flow_api}"
SKIP_LIST="$MYSQL_DATABASE,mysql,sys,information_schema,performance_schema${SKIP_DATABASES:+,$SKIP_DATABASES}"

usage() {
  echo "Usage: $0 /PATH/TO/full_dbs.sql [--dry-run]" >&2
  exit 1
}

[ $# -ge 1 ] || usage
DUMP_FILE="$1"
shift
DRY_RUN="false"
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN="true" ;;
    *) echo "Unknown option: $arg" >&2; usage ;;
  esac
done

if [ ! -f "$DUMP_FILE" ]; then
  echo "Dump file not found: $DUMP_FILE" >&2
  exit 1
fi

# Only the comment headers are read here, not the data.
DBS="$(grep -a -oE '^-- Current Database: `[^`]+`' "$DUMP_FILE" | cut -d'`' -f2 | awk '!seen[$0]++')"
if [ -z "$DBS" ]; then
  echo "No '-- Current Database:' sections found in $DUMP_FILE." >&2
  echo "It does not look like a multi-database dump; refusing to guess the target database." >&2
  exit 1
fi

echo "Databases in $(basename "$DUMP_FILE"):"
IMPORT_COUNT=0
while IFS= read -r db; do
  if [[ ",$SKIP_LIST," == *",$db,"* ]]; then
    echo "  - $db (skipped)"
  else
    echo "  - $db"
    IMPORT_COUNT=$((IMPORT_COUNT + 1))
  fi
done <<< "$DBS"

if [ "$IMPORT_COUNT" -eq 0 ]; then
  echo "Nothing to import."
  exit 0
fi
[ "$DRY_RUN" = "true" ] && exit 0

START_TS=$(date +%s)
awk -v skip_list="$SKIP_LIST" '
BEGIN {
  n = split(skip_list, s, ",")
  for (i = 1; i <= n; i++) skip_db[s[i]] = 1
  skipping = 0
  prev_db = ""
}
function now(   ts) { "date +%s" | getline ts; close("date +%s"); return ts }
/^-- Current Database: `/ {
  split($0, parts, "`")
  db = parts[2]
  skipping = (db in skip_db) ? 1 : 0
  t = now()
  if (prev_db != "") printf "Database %s done in %ds\n", prev_db, t - prev_ts > "/dev/stderr"
  prev_db = skipping ? "" : db
  prev_ts = t
  if (!skipping) print "Importing database: " db > "/dev/stderr"
  fflush("/dev/stderr")
}
# Production replication state; local MySQL rejects it (overlaps the flow_api GTID set).
/^SET @@GLOBAL\.GTID_PURGED/ { in_gtid = ($0 !~ /;[[:space:]]*$/); next }
in_gtid { if ($0 ~ /;[[:space:]]*$/) in_gtid = 0; next }
{ if (!skipping) print }
END {
  if (prev_db != "") printf "Database %s done in %ds\n", prev_db, now() - prev_ts > "/dev/stderr"
}
' "$DUMP_FILE" | docker exec -i -e MYSQL_PWD="$MYSQL_PASSWORD" "$DOCKER_CONTAINER" \
    mysql -u "$MYSQL_USER" \
    --init-command="SET FOREIGN_KEY_CHECKS=0, UNIQUE_CHECKS=0, SQL_NOTES=0, SQL_LOG_BIN=0"
STATUS=$?

END_TS=$(date +%s)
if [ "$STATUS" -eq 0 ]; then
  echo "Other databases imported in $(( (END_TS - START_TS) / 60 ))m$(( (END_TS - START_TS) % 60 ))s"
else
  echo "Other databases import FAILED (exit $STATUS)" >&2
fi
exit "$STATUS"
