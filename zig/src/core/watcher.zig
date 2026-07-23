const std = @import("std");
const linux = std.os.linux;
const config = @import("config.zig");
const index_mod = @import("index.zig");
const store = @import("store.zig");

// Direct inotify syscalls — no fsnotify-equivalent library needed; the
// project is already Linux-only (see scanner.zig's syscall.Stat usage in
// the Go original). inotify has no recursive-watch mode, so every
// directory gets its own explicit watch, same as Go's watcher.go.
const watch_mask: u32 = linux.IN.CREATE | linux.IN.CLOSE_WRITE | linux.IN.DELETE |
    linux.IN.MOVED_FROM | linux.IN.MOVED_TO | linux.IN.DELETE_SELF;

pub const Watcher = struct {
    allocator: std.mem.Allocator,
    cfg: *const config.Config,
    ix: *index_mod.Index,
    excludes: std.StringHashMap(void),
    inotify_fd: std.posix.fd_t,
    mu: std.Thread.Mutex = .{},
    path_to_wd: std.StringHashMap(i32),
    wd_to_path: std.AutoHashMap(i32, []const u8),
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),

    pub fn init(allocator: std.mem.Allocator, cfg: *const config.Config, ix: *index_mod.Index) !Watcher {
        var excludes = std.StringHashMap(void).init(allocator);
        errdefer excludes.deinit();
        for (cfg.excludes.items) |e| try excludes.put(e, {});

        const fd = try std.posix.inotify_init1(linux.IN.CLOEXEC);
        return .{
            .allocator = allocator,
            .cfg = cfg,
            .ix = ix,
            .excludes = excludes,
            .inotify_fd = fd,
            .path_to_wd = std.StringHashMap(i32).init(allocator),
            .wd_to_path = std.AutoHashMap(i32, []const u8).init(allocator),
        };
    }

    pub fn deinit(self: *Watcher) void {
        std.posix.close(self.inotify_fd);
        var it = self.path_to_wd.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.path_to_wd.deinit();
        self.wd_to_path.deinit();
        self.excludes.deinit();
    }

    /// Signals `run` to stop after its current blocking read returns.
    /// Callers that need prompt shutdown should also close/interrupt the
    /// fd from outside; for this daemon's use (process exit on
    /// SIGINT/SIGTERM), the process exiting is what actually stops it.
    pub fn stop(self: *Watcher) void {
        self.running.store(false, .monotonic);
    }

    fn isSkipped(self: *Watcher, name: []const u8) bool {
        if (!self.cfg.include_hidden and name.len > 0 and name[0] == '.') return true;
        if (self.excludes.contains(name)) return true;
        return false;
    }

    fn addWatch(self: *Watcher, dir_path: []const u8) !void {
        self.mu.lock();
        const already = self.path_to_wd.contains(dir_path);
        self.mu.unlock();
        if (already) return;

        const wd = std.posix.inotify_add_watch(self.inotify_fd, dir_path, watch_mask) catch |err| {
            std.log.warn("watcher: add watch {s}: {}", .{ dir_path, err });
            return;
        };
        const owned = try self.allocator.dupe(u8, dir_path);
        self.mu.lock();
        defer self.mu.unlock();
        try self.path_to_wd.put(owned, wd);
        try self.wd_to_path.put(wd, owned);
    }

    fn removeWatch(self: *Watcher, dir_path: []const u8) void {
        self.mu.lock();
        defer self.mu.unlock();
        const kv = self.path_to_wd.fetchRemove(dir_path) orelse return;
        _ = self.wd_to_path.remove(kv.value);
        self.allocator.free(kv.key);
    }

    fn removeWatchByWd(self: *Watcher, wd: i32) void {
        self.mu.lock();
        const path = self.wd_to_path.get(wd);
        self.mu.unlock();
        if (path) |p| self.removeWatch(p);
    }

    /// Registers watches for `root` and every descendant directory,
    /// without touching the index — used once at startup per configured
    /// scope, since `index.load()`/`index.build()` already populated the
    /// index before the watcher starts (matches Go's `addRecursive`,
    /// which likewise only registers watches at startup).
    fn addWatchesRecursive(self: *Watcher, root: []const u8) !void {
        try self.addWatch(root);
        var dir = std.fs.openDirAbsolute(root, .{ .iterate = true }) catch return;
        defer dir.close();
        var it = dir.iterate();
        while (try it.next()) |entry| {
            if (entry.kind != .directory) continue;
            if (self.isSkipped(entry.name)) continue;
            const full = try std.fs.path.join(self.allocator, &.{ root, entry.name });
            defer self.allocator.free(full);
            try self.addWatchesRecursive(full);
        }
    }

    /// Registers a watch for `path` AND indexes it plus its full subtree
    /// (path itself as a dir entry, then every descendant dir/file) —
    /// used when a brand-new directory appears (IN_CREATE/IN_MOVED_TO),
    /// matching Go's onCreate, which upserts the new dir itself then
    /// walks and upserts its existing contents.
    fn indexAndWatchSubtree(self: *Watcher, path: []const u8) !void {
        const st = std.posix.fstatat(std.posix.AT.FDCWD, path, std.posix.AT.SYMLINK_NOFOLLOW) catch return;
        try self.ix.upsert(.{
            .path = path,
            .base = std.fs.path.basename(path),
            .mod_time = @intCast(st.mtim.tv_sec),
            .size = 0,
            .is_dir = true,
        });
        try self.addWatch(path);

        var dir = std.fs.openDirAbsolute(path, .{ .iterate = true }) catch return;
        defer dir.close();
        var it = dir.iterate();
        while (try it.next()) |entry| {
            if (self.isSkipped(entry.name)) continue;
            const full = try std.fs.path.join(self.allocator, &.{ path, entry.name });
            defer self.allocator.free(full);
            if (entry.kind == .directory) {
                try self.indexAndWatchSubtree(full);
                continue;
            }
            const fst = std.posix.fstatat(dir.fd, entry.name, std.posix.AT.SYMLINK_NOFOLLOW) catch continue;
            try self.ix.upsert(.{
                .path = full,
                .base = entry.name,
                .mod_time = @intCast(fst.mtim.tv_sec),
                .size = fst.size,
                .is_dir = false,
            });
        }
    }

    fn onCreate(self: *Watcher, path: []const u8) void {
        const st = std.posix.fstatat(std.posix.AT.FDCWD, path, std.posix.AT.SYMLINK_NOFOLLOW) catch return;
        if (linux.S.ISDIR(st.mode)) {
            self.indexAndWatchSubtree(path) catch |err| std.log.warn("watcher: index subtree {s}: {}", .{ path, err });
            return;
        }
        self.ix.upsert(.{
            .path = path,
            .base = std.fs.path.basename(path),
            .mod_time = @intCast(st.mtim.tv_sec),
            .size = st.size,
            .is_dir = false,
        }) catch |err| std.log.warn("watcher: upsert {s}: {}", .{ path, err });
    }

    fn onWrite(self: *Watcher, path: []const u8) void {
        const st = std.posix.fstatat(std.posix.AT.FDCWD, path, std.posix.AT.SYMLINK_NOFOLLOW) catch return;
        if (linux.S.ISDIR(st.mode)) return; // matches Go's onWrite: no-op for directories
        self.ix.upsert(.{
            .path = path,
            .base = std.fs.path.basename(path),
            .mod_time = @intCast(st.mtim.tv_sec),
            .size = st.size,
            .is_dir = false,
        }) catch |err| std.log.warn("watcher: upsert {s}: {}", .{ path, err });
    }

    fn onRemove(self: *Watcher, path: []const u8) void {
        self.ix.remove(path) catch |err| std.log.warn("watcher: remove {s}: {}", .{ path, err });
        self.removeWatch(path);
    }

    fn handleEvent(self: *Watcher, ev: *const linux.inotify_event) void {
        if (ev.mask & (linux.IN.DELETE_SELF | linux.IN.IGNORED) != 0) {
            self.removeWatchByWd(ev.wd);
            return;
        }

        self.mu.lock();
        const dir_path = self.wd_to_path.get(ev.wd);
        self.mu.unlock();
        const dir_path_v = dir_path orelse return;

        const name = ev.getName() orelse return;
        if (self.isSkipped(name)) return;

        const full = std.fs.path.join(self.allocator, &.{ dir_path_v, name }) catch return;
        defer self.allocator.free(full);

        if (ev.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) != 0) {
            self.onCreate(full);
        } else if (ev.mask & linux.IN.CLOSE_WRITE != 0) {
            self.onWrite(full);
        } else if (ev.mask & (linux.IN.DELETE | linux.IN.MOVED_FROM) != 0) {
            self.onRemove(full);
        }
    }

    /// Registers watches for all configured scopes, then blocks reading
    /// inotify events until `stop()` is called (checked between reads —
    /// a pending blocking `read` only returns once an event arrives; the
    /// daemon's use of this relies on process exit, not mid-read
    /// interruption, to actually halt promptly on shutdown).
    pub fn run(self: *Watcher) !void {
        for (self.cfg.scopes.items) |s| {
            self.addWatchesRecursive(s.path) catch |err| {
                std.log.warn("watcher: add scope {s}: {}", .{ s.path, err });
            };
        }

        var buf: [8192]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (self.running.load(.monotonic)) {
            const n = std.posix.read(self.inotify_fd, &buf) catch |err| {
                std.log.warn("watcher: read: {}", .{err});
                continue;
            };
            if (n == 0) continue;
            var offset: usize = 0;
            while (offset < n) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[offset]));
                self.handleEvent(ev);
                offset += @sizeOf(linux.inotify_event) + ev.len;
            }
        }
    }
};

