#!/usr/bin/env bash
#
# restore-workspace.sh
#
# Restore a single Cursor workspace (sidebar entry, chat headers, chat
# bodies, bubbles, checkpoints and content-addressed blobs) from a source
# state.vscdb into the live state.vscdb on this machine.
#
# Preserves the source workspace.id verbatim so that all chats referencing
# that workspaceIdentifier line up after import.
#
# Usage:
#   ./restore-workspace.sh <workspace-id> <source-state.vscdb> [options]
#   ./restore-workspace.sh --help
#
# Arguments:
#   <workspace-id>          The 32-hex workspace.id to restore.
#                           Use list-workspaces.sh to discover available ids.
#   <source-state.vscdb>    Path to the source DB exported from another
#                           machine.
#
# Options:
#   --db <path>             Target (live) state.vscdb. Default:
#                           ~/Library/Application Support/Cursor/User/globalStorage/state.vscdb
#                           Can also be set via the CURSOR_DB env var.
#   --no-blobs              Skip syncing the agentKv:* blob store. Imported
#                           chats will render but follow-up messages may
#                           fail with "Blob not found".
#   --dry-run               Print the plan but do not write to the target DB.
#   -h, --help              Show this help text.
#
# Safety:
#   * Refuses to run if Cursor.app is currently running.
#   * Validates that the workspace.id exists in the source DB before doing
#     any work.
#   * Writes a SQL backup of the ItemTable rows it mutates and prints the
#     exact rollback command at the end.
#   * Runs all changes inside a single BEGIN IMMEDIATE transaction;
#     rolls back on any error.

set -euo pipefail

usage() {
  awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
}

WS_ID=""
SRC=""
DB="${CURSOR_DB:-$HOME/Library/Application Support/Cursor/User/globalStorage/state.vscdb}"
NO_BLOBS=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --db) DB="${2:?--db requires a path}"; shift 2 ;;
    --db=*) DB="${1#--db=}"; shift ;;
    --no-blobs) NO_BLOBS=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      if [[ -z "$WS_ID" ]]; then WS_ID="$1"; shift
      elif [[ -z "$SRC" ]]; then SRC="$1"; shift
      else echo "unexpected argument: $1" >&2; exit 2
      fi ;;
  esac
done

if [[ -z "$WS_ID" || -z "$SRC" ]]; then
  echo "error: missing required arguments" >&2
  usage >&2
  exit 2
fi
if [[ ! -f "$SRC" ]]; then
  echo "error: source DB not found: $SRC" >&2
  exit 1
fi
if [[ ! -f "$DB" ]]; then
  echo "error: target DB not found: $DB" >&2
  echo "(launch Cursor at least once to create it, then quit Cursor and re-run)" >&2
  exit 1
fi

if pgrep -x Cursor >/dev/null 2>&1 \
   || pgrep -f "Cursor.app/Contents/MacOS/Cursor" >/dev/null 2>&1 \
   || lsof "$DB" 2>/dev/null | grep -qi Cursor; then
  echo "error: Cursor appears to be running. Quit Cursor completely (Cmd-Q) and re-run." >&2
  exit 1
fi

BAK="${DB}.bak-restore-ws-${WS_ID}.sql"

SRC="$SRC" DB="$DB" WS_ID="$WS_ID" BAK="$BAK" \
NO_BLOBS="$NO_BLOBS" DRY_RUN="$DRY_RUN" \
python3 - <<'PY'
import json
import os
import sqlite3
import subprocess
import sys
import time

src = os.environ["SRC"]
db = os.environ["DB"]
ws = os.environ["WS_ID"]
bak = os.environ["BAK"]
no_blobs = os.environ.get("NO_BLOBS") == "1"
dry_run = os.environ.get("DRY_RUN") == "1"

t0 = time.time()

s = sqlite3.connect(f"file:{src}?mode=ro&immutable=1", uri=True); s.text_factory = str
m = sqlite3.connect(db, uri=True); m.text_factory = str

def s_get(key):
    row = s.execute("SELECT value FROM ItemTable WHERE key=?", (key,)).fetchone()
    if not row or row[0] is None: return None
    v = row[0]
    if isinstance(v, (bytes, bytearray)): v = v.decode("utf-8", "replace")
    return json.loads(v)

