# chriscast: Zig Core Library (Sub-project 1 of 4)

## Context

chriscast is being rewritten from Go to Zig in full, for performance and search-result quality. The rewrite is too large for a single spec and is decomposed into four sub-projects, built in order:

1. **Core library** (this spec) — normalize, trie, trigram, store, score, scanner, config, index glue, search
2. **Daemon** — filesystem watcher (fsnotify equivalent), X11 global hotkey, IPC server, wraps core
3. **UI** — GTK3 overlay as an IPC client
4. **Packaging** — `build.zig`-based build/release, replaces Makefile + goreleaser

Each stage is runnable and testable on its own before the next starts.

## Goals for this sub-project

Produce a Zig library, plus a small CLI test harness, that can:

- Build a search index from configured scopes (directory scan + XDG `.desktop` app discovery, once ported alongside — see Non-goals)
- Answer search queries with fuzzy matching, scoring, and ranking that is behaviorally identical to the current Go implementation
- Persist and reload the index from disk in a new Zig-native format

This is a **1:1 port** of existing behavior, not an algorithm redesign. Search-quality improvements are an explicit follow-up spec once parity is proven (per prior decision).

## Non-goals

- No daemon, fsnotify watcher, X11 hotkey, IPC, or GTK UI (sub-projects 2–3).
- No distribution packaging beyond a `build.zig` sufficient to build and test this module (sub-project 4).
- No search-algorithm changes (scoring constants, ranking, bonuses all carry over unchanged).
- No live-update performance tuning beyond matching the Go data structures' behavior.
- No XDG `.desktop` app-parsing port in the first pass — `apps.Scan()` returning `FileInfo` entries with `IsApp`/`Icon` set is a thin, separable piece; land it as a fast-follow inside this same sub-project once the file/dir scanning path is verified, not a blocker for the initial design.

## Data model

