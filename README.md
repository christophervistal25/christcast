```
        __         _                      __
  _____/ /_  _____(_)_____________ ______/ /_
 / ___/ __ \/ ___/ / ___/ ___/ __ `/ ___/ __/
/ /__/ / / / /  / (__  ) /__/ /_/ (__  ) /_
\___/_/ /_/_/  /_/____/\___/\__,_/____/\__/
```

# chriscast

A Raycast-style file launcher for Linux. Zig core + daemon + GTK3 overlay, sub-2ms search against 550K+ files once the daemon is warm.

![chriscast overlay screenshot](docs/screenshot.png)

[![Zig](https://img.shields.io/badge/zig-0.13-f7a41d?logo=zig)](https://ziglang.org)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-Linux%20(core%3A%20%2Bwindows)-orange.svg)](#)

---

## Status

This is a full rewrite of chriscast from Go to [Zig](https://ziglang.org), done in four stages — core library, daemon, GTK overlay + hotkey, packaging — each independently tested against the running app, not just unit tests. The Zig implementation (`zig/`) is what's actively developed; the original Go implementation (`internal/`, `cmd/`) remains in the repo for reference and hasn't been removed.

Design decisions and what changed vs. the Go original are written up in [`docs/superpowers/specs/`](docs/superpowers/specs/) as they were made, including the two intentional behavioral divergences (no full Unicode NFC normalization, an uncompressed rune trie rather than the README's earlier "compressed Patricia trie" claim — that claim never actually matched the shipped Go code either) and every real bug caught along the way, with root cause and fix.

## Features

- Instant fuzzy file search with fzf-style scoring, smart-case matching, recency boost, and extension-aware ranking.
- Live filesystem updates via inotify — no manual reindexing during normal use.
- Path-prefix browse mode: type `/var/www/html` to walk a directory directly.
- XDG `.desktop` application search, mixed into file results with real app icons.
- File-type icons via GIO content-type detection (the same mechanism GTK/Nautilus use) — a PDF gets the real PDF-viewer icon, a `.zip` gets the real archive-manager icon.
- GTK3 overlay window with global hotkey (default `Ctrl+Space`) and a settings dialog (hotkey/scopes/excludes/scan flags) behind the gear icon.
- "Open with…" picker (`Ctrl+E`): search installed apps and launch the selected file/directory with whichever one you pick, instead of the default handler.
- IPC query support: `chriscast-core query <text>` can ask a running daemon to search without opening the overlay — a capability the Go original never had.
- TOML configuration with scopes, excludes, symlink and hidden-file controls.
- `chriscast-core` (the headless CLI/daemon) cross-compiles for Windows with zero extra toolchain — see [Platform support](#platform-support).

## Architecture

```
+----------------------------------------------------------------+
|                       chriscast (GTK binary)                   |
|  overlay window  <-- g_idle_add --  X11 hotkey listener        |
+----------------------------------------------------------------+
             |                                  |
             v                                  v
+----------------------+          +----------------------------+
|   inotify watcher     |  <-->    |      Unix-socket IPC       |
|  (live index updates) |          |  (chriscast-core query)    |
+----------------------+          +----------------------------+
             |                                  |
             v                                  v
+------------------------------------------------------------+
|                            Core                             |
|  Store + Trie + Trigram index  ->  fzf scoring, recency,    |
|  extension bias                                              |
+------------------------------------------------------------+
             |
             v
