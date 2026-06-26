# cursor-history-import

Move Cursor 3 chat history, workspaces, subagent transcripts, and
conversation context from one Mac to another by copying a single SQLite
file. Three small Bash + Python scripts inspect a snapshot of the source
machine's `state.vscdb`, then surgically merge the workspaces you select
into the live `state.vscdb` on the destination machine. Re-running is
safe (every write is idempotent), every change is reversible via a
written-out SQL backup, and Cursor only ever sees a single atomic
transaction.

## Why this exists

Cursor 3 has no first-party "export and import chat history" workflow,
and the chat data is not stored in a documented location. After
upgrading to a new Mac, the obvious approach (drag-copy
`~/Library/Application Support/Cursor`) wipes the destination's existing
chats and still leaves imported chats half-broken: chats appear in the
sidebar but render as empty, subagents spin forever on "Loading...",
and the first follow-up message fails with `[internal] Blob not
found`. This repository documents exactly where the chat state lives,
which gotchas to expect, and provides three minimal scripts that
preserve both sides of the merge.

## Workflow

The supported workflow is a one-way copy from an old machine ("source")
to a new machine ("target"). The same `state.vscdb` can also be used to
restore an individual workspace onto the same machine after an
accidental delete; the procedure is identical.

1. **Quit Cursor on the source machine.** Cursor must not be holding a
   write lock on the source DB while you copy it. `Cmd-Q`, not just
   close the window.
2. **Copy `state.vscdb` to the target machine.** The file lives at
   `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`.
   Any transport works: `rsync` over SSH, AirDrop, USB drive, scp. Copy
   it to e.g. `~/Downloads/source-state.vscdb` on the target machine.
   You do **not** need the `*-wal` / `*-shm` sidecar files when Cursor
   has been cleanly quit; if they exist, copying them too is harmless.
3. **Quit Cursor on the target machine.** Same as step 1. The scripts
   refuse to run if Cursor is still running on the target.
4. **List the workspaces in the source DB:**
   ```bash
   ./scripts/list-workspaces.sh ~/Downloads/source-state.vscdb
   ```
   This produces a CSV in `~/Downloads/` with one row per
   workspace, including its `workspace_id`, project path, chat count
   and archived count. Open it in any spreadsheet and pick the
   `workspace_id` values you want to restore.
5. **Restore each workspace, one at a time, by id:**
   ```bash
   ./scripts/restore-workspace.sh <workspace-id> ~/Downloads/source-state.vscdb
   ```
   The script prints a plan (how many project records, headers,
   membership entries, composerData rows, bubbles, checkpoints and
   blobs it intends to write), writes a SQL backup of the three
   `ItemTable` rows it mutates, then commits the import in a single
   transaction. Repeat for each workspace you want.
6. **Relaunch Cursor on the target machine.** The imported workspaces
   appear in the sidebar, all chats are readable, and follow-up
   messages work because the content-addressed blob store was copied
   alongside the chats.

If you only want to fix `Blob not found` errors on chats that were
already imported by some other means, run `scripts/sync-blobs.sh`
instead of the full restore. See *Scripts* below.

## What gets restored

For each workspace.id you pass to `restore-workspace.sh`:

- **Sidebar workspace entry.** The project record (path, name,
  timestamps, archived flag) is appended to
  `glass.localAgentProjects.v1`.
- **Sidebar chat list.** Every composer header tagged with this
  workspace.id is appended to `composer.composerHeaders.allComposers`.
- **Chat history.** The full `composerData:<composerId>` row (chat
  metadata and `conversationState`) is upserted as **TEXT** affinity,
  for every chat in the workspace.
- **Individual messages.** Every `bubbleId:<composerId>:<bubbleId>` row
  (each user and assistant turn) is upserted.
- **Checkpoints.** Every `checkpointId:<composerId>:<checkpointId>` row
  is upserted, so the in-chat "restore checkpoint" UI works.
- **Project membership.** The composer-to-project mapping in
  `glass.localAgentProjectMembership.v1` is merged.
- **Conversation continuation.** The entire `agentKv:*` content-
  addressed blob store is copied with `INSERT OR IGNORE`, so file
  snapshots, conversation summaries, plans and subagent state
  referenced by `conversationState` can be resolved locally when you
  send a follow-up message.

After the import, you can read history, open subagent transcripts,
restore checkpoints, and continue any chat by sending a new message.

## Caveats

