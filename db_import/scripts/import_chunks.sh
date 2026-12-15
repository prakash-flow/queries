#!/bin/bash
# Drops and recreates the database, then:
#   1. imports the schema file (--schema=FILE) so every table exists,
#   2. imports the chunk files produced by split_dump.sh through up to N
#      parallel mysql connections (biggest first); each chunk recreates its
#      table and loads the data,
#   3. imports _post.sql.deferred (views/routines) last.
#
# Usage: import_chunks.sh [/PATH/TO/CHUNK_DIR] [--schema=FILE] [--jobs=N]
#        (at least one of CHUNK_DIR / --schema is required)
#
# `USE db` / `CREATE DATABASE` lines in the schema file are ignored, so the
# import always goes into $MYSQL_DATABASE.
#
# WARNING: drops the database $MYSQL_DATABASE before importing.
set -uo pipefail

# Loaded from <db_import>/.env; the environment overrides it, e.g. MYSQL_DATABASE=test_db
. "$(cd "$(dirname "$0")" && pwd)/load_env.sh"
DOCKER_CONTAINER="${DOCKER_CONTAINER:-mysql}"
MYSQL_USER="${MYSQL_USER:-root}"
MYSQL_PASSWORD="${MYSQL_PASSWORD:-password}"
MYSQL_DATABASE="${MYSQL_DATABASE:-flow_api}"

# Default parallelism: 4, capped at the number of CPU cores. A single big
# table can't be split across jobs, so more jobs mostly adds disk contention.
DEFAULT_JOBS=4
if command -v nproc >/dev/null 2>&1 && [ "$(nproc)" -lt "$DEFAULT_JOBS" ]; then
  DEFAULT_JOBS="$(nproc)"
fi

usage() {
  echo "Usage: $0 [/PATH/TO/CHUNK_DIR] [--schema=FILE] [--jobs=N]" >&2
  exit 1
}

CHUNK_DIR=""
SCHEMA_FILE=""
JOBS="$DEFAULT_JOBS"
for arg in "$@"; do
  case "$arg" in
    --jobs=*) JOBS="${arg#--jobs=}" ;;
    --schema=*) SCHEMA_FILE="${arg#--schema=}" ;;
    --*) echo "Unknown option: $arg" >&2; usage ;;
    *) [ -z "$CHUNK_DIR" ] || usage; CHUNK_DIR="$arg" ;;
  esac
done
[ -n "$CHUNK_DIR" ] || [ -n "$SCHEMA_FILE" ] || usage

case "$JOBS" in
  ''|*[!0-9]*|0) echo "--jobs must be a positive integer, got: $JOBS" >&2; exit 1 ;;
esac
if [ -n "$CHUNK_DIR" ] && [ ! -d "$CHUNK_DIR" ]; then
  echo "Chunk dir not found: $CHUNK_DIR" >&2
  exit 1
fi
if [ -n "$SCHEMA_FILE" ] && [ ! -f "$SCHEMA_FILE" ]; then
  echo "Schema file not found: $SCHEMA_FILE" >&2
  exit 1
fi
INIT_CMD="SET FOREIGN_KEY_CHECKS=0, UNIQUE_CHECKS=0, SQL_NOTES=0, SQL_LOG_BIN=0"

mysql_exec() {
  docker exec -i -e MYSQL_PWD="$MYSQL_PASSWORD" "$DOCKER_CONTAINER" \
    mysql -u "$MYSQL_USER" "$@"
}

START_TS=$(date +%s)

echo "Dropping and recreating database $MYSQL_DATABASE..."
if ! mysql_exec -e "DROP DATABASE IF EXISTS \`$MYSQL_DATABASE\`; CREATE DATABASE \`$MYSQL_DATABASE\` CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;"; then
  echo "Failed to recreate database $MYSQL_DATABASE, aborting." >&2
  exit 1
fi
echo "Database $MYSQL_DATABASE recreated."

run_one() {
  local chunk="$1" tbl start end
  tbl="$(basename "$chunk")"; tbl="${tbl%%.*}"
  start=$(date +%s)
  if mysql_exec \
      --init-command="$INIT_CMD" \
      "$MYSQL_DATABASE" < "$chunk" 2>&1 | sed "s/^/[$tbl] /"
  then
    end=$(date +%s)
    echo "[$tbl] imported in $((end - start))s"
    return 0
  else
    end=$(date +%s)
    echo "[$tbl] FAILED in $((end - start))s"
    return 1
  fi
}

