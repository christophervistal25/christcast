const std = @import("std");

pub const Scope = struct { path: []u8 };

const default_excludes = [_][]const u8{
    "node_modules", ".git",    ".cache", "target",      "vendor",
    "dist",         "build",   ".venv",  "__pycache__", ".gradle",
    ".m2",          "Library", ".npm",   ".yarn",       ".pnpm-store",
    ".rustup",      ".cargo",
};

pub const Config = struct {
    allocator: std.mem.Allocator,
    scopes: std.ArrayList(Scope),
    excludes: std.ArrayList([]u8),
    follow_symlinks: bool = false,
    include_hidden: bool = false,
    cross_device: bool = false,
    max_results: i64 = 50,
    hotkey: []u8 = &.{},

    pub fn init(allocator: std.mem.Allocator) Config {
        return .{
            .allocator = allocator,
            .scopes = std.ArrayList(Scope).init(allocator),
            .excludes = std.ArrayList([]u8).init(allocator),
        };
    }

    pub fn deinit(self: *Config) void {
        for (self.scopes.items) |s| self.allocator.free(s.path);
        self.scopes.deinit();
        for (self.excludes.items) |e| self.allocator.free(e);
        self.excludes.deinit();
        if (self.hotkey.len > 0) self.allocator.free(self.hotkey);
    }

    pub fn addScope(self: *Config, p: []const u8) !void {
        try self.scopes.append(.{ .path = try self.allocator.dupe(u8, p) });
    }

    fn setHotkey(self: *Config, v: []const u8) !void {
        if (self.hotkey.len > 0) self.allocator.free(self.hotkey);
        self.hotkey = try self.allocator.dupe(u8, v);
    }

    pub fn clearExcludes(self: *Config) void {
        for (self.excludes.items) |e| self.allocator.free(e);
        self.excludes.clearRetainingCapacity();
    }

    pub fn clearScopes(self: *Config) void {
        for (self.scopes.items) |s| self.allocator.free(s.path);
        self.scopes.clearRetainingCapacity();
    }
};

/// Mirrors Go's config.Default() exactly: same seed exclude list, same
/// flag defaults, a single scope at $HOME, and the "ctrl+space" hotkey
/// placeholder (unused until the daemon sub-project wires it up).
pub fn default(allocator: std.mem.Allocator) !Config {
    var c = Config.init(allocator);
    errdefer c.deinit();

    const home = std.process.getEnvVarOwned(allocator, "HOME") catch |err| switch (err) {
        error.EnvironmentVariableNotFound => try allocator.dupe(u8, "/"),
        else => return err,
    };
    defer allocator.free(home);
    try c.addScope(home);

    for (default_excludes) |e| try c.excludes.append(try allocator.dupe(u8, e));

    c.follow_symlinks = false;
    c.include_hidden = false;
    c.cross_device = false;
    c.max_results = 50;
    try c.setHotkey("ctrl+space");
    return c;
}

fn xdgOr(allocator: std.mem.Allocator, env_name: []const u8, home_suffix: []const u8, app_suffix: []const u8) ![]u8 {
    // Matches Go's `if x := os.Getenv(...); x != ""` — a set-but-empty
    // XDG var (seen in some minimal/sandboxed shells) falls back to
    // $HOME, same as an unset one, rather than resolving to "/chriscast".
    if (std.process.getEnvVarOwned(allocator, env_name) catch null) |base| {
        defer allocator.free(base);
        if (base.len > 0) {
            return std.fs.path.join(allocator, &.{ base, "chriscast" });
        }
    }
    const home = std.process.getEnvVarOwned(allocator, "HOME") catch |err| switch (err) {
        error.EnvironmentVariableNotFound => try allocator.dupe(u8, "/"),
        else => return err,
    };
    defer allocator.free(home);
    return std.fs.path.join(allocator, &.{ home, home_suffix, app_suffix });
}

pub fn configDir(allocator: std.mem.Allocator) ![]u8 {
    return xdgOr(allocator, "XDG_CONFIG_HOME", ".config", "chriscast");
}

pub fn dataDir(allocator: std.mem.Allocator) ![]u8 {
    return xdgOr(allocator, "XDG_DATA_HOME", ".local/share", "chriscast");
}

pub fn stateDir(allocator: std.mem.Allocator) ![]u8 {
    return xdgOr(allocator, "XDG_STATE_HOME", ".local/state", "chriscast");
}

pub fn configPath(allocator: std.mem.Allocator) ![]u8 {
    const dir = try configDir(allocator);
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, "config.toml" });
}

