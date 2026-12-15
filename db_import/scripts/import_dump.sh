#!/bin/bash
# Full pipeline for one day's backup:
#   1. download the dump files from S3 (download_dump.sh), unless already local
#   2. drop + recreate flow_api, import the SCHEMA file (all tables)
#   3. split the DATA file per table and import it in parallel
#   4. import the OTHER-databases file (full_dbs) alongside, as-is
#
# Usage:
#   import_dump.sh DD-MM-YYYY [options]       # dumps/DD-MM-YYYY, downloads if missing
#   import_dump.sh /PATH/TO/DUMP_FOLDER [options]   # use files already in a folder
#
# Options:
#   (default)          run as a daemon: fully detached (setsid), output to a
#                      log file, safe to close the terminal
#   --foreground       run in this terminal instead, output to the screen
#   --daemon           same as the default (kept for old commands)
#   --jobs=N           parallel table imports (default 4)
#   --schema-only      flow_api: import the schema only, skip the data file
#   --skip-other-dbs   don't import the full_dbs file
#   --skip-download    never download; fail if files are missing locally
#   --fresh            delete dumps/DD-MM-YYYY and download it again
#                      (default: reuse files that are already downloaded)
#   --delete-dumps     delete the downloaded .sql files after a successful import
#   --no-follow        don't show the log after starting in the background
#
# In the background modes the log is shown live after starting (download
# progress bar + per-table import progress). Ctrl+C or closing the terminal
# only stops watching; the import keeps running.
#
#   import_dump.sh --watch     watch the latest import again
#
# Files expected in the folder (the date/time part may vary):
#   flow_api_schema_only_*.sql      schema for all flow_api tables
#   flow_api_data_excluding_*.sql   flow_api tables + data
#   full_dbs_*.sql                  other databases
#
# WARNING: drops and recreates flow_api ($MYSQL_DATABASE) before importing.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SELF="$SCRIPT_DIR/$(basename "$0")"
BASE_DIR="$(dirname "$SCRIPT_DIR")"
LOGS_ROOT="$BASE_DIR/logs"
. "$SCRIPT_DIR/load_env.sh"
DUMPS_ROOT="${LOCAL_DUMP_DIR:-$BASE_DIR/dumps}"

SCHEMA_PATTERN='flow_api_schema_only_*.sql'
DATA_PATTERN='flow_api_data_excluding_*.sql'
OTHER_PATTERN='full_dbs_*.sql'

usage() {
  echo "Usage: $0 DD-MM-YYYY | /PATH/TO/DUMP_FOLDER [--daemon] [--foreground] [--jobs=N]" >&2
  echo "          [--schema-only] [--skip-other-dbs] [--skip-download] [--fresh] [--delete-dumps] [--no-follow]" >&2
  echo "       $0 --watch" >&2
  exit 1
}

# Follows a log until process $2 exits. Ctrl+C only stops watching.
follow_log() {
  local log="$1" pid="$2"
  echo "Showing the log live. Ctrl+C or closing the terminal only stops watching;"
  echo "the import keeps running. Watch again later with: import_dump --watch"
  echo "------------------------------------------------------------------------"
  trap 'echo; echo "Stopped watching. Import still running (pid $pid)."; echo "Watch again: import_dump --watch"; exit 0' INT
  tail -n +1 -f --pid="$pid" "$log"
  trap - INT
  echo "------------------------------------------------------------------------"
  echo "Import process finished. Log: $log"
}

