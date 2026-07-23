const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const store = @import("store.zig");

pub const Stats = struct {
    files: i64 = 0,
    dirs: i64 = 0,
    skipped: i64 = 0,
};

/// Type-erased visitor so Scan doesn't need comptime generics at call
/// sites — mirrors Go's `Visitor func(store.FileInfo)` closure.
pub const Visitor = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, fi: store.FileInfoIn) void,

    fn visit(self: Visitor, fi: store.FileInfoIn) void {
        self.call(self.ctx, fi);
    }
};

const WalkCtx = struct {
    allocator: std.mem.Allocator,
    cfg: *const config.Config,
    excludes: *const std.StringHashMap(void),
    visitor: Visitor,
    visit_mu: std.Thread.Mutex = .{},
    files: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    dirs: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    skipped: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    pool: *std.Thread.Pool,
    wg: *std.Thread.WaitGroup,
    err: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn deviceOf(path: []const u8) ?u64 {
    if (builtin.os.tag == .windows) {
        // No cross-platform device-id in std.fs.File.Stat (it's a POSIX
        // concept the abstraction doesn't expose), and Windows has no
        // direct fstatat equivalent to fall back to raw syscalls for
        // either. Returning null means the cross_device config flag is
        // effectively always "cross" on Windows — a documented,
        // low-impact limitation (this build targets chriscast-core's
        // index/search working on Windows, not full parity — see the
        // design spec).
        return null;
    }
    // Follows symlinks, matching Go's syscall.Stat (not Lstat).
    const st = std.posix.fstatat(std.posix.AT.FDCWD, path, 0) catch return null;
    return @intCast(st.dev);
}

/// Stats `name` within `dir` without following symlinks (matches Go's
/// `os.Lstat`-based `e.Info()`) — used for entries scanner.zig has
/// already classified as plain files/dirs via `entry.kind`, not
/// symlinks themselves. Windows has no direct fstatat(dirfd, name,
/// AT_SYMLINK_NOFOLLOW) equivalent in std, so it falls back to
/// std.fs.Dir.statFile, which *does* follow symlinks — a known,
/// narrow divergence (only observable for a symlink entry when
/// follow_symlinks=true, and Windows symlinks are rare/privileged in
/// the first place).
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

fn walk(wc: *WalkCtx, dir_path: []const u8, root_dev: ?u64) void {
    defer wc.allocator.free(dir_path);
    _ = wc.dirs.fetchAdd(1, .monotonic);

    var dir = std.fs.openDirAbsolute(dir_path, .{ .iterate = true }) catch {
        _ = wc.skipped.fetchAdd(1, .monotonic);
        return;
    };
    defer dir.close();

    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        const name = entry.name;
        if (!wc.cfg.include_hidden and name.len > 0 and name[0] == '.') continue;
        if (wc.excludes.contains(name)) continue;

        const full = std.fs.path.join(wc.allocator, &.{ dir_path, name }) catch continue;

        if (entry.kind == .directory) {
            // Symlinked dirs never reach here — Dir.Iterator reports their
            // kind as .sym_link (lstat-based), not .directory, matching
            // Go's os.DirEntry.IsDir() being false for symlink entries.
            // See design-spec-adjacent scanner note: this is a deliberate
            // 1:1 port of Go's existing (quirky) behavior, not a bug fix.
            if (!wc.cfg.cross_device) {
                if (root_dev) |rd| {
                    if (deviceOf(full)) |dev| {
                        if (dev != rd) {
                            wc.allocator.free(full);
                            continue;
                        }
                    }
                }
            }

            const st = lstatEntry(dir, name) orelse {
                wc.allocator.free(full);
                continue;
            };
            wc.visit_mu.lock();
            wc.visitor.visit(.{
                .path = full,
                .base = name,
                .mod_time = st.mod_time,
                .size = 0,
                .is_dir = true,
            });
            wc.visit_mu.unlock();

            const child_path = wc.allocator.dupe(u8, full) catch {
                wc.allocator.free(full);
                continue;
            };
            wc.allocator.free(full);
            wc.pool.spawnWg(wc.wg, walk, .{ wc, child_path, root_dev });
            continue;
        }

        if (!wc.cfg.follow_symlinks and entry.kind == .sym_link) {
            wc.allocator.free(full);
            continue;
        }

        const st = lstatEntry(dir, name) orelse {
            _ = wc.skipped.fetchAdd(1, .monotonic);
            wc.allocator.free(full);
            continue;
        };
        _ = wc.files.fetchAdd(1, .monotonic);
        wc.visit_mu.lock();
        wc.visitor.visit(.{
            .path = full,
            .base = name,
            .mod_time = st.mod_time,
            .size = st.size,
            .is_dir = false,
        });
        wc.visit_mu.unlock();
        wc.allocator.free(full);
    }
}