+------------------------------------------------------------+
|         On-disk index (~/.local/share/chriscast/index.zbin) |
+------------------------------------------------------------+
```

`chriscast-core` is the headless half of this (index/search/bench/daemon/query, no GTK/X11) and builds independently — see [Requirements](#requirements).

## Requirements

**Always:**
- Linux x86_64/aarch64 (core library also cross-compiles for Windows — see [Platform support](#platform-support)).
- [Zig 0.13](https://ziglang.org/download/).

**Only for the GTK overlay (`-Dui=true`):**
- GTK3 development libraries, X11 development libraries, `pkg-config`.

Install on Debian/Ubuntu:

```bash
sudo apt install pkg-config libgtk-3-dev libglib2.0-dev libcairo2-dev libpango1.0-dev libx11-dev libxext-dev
```

On Fedora:

```bash
sudo dnf install pkgconf-pkg-config gtk3-devel libX11-devel
```

## Install

### From source

```bash
git clone https://github.com/christophervistal25/christcast
cd christcast/zig
zig build                 # chriscast-core only (no GTK/X11 deps needed)
zig build -Dui=true       # + chriscast (GTK overlay + hotkey + daemon)
```

Binaries land in `zig/zig-out/bin/`.

```bash
zig build -Dui=true install-user
```

copies both binaries to `~/.local/bin`, plus the desktop entry, icon, and systemd user unit to their standard XDG locations. It deliberately does **not** enable/start the systemd service — that's a separate step:

```bash
systemctl --user daemon-reload
systemctl --user enable --now chriscast.service
```

## Quick start

```bash
chriscast-core index     # build the initial index
chriscast daemon         # watcher + hotkey listener + overlay, all in one process
# Press Ctrl+Space anywhere to open the overlay.
```

Prefer no GUI at all? `chriscast-core daemon` runs the watcher + IPC server headlessly (no GTK/X11 needed), and `chriscast-core query <text>` talks to it from any terminal.

## Usage

| Command                             | Description                                                                 |
| ------------------------------------ | ----------------------------------------------------------------------------|
| `chriscast-core index`              | Build the index from configured scopes.                                     |
| `chriscast-core search <query>`     | One-shot query against the on-disk index; prints load/search timing.        |
| `chriscast-core bench <query> [n]`  | Load once, time `n` in-memory searches — isolates true per-query latency.   |
| `chriscast-core daemon`             | Headless: watcher + IPC server, no GTK/X11.                                 |
| `chriscast-core query <text>`       | Ask a running daemon to search over IPC; prints results.                    |
| `chriscast ui`                      | One-shot GTK overlay; exits when closed.                                    |
| `chriscast daemon`                  | Watcher + X11 hotkey + IPC server + overlay-on-demand, all in one process.  |

## Configuration

Config lives at `~/.config/chriscast/config.toml`. All fields are optional and fall back to sensible defaults. Editable directly, or via the gear icon in the overlay's search bar (hotkey/scope changes there apply on the next daemon restart, not live).

### Schema

| Field             | Type        | Default            | Description                                          |
| ----------------- | ----------- | ------------------ | ---------------------------------------------------- |
| `[[scopes]]`      | TOML table  | `[{path="$HOME"}]` | Root directories to index. One block per scope.      |
| `excludes`        | `[]string`  | see example        | Directory **basenames** excluded from indexing.      |
| `follow_symlinks` | `bool`      | `false`            | Follow symlinks while walking scopes.                |
| `include_hidden`  | `bool`      | `false`            | Index dotfiles and dot-directories.                  |
| `cross_device`    | `bool`      | `false`            | Cross filesystem boundaries while walking.            |
| `max_results`     | `int`       | `50`               | Maximum results returned per query.                  |
| `hotkey`          | `string`    | `"ctrl+space"`     | Global hotkey for the overlay (X11 keysym syntax).   |

`excludes` is matched against **directory base names**, not glob patterns.

### Example

```toml
excludes = ["node_modules", ".git", ".cache", "target", "vendor", "dist", "build", ".venv", "__pycache__"]
follow_symlinks = false
include_hidden  = false
cross_device    = false
max_results     = 50
hotkey          = "ctrl+space"

[[scopes]]
  path = "/home/me"

[[scopes]]
  path = "/var/www"
