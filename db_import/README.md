# DB Import (MySQL dumps)

Downloads a day's database backup from S3 and imports it into the local
docker MySQL (`mysql` container).

## Quick start

```bash
import_dump 17-11-2026                # download (if needed) + import, runs as a daemon
```

The log is then shown live (download progress bar, then per-table import
progress). **Ctrl+C or closing the terminal only stops watching; the import
keeps running.** To watch it again later:

```bash
import_dump --watch
```

`import_dump` is a zsh alias for `scripts/import_dump.sh`.

> **Warning:** every import **drops and recreates `flow_api`**. Local changes
> in that database are lost.

## Folder layout

```
db_import/
├── .env                  credentials + settings (private, chmod 600)
├── .env.example          template for .env
├── README.md
├── dumps/DD-MM-YYYY/     downloaded backups, one folder per day
├── logs/YYYY-MM-DD/      import logs (+ temporary chunk files during a run)
└── scripts/
    ├── import_dump.sh        main entry point: download + full import
    ├── download_dump.sh      download from S3 (with progress bar)
    ├── split_dump.sh         split a dump into one .sql file per table
    ├── import_chunks.sh      drop/create flow_api, import schema, then table chunks
    ├── import_other_dbs.sh   import the multi-database dump (full_dbs)
    └── load_env.sh           loads .env (used by the other scripts)
```

## Setup (one time)

1. **AWS CLI** is installed in `~/.local/aws-cli` (`aws --version` to check).
2. **Create and fill in `.env`** (`cp .env.example .env && chmod 600 .env`):

   | Variable | Meaning |
   |---|---|
   | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | AWS keys with read access to the backup bucket |
   | `AWS_SESSION_TOKEN` | only for temporary keys, otherwise leave empty |
   | `AWS_DEFAULT_REGION` | region of the bucket |
   | `S3_DUMP_PATH` | S3 folder of a backup; `{DATE}` is replaced by the date you pass |
   | `LOCAL_DUMP_DIR` | where backups are downloaded (default `dumps/`) |
   | `DOCKER_CONTAINER`, `MYSQL_USER`, `MYSQL_PASSWORD`, `MYSQL_DATABASE` | local MySQL |
   | `SKIP_DATABASES` | optional, comma-separated databases in `full_dbs` to skip |

   Any variable can be overridden for one run from the shell, e.g.
   `MYSQL_DATABASE=test_db import_dump 17-11-2026`.

## The backup files

Each day's S3 folder contains three files (`.gz`/`.zst` are decompressed automatically):

| File | Contents | How it is imported |
|---|---|---|
| `flow_api_schema_only_<date>_<time>.sql` | structure of **all** flow_api tables | imported first, creates every table |
| `flow_api_data_excluding_<date>_<time>.sql` | flow_api tables **with data** (some large tables excluded) | split per table, loaded in parallel into the existing tables |
| `full_dbs_<date>_<time>.sql` | the other databases | imported as-is, in parallel with flow_api |

## What `import_dump` does

1. **Download** the backup into `dumps/<date>/`, or **reuse** it if that day
   was already downloaded. An interrupted download is resumed. `--fresh`
   deletes the folder and downloads it again.
2. **Other databases** (`full_dbs`) start importing in the background.
   Sections for `flow_api`, `mysql`, `sys`, `information_schema` and
   `performance_schema` are always skipped, so it can never overwrite
   flow_api or the MySQL users.
3. **flow_api**:
   1. drop and recreate the database,
   2. import the **schema** file, so every table exists (tables without data stay empty),
   3. split the **data** file into one file per table and import them with 4
      parallel connections, biggest first. Tables are *not* dropped again here,
      so the schema is kept and FK-linked tables don't deadlock,
   4. recreate views / routines last.
4. Print a summary (`flow_api: OK`, `other DBs: OK`) and the total time.

Data is skipped for the tables in `EXCLUDE_LIST` (top of `scripts/split_dump.sh`);
they keep their (empty) structure from the schema file.

## Commands and parameters

### `import_dump` (`scripts/import_dump.sh`): download + full import

```bash
import_dump DD-MM-YYYY       [options]   # uses dumps/DD-MM-YYYY, downloads if needed
import_dump /path/to/folder  [options]   # files already in a folder, never downloads
```

