#!/usr/bin/env bash
#
# list-workspaces.sh
#
# Read a Cursor state.vscdb (read-only) and produce a CSV listing every
# workspace (project) record in it, together with the number of chats and
# composer headers associated with each workspace.id.
#
# Usage:
#   ./list-workspaces.sh <source-state.vscdb> [--out <output.csv>]
#   ./list-workspaces.sh --help
#
# Arguments:
#   <source-state.vscdb>   Path to the source state.vscdb to inspect.
#                          Typically copied from another machine, e.g.
#                          ~/Library/Application Support/Cursor/User/globalStorage/state.vscdb
#
# Options:
#   --out <output.csv>     Where to write the CSV. Default:
#                          ~/Downloads/workspaces-<basename>.csv
#   -h, --help             Show this help text.
#
# The source DB is opened read-only. No writes are performed.

set -euo pipefail

usage() {
  awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
}

SRC=""
OUT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage; exit 0 ;;
    --out)
      OUT="${2:?--out requires a path}"; shift 2 ;;
    --out=*)
      OUT="${1#--out=}"; shift ;;
    -*)
      echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      if [[ -z "$SRC" ]]; then
        SRC="$1"; shift
      else
        echo "unexpected argument: $1" >&2; exit 2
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

if [[ -z "$OUT" ]]; then
  base="$(basename "$SRC")"
  base="${base%.vscdb}"
  OUT="$HOME/Downloads/workspaces-${base}.csv"
fi

SRC="$SRC" OUT="$OUT" python3 - <<'PY'
import csv
import json
import os
import sqlite3
import sys

src = os.environ["SRC"]
out = os.environ["OUT"]

conn = sqlite3.connect(f"file:{src}?mode=ro", uri=True)
conn.text_factory = str

def get_json(key):
    row = conn.execute("SELECT value FROM ItemTable WHERE key=?", (key,)).fetchone()
    if not row or row[0] is None:
        return None
    val = row[0]
    if isinstance(val, (bytes, bytearray)):
        val = val.decode("utf-8", "replace")
    try:
        return json.loads(val)
    except json.JSONDecodeError as exc:
        print(f"warning: could not parse {key}: {exc}", file=sys.stderr)
        return None

projects   = get_json("glass.localAgentProjects.v1") or []
membership = get_json("glass.localAgentProjectMembership.v1") or {}
headers    = get_json("composer.composerHeaders") or {"allComposers": []}

by_ws = {}
for p in projects:
    ws = p.get("workspace") or {}
    wid = ws.get("id")
    if not isinstance(wid, str):
        continue
    uri = ws.get("uri") if isinstance(ws.get("uri"), dict) else {}
    fs_path = uri.get("fsPath") if isinstance(uri, dict) else None
    config_path = ws.get("configPath")
    entry = by_ws.setdefault(wid, {
        "workspace_id": wid,
        "fsPath": fs_path or "",
        "configPath": config_path or "",
        "projects": [],
        "project_count": 0,
        "archived_project_count": 0,
        "chat_count": 0,
        "header_count": 0,
    })
    entry["projects"].append({
        "id": p.get("id"),
        "name": p.get("name") or "",
        "archived": bool(p.get("isArchived")),
    })
    entry["project_count"] += 1
    if p.get("isArchived"):
        entry["archived_project_count"] += 1

proj_to_ws = {
    p.get("id"): (p.get("workspace") or {}).get("id")
    for p in projects
}

for chat_id, pid in membership.items():
    wid = proj_to_ws.get(pid)
    if wid in by_ws:
        by_ws[wid]["chat_count"] += 1

for h in headers.get("allComposers", []):
    wid = (h.get("workspaceIdentifier") or {}).get("id")
    if wid in by_ws:
        by_ws[wid]["header_count"] += 1

rows = sorted(by_ws.values(), key=lambda e: e["chat_count"], reverse=True)

os.makedirs(os.path.dirname(os.path.abspath(out)) or ".", exist_ok=True)
with open(out, "w", newline="") as f:
    w = csv.writer(f)
    w.writerow([
        "workspace_id",
        "fsPath_or_configPath",
        "project_count",
        "archived_project_count",
        "chat_count",
        "header_count",
        "project_names",
    ])
    for e in rows:
        path = e["fsPath"] or e["configPath"]
        names = " | ".join(sorted({p["name"] for p in e["projects"] if p["name"]}))[:300]
        w.writerow([
            e["workspace_id"],
            path,
            e["project_count"],
            e["archived_project_count"],
            e["chat_count"],
            e["header_count"],
            names,
        ])

print(f"wrote {len(rows)} workspaces -> {out}")
conn.close()
PY
