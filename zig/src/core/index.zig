const std = @import("std");
const store = @import("store.zig");
const trie_mod = @import("trie.zig");
const trigram_mod = @import("trigram.zig");
const normalize = @import("normalize.zig");
const config = @import("config.zig");
const scanner = @import("scanner.zig");
const apps = @import("apps.zig");

/// In-memory search index. Only Store is persisted; trie + trigram are
/// rebuilt on load from Store entries — keeps the on-disk format simple.
pub const Index = struct {
    allocator: std.mem.Allocator,
    mu: std.Thread.RwLock = .{},
    store: store.Store,
    trie: trie_mod.Trie,
    trigram: trigram_mod.Index,

    pub fn init(allocator: std.mem.Allocator) !Index {
        return .{
            .allocator = allocator,
            .store = store.Store.init(allocator),
            .trie = try trie_mod.Trie.init(allocator),
            .trigram = trigram_mod.Index.init(allocator),
        };
    }

    pub fn deinit(self: *Index) void {
        self.store.deinit();
        self.trie.deinit();
        self.trigram.deinit();
    }

    /// Adds or replaces a file by path.
    pub fn upsert(self: *Index, fi: store.FileInfoIn) !void {
        self.mu.lock();
        defer self.mu.unlock();
        try self.upsertLocked(fi);
    }

    fn upsertLocked(self: *Index, fi: store.FileInfoIn) !void {
        if (self.store.idByPath(fi.path)) |old_id| {
            if (self.store.get(old_id)) |old| {
                const key = try normalize.fold(self.allocator, old.base);
                defer self.allocator.free(key);
                try self.trie.delete(key, old_id);
                try self.trigram.delete(key, old_id);
            }
            self.store.tombstone(old_id);
        }
        const id = try self.store.add(fi);
        const key = try normalize.fold(self.allocator, fi.base);
        defer self.allocator.free(key);
        try self.trie.insert(key, id);
        try self.trigram.insert(key, id);
    }

    /// Removes a file by path.
    pub fn remove(self: *Index, path: []const u8) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const id = self.store.idByPath(path) orelse return;
        const fi = self.store.get(id) orelse return;
        const key = try normalize.fold(self.allocator, fi.base);
        defer self.allocator.free(key);
        try self.trie.delete(key, id);
        try self.trigram.delete(key, id);
        self.store.tombstone(id);
    }

    /// Locked accessors for callers outside index.zig (e.g. the daemon,
    /// tests) — reaching into `ix.store` directly from other files races
    /// against upsert()/remove() holding `self.mu`.
    pub fn len(self: *Index) usize {
        self.mu.lockShared();
        defer self.mu.unlockShared();
        return self.store.len();
    }

    pub fn idByPath(self: *Index, path: []const u8) ?store.FileId {
        self.mu.lockShared();
        defer self.mu.unlockShared();
        return self.store.idByPath(path);
    }
};

const BuildCtx = struct {
    ix: *Index,
    err: ?anyerror = null,
    count: usize = 0,
    progress: ?*const fn (n: usize) void,
    // Scoped to the fold-key scratch buffer only, reset after every
    // record. scanner.scan serializes all Visitor calls behind its own
    // mutex (see scanner.zig), so a single non-thread-safe arena here is
    // safe. Building a 500k-entry index means 500k of these small,
    // short-lived allocations — routing them through GeneralPurposeAllocator
    // individually was the dominant cost in early benchmarking; retaining
    // the arena's capacity across resets turns this into near-bump-pointer
    // allocation instead.
    key_arena: std.heap.ArenaAllocator,
};

fn buildVisit(ctx_ptr: *anyopaque, fi: store.FileInfoIn) void {
    const ctx: *BuildCtx = @ptrCast(@alignCast(ctx_ptr));
    if (ctx.err != null) return;
    const id = ctx.ix.store.add(fi) catch |err| {
        ctx.err = err;
        return;
    };
    const key = normalize.fold(ctx.key_arena.allocator(), fi.base) catch |err| {
        ctx.err = err;
        return;
    };
    ctx.ix.trie.insert(key, id) catch |err| {
        ctx.err = err;
        return;
    };
    ctx.ix.trigram.insert(key, id) catch |err| {
        ctx.err = err;
        return;
    };
    _ = ctx.key_arena.reset(.retain_capacity);
    ctx.count += 1;
    if (ctx.progress) |p| {
        if (ctx.count % 5000 == 0) p(ctx.count);
    }
}