| Parameter | Effect | Default |
|---|---|---|
| `DD-MM-YYYY` | backup date; fills `{DATE}` in `S3_DUMP_PATH`, files go to `dumps/DD-MM-YYYY/` | required (or a folder) |
| `/path/to/folder` | import the three files from this folder instead of a date | |
| *(default)* | runs as a daemon: fully detached, output in a log file, safe to close the terminal | ✓ |
| `--foreground` | run in this terminal instead, output on screen (no log file); closing the terminal stops it | off |
| `--daemon` | same as the default (still accepted) | |
| `--jobs=N` | parallel table imports | 4 (or the CPU core count, if lower) |
| `--fresh` | delete `dumps/<date>/` and download it again | off: reuse existing download |
| `--skip-download` | never download; fail if files are missing | off |
| `--schema-only` | flow_api structure only, no data | off |
| `--skip-other-dbs` | don't import `full_dbs` | off |
| `--delete-dumps` | delete the downloaded files after a successful import | off: keep them |
| `--no-follow` | start in the background and return to the prompt, without showing the log | off: log shown live |
| `--watch` | (used alone) show the latest import's log live; if it already finished, its last lines | |

Not allowed together: `--fresh` with a folder, `--fresh` with `--skip-download`.

### `download_dump.sh`: download only

```bash
scripts/download_dump.sh DD-MM-YYYY [options]
scripts/download_dump.sh s3://bucket/path/folder/ [options]   # any S3 folder (trailing /)
scripts/download_dump.sh s3://bucket/path/file.sql.gz [options]   # one file
```

| Parameter | Effect | Default |
|---|---|---|
| `DD-MM-YYYY` | fills `{DATE}` in `S3_DUMP_PATH` from `.env` | |
| `s3://...` | download this S3 path instead of `S3_DUMP_PATH` | |
| `--date=DD-MM-YYYY` | same as passing the date as the first parameter | |
| `--dest=DIR` | where to save | `LOCAL_DUMP_DIR/DD-MM-YYYY` |
| `--fresh` | delete the existing folder and download again | off: reuse / resume |
| `--keep-compressed` | don't decompress `.gz` / `.zst` | off: decompress |
| `--progress` | draw the progress bar even when output goes to a file (`import_dump` uses this for its log) | bar only in a terminal |
| `--profile=NAME` | use an AWS CLI profile instead of the `.env` keys | `.env` keys |
| `--split-dir=DIR` | the largest file will be split into DIR afterwards; count that in the disk space check (`import_dump` passes this) | |

If the folder already exists:

| State | Without `--fresh` | With `--fresh` |
|---|---|---|
| fully downloaded (`.download_complete` marker) | reused, nothing downloaded | folder deleted, downloaded again |
| interrupted download | resumed | folder deleted, downloaded again |

`--fresh` only deletes folders inside `LOCAL_DUMP_DIR`; it refuses a custom
`--dest` elsewhere. The script checks credentials and free disk space first, and
shows a progress bar when run in a terminal (or with `--progress`).

**Disk space check:** before downloading anything, the estimated peak is
compared with the free space. The peak is the download plus the decompressed
files (compressed size x `DECOMPRESS_RATIO`, default 8), or the decompressed
files plus the split files, whichever is bigger, plus `MIN_FREE_GB` (default 2)
kept free. If it doesn't fit, nothing is downloaded and old download folders
are listed with their sizes. `import_dump` checks again before splitting
(data file size + `MIN_FREE_GB`), so a reused download can't fill the disk
either; it stops before `flow_api` is touched.

### `import_chunks.sh`: flow_api schema + data (advanced)

```bash
scripts/import_chunks.sh [CHUNK_DIR] [--schema=FILE] [--jobs=N]
```

| Parameter | Effect | Default |
|---|---|---|
| `CHUNK_DIR` | folder of per-table files from `split_dump.sh` | optional |
| `--schema=FILE` | import this schema file first (after drop/create) | none |
| `--jobs=N` | parallel table imports | 4 |

Needs at least one of `CHUNK_DIR` / `--schema`. **Always drops and recreates
`MYSQL_DATABASE` first.**

### `split_dump.sh`: split a dump per table (advanced)

```bash
scripts/split_dump.sh DUMP.sql CHUNK_DIR [--data-only] [--schema-only]
```

| Parameter | Effect |
|---|---|
| `DUMP.sql` | dump to split |
| `CHUNK_DIR` | output folder (must be empty or not exist) |
| `--data-only` | tables already exist: drop `DROP TABLE`, make `CREATE TABLE IF NOT EXISTS`, skip placeholder views (used by `import_dump`) |
| `--schema-only` | keep table structures, drop all data |