```

## Search syntax

- **Smart-case.** Lowercase queries are case-insensitive; any uppercase character makes the whole query case-sensitive.
- **Path-prefix browse.** If the query starts with `/` and matches an existing directory, chriscast lists its children directly — from the index if present, else a live `readdir` fallback so freshly-created paths still show up.
- **Fuzzy matching.** Non-prefix queries use trigram lookup followed by fzf-style scoring: contiguous matches, word boundaries, and camel-case transitions all boost rank.
- **Type tags.** Every result shows a right-aligned kind chip — "Application", "Folder", or the file's extension — matching Raycast's own convention.

## Keyboard shortcuts

| Key            | Action                                                          |
| -------------- | --------------------------------------------------------------- |
| `Ctrl+Space`   | Toggle overlay (global, configurable).                          |
| `Esc`          | Close overlay.                                                  |
| `Up` / `Down`  | Move selection (auto-scrolls the row into view).                |
| `Right`        | If selection is a directory, drill into it (sets path-browse).  |
| `Enter`        | Open the selected file/directory, or launch the selected app.   |
| `Ctrl+Enter`   | Reveal parent directory in the file manager.                    |
| `Ctrl+O`       | Open a terminal in the selected item's directory.                |
| `Ctrl+E`       | Open with… — search installed apps, launch the selection with the one you pick. |
| `Ctrl+C`       | Copy absolute path to clipboard (when no text is selected).     |

## Platform support

`chriscast-core` (index/search/bench) cross-compiles for Windows out of the box:

```bash
cd zig
zig build release   # linux_amd64, linux_arm64, windows_amd64 -> zig-out/release/
```

This produces a real, valid Windows PE32+ executable — confirmed via `file`, not run-tested on actual Windows or Wine (neither was available while building this). `daemon`/`query` print a friendly "not supported on this platform" and exit there rather than failing to compile; the watcher and IPC layers are raw Linux syscalls (inotify, POSIX signals) with no Windows port yet. The GTK overlay and X11 hotkey are Linux-only and always will be without a different UI toolkit entirely.

## systemd autostart

A user unit is provided at `dist/chriscast.service`:

```bash
zig build -Dui=true install-user   # installs dist/chriscast.service to ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now chriscast.service
```

## inotify limit

Watching large home directories quickly exhausts the default inotify watch limit. If you see `too many open files` or missed updates, raise the limit:

```bash
echo 'fs.inotify.max_user_watches=524288' | sudo tee /etc/sysctl.d/40-chriscast.conf
sudo sysctl --system
```

## Wayland

The global hotkey path uses X11 (`XGrabKey`) and will not register on Wayland. Workaround: bind your desktop environment's keyboard shortcut to run `chriscast ui` directly. The watcher, indexer, and overlay itself all work on XWayland.

## Algorithm overview

- **Trie.** A rune-keyed prefix trie holds every basename — uncompressed, not a Patricia trie (an earlier version of this README claimed otherwise; that never matched the shipped code). Prefix walks are O(query length); compression is a candidate follow-up, not yet done.
- **Trigram inverted index.** Each basename is broken into overlapping padded 3-grams; a `gram -> []FileId` map lets search shortlist candidates without scanning every entry, via multiset intersection for multi-gram queries.
- **fzf scoring.** Candidates are scored with a greedy fzf-v1-style matcher: contiguous matches, word-boundary hits, camel-case transitions, and matches near the basename start are rewarded. Score parity with the algorithm's original Go implementation is verified by an automated test comparing exact integer scores on a set of tricky cases.
- **Recency boost.** Recently-modified files float toward the top via a decaying logistic bonus.
- **Extension bias.** Common "useful" extensions (source files, documents) get a small ranking nudge over build artifacts and lockfiles.

## Performance

Measured against a real 551K-entry index (`$HOME` + `/var/www`) on this machine during development, not a synthetic benchmark:

| Metric                                          | Value                    |
| ------------------------------------------------ | ------------------------ |
| Full index build, 551K entries                  | ~17–28s (load-dependent) |
| Broad-query search (thousands of candidates)    | 2.19ms (was 58.8ms before an arena-allocator fix) |
| Narrow-query search                             | ~0.07–1ms                |
| IPC query against a warm daemon                 | ~2ms round-trip           |
| One-shot CLI (cold index load + search)         | ~11–15s                  |

The daemon architecture exists specifically to avoid that last number on every query — it loads the index once and keeps it resident, so `chriscast-core query` and the hotkey overlay both hit the ~2ms path, not the ~15s one.

## Development

Project layout:

```
zig/
  src/core/     # normalize, score, store, trie, trigram, config, scanner,
                # index, search, apps, watcher, ipc, daemon — no GTK/X11 deps
  src/cli/      # chriscast-core entrypoint
  src/ui/       # window, hotkey, launch, settings, css — GTK3/X11, -Dui=true only
  build.zig     # zig build / -Dui=true / test / install-user / release
internal/       # original Go implementation (kept for reference, unmaintained)
cmd/chriscast/  # original Go CLI entrypoint
dist/           # packaging artifacts (systemd unit, desktop entry, icon)
docs/superpowers/specs/  # design specs written before each rewrite stage
```

Run the tests:

```bash
cd zig
zig build test              # core + daemon, no GTK/X11 needed
zig build -Dui=true test    # + GTK overlay, hotkey, settings dialog
```

158 tests as of this rewrite, including score-parity and TOML-compatibility checks run against the live Go binary during development (not part of the automated suite — see the specs for how).

## Roadmap and non-goals

Planned:

- Live hotkey re-registration from the settings dialog (currently applies on next daemon restart).
- Calculator and unit-conversion results.
- Patricia-compressed trie for lower memory use on very large indexes.
- Windows daemon/watcher (ReadDirectoryChangesW) and a native Windows UI, if there's demand — currently out of scope; see [Platform support](#platform-support).

Non-goals (for now):

- Wayland-native global hotkey. Use a DE shortcut bound to `chriscast ui`.
- macOS support.

## Contributing

Pull requests are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) before opening one.

## License

[MIT](LICENSE).
