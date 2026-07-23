const std = @import("std");
const c = @import("gtk_c.zig").c;
const core = @import("core");

const GTRUE: c.gboolean = 1;
const GFALSE: c.gboolean = 0;

/// Builds and runs a modal settings dialog over `cfg`, letting the user
/// edit the hotkey, scopes, excludes, and scan flags, then writes the
/// result to disk via core.config.save(). Blocks (gtk_dialog_run nests
/// its own main loop) until the user closes it.
///
/// Scope note: a saved hotkey change takes effect on the *next* daemon
/// start, not live — this build doesn't re-grab the X11 hotkey on the
/// fly (hotkey.Listener has no re-grab method yet). This matches how
/// most launchers handle global-hotkey changes and keeps this dialog to
/// a single, well-scoped piece of work rather than also building live
/// hotkey re-registration.
pub fn show(allocator: std.mem.Allocator, cfg: *core.config.Config, parent: *c.GtkWidget) void {
    const dialog = c.gtk_dialog_new() orelse return;
    c.gtk_window_set_title(@ptrCast(dialog), "chriscast Settings");
    c.gtk_window_set_transient_for(@ptrCast(dialog), @ptrCast(parent));
    c.gtk_window_set_modal(@ptrCast(dialog), GTRUE);
    c.gtk_window_set_default_size(@ptrCast(dialog), 480, 440);
    c.gtk_container_set_border_width(@ptrCast(dialog), 8);
    _ = c.gtk_dialog_add_button(@ptrCast(dialog), "Cancel", c.GTK_RESPONSE_CANCEL);
    _ = c.gtk_dialog_add_button(@ptrCast(dialog), "Save", c.GTK_RESPONSE_OK);

    const content = c.gtk_dialog_get_content_area(@ptrCast(dialog)) orelse return;
    const grid = c.gtk_grid_new() orelse return;
    c.gtk_grid_set_row_spacing(@ptrCast(grid), 10);
    c.gtk_grid_set_column_spacing(@ptrCast(grid), 12);
    c.gtk_container_set_border_width(@ptrCast(grid), 12);
    c.gtk_widget_set_hexpand(grid, GTRUE);
    c.gtk_container_add(@ptrCast(content), grid);

    var row: c_int = 0;

    const hotkey_entry = addEntryRow(grid, &row, "Hotkey", cfg.hotkey, "e.g. ctrl+space");
    const hotkey_hint = c.gtk_label_new("Applies on next daemon restart.");
    c.gtk_widget_set_halign(hotkey_hint, c.GTK_ALIGN_START);
    c.gtk_style_context_add_class(c.gtk_widget_get_style_context(hotkey_hint), "dim-label");
    c.gtk_grid_attach(@ptrCast(grid), hotkey_hint, 1, row, 1, 1);
    row += 1;

    const scopes_joined = joinLines(allocator, scopePaths(cfg)) catch null;
    defer if (scopes_joined) |s| allocator.free(s);
    const scopes_view = addTextViewRow(grid, &row, "Scopes\n(one path\nper line)", scopes_joined orelse "");

    const excludes_joined = joinComma(allocator, excludeStrs(cfg)) catch null;
    defer if (excludes_joined) |s| allocator.free(s);
    const excludes_entry = addEntryRow(grid, &row, "Excludes (comma-separated)", excludes_joined orelse "", "node_modules, .git, ...");

    const max_results_label = c.gtk_label_new("Max results");
    c.gtk_widget_set_halign(max_results_label, c.GTK_ALIGN_START);
    c.gtk_grid_attach(@ptrCast(grid), max_results_label, 0, row, 1, 1);
    const max_results_spin = c.gtk_spin_button_new_with_range(1, 1000, 1) orelse return;
    c.gtk_spin_button_set_value(@ptrCast(max_results_spin), @floatFromInt(cfg.max_results));
    c.gtk_widget_set_hexpand(max_results_spin, GTRUE);
    c.gtk_grid_attach(@ptrCast(grid), max_results_spin, 1, row, 1, 1);
    row += 1;

    const follow_symlinks_check = c.gtk_check_button_new_with_label("Follow symlinks") orelse return;
    c.gtk_toggle_button_set_active(@ptrCast(follow_symlinks_check), if (cfg.follow_symlinks) GTRUE else GFALSE);
    c.gtk_grid_attach(@ptrCast(grid), follow_symlinks_check, 0, row, 2, 1);
    row += 1;

    const include_hidden_check = c.gtk_check_button_new_with_label("Include hidden files") orelse return;
    c.gtk_toggle_button_set_active(@ptrCast(include_hidden_check), if (cfg.include_hidden) GTRUE else GFALSE);
    c.gtk_grid_attach(@ptrCast(grid), include_hidden_check, 0, row, 2, 1);
    row += 1;

    const cross_device_check = c.gtk_check_button_new_with_label("Cross filesystem boundaries") orelse return;
    c.gtk_toggle_button_set_active(@ptrCast(cross_device_check), if (cfg.cross_device) GTRUE else GFALSE);
    c.gtk_grid_attach(@ptrCast(grid), cross_device_check, 0, row, 2, 1);
    row += 1;

    const restart_hint = c.gtk_label_new("Scope/flag changes apply on the next `chriscast-core index` (or daemon restart).");
    c.gtk_widget_set_halign(restart_hint, c.GTK_ALIGN_START);
    c.gtk_label_set_line_wrap(@ptrCast(restart_hint), GTRUE);
    c.gtk_style_context_add_class(c.gtk_widget_get_style_context(restart_hint), "dim-label");
    c.gtk_grid_attach(@ptrCast(grid), restart_hint, 0, row, 2, 1);

    c.gtk_widget_show_all(dialog);
    const response = c.gtk_dialog_run(@ptrCast(dialog));
    if (response == c.GTK_RESPONSE_OK) {
        applyAndSave(allocator, cfg, hotkey_entry, scopes_view, excludes_entry, max_results_spin, follow_symlinks_check, include_hidden_check, cross_device_check);
    }
    c.gtk_widget_destroy(@ptrCast(dialog));
}