### `import_other_dbs.sh`: other databases (advanced)

```bash
scripts/import_other_dbs.sh full_dbs.sql [--dry-run]
```

| Parameter | Effect |
|---|---|
| `full_dbs.sql` | multi-database dump |
| `--dry-run` | only list which databases would be imported / skipped |

### Environment overrides (any script)

Every `.env` variable can be overridden for one run, plus:

| Variable | Effect | Example |
|---|---|---|
| `MYSQL_DATABASE` | import flow_api into another database | `MYSQL_DATABASE=flow_test import_dump 17-11-2026` |
| `SKIP_DATABASES` | extra databases in `full_dbs` to skip | `SKIP_DATABASES=db1,db2 import_dump 17-11-2026` |
| `EXCLUDE_LIST` | tables whose data is skipped (replaces the list in `split_dump.sh`) | `EXCLUDE_LIST=otps,heartbeats import_dump 17-11-2026` |
| `LOCAL_DUMP_DIR` | download folder | `LOCAL_DUMP_DIR=/data/dumps import_dump 17-11-2026` |
| `DECOMPRESS_RATIO` | decompressed size = compressed size x this, for the disk space check (default 8) | `DECOMPRESS_RATIO=6 import_dump 17-11-2026` |
| `MIN_FREE_GB` | disk space to keep free on top of the estimate (default 2) | `MIN_FREE_GB=0 import_dump 17-11-2026` |

### Common examples

```bash
import_dump 17-11-2026                              # normal daily import (daemon)
import_dump 17-11-2026 --fresh                      # re-download, then import
import_dump 17-11-2026 --foreground                 # watch it in the terminal
import_dump 17-11-2026 --skip-other-dbs             # flow_api only
import_dump 17-11-2026 --schema-only --skip-other-dbs   # empty tables only, fast
import_dump 17-11-2026 --delete-dumps               # free disk space afterwards
import_dump ~/Downloads/backup                      # files you already have

import_dump 17-11-2026 --no-follow                 # start and get the prompt back
import_dump --watch                                 # look at it again later

scripts/import_other_dbs.sh dumps/17-11-2026/full_dbs_*.sql --dry-run   # what's inside
```

## Logs

- One log per run: `logs/YYYY-MM-DD/YYYYMMDDHHMMSS.log` (+ `.pid` with the process id).
- Watch the running (or last) import: `import_dump --watch`.
- Download progress: `[######--------]  40%  2.1GB / 5.3GB  85MB/s  ETA 1m02s`.
- Import progress after each table:
  `[progress] [#####-----]  54%  97/180 tables  2.4GB / 4.5GB  elapsed 6m10s`.
  It is measured by data size; the biggest table usually finishes last, so the
  bar can stay just below 100% for a while.
- Per-table lines like `[loans] imported in 912s`, failures as `[table] FAILED`.
- Stop a running import: `kill $(cat logs/<day>/<run>.pid)`.

## Performance notes

- A full import takes about **20 minutes**; the largest table
  (`account_stmts`, ~18 min) sets the floor, since one table cannot be split
  across jobs. More `--jobs` mostly adds disk contention.
- MySQL is tuned for fast local imports in
  `~/Flow/docker/mysql/my.cnf` (3G buffer pool, 2G redo log, no binlog,
  relaxed flushing). Local development only, not for production.
- `vm.swappiness=10` (`/etc/sysctl.d/99-swappiness.conf`) keeps the desktop
  responsive during imports.
- Free disk space: decompressed dumps plus temporary chunk files need roughly
  2x the dump size. Use `--delete-dumps` or clean `dumps/` regularly.

## Troubleshooting

| Problem | Fix |
|---|---|
| `AWS credentials not working` | check the keys/region in `.env` |
| `Not enough free disk space ...` | delete old folders in `dumps/` (the message lists them), or use `--delete-dumps`; nothing was downloaded or imported |
| `No files found at s3://...` | wrong date, or the backup isn't uploaded yet |
| `ERROR 3546 ... GTID_PURGED cannot be changed`, every table `FAILED in 0s`, tables empty | old scripts copied the backup's GTID line into every table file; fixed: the scripts now strip `SET @@GLOBAL.GTID_PURGED` |
| `Deadlock found` on a table | make sure `split_dump.sh` runs with `--data-only` (import_dump does this) |
| `[table] FAILED` in the log | read the error line above it; re-run the import |
| System slow during import | close Chrome/heavy apps, or lower `innodb_buffer_pool_size` in `my.cnf` |