/// Builds the index from the configured scopes, then indexes installed
/// XDG applications alongside files (matches Go's `ix.Build`, which
/// upserts `apps.Scan()` results after the file scan).
pub fn build(ix: *Index, cfg: *const config.Config, progress: ?*const fn (n: usize) void) !scanner.Stats {
    var ctx = BuildCtx{ .ix = ix, .progress = progress, .key_arena = std.heap.ArenaAllocator.init(ix.allocator) };
    defer ctx.key_arena.deinit();
    const stats = try scanner.scan(ix.allocator, cfg, .{ .ctx = &ctx, .call = buildVisit });
    if (ctx.err) |err| return err;

    const app_entries = try apps.scan(ix.allocator);
    defer apps.freeAppEntries(ix.allocator, app_entries);
    for (app_entries) |e| {
        try ix.upsert(.{
            .path = e.path,
            .base = e.name,
            .mod_time = e.mod_time,
            .is_app = true,
            .icon = e.icon,
        });
    }

    return stats;
}

pub fn indexPath(allocator: std.mem.Allocator) ![]u8 {
    const dir = try config.dataDir(allocator);
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, "index.zbin" });
}

const magic = "CCZB";
const format_version: u32 = 1;

fn writeString(writer: anytype, s: []const u8) !void {
    try writer.writeInt(u32, @intCast(s.len), .little);
    try writer.writeAll(s);
}

fn readStringAlloc(allocator: std.mem.Allocator, reader: anytype) ![]u8 {
    const len = try reader.readInt(u32, .little);
    const buf = try allocator.alloc(u8, len);
    errdefer allocator.free(buf);
    try reader.readNoEof(buf);
    return buf;
}

/// Persists the index's Store to `path` in the Zig-native binary format
/// (distinct from Go's index.msgpack — never cross-read; see design spec).
/// Writes to `path ++ ".tmp"` then renames, matching Go's atomic-write
/// pattern.
pub fn saveTo(ix: *Index, path: []const u8) !void {
    ix.mu.lockShared();
    defer ix.mu.unlockShared();

    if (std.fs.path.dirname(path)) |dir| try std.fs.cwd().makePath(dir);

    const tmp = try std.mem.concat(ix.allocator, u8, &.{ path, ".tmp" });
    defer ix.allocator.free(tmp);

    const file = try std.fs.cwd().createFile(tmp, .{ .truncate = true });
    errdefer std.fs.cwd().deleteFile(tmp) catch {};
    {
        defer file.close();
        var buffered = std.io.bufferedWriter(file.writer());
        const writer = buffered.writer();

        try writer.writeAll(magic);
        try writer.writeInt(u32, format_version, .little);
        try writer.writeInt(u32, @intCast(ix.store.files.items.len), .little);
        for (ix.store.files.items) |fi| {
            try writer.writeInt(u32, fi.id, .little);
            try writeString(writer, fi.path);
            try writeString(writer, fi.base);
            try writer.writeInt(i64, fi.mod_time, .little);
            try writer.writeInt(i64, fi.size, .little);
            try writer.writeByte(if (fi.is_dir) 1 else 0);
            try writer.writeByte(if (fi.is_app) 1 else 0);
            try writeString(writer, fi.icon);
        }
        try buffered.flush();
    }
    try std.fs.cwd().rename(tmp, path);
}

/// Persists to the default location (config.dataDir()/index.zbin).
pub fn save(ix: *Index) !void {
    const p = try indexPath(ix.allocator);
    defer ix.allocator.free(p);
    try saveTo(ix, p);
}

