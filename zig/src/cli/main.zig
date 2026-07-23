const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");

fn printUsage() void {
    std.debug.print(
        \\chriscast-core: exercises the core library and daemon end-to-end; no GTK overlay/hotkey yet.
        \\
        \\Usage:
        \\  chriscast-core index               build an index from config and save it
        \\  chriscast-core search <query>      load the saved index and print ranked results
        \\  chriscast-core bench <query> [n]   load once, time n in-memory searches (default 1000)
        \\  chriscast-core daemon              run in the foreground: watch files, serve queries over IPC
        \\  chriscast-core query <text>        ask a running daemon to search, print results
        \\
    , .{});
}

fn progress(n: usize) void {
    std.debug.print("indexed {d} entries...\n", .{n});
}

fn runIndex(allocator: std.mem.Allocator) !void {
    var cfg = try core.config.load(allocator);
    defer cfg.deinit();

    var ix = try core.index.Index.init(allocator);
    defer ix.deinit();

    const stats = try core.index.build(&ix, &cfg, progress);
    try core.index.save(&ix);

    const path = try core.index.indexPath(allocator);
    defer allocator.free(path);
    std.debug.print("indexed {d} files, {d} dirs, {d} skipped -> {s}\n", .{
        stats.files,
        stats.dirs,
        stats.skipped,
        path,
    });
}

fn runSearch(allocator: std.mem.Allocator, query: []const u8) !void {
    var load_timer = try std.time.Timer.start();
    var ix = core.index.load(allocator) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("no index found — run `chriscast-core index` first\n", .{});
            std.process.exit(1);
        },
        else => return err,
    };
    defer ix.deinit();
    const load_ns = load_timer.read();

    var search_timer = try std.time.Timer.start();
    const results = try core.search.search(allocator, &ix, query, 20);
    const search_ns = search_timer.read();
    defer core.search.freeResults(allocator, results);

    for (results) |r| {
        std.debug.print("{d}\t{s}\n", .{ r.score, r.file.path });
    }
    std.debug.print("\n[load: {d:.1}ms, search: {d:.3}ms]\n", .{
        @as(f64, @floatFromInt(load_ns)) / std.time.ns_per_ms,
        @as(f64, @floatFromInt(search_ns)) / std.time.ns_per_ms,
    });
}

/// Loads the index once, then times `n` repeated in-memory searches for
/// `query` — isolates real per-query latency from the CLI's one-shot
/// index-load cost (the daemon in sub-project 2 keeps the index resident,
/// so load cost is a one-time startup cost there, not a per-query one).
fn runBench(allocator: std.mem.Allocator, query: []const u8, n: usize) !void {
    var ix = core.index.load(allocator) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("no index found — run `chriscast-core index` first\n", .{});
            std.process.exit(1);
        },
        else => return err,
    };
    defer ix.deinit();

    var total_ns: u64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var timer = try std.time.Timer.start();
        const results = try core.search.search(allocator, &ix, query, 20);
        total_ns += timer.read();
        core.search.freeResults(allocator, results);
    }
    const avg_ms = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(n)) / std.time.ns_per_ms;
    std.debug.print("{d} runs of search({s}) over {d} indexed entries: avg {d:.3}ms/query\n", .{
        n,
        query,
        ix.store.len(),
        avg_ms,
    });
}

// `daemon`/`query` are gated on a comptime-known condition (not just a
// runtime check) so Zig's semantic analysis skips the untaken branch's
// body entirely on non-Linux targets. That matters here specifically:
// core.daemon (raw POSIX Sigaction) and core.watcher (raw Linux inotify
// syscalls) don't compile for Windows at all — this build targets
// chriscast-core's index/search/bench working cross-platform, not the
// daemon, which stays Linux-only for now (see the design spec). Without
// comptime pruning, main() calling into runDaemon()/runQuery() at all —
// regardless of which branch actually runs — would force those files to
// compile-check for every target this binary is built for.
fn runDaemon(allocator: std.mem.Allocator) !void {
    if (comptime builtin.os.tag != .linux) {
        std.debug.print("daemon: not supported on this platform in this build (Linux only for now)\n", .{});
        std.process.exit(1);
    }
    core.daemon.run(allocator) catch |err| switch (err) {
        error.NoIndex => std.process.exit(1),
        else => return err,
    };
}

fn runQuery(allocator: std.mem.Allocator, text: []const u8) !void {
    if (comptime builtin.os.tag != .linux) {
        std.debug.print("query: not supported on this platform in this build (Linux only for now)\n", .{});
        std.process.exit(1);
    }
    const sock_path = try core.ipc.socketPath(allocator);
    defer allocator.free(sock_path);

    const stdout = std.io.getStdOut().writer();
    core.ipc.query(sock_path, text, stdout) catch |err| switch (err) {
        error.ConnectionRefused, error.FileNotFound => {
            std.debug.print("no daemon running (socket: {s}) — run `chriscast-core daemon` first\n", .{sock_path});
            std.process.exit(1);
        },
        else => return err,
    };
}

pub fn main() !void {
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
    if (std.mem.eql(u8, cmd, "index")) {
        try runIndex(allocator);
    } else if (std.mem.eql(u8, cmd, "search")) {
        if (args.len < 3) {
            printUsage();
            std.process.exit(1);
        }
        try runSearch(allocator, args[2]);
    } else if (std.mem.eql(u8, cmd, "bench")) {
        if (args.len < 3) {
            printUsage();
            std.process.exit(1);
        }
        const n: usize = if (args.len >= 4) try std.fmt.parseInt(usize, args[3], 10) else 1000;
        try runBench(allocator, args[2], n);
    } else if (std.mem.eql(u8, cmd, "daemon")) {
        try runDaemon(allocator);
    } else if (std.mem.eql(u8, cmd, "query")) {
        if (args.len < 3) {
            printUsage();
            std.process.exit(1);
        }
        try runQuery(allocator, args[2]);
    } else {
        printUsage();
        std.process.exit(1);
    }
}