[ $# -ge 1 ] || usage
TARGET="$1"

if [ "$TARGET" = "--watch" ]; then
  LATEST_LOG="$(ls -t "$LOGS_ROOT"/*/*.log 2>/dev/null | head -1)"
  if [ -z "$LATEST_LOG" ]; then
    echo "No import logs found in $LOGS_ROOT" >&2
    exit 1
  fi
  LATEST_PID="$(cat "${LATEST_LOG%.log}.pid" 2>/dev/null)"
  echo "Latest log: $LATEST_LOG"
  if [ -n "$LATEST_PID" ] && kill -0 "$LATEST_PID" 2>/dev/null; then
    follow_log "$LATEST_LOG" "$LATEST_PID"
  else
    echo "That import is not running any more. Last lines:"
    tail -n 25 "$LATEST_LOG"
  fi
  exit 0
fi
shift

FOREGROUND="false"
SCHEMA_ONLY="false"
SKIP_OTHER="false"
SKIP_DOWNLOAD="false"
DELETE_DUMPS="false"
FOLLOW="true"
FRESH="false"
JOBS=""
PASS_ARGS=()   # options forwarded when re-running in the background
for arg in "$@"; do
  case "$arg" in
    --daemon) continue ;;   # the default anyway
    --no-follow) FOLLOW="false"; continue ;;
    --foreground) FOREGROUND="true"; continue ;;
    --schema-only) SCHEMA_ONLY="true" ;;
    --skip-other-dbs) SKIP_OTHER="true" ;;
    --skip-download) SKIP_DOWNLOAD="true" ;;
    --delete-dumps) DELETE_DUMPS="true" ;;
    --fresh) FRESH="true" ;;
    --jobs=*) JOBS="${arg#--jobs=}" ;;
    *) echo "Unknown option: $arg" >&2; usage ;;
  esac
  PASS_ARGS+=("$arg")
done

case "$JOBS" in
  '') ;;
  *[!0-9]*|0) echo "--jobs must be a positive integer, got: $JOBS" >&2; exit 1 ;;
esac

# Date or folder?
DUMP_DATE=""
if [[ "$TARGET" =~ ^[0-9]{2}-[0-9]{2}-[0-9]{4}$ ]]; then
  DUMP_DATE="$TARGET"
  DUMP_DIR="$DUMPS_ROOT/$DUMP_DATE"
elif [ -d "$TARGET" ]; then
  DUMP_DIR="$(cd "$TARGET" && pwd)"
  SKIP_DOWNLOAD="true"
else
  echo "Not a date (DD-MM-YYYY) or an existing folder: $TARGET" >&2
  usage
fi
# Work from a fixed folder (all paths are absolute by now). Running from inside
# dumps/DD-MM-YYYY with --fresh would otherwise delete our current directory.
cd "$BASE_DIR" || cd /

if [ "$FRESH" = "true" ] && [ -z "$DUMP_DATE" ]; then
  echo "--fresh needs a date (DD-MM-YYYY), not a folder." >&2
  exit 1
fi
if [ "$FRESH" = "true" ] && [ "$SKIP_DOWNLOAD" = "true" ]; then
  echo "--fresh and --skip-download can't be used together." >&2
  exit 1
fi

# Newest file in DUMP_DIR matching a pattern (empty if none).
find_dump() {
  find "$DUMP_DIR" -maxdepth 1 -type f -name "$1" -printf '%T@\t%p\n' 2>/dev/null \
    | sort -rn | head -1 | cut -f2-
}

fmt_minutes() { awk -v s="$1" 'BEGIN { printf "%.2f", s/60 }'; }

