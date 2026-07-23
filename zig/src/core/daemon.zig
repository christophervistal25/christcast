const std = @import("std");
const config = @import("config.zig");
const index_mod = @import("index.zig");
const watcher_mod = @import("watcher.zig");
const ipc = @import("ipc.zig");

const save_interval_s: i64 = 30;

// A signal handler can't safely capture daemon state (async-signal-safety:
// no allocation, no locking) — it just flags a shutdown request; the main
// loop below polls the flag and does the actual save+exit outside signal
// context, same effect as Go's `signal.Notify` + goroutine.
var shutdown_requested = std.atomic.Value(bool).init(false);

fn handleSignal(_: i32) callconv(.C) void {
    shutdown_requested.store(true, .seq_cst);
}

fn installSignalHandlers() !void {
    const act = std.posix.Sigaction{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    };
    try std.posix.sigaction(std.posix.SIG.INT, &act, null);
    try std.posix.sigaction(std.posix.SIG.TERM, &act, null);
}

/// Runs the daemon in the foreground until SIGINT/SIGTERM: loads the
/// existing index (fails clearly if none — matches Go, which requires
/// `chriscast index` to have been run first), starts the filesystem
/// watcher and IPC server each on their own thread, periodically saves,
/// and does a final save on shutdown before returning.
pub fn run(allocator: std.mem.Allocator) !void {
    var cfg = try config.load(allocator);
    defer cfg.deinit();

    var ix = index_mod.load(allocator) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("no index found — run `chriscast-core index` first\n", .{});
            return error.NoIndex;
        },
        else => return err,
    };
    defer ix.deinit();

    try installSignalHandlers();

    var w = try watcher_mod.Watcher.init(allocator, &cfg, &ix);
    defer w.deinit();
    _ = try std.Thread.spawn(.{}, watcher_mod.Watcher.run, .{&w});

    const sock_path = try ipc.socketPath(allocator);
    defer allocator.free(sock_path);
    var server = try ipc.Server.init(allocator, &ix, @intCast(cfg.max_results), sock_path);
    defer server.deinit();
    _ = try std.Thread.spawn(.{}, ipc.Server.run, .{&server});

    std.debug.print("daemon running: {d} entries indexed, socket={s}\n", .{ ix.len(), sock_path });

    var last_save = std.time.timestamp();
    while (!shutdown_requested.load(.seq_cst)) {
        std.time.sleep(500 * std.time.ns_per_ms);
        const now = std.time.timestamp();
        if (now - last_save >= save_interval_s) {
            index_mod.save(&ix) catch |err| std.log.warn("daemon: periodic save: {}", .{err});
            last_save = now;
        }
    }

    std.debug.print("shutdown requested, saving index\n", .{});
    index_mod.save(&ix) catch |err| std.log.warn("daemon: shutdown save: {}", .{err});

    // Exit directly rather than returning through this function's defers.
    // The watcher and IPC threads are never joined (by design — see design
    // spec) and may still be live right now, inside ix.upsert()/search()
    // holding ix.mu. Returning normally would run `ix.deinit()` (which
    // takes no lock) while those threads could still be touching the same
    // memory — a real use-after-free window. Exiting the process here
    // skips that teardown entirely, which is what "process exit kills
    // them" was supposed to mean in the first place.
    std.process.exit(0);
}
