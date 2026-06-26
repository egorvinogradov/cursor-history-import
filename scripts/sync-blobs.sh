#!/usr/bin/env bash
#
# sync-blobs.sh
#
# Copy the content-addressed local blob store (cursorDiskKV rows whose key
# begins with `agentKv:`) from a source state.vscdb into the live
# state.vscdb. This is the same blob sync that `restore-workspace.sh`
# performs, broken out as a standalone utility so it can be used to fix an
# already-imported workspace that is throwing "Blob not found" errors on
# follow-up messages.
#
# The blob store is global, not workspace-scoped: a single sync covers
# every imported chat that was missing its referenced blobs.
#
# Usage:
#   ./sync-blobs.sh <source-state.vscdb> [options]
#   ./sync-blobs.sh --help
#
# Arguments:
#   <source-state.vscdb>    Path to the source DB.
#
# Options:
#   --db <path>             Target (live) state.vscdb. Default:
#                           ~/Library/Application Support/Cursor/User/globalStorage/state.vscdb
#                           Can also be set via the CURSOR_DB env var.
#   --apply                 Actually copy the rows. Without this flag the
#                           script runs as a dry run and only reports
#                           counts.
#   -h, --help              Show this help text.
#
# Safety:
#   * Refuses to write if Cursor.app is currently running.
#   * Takes a binary backup of the target DB (and WAL/SHM if present)
#     before writing.
#   * Uses INSERT OR IGNORE: existing rows on the target are preserved.
#   * Single transaction.

set -euo pipefail

usage() {
  awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
}

SRC=""
DB="${CURSOR_DB:-$HOME/Library/Application Support/Cursor/User/globalStorage/state.vscdb}"
APPLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --db) DB="${2:?--db requires a path}"; shift 2 ;;
    --db=*) DB="${1#--db=}"; shift ;;
    --apply) APPLY=1; shift ;;
    -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      if [[ -z "$SRC" ]]; then SRC="$1"; shift
      else echo "unexpected argument: $1" >&2; exit 2
      fi ;;
  esac
done

if [[ -z "$SRC" ]]; then
  echo "error: missing <source-state.vscdb>" >&2
  usage >&2
  exit 2
fi
if [[ ! -f "$SRC" ]]; then
  echo "error: source DB not found: $SRC" >&2
  exit 1
fi
if [[ ! -f "$DB" ]]; then
  echo "error: target DB not found: $DB" >&2
  exit 1
fi

if pgrep -x Cursor >/dev/null 2>&1 \
   || pgrep -f "Cursor.app/Contents/MacOS/Cursor" >/dev/null 2>&1 \
   || lsof "$DB" 2>/dev/null | grep -qi Cursor; then
  if [[ "$APPLY" == "1" ]]; then
    echo "error: Cursor appears to be running. Quit Cursor completely (Cmd-Q) and re-run." >&2
    exit 1
  else
    echo "note: Cursor appears to be running. Dry-run will still proceed (read-only)." >&2
  fi
fi

echo "source DB: $SRC"
echo "target DB: $DB"
echo

echo "=== Row counts (before) ==="
sqlite3 "$DB" "SELECT 'target agentKv:blob:  ' || COUNT(*) FROM cursorDiskKV WHERE key LIKE 'agentKv:blob:%';"
sqlite3 "$DB" "SELECT 'target agentKv:other: ' || COUNT(*) FROM cursorDiskKV WHERE key LIKE 'agentKv:%' AND key NOT LIKE 'agentKv:blob:%';"

SRC_TOTAL=$(sqlite3 "$SRC" "SELECT COUNT(*) FROM cursorDiskKV WHERE key LIKE 'agentKv:%';")
echo "source agentKv:*      $SRC_TOTAL"

SRC_ESC="${SRC//\'/\'\'}"
DELTA=$(sqlite3 "$DB" <<SQL
ATTACH DATABASE 'file:${SRC_ESC}?mode=ro' AS src;
SELECT COUNT(*) FROM src.cursorDiskKV sk
WHERE sk.key LIKE 'agentKv:%'
  AND NOT EXISTS (SELECT 1 FROM cursorDiskKV tk WHERE tk.key = sk.key);
SQL
)
echo "rows that would be copied (delta): $DELTA"
echo

if [[ "$APPLY" != "1" ]]; then
  echo "dry run only. Re-run with --apply to actually copy the rows."
  exit 0
fi

TS="$(date +%Y%m%d-%H%M%S)"
BACKUP="${DB}.bak-sync-blobs-${TS}"
echo "backing up target DB -> $BACKUP"
cp -p "$DB" "$BACKUP"
[[ -f "${DB}-wal" ]] && cp -p "${DB}-wal" "${BACKUP}-wal" || true
[[ -f "${DB}-shm" ]] && cp -p "${DB}-shm" "${BACKUP}-shm" || true

echo "copying agentKv:* rows..."
sqlite3 "$DB" <<SQL
PRAGMA journal_mode=WAL;
ATTACH DATABASE 'file:${SRC_ESC}?mode=ro' AS src;
BEGIN IMMEDIATE;
INSERT OR IGNORE INTO cursorDiskKV(key, value)
SELECT key, value FROM src.cursorDiskKV WHERE key LIKE 'agentKv:%';
COMMIT;
DETACH DATABASE src;
SQL

echo
echo "=== Row counts (after) ==="
sqlite3 "$DB" "SELECT 'target agentKv:blob:  ' || COUNT(*) FROM cursorDiskKV WHERE key LIKE 'agentKv:blob:%';"
sqlite3 "$DB" "SELECT 'target agentKv:other: ' || COUNT(*) FROM cursorDiskKV WHERE key LIKE 'agentKv:%' AND key NOT LIKE 'agentKv:blob:%';"
echo
echo "done. backup: $BACKUP"
echo "rollback: quit Cursor, then  mv \"$BACKUP\" \"$DB\"  (delete any -wal/-shm of the live DB first)."