def m_get(key):
    row = m.execute("SELECT value FROM ItemTable WHERE key=?", (key,)).fetchone()
    if not row or row[0] is None: return None
    v = row[0]
    if isinstance(v, (bytes, bytearray)): v = v.decode("utf-8", "replace")
    return json.loads(v)

s_projects = s_get("glass.localAgentProjects.v1") or []
s_headers  = s_get("composer.composerHeaders") or {"allComposers": []}
s_mem      = s_get("glass.localAgentProjectMembership.v1") or {}

target_projects = [p for p in s_projects if (p.get("workspace") or {}).get("id") == ws]
if not target_projects:
    print(f"error: no projects with workspace.id={ws} in source DB", file=sys.stderr)
    sys.exit(1)

target_pids = {p["id"] for p in target_projects}
print(f"source projects matching workspace.id={ws}: {len(target_projects)}")
for p in target_projects:
    uri = ((p.get("workspace") or {}).get("uri") or {})
    where = uri.get("fsPath") or (p.get("workspace") or {}).get("configPath") or "(unknown path)"
    print(f"  - {p.get('name') or '(unnamed)'}: {where}")

chats_by_mem = {cid for cid, pid in s_mem.items() if pid in target_pids}
chats_by_hdr = {
    h["composerId"] for h in s_headers.get("allComposers", [])
    if (h.get("workspaceIdentifier") or {}).get("id") == ws
}
target_chats = sorted(chats_by_mem | chats_by_hdr)
print(f"target chats: {len(target_chats)} "
      f"(by membership={len(chats_by_mem)}, by header={len(chats_by_hdr)})")

header_by_id = {h.get("composerId"): h for h in s_headers.get("allComposers", [])}
target_headers = [header_by_id[c] for c in target_chats if c in header_by_id]

print("fetching cursorDiskKV rows from source...", flush=True)
cd_rows, bub_rows, ck_rows = [], [], []
missing_cd = 0
for cid in target_chats:
    row = s.execute("SELECT value FROM cursorDiskKV WHERE key=?", (f"composerData:{cid}",)).fetchone()
    if not row or row[0] is None:
        missing_cd += 1
        continue
    v = row[0]
    if isinstance(v, (bytes, bytearray)): v = v.decode("utf-8", "replace")
    cd_rows.append((f"composerData:{cid}", v))
    for k, vv in s.execute("SELECT key,value FROM cursorDiskKV WHERE key GLOB ?", (f"bubbleId:{cid}:*",)):
        if isinstance(vv, (bytes, bytearray)): vv = vv.decode("utf-8", "replace")
        bub_rows.append((k, vv))
    for k, vv in s.execute("SELECT key,value FROM cursorDiskKV WHERE key GLOB ?", (f"checkpointId:{cid}:*",)):
        if isinstance(vv, (bytes, bytearray)): vv = vv.decode("utf-8", "replace")
        ck_rows.append((k, vv))

print(f"  composerData rows: {len(cd_rows)} (missing on source: {missing_cd})")
print(f"  bubble rows:       {len(bub_rows)}")
print(f"  checkpoint rows:   {len(ck_rows)}")

m_projects = m_get("glass.localAgentProjects.v1") or []
m_headers  = m_get("composer.composerHeaders") or {"allComposers": []}
m_mem      = m_get("glass.localAgentProjectMembership.v1") or {}

have_pids = {p.get("id") for p in m_projects}
have_hids = {h.get("composerId") for h in m_headers.get("allComposers", [])}

new_projects = [p for p in target_projects if p["id"] not in have_pids]
new_headers  = [h for h in target_headers if h.get("composerId") not in have_hids]
new_mem      = {cid: pid for cid, pid in s_mem.items() if pid in target_pids and cid not in m_mem}

src_blob_count = 0
if not no_blobs:
    src_blob_count = s.execute(
        "SELECT COUNT(*) FROM cursorDiskKV WHERE key LIKE 'agentKv:%'"
    ).fetchone()[0]

print()
print("plan:")
print(f"  project records to add:        {len(new_projects)} of {len(target_projects)}")
print(f"  composer headers to add:       {len(new_headers)} of {len(target_headers)}")
print(f"  membership entries to add:     {len(new_mem)}")
print(f"  composerData upserts:          {len(cd_rows)}")
print(f"  bubble upserts:                {len(bub_rows)}")
print(f"  checkpoint upserts:            {len(ck_rows)}")
if no_blobs:
    print("  agentKv:* blob sync:           SKIPPED (--no-blobs)")
