# chriscast: Zig Daemon (Sub-project 2 of 4, scoped)

## Context

Continues the Go→Zig rewrite from `2026-07-23-chriscast-zig-core-design.md` (sub-project 1, core library — committed, tested against a real 551k-entry index). This sub-project was originally scoped as "watcher + X11 hotkey + IPC server." It's narrowed here: **no X11 hotkey yet** — there's no overlay UI (sub-project 3) for a hotkey to trigger, so wiring it now would have nothing to do. The goal instead is a standalone, testable daemon: a long-running process that keeps the index resident and fresh, queryable over IPC, proven with a small CLI client — before the GTK UI is built on top of it.

**Not a 1:1 port.** Go's daemon has no IPC at all — its `daemon` mode runs the GTK UI in-process, and the X11 hotkey callback directly calls `app.ShowAt()` on that same process's GTK main loop. There is no existing Go behavior for "query a running daemon from a separate process" to port; this is new surface, designed fresh, kept deliberately simple.

## Goals

- A `chriscast-core daemon` process that loads an existing index once, keeps it resident in memory, watches the filesystem for live changes, and serves search queries over IPC.
- A `chriscast-core query <text>` CLI client that talks to the running daemon and prints results — this is what proves "I can search it" without a GUI.

## Non-goals

- X11 global hotkey (deferred to when sub-project 3's overlay exists to trigger).
- GTK overlay UI (sub-project 3).
- Structured/extensible IPC protocol (JSON, icons, is_dir/is_app flags) — deferred until the UI actually needs richer data than `score\tpath`.
- Building the index from scratch on daemon startup — matches Go, which requires `chriscast index` to have been run first and fails clearly otherwise.
- XDG `.desktop` app indexing (still deferred from sub-project 1's non-goals).

## Watcher (`watcher.zig`)

Direct inotify syscalls via `std.os.linux` — no external library needed (Zig has raw inotify access; Go needed `fsnotify` as a cross-platform abstraction this project doesn't need, being Linux-only already per its scanner's `syscall.Stat` usage).

- inotify has no recursive-watch mode, so every directory gets its own explicit watch, same as Go's `watcher.go`: a `StringHashMap(void)` of currently-watched directory paths (mirrors Go's `watching map[string]struct{}`), guarded by a mutex since watch add/remove can be triggered from event-handling itself (new subdirectory created → recurse and add watches for it, same as Go's `onCreate`).
- Startup: recursively walk each configured scope, adding a watch per directory, skipping hidden (unless `include_hidden`) and excluded names — mirrors Go's `addRecursive`.
- Event handling, mapped from Go's fsnotify ops to native inotify masks:
  - `IN_CREATE`, `IN_MOVED_TO` → treat as create: `lstat` the path; if it's a directory, `Upsert` it as a dir entry, register a new watch, and recursively scan+upsert its existing contents (new subtree); if a file, `Upsert` it.
  - `IN_CLOSE_WRITE` → treat as write: `lstat` + `Upsert` (file only; matches Go's `onWrite`, which no-ops for directories).
  - `IN_DELETE`, `IN_MOVED_FROM` → treat as remove: `Index.remove(path)` + drop the watch if one exists for that path (matches Go's `onRemove`, which doesn't distinguish delete from rename-away).
  - Same hidden/excluded-name filtering as scanning applies to every event before dispatch.
- Runs on its own thread inside the daemon; a blocking read on the inotify fd, same threading shape as Go's `go w.Run()`.

## IPC (`ipc.zig`)

Unix domain socket at `dataDir()/daemon.sock`. Protocol is intentionally minimal for this stage:

- Client connects, writes the query as a single line (`<text>\n`), then shuts down its write side (or the server just reads until `\n`).
- Server runs the query through `search.search()` at `cfg.max_results`, writes one line per result — `{d}\t{s}\n` (score, path) — identical to the existing CLI's `search` output — then closes the connection.
- One connection per query (not a persistent session). Simple to implement, simple to test with `socat`/`nc` by hand, and easy for the future GTK client to adopt without protocol negotiation.
- Socket file is removed and recreated on daemon startup (stale socket from a previous unclean shutdown would otherwise make `bind` fail).

## Daemon orchestration (`daemon.zig`)

- Startup: `config.load()`, then `index.load()` — if the index file doesn't exist, fail with a clear message telling the user to run `chriscast-core index` first (matches Go's `runUI`/daemon path, which does the same).
- Starts the watcher on a dedicated thread.
- Starts a 30-second periodic-save timer thread (matches Go's `periodicSave`).
- Runs the IPC accept loop (one thread per connection, or a small fixed pool — connections are short-lived one-shot query/response, so a thread-per-connection is simple and sufficient at expected load).
- Signal handling: `SIGINT`/`SIGTERM` trigger a graceful shutdown — save the index, close the socket, exit (matches Go's signal handler doing a final save before quitting).

## CLI (`main.zig`)

- `chriscast-core daemon` — runs the daemon in the foreground (logs to stdout/stderr; no separate detach/fork step at this stage — the user runs it in a terminal or backgrounds it themselves, matching how it'll be tested here).
- `chriscast-core query <text>` — connects to the daemon's socket, sends the query, prints the returned lines. Fails with a clear message if the socket doesn't exist or the connection is refused (daemon not running).
- Existing `index` / `search` / `bench` subcommands are unchanged — they remain pure offline operations that don't require a daemon.

## Testing / verification strategy

- `watcher.zig`: unit tests using a temp directory — create/write/delete/rename files and directories, assert the index reflects the changes after processing pending inotify events (poll with a short timeout rather than a fixed sleep, to keep tests fast and non-flaky).
- `ipc.zig`: unit test spinning up the server on a temp socket path against a small in-memory index, connecting a real client, asserting the response matches a direct `search.search()` call.
- `daemon.zig`: covered primarily through manual end-to-end testing (start daemon against the existing real index, run `chriscast-core query <text>` from another terminal, verify results and verify a filesystem change shows up in a subsequent query) rather than automated tests, since it wires together threads/signals/sockets — consistent with how the original Go daemon has no automated tests either (`internal/daemon` has no `_test.go`).
- `zig build test` remains the automated gate for watcher/ipc; the daemon itself gets a documented manual smoke-test procedure.