# 1. Schema first: creates every table (including ones with no data in the
#    data dump). The data chunks below recreate only their own tables.
if [ -n "$SCHEMA_FILE" ]; then
  echo "Importing schema $(basename "$SCHEMA_FILE")..."
  SCHEMA_START=$(date +%s)
  # Also drop "SET @@GLOBAL.GTID_PURGED=..." (production replication state,
  # may span lines): local MySQL rejects it once any GTID was already set.
  if ! awk '
      /^SET @@GLOBAL\.GTID_PURGED/ { in_gtid = ($0 !~ /;[[:space:]]*$/); next }
      in_gtid { if ($0 ~ /;[[:space:]]*$/) in_gtid = 0; next }
      /^(USE `|CREATE DATABASE )/ { next }
      { print }' "$SCHEMA_FILE" \
      | mysql_exec --init-command="$INIT_CMD" "$MYSQL_DATABASE" 2>&1 | sed "s/^/[schema] /"; then
    echo "[schema] FAILED, aborting before data import." >&2
    exit 1
  fi
  TABLE_COUNT=$(mysql_exec -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$MYSQL_DATABASE'")
  echo "[schema] imported in $(( $(date +%s) - SCHEMA_START ))s ($TABLE_COUNT tables/views)"
fi

if [ -z "$CHUNK_DIR" ]; then
  echo "No data chunks given, schema only."
  printf 'Import time: %.2f minutes\n' "$(awk -v s=$(( $(date +%s) - START_TS )) 'BEGIN { print s/60 }')"
  exit 0
fi

# 2. Table chunks, biggest first so the longest tables start immediately.
mapfile -d '' -t FILES < <(find "$CHUNK_DIR" -maxdepth 1 -name '*.sql' -printf '%s\t%p\0' | sort -z -t $'\t' -k1,1rn | cut -z -f2-)
echo "Importing ${#FILES[@]} chunk files with $JOBS parallel jobs..."

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "${1}B"; }

# Progress: after each finished table, one line with tables done and data
# done (by chunk file size). The biggest table usually finishes last, so the
# percentage can sit still for a while near the end.
declare -A PID_SIZE
TOTAL_COUNT=${#FILES[@]}
TOTAL_BYTES=0
for f in "${FILES[@]}"; do TOTAL_BYTES=$((TOTAL_BYTES + $(stat -c %s "$f"))); done
[ "$TOTAL_BYTES" -gt 0 ] || TOTAL_BYTES=1
DONE_COUNT=0
DONE_BYTES=0
DATA_START=$(date +%s)

print_progress() {
  local pct=$((DONE_BYTES * 100 / TOTAL_BYTES)) width=30 filled elapsed
  filled=$((pct * width / 100))
  elapsed=$(( $(date +%s) - DATA_START ))
  printf '[progress] [%s%s] %3d%%  %d/%d tables  %s / %s  elapsed %dm%02ds\n' \
    "$(printf '%*s' "$filled" '' | tr ' ' '#')" "$(printf '%*s' $((width - filled)) '' | tr ' ' '-')" \
    "$pct" "$DONE_COUNT" "$TOTAL_COUNT" "$(human "$DONE_BYTES")" "$(human "$TOTAL_BYTES")" \
    $((elapsed / 60)) $((elapsed % 60))
}

# Waits for any one table import to finish and updates the counters.
reap_one() {
  local pid status
  wait -n -p pid
  status=$?
  [ -z "$pid" ] && return
  [ "$status" -ne 0 ] && failed=$((failed + 1))
  running=$((running - 1))
  DONE_COUNT=$((DONE_COUNT + 1))
  DONE_BYTES=$((DONE_BYTES + ${PID_SIZE[$pid]:-0}))
  print_progress
}

failed=0
running=0
for f in "${FILES[@]}"; do
  run_one "$f" &
  PID_SIZE[$!]=$(stat -c %s "$f")
  running=$((running + 1))
  if [ "$running" -ge "$JOBS" ]; then
    reap_one
  fi
done
while [ "$running" -gt 0 ]; do
  reap_one
done

# 3. Views, routines and events reference other tables, so they run last.
if [ -f "$CHUNK_DIR/_post.sql.deferred" ]; then
  run_one "$CHUNK_DIR/_post.sql.deferred" || failed=$((failed + 1))
fi

END_TS=$(date +%s)
echo "All tables processed. Failed chunks: $failed"
printf 'Import time: %.2f minutes\n' "$(awk -v s=$((END_TS - START_TS)) 'BEGIN { print s/60 }')"
[ "$failed" -eq 0 ]
