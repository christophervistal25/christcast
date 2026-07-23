const std = @import("std");

pub const FileId = u32;

pub const FileInfo = struct {
    id: FileId = 0,
    path: []u8 = &.{},
    base: []u8 = &.{},
    mod_time: i64 = 0,
    size: i64 = 0,
    is_dir: bool = false,
    is_app: bool = false, // .desktop application entry
    icon: []u8 = &.{}, // raw Icon= value from .desktop (name or absolute path)
};

/// Unowned view of a FileInfo passed into Store.add — Store dupes the
/// string fields into its own allocator, matching Go's value-copy Add.
pub const FileInfoIn = struct {
    path: []const u8,
    base: []const u8,
    mod_time: i64 = 0,
    size: i64 = 0,
    is_dir: bool = false,
    is_app: bool = false,
    icon: []const u8 = "",
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    files: std.ArrayList(FileInfo),
    by_path: std.StringHashMap(FileId),

    pub fn init(allocator: std.mem.Allocator) Store {
        return .{
            .allocator = allocator,
            .files = std.ArrayList(FileInfo).init(allocator),
            .by_path = std.StringHashMap(FileId).init(allocator),
        };
    }

    pub fn deinit(self: *Store) void {
        for (self.files.items) |fi| self.freeSlot(fi);
        self.files.deinit();
        self.by_path.deinit();
    }

    fn freeSlot(self: *Store, fi: FileInfo) void {
        if (fi.path.len > 0) self.allocator.free(fi.path);
        if (fi.base.len > 0) self.allocator.free(fi.base);
        if (fi.icon.len > 0) self.allocator.free(fi.icon);
    }

    pub fn add(self: *Store, fi: FileInfoIn) !FileId {
        const id: FileId = @intCast(self.files.items.len + 1);
        const owned = FileInfo{
            .id = id,
            .path = try self.allocator.dupe(u8, fi.path),
            .base = try self.allocator.dupe(u8, fi.base),
            .mod_time = fi.mod_time,
            .size = fi.size,
            .is_dir = fi.is_dir,
            .is_app = fi.is_app,
            .icon = if (fi.icon.len > 0) try self.allocator.dupe(u8, fi.icon) else &.{},
        };
        try self.files.append(owned);
        // Guard mirrors Go's ensureMap(), which skips Files[i].Path == "" —
        // relevant when add() is called for a persisted tombstoned record
        // during Load (see index.zig loadFrom), whose path was serialized
        // as empty. Without this, a reloaded index's by_path map would
        // resolve idByPath("") to the tombstoned slot instead of null.
        if (owned.path.len > 0) try self.by_path.put(owned.path, id);
        return id;
    }

    pub fn get(self: *Store, id: FileId) ?*FileInfo {
        if (id == 0 or id > self.files.items.len) return null;
        const fi = &self.files.items[id - 1];
        if (fi.path.len == 0) return null;
        return fi;
    }

    pub fn idByPath(self: *Store, path: []const u8) ?FileId {
        return self.by_path.get(path);
    }

    /// Marks a file as deleted; keeps the slot to preserve FileIds still
    /// referenced by the trie/trigram indexes. Frees the slot's owned
    /// strings (path/base/icon) and clears them so Get() returns null.
    pub fn tombstone(self: *Store, id: FileId) void {
        if (id == 0 or id > self.files.items.len) return;
        const fi = &self.files.items[id - 1];
        if (fi.path.len == 0) return;
        _ = self.by_path.remove(fi.path);
        self.freeSlot(fi.*);
        fi.path = &.{};
        fi.base = &.{};
        fi.icon = &.{};
    }

    pub fn len(self: *const Store) usize {
        return self.files.items.len;
    }
};

const t = std.testing;

test "add returns sequential ids" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    const id1 = try s.add(.{ .path = "/a", .base = "a" });
    const id2 = try s.add(.{ .path = "/b", .base = "b" });
    const id3 = try s.add(.{ .path = "/c", .base = "c" });
    try t.expectEqual(@as(FileId, 1), id1);
    try t.expectEqual(@as(FileId, 2), id2);
    try t.expectEqual(@as(FileId, 3), id3);
    try t.expectEqual(@as(usize, 3), s.len());
}

test "get returns null for tombstoned and out-of-range" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    const id = try s.add(.{ .path = "/a", .base = "a" });
    try t.expect(s.get(id) != null);
    s.tombstone(id);
    try t.expect(s.get(id) == null);
    try t.expect(s.get(0) == null);
    try t.expect(s.get(9999) == null);
}

test "idByPath" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    const id = try s.add(.{ .path = "/foo/bar", .base = "bar" });
    const got = s.idByPath("/foo/bar");
    try t.expectEqual(id, got.?);
    try t.expect(s.idByPath("/nope") == null);
}
