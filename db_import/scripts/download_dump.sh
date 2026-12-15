#!/bin/bash
# Downloads dump file(s) from S3 and decompresses them (.gz / .zst).
#
# Usage:
#   download_dump.sh DD-MM-YYYY                        [options]   # S3_DUMP_PATH from .env, {DATE} -> DD-MM-YYYY
#   download_dump.sh s3://bucket/path/to/file.sql.gz   [options]   # one file
#   download_dump.sh s3://bucket/path/to/folder/       [options]   # every file under the folder
#
# Options:
#   --date=DD-MM-YYYY   same as passing the date as the first argument
#   --dest=DIR          where to save (default: $LOCAL_DUMP_DIR/DD-MM-YYYY, or today's date)
#   --profile=NAME      AWS CLI profile to use instead of the .env keys
#   --keep-compressed   don't decompress .gz / .zst files after download
#   --fresh             delete the existing download folder and download again
#   --progress          draw the progress bar even when output is not a terminal
#                       (used by import_dump so the bar shows up in the log)
#   --split-dir=DIR     the largest file will be split into DIR afterwards
#                       (import_dump passes this): count that in the space check
#
# Before downloading, the free disk space is checked against the estimated
# peak (download + decompressed files [+ split files]). Settings for it:
#   DECOMPRESS_RATIO  decompressed size = compressed size x this (default 8)
#   MIN_FREE_GB       space to keep free on top of that (default 2)
#
# Without --fresh, a folder that was already fully downloaded is reused
# (nothing is downloaded), and an interrupted download is resumed.
#
# Credentials, S3_DUMP_PATH and LOCAL_DUMP_DIR come from <db_import>/.env.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/load_env.sh"
usage() {
  echo "Usage: $0 DD-MM-YYYY [--dest=DIR] [--profile=NAME] [--keep-compressed] [--fresh] [--progress] [--split-dir=DIR]" >&2
  echo "       $0 s3://bucket/key-or-folder/ [options]" >&2
  echo "       (the date fills {DATE} in S3_DUMP_PATH from .env)" >&2
  exit 1
}

S3_URI="${S3_DUMP_PATH:-}"
DUMP_DATE=""
if [ $# -ge 1 ] && [[ "$1" == s3://* ]]; then
  S3_URI="$1"
  shift
elif [ $# -ge 1 ] && [[ "$1" != --* ]]; then
  DUMP_DATE="$1"
  shift
fi

DEST=""
SPLIT_DIR=""
FRESH="false"
FORCE_PROGRESS="false"
KEEP_COMPRESSED="false"
AWS_ARGS=()
for arg in "$@"; do
  case "$arg" in
    --date=*) DUMP_DATE="${arg#--date=}" ;;
    --dest=*) DEST="${arg#--dest=}" ;;
    --profile=*) AWS_ARGS+=(--profile "${arg#--profile=}") ;;
    --keep-compressed) KEEP_COMPRESSED="true" ;;
    --fresh) FRESH="true" ;;
    --progress) FORCE_PROGRESS="true" ;;
    --split-dir=*) SPLIT_DIR="${arg#--split-dir=}" ;;
    *) echo "Unknown option: $arg" >&2; usage ;;
  esac
done

[ -n "$S3_URI" ] || usage

if [ -n "$DUMP_DATE" ]; then
  # DD-MM-YYYY and a real calendar date (date -d wants YYYY-MM-DD).
  if ! [[ "$DUMP_DATE" =~ ^([0-9]{2})-([0-9]{2})-([0-9]{4})$ ]] || \
     ! date -d "${BASH_REMATCH[3]}-${BASH_REMATCH[2]}-${BASH_REMATCH[1]}" >/dev/null 2>&1; then
    echo "Invalid date: $DUMP_DATE (expected DD-MM-YYYY, e.g. $(date -d yesterday +%d-%m-%Y))" >&2
    exit 1
  fi
fi
if [[ "$S3_URI" == *"{DATE}"* ]]; then
  if [ -z "$DUMP_DATE" ]; then
    echo "S3 path needs a date: $S3_URI" >&2
    echo "Pass it like: $0 $(date -d yesterday +%d-%m-%Y)" >&2
    exit 1
  fi
  S3_URI="${S3_URI//\{DATE\}/$DUMP_DATE}"
fi
DUMPS_ROOT="${LOCAL_DUMP_DIR:-$(dirname "$SCRIPT_DIR")/dumps}"
DEST="${DEST:-$DUMPS_ROOT/${DUMP_DATE:-$(date +%d-%m-%Y)}}"
DEST="$(realpath -m "$DEST")"
DONE_MARKER="$DEST/.download_complete"

