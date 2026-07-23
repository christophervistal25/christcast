const std = @import("std");

/// Spawns `argv` and reaps it on a detached thread — mirrors Go's
/// `cmd.Start()` + `go cmd.Wait()` fire-and-forget pattern. Without
/// reaping, a long-lived daemon spawning many of these over time would
/// accumulate zombie processes.
fn spawnDetached(allocator: std.mem.Allocator, argv: []const []const u8, cwd: ?[]const u8) !void {
    var child = std.process.Child.init(argv, allocator);
    child.cwd = cwd;
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    try child.spawn();

    const Reaper = struct {
        fn run(c: std.process.Child) void {
            var mut_c = c;
            _ = mut_c.wait() catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, Reaper.run, .{child});
    thread.detach();
}

fn findInPath(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    const path_env = std.process.getEnvVarOwned(allocator, "PATH") catch return null;
    defer allocator.free(path_env);
    var it = std.mem.tokenizeScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const candidate = std.fs.path.join(allocator, &.{ dir, name }) catch continue;
        const file = std.fs.cwd().openFile(candidate, .{}) catch {
            allocator.free(candidate);
            continue;
        };
        file.close();
        return candidate;
    }
    return null;
}

/// Opens `path` with the desktop's default handler.
pub fn open(allocator: std.mem.Allocator, path: []const u8) void {
    spawnDetached(allocator, &.{ "xdg-open", path }, null) catch |err| {
        std.log.warn("xdg-open: {}", .{err});
    };
}

/// Fires a desktop notification via notify-send. Silent no-op if it's
/// not installed. Kept minimal — extra flags like --app-name can cause
/// some desktops to filter the toast, which is the wrong failure mode.
pub fn notify(allocator: std.mem.Allocator, title: []const u8, body: []const u8) void {
    const bin = findInPath(allocator, "notify-send") orelse return;
    defer allocator.free(bin);
    spawnDetached(allocator, &.{ bin, title, body }, null) catch {};
}

/// Extracts the Exec= line from a .desktop file and strips XDG field
/// codes (%f, %u, %F, %U, %i, %c, %k) which aren't passed anyway. Caller
/// owns the returned slice; returns null if unreadable or no Exec= line.
pub fn readExec(allocator: std.mem.Allocator, desktop_path: []const u8) !?[]u8 {
    const file = std.fs.cwd().openFile(desktop_path, .{}) catch return null;
    defer file.close();
    const data = file.readToEndAlloc(allocator, 1 << 20) catch return null;
    defer allocator.free(data);

    var in_entry = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_entry = std.mem.eql(u8, line, "[Desktop Entry]");
            continue;
        }
        if (!in_entry) continue;
        if (std.mem.startsWith(u8, line, "Exec=")) {
            const raw = line["Exec=".len..];
            var out = std.ArrayList(u8).init(allocator);
            errdefer out.deinit();
            var skip = false;
            for (raw) |ch| {
                if (skip) {
                    skip = false;
                    continue;
                }
                if (ch == '%') {
                    skip = true;
                    continue;
                }
                try out.append(ch);
            }
            const trimmed = std.mem.trim(u8, out.items, " \t");
            const result = try allocator.dupe(u8, trimmed);
            out.deinit();
            return result;
        }
    }
    return null;
}

/// Launches a .desktop application file. Prefers `gtk-launch` (handles
/// Exec field-codes, env, working dir correctly), then `gio launch`,
/// falling back to a manual parse + exec of the Exec line.
pub fn launchApp(allocator: std.mem.Allocator, desktop_path: []const u8) void {
    const base = std.fs.path.basename(desktop_path);
    const id = if (std.mem.endsWith(u8, base, ".desktop")) base[0 .. base.len - ".desktop".len] else base;

    if (findInPath(allocator, "gtk-launch")) |bin| {
        defer allocator.free(bin);
        if (spawnDetached(allocator, &.{ bin, id }, null)) return else |_| {}
    }
    if (findInPath(allocator, "gio")) |bin| {
        defer allocator.free(bin);
        if (spawnDetached(allocator, &.{ bin, "launch", desktop_path }, null)) return else |_| {}
    }

    const exe = (readExec(allocator, desktop_path) catch null) orelse {
        std.log.warn("launchApp: no usable launcher (need gtk-launch or gio)", .{});
        return;
    };
    defer allocator.free(exe);
    if (exe.len == 0) {
        std.log.warn("launchApp: no usable launcher (need gtk-launch or gio)", .{});
        return;
    }
    const cmd = std.fmt.allocPrint(allocator, "{s} &", .{exe}) catch return;
    defer allocator.free(cmd);
    spawnDetached(allocator, &.{ "sh", "-c", cmd }, null) catch |err| {
        std.log.warn("launchApp fallback: {}", .{err});
    };
}

