const std = @import("std");
const config = @import("config.zig");
const index_mod = @import("index.zig");
const search_mod = @import("search.zig");

pub fn socketPath(allocator: std.mem.Allocator) ![]u8 {
    const dir = try config.dataDir(allocator);
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, "daemon.sock" });
}

/// One-shot text protocol: client sends a single query line, server
/// replies with `score\tpath\n` per result then closes — identical shape
/// to the existing `search`/`bench` CLI output. Deliberately minimal;
/// see design spec — extend to something structured only when the future
/// GTK client needs more than score+path.
pub const Server = struct {
    allocator: std.mem.Allocator,
    ix: *index_mod.Index,
    max_results: usize,
    net_server: std.net.Server,

    pub fn init(allocator: std.mem.Allocator, ix: *index_mod.Index, max_results: usize, path: []const u8) !Server {
        if (std.fs.path.dirname(path)) |dir| try std.fs.cwd().makePath(dir);
        // A stale socket file from an unclean previous shutdown would
        // otherwise make bind() fail with AddressInUse.
        std.fs.cwd().deleteFile(path) catch {};

        const address = try std.net.Address.initUnix(path);
        const net_server = try address.listen(.{});
        return .{ .allocator = allocator, .ix = ix, .max_results = max_results, .net_server = net_server };
    }

    pub fn deinit(self: *Server) void {
        self.net_server.deinit();
    }

    /// Blocking accept loop. Connections are handled sequentially — each
    /// is a single short query/response, so no concurrency is needed at
    /// this stage; `search()` is already safe to call from multiple
    /// threads if that ever changes.
    pub fn run(self: *Server) !void {
        while (true) {
            var conn = self.net_server.accept() catch |err| {
                std.log.warn("ipc: accept: {}", .{err});
                continue;
            };
            defer conn.stream.close();
            self.handleConnection(conn.stream) catch |err| {
                std.log.warn("ipc: handle connection: {}", .{err});
            };
        }
    }

    fn handleConnection(self: *Server, stream: std.net.Stream) !void {
        var buf: [4096]u8 = undefined;
        const line = try stream.reader().readUntilDelimiterOrEof(&buf, '\n') orelse return;
        const query_text = std.mem.trimRight(u8, line, "\r");
        if (query_text.len == 0) return;

        const results = try search_mod.search(self.allocator, self.ix, query_text, self.max_results);
        defer search_mod.freeResults(self.allocator, results);

        const writer = stream.writer();
        for (results) |r| {
            try writer.print("{d}\t{s}\n", .{ r.score, r.file.path });
        }
    }
};

/// Connects to a running daemon's socket, sends `text` as the query, and
/// streams the response lines to `out_writer`. Returns `error.ConnectionRefused`
/// (surfaced from the underlying connect) if no daemon is listening.
pub fn query(socket_path: []const u8, text: []const u8, out_writer: anytype) !void {
    const stream = try std.net.connectUnixSocket(socket_path);
    defer stream.close();

    try stream.writer().print("{s}\n", .{text});

    var buf: [4096]u8 = undefined;
    const reader = stream.reader();
    while (true) {
        const n = try reader.read(&buf);
        if (n == 0) break;
        try out_writer.writeAll(buf[0..n]);
    }
}

const t = std.testing;
const store = @import("store.zig");

test "client query round-trips through the server" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(dir);
    const sock_path = try std.fs.path.join(t.allocator, &.{ dir, "test.sock" });
    defer t.allocator.free(sock_path);

    var ix = try index_mod.Index.init(t.allocator);
    defer ix.deinit();
    try ix.upsert(.{ .path = "/a/readme.md", .base = "readme.md" });
    try ix.upsert(.{ .path = "/b/project.go", .base = "project.go" });

    var server = try Server.init(t.allocator, &ix, 20, sock_path);
    defer server.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            var conn = s.net_server.accept() catch return;
            defer conn.stream.close();
            s.handleConnection(conn.stream) catch {};
        }
    }.run, .{&server});
    defer thread.join();

    var response = std.ArrayList(u8).init(t.allocator);
    defer response.deinit();
    try query(sock_path, "readme", response.writer());

    try t.expect(std.mem.indexOf(u8, response.items, "readme.md") != null);
    try t.expect(std.mem.indexOf(u8, response.items, "project.go") == null);
}
