const std = @import("std");
const builtin = @import("builtin");
const store = @import("store.zig");
const index_mod = @import("index.zig");
const normalize = @import("normalize.zig");
const score_mod = @import("score.zig");

/// Same rationale/limitation as scanner.zig's lstatEntry: no direct
/// fstatat(dirfd, name, AT_SYMLINK_NOFOLLOW) equivalent on Windows, so it
/// falls back to statFile (follows symlinks) there.
fn lstatEntry(dir: std.fs.Dir, name: []const u8) ?struct { mod_time: i64, size: i64 } {
    if (builtin.os.tag == .windows) {
        const st = dir.statFile(name) catch return null;
        return .{
            .mod_time = @intCast(@divTrunc(st.mtime, std.time.ns_per_s)),
            .size = @intCast(st.size),
        };
    }
    const st = std.posix.fstatat(dir.fd, name, std.posix.AT.SYMLINK_NOFOLLOW) catch return null;
    return .{ .mod_time = @intCast(st.mtim.tv_sec), .size = st.size };
}

/// Search results own their FileInfo (duped path/base/icon) rather than
/// pointing into the index's Store. Unlike Go, a Zig index has no GC — a
/// concurrent Upsert/Remove could otherwise invalidate a borrowed pointer
/// out from under the caller the instant the shared lock is released.
/// Owned copies make `search()`'s result lifetime independent of the
/// index's, at the cost of a small per-result string dupe. Free with
/// `freeResults`.
pub const Result = struct {
    file: store.FileInfo,
    score: i64,
};

pub fn freeResults(allocator: std.mem.Allocator, results: []Result) void {
    for (results) |r| {
        if (r.file.path.len > 0) allocator.free(r.file.path);
        if (r.file.base.len > 0) allocator.free(r.file.base);
        if (r.file.icon.len > 0) allocator.free(r.file.icon);
    }
    allocator.free(results);
}

fn dupeFileInfo(allocator: std.mem.Allocator, fi: *const store.FileInfo) !store.FileInfo {
    return .{
        .id = fi.id,
        .path = try allocator.dupe(u8, fi.path),
        .base = try allocator.dupe(u8, fi.base),
        .mod_time = fi.mod_time,
        .size = fi.size,
        .is_dir = fi.is_dir,
        .is_app = fi.is_app,
        .icon = if (fi.icon.len > 0) try allocator.dupe(u8, fi.icon) else &.{},
    };
}

const candidate_limit: usize = 5000;
const prefix_cap: usize = 2000;

const DemoteEntry = struct { ext: []const u8, bias: i64 };
const demote_ext = [_]DemoteEntry{
    .{ .ext = ".log", .bias = -20 },
    .{ .ext = ".tmp", .bias = -20 },
    .{ .ext = ".bak", .bias = -10 },
    .{ .ext = ".swp", .bias = -30 },
    .{ .ext = ".pyc", .bias = -15 },
};
const boost_ext = [_]DemoteEntry{
    .{ .ext = ".md", .bias = 4 },
    .{ .ext = ".txt", .bias = 3 },
    .{ .ext = ".go", .bias = 4 },
    .{ .ext = ".ts", .bias = 3 },
    .{ .ext = ".tsx", .bias = 3 },
    .{ .ext = ".js", .bias = 2 },
    .{ .ext = ".py", .bias = 4 },
    .{ .ext = ".pdf", .bias = 3 },
};

fn stripLeadingSlash(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and s[i] == '/') : (i += 1) {}
    return s[i..];
}

fn extBias(base: []const u8) i64 {
    const i = std.mem.lastIndexOfScalar(u8, base, '.') orelse return 0;
    var buf: [64]u8 = undefined;
    const ext_raw = base[i..];
    if (ext_raw.len > buf.len) return 0;
    const ext = std.ascii.lowerString(buf[0..ext_raw.len], ext_raw);
    for (demote_ext) |e| if (std.mem.eql(u8, e.ext, ext)) return e.bias;
    for (boost_ext) |e| if (std.mem.eql(u8, e.ext, ext)) return e.bias;
    return 0;
}

