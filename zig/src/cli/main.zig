const std = @import("std");
const core = @import("core");

fn printUsage() void {
    std.debug.print(
        \\chriscast-core: exercises the core library end-to-end without the daemon or UI.
        \\
        \\Usage:
        \\  chriscast-core index          build an index from config and save it
        \\  chriscast-core search <query> load the saved index and print ranked results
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
    var ix = core.index.load(allocator) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("no index found — run `chriscast-core index` first\n", .{});
            std.process.exit(1);
        },
        else => return err,
    };
    defer ix.deinit();

    const results = try core.search.search(allocator, &ix, query, 20);
    defer core.search.freeResults(allocator, results);

    for (results) |r| {
        std.debug.print("{d}\t{s}\n", .{ r.score, r.file.path });
    }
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
    } else {
        printUsage();
        std.process.exit(1);
    }
}