- **Multi-root workspaces** also reference a `.code-workspace` file at
  `~/Library/Application Support/Cursor/glassMultiRootWorkspaces/<name>.code-workspace`.
  Single-folder workspaces do not. If `list-workspaces.sh` reports a
  workspace whose path column is a `.code-workspace` file rather than a
  directory, copy that file from the source machine to the same
  location on the target before relaunching Cursor.
- **Archived chats** are restored as-is (the `isArchived` flag on each
  project record is preserved). They will not appear in the main
  sidebar list; surface them via Cursor's archived-chat UI.
- **Blob store size.** The `agentKv:*` rows can be a substantial
  fraction of the entire DB (often tens to hundreds of megabytes).
  This is normal: each blob is a snapshot of file content, plan, or
  conversation summary captured during a previous chat. `INSERT OR
  IGNORE` keeps existing target rows; the script will not duplicate.
- **No cloud blobs.** Cursor 3 stores conversation summaries locally
  by SHA-256; the cloud has no copy of these blobs for chats run on
  another machine. There is no remote fallback if `sync-blobs.sh` is
  not run, so always include the blob sync unless you have a specific
  reason not to (`--no-blobs` on `restore-workspace.sh`).
- **Source DB is opened read-only.** The scripts never write to it.
- **Cursor account / settings.** This repo only deals with chat
  history. Cursor account login, MCP server config, rules, themes and
  similar live in other files and are out of scope.

## Storage architecture

All chat data observed in Cursor 3.9.x on macOS lives in a single
SQLite database:

```
~/Library/Application Support/Cursor/User/globalStorage/state.vscdb
```

There are no JSONL transcripts, no IndexedDB stores, and the
`blob_storage/` folder is unrelated to chat content. The two tables
that matter are `cursorDiskKV` and `ItemTable`. Both are simple
`(key TEXT PRIMARY KEY, value TEXT/BLOB)` key-value stores.

### `cursorDiskKV` (large per-chat / per-blob payloads)

| Key prefix                               | What it is                                                                 |
|------------------------------------------|----------------------------------------------------------------------------|
| `composerData:<composerId>`              | Chat metadata JSON. **Must be SQLite TEXT affinity.** See note below.      |
| `bubbleId:<composerId>:<bubbleId>`       | A single message turn in a chat.                                           |
| `checkpointId:<composerId>:<checkpointId>` | An in-chat checkpoint snapshot.                                          |
| `agentKv:blob:<sha256-hex>`              | Content-addressed local blob. File snapshots, conversation summaries, prompt context. |
| `agentKv:checkpoint:*`                   | Checkpoint side data (older format; V10/V11 migration inlined most of it into `composerData`). |
| `agentKv:bubbleCheckpoint:*`             | Per-bubble checkpoint side data.                                           |
| `agentKv:artifact:*`                     | Artifact side data.                                                        |

When restoring, the safe rule is "copy every row whose key matches
`agentKv:%`": the renderer's blob resolver does not distinguish
between blob subtypes by prefix at the SQL layer.

### `ItemTable` (small global state, all JSON-encoded TEXT)

| Key                                            | What it is                                                                                                                  |
|------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------|
| `glass.localAgentProjects.v1`                  | Array of every workspace/project record visible in the sidebar. Each entry: `{id, name, workspace: {id, uri: {fsPath, ...}}, createdAt, lastUpdatedAt, isArchived}`. |
| `composer.composerHeaders`                     | `{allComposers: [...]}` — array of chat header objects (the sidebar chat list and the "Open subagent" path both read this). |
| `glass.localAgentProjectMembership.v1`         | `{<composerId>: <projectId>}` map tying each chat to a project (and therefore to a workspace).                              |
| `composer.composerHeaders.tableGateEnabled`    | Feature flag toggling between the JSON blob above and a dedicated `composerHeaders` SQL table. In current versions the JSON blob is the source of truth. |

### Deep findings

These four observations are what makes the import work where naive
file-copy fails:

#### 1. BLOB vs TEXT typeof gotcha (`composerData`)

The renderer reads `composerData:<composerId>` rows and unconditionally
calls `JSON.parse(value)` on what SQLite hands back. If the value is
stored with `BLOB` affinity, the Python `sqlite3` driver (or any
binding that auto-detects) hands the renderer a `Uint8Array`.
`JSON.parse(Uint8Array)` throws `SyntaxError`. The error is caught by
a no-op logger inside `composerDataHandleManager.loadFromStorage`, so
the failure is silent. The visible symptom is that the chat appears in
the sidebar but, when clicked, renders as an empty/blank chat with no
history.