# Work from a fixed folder: if this was started from inside $DEST, --fresh
# deletes the current directory and the AWS CLI then fails with
# "[Errno 2] No such file or directory".
cd "$(dirname "$SCRIPT_DIR")" || cd /

list_files() {
  echo "Files in $DEST:"
  find "$DEST" -type f ! -name '.download_complete' -printf '%s\t%P\n' | sort -k2 | while IFS=$'\t' read -r size name; do
    printf '  %8s  %s\n' "$(numfmt --to=iec --suffix=B "$size" 2>/dev/null || echo "$size")" "$name"
  done
}

if [ -d "$DEST" ]; then
  if [ "$FRESH" = "true" ]; then
    # Only ever delete a folder inside the dumps root, never a custom path.
    REAL_DEST="$(realpath -m "$DEST")"
    REAL_ROOT="$(realpath -m "$DUMPS_ROOT")"
    if [[ "$REAL_DEST" != "$REAL_ROOT"/?* ]]; then
      echo "--fresh only deletes folders inside $REAL_ROOT, refusing to delete: $REAL_DEST" >&2
      exit 1
    fi
    echo "Deleting existing download folder $REAL_DEST (--fresh)"
    rm -rf -- "$REAL_DEST"
  elif [ -f "$DONE_MARKER" ]; then
    echo "Already downloaded, reusing it (use --fresh to download again)."
    list_files
    exit 0
  else
    echo "Folder exists but the download was not completed, resuming."
  fi
fi

case "$S3_URI" in
  s3://?*/*) ;;
  *) echo "Not an S3 URI (expected s3://bucket/key): $S3_URI" >&2; exit 1 ;;
esac

if ! command -v aws >/dev/null 2>&1; then
  echo "AWS CLI not found. Install it first:" >&2
  echo "  https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html" >&2
  exit 1
fi

if ! aws "${AWS_ARGS[@]}" sts get-caller-identity >/dev/null 2>&1; then
  echo "AWS credentials not working. Check AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY in .env, or pass --profile=NAME." >&2
  exit 1
fi

mkdir -p "$DEST"

human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "${1} bytes"; }
# Nearest folder that exists (df needs one).
existing_parent() {
  local d; d="$(realpath -m "$1")"
  while [ ! -d "$d" ]; do d="$(dirname "$d")"; done
  echo "$d"
}
mount_of() { df --output=target "$(existing_parent "$1")" | tail -1; }
# Other day folders in the dumps root, biggest first, as cleanup hints.
show_old_downloads() {
  local old
  old="$(find "$DUMPS_ROOT" -mindepth 1 -maxdepth 1 -type d ! -path "$DEST" -exec du -s -B1 {} + 2>/dev/null | sort -rn | awk '$1 > 1048576')"
  [ -n "$old" ] || return 0
  echo "Old downloads you can delete to free space:" >&2
  echo "$old" | while IFS=$'\t' read -r size dir; do
    printf '  %8s  %s\n' "$(human "$size")" "$dir" >&2
  done
}

# Folder (trailing /) -> sync everything under it; otherwise a single object.
if [[ "$S3_URI" == */ ]]; then
  MODE="folder"
  LISTING="$(aws "${AWS_ARGS[@]}" s3 ls "$S3_URI" --recursive --summarize)" || {
    echo "Cannot list $S3_URI" >&2; exit 1; }
  TOTAL_BYTES="$(echo "$LISTING" | awk '/Total Size:/ {print $3}')"
  if [ "${TOTAL_BYTES:-0}" -eq 0 ]; then
    echo "No files found at $S3_URI (wrong date, or backup not uploaded yet?)" >&2
    exit 1
  fi
  KEY_PREFIX="$(echo "$S3_URI" | cut -d/ -f4-)"
  echo "$LISTING" | grep -vE '^\s*$|Total (Objects|Size):' | while read -r _d _t size key; do
    [ "${key#"$KEY_PREFIX"}" != "$key" ] && key="${key#"$KEY_PREFIX"}"
    printf '  %8s  %s\n' "$(human "$size")" "$key"
  done
else
  MODE="file"
  TOTAL_BYTES="$(aws "${AWS_ARGS[@]}" s3api head-object \
      --bucket "$(echo "$S3_URI" | cut -d/ -f3)" \
      --key "$(echo "$S3_URI" | cut -d/ -f4-)" \
      --query ContentLength --output text 2>/dev/null)" || {
    echo "Object not found or no access: $S3_URI" >&2; exit 1; }