// ---- mini-TOML: scoped only to the schema above. Not a general TOML
// parser — supports top-level `key = value` scalars (bool/int/string),
// `excludes = ["...", ...]` flat string arrays, and `[[scopes]]`
// array-of-tables with a `path` string field. String escaping supports
// only \" and \\. Extending the config schema requires extending this
// parser deliberately (see design spec).

fn stripQuoted(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len < 2 or s[0] != '"' or s[s.len - 1] != '"') return error.InvalidTomlString;
    const inner = s[1 .. s.len - 1];
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        if (inner[i] == '\\' and i + 1 < inner.len) {
            i += 1;
            switch (inner[i]) {
                '"' => try out.append('"'),
                '\\' => try out.append('\\'),
                'n' => try out.append('\n'),
                't' => try out.append('\t'),
                else => try out.append(inner[i]),
            }
        } else {
            try out.append(inner[i]);
        }
    }
    return out.toOwnedSlice();
}

fn parseStringArray(allocator: std.mem.Allocator, raw: []const u8) !std.ArrayList([]u8) {
    var out = std.ArrayList([]u8).init(allocator);
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit();
    }
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len < 2 or s[0] != '[' or s[s.len - 1] != ']') return error.InvalidTomlArray;
    const inner = s[1 .. s.len - 1];
    var it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t\n");
        if (trimmed.len == 0) continue;
        try out.append(try stripQuoted(allocator, trimmed));
    }
    return out;
}

/// Parses TOML text and overlays it onto `c` — only keys present in `text`
/// overwrite `c`'s existing values, matching Go's decode-into-existing-
/// defaults behavior.
pub fn parseInto(allocator: std.mem.Allocator, text: []const u8, c: *Config) !void {
    var in_scopes_table = false;
    var pending_scope_path: ?[]u8 = null;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        if (std.mem.startsWith(u8, line, "[[") and std.mem.endsWith(u8, line, "]]")) {
            const name = std.mem.trim(u8, line[2 .. line.len - 2], " \t");
            if (std.mem.eql(u8, name, "scopes")) {
                if (pending_scope_path) |p| {
                    try c.scopes.append(.{ .path = p });
                    pending_scope_path = null;
                }
                in_scopes_table = true;
            } else {
                in_scopes_table = false;
            }
            continue;
        }
        if (line.len > 0 and line[0] == '[') {
            if (pending_scope_path) |p| {
                try c.scopes.append(.{ .path = p });
                pending_scope_path = null;
            }
            in_scopes_table = false;
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");

        if (in_scopes_table) {
            if (std.mem.eql(u8, key, "path")) {
                if (pending_scope_path) |p| allocator.free(p);
                pending_scope_path = try stripQuoted(allocator, value);
            }
            continue;
        }

        if (std.mem.eql(u8, key, "excludes")) {
            const list = try parseStringArray(allocator, value);
            c.clearExcludes();
            c.excludes.deinit();
            c.excludes = list;
        } else if (std.mem.eql(u8, key, "follow_symlinks")) {
            c.follow_symlinks = std.mem.eql(u8, value, "true");
        } else if (std.mem.eql(u8, key, "include_hidden")) {
            c.include_hidden = std.mem.eql(u8, value, "true");
        } else if (std.mem.eql(u8, key, "cross_device")) {
            c.cross_device = std.mem.eql(u8, value, "true");
        } else if (std.mem.eql(u8, key, "max_results")) {
            c.max_results = std.fmt.parseInt(i64, value, 10) catch c.max_results;
        } else if (std.mem.eql(u8, key, "hotkey")) {
            const v = try stripQuoted(allocator, value);
            defer allocator.free(v);
            try c.setHotkey(v);
        } else if (std.mem.eql(u8, key, "scopes")) {
            // Inline `scopes = [...]` form is not emitted by this app but
            // tolerate/ignore rather than error, since the documented
            // shape is `[[scopes]]` tables.
            continue;
        }
    }
    if (pending_scope_path) |p| {
        try c.scopes.append(.{ .path = p });
    }
}

pub fn writeQuoted(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            else => try writer.writeByte(ch),
        }
    }
    try writer.writeByte('"');
}