/// Like `readExec`, but substitutes `target_path` (shell-quoted) for the
/// first %f/%F/%u/%U field code instead of stripping it — or, if the
/// Exec line has none of those codes (some apps omit them even though
/// they take a path arg), appends it as a trailing argument. Used only
/// by launchAppWith's manual-parse fallback path (gtk-launch/gio handle
/// substitution themselves when available).
fn readExecWithArg(allocator: std.mem.Allocator, desktop_path: []const u8, target_path: []const u8) !?[]u8 {
    const file = std.fs.cwd().openFile(desktop_path, .{}) catch return null;
    defer file.close();
    const data = file.readToEndAlloc(allocator, 1 << 20) catch return null;
    defer allocator.free(data);

    var in_entry = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_entry = std.mem.eql(u8, line, "[Desktop Entry]");
            continue;
        }
        if (!in_entry) continue;
        if (std.mem.startsWith(u8, line, "Exec=")) {
            const raw = line["Exec=".len..];
            const quoted_target = try shQuote(allocator, target_path);
            defer allocator.free(quoted_target);

            var out = std.ArrayList(u8).init(allocator);
            errdefer out.deinit();
            var substituted = false;
            var i: usize = 0;
            while (i < raw.len) : (i += 1) {
                const ch = raw[i];
                if (ch == '%' and i + 1 < raw.len) {
                    const code = raw[i + 1];
                    i += 1;
                    switch (code) {
                        'f', 'F', 'u', 'U' => {
                            try out.appendSlice(quoted_target);
                            substituted = true;
                        },
                        else => {},
                    }
                    continue;
                }
                try out.append(ch);
            }
            if (!substituted) {
                try out.append(' ');
                try out.appendSlice(quoted_target);
            }
            const trimmed = std.mem.trim(u8, out.items, " \t");
            const result = try allocator.dupe(u8, trimmed);
            out.deinit();
            return result;
        }
    }
    return null;
}

/// Launches a .desktop application file with `target_path` (a file or
/// directory) passed as its argument — the "open with…" counterpart to
/// `launchApp`, which opens the app bare. Same launcher preference order
/// (gtk-launch, then gio, then a manual Exec parse+substitute), since
/// both external launchers already resolve field-code substitution,
/// working directory, and env correctly.
pub fn launchAppWith(allocator: std.mem.Allocator, desktop_path: []const u8, target_path: []const u8) void {
    const base = std.fs.path.basename(desktop_path);
    const id = if (std.mem.endsWith(u8, base, ".desktop")) base[0 .. base.len - ".desktop".len] else base;

    if (findInPath(allocator, "gtk-launch")) |bin| {
        defer allocator.free(bin);
        if (spawnDetached(allocator, &.{ bin, id, target_path }, null)) return else |_| {}
    }
    if (findInPath(allocator, "gio")) |bin| {
        defer allocator.free(bin);
        if (spawnDetached(allocator, &.{ bin, "launch", desktop_path, target_path }, null)) return else |_| {}
    }

    const exe = (readExecWithArg(allocator, desktop_path, target_path) catch null) orelse {
        std.log.warn("launchAppWith: no usable launcher (need gtk-launch or gio)", .{});
        return;
    };
    defer allocator.free(exe);
    const cmd = std.fmt.allocPrint(allocator, "{s} &", .{exe}) catch return;
    defer allocator.free(cmd);
    spawnDetached(allocator, &.{ "sh", "-c", cmd }, null) catch |err| {
        std.log.warn("launchAppWith fallback: {}", .{err});
    };
}

const TerminalCandidate = struct {
    bin: []const u8,
    /// Builds argv (excluding the binary itself) for starting in `dir`.
    args: *const fn (allocator: std.mem.Allocator, dir: []const u8) anyerror![][]const u8,
};