fi
TOTAL_BYTES="${TOTAL_BYTES:-0}"

# Disk space check, before anything is downloaded. The peak is much more than
# the download size:
#   decompress: compressed files + decompressed .sql files (each .gz is
#               removed only after it is decompressed)
#   split     : decompressed .sql files + per-table copy of the largest one
#               (only with --split-dir, i.e. when import_dump will split it)
# Decompressed sizes are estimated: compressed size x DECOMPRESS_RATIO.
# MIN_FREE_GB is kept free on top, so the system doesn't fill up completely.
if [ "$MODE" = "folder" ]; then
  SIZES_LIST="$(echo "$LISTING" | grep -vE '^\s*$|Total (Objects|Size):' | awk '{print $3, $4}')"
else
  SIZES_LIST="$TOTAL_BYTES $(basename "$S3_URI")"
fi
read -r COMPRESSED_BYTES SQL_BYTES LARGEST_SQL_BYTES < <(echo "$SIZES_LIST" | awk \
  -v ratio="${DECOMPRESS_RATIO:-8}" -v keep="$KEEP_COMPRESSED" '
  NF >= 2 {
    c += $1
    d = ($2 ~ /\.(gz|zst)$/ && keep != "true") ? $1 * ratio : $1
    s += d
    if (d > l) l = d
  }
  END { printf "%.0f %.0f %.0f\n", c, s, l }')
# An interrupted download already holds part of the files.
HAVE_BYTES="$(find "$DEST" -type f ! -name '.download_complete' -printf '%s\n' | awk '{t += $1} END {printf "%.0f", t}')"
TO_DOWNLOAD=$(( COMPRESSED_BYTES > HAVE_BYTES ? COMPRESSED_BYTES - HAVE_BYTES : 0 ))
MARGIN_BYTES=$(( ${MIN_FREE_GB:-2} * 1024 * 1024 * 1024 ))

if [ "$KEEP_COMPRESSED" = "true" ]; then
  DEST_NEED=$TO_DOWNLOAD
else
  DEST_NEED=$(( TO_DOWNLOAD + SQL_BYTES ))
fi
SPLIT_NEED=0
SPLIT_SAME_DISK="false"
if [ -n "$SPLIT_DIR" ] && [ "$KEEP_COMPRESSED" = "false" ]; then
  SPLIT_NEED=$LARGEST_SQL_BYTES
  if [ "$(mount_of "$SPLIT_DIR")" = "$(mount_of "$DEST")" ]; then
    SPLIT_SAME_DISK="true"
    # Decompress and split happen one after the other: the bigger one counts.
    SPLIT_PEAK=$(( SQL_BYTES + SPLIT_NEED ))
    [ "$SPLIT_PEAK" -gt "$DEST_NEED" ] && DEST_NEED=$SPLIT_PEAK
  fi
fi

AVAIL_BYTES="$(df -B1 --output=avail "$DEST" | tail -1 | tr -d ' ')"
echo "Download size: $(human "$TOTAL_BYTES"), free space in $DEST: $(human "$AVAIL_BYTES")"
echo "Disk space needed: $(human "$DEST_NEED") at the peak (estimated: decompressed ~${DECOMPRESS_RATIO:-8}x$( [ "$SPLIT_SAME_DISK" = "true" ] && echo ", plus split files")), plus ${MIN_FREE_GB:-2}GB kept free"
SPACE_OK="true"
if [ $(( DEST_NEED + MARGIN_BYTES )) -gt "$AVAIL_BYTES" ]; then
  echo "Not enough free disk space in $DEST: need $(human $(( DEST_NEED + MARGIN_BYTES ))), have $(human "$AVAIL_BYTES")." >&2
  SPACE_OK="false"
fi
if [ "$SPLIT_NEED" -gt 0 ] && [ "$SPLIT_SAME_DISK" = "false" ]; then
  SPLIT_AVAIL="$(df -B1 --output=avail "$(existing_parent "$SPLIT_DIR")" | tail -1 | tr -d ' ')"
  if [ $(( SPLIT_NEED + MARGIN_BYTES )) -gt "$SPLIT_AVAIL" ]; then
    echo "Not enough free disk space for the split files in $SPLIT_DIR: need $(human $(( SPLIT_NEED + MARGIN_BYTES ))), have $(human "$SPLIT_AVAIL")." >&2
    SPACE_OK="false"
  fi
fi
if [ "$SPACE_OK" = "false" ]; then
  show_old_downloads
  echo "Nothing was downloaded. Free some space and run again." >&2
  exit 1
fi

fmt_time() {
  local s=$1
  if [ "$s" -ge 3600 ]; then printf '%dh%02dm' $((s / 3600)) $((s % 3600 / 60))
  elif [ "$s" -ge 60 ]; then printf '%dm%02ds' $((s / 60)) $((s % 60))
  else printf '%ds' "$s"; fi
}

# Draws a progress bar until process $1 exits, based on how many bytes have
# landed in $DEST (real disk blocks, so the AWS CLI's partly-written temp
# files count as they fill). Files already in $DEST from an earlier run
# count too, matching what `aws s3 sync` will skip.
progress_bar() {
  local pid=$1 total=$2 width=30 start now got pct filled elapsed speed eta bar
  start=$(date +%s)
  [ "$total" -gt 0 ] || total=1
  while kill -0 "$pid" 2>/dev/null; do
    got=$(du -s -B1 "$DEST" 2>/dev/null | cut -f1)
    got=${got:-0}
    [ "$got" -gt "$total" ] && got=$total
    pct=$((got * 100 / total))
    filled=$((pct * width / 100))
    now=$(date +%s); elapsed=$((now - start))
    speed=$(( elapsed > 0 ? got / elapsed : 0 ))
    if [ "$speed" -gt 0 ]; then eta=$(fmt_time $(( (total - got) / speed ))); else eta="--"; fi
    bar="$(printf '%*s' "$filled" '' | tr ' ' '#')$(printf '%*s' $((width - filled)) '' | tr ' ' '-')"
    printf '\r  [%s] %3d%%  %s / %s  %s/s  ETA %s   ' \
      "$bar" "$pct" "$(human "$got")" "$(human "$total")" "$(human "$speed")" "$eta"
    sleep 1
  done
}

echo "Downloading $S3_URI -> $DEST"
START_TS=$(date +%s)
if [ "$MODE" = "folder" ]; then
  # sync skips files that are already downloaded with the same size, so a
  # re-run after an interruption only fetches what is missing.
  AWS_CMD=(aws "${AWS_ARGS[@]}" s3 sync "$S3_URI" "$DEST" --only-show-errors)
else
  AWS_CMD=(aws "${AWS_ARGS[@]}" s3 cp "$S3_URI" "$DEST/" --only-show-errors)
fi

if [ -t 1 ] || [ "$FORCE_PROGRESS" = "true" ]; then
  # Terminal (or --progress): run the download in the background and draw a bar.
  "${AWS_CMD[@]}" &
  AWS_PID=$!
  trap 'kill "$AWS_PID" 2>/dev/null; echo; echo "Download cancelled." >&2; exit 130' INT TERM
  progress_bar "$AWS_PID" "$TOTAL_BYTES"
  wait "$AWS_PID"
  STATUS=$?
  trap - INT TERM
  if [ "$STATUS" -eq 0 ]; then
    printf '\r  [%s] 100%%  %s / %s%*s\n' "$(printf '%*s' 30 '' | tr ' ' '#')" \
      "$(human "$TOTAL_BYTES")" "$(human "$TOTAL_BYTES")" 30 ''
  else
    echo
  fi
else
  # Not a terminal (log file / cron): no bar, just run it.
  "${AWS_CMD[@]}"
  STATUS=$?
fi
if [ "$STATUS" -ne 0 ]; then
  echo "Download failed." >&2
  exit 1
fi
echo "Downloaded in $(fmt_time $(( $(date +%s) - START_TS )))"

if [ "$KEEP_COMPRESSED" = "false" ]; then
  while IFS= read -r -d '' f; do
    echo "Decompressing $(basename "$f")..."
    case "$f" in
      *.gz)
        if command -v pigz >/dev/null 2>&1; then pigz -d -f "$f"; else gzip -d -f "$f"; fi ;;
      *.zst)
        zstd -d -f --rm -q "$f" ;;
    esac || { echo "Failed to decompress $f" >&2; exit 1; }
  done < <(find "$DEST" -type f \( -name '*.gz' -o -name '*.zst' \) -print0)
fi

date "+%Y-%m-%d %H:%M:%S $S3_URI" > "$DONE_MARKER"
echo "Done. Files in $DEST:"
find "$DEST" -type f ! -name '.download_complete' -printf '  %10s  %P\n' | sort -k2 | while read -r size name; do
  printf '  %8s  %s\n' "$(human "$size")" "$name"
done
