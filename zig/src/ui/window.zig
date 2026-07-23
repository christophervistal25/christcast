const std = @import("std");
const c = @import("gtk_c.zig").c;
const core = @import("core");
const css = @import("css.zig");
const launch = @import("launch.zig");
const settings = @import("settings.zig");

// Visible content size (what the rounded box actually looks like).
const win_width: c_int = 720;
const win_height: c_int = 480;
const win_compact: c_int = 64; // compact = entry only, no results panel
const debounce_ms: c_uint = 50;

// GTK's `#define TRUE !FALSE` translates through @cImport as a `bool`
// (since `!=`/`!` produce bool), while `FALSE` translates as `c_int` —
// an inconsistent pair that breaks passing GTRUE anywhere a `gboolean`
// (itself a c_int) is expected. Typed local constants sidestep it.
const GTRUE: c.gboolean = 1;
const GFALSE: c.gboolean = 0;

// translate-c gives up on GdkEventKey (opaque) because of its trailing
// `guint is_modifier : 1` bitfield. Hand-declared to match gdk/gdkevents.h
// exactly (field order/types, matching extern struct layout/padding
// rules) so keyval/state are actually readable; is_modifier itself is
// never read, so representing it as a plain guint (its full storage
// unit) rather than a real bitfield is fine.
const GdkEventKey = extern struct {
    type: c_int,
    window: ?*c.GdkWindow,
    send_event: i8,
    time: u32,
    state: c.guint,
    keyval: c.guint,
    length: c_int,
    string: ?[*:0]u8,
    hardware_keycode: u16,
    group: u8,
    is_modifier: c.guint,
};