fn recencyBoost(mod_unix: i64, now_unix: i64) i64 {
    var delta = now_unix - mod_unix;
    if (delta < 0) delta = 0;
    const days = @as(f64, @floatFromInt(delta)) / 86400.0;
    var b = 10.0 - std.math.log2(1.0 + days);
    if (b < 0) return 0;
    if (b > 10) b = 10;
    return @intFromFloat(b);
}

fn scoreFile(allocator: std.mem.Allocator, fi: *const store.FileInfo, query: []const u8, case_sensitive: bool, path_query: bool) !i64 {
    if (path_query) {
        const path = if (case_sensitive) try allocator.dupe(u8, fi.path) else try normalize.fold(allocator, fi.path);
        defer allocator.free(path);
        return score_mod.match(allocator, path, query);
    }
    const base = if (case_sensitive) try allocator.dupe(u8, fi.base) else try normalize.fold(allocator, fi.base);
    defer allocator.free(base);
    return score_mod.match(allocator, base, query);
}

const ScoredResult = struct { id: store.FileId, score: i64 };

fn lessScore(_: void, a: ScoredResult, b: ScoredResult) std.math.Order {
    return std.math.order(a.score, b.score);
}

const ResultHeap = std.PriorityQueue(ScoredResult, void, lessScore);

/// Returns top results for `q` against the basename index. Caller owns
/// the returned slice — free with `freeResults`.
///
/// If `q` contains '/', secondary path-token scoring is also applied.
pub fn search(allocator: std.mem.Allocator, ix: *index_mod.Index, q: []const u8, limit: usize) ![]Result {
    if (q.len == 0) return &.{};
    return searchImpl(allocator, ix, q, limit, false);
}

/// Like `search`, but restricted to installed applications (is_app
/// entries) — powers the "open with…" picker. An empty query lists
/// every installed app (up to `limit`) instead of returning nothing,
/// since the picker should show something the instant it opens, before
/// the user has typed anything to narrow it down.
pub fn searchApps(allocator: std.mem.Allocator, ix: *index_mod.Index, q: []const u8, limit: usize) ![]Result {
    if (q.len == 0) {
        ix.mu.lockShared();
        defer ix.mu.unlockShared();
        var out = std.ArrayList(Result).init(allocator);
        errdefer {
            for (out.items) |r| freeOne(allocator, r);
            out.deinit();
        }
        for (ix.store.files.items) |fi| {
            if (fi.path.len == 0 or !fi.is_app) continue;
            try out.append(.{ .file = try dupeFileInfo(allocator, &fi), .score = 0 });
            if (out.items.len >= limit) break;
        }
        return out.toOwnedSlice();
    }
    return searchImpl(allocator, ix, q, limit, true);
}