The fix is to ensure every `composerData:*` row is stored as `TEXT`.
`restore-workspace.sh` does this by decoding any `bytes` values to
`str` in Python before the `INSERT OR REPLACE`, and verifies the
result with `typeof(value) = 'text'` after the commit.

#### 2. `workspace.id` randomness

`workspace.id` is a random 32-character hex string generated by Cursor
the first time a folder is opened on a given machine. It is stored
inside the project record (under `workspace.id`) alongside the
absolute `fsPath`. The same folder opened on two machines will have
**two different ids** unless one machine's record was imported from
the other. Every chat tied to a workspace stores the workspace.id in
its own `workspaceIdentifier`, so when restoring you must carry the
source's `workspace.id` over **verbatim** — otherwise the imported
chats reference an id that nothing else on the target machine knows
about, the project sidebar entry and the chat list diverge, and you
get a "ghost" workspace with no chats. `restore-workspace.sh` selects
target chats by matching the source `workspace.id` and writes the
project record exactly as it appeared in the source.

#### 3. The four things needed for a chat to be fully functional

For a single chat to show in the sidebar, render, and accept follow-up
messages, **all four** of these must be present on the target DB:

1. A `composer.composerHeaders.allComposers` entry whose
   `workspaceIdentifier.id` matches an existing project record →
   sidebar list and "Open subagent" code paths read from here.
2. A `cursorDiskKV` row at `composerData:<composerId>` with
   `typeof(value) = 'text'` → chat metadata and `conversationState`.
3. `cursorDiskKV` rows at `bubbleId:<composerId>:*` → the actual
   user/assistant messages displayed when you open the chat.
4. All `agentKv:blob:<sha256>` rows referenced by that chat's
   `conversationState` (summaryArchive, fileStatesV2, plan,
   subagentStates, etc.) → required to compose the next prompt when
   you hit Send. Missing blobs surface as `[internal] Blob not found`
   on the first follow-up.

Subagent transcripts are themselves `composerData`/`bubbleId` rows;
the same four-part rule applies. Restoring the parent chat without
its subagents leaves the "Loading..." spinner stuck forever on those
subagent panels.

#### 4. `composer.composerHeaders` JSON blob vs SQL table

In current versions of Cursor 3, the sidebar chat list is read from
the JSON array stored in `ItemTable['composer.composerHeaders']`. A
separate SQL table named `composerHeaders` exists and is enabled when
`ItemTable['composer.composerHeaders.tableGateEnabled'] = 'true'`. We
have not observed a deployed configuration where the table-gated path
is the source of truth, so the scripts in this repo write to the JSON
blob only. If you find a build of Cursor where the SQL table is
authoritative, mirror the JSON header entries into the table.

## Scripts

All three scripts live under `scripts/` and accept `--help`. They are
plain Bash with an inline Python heredoc — no separate Python files,
no virtualenv, no dependencies beyond the macOS-bundled `python3` and
`sqlite3`.

### `list-workspaces.sh`

Read-only inspection of a source DB.

```
./scripts/list-workspaces.sh <source-state.vscdb> [--out <output.csv>]
```

| Flag                  | Default                                          | Meaning                                  |
|-----------------------|--------------------------------------------------|------------------------------------------|
| `<source-state.vscdb>` | (required positional)                           | Path to the source DB.                   |
| `--out <path>`        | `~/Downloads/workspaces-<basename>.csv`          | Where to write the CSV report.           |
| `-h`, `--help`        |                                                  | Show usage.                              |

CSV columns: `workspace_id`, `fsPath_or_configPath`, `project_count`,
`archived_project_count`, `chat_count`, `header_count`,
`project_names`. Sorted by chat count, descending.

### `restore-workspace.sh`

Merge a single workspace and everything it owns into the live DB.

```
./scripts/restore-workspace.sh <workspace-id> <source-state.vscdb> [options]
```

| Flag                  | Default                                                                          | Meaning                                                                 |
|-----------------------|----------------------------------------------------------------------------------|-------------------------------------------------------------------------|
| `<workspace-id>`      | (required positional)                                                            | The 32-hex workspace.id from `list-workspaces.sh`.                      |
| `<source-state.vscdb>` | (required positional)                                                           | Path to the source DB.                                                  |
| `--db <path>`         | `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb` or `$CURSOR_DB` | Target (live) DB.                                                       |
| `--no-blobs`          | off                                                                              | Skip the `agentKv:*` blob copy. Faster but follow-ups may break.        |
| `--dry-run`           | off                                                                              | Print the plan only; do not write to the target DB.                     |
| `-h`, `--help`        |                                                                                  | Show usage.                                                             |

