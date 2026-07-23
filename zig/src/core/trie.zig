const std = @import("std");
const store = @import("store.zig");

// Simple codepoint-keyed trie — direct port of internal/trie/trie.go.
// That Go package's own comment says "Phase 1 — not patricia-compressed
// yet", despite the project README describing chriscast as using a
// "Compressed Patricia trie". This ports the actual shipped behavior
// (uncompressed rune trie), not the README's claim. See design spec for
// details; real Patricia-style compression is a candidate follow-up.
const Node = struct {
    children: std.AutoHashMap(u21, *Node),
    ids: std.ArrayList(store.FileId),

    fn init(allocator: std.mem.Allocator) Node {
        return .{
            .children = std.AutoHashMap(u21, *Node).init(allocator),
            .ids = std.ArrayList(store.FileId).init(allocator),
        };
    }

    fn deinit(self: *Node, allocator: std.mem.Allocator) void {
        var it = self.children.valueIterator();
        while (it.next()) |child| {
            child.*.deinit(allocator);
            allocator.destroy(child.*);
        }
        self.children.deinit();
        self.ids.deinit();
    }
};

pub const Trie = struct {
    allocator: std.mem.Allocator,
    root: *Node,

    pub fn init(allocator: std.mem.Allocator) !Trie {
        const root = try allocator.create(Node);
        root.* = Node.init(allocator);
        return .{ .allocator = allocator, .root = root };
    }

    pub fn deinit(self: *Trie) void {
        self.root.deinit(self.allocator);
        self.allocator.destroy(self.root);
    }

    pub fn insert(self: *Trie, key: []const u8, id: store.FileId) !void {
        var n = self.root;
        var it = (try std.unicode.Utf8View.init(key)).iterator();
        while (it.nextCodepoint()) |r| {
            const gop = try n.children.getOrPut(r);
            if (!gop.found_existing) {
                const child = try self.allocator.create(Node);
                child.* = Node.init(self.allocator);
                gop.value_ptr.* = child;
            }
            n = gop.value_ptr.*;
        }
        try n.ids.append(id);
    }

    pub fn delete(self: *Trie, key: []const u8, id: store.FileId) !void {
        var n = self.root;
        var it = (try std.unicode.Utf8View.init(key)).iterator();
        while (it.nextCodepoint()) |r| {
            n = n.children.get(r) orelse return;
        }
        for (n.ids.items, 0..) |v, i| {
            if (v == id) {
                _ = n.ids.orderedRemove(i);
                return;
            }
        }
    }

    /// Returns all FileIds whose key starts with prefix (DFS gather),
    /// bounded by `limit`. Caller owns the returned slice. Returns an
    /// empty (zero-length) slice when the prefix has no matches.
    pub fn prefixIds(self: *Trie, prefix: []const u8, limit: usize) ![]store.FileId {
        var n = self.root;
        var it = (try std.unicode.Utf8View.init(prefix)).iterator();
        while (it.nextCodepoint()) |r| {
            n = n.children.get(r) orelse return &.{};
        }
        var out = std.ArrayList(store.FileId).init(self.allocator);
        errdefer out.deinit();
        _ = try walk(n, &out, limit);
        if (out.items.len > limit) out.shrinkRetainingCapacity(limit);
        return out.toOwnedSlice();
    }

    fn walk(n: *Node, out: *std.ArrayList(store.FileId), limit: usize) !bool {
        try out.appendSlice(n.ids.items);
        if (out.items.len >= limit) return true;
        var it = n.children.valueIterator();
        while (it.next()) |child| {
            if (try walk(child.*, out, limit)) return true;
        }
        return false;
    }
};

const t = std.testing;

test "empty trie returns empty" {
    var tr = try Trie.init(t.allocator);
    defer tr.deinit();
    const got = try tr.prefixIds("anything", 100);
    defer t.allocator.free(got);
    try t.expectEqual(@as(usize, 0), got.len);
}

test "single insert and prefix walk" {
    var tr = try Trie.init(t.allocator);
    defer tr.deinit();
    try tr.insert("readme", 1);
    const ids = try tr.prefixIds("read", 100);
    defer t.allocator.free(ids);
    try t.expectEqualSlices(store.FileId, &.{1}, ids);

    const none = try tr.prefixIds("xyz", 100);
    defer t.allocator.free(none);
    try t.expectEqual(@as(usize, 0), none.len);
}

test "multi insert sharing prefix" {
    var tr = try Trie.init(t.allocator);
    defer tr.deinit();
    try tr.insert("foo", 1);
    try tr.insert("foobar", 2);
    try tr.insert("foobaz", 3);
    try tr.insert("other", 4);

    const ids = try tr.prefixIds("foo", 100);
    defer t.allocator.free(ids);
    const sorted = try t.allocator.dupe(store.FileId, ids);
    defer t.allocator.free(sorted);
    std.mem.sort(store.FileId, sorted, {}, std.sort.asc(store.FileId));
    try t.expectEqualSlices(store.FileId, &.{ 1, 2, 3 }, sorted);
}

test "delete removes only specified id" {
    var tr = try Trie.init(t.allocator);
    defer tr.deinit();
    try tr.insert("foo", 1);
    try tr.insert("foo", 2);
    try tr.delete("foo", 1);
    const ids = try tr.prefixIds("foo", 100);
    defer t.allocator.free(ids);
    try t.expectEqualSlices(store.FileId, &.{2}, ids);
}

test "delete nonexistent key is no-op" {
    var tr = try Trie.init(t.allocator);
    defer tr.deinit();
    try tr.insert("foo", 1);
    try tr.delete("bar", 99); // missing key
    try tr.delete("foo", 99); // present key, missing id
    const ids = try tr.prefixIds("foo", 100);
    defer t.allocator.free(ids);
    try t.expectEqualSlices(store.FileId, &.{1}, ids);
}