fn searchImpl(allocator: std.mem.Allocator, ix: *index_mod.Index, q: []const u8, limit: usize, apps_only: bool) ![]Result {
    ix.mu.lockShared();
    defer ix.mu.unlockShared();

    // Directory-browse mode: query is an absolute path to an existing dir.
    if (!apps_only and q[0] == '/') {
        const dir = std.mem.trimRight(u8, q, "/");
        const dir_path = if (dir.len == 0) "/" else dir;
        if (ix.store.idByPath(dir_path)) |id| {
            if (ix.store.get(id)) |fi| {
                if (fi.is_dir) return listChildren(allocator, ix, dir_path, limit);
            }
        }
        // fallback: not in index, but path exists on disk — readdir live.
        if (dirExists(dir_path)) return liveReaddir(allocator, dir_path, limit);
    }

    // All scratch allocation for the scoring loop below (fold/decode
    // buffers, the candidate set, the result heap) goes through a
    // per-query arena instead of `allocator` directly. A broad query
    // (e.g. "readme" across a tree with thousands of README.md files)
    // scores every candidate, each needing a couple of short-lived
    // decode buffers — routing those through GeneralPurposeAllocator
    // individually costs real per-op bookkeeping that dominates wall
    // time on large candidate sets. An arena turns that into bump
    // allocation, freed in one shot at the end. Only the final `out`
    // slice (below) is allocated from the real `allocator`, since it
    // outlives this call.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const sc = try normalize.smartCaseQuery(scratch, q);
    const path_query = std.mem.indexOfScalar(u8, sc.lookup_key, '/') != null;

    var seen = std.AutoHashMap(store.FileId, void).init(scratch);

    const prefix_ids = try ix.trie.prefixIds(stripLeadingSlash(sc.lookup_key), prefix_cap);
    defer allocator.free(prefix_ids);
    for (prefix_ids) |id| try seen.put(id, {});

    var last = sc.lookup_key;
    if (path_query) {
        if (std.mem.lastIndexOfScalar(u8, sc.lookup_key, '/')) |i| last = sc.lookup_key[i + 1 ..];
    }
    if (last.len >= 1) {
        const trigram_ids = try ix.trigram.candidates(last, candidate_limit);
        defer allocator.free(trigram_ids);
        for (trigram_ids) |id| try seen.put(id, {});
    }

    const now: i64 = std.time.timestamp();
    var heap = ResultHeap.init(scratch, {});

    var it = seen.keyIterator();
    while (it.next()) |id_ptr| {
        const fi = ix.store.get(id_ptr.*) orelse continue;
        if (apps_only and !fi.is_app) continue;
        var s = try scoreFile(scratch, fi, sc.score_query, sc.case_sensitive, path_query);
        if (s <= 0) continue;
        s += recencyBoost(fi.mod_time, now);
        s += extBias(fi.base);
        if (fi.is_dir) s += 2;
        if (fi.is_app) s += 10;
        try heap.add(.{ .id = fi.id, .score = s });
        if (heap.count() > limit) _ = heap.remove();
    }

    const out = try allocator.alloc(Result, heap.count());
    errdefer allocator.free(out);
    var i: usize = out.len;
    while (i > 0) {
        i -= 1;
        const sr = heap.remove();
        const fi = ix.store.get(sr.id).?;
        out[i] = .{ .file = try dupeFileInfo(allocator, fi), .score = sr.score };
    }
    return out;
}

fn dirExists(path: []const u8) bool {
    var d = std.fs.cwd().openDir(path, .{ .iterate = true }) catch return false;
    d.close();
    return true;
}

/// Reads a directory live (no index) — used when the user types a path
/// outside the indexed scope. Returns entries with dirs first.
fn liveReaddir(allocator: std.mem.Allocator, dir: []const u8, limit: usize) ![]Result {
    var d = try std.fs.cwd().openDir(dir, .{ .iterate = true });
    defer d.close();

    var dirs = std.ArrayList(Result).init(allocator);
    defer dirs.deinit();
    var files = std.ArrayList(Result).init(allocator);
    defer files.deinit();
    errdefer {
        for (dirs.items) |r| freeOne(allocator, r);
        for (files.items) |r| freeOne(allocator, r);
    }

    var it = d.iterate();
    while (try it.next()) |entry| {
        const st = lstatEntry(d, entry.name) orelse continue;
        const is_dir = entry.kind == .directory;
        const full = try std.fs.path.join(allocator, &.{ dir, entry.name });
        const fi = store.FileInfo{
            .path = full,
            .base = try allocator.dupe(u8, entry.name),
            .mod_time = st.mod_time,
            .size = if (is_dir) 0 else st.size,
            .is_dir = is_dir,
        };
        const r = Result{ .file = fi, .score = 1 };
        if (is_dir) try dirs.append(r) else try files.append(r);
    }

    var out = std.ArrayList(Result).init(allocator);
    errdefer out.deinit();
    try out.appendSlice(dirs.items);
    try out.appendSlice(files.items);
    if (out.items.len > limit) {
        for (out.items[limit..]) |r| freeOne(allocator, r);
        out.shrinkRetainingCapacity(limit);
    }
    return out.toOwnedSlice();
}