// Every TerminalCandidate.args closure below returns a slice where EVERY
// element is individually heap-allocated (even fixed flags like "-e"),
// never a string-literal alias. That uniformity is deliberate: it lets
// the one caller (openTerminal) free every element plus the slice with
// no per-candidate special-casing — mixing literal and heap-owned
// elements in the same slice would make cleanup either leak the heap
// ones or attempt to free a literal (undefined behavior).
fn dupeAll(allocator: std.mem.Allocator, parts: []const []const u8) ![][]const u8 {
    const out = try allocator.alloc([]const u8, parts.len);
    var i: usize = 0;
    errdefer for (out[0..i]) |p| allocator.free(p);
    while (i < parts.len) : (i += 1) out[i] = try allocator.dupe(u8, parts[i]);
    return out;
}

fn freeArgs(allocator: std.mem.Allocator, args: [][]const u8) void {
    for (args) |a| allocator.free(a);
    allocator.free(args);
}

fn workingDirFlag(comptime flag: []const u8) *const fn (std.mem.Allocator, []const u8) anyerror![][]const u8 {
    return struct {
        fn f(allocator: std.mem.Allocator, dir: []const u8) anyerror![][]const u8 {
            const joined = try std.fmt.allocPrint(allocator, flag ++ "{s}", .{dir});
            defer allocator.free(joined);
            return dupeAll(allocator, &.{joined});
        }
    }.f;
}

fn twoArgFlag(comptime flag: []const u8) *const fn (std.mem.Allocator, []const u8) anyerror![][]const u8 {
    return struct {
        fn f(allocator: std.mem.Allocator, dir: []const u8) anyerror![][]const u8 {
            return dupeAll(allocator, &.{ flag, dir });
        }
    }.f;
}

pub fn shQuote(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    try out.append('\'');
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice("'\\''");
        } else {
            try out.append(ch);
        }
    }
    try out.append('\'');
    return out.toOwnedSlice();
}

fn shellCdExecFull(allocator: std.mem.Allocator, dir: []const u8) anyerror![][]const u8 {
    const quoted = try shQuote(allocator, dir);
    defer allocator.free(quoted);
    const script = try std.fmt.allocPrint(allocator, "cd {s} && exec ${{SHELL:-bash}}", .{quoted});
    defer allocator.free(script);
    return dupeAll(allocator, &.{ "-e", "sh", "-c", script });
}

const terminal_candidates = [_]TerminalCandidate{
    .{ .bin = "xdg-terminal-exec", .args = struct {
        fn f(allocator: std.mem.Allocator, dir: []const u8) anyerror![][]const u8 {
            _ = dir;
            return dupeAll(allocator, &.{});
        }
    }.f },
    .{ .bin = "gnome-terminal", .args = workingDirFlag("--working-directory=") },
    .{ .bin = "konsole", .args = twoArgFlag("--workdir") },
    .{ .bin = "kitty", .args = twoArgFlag("-d") },
    .{ .bin = "alacritty", .args = twoArgFlag("--working-directory") },
    .{ .bin = "wezterm", .args = struct {
        fn f(allocator: std.mem.Allocator, dir: []const u8) anyerror![][]const u8 {
            return dupeAll(allocator, &.{ "start", "--cwd", dir });
        }
    }.f },
    .{ .bin = "foot", .args = workingDirFlag("--working-directory=") },
    .{ .bin = "tilix", .args = workingDirFlag("--working-directory=") },
    .{ .bin = "xfce4-terminal", .args = workingDirFlag("--working-directory=") },
    .{ .bin = "ptyxis", .args = workingDirFlag("--working-directory=") },
    .{ .bin = "x-terminal-emulator", .args = shellCdExecFull },
    .{ .bin = "xterm", .args = shellCdExecFull },
};

fn runTerm(allocator: std.mem.Allocator, bin: []const u8, extra_args: []const []const u8, dir: []const u8) void {
    var argv = std.ArrayList([]const u8).init(allocator);
    defer argv.deinit();
    argv.append(bin) catch return;
    argv.appendSlice(extra_args) catch return;
    spawnDetached(allocator, argv.items, dir) catch |err| {
        std.log.warn("terminal: {}", .{err});
    };
}

