const std = @import("std");
const c = @cImport({
    @cInclude("X11/Xlib.h");
    @cInclude("X11/keysym.h");
});

/// Grabs a global hotkey via XGrabKey and blocks in an event loop firing
/// `cb` on press. Direct Xlib port of internal/hotkey/hotkey.go, which
/// used xgbutil/keybind over XCB — same XGrabKey mechanism underneath,
/// just called directly instead of through that library.
pub const Listener = struct {
    display: *c.Display,
    root: c.Window,
    base_mods: c_uint,
    keycode: c.KeyCode,
    lock_masks: [3]c_uint, // {CapsLock, NumLock, ScrollLock} — 0 if not found

    pub fn init(combo: []const u8) !Listener {
        const display = c.XOpenDisplay(null) orelse return error.CannotOpenDisplay;
        errdefer _ = c.XCloseDisplay(display);

        const parsed = try parseCombo(combo);
        const keycode = c.XKeysymToKeycode(display, parsed.keysym);
        if (keycode == 0) return error.NoKeycodeForKey;

        const root = c.XDefaultRootWindow(display);
        const lock_masks = [3]c_uint{
            c.LockMask, // CapsLock always has a fixed, dedicated bit in X11
            findModifierMask(display, c.XK_Num_Lock),
            findModifierMask(display, c.XK_Scroll_Lock),
        };

        var listener = Listener{
            .display = display,
            .root = root,
            .base_mods = parsed.mods,
            .keycode = keycode,
            .lock_masks = lock_masks,
        };
        try listener.grabAllLockVariants();
        return listener;
    }

    /// X11 grabs match modifiers exactly, so a plain grab for e.g.
    /// Control+space would silently stop firing the instant NumLock or
    /// CapsLock is toggled on. Grab every combination of the base
    /// modifiers with the lock modifiers present/absent (up to 8 grabs)
    /// so the hotkey keeps working regardless of lock-key state — this is
    /// what Go's xgbutil/keybind library does internally; here it's done
    /// explicitly since this is a direct Xlib port.
    fn grabAllLockVariants(self: *Listener) !void {
        var combo_idx: u8 = 0;
        while (combo_idx < 8) : (combo_idx += 1) {
            var extra: c_uint = 0;
            if (combo_idx & 1 != 0) extra |= self.lock_masks[0];
            if (combo_idx & 2 != 0) extra |= self.lock_masks[1];
            if (combo_idx & 4 != 0) extra |= self.lock_masks[2];
            const mods = self.base_mods | extra;
            _ = c.XGrabKey(self.display, self.keycode, mods, self.root, c.True, c.GrabModeAsync, c.GrabModeAsync);
        }
        _ = c.XSync(self.display, c.False);
    }

    fn ungrabAllLockVariants(self: *Listener) void {
        var combo_idx: u8 = 0;
        while (combo_idx < 8) : (combo_idx += 1) {
            var extra: c_uint = 0;
            if (combo_idx & 1 != 0) extra |= self.lock_masks[0];
            if (combo_idx & 2 != 0) extra |= self.lock_masks[1];
            if (combo_idx & 4 != 0) extra |= self.lock_masks[2];
            _ = c.XUngrabKey(self.display, self.keycode, self.base_mods | extra, self.root);
        }
    }

    pub fn deinit(self: *Listener) void {
        self.ungrabAllLockVariants();
        _ = c.XCloseDisplay(self.display);
    }

    /// Blocks, dispatching `cb(timestamp)` for every matching key press.
    /// Never returns under normal operation; runs on its own thread in
    /// the daemon.
    pub fn run(self: *Listener, cb: *const fn (timestamp: u32) void) void {
        var event: c.XEvent = undefined;
        while (true) {
            _ = c.XNextEvent(self.display, &event);
            if (event.type == c.KeyPress) {
                cb(@intCast(event.xkey.time));
            }
        }
    }
};

const ParsedCombo = struct { mods: c_uint, keysym: c.KeySym };

