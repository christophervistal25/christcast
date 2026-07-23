const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const c = @cImport({
    @cInclude("gtk/gtk.h");
    @cInclude("X11/Xlib.h");
});

/// This is the "full" chriscast binary: GTK overlay + X11 hotkey +
/// everything from chriscast-core (watcher, IPC). `daemon` here matches
/// Go's actual daemon architecture — the overlay runs in-process and the
/// hotkey callback shows it directly (via g_idle_add, since GTK isn't
/// thread-safe and the hotkey fires on its own X11 event thread) — unlike
/// chriscast-core's headless `daemon`, which has no UI to show and is
/// queried over IPC instead. This binary also keeps that IPC server
/// running alongside the overlay, so `chriscast-core query` still works
/// against it — a capability the Go original never had.
var g_app: ?*ui.window.App = null;
var g_shutdown = std.atomic.Value(bool).init(false);

fn handleSignal(_: c_int) callconv(.C) void {
    g_shutdown.store(true, .seq_cst);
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

const ShowCtx = struct { app: *ui.window.App, timestamp: u32 };

// Runs on GTK's main-loop thread, scheduled via g_idle_add from the
// hotkey thread — GTK widget calls are not thread-safe, so the hotkey
// callback (running on its own X11 event thread) can't touch the window
// directly, same reason Go's hotkey callback goes through glib.IdleAdd.
fn showOnMainThread(user_data: c.gpointer) callconv(.C) c.gboolean {
    const ctx: *ShowCtx = @ptrCast(@alignCast(user_data.?));
    defer std.heap.page_allocator.destroy(ctx);
    ctx.app.showAt(ctx.timestamp);
    return c.FALSE; // one-shot idle source, matches Go's IdleAdd returning false
}

fn onHotkey(timestamp: u32) void {
    const app = g_app orelse return;
    const ctx = std.heap.page_allocator.create(ShowCtx) catch return;
    ctx.* = .{ .app = app, .timestamp = timestamp };
    _ = c.g_idle_add(showOnMainThread, ctx);
}

fn quitOnMainThread(user_data: c.gpointer) callconv(.C) c.gboolean {
    _ = user_data;
    c.gtk_main_quit();
    return c.FALSE;
}

/// Single thread owning all index saves — periodic every 30s, plus a
/// final save on shutdown before scheduling gtk_main_quit() on the main
/// thread (matches Go's signal handler: save, then glib.IdleAdd(gtkQuit),
/// and mirrors chriscast-core's daemon.zig save loop exactly). Originally
/// split across two threads (a periodic-save thread and a
/// shutdown-watcher thread); merged back into one after review found that
/// split allowed both threads to call core.index.save() concurrently —
/// Index.save() only takes a shared lock, so two concurrent saves could
/// both write to the same "<path>.tmp" file through independent file
/// descriptors and corrupt it before the rename. One thread doing both
/// jobs sequentially removes the race entirely.
const save_interval_s: i64 = 30;

fn saveThread(ix: *core.index.Index) void {
    var last_save = std.time.timestamp();
    while (!g_shutdown.load(.seq_cst)) {
        std.time.sleep(500 * std.time.ns_per_ms);
        const now = std.time.timestamp();
        if (now - last_save >= save_interval_s) {
            core.index.save(ix) catch |err| std.log.warn("daemon: periodic save: {}", .{err});
            last_save = now;
        }
    }
    std.debug.print("shutdown requested, saving index\n", .{});
    core.index.save(ix) catch |err| std.log.warn("daemon: shutdown save: {}", .{err});
    _ = c.g_idle_add(quitOnMainThread, null);
}

fn runDaemon(allocator: std.mem.Allocator) !void {
    var cfg = try core.config.load(allocator);
    defer cfg.deinit();

    var ix = core.index.load(allocator) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("no index found — run `chriscast-core index` first\n", .{});
            return error.NoIndex;
        },
        else => return err,
    };
    defer ix.deinit();

    try installSignalHandlers();

    const app = try ui.window.newApp(allocator, &cfg, &ix);
    app.setDaemon(true);
    g_app = app;

    var watcher = try core.watcher.Watcher.init(allocator, &cfg, &ix);
    defer watcher.deinit();
    _ = try std.Thread.spawn(.{}, core.watcher.Watcher.run, .{&watcher});

    const sock_path = try core.ipc.socketPath(allocator);
    defer allocator.free(sock_path);
    var server = try core.ipc.Server.init(allocator, &ix, @intCast(cfg.max_results), sock_path);
    defer server.deinit();
    _ = try std.Thread.spawn(.{}, core.ipc.Server.run, .{&server});

    var listener = ui.hotkey.Listener.init(cfg.hotkey) catch |err| blk: {
        std.log.warn("hotkey: {} (overlay still launchable via `chriscast ui`)", .{err});
        break :blk null;
    };
    if (listener) |*l| {
        _ = try std.Thread.spawn(.{}, ui.hotkey.Listener.run, .{ l, &onHotkey });
    }

    _ = try std.Thread.spawn(.{}, saveThread, .{&ix});

    std.debug.print("daemon running: {d} entries indexed, hotkey={s}, socket={s}\n", .{ ix.len(), cfg.hotkey, sock_path });
    app.mainLoop(); // blocks until gtk_main_quit() (see quitOnMainThread)

    // Same rationale as chriscast-core's daemon.zig: other threads may
    // still be live here (watcher, IPC, hotkey) since none are joined.
    // Exit directly rather than returning through this function's
    // defers, which would run ix.deinit() etc. unguarded by any lock.
    std.process.exit(0);
}

fn runUI(allocator: std.mem.Allocator) !void {
    var cfg = try core.config.load(allocator);
    defer cfg.deinit();
    var ix = core.index.load(allocator) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("no index found — run `chriscast-core index` first\n", .{});
            std.process.exit(1);
        },
        else => return err,
    };
    defer ix.deinit();
    try ui.window.run(allocator, &cfg, &ix);
}

fn printUsage() void {
    std.debug.print(
        \\chriscast: GTK overlay + daemon (full app, matches the Go original's UX).
        \\
        \\Usage:
        \\  chriscast ui       one-shot: show the overlay, exit when closed
        \\  chriscast daemon   background: watch files, global hotkey, IPC server, overlay on demand
        \\
        \\For index/search/bench/query without the GTK dependency, use chriscast-core.
        \\
    , .{});
}

pub fn main() !void {
    // Must be the first Xlib-touching call in the process, before gtk_init
    // (which opens GDK's own internal Xlib connection) or
    // hotkey.Listener.init (a second, independent XOpenDisplay) — Xlib's
    // threading contract requires XInitThreads() before it's used from
    // more than one thread at all, process-wide, regardless of how many
    // separate Display* handles are involved. The daemon command runs the
    // GTK main loop on this thread while hotkey.Listener.run blocks in
    // XNextEvent on its own thread for the process's lifetime; without
    // this, that's undefined behavior. Go's original used XCB (via
    // xgbutil) for its hotkey listener, which doesn't have this
    // requirement — this only applies because the Zig port uses raw Xlib.
    _ = c.XInitThreads();

    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 2) {
        printUsage();
        std.process.exit(1);
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "ui")) {
        try runUI(allocator);
    } else if (std.mem.eql(u8, cmd, "daemon")) {
        runDaemon(allocator) catch |err| switch (err) {
            error.NoIndex => std.process.exit(1),
            else => return err,
        };
    } else {
        printUsage();
        std.process.exit(1);
    }
}