fn freeOne(allocator: std.mem.Allocator, r: Result) void {
    if (r.file.path.len > 0) allocator.free(r.file.path);
    if (r.file.base.len > 0) allocator.free(r.file.base);
    if (r.file.icon.len > 0) allocator.free(r.file.icon);
}

/// Returns direct children of `dir` from the index, dirs first.
fn listChildren(allocator: std.mem.Allocator, ix: *index_mod.Index, dir: []const u8, limit: usize) ![]Result {
    var dirs = std.ArrayList(Result).init(allocator);
    defer dirs.deinit();
    var files = std.ArrayList(Result).init(allocator);
    defer files.deinit();
    errdefer {
        for (dirs.items) |r| freeOne(allocator, r);
        for (files.items) |r| freeOne(allocator, r);
    }

    for (ix.store.files.items) |*fi| {
        if (fi.path.len == 0) continue;
        const parent = std.fs.path.dirname(fi.path) orelse "/";
        if (!std.mem.eql(u8, parent, dir)) continue;
        const r = Result{ .file = try dupeFileInfo(allocator, fi), .score = 1 };
        if (fi.is_dir) try dirs.append(r) else try files.append(r);
    }

    var out = std.ArrayList(Result).init(allocator);
    errdefer out.deinit();
    try out.appendSlice(dirs.items);
    try out.appendSlice(files.items);
    if (out.items.len > limit) {
        for (out.items[limit..]) |r| freeOne(allocator, r);
        out.shrinkRetainingCapacity(limit);
    }
    return out.toOwnedSlice();
}

const t = std.testing;

fn newIxWith(allocator: std.mem.Allocator, files: []const store.FileInfoIn) !index_mod.Index {
    var ix = try index_mod.Index.init(allocator);
    for (files) |fi| try ix.upsert(fi);
    return ix;
}

test "empty query returns empty" {
    var ix = try newIxWith(t.allocator, &.{.{ .path = "/a/b.txt", .base = "b.txt" }});
    defer ix.deinit();
    const got = try search(t.allocator, &ix, "", 10);
    try t.expectEqual(@as(usize, 0), got.len);
}

test "case insensitive match" {
    var ix = try newIxWith(t.allocator, &.{.{ .path = "/x/README.md", .base = "README.md" }});
    defer ix.deinit();
    const got = try search(t.allocator, &ix, "readme", 10);
    defer freeResults(t.allocator, got);
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expectEqualStrings("README.md", got[0].file.base);
}

test "smart case sensitivity" {
    var ix = try newIxWith(t.allocator, &.{
        .{ .path = "/x/README.md", .base = "README.md" },
        .{ .path = "/x/readme.md", .base = "readme.md" },
    });
    defer ix.deinit();
    const got = try search(t.allocator, &ix, "README", 10);
    defer freeResults(t.allocator, got);
    try t.expect(got.len > 0);
    var found_upper = false;
    for (got) |r| {
        if (std.mem.eql(u8, r.file.base, "README.md")) found_upper = true;
    }
    try t.expect(found_upper);
}

test "dir browse indexed" {
    var ix = try newIxWith(t.allocator, &.{
        .{ .path = "/proj", .base = "proj", .is_dir = true },
        .{ .path = "/proj/a.txt", .base = "a.txt" },
        .{ .path = "/proj/b.txt", .base = "b.txt" },
        .{ .path = "/proj/sub", .base = "sub", .is_dir = true },
        .{ .path = "/other", .base = "other", .is_dir = true },
    });
    defer ix.deinit();
    const got = try search(t.allocator, &ix, "/proj", 10);
    defer freeResults(t.allocator, got);
    try t.expectEqual(@as(usize, 3), got.len);
    try t.expect(got[0].file.is_dir);
}