/// Percent-encodes `s` for use as a URI path component (matches Go's
/// `url.PathEscape`: unreserved chars and '/' pass through unescaped).
/// Zig 0.13's std.Uri has no allocating escape helper, so this is
/// hand-rolled — only needed for the Warp terminal URI below.
fn percentEncodePath(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    for (s) |ch| {
        const unreserved = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or
            (ch >= '0' and ch <= '9') or ch == '-' or ch == '_' or ch == '.' or ch == '~' or ch == '/';
        if (unreserved) {
            try out.append(ch);
        } else {
            try out.writer().print("%{X:0>2}", .{ch});
        }
    }
    return out.toOwnedSlice();
}

/// Opens a terminal emulator starting in `dir`. Tries $TERMINAL, then a
/// list of known terminal emulators in order, matching Go's
/// `openTerminal`. Warp wins first if installed (its CLI has no
/// --working-directory flag, but its URI scheme does the job).
pub fn openTerminal(allocator: std.mem.Allocator, dir: []const u8) void {
    if (findInPath(allocator, "warp-terminal")) |bin| {
        defer allocator.free(bin);
        const escaped = percentEncodePath(allocator, dir) catch null;
        if (escaped) |esc| {
            defer allocator.free(esc);
            const uri = std.fmt.allocPrint(allocator, "warp://action/new_tab?path={s}", .{esc}) catch null;
            if (uri) |u| {
                defer allocator.free(u);
                if (spawnDetached(allocator, &.{ "xdg-open", u }, null)) return else |_| {}
            }
        }
    }

    if (std.process.getEnvVarOwned(allocator, "TERMINAL") catch null) |env| {
        defer allocator.free(env);
        if (findInPath(allocator, env)) |bin| {
            defer allocator.free(bin);
            const flag = std.fmt.allocPrint(allocator, "--working-directory={s}", .{dir}) catch null;
            if (flag) |f| {
                defer allocator.free(f);
                runTerm(allocator, bin, &.{f}, dir);
                return;
            }
        }
    }

    for (terminal_candidates) |cand| {
        const bin = findInPath(allocator, cand.bin) orelse continue;
        defer allocator.free(bin);
        const args = cand.args(allocator, dir) catch continue;
        defer freeArgs(allocator, args);
        runTerm(allocator, bin, args, dir);
        return;
    }
    std.log.warn("openTerminal: no known terminal found in PATH", .{});
}

const t = std.testing;

test "readExec strips field codes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "app.desktop", .data = 
    \\[Desktop Entry]
    \\Type=Application
    \\Name=Test
    \\Exec=myapp %f --flag %U
    });
    const path = try tmp.dir.realpathAlloc(t.allocator, "app.desktop");
    defer t.allocator.free(path);

    const exe = (try readExec(t.allocator, path)).?;
    defer t.allocator.free(exe);
    try t.expectEqualStrings("myapp  --flag", exe);
}

test "readExec returns null with no Exec line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "app.desktop", .data = 
    \\[Desktop Entry]
    \\Type=Application
    \\Name=Test
    });
    const path = try tmp.dir.realpathAlloc(t.allocator, "app.desktop");
    defer t.allocator.free(path);

    try t.expectEqual(@as(?[]u8, null), try readExec(t.allocator, path));
}

test "readExecWithArg substitutes field code" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "app.desktop", .data = 
    \\[Desktop Entry]
    \\Type=Application
    \\Name=Test
    \\Exec=myapp %f
    });
    const path = try tmp.dir.realpathAlloc(t.allocator, "app.desktop");
    defer t.allocator.free(path);

    const exe = (try readExecWithArg(t.allocator, path, "/tmp/some file.txt")).?;
    defer t.allocator.free(exe);
    try t.expectEqualStrings("myapp '/tmp/some file.txt'", exe);
}

test "readExecWithArg appends target when no field code present" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "app.desktop", .data = 
    \\[Desktop Entry]
    \\Type=Application
    \\Name=Test
    \\Exec=myapp
    });
    const path = try tmp.dir.realpathAlloc(t.allocator, "app.desktop");
    defer t.allocator.free(path);

    const exe = (try readExecWithArg(t.allocator, path, "/tmp/x")).?;
    defer t.allocator.free(exe);
    try t.expectEqualStrings("myapp '/tmp/x'", exe);
}

test "shQuote escapes single quotes" {
    const q = try shQuote(t.allocator, "it's a path");
    defer t.allocator.free(q);
    try t.expectEqualStrings("'it'\\''s a path'", q);
}
