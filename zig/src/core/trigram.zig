const std = @import("std");
const store = @import("store.zig");
const codepoints = @import("codepoints.zig");

// Sentinel pads short strings so 1-2 char basenames still get keys.
const sentinel: u21 = 0;

/// Builds the padded codepoint slice: sentinel + s + sentinel. Caller owns.
fn paddedRunes(allocator: std.mem.Allocator, s: []const u8) ![]u21 {
    const cps = try codepoints.decodeAlloc(allocator, s);
    defer allocator.free(cps);
    var out = try allocator.alloc(u21, cps.len + 2);
    out[0] = sentinel;
    @memcpy(out[1 .. 1 + cps.len], cps);
    out[out.len - 1] = sentinel;
    return out;
}

/// indexGrams pads with sentinels — captures word-start/word-end anchors.
/// Returns owned list of owned gram strings (each a duped UTF-8 encoding
/// of 3 codepoints); caller frees each string then the list.
fn indexGrams(allocator: std.mem.Allocator, s: []const u8) !std.ArrayList([]u8) {
    var out = std.ArrayList([]u8).init(allocator);
    errdefer {
        for (out.items) |g| allocator.free(g);
        out.deinit();
    }
    const rs = try paddedRunes(allocator, s);
    defer allocator.free(rs);
    if (rs.len < 3) return out;
    var i: usize = 0;
    while (i <= rs.len - 3) : (i += 1) {
        try out.append(try codepoints.encodeAlloc(allocator, rs[i .. i + 3]));
    }
    return out;
}

/// queryGrams does NOT pad — query is treated as a substring, not anchored.
fn queryGrams(allocator: std.mem.Allocator, s: []const u8) !std.ArrayList([]u8) {
    var out = std.ArrayList([]u8).init(allocator);
    errdefer {
        for (out.items) |g| allocator.free(g);
        out.deinit();
    }
    const rs = try codepoints.decodeAlloc(allocator, s);
    defer allocator.free(rs);
    if (rs.len < 3) return out;
    var i: usize = 0;
    while (i <= rs.len - 3) : (i += 1) {
        try out.append(try codepoints.encodeAlloc(allocator, rs[i .. i + 3]));
    }
    return out;
}

pub const Index = struct {
    allocator: std.mem.Allocator,
    m: std.StringHashMap(std.ArrayList(store.FileId)),

    pub fn init(allocator: std.mem.Allocator) Index {
        return .{ .allocator = allocator, .m = std.StringHashMap(std.ArrayList(store.FileId)).init(allocator) };
    }

    pub fn deinit(self: *Index) void {
        var it = self.m.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
        self.m.deinit();
    }

    pub fn insert(self: *Index, s: []const u8, id: store.FileId) !void {
        var grams = try indexGrams(self.allocator, s);
        defer grams.deinit();
        for (grams.items) |g| {
            const gop = try self.m.getOrPut(g);
            if (!gop.found_existing) {
                gop.value_ptr.* = std.ArrayList(store.FileId).init(self.allocator);
            } else {
                self.allocator.free(g); // key already owned by the map
            }
            try gop.value_ptr.append(id);
        }
    }

    pub fn delete(self: *Index, s: []const u8, id: store.FileId) !void {
        var grams = try indexGrams(self.allocator, s);
        defer {
            for (grams.items) |g| self.allocator.free(g);
            grams.deinit();
        }
        for (grams.items) |g| {
            const entry = self.m.getEntry(g) orelse continue;
            for (entry.value_ptr.items, 0..) |v, i| {
                if (v == id) {
                    _ = entry.value_ptr.orderedRemove(i);
                    break;
                }
            }
            if (entry.value_ptr.items.len == 0) {
                const kv = self.m.fetchRemove(g).?;
                self.allocator.free(kv.key);
                kv.value.deinit();
            }
        }
    }

    /// Returns FileIds whose trigrams intersect all query trigrams, bounded
    /// by `limit`. Caller owns the returned slice.
    pub fn candidates(self: *Index, q: []const u8, limit: usize) ![]store.FileId {
        var grams = try queryGrams(self.allocator, q);
        defer {
            for (grams.items) |g| self.allocator.free(g);
            grams.deinit();
        }
        if (grams.items.len == 0) return &.{};

        var sets = std.ArrayList([]store.FileId).init(self.allocator);
        defer sets.deinit();
        for (grams.items) |g| {
            const s = self.m.get(g) orelse return &.{};
            if (s.items.len == 0) return &.{};
            try sets.append(s.items);
        }

        var counts = std.AutoHashMap(store.FileId, usize).init(self.allocator);
        defer counts.deinit();
        for (sets.items) |s| {
            var seen = std.AutoHashMap(store.FileId, void).init(self.allocator);
            defer seen.deinit();
            for (s) |id| {
                if (seen.contains(id)) continue;
                try seen.put(id, {});
                const gop = try counts.getOrPut(id);
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
            }
        }

        const need = sets.items.len;
        var out = std.ArrayList(store.FileId).init(self.allocator);
        errdefer out.deinit();
        var it = counts.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == need) {
                try out.append(entry.key_ptr.*);
                if (out.items.len >= limit) break;
            }
        }
        return out.toOwnedSlice();
    }
};

const t = std.testing;

test "intersect" {
    var ix = Index.init(t.allocator);
    defer ix.deinit();
    try ix.insert("readme", 1);
    try ix.insert("readable", 2);
    try ix.insert("apple", 3);

    const got = try ix.candidates("read", 100);
    defer t.allocator.free(got);
    try t.expectEqual(@as(usize, 2), got.len);
    var found1 = false;
    var found2 = false;
    for (got) |id| {
        if (id == 1) found1 = true;
        if (id == 2) found2 = true;
    }
    try t.expect(found1 and found2);
}