/// Parses "ctrl+space"-style combos into an X11 modifier mask + keysym.
/// Matches Go's `normalize()` + `keybind.ParseString()` token mapping.
fn parseCombo(combo: []const u8) !ParsedCombo {
    var mods: c_uint = 0;
    var keysym: ?c.KeySym = null;

    var buf: [64]u8 = undefined;
    const lower = std.ascii.lowerString(&buf, combo);
    var it = std.mem.splitScalar(u8, lower, '+');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "ctrl") or std.mem.eql(u8, part, "control")) {
            mods |= c.ControlMask;
        } else if (std.mem.eql(u8, part, "shift")) {
            mods |= c.ShiftMask;
        } else if (std.mem.eql(u8, part, "alt") or std.mem.eql(u8, part, "mod1")) {
            mods |= c.Mod1Mask;
        } else if (std.mem.eql(u8, part, "super") or std.mem.eql(u8, part, "meta") or std.mem.eql(u8, part, "mod4")) {
            mods |= c.Mod4Mask;
        } else {
            const ks = tryKeysym(part);
            if (ks == c.NoSymbol) return error.UnknownKeyName;
            keysym = ks;
        }
    }
    return .{ .mods = mods, .keysym = keysym orelse return error.NoKeyInCombo };
}

/// Resolves a key name to a KeySym, tolerating the fact that this
/// function's caller has already lowercased the whole combo (to
/// case-insensitively match modifier words like "ctrl"/"shift"). Most
/// X11 keysym names for non-modifier keys are capitalized single words
/// ("Return", "Escape", "Tab", ...) — a few, like "space", are natively
/// lowercase. Try the name as-is first, then with the first letter
/// capitalized, so both "ctrl+space" and "ctrl+return" resolve.
fn tryKeysym(name: []const u8) c.KeySym {
    var buf: [64]u8 = undefined;
    if (name.len == 0 or name.len >= buf.len) return c.NoSymbol;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;

    const ks = c.XStringToKeysym(@ptrCast(&buf));
    if (ks != c.NoSymbol) return ks;

    if (buf[0] >= 'a' and buf[0] <= 'z') {
        buf[0] -= 32;
        return c.XStringToKeysym(@ptrCast(&buf));
    }
    return c.NoSymbol;
}

/// Looks up which modifier bit a given keysym (e.g. Num_Lock) is bound
/// to — X11 doesn't guarantee NumLock is any particular Mod bit, it
/// depends on the keyboard mapping. Returns 0 if not found/not mapped.
fn findModifierMask(display: *c.Display, keysym: c.KeySym) c_uint {
    const keycode = c.XKeysymToKeycode(display, keysym);
    if (keycode == 0) return 0;
    const map = c.XGetModifierMapping(display) orelse return 0;
    defer _ = c.XFreeModifiermap(map);

    const per: usize = @intCast(map.*.max_keypermod);
    var i: usize = 0;
    while (i < 8 * per) : (i += 1) {
        if (map.*.modifiermap[i] == keycode) {
            const mod_index = i / per;
            return @as(c_uint, 1) << @intCast(mod_index);
        }
    }
    return 0;
}

test "parseCombo: ctrl+space" {
    const parsed = try parseCombo("ctrl+space");
    try std.testing.expectEqual(@as(c_uint, c.ControlMask), parsed.mods);
    try std.testing.expectEqual(@as(c.KeySym, c.XK_space), parsed.keysym);
}

test "parseCombo: super+shift+return" {
    const parsed = try parseCombo("super+shift+return");
    try std.testing.expectEqual(@as(c_uint, c.Mod4Mask | c.ShiftMask), parsed.mods);
    try std.testing.expectEqual(@as(c.KeySym, c.XK_Return), parsed.keysym);
}

test "parseCombo: unknown key name errors" {
    try std.testing.expectError(error.UnknownKeyName, parseCombo("ctrl+not_a_real_key_xyz"));
}