/// Walks all configured scopes in parallel using a thread-pool bounded to
/// NumCPU*2 (min 4) workers — mirrors Go's semaphore-bounded
/// goroutine-per-directory pattern. `visitor` is called with the mutex
/// held, so it doesn't need to be thread-safe itself.
pub fn scan(allocator: std.mem.Allocator, cfg: *const config.Config, visitor: Visitor) !Stats {
    var excludes = std.StringHashMap(void).init(allocator);
    defer excludes.deinit();
    for (cfg.excludes.items) |e| try excludes.put(e, {});

    const cpu_count = std.Thread.getCpuCount() catch 1;
    const parallelism: u32 = @intCast(@max(4, cpu_count * 2));

    var pool: std.Thread.Pool = undefined;
    try pool.init(.{ .allocator = allocator, .n_jobs = parallelism });
    defer pool.deinit();

    var wg: std.Thread.WaitGroup = .{};
    var wc = WalkCtx{
        .allocator = allocator,
        .cfg = cfg,
        .excludes = &excludes,
        .visitor = visitor,
        .pool = &pool,
        .wg = &wg,
    };

    for (cfg.scopes.items) |s| {
        const dev = deviceOf(s.path);
        const p = try allocator.dupe(u8, s.path);
        pool.spawnWg(&wg, walk, .{ &wc, p, dev });
    }
    pool.waitAndWork(&wg);

    return .{
        .files = wc.files.load(.monotonic),
        .dirs = wc.dirs.load(.monotonic),
        .skipped = wc.skipped.load(.monotonic),
    };
}

const t = std.testing;

fn collectVisit(ctx_ptr: *anyopaque, fi: store.FileInfoIn) void {
    const ctx: *TestCollector = @ptrCast(@alignCast(ctx_ptr));
    ctx.count += 1;
    if (std.mem.eql(u8, fi.base, ".hidden.txt")) ctx.saw_hidden = true;
    if (std.mem.eql(u8, fi.base, "x") and std.mem.indexOf(u8, fi.path, "node_modules") != null) {
        ctx.saw_node_modules_content = true;
    }
}

const TestCollector = struct {
    count: usize = 0,
    saw_hidden: bool = false,
    saw_node_modules_content: bool = false,
};

fn writeFile(dir: std.fs.Dir, path: []const u8, contents: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.makePath(d);
    try dir.writeFile(.{ .sub_path = path, .data = contents });
}

test "scan basic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.txt", "x");
    try writeFile(tmp.dir, "sub/b.txt", "x");
    try writeFile(tmp.dir, "sub/c/d.txt", "x");
    try writeFile(tmp.dir, "node_modules/x", "x");
    try writeFile(tmp.dir, ".hidden.txt", "x");

    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);

    var cfg = config.Config.init(t.allocator);
    defer cfg.deinit();
    try cfg.addScope(root);
    try cfg.excludes.append(try t.allocator.dupe(u8, "node_modules"));

    var collector = TestCollector{};
    const stats = try scan(t.allocator, &cfg, .{ .ctx = &collector, .call = collectVisit });

    try t.expectEqual(@as(i64, 3), stats.files);
    try t.expect(stats.dirs >= 3);
    try t.expect(!collector.saw_hidden);
    try t.expect(!collector.saw_node_modules_content);
}

test "scan include hidden" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, ".dotfile", "x");
    try writeFile(tmp.dir, "regular", "x");

    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);

    var cfg = config.Config.init(t.allocator);
    defer cfg.deinit();
    try cfg.addScope(root);
    cfg.include_hidden = true;

    var collector = TestCollector{};
    _ = try scan(t.allocator, &cfg, .{ .ctx = &collector, .call = collectVisit });

    try t.expectEqual(@as(usize, 2), collector.count);
}
