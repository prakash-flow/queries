#!/bin/bash
# Splits a mysqldump .sql file into one self-contained .sql file per table.
#
# Usage: split_dump.sh /PATH/TO/DUMP.sql /PATH/TO/CHUNK_DIR [--schema-only] [--data-only]
#
# Output in CHUNK_DIR:
#   <table>.sql             one per table (schema + data), seeded with the
#                           dump's preamble (SET NAMES etc.)
#   _excluded_schema.sql    schema only for every table in EXCLUDE_LIST
#   _post.sql.deferred      views, routines, events and the dump trailer;
#                           must be imported after all tables
#
# --schema-only drops the data of every table, not just the excluded ones.
# --data-only is for when the tables already exist (a separate schema file
#   was imported first): DROP TABLE lines are removed, CREATE TABLE becomes
#   CREATE TABLE IF NOT EXISTS, and placeholder "temporary view" sections are
#   skipped. Dropping/recreating tables linked by foreign keys from parallel
#   connections deadlocks in MySQL 8, and would also wipe the schema import.
set -euo pipefail

# Tables whose data is skipped (only CREATE TABLE is kept).
# Can be overridden with: EXCLUDE_LIST="a,b,c" split_dump.sh ...
EXCLUDE_LIST="${EXCLUDE_LIST:-otps,voice_call_logs,financial_obligations,monitored_scheduled_task_log_items,financial_obligations_write_off,payment_attempts,heartbeats,float_acc_stmt_imports,chunk_upload_logs,user_login_activities,partner_acc_stmt_requests,stmt_fraud_detections,tasks,flagged_customers,holder_name_retrieval_requests,holder_name_retrieval_temp,internal_transfers,sales,sales_txns,notification_logs,notifications,loan_event_times,field_visits,call_logs,lead_field_visits,football_matches,football_predictions,crb_upstreams,inbound_voice_call_logs}"

usage() {
  echo "Usage: $0 /PATH/TO/DUMP.sql /PATH/TO/CHUNK_DIR [--schema-only] [--data-only]" >&2
  exit 1
}

[ $# -ge 2 ] || usage
DUMP_PATH="$1"
CHUNK_DIR="$2"
shift 2

SCHEMA_ONLY="false"
DATA_ONLY="false"
for arg in "$@"; do
  case "$arg" in
    --schema-only) SCHEMA_ONLY="true" ;;
    --data-only) DATA_ONLY="true" ;;
    *) echo "Unknown option: $arg" >&2; usage ;;
  esac
done

if [ ! -f "$DUMP_PATH" ]; then
  echo "Dump file not found: $DUMP_PATH" >&2
  exit 1
fi
if [ -d "$CHUNK_DIR" ] && [ -n "$(ls -A "$CHUNK_DIR")" ]; then
  echo "Chunk dir is not empty, refusing to overwrite: $CHUNK_DIR" >&2
  exit 1
fi
mkdir -p "$CHUNK_DIR"

echo "Splitting $DUMP_PATH into $CHUNK_DIR (schema-only: $SCHEMA_ONLY, data-only: $DATA_ONLY)..."
START_TS=$(date +%s)

awk \
  -v exclude_list="$EXCLUDE_LIST" \
  -v schema_only="$SCHEMA_ONLY" \
  -v data_only="$DATA_ONLY" \
  -v chunk_dir="$CHUNK_DIR" \
  -v excluded_chunk_file="$CHUNK_DIR/_excluded_schema.sql" \
  -v post_chunk_file="$CHUNK_DIR/_post.sql.deferred" \
'
BEGIN {
  n = split(exclude_list, ex, ",")
  for (i = 1; i <= n; i++) skip_tbl[ex[i]] = 1
  in_table = 0
  cur_file = ""
  preamble_n = 0
  excluded_file_opened = 0
  post_file_opened = 0
}
function close_current() {
  if (cur_file != "" && cur_file != excluded_chunk_file && cur_file != post_chunk_file) close(cur_file)
}
function switch_to_post() {
  close_current()
  cur_file = post_chunk_file
  skipping = 0
  in_table = 1
  if (!post_file_opened) {
    for (i = 1; i <= preamble_n; i++) print preamble[i] > cur_file
    post_file_opened = 1
  }
}
# Production replication state ("SET @@GLOBAL.GTID_PURGED=...", may span
# lines). It sits in the preamble, so it would be copied into every chunk and
# every chunk after the first would fail on it before inserting anything.
/^SET @@GLOBAL\.GTID_PURGED/ { in_gtid = ($0 !~ /;[[:space:]]*$/); next }
in_gtid { if ($0 ~ /;[[:space:]]*$/) in_gtid = 0; next }
# The import always targets $MYSQL_DATABASE, so ignore database switches.
/^(USE `|CREATE DATABASE )/ { next }
/^-- (Temporary view structure for view|Final view structure for view|Dumping routines|Dumping events) / {
  switch_to_post()
  skip_section = (data_only == "true" && $0 ~ /^-- Temporary view structure/) ? 1 : 0
}
/^-- Dump completed/ {
  switch_to_post()
  skip_section = 0
}
/^-- Table structure for table `/ {
  skip_section = 0
  close_current()
  split($0, parts, "`")
  tbl = parts[2]
  table_excluded = (tbl in skip_tbl) ? 1 : 0
  skipping = 0
  in_table = 1
  if (table_excluded) {
    cur_file = excluded_chunk_file
    if (!excluded_file_opened) {
      for (i = 1; i <= preamble_n; i++) print preamble[i] > cur_file
      excluded_file_opened = 1
    }
  } else {
    cur_file = chunk_dir "/" tbl ".sql"
    for (i = 1; i <= preamble_n; i++) print preamble[i] > cur_file
  }
}
/^-- Dumping data for table `/ {
  skipping = table_excluded || (schema_only == "true")
}
{
  if (in_table) {
    if (skipping || skip_section) next
    if (data_only == "true" && cur_file != post_chunk_file) {
      if ($0 ~ /^DROP TABLE IF EXISTS `/) next
      if ($0 ~ /^CREATE TABLE `/) sub(/^CREATE TABLE `/, "CREATE TABLE IF NOT EXISTS `")
    }
    print > cur_file
  } else {
    preamble[++preamble_n] = $0
  }
}
END {
  close_current()
  if (excluded_file_opened) close(excluded_chunk_file)
  if (post_file_opened) close(post_chunk_file)
}
' "$DUMP_PATH"

END_TS=$(date +%s)
COUNT=$(find "$CHUNK_DIR" -maxdepth 1 -type f | wc -l)
SIZE=$(du -sh "$CHUNK_DIR" | cut -f1)
echo "Split done: $COUNT chunk files ($SIZE) in $((END_TS - START_TS))s"