pub fn save(allocator: std.mem.Allocator, c: *const Config) !void {
    const dir = try configDir(allocator);
    defer allocator.free(dir);
    try std.fs.cwd().makePath(dir);

    const p = try configPath(allocator);
    defer allocator.free(p);

    const file = try std.fs.cwd().createFile(p, .{ .truncate = true });
    defer file.close();
    const writer = file.writer();

    try writer.writeAll("excludes = [");
    for (c.excludes.items, 0..) |e, i| {
        if (i > 0) try writer.writeAll(", ");
        try writeQuoted(writer, e);
    }
    try writer.writeAll("]\n");
    try writer.print("follow_symlinks = {}\n", .{c.follow_symlinks});
    try writer.print("include_hidden = {}\n", .{c.include_hidden});
    try writer.print("cross_device = {}\n", .{c.cross_device});
    try writer.print("max_results = {d}\n", .{c.max_results});
    try writer.writeAll("hotkey = ");
    try writeQuoted(writer, c.hotkey);
    try writer.writeAll("\n");

    for (c.scopes.items) |s| {
        try writer.writeAll("\n[[scopes]]\n  path = ");
        try writeQuoted(writer, s.path);
        try writer.writeAll("\n");
    }
}

pub fn load(allocator: std.mem.Allocator) !Config {
    const p = try configPath(allocator);
    defer allocator.free(p);

    const file = std.fs.cwd().openFile(p, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            var c = try default(allocator);
            errdefer c.deinit();
            try save(allocator, &c);
            return c;
        },
        else => return err,
    };
    defer file.close();

    const text = try file.readToEndAlloc(allocator, 1 << 20);
    defer allocator.free(text);

    var c = try default(allocator);
    errdefer c.deinit();
    c.clearScopes();
    try parseInto(allocator, text, &c);
    return c;
}

const t = std.testing;

test "default matches expected shape" {
    var c = try default(t.allocator);
    defer c.deinit();
    try t.expectEqual(@as(usize, 1), c.scopes.items.len);
    try t.expectEqual(@as(usize, 17), c.excludes.items.len);
    try t.expect(!c.follow_symlinks);
    try t.expect(!c.include_hidden);
    try t.expect(!c.cross_device);
    try t.expectEqual(@as(i64, 50), c.max_results);
    try t.expectEqualStrings("ctrl+space", c.hotkey);
}

test "parseInto overlays onto defaults, round-trips scopes and excludes" {
    var c = try default(t.allocator);
    defer c.deinit();
    c.clearScopes();

    const text =
        \\excludes = ["node_modules", ".git"]
        \\follow_symlinks = true
        \\max_results = 25
        \\hotkey = "ctrl+alt+space"
        \\
        \\[[scopes]]
        \\  path = "/home/user"
        \\
        \\[[scopes]]
        \\  path = "/mnt/data"
    ;
    try parseInto(t.allocator, text, &c);

    try t.expectEqual(@as(usize, 2), c.excludes.items.len);
    try t.expectEqualStrings("node_modules", c.excludes.items[0]);
    try t.expect(c.follow_symlinks);
    try t.expectEqual(@as(i64, 25), c.max_results);
    try t.expectEqualStrings("ctrl+alt+space", c.hotkey);
    try t.expectEqual(@as(usize, 2), c.scopes.items.len);
    try t.expectEqualStrings("/home/user", c.scopes.items[0].path);
    try t.expectEqualStrings("/mnt/data", c.scopes.items[1].path);
    // untouched-by-file default preserved
    try t.expect(!c.include_hidden);
}

// Verifies this parser reads a real file produced by Go's BurntSushi/toml
// encoder byte-for-byte (captured via `go run` against config.Save) —
// the "existing user config.toml files keep working" promise from the
// design spec.
test "parses real Go-encoder output" {
    var c = try default(t.allocator);
    defer c.deinit();
    c.clearScopes();

    const go_encoded =
        \\excludes = ["node_modules", ".git", ".cache", "target", "vendor", "dist", "build", ".venv", "__pycache__", ".gradle", ".m2", "Library", ".npm", ".yarn", ".pnpm-store", ".rustup", ".cargo"]
        \\follow_symlinks = false
        \\include_hidden = false
        \\cross_device = false
        \\max_results = 50
        \\hotkey = "ctrl+space"
        \\
        \\[[scopes]]
        \\  path = "/home/christopher"
        \\
        \\[[scopes]]
        \\  path = "/mnt/data"
    ;
    try parseInto(t.allocator, go_encoded, &c);

    try t.expectEqual(@as(usize, 17), c.excludes.items.len);
    try t.expectEqualStrings("ctrl+space", c.hotkey);
    try t.expectEqual(@as(usize, 2), c.scopes.items.len);
    try t.expectEqualStrings("/home/christopher", c.scopes.items[0].path);
    try t.expectEqualStrings("/mnt/data", c.scopes.items[1].path);
}