fn addEntryRow(grid: *c.GtkWidget, row: *c_int, label_text: [:0]const u8, initial: []const u8, placeholder: [:0]const u8) *c.GtkWidget {
    const label = c.gtk_label_new(label_text.ptr);
    c.gtk_widget_set_halign(label, c.GTK_ALIGN_START);
    c.gtk_grid_attach(@ptrCast(grid), label, 0, row.*, 1, 1);

    const entry = c.gtk_entry_new().?;
    c.gtk_entry_set_placeholder_text(@ptrCast(entry), placeholder.ptr);
    if (std.heap.c_allocator.dupeZ(u8, initial) catch null) |z| {
        defer std.heap.c_allocator.free(z);
        c.gtk_entry_set_text(@ptrCast(entry), z.ptr);
    }
    c.gtk_widget_set_hexpand(entry, GTRUE);
    c.gtk_grid_attach(@ptrCast(grid), entry, 1, row.*, 1, 1);
    row.* += 1;
    return entry;
}

fn addTextViewRow(grid: *c.GtkWidget, row: *c_int, label_text: [:0]const u8, initial: []const u8) *c.GtkWidget {
    const label = c.gtk_label_new(label_text.ptr);
    c.gtk_widget_set_halign(label, c.GTK_ALIGN_START);
    c.gtk_widget_set_valign(label, c.GTK_ALIGN_START);
    c.gtk_grid_attach(@ptrCast(grid), label, 0, row.*, 1, 1);

    const scrolled = c.gtk_scrolled_window_new(null, null).?;
    c.gtk_widget_set_size_request(scrolled, -1, 90);
    c.gtk_scrolled_window_set_policy(@ptrCast(scrolled), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    const view = c.gtk_text_view_new().?;
    const buf = c.gtk_text_view_get_buffer(@ptrCast(view));
    if (std.heap.c_allocator.dupeZ(u8, initial) catch null) |z| {
        defer std.heap.c_allocator.free(z);
        c.gtk_text_buffer_set_text(buf, z.ptr, @intCast(initial.len));
    }
    c.gtk_container_add(@ptrCast(scrolled), view);
    c.gtk_widget_set_hexpand(scrolled, GTRUE);
    c.gtk_grid_attach(@ptrCast(grid), scrolled, 1, row.*, 1, 1);
    row.* += 1;
    return view;
}

fn scopePaths(cfg: *const core.config.Config) []const core.config.Scope {
    return cfg.scopes.items;
}

fn excludeStrs(cfg: *const core.config.Config) []const []const u8 {
    return cfg.excludes.items;
}

fn joinLines(allocator: std.mem.Allocator, scopes: []const core.config.Scope) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    for (scopes, 0..) |s, i| {
        if (i > 0) try out.append('\n');
        try out.appendSlice(s.path);
    }
    return out.toOwnedSlice();
}