test "app outranks same-named file" {
    var ix = try newIxWith(t.allocator, &.{
        .{ .path = "/home/u/notes/firefox", .base = "firefox" },
        .{ .path = "/usr/share/applications/firefox.desktop", .base = "Firefox", .is_app = true },
        .{ .path = "/tmp/firefox.log", .base = "firefox.log" },
    });
    defer ix.deinit();
    const got = try search(t.allocator, &ix, "firefox", 10);
    defer freeResults(t.allocator, got);
    try t.expect(got.len > 0);
    try t.expect(got[0].file.is_app);
    try t.expectEqualStrings("Firefox", got[0].file.base);
}

test "upsert remove via search" {
    var ix = try index_mod.Index.init(t.allocator);
    defer ix.deinit();
    try ix.upsert(.{ .path = "/a/readme.md", .base = "readme.md" });
    try ix.upsert(.{ .path = "/b/project.go", .base = "project.go" });

    {
        const got = try search(t.allocator, &ix, "readme", 10);
        defer freeResults(t.allocator, got);
        try t.expectEqual(@as(usize, 1), got.len);
        try t.expectEqualStrings("readme.md", got[0].file.base);
    }
    {
        const got = try search(t.allocator, &ix, "proj", 10);
        defer freeResults(t.allocator, got);
        try t.expectEqual(@as(usize, 1), got.len);
        try t.expectEqualStrings("project.go", got[0].file.base);
    }

    try ix.upsert(.{ .path = "/a/readme.md", .base = "README.MD" });
    {
        const got = try search(t.allocator, &ix, "readme", 10);
        defer freeResults(t.allocator, got);
        try t.expectEqual(@as(usize, 1), got.len);
        try t.expectEqualStrings("README.MD", got[0].file.base);
    }

    try ix.remove("/a/readme.md");
    {
        const got = try search(t.allocator, &ix, "readme", 10);
        defer freeResults(t.allocator, got);
        try t.expectEqual(@as(usize, 0), got.len);
    }
}

test "searchApps filters to is_app entries only" {
    var ix = try newIxWith(t.allocator, &.{
        .{ .path = "/home/u/code/project", .base = "project", .is_dir = true },
        .{ .path = "/usr/share/applications/code.desktop", .base = "Visual Studio Code", .is_app = true },
        .{ .path = "/usr/share/applications/code-insiders.desktop", .base = "Visual Studio Code - Insiders", .is_app = true },
    });
    defer ix.deinit();
    const got = try searchApps(t.allocator, &ix, "code", 10);
    defer freeResults(t.allocator, got);
    try t.expectEqual(@as(usize, 2), got.len);
    for (got) |r| try t.expect(r.file.is_app);
}

test "searchApps with empty query lists all apps" {
    var ix = try newIxWith(t.allocator, &.{
        .{ .path = "/home/u/notes.txt", .base = "notes.txt" },
        .{ .path = "/usr/share/applications/a.desktop", .base = "App A", .is_app = true },
        .{ .path = "/usr/share/applications/b.desktop", .base = "App B", .is_app = true },
    });
    defer ix.deinit();
    const got = try searchApps(t.allocator, &ix, "", 10);
    defer freeResults(t.allocator, got);
    try t.expectEqual(@as(usize, 2), got.len);
    for (got) |r| try t.expect(r.file.is_app);
}

test "live readdir fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "alpha.txt", "beta.go", "gamma.md" }) |n| {
        try tmp.dir.writeFile(.{ .sub_path = n, .data = "" });
    }
    try tmp.dir.makeDir("sub");

    const dir = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(dir);

    var ix = try index_mod.Index.init(t.allocator); // empty
    defer ix.deinit();
    const got = try search(t.allocator, &ix, dir, 20);
    defer freeResults(t.allocator, got);
    try t.expectEqual(@as(usize, 4), got.len);
    try t.expect(got[0].file.is_dir);
}