- `FileId = u32`. `0` is the invalid/null sentinel, matching Go's `FileID`.
- `FileInfo`: `id: FileId`, `path: []u8`, `base: []u8`, `mod_time: i64`, `size: i64`, `is_dir: bool`, `is_app: bool`, `icon: []u8` (empty = absent). All string fields are owned (duplicated into the allocator) by `Store`.
- `Store`: a slot array (`ArrayList(FileInfo)`) where `id - 1` is the slot index, matching Go's `Add` (`id = len+1`). A `StringHashMap(FileId)` provides path → id lookup. `Tombstone(id)` frees the slot's owned strings, clears `path`/`base`/`icon` to empty, and removes the path from the lookup map — but keeps the slot alive so existing `FileId`s referenced by the trie/trigram indexes remain valid until those references are cleaned up by the caller (mirrors Go's `Upsert`/`Remove` flow exactly).

## Trie

- `Node = struct { children: AutoHashMap(u21, *Node), ids: ArrayList(FileId) }`. Keyed by Unicode codepoint (`u21`), not byte, so multi-byte UTF-8 basenames still get correct per-character trie edges — this matches Go's `map[rune]*node` exactly.
- `Insert`, `Delete`, `PrefixIDs` are direct ports of the Go logic, including `PrefixIDs`' bounded DFS gather with an early-exit `limit`.
- **Known discrepancy, ported deliberately**: the Go package comment says *"Simple rune-keyed trie... Phase 1 — not patricia-compressed yet"*, while the README describes chriscast as using a "Compressed Patricia trie." The actual shipped implementation is the uncompressed rune trie. This spec ports what the code does, not what the README claims. Real Patricia-style compression is a candidate for a future performance spec, consistent with the "port as-is first, improve later" decision.

## Trigram index

- `Index`: `StringHashMap(ArrayList(FileId))` keyed by a 3-codepoint gram (the UTF-8 bytes of exactly three codepoints, matching Go's `string(rs[i:i+3])`).
- `indexGrams` pads both ends with a sentinel codepoint (`U+0000`, matching Go's `sentinel = '\x00'`) so short basenames still produce anchor grams. `queryGrams` does not pad — queries are treated as unanchored substrings.
- `Candidates` ports the same rarest-gram-first intersection-by-counting approach, bounded by `limit`.

## Normalize / fold

- `Fold(s)` becomes: lowercase via an ASCII + Latin-1-supplement fast-path table; codepoints outside that range pass through unchanged (no full Unicode NFC normalization, no full Unicode case-folding table).
- Rationale: Linux filenames are almost always already NFC-normalized at creation time, so the practical divergence from Go's `golang.org/x/text` NFC + full lowercase is expected to be negligible, in exchange for avoiding a vendored Unicode data table dependency.
- Explicit limitation: filenames using non-Latin scripts with case distinctions (e.g. Cyrillic, Greek) will not be case-folded by this implementation, unlike the Go version. Search for those files still works — it just won't be case-insensitive for those specific characters.
- `SmartCaseQuery` ports directly: lowercase lookup key always; original-case score query + `caseSensitive = true` when any input codepoint is uppercase (per the same fast-path table).

## Score

- Direct port of the fzf-v1-style greedy match: same constants (`ScoreMatch`, `ScoreGapStart`, `ScoreGapExtend`, `BonusBoundary`, `BonusNonWord`, `BonusCamel`, `BonusConsecutive`, `BonusFirstCharMultiplier`), same `charClass` enum and `bonusFor` rules, same two-pass `Match` (forward scan to find a covering end index, then backward-tighten the start), same `calc` scoring loop. Operates over decoded `[]u21` codepoint slices in place of Go's `[]rune`.

## Scanner

- Go's model: goroutine-per-directory, bounded by a semaphore sized `NumCPU*2` (min 4), results serialized into the caller's `Visitor` via a mutex, `sync.WaitGroup` for completion.
- Zig equivalent: a fixed-size worker pool (`std.Thread`, sized via `std.Thread.getCpuCount() * 2`, min 4) pulling directories off a thread-safe work queue; the `Visitor` callback is serialized via a `std.Thread.Mutex`, matching Go's `visitMu`.
- Same semantics ported: hidden-file skip (unless `include_hidden`), exclude-set matching by basename, symlink skip for both dirs and files (unless `follow_symlinks`), cross-device boundary check via device number comparison (unless `cross_device`), and directories are emitted as searchable entries in addition to being walked.

## Config

- Hand-rolled parser scoped **only** to the current schema — not a general TOML parser. Covers: top-level scalar `key = value` (bool, int, string), `[[scopes]]` array-of-tables with a `path` string field, and flat string-array values (`excludes`). Documented in-code as schema-scoped, so future config fields require extending the parser deliberately.
- `Default()` mirrors the Go defaults exactly: same seed exclude list (`node_modules`, `.git`, `.cache`, `target`, `vendor`, `dist`, `build`, `.venv`, `__pycache__`, `.gradle`, `.m2`, `Library`, `.npm`, `.yarn`, `.pnpm-store`, `.rustup`, `.cargo`), `follow_symlinks=false`, `include_hidden=false`, `cross_device=false`, `max_results=50`, `hotkey="ctrl+space"` (field carried through even though hotkey handling isn't wired until sub-project 2).
- `ConfigDir`/`DataDir`/`StateDir` resolve via `XDG_CONFIG_HOME`/`XDG_DATA_HOME`/`XDG_STATE_HOME` with `$HOME`-relative fallbacks, matching Go.

## On-disk index format

- New custom binary format — not msgpack-compatible. Layout: magic bytes, `version: u32`, `count: u32`, then `count` length-prefixed records (`id: u32`, `path`, `base`, `mod_time: i64`, `size: i64`, `is_dir: u8`, `is_app: u8`, `icon`), little-endian throughout.
- Written to a new filename, `index.zbin`, distinct from Go's `index.msgpack` — the two are never cross-read. First run of the Zig build simply reindexes from disk (cheap, matches the earlier decision to not preserve binary compatibility).
- `Load` rebuilds the `byPath` map, `Trie`, and `Trigram` index from the persisted records only, exactly mirroring Go's `Load`.

## Testing / parity strategy

- Port the existing Go test tables (`trie_test.go`, `trigram_test.go`, `score_test.go`, `normalize_test.go`, `store_test.go`, `scanner_test.go`, `index_test.go`, `search_test.go`) to `std.testing`, preserving each test's intent and edge cases.
- Golden-value cross-check for `score.Match` specifically, since it's the most algorithmically delicate piece: generate `(text, pattern) -> score` pairs from the running Go binary for a curated set of tricky cases (camelCase boundaries, consecutive-match runs, gap starts/extends, first-character bonus, Unicode-cased input) and assert the Zig port produces identical integer scores.
- `zig build test` is the pass/fail gate for this sub-project.

## Build target

- Zig 0.13.0 (the version currently installed in this environment).
- `build.zig` + `build.zig.zon` exposing the core as an importable module (for sub-projects 2–3 to consume later) plus a small CLI harness binary — `chriscast-core index` (build/save an index from config) and `chriscast-core search <query>` (load index, print ranked results) — so the core is exercisable end-to-end without the daemon or UI.
