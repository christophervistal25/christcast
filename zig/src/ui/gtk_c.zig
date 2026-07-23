//! Single shared @cImport of the GTK/GDK/GIO headers. Every file that
//! needs to pass GTK widget pointers between each other (window.zig,
//! settings.zig) must import `c` from *here*, not write its own
//! `@cImport` block — each `@cImport` invocation produces its own
//! distinct set of types even for identical headers, so e.g.
//! window.zig's `*GtkWidget` and a second, separately-@cImport'd
//! `*GtkWidget` are NOT interchangeable to Zig's type checker, despite
//! being structurally identical C types.
pub const c = @cImport({
    @cInclude("gtk/gtk.h");
    @cInclude("gdk/gdkx.h");
    @cInclude("gio/gio.h");
});