# ---------------------------------------------------------------------------
# Foreground: the actual work.
# ---------------------------------------------------------------------------
if [ "$FOREGROUND" = "true" ]; then
  START_TS=$(date +%s)
  echo "=== Import started $(date '+%Y-%m-%d %H:%M:%S') from $DUMP_DIR"

  # 1. Download: --fresh always re-downloads; otherwise only when files are
  #    missing or a previous download was interrupted (compressed files left
  #    over and no completion marker).
  DOWNLOAD_REASON=""
  if [ "$FRESH" = "true" ]; then
    DOWNLOAD_REASON="--fresh: deleting the old download and downloading again"
  elif [ -z "$(find_dump "$SCHEMA_PATTERN")" ] || { [ "$SCHEMA_ONLY" = "false" ] && [ -z "$(find_dump "$DATA_PATTERN")" ]; }; then
    DOWNLOAD_REASON="dump files not found locally"
  elif [ ! -f "$DUMP_DIR/.download_complete" ] && \
       [ -n "$(find "$DUMP_DIR" -maxdepth 1 -type f \( -name '*.gz' -o -name '*.zst' \) | head -1)" ]; then
    DOWNLOAD_REASON="previous download was interrupted, resuming"
  fi

  if [ -n "$DOWNLOAD_REASON" ]; then
    if [ "$SKIP_DOWNLOAD" = "true" ]; then
      echo "Dump files missing or incomplete in $DUMP_DIR and --skip-download is set." >&2
      exit 1
    fi
    echo "=== Downloading backup for $DUMP_DATE ($DOWNLOAD_REASON)"
    DL_ARGS=("$DUMP_DATE" --dest="$DUMP_DIR" --progress)
    [ "$FRESH" = "true" ] && DL_ARGS+=(--fresh)
    # The data file is split under logs/ later; include that in the space check.
    [ "$SCHEMA_ONLY" = "false" ] && DL_ARGS+=(--split-dir="$LOGS_ROOT")
    if ! "$SCRIPT_DIR/download_dump.sh" "${DL_ARGS[@]}"; then
      echo "Download failed, aborting (database not touched)." >&2
      exit 1
    fi
  else
    echo "=== Dump files already downloaded, importing them (use --fresh to download again)"
  fi

  SCHEMA_FILE="$(find_dump "$SCHEMA_PATTERN")"
  DATA_FILE="$(find_dump "$DATA_PATTERN")"
  OTHER_FILE="$(find_dump "$OTHER_PATTERN")"
  echo "Schema file : ${SCHEMA_FILE:-MISSING}"
  echo "Data file   : ${DATA_FILE:-MISSING}"
  echo "Other DBs   : ${OTHER_FILE:-MISSING}"
  if [ -z "$SCHEMA_FILE" ]; then
    echo "Schema file ($SCHEMA_PATTERN) not found, aborting." >&2
    exit 1
  fi
  if [ "$SCHEMA_ONLY" = "false" ] && [ -z "$DATA_FILE" ]; then
    echo "Data file ($DATA_PATTERN) not found, aborting (use --schema-only to import schema only)." >&2
    exit 1
  fi

  # Space for the split files (about the size of the data file), checked
  # before anything is imported. Also covers reused downloads and folders.
  if [ "$SCHEMA_ONLY" = "false" ]; then
    mkdir -p "$LOGS_ROOT"
    SPLIT_NEED=$(( $(stat -c %s "$DATA_FILE") + ${MIN_FREE_GB:-2} * 1024 * 1024 * 1024 ))
    SPLIT_AVAIL="$(df -B1 --output=avail "$LOGS_ROOT" | tail -1 | tr -d ' ')"
    if [ "$SPLIT_NEED" -gt "$SPLIT_AVAIL" ]; then
      echo "Not enough free disk space to split the data file in $LOGS_ROOT:" >&2
      echo "  need $(numfmt --to=iec --suffix=B "$SPLIT_NEED") (data file size + ${MIN_FREE_GB:-2}GB kept free), have $(numfmt --to=iec --suffix=B "$SPLIT_AVAIL")" >&2
      OLD_DUMPS="$(find "$DUMPS_ROOT" -mindepth 1 -maxdepth 1 -type d ! -path "$DUMP_DIR" -exec du -s -B1 {} + 2>/dev/null | sort -rn | awk '$1 > 1048576')"
      if [ -n "$OLD_DUMPS" ]; then
        echo "Old downloads you can delete to free space:" >&2
        echo "$OLD_DUMPS" | while IFS=$'\t' read -r size dir; do
          printf '  %8s  %s\n' "$(numfmt --to=iec --suffix=B "$size")" "$dir" >&2
        done
      fi
      echo "Nothing was imported (flow_api not touched)." >&2
      exit 1
    fi
  fi

  # 2. Other databases run in the background, alongside flow_api.
  OTHER_PID=""
  if [ "$SKIP_OTHER" = "false" ]; then
    if [ -n "$OTHER_FILE" ]; then
      echo "=== Importing other databases (in parallel with flow_api)"
      ( "$SCRIPT_DIR/import_other_dbs.sh" "$OTHER_FILE" 2>&1 | sed -u 's/^/[other_dbs] /' ) &
      OTHER_PID=$!
    else
      echo "No $OTHER_PATTERN file, skipping other databases."
    fi
  fi

  # 3. flow_api: split the data file, then schema + data import.
  CHUNK_DIR=""
  trap '[ -n "$CHUNK_DIR" ] && rm -rf "$CHUNK_DIR"' EXIT
  IMPORT_ARGS=("--schema=$SCHEMA_FILE")
  [ -n "$JOBS" ] && IMPORT_ARGS+=("--jobs=$JOBS")

  FLOW_STATUS=0
  if [ "$SCHEMA_ONLY" = "false" ]; then
    CHUNK_DIR="$LOGS_ROOT/$(date +%Y-%m-%d)/$(date +%Y%m%d%H%M%S)-$$.chunks"
    echo "=== Splitting data file"
    if ! "$SCRIPT_DIR/split_dump.sh" "$DATA_FILE" "$CHUNK_DIR" --data-only; then
      echo "Split failed, flow_api not touched." >&2
      FLOW_STATUS=1
    else
      IMPORT_ARGS+=("$CHUNK_DIR")
    fi
  fi
  if [ "$FLOW_STATUS" -eq 0 ]; then
    echo "=== Importing flow_api (schema first, then data)"
    "$SCRIPT_DIR/import_chunks.sh" "${IMPORT_ARGS[@]}"
    FLOW_STATUS=$?
  fi

  OTHER_STATUS=0
  if [ -n "$OTHER_PID" ]; then
    echo "=== Waiting for other databases to finish..."
    wait "$OTHER_PID"
    OTHER_STATUS=$?
  fi

  END_TS=$(date +%s)
  echo "=== Summary"
  echo "flow_api  : $([ "$FLOW_STATUS" -eq 0 ] && echo OK || echo FAILED)"
  if [ "$SKIP_OTHER" = "true" ] || [ -z "$OTHER_FILE" ]; then
    echo "other DBs : skipped"
  else
    echo "other DBs : $([ "$OTHER_STATUS" -eq 0 ] && echo OK || echo FAILED)"
  fi
  echo "Total import time: $(fmt_minutes $((END_TS - START_TS))) minutes"

  if [ "$FLOW_STATUS" -eq 0 ] && [ "$OTHER_STATUS" -eq 0 ]; then
    if [ "$DELETE_DUMPS" = "true" ]; then
      echo "Deleting dump files in $DUMP_DIR (--delete-dumps)"
      rm -f "$SCHEMA_FILE" "$DATA_FILE" ${OTHER_FILE:+"$OTHER_FILE"} "$DUMP_DIR/.download_complete"
      rmdir "$DUMP_DIR" 2>/dev/null || true
    fi
    exit 0
  fi
  exit 1
fi

# ---------------------------------------------------------------------------
# Background modes: re-run this script with --foreground, output to a log.
# ---------------------------------------------------------------------------
LOG_DIR="$LOGS_ROOT/$(date +%Y-%m-%d)"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/$(date +%Y%m%d%H%M%S).log"
PID_FILE="${LOG_FILE%.log}.pid"

[ -n "$DUMP_DATE" ] && RUN_TARGET="$DUMP_DATE" || RUN_TARGET="$DUMP_DIR"
ARGS=("$RUN_TARGET" "${PASS_ARGS[@]}" --foreground)

# setsid: new session, so closing the terminal never kills the import.
setsid nohup "$SELF" "${ARGS[@]}" < /dev/null > "$LOG_FILE" 2>&1 &
echo $! > "$PID_FILE"
disown 2>/dev/null || true
echo "started as daemon with pid $(cat "$PID_FILE") (detached from terminal, safe to close shell)"
echo "log: $LOG_FILE"

if [ "$FOLLOW" = "true" ]; then
  follow_log "$LOG_FILE" "$(cat "$PID_FILE")"
else
  echo "watch with: import_dump --watch"
fi
