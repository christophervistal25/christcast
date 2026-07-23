//! Public API surface of the chriscast-core library.
pub const codepoints = @import("codepoints.zig");
pub const apps = @import("apps.zig");
pub const normalize = @import("normalize.zig");
pub const score = @import("score.zig");
pub const store = @import("store.zig");
pub const trie = @import("trie.zig");
pub const trigram = @import("trigram.zig");
pub const config = @import("config.zig");
pub const scanner = @import("scanner.zig");
pub const index = @import("index.zig");
pub const search = @import("search.zig");
pub const watcher = @import("watcher.zig");
pub const ipc = @import("ipc.zig");
pub const daemon = @import("daemon.zig");