Idempotent: re-running with the same args after a partial run is safe.
Refuses to run if Cursor is running. Validates that the workspace.id
exists in the source. Writes a SQL rollback file next to the target
DB and prints the exact `sqlite3 ... ".read ..."` recovery command.

### `sync-blobs.sh`

Stand-alone agentKv blob sync for when chats are already imported but
follow-ups fail with `Blob not found`.

```
./scripts/sync-blobs.sh <source-state.vscdb> [--apply]
```

| Flag                  | Default                                                                          | Meaning                                                  |
|-----------------------|----------------------------------------------------------------------------------|----------------------------------------------------------|
| `<source-state.vscdb>` | (required positional)                                                           | Path to the source DB.                                   |
| `--db <path>`         | `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb` or `$CURSOR_DB` | Target (live) DB.                                        |
| `--apply`             | off                                                                              | Actually copy the rows. Without it, dry-run only.        |
| `-h`, `--help`        |                                                                                  | Show usage.                                              |

Takes a binary backup of the target DB (and `-wal` / `-shm` sidecars
if present) before writing. Refuses to write if Cursor is running.
`INSERT OR IGNORE`, single transaction.

## Troubleshooting

- **Chats are missing from the sidebar.** Either no project record
  with the corresponding workspace.id is present, or
  `composer.composerHeaders.allComposers` has no entry for those
  chats. Re-run `restore-workspace.sh` for the missing workspace.id;
  the script deduplicates on project id and composer id.
- **Workspace appears in sidebar but contains no chats.** The
  workspace.id on the target probably does not match the workspace.id
  on the source. Check with `sqlite3 "$DB" "SELECT value FROM
  ItemTable WHERE key='glass.localAgentProjects.v1'"` and confirm the
  id. The fix is to remove the target's own auto-generated project
  record for that path, then re-import.
- **Chat shows in sidebar but the body is empty.** The
  `composerData:<composerId>` row was stored as BLOB rather than
  TEXT. Re-run `restore-workspace.sh`; it forces TEXT affinity and
  reports the count of TEXT rows after commit.
- **Subagent panel stuck on "Loading..." forever.** The subagent's own
  `composerData` / `bubbleId` rows are missing. Confirm with `sqlite3
  "$DB" "SELECT key FROM cursorDiskKV WHERE key LIKE
  'composerData:<subagent-id>%'"`. If empty, re-import; subagent rows
  are pulled in alongside the parent.
- **`[internal] Blob not found` on the first follow-up message.** The
  `agentKv:blob:<sha256>` rows referenced by `conversationState`
  weren't copied. Run `scripts/sync-blobs.sh <source> --apply`.

## How to roll back

`restore-workspace.sh` writes a SQL backup of the three `ItemTable`
rows it mutates (`glass.localAgentProjects.v1`,
`composer.composerHeaders`, `glass.localAgentProjectMembership.v1`) to
a file next to the live DB. It prints the exact recovery command at
the end of a successful run; the command looks like:

```bash
sqlite3 "<target-db>" ".read '<target-db>.bak-restore-ws-<workspace-id>.sql'"
```

That restores the sidebar / chat-list state to exactly what it was
before the import. The imported `cursorDiskKV` rows (composerData,
bubbles, checkpoints, blobs) are **not** auto-deleted by the
rollback; they become unreferenced and the renderer no longer reaches
them, but they continue to occupy disk. If you want to wipe them too,
remove rows from `cursorDiskKV` matching the relevant composer ids
(and remember that `agentKv:*` blobs are content-addressed and shared
across chats, so do not delete them blindly).

`sync-blobs.sh` does a full binary backup before writing. To recover:
quit Cursor, delete the live `state.vscdb`, `state.vscdb-wal` and
`state.vscdb-shm` if present, then `mv <backup> <state.vscdb>`.

## Requirements

- macOS with Cursor 3.9.x or compatible. The schema described here was
  observed in Cursor 3.9.x; earlier or later versions may differ.
- macOS-bundled `python3` (no third-party Python packages required).
- macOS-bundled `sqlite3` CLI.

## License

MIT. See `LICENSE`.