else:
    print(f"  agentKv:* candidate rows:      {src_blob_count} "
          f"(INSERT OR IGNORE; existing rows preserved)")

if dry_run:
    print("\ndry run: no changes written.")
    s.close(); m.close()
    sys.exit(0)

sql = subprocess.check_output([
    "sqlite3", db,
    "SELECT 'UPDATE ItemTable SET value='||quote(value)||' WHERE key='||quote(key)||';' "
    "FROM ItemTable WHERE key IN ("
    "'glass.localAgentProjects.v1',"
    "'composer.composerHeaders',"
    "'glass.localAgentProjectMembership.v1')"
]).decode()
with open(bak, "w") as bf:
    bf.write("-- rollback: restores the 3 ItemTable rows mutated by restore-workspace.sh.\n")
    bf.write("-- Imported cursorDiskKV rows (composerData/bubble/checkpoint/agentKv) are NOT\n")
    bf.write("-- removed by this rollback; they simply become unreferenced.\n")
    bf.write(sql)
print(f"backup of mutated ItemTable rows: {bak}")

cur = m.cursor()
cur.execute("BEGIN IMMEDIATE")
try:
    if new_projects:
        cur.execute(
            "UPDATE ItemTable SET value=? WHERE key='glass.localAgentProjects.v1'",
            (json.dumps(m_projects + new_projects, separators=(",", ":")),),
        )
    if new_headers:
        m_headers["allComposers"] = list(m_headers.get("allComposers", [])) + new_headers
        cur.execute(
            "UPDATE ItemTable SET value=? WHERE key='composer.composerHeaders'",
            (json.dumps(m_headers, separators=(",", ":")),),
        )
    if new_mem:
        m_mem.update(new_mem)
        cur.execute(
            "UPDATE ItemTable SET value=? WHERE key='glass.localAgentProjectMembership.v1'",
            (json.dumps(m_mem, separators=(",", ":")),),
        )

    if cd_rows:
        cur.executemany(
            "INSERT OR REPLACE INTO cursorDiskKV(key,value) VALUES(?,?)", cd_rows
        )
    if bub_rows:
        cur.executemany(
            "INSERT OR REPLACE INTO cursorDiskKV(key,value) VALUES(?,?)", bub_rows
        )
    if ck_rows:
        cur.executemany(
            "INSERT OR REPLACE INTO cursorDiskKV(key,value) VALUES(?,?)", ck_rows
        )

    if not no_blobs:
        print("syncing agentKv:* blob store from source...", flush=True)
        cur.execute("ATTACH DATABASE ? AS src", (f"file:{src}?mode=ro&immutable=1",))
        before = cur.execute(
            "SELECT COUNT(*) FROM cursorDiskKV WHERE key LIKE 'agentKv:%'"
        ).fetchone()[0]
        cur.execute(
            "INSERT OR IGNORE INTO cursorDiskKV(key,value) "
            "SELECT key, value FROM src.cursorDiskKV WHERE key LIKE 'agentKv:%'"
        )
        after = cur.execute(
            "SELECT COUNT(*) FROM cursorDiskKV WHERE key LIKE 'agentKv:%'"
        ).fetchone()[0]
        cur.execute("DETACH DATABASE src")
        print(f"  agentKv rows on target: {before} -> {after} (+{after - before})")

    m.commit()
except Exception:
    m.rollback()
    raise

if cd_rows:
    placeholders = ",".join("?" * len(cd_rows))
    text_n = m.execute(
        "SELECT COUNT(*) FROM cursorDiskKV "
        f"WHERE typeof(value)='text' AND key IN ({placeholders})",
        [k for (k, _) in cd_rows],
    ).fetchone()[0]
    print(f"\nverify: composerData rows stored as TEXT: {text_n} / {len(cd_rows)}")
    if text_n != len(cd_rows):
        print("WARNING: some composerData rows are not TEXT affinity. "
              "The renderer will silently fail to parse them and the chat will "
              "appear empty. Re-import with this script (which forces TEXT).",
              file=sys.stderr)

print(f"elapsed: {time.time() - t0:.1f}s")
s.close(); m.close()
PY

if [[ "$DRY_RUN" != "1" ]]; then
  echo
  echo "Rollback (restores the 3 ItemTable rows):"
  echo "  sqlite3 \"$DB\" \".read '$BAK'\""
fi