/// Loads an index previously written by `saveTo`/`save` from `path`,
/// rebuilding the trie and trigram index from the persisted Store records.
pub fn loadFrom(allocator: std.mem.Allocator, path: []const u8) !Index {
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();
    var buffered = std.io.bufferedReader(file.reader());
    const reader = buffered.reader();

    var magic_buf: [4]u8 = undefined;
    try reader.readNoEof(&magic_buf);
    if (!std.mem.eql(u8, &magic_buf, magic)) return error.CorruptedIndex;
    const version = try reader.readInt(u32, .little);
    if (version != format_version) return error.UnsupportedIndexVersion;

    var ix = try Index.init(allocator);
    errdefer ix.deinit();

    // Every field of every record is read into scratch buffers that
    // Store.add() immediately dupes into its own persistent storage — none
    // of them need to survive past a single loop iteration. Routing
    // per-record reads through GeneralPurposeAllocator individually (4
    // alloc+free pairs x ~500k records) was the dominant cost of loading a
    // large index; an arena reset every iteration keeps this to
    // near-bump-pointer allocation while still bounding memory.
    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();

    const count = try reader.readInt(u32, .little);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const scratch = scratch_arena.allocator();
        const id = try reader.readInt(u32, .little);
        const rec_path = try readStringAlloc(scratch, reader);
        const base = try readStringAlloc(scratch, reader);
        const mod_time = try reader.readInt(i64, .little);
        const size = try reader.readInt(i64, .little);
        const is_dir = (try reader.readByte()) != 0;
        const is_app = (try reader.readByte()) != 0;
        const icon = try readStringAlloc(scratch, reader);

        const added_id = try ix.store.add(.{
            .path = rec_path,
            .base = base,
            .mod_time = mod_time,
            .size = size,
            .is_dir = is_dir,
            .is_app = is_app,
            .icon = icon,
        });
        std.debug.assert(added_id == id);

        const key = try normalize.fold(scratch, base);
        try ix.trie.insert(key, added_id);
        try ix.trigram.insert(key, added_id);
        _ = scratch_arena.reset(.retain_capacity);
    }
    return ix;
}

/// Loads from the default location (config.dataDir()/index.zbin).
pub fn load(allocator: std.mem.Allocator) !Index {
    const p = try indexPath(allocator);
    defer allocator.free(p);
    return loadFrom(allocator, p);
}

const t = std.testing;

test "save/load round-trip does not resolve idByPath empty string after a tombstone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(dir);
    const path = try std.fs.path.join(t.allocator, &.{ dir, "index.zbin" });
    defer t.allocator.free(path);

    var ix = try Index.init(t.allocator);
    defer ix.deinit();
    try ix.upsert(.{ .path = "/a/gone.txt", .base = "gone.txt" });
    try ix.remove("/a/gone.txt"); // leaves a tombstoned (empty-path) slot
    try ix.upsert(.{ .path = "/b/kept.txt", .base = "kept.txt" });
    try saveTo(&ix, path);

    var loaded = try loadFrom(t.allocator, path);
    defer loaded.deinit();
    try t.expectEqual(@as(?store.FileId, null), loaded.store.idByPath(""));
    try t.expect(loaded.store.idByPath("/b/kept.txt") != null);
}

test "upsert then remove" {
    var ix = try Index.init(t.allocator);
    defer ix.deinit();
    try ix.upsert(.{ .path = "/a/readme.md", .base = "readme.md" });
    try ix.upsert(.{ .path = "/b/project.go", .base = "project.go" });

    const key = try normalize.fold(t.allocator, "readme.md");
    defer t.allocator.free(key);
    const ids = try ix.trie.prefixIds(key, 100);
    defer t.allocator.free(ids);
    try t.expectEqual(@as(usize, 1), ids.len);

    try ix.remove("/a/readme.md");
    const after = try ix.trie.prefixIds(key, 100);
    defer t.allocator.free(after);
    try t.expectEqual(@as(usize, 0), after.len);
}

test "save and load round-trip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(dir);
    const path = try std.fs.path.join(t.allocator, &.{ dir, "index.zbin" });
    defer t.allocator.free(path);

    var ix = try Index.init(t.allocator);
    defer ix.deinit();
    try ix.upsert(.{ .path = "/a/readme.md", .base = "readme.md", .mod_time = 123, .size = 42 });
    try ix.upsert(.{ .path = "/b/app.desktop", .base = "App", .is_app = true, .icon = "app-icon" });
    try saveTo(&ix, path);

    var loaded = try loadFrom(t.allocator, path);
    defer loaded.deinit();
    try t.expectEqual(@as(usize, 2), loaded.store.len());

    const id = loaded.store.idByPath("/a/readme.md").?;
    const fi = loaded.store.get(id).?;
    try t.expectEqualStrings("readme.md", fi.base);
    try t.expectEqual(@as(i64, 123), fi.mod_time);
    try t.expectEqual(@as(i64, 42), fi.size);

    const key = try normalize.fold(t.allocator, "readme.md");
    defer t.allocator.free(key);
    const ids = try loaded.trie.prefixIds(key, 100);
    defer t.allocator.free(ids);
    try t.expectEqual(@as(usize, 1), ids.len);

    const app_id = loaded.store.idByPath("/b/app.desktop").?;
    const app_fi = loaded.store.get(app_id).?;
    try t.expect(app_fi.is_app);
    try t.expectEqualStrings("app-icon", app_fi.icon);
}