/// Direct port of internal/ui/window.go's App, using raw GTK3 C calls via
/// @cImport instead of gotk3's bindings. Heap-allocated (via `newApp`)
/// since GTK signal callbacks need a stable `gpointer user_data` pointer.
pub const App = struct {
    allocator: std.mem.Allocator,
    cfg: *core.config.Config,
    ix: *core.index.Index,
    win: *c.GtkWidget,
    entry: *c.GtkWidget,
    list: *c.GtkWidget,
    scrolled: *c.GtkWidget,
    sep_top: *c.GtkWidget,
    hint_sep: *c.GtkWidget,
    hint_bar: *c.GtkWidget,
    results: []core.search.Result = &.{},
    pending: c.guint = 0,
    daemon: bool = false,
    expanded: bool = false,
    // "open with…" picker state: while in `.open_with`, the entry/list
    // search installed apps instead of files, and `open_with_target`
    // (owned, dupe'd from the result the user pressed Ctrl+E on) holds
    // the path that gets passed to whichever app is chosen.
    mode: enum { normal, open_with } = .normal,
    open_with_target: []u8 = &.{},
    // GNOME/Mutter's focus-stealing prevention can (and, during testing,
    // reliably did) deny a just-mapped window real input focus, in which
    // case GTK still fires a focus-out-event almost immediately — not
    // because the user clicked away, but because the window never
    // actually held focus to begin with. Tracking whether we've genuinely
    // observed a focus-in first turns "close on focus-out" into "close
    // when focus is genuinely lost after being genuinely held", which is
    // both the correct UX and immune to that spurious-event class
    // regardless of the underlying WM's focus policy quirks.
    has_focus: bool = false,

    pub fn setDaemon(self: *App, v: bool) void {
        self.daemon = v;
    }

    /// Opens the modal settings dialog (blocks until closed, via
    /// gtk_dialog_run's nested main loop — safe to call from inside our
    /// own gtk_main()).
    fn openSettings(self: *App) void {
        settings.show(self.allocator, self.cfg, self.win);
    }

    /// Frees the last set of search results and the App itself. Safe to
    /// call after mainLoop() returns for the one-shot `ui` path (no other
    /// threads). The daemon path never calls this — see main.zig's
    /// runDaemon, which exits the process directly instead, since its
    /// watcher/IPC/hotkey threads are never joined and could still be
    /// touching shared state.
    pub fn deinit(self: *App) void {
        core.search.freeResults(self.allocator, self.results);
        if (self.open_with_target.len > 0) self.allocator.free(self.open_with_target);
        self.allocator.destroy(self);
    }

    pub fn mainLoop(self: *App) void {
        _ = self;
        c.gtk_main();
    }

    pub fn show(self: *App) void {
        self.showAt(0);
    }

    /// Opens the overlay; timestamp should be the X11 event time that
    /// triggered the show (from the hotkey handler) so window managers
    /// honor the focus request and don't apply focus-steal prevention.
    pub fn showAt(self: *App, timestamp: u32) void {
        self.has_focus = false; // haven't (re-)confirmed focus for this show yet
        self.exitOpenWith();
        c.gtk_entry_set_text(@ptrCast(self.entry), "");
        core.search.freeResults(self.allocator, self.results);
        self.results = &.{};
        self.clearList();
        self.expanded = true; // force setExpanded to apply
        self.setExpanded(false);
        c.gtk_widget_set_no_show_all(self.sep_top, GTRUE);
        c.gtk_widget_set_no_show_all(self.scrolled, GTRUE);
        c.gtk_widget_set_no_show_all(self.hint_sep, GTRUE);
        c.gtk_widget_set_no_show_all(self.hint_bar, GTRUE);
        c.gtk_widget_show_all(self.win);
        c.gtk_window_resize(@ptrCast(self.win), win_width, win_compact);
        self.positionTop();
        if (timestamp != 0) {
            c.gtk_window_present_with_time(@ptrCast(self.win), timestamp);
        } else {
            // present() with no timestamp triggers Mutter's "Buggy client
            // sent a _NET_ACTIVE_WINDOW message with a timestamp of 0"
            // warning. gdk_x11_get_server_time() gets a real X server
            // timestamp to present with even though there's no actual
            // triggering X event (there never is for a one-shot `ui`
            // launch — only the daemon's hotkey path has one). This alone
            // didn't fully prevent GNOME's focus-stealing prevention from
            // sometimes still denying the grab (see `has_focus` above for
            // the fix that actually matters for that case), but it's
            // still the correct call to make regardless.
            const gdk_win = c.gtk_widget_get_window(self.win);
            const server_time = if (gdk_win != null) c.gdk_x11_get_server_time(gdk_win) else 0;
            if (server_time != 0) {
                c.gtk_window_present_with_time(@ptrCast(self.win), server_time);
            } else {
                c.gtk_window_present(@ptrCast(self.win));
            }
        }
        c.gtk_widget_grab_focus(self.entry);
    }

    /// Centers the window horizontally on the active monitor and anchors
    /// it near the top (Raycast-style — not vertically centered).
    fn positionTop(self: *App) void {
        const top_offset: c_int = 120;
        const display = c.gdk_display_get_default() orelse return;
        var monitor = c.gdk_display_get_primary_monitor(display);
        if (monitor == null) monitor = c.gdk_display_get_monitor(display, 0);
        const mon = monitor orelse return;

        var geom: c.GdkRectangle = undefined;
        c.gdk_monitor_get_workarea(mon, &geom);
        if (geom.width == 0) c.gdk_monitor_get_geometry(mon, &geom);
        if (geom.width == 0) return;

        const x = geom.x + @divTrunc(geom.width - win_width, 2);
        const y = geom.y + top_offset;
        c.gtk_window_move(@ptrCast(self.win), x, y);
    }

    fn hide(self: *App) void {
        if (self.pending != 0) {
            _ = c.g_source_remove(self.pending);
            self.pending = 0;
        }
        c.gtk_widget_hide(self.win);
    }

    fn build(self: *App) !void {
        const win = c.gtk_window_new(c.GTK_WINDOW_TOPLEVEL) orelse return error.GtkInitFailed;
        self.win = win;
        c.gtk_window_set_title(@ptrCast(win), "chriscast");
        c.gtk_window_set_default_size(@ptrCast(win), win_width, win_compact);
        c.gtk_window_set_decorated(@ptrCast(win), GFALSE);
        c.gtk_window_set_resizable(@ptrCast(win), GFALSE);
        c.gtk_window_set_keep_above(@ptrCast(win), GTRUE);
        c.gtk_window_set_skip_taskbar_hint(@ptrCast(win), GTRUE);
        c.gtk_window_set_skip_pager_hint(@ptrCast(win), GTRUE);
        c.gtk_window_set_position(@ptrCast(win), c.GTK_WIN_POS_NONE);
        c.gtk_window_set_type_hint(@ptrCast(win), c.GDK_WINDOW_TYPE_HINT_DIALOG);
        addClass(win, "cct-overlay");

        const screen = c.gtk_widget_get_screen(win);
        if (screen != null) {
            const visual = c.gdk_screen_get_rgba_visual(screen);
            if (visual != null) c.gtk_widget_set_visual(win, visual);
        }

        try loadCSS();

        const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0) orelse return error.GtkInitFailed;
        c.gtk_container_add(@ptrCast(win), box);

        const entry = c.gtk_entry_new() orelse return error.GtkInitFailed;
        self.entry = entry;
        c.gtk_entry_set_placeholder_text(@ptrCast(entry), "Search files…");
        c.gtk_entry_set_has_frame(@ptrCast(entry), GFALSE);
        // Leading search-glass icon — Raycast's search bar always has one;
        // symbolic icon name is themeable (follows the system icon theme's
        // colors via the "entry.cct-entry image" CSS rule above).
        c.gtk_entry_set_icon_from_icon_name(@ptrCast(entry), c.GTK_ENTRY_ICON_PRIMARY, "edit-find-symbolic");
        // Trailing settings (gear) icon — click opens the settings dialog.
        c.gtk_entry_set_icon_from_icon_name(@ptrCast(entry), c.GTK_ENTRY_ICON_SECONDARY, "preferences-system-symbolic");
        c.gtk_entry_set_icon_tooltip_text(@ptrCast(entry), c.GTK_ENTRY_ICON_SECONDARY, "Settings");
        addClass(entry, "cct-entry");
        c.gtk_box_pack_start(@ptrCast(box), entry, GFALSE, GFALSE, 0);

        const sep = c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL) orelse return error.GtkInitFailed;
        addClass(sep, "cct-sep");
        c.gtk_box_pack_start(@ptrCast(box), sep, GFALSE, GFALSE, 0);
        self.sep_top = sep;

        const scrolled = c.gtk_scrolled_window_new(null, null) orelse return error.GtkInitFailed;
        c.gtk_scrolled_window_set_policy(@ptrCast(scrolled), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_widget_set_vexpand(scrolled, GTRUE);
        c.gtk_box_pack_start(@ptrCast(box), scrolled, GTRUE, GTRUE, 0);
        self.scrolled = scrolled;

        const list = c.gtk_list_box_new() orelse return error.GtkInitFailed;
        c.gtk_list_box_set_selection_mode(@ptrCast(list), c.GTK_SELECTION_SINGLE);
        c.gtk_list_box_set_activate_on_single_click(@ptrCast(list), GFALSE);
        addClass(list, "cct-list");
        c.gtk_container_add(@ptrCast(scrolled), list);
        self.list = list;

        // Bottom hint bar — persistent Raycast-style key legend.
        const hint_sep = c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL) orelse return error.GtkInitFailed;
        addClass(hint_sep, "cct-sep");
        c.gtk_box_pack_start(@ptrCast(box), hint_sep, GFALSE, GFALSE, 0);
        self.hint_sep = hint_sep;

        const hint_bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0) orelse return error.GtkInitFailed;
        addClass(hint_bar, "cct-hint-bar");
        self.hint_bar = hint_bar;

        // Bottom-left app identity, Raycast-footer style — actions stay
        // right-aligned via hint_inner below, which fills the remaining
        // space and right-aligns its own children.
        if (c.gtk_label_new("chriscast")) |brand| {
            addClass(brand, "cct-brand");
            c.gtk_widget_set_halign(brand, c.GTK_ALIGN_START);
            c.gtk_box_pack_start(@ptrCast(hint_bar), brand, GFALSE, GFALSE, 4);
        }

        const hint_inner = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0) orelse return error.GtkInitFailed;
        c.gtk_widget_set_halign(hint_inner, c.GTK_ALIGN_END);
        const hints = [_][:0]const u8{ "↵  open", "Ctrl+↵  reveal", "Ctrl+O  terminal", "Ctrl+E  open with…", "Ctrl+C  copy path", "Esc  close" };
        for (hints) |h| {
            const lbl = c.gtk_label_new(h.ptr) orelse continue;
            addClass(lbl, "cct-hint");
            c.gtk_box_pack_start(@ptrCast(hint_inner), lbl, GFALSE, GFALSE, 0);
        }
        c.gtk_box_pack_start(@ptrCast(hint_bar), hint_inner, GTRUE, GTRUE, 0);
        c.gtk_box_pack_start(@ptrCast(box), hint_bar, GFALSE, GFALSE, 0);

        connect(entry, "changed", &onChangedCb, self);
        connect(entry, "activate", &onActivateCb, self);
        connect(entry, "icon-press", &onIconPressCb, self);
        connect(list, "row-activated", &onRowActivatedCb, self);
        connect(win, "key-press-event", &onKeyCb, self);
        connect(win, "destroy", &onDestroyCb, self);
        connect(win, "focus-in-event", &onFocusInCb, self);
        connect(win, "focus-out-event", &onFocusOutCb, self);

        c.gtk_widget_grab_focus(entry);
        // start compact — only the search field is visible until results arrive.
        self.setExpanded(false);
    }

    /// Toggles between compact (search field only) and full (search field
    /// + results panel + hint bar). Resizes the window to match.
    fn setExpanded(self: *App, on: bool) void {
        if (self.expanded == on) return;
        self.expanded = on;
        if (on) {
            c.gtk_widget_set_no_show_all(self.sep_top, GFALSE);
            c.gtk_widget_set_no_show_all(self.scrolled, GFALSE);
            c.gtk_widget_set_no_show_all(self.hint_sep, GFALSE);
            c.gtk_widget_set_no_show_all(self.hint_bar, GFALSE);
            c.gtk_widget_show(self.sep_top);
            c.gtk_widget_show(self.scrolled);
            c.gtk_widget_show(self.hint_sep);
            // hint_bar specifically needs the recursive form: its
            // children (brand label, hint_inner, the individual hint
            // labels) were never shown by the initial gtk_widget_show_all
            // on the window, since hint_bar's own no_show_all=TRUE at
            // that time blocked that call from recursing into it at all —
            // and plain gtk_widget_show() only sets hint_bar's own
            // visibility, not its descendants'. Without this, the footer
            // silently renders as an empty bar forever (confirmed via
            // screenshot: this was a real, pre-existing bug carried over
            // from the Go original, not something introduced here — Go's
            // hintBar.Show() has the exact same non-recursive gap).
            c.gtk_widget_show_all(self.hint_bar);
            c.gtk_window_resize(@ptrCast(self.win), win_width, win_height);
        } else {
            c.gtk_widget_hide(self.sep_top);
            c.gtk_widget_hide(self.scrolled);
            c.gtk_widget_hide(self.hint_sep);
            c.gtk_widget_hide(self.hint_bar);
            c.gtk_window_resize(@ptrCast(self.win), win_width, win_compact);
        }
    }

    fn quitOrHide(self: *App) void {
        if (self.daemon) {
            self.hide();
            return;
        }
        c.gtk_main_quit();
    }

    fn onChanged(self: *App) void {
        if (self.pending != 0) {
            _ = c.g_source_remove(self.pending);
            self.pending = 0;
        }
        self.pending = c.g_timeout_add(debounce_ms, debounceTimeoutCb, self);
    }

    fn runQuery(self: *App) void {
        const text = std.mem.span(c.gtk_entry_get_text(@ptrCast(self.entry)));
        core.search.freeResults(self.allocator, self.results);
        self.results = &.{};
        if (self.mode == .open_with) {
            // Empty query still lists every installed app — unlike the
            // normal file search, an empty picker isn't useful.
            self.results = core.search.searchApps(self.allocator, self.ix, text, @intCast(self.cfg.max_results)) catch &.{};
            self.renderList();
            return;
        }
        if (text.len == 0) {
            self.clearList();
            self.setExpanded(false);
            return;
        }
        self.results = core.search.search(self.allocator, self.ix, text, @intCast(self.cfg.max_results)) catch &.{};
        self.renderList();
    }

    fn clearList(self: *App) void {
        const children = c.gtk_container_get_children(@ptrCast(self.list));
        var node = children;
        while (node) |n| {
            if (n.*.data) |widget| {
                c.gtk_container_remove(@ptrCast(self.list), @ptrCast(@alignCast(widget)));
            }
            node = n.*.next;
        }
        if (children != null) c.g_list_free(children);
    }

    fn showEmpty(self: *App, msg: [:0]const u8) void {
        self.clearList();
        const lbl = c.gtk_label_new(msg.ptr) orelse return;
        addClass(lbl, "cct-empty");
        c.gtk_widget_set_halign(lbl, c.GTK_ALIGN_CENTER);
        c.gtk_container_add(@ptrCast(self.list), lbl);
        c.gtk_widget_show_all(self.list);
    }

    fn renderList(self: *App) void {
        self.clearList();
        if (self.results.len == 0) {
            self.setExpanded(true);
            self.showEmpty("No matches.");
            return;
        }
        self.setExpanded(true);
        for (self.results) |r| {
            const row = buildRow(self.allocator, r);
            c.gtk_container_add(@ptrCast(self.list), row);
        }
        c.gtk_widget_show_all(self.list);
        if (c.gtk_list_box_get_row_at_index(@ptrCast(self.list), 0)) |first| {
            c.gtk_list_box_select_row(@ptrCast(self.list), first);
        }
    }

    fn onActivate(self: *App) void {
        const row = c.gtk_list_box_get_selected_row(@ptrCast(self.list)) orelse return;
        self.chooseIndex(c.gtk_list_box_row_get_index(row));
    }

    fn onRowActivated(self: *App, row: *c.GtkListBoxRow) void {
        self.chooseIndex(c.gtk_list_box_row_get_index(row));
    }

    /// Dispatches Enter/double-click on a row according to the current
    /// mode — a normal open, or (while in the "open with…" picker)
    /// picking the app to open `open_with_target` with.
    fn chooseIndex(self: *App, i: c_int) void {
        switch (self.mode) {
            .normal => self.openIndex(i),
            .open_with => self.pickAppIndex(i),
        }
    }

    fn openIndex(self: *App, i: c_int) void {
        if (i < 0 or @as(usize, @intCast(i)) >= self.results.len) return;
        const fi = &self.results[@intCast(i)].file;
        if (fi.is_app) {
            launch.launchApp(self.allocator, fi.path);
        } else {
            launch.open(self.allocator, fi.path);
        }
        self.quitOrHide();
    }

    /// Enters the "open with…" picker for the result at `i`: remembers
    /// its path as the open target, then switches the entry/list over to
    /// searching installed apps instead of files.
    fn enterOpenWith(self: *App, i: c_int) void {
        if (i < 0 or @as(usize, @intCast(i)) >= self.results.len) return;
        const target = self.allocator.dupe(u8, self.results[@intCast(i)].file.path) catch return;
        if (self.open_with_target.len > 0) self.allocator.free(self.open_with_target);
        self.open_with_target = target;
        self.mode = .open_with;
        c.gtk_entry_set_placeholder_text(@ptrCast(self.entry), "Open with…");
        c.gtk_entry_set_text(@ptrCast(self.entry), "");
        self.runQuery();
    }

    /// Leaves the "open with…" picker, restoring normal file search.
    /// Safe to call even when already in normal mode (e.g. from showAt).
    fn exitOpenWith(self: *App) void {
        if (self.open_with_target.len > 0) self.allocator.free(self.open_with_target);
        self.open_with_target = &.{};
        self.mode = .normal;
        c.gtk_entry_set_placeholder_text(@ptrCast(self.entry), "Search files…");
    }

    fn pickAppIndex(self: *App, i: c_int) void {
        if (i < 0 or @as(usize, @intCast(i)) >= self.results.len) return;
        const app_path = self.results[@intCast(i)].file.path;
        launch.launchAppWith(self.allocator, app_path, self.open_with_target);
        self.exitOpenWith();
        self.quitOrHide();
    }

    fn revealIndex(self: *App, i: c_int) void {
        if (i < 0 or @as(usize, @intCast(i)) >= self.results.len) return;
        const dir = std.fs.path.dirname(self.results[@intCast(i)].file.path) orelse "/";
        launch.open(self.allocator, dir);
        self.quitOrHide();
    }

    fn terminalIndex(self: *App, i: c_int) void {
        if (i < 0 or @as(usize, @intCast(i)) >= self.results.len) return;
        const fi = &self.results[@intCast(i)].file;
        const dir = if (fi.is_dir) fi.path else (std.fs.path.dirname(fi.path) orelse "/");
        launch.openTerminal(self.allocator, dir);
        self.quitOrHide();
    }

    fn editorIndex(self: *App, i: c_int) void {
        if (i < 0 or @as(usize, @intCast(i)) >= self.results.len) return;
        launch.openInEditor(self.allocator, self.results[@intCast(i)].file.path);
        self.quitOrHide();
    }

    fn copyIndex(self: *App, i: c_int) void {
        if (i < 0 or @as(usize, @intCast(i)) >= self.results.len) return;
        const path = self.results[@intCast(i)].file.path;
        const clip = c.gtk_clipboard_get(c.GDK_SELECTION_CLIPBOARD) orelse return;
        const path_z = self.allocator.dupeZ(u8, path) catch return;
        defer self.allocator.free(path_z);
        c.gtk_clipboard_set_text(clip, path_z.ptr, -1);
        c.gtk_clipboard_store(clip);
        launch.notify(self.allocator, "Copied to clipboard", path);
    }

    fn onKey(self: *App, event: *GdkEventKey) c.gboolean {
        const val = event.keyval;
        const ctrl = (event.state & c.GDK_CONTROL_MASK) != 0;

        switch (val) {
            c.GDK_KEY_Escape => {
                if (self.mode == .open_with) {
                    self.exitOpenWith();
                    c.gtk_entry_set_text(@ptrCast(self.entry), "");
                    self.runQuery();
                } else {
                    self.quitOrHide();
                }
                return GTRUE;
            },
            c.GDK_KEY_Down => {
                self.move(1);
                return GTRUE;
            },
            c.GDK_KEY_Up => {
                self.move(-1);
                return GTRUE;
            },
            c.GDK_KEY_Right => {
                // drill into selected directory: replace entry text with
                // its path + "/" so dir-browse mode lists its children.
                const pos = c.gtk_editable_get_position(@ptrCast(self.entry));
                if (pos == self.entryLen()) {
                    if (c.gtk_list_box_get_selected_row(@ptrCast(self.list))) |row| {
                        const idx = c.gtk_list_box_row_get_index(row);
                        if (idx >= 0 and @as(usize, @intCast(idx)) < self.results.len and self.results[@intCast(idx)].file.is_dir) {
                            const path_z = std.fmt.allocPrintZ(self.allocator, "{s}/", .{self.results[@intCast(idx)].file.path}) catch return GFALSE;
                            defer self.allocator.free(path_z);
                            c.gtk_entry_set_text(@ptrCast(self.entry), path_z.ptr);
                            c.gtk_editable_set_position(@ptrCast(self.entry), -1);
                            return GTRUE;
                        }
                    }
                }
            },
            c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => {
                const row = c.gtk_list_box_get_selected_row(@ptrCast(self.list)) orelse return GTRUE;
                const idx = c.gtk_list_box_row_get_index(row);
                if (self.mode == .open_with) {
                    self.pickAppIndex(idx);
                } else if (ctrl) {
                    self.revealIndex(idx);
                } else {
                    self.openIndex(idx);
                }
                return GTRUE;
            },
            c.GDK_KEY_o, c.GDK_KEY_O => {
                if (ctrl and self.mode == .normal) {
                    if (c.gtk_list_box_get_selected_row(@ptrCast(self.list))) |row| {
                        self.terminalIndex(c.gtk_list_box_row_get_index(row));
                        return GTRUE;
                    }
                }
            },
            c.GDK_KEY_e, c.GDK_KEY_E => {
                if (ctrl and self.mode == .normal) {
                    if (c.gtk_list_box_get_selected_row(@ptrCast(self.list))) |row| {
                        self.enterOpenWith(c.gtk_list_box_row_get_index(row));
                        return GTRUE;
                    }
                }
            },
            c.GDK_KEY_c, c.GDK_KEY_C => {
                if (ctrl) {
                    var start: c_int = 0;
                    var end: c_int = 0;
                    const has_sel = c.gtk_editable_get_selection_bounds(@ptrCast(self.entry), &start, &end);
                    if (has_sel == 0 or start == end) {
                        if (c.gtk_list_box_get_selected_row(@ptrCast(self.list))) |row| {
                            self.copyIndex(c.gtk_list_box_row_get_index(row));
                            self.quitOrHide();
                            return GTRUE;
                        }
                    }
                }
            },
            else => {},
        }
        return GFALSE;
    }

    fn entryLen(self: *App) c_int {
        const text = std.mem.span(c.gtk_entry_get_text(@ptrCast(self.entry)));
        var count: c_int = 0;
        var it = (std.unicode.Utf8View.init(text) catch return 0).iterator();
        while (it.nextCodepoint() != null) count += 1;
        return count;
    }

    fn move(self: *App, delta: c_int) void {
        if (self.results.len == 0) return;
        var idx: c_int = 0;
        if (c.gtk_list_box_get_selected_row(@ptrCast(self.list))) |row| {
            idx = c.gtk_list_box_row_get_index(row) + delta;
        }
        if (idx < 0) idx = 0;
        const max_idx: c_int = @intCast(self.results.len - 1);
        if (idx > max_idx) idx = max_idx;
        if (c.gtk_list_box_get_row_at_index(@ptrCast(self.list), idx)) |target| {
            c.gtk_list_box_select_row(@ptrCast(self.list), target);
            self.scrollTo(target);
        }
    }

    /// Nudges the ScrolledWindow's vertical adjustment so `row` is fully visible.
    fn scrollTo(self: *App, row: *c.GtkListBoxRow) void {
        const adj = c.gtk_scrolled_window_get_vadjustment(@ptrCast(self.scrolled)) orelse return;
        var alloc: c.GtkAllocation = undefined;
        c.gtk_widget_get_allocation(@ptrCast(row), &alloc);
        const row_top: f64 = @floatFromInt(alloc.y);
        const row_h: f64 = @floatFromInt(alloc.height);
        if (row_h <= 0) return;
        const page = c.gtk_adjustment_get_page_size(adj);
        const cur = c.gtk_adjustment_get_value(adj);
        if (row_top < cur) {
            c.gtk_adjustment_set_value(adj, row_top);
        } else if (row_top + row_h > cur + page) {
            c.gtk_adjustment_set_value(adj, row_top + row_h - page);
        }
    }
};