const t = std.testing;

fn waitForIndexed(ix: *index_mod.Index, path: []const u8, timeout_ms: u64) bool {
    var waited_ms: u64 = 0;
    while (waited_ms < timeout_ms) {
        if (ix.idByPath(path) != null) return true;
        std.time.sleep(5 * std.time.ns_per_ms);
        waited_ms += 5;
    }
    return ix.idByPath(path) != null;
}

fn waitForRemoved(ix: *index_mod.Index, path: []const u8, timeout_ms: u64) bool {
    var waited_ms: u64 = 0;
    while (waited_ms < timeout_ms) {
        if (ix.idByPath(path) == null) return true;
        std.time.sleep(5 * std.time.ns_per_ms);
        waited_ms += 5;
    }
    return ix.idByPath(path) == null;
}

test "watcher indexes created, written, and removed files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);

    var cfg = config.Config.init(t.allocator);
    defer cfg.deinit();
    try cfg.addScope(root);

    var ix = try index_mod.Index.init(t.allocator);
    defer ix.deinit();

    var w = try Watcher.init(t.allocator, &cfg, &ix);
    defer w.deinit();

    const thread = try std.Thread.spawn(.{}, Watcher.run, .{&w});

    // give the watcher a moment to register the scope watch
    std.time.sleep(50 * std.time.ns_per_ms);

    const file_path = try std.fs.path.join(t.allocator, &.{ root, "new.txt" });
    defer t.allocator.free(file_path);
    try tmp.dir.writeFile(.{ .sub_path = "new.txt", .data = "hello" });

    try t.expect(waitForIndexed(&ix, file_path, 2000));

    try tmp.dir.deleteFile("new.txt");
    try t.expect(waitForRemoved(&ix, file_path, 2000));

    w.stop();
    // unblock the pending read by writing one more event the loop will
    // observe `running == false` after processing.
    try tmp.dir.writeFile(.{ .sub_path = "unblock.txt", .data = "x" });
    thread.join();
}

test "watcher indexes new subdirectory and its contents" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);

    var cfg = config.Config.init(t.allocator);
    defer cfg.deinit();
    try cfg.addScope(root);

    var ix = try index_mod.Index.init(t.allocator);
    defer ix.deinit();

    var w = try Watcher.init(t.allocator, &cfg, &ix);
    defer w.deinit();

    const thread = try std.Thread.spawn(.{}, Watcher.run, .{&w});
    std.time.sleep(50 * std.time.ns_per_ms);

    try tmp.dir.makeDir("sub");
    try tmp.dir.writeFile(.{ .sub_path = "sub/inner.txt", .data = "x" });

    const sub_path = try std.fs.path.join(t.allocator, &.{ root, "sub" });
    defer t.allocator.free(sub_path);
    const inner_path = try std.fs.path.join(t.allocator, &.{ root, "sub", "inner.txt" });
    defer t.allocator.free(inner_path);

    try t.expect(waitForIndexed(&ix, sub_path, 2000));
    try t.expect(waitForIndexed(&ix, inner_path, 2000));

    w.stop();
    try tmp.dir.writeFile(.{ .sub_path = "unblock.txt", .data = "x" });
    thread.join();
}