fn joinComma(allocator: std.mem.Allocator, items: []const []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    for (items, 0..) |it, i| {
        if (i > 0) try out.appendSlice(", ");
        try out.appendSlice(it);
    }
    return out.toOwnedSlice();
}

/// Reads every field back out of the dialog's widgets, applies them to
/// `cfg` (via config.parseInto, reusing its existing tested field-owning
/// logic instead of hand-rolling new setters), and persists to disk.
fn applyAndSave(
    allocator: std.mem.Allocator,
    cfg: *core.config.Config,
    hotkey_entry: *c.GtkWidget,
    scopes_view: *c.GtkWidget,
    excludes_entry: *c.GtkWidget,
    max_results_spin: *c.GtkWidget,
    follow_symlinks_check: *c.GtkWidget,
    include_hidden_check: *c.GtkWidget,
    cross_device_check: *c.GtkWidget,
) void {
    var toml = std.ArrayList(u8).init(allocator);
    defer toml.deinit();
    const w = toml.writer();

    const hotkey_text = std.mem.span(c.gtk_entry_get_text(@ptrCast(hotkey_entry)));
    w.writeAll("hotkey = ") catch return;
    core.config.writeQuoted(w, hotkey_text) catch return;
    w.writeAll("\n") catch return;

    const excludes_text = std.mem.span(c.gtk_entry_get_text(@ptrCast(excludes_entry)));
    w.writeAll("excludes = [") catch return;
    var it = std.mem.splitScalar(u8, excludes_text, ',');
    var first = true;
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len == 0) continue;
        if (!first) w.writeAll(", ") catch return;
        first = false;
        core.config.writeQuoted(w, trimmed) catch return;
    }
    w.writeAll("]\n") catch return;

    const follow_symlinks = c.gtk_toggle_button_get_active(@ptrCast(follow_symlinks_check)) != 0;
    const include_hidden = c.gtk_toggle_button_get_active(@ptrCast(include_hidden_check)) != 0;
    const cross_device = c.gtk_toggle_button_get_active(@ptrCast(cross_device_check)) != 0;
    w.print("follow_symlinks = {}\n", .{follow_symlinks}) catch return;
    w.print("include_hidden = {}\n", .{include_hidden}) catch return;
    w.print("cross_device = {}\n", .{cross_device}) catch return;

    const max_results = c.gtk_spin_button_get_value_as_int(@ptrCast(max_results_spin));
    w.print("max_results = {d}\n", .{max_results}) catch return;

    const buf = c.gtk_text_view_get_buffer(@ptrCast(scopes_view));
    var start: c.GtkTextIter = undefined;
    var end: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_start_iter(buf, &start);
    c.gtk_text_buffer_get_end_iter(buf, &end);
    const scopes_text_c = c.gtk_text_buffer_get_text(buf, &start, &end, GFALSE);
    defer if (scopes_text_c != null) c.g_free(scopes_text_c);
    if (scopes_text_c) |st| {
        var lit = std.mem.splitScalar(u8, std.mem.span(st), '\n');
        while (lit.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            w.writeAll("\n[[scopes]]\n  path = ") catch return;
            core.config.writeQuoted(w, trimmed) catch return;
            w.writeAll("\n") catch return;
        }
    }

    // parseInto's `[[scopes]]` handling only appends (excludes replaces
    // itself internally when the `excludes = [...]` key is parsed, but
    // scopes has no equivalent clear) — without this, re-opening
    // settings and saving again would duplicate every existing scope.
    cfg.clearScopes();
    core.config.parseInto(allocator, toml.items, cfg) catch |err| {
        std.log.warn("settings: apply: {}", .{err});
        return;
    };
    core.config.save(allocator, cfg) catch |err| {
        std.log.warn("settings: save: {}", .{err});
    };
}