fn addClass(widget: *c.GtkWidget, name: [:0]const u8) void {
    const ctx = c.gtk_widget_get_style_context(widget);
    if (ctx != null) c.gtk_style_context_add_class(ctx, name.ptr);
}

fn loadCSS() !void {
    const prov = c.gtk_css_provider_new() orelse return error.GtkInitFailed;
    defer c.g_object_unref(prov);
    var gerr: ?*c.GError = null;
    _ = c.gtk_css_provider_load_from_data(prov, css.style_css.ptr, @intCast(css.style_css.len), &gerr);
    if (gerr) |e| {
        std.log.warn("css: {s}", .{e.message});
        c.g_error_free(e);
    }
    const screen = c.gdk_screen_get_default() orelse return error.NoDefaultScreen;
    c.gtk_style_context_add_provider_for_screen(screen, @ptrCast(prov), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
}

/// Returns a 28-wide GtkImage rendering the .desktop file's Icon= value
/// (absolute path -> load from file, otherwise -> themed icon name).
/// Returns null when `fi` is not an app, has no icon, or icon resolution
/// fails — caller falls back to the Unicode glyph label.
fn appIconWidget(allocator: std.mem.Allocator, fi: *const core.store.FileInfo) ?*c.GtkWidget {
    if (!fi.is_app or fi.icon.len == 0) return null;
    const px: c_int = 24;

    const icon_z = allocator.dupeZ(u8, fi.icon) catch return null;
    defer allocator.free(icon_z);

    var img: ?*c.GtkWidget = null;
    if (std.fs.path.isAbsolute(fi.icon)) {
        std.fs.cwd().access(fi.icon, .{}) catch return null;
        var gerr: ?*c.GError = null;
        const pix = c.gdk_pixbuf_new_from_file_at_scale(icon_z.ptr, px, px, GTRUE, &gerr);
        if (gerr) |e| c.g_error_free(e);
        const p = pix orelse return null;
        defer c.g_object_unref(p);
        img = c.gtk_image_new_from_pixbuf(p);
    } else {
        const im = c.gtk_image_new_from_icon_name(icon_z.ptr, c.GTK_ICON_SIZE_DND) orelse return null;
        c.gtk_image_set_pixel_size(@ptrCast(im), px);
        img = im;
    }
    const w = img orelse return null;
    c.gtk_widget_set_halign(w, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_size_request(w, 28, -1);
    addClass(w, "cct-icon");
    return w;
}

/// Returns a themed icon matching `fi`'s actual file type — folders get
/// the system "folder" icon; files go through GIO's content-type
/// guesser (the same mime-sniffing-by-extension GTK/Nautilus use) to
/// find the icon the desktop theme itself associates with that type
/// (e.g. a PDF gets the real PDF-viewer icon, a .zip gets the real
/// archive-manager icon), not a hand-picked Unicode glyph. Only needs
/// the filename, not file content, so this works even for entries whose
/// backing file no longer exists. Returns null on any failure — caller
/// falls back to `glyphFor`'s Unicode glyph.
fn fileIconWidget(allocator: std.mem.Allocator, fi: *const core.store.FileInfo) ?*c.GtkWidget {
    const px: c_int = 24;

    if (fi.is_dir) {
        const im = c.gtk_image_new_from_icon_name("folder", c.GTK_ICON_SIZE_DND) orelse return null;
        c.gtk_image_set_pixel_size(@ptrCast(im), px);
        c.gtk_widget_set_halign(im, c.GTK_ALIGN_CENTER);
        c.gtk_widget_set_size_request(im, 28, -1);
        addClass(im, "cct-icon");
        return im;
    }

    const base_z = allocator.dupeZ(u8, fi.base) catch return null;
    defer allocator.free(base_z);

    var uncertain: c.gboolean = 0;
    const content_type = c.g_content_type_guess(base_z.ptr, null, 0, &uncertain) orelse return null;
    defer c.g_free(content_type);

    const gicon = c.g_content_type_get_icon(content_type) orelse return null;
    defer c.g_object_unref(gicon);

    const im = c.gtk_image_new_from_gicon(gicon, c.GTK_ICON_SIZE_DND) orelse return null;
    c.gtk_image_set_pixel_size(@ptrCast(im), px);
    c.gtk_widget_set_halign(im, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_size_request(im, 28, -1);
    addClass(im, "cct-icon");
    return im;
}

/// Returns a small Unicode glyph chosen by file kind / extension.
fn glyphFor(fi: *const core.store.FileInfo) [:0]const u8 {
    if (fi.is_app) return "✦";
    if (fi.is_dir) return "📁";

    const dot = std.mem.lastIndexOfScalar(u8, fi.path, '.') orelse return "·";
    var buf: [16]u8 = undefined;
    const ext_raw = fi.path[dot..];
    if (ext_raw.len > buf.len) return "·";
    const ext = std.ascii.lowerString(buf[0..ext_raw.len], ext_raw);

    const code_exts = [_][]const u8{ ".go", ".py", ".js", ".ts", ".tsx", ".rb", ".rs", ".java", ".c", ".cpp", ".h", ".hpp", ".php" };
    for (code_exts) |e| if (std.mem.eql(u8, e, ext)) return "⟨⟩";
    const text_exts = [_][]const u8{ ".md", ".txt", ".rst" };
    for (text_exts) |e| if (std.mem.eql(u8, e, ext)) return "≡";
    const img_exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg" };
    for (img_exts) |e| if (std.mem.eql(u8, e, ext)) return "▣";
    if (std.mem.eql(u8, ext, ".pdf")) return "▤";
    const archive_exts = [_][]const u8{ ".zip", ".tar", ".gz", ".bz2", ".xz", ".7z", ".rar" };
    for (archive_exts) |e| if (std.mem.eql(u8, e, ext)) return "▢";
    const media_exts = [_][]const u8{ ".mp3", ".wav", ".flac", ".mp4", ".mkv", ".mov", ".webm" };
    for (media_exts) |e| if (std.mem.eql(u8, e, ext)) return "▶";
    return "·";
}

/// Returns the row's trailing kind tag ("Application" / "Folder" / an
/// uppercased extension like "PDF", or "File" with none) — writes into
/// `buf` and returns a slice of it, since the extension case needs to be
/// transformed rather than returned as a static literal like `glyphFor`.
fn kindLabelFor(buf: *[16]u8, fi: *const core.store.FileInfo) []const u8 {
    if (fi.is_app) return "Application";
    if (fi.is_dir) return "Folder";
    const dot = std.mem.lastIndexOfScalar(u8, fi.path, '.') orelse return "File";
    const ext_raw = fi.path[dot + 1 ..];
    if (ext_raw.len == 0 or ext_raw.len > buf.len) return "File";
    return std.ascii.upperString(buf[0..ext_raw.len], ext_raw);
}

fn buildRow(allocator: std.mem.Allocator, r: core.search.Result) *c.GtkWidget {
    const row = c.gtk_list_box_row_new() orelse @panic("gtk_list_box_row_new failed");
    const hbox = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0) orelse @panic("gtk_box_new failed");

    // Icon precedence: real .desktop app icon > themed file-type icon
    // (matches the desktop's actual file associations) > Unicode glyph
    // (last resort — only reached if GIO's content-type lookup itself
    // fails, not just "unknown extension", since it classifies by mime
    // type rather than a fixed extension list).
    if (appIconWidget(allocator, &r.file)) |icon_w| {
        c.gtk_box_pack_start(@ptrCast(hbox), icon_w, GFALSE, GFALSE, 0);
    } else if (fileIconWidget(allocator, &r.file)) |icon_w| {
        c.gtk_box_pack_start(@ptrCast(hbox), icon_w, GFALSE, GFALSE, 0);
    } else {
        const glyph = glyphFor(&r.file);
        if (c.gtk_label_new(glyph.ptr)) |icon| {
            c.gtk_widget_set_halign(icon, c.GTK_ALIGN_CENTER);
            c.gtk_widget_set_size_request(icon, 28, -1);
            addClass(icon, "cct-icon");
            c.gtk_box_pack_start(@ptrCast(hbox), icon, GFALSE, GFALSE, 0);
        }
    }

    const vbox = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0) orelse @panic("gtk_box_new failed");

    const label_z = if (r.file.is_dir)
        std.fmt.allocPrintZ(allocator, "{s}/", .{r.file.base}) catch null
    else
        allocator.dupeZ(u8, r.file.base) catch null;
    if (label_z) |lz| {
        defer allocator.free(lz);
        if (c.gtk_label_new(lz.ptr)) |base_lbl| {
            c.gtk_widget_set_halign(base_lbl, c.GTK_ALIGN_START);
            addClass(base_lbl, "cct-base");
            c.gtk_box_pack_start(@ptrCast(vbox), base_lbl, GFALSE, GFALSE, 0);
        }
    }

    const dir = std.fs.path.dirname(r.file.path) orelse "/";
    if (allocator.dupeZ(u8, dir) catch null) |dir_z| {
        defer allocator.free(dir_z);
        if (c.gtk_label_new(dir_z.ptr)) |path_lbl| {
            c.gtk_widget_set_halign(path_lbl, c.GTK_ALIGN_START);
            c.gtk_label_set_ellipsize(@ptrCast(path_lbl), c.PANGO_ELLIPSIZE_END);
            addClass(path_lbl, "cct-path");
            c.gtk_box_pack_start(@ptrCast(vbox), path_lbl, GFALSE, GFALSE, 0);
        }
    }

    c.gtk_box_pack_start(@ptrCast(hbox), vbox, GTRUE, GTRUE, 0);

    // Right-aligned kind tag ("Application" / "Folder" / "PDF" / ...) —
    // a small muted chip on the trailing edge of the row is a
    // long-standing Raycast convention for showing an item's type at a
    // glance without needing to read the path.
    var kind_buf: [16]u8 = undefined;
    const kind = kindLabelFor(&kind_buf, &r.file);
    if (allocator.dupeZ(u8, kind) catch null) |kind_z| {
        defer allocator.free(kind_z);
        if (c.gtk_label_new(kind_z.ptr)) |kind_lbl| {
            c.gtk_widget_set_halign(kind_lbl, c.GTK_ALIGN_END);
            addClass(kind_lbl, "cct-kind");
            c.gtk_box_pack_end(@ptrCast(hbox), kind_lbl, GFALSE, GFALSE, 0);
        }
    }

    c.gtk_container_add(@ptrCast(row), hbox);
    return row;
}

fn connect(instance: anytype, signal: [:0]const u8, handler: anytype, data: *App) void {
    _ = c.g_signal_connect_data(@ptrCast(instance), signal.ptr, @ptrCast(handler), @ptrCast(data), null, 0);
}

fn appFromData(user_data: c.gpointer) *App {
    return @ptrCast(@alignCast(user_data.?));
}

fn onChangedCb(editable: ?*c.GtkEditable, user_data: c.gpointer) callconv(.C) void {
    _ = editable;
    appFromData(user_data).onChanged();
}

fn onActivateCb(entry: ?*c.GtkEntry, user_data: c.gpointer) callconv(.C) void {
    _ = entry;
    appFromData(user_data).onActivate();
}

// `event` is typed as an opaque pointer rather than `?*c.GdkEvent`: the C
// union `GdkEvent` embeds `GdkEventKey` by value, and GdkEventKey
// translates as opaque (see the hand-declared struct above) — Zig can't
// even name a type that embeds an opaque value inline, so referencing
// `c.GdkEvent` anywhere (even just as a pointer type here, never
// dereferenced) fails to compile. We never read this parameter, so an
// untyped pointer is both sufficient and sidesteps the issue entirely.
fn onIconPressCb(entry: ?*c.GtkEntry, icon_pos: c.GtkEntryIconPosition, event: ?*anyopaque, user_data: c.gpointer) callconv(.C) void {
    _ = entry;
    _ = event;
    if (icon_pos != c.GTK_ENTRY_ICON_SECONDARY) return;
    appFromData(user_data).openSettings();
}

fn onRowActivatedCb(box: ?*c.GtkListBox, row: ?*c.GtkListBoxRow, user_data: c.gpointer) callconv(.C) void {
    _ = box;
    appFromData(user_data).onRowActivated(row orelse return);
}

fn onKeyCb(widget: ?*c.GtkWidget, event: ?*GdkEventKey, user_data: c.gpointer) callconv(.C) c.gboolean {
    _ = widget;
    return appFromData(user_data).onKey(event orelse return GFALSE);
}

fn onDestroyCb(widget: ?*c.GtkWidget, user_data: c.gpointer) callconv(.C) void {
    _ = widget;
    appFromData(user_data).quitOrHide();
}

fn onFocusInCb(widget: ?*c.GtkWidget, event: ?*c.GdkEventFocus, user_data: c.gpointer) callconv(.C) c.gboolean {
    _ = widget;
    _ = event;
    appFromData(user_data).has_focus = true;
    return GFALSE;
}

fn onFocusOutCb(widget: ?*c.GtkWidget, event: ?*c.GdkEventFocus, user_data: c.gpointer) callconv(.C) c.gboolean {
    _ = widget;
    _ = event;
    const app = appFromData(user_data);
    const had_focus = app.has_focus;
    app.has_focus = false;
    if (had_focus) app.quitOrHide();
    return GFALSE;
}

fn debounceTimeoutCb(user_data: c.gpointer) callconv(.C) c.gboolean {
    const app = appFromData(user_data);
    app.pending = 0;
    app.runQuery();
    return GFALSE; // one-shot, matches Go's TimeoutAdd closure returning false
}

/// Creates the App and builds the window (calls gtk_init). Caller owns
/// the returned pointer — free with `App.deinit` once no other thread
/// can still be touching it (see `App.deinit`'s doc comment).
pub fn newApp(allocator: std.mem.Allocator, cfg: *core.config.Config, ix: *core.index.Index) !*App {
    var argc: c_int = 0;
    c.gtk_init(&argc, null);

    const self = try allocator.create(App);
    errdefer allocator.destroy(self);
    self.* = .{
        .allocator = allocator,
        .cfg = cfg,
        .ix = ix,
        .win = undefined,
        .entry = undefined,
        .list = undefined,
        .scrolled = undefined,
        .sep_top = undefined,
        .hint_sep = undefined,
        .hint_bar = undefined,
    };
    try self.build();
    return self;
}

pub fn run(allocator: std.mem.Allocator, cfg: *core.config.Config, ix: *core.index.Index) !void {
    const app = try newApp(allocator, cfg, ix);
    defer app.deinit();
    app.show();
    app.mainLoop();
}

const t = std.testing;

test "glyphFor picks glyph by extension" {
    const store = core.store;
    var fi = store.FileInfo{ .path = @constCast("notes/todo.md"), .base = @constCast("todo.md") };
    try t.expectEqualStrings("≡", glyphFor(&fi));
    fi.path = @constCast("src/main.go");
    try t.expectEqualStrings("⟨⟩", glyphFor(&fi));
    fi.path = @constCast("archive.zip");
    try t.expectEqualStrings("▢", glyphFor(&fi));
    fi.path = @constCast("unknownfile");
    try t.expectEqualStrings("·", glyphFor(&fi));
    fi.is_dir = true;
    try t.expectEqualStrings("📁", glyphFor(&fi));
    fi.is_dir = false;
    fi.is_app = true;
    try t.expectEqualStrings("✦", glyphFor(&fi));
}
