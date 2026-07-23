//! Styling for the overlay window. Started as a direct port of Go's
//! internal/ui/css.go; since diverged deliberately to track Raycast's
//! actual visual language more closely (search-field icon, footer
//! branding, icon badges, larger corner radius) — see the design spec
//! for what changed and why.
pub const style_css =
    \\/* Outer window is transparent so rounded corners reveal the desktop
    \\   instead of the compositor-default black square. */
    \\window.cct-overlay {
    \\    background-color: transparent;
    \\    font-family: -apple-system, "SF Pro Display", "Inter", "Segoe UI", "Cantarell", sans-serif;
    \\    color: #f5f5f7;
    \\}
    \\/* Inner content box paints the actual rounded surface. Tried a
    \\   slight alpha here to hint at Raycast's frosted-glass vibrancy;
    \\   reverted — without real compositor backdrop-blur, flat alpha just
    \\   lets arbitrary desktop content show through and hurts legibility
    \\   (confirmed via screenshot: footer text became nearly unreadable
    \\   against a dark background behind it) for no real visual gain.
    \\   Solid is the more faithful trade-off without blur support. */
    \\/* Margin leaves transparent space inside the (larger than the visible
    \\   box) GTK window for the shadow/glow below to actually render into
    \\   — GTK clips drawing to a widget's own allocated box, so without
    \\   this the shadow would just get cut off at the box's edge. See
    \\   shadow_margin in window.zig, which sizes the real window to
    \\   content + 2*margin so this isn't clipped. */
    \\window.cct-overlay > box {
    \\    background-color: #18181b;
    \\    border: 1px solid rgba(255, 255, 255, 0.08);
    \\    border-radius: 14px;
    \\    margin: 24px;
    \\    box-shadow:
    \\        0 20px 60px rgba(0, 0, 0, 0.55),
    \\        0 0 40px rgba(10, 132, 255, 0.12);
    \\}
    \\window.cct-overlay decoration {
    \\    background-color: transparent;
    \\    box-shadow: none;
    \\    border: none;
    \\}
    \\
    \\entry.cct-entry {
    \\    background-color: transparent;
    \\    background-image: none;
    \\    color: #f5f5f7;
    \\    border: none;
    \\    border-image: none;
    \\    box-shadow: none;
    \\    outline: none;
    \\    padding: 14px 18px;
    \\    min-height: 50px;
    \\    font-size: 17px;
    \\    font-weight: 400;
    \\    caret-color: #f5f5f7;
    \\    font-family: -apple-system, "SF Pro Display", "Inter", "Segoe UI", "Cantarell", sans-serif;
    \\}
    \\entry.cct-entry:focus {
    \\    outline: none;
    \\    box-shadow: none;
    \\    border: none;
    \\}
    \\entry.cct-entry selection {
    \\    background-color: #0a84ff;
    \\    color: #ffffff;
    \\}
    \\entry.cct-entry placeholder {
    \\    color: #8e8e93;
    \\}
    \\/* Leading search-glass icon inside the field, Raycast's signature
    \\   search-bar treatment. */
    \\entry.cct-entry image {
    \\    color: #6e6e73;
    \\    margin-right: 4px;
    \\}
    \\
    \\separator.cct-sep {
    \\    background-color: rgba(255, 255, 255, 0.08);
    \\    min-height: 1px;
    \\    margin: 0;
    \\    padding: 0;
    \\    border: none;
    \\}
    \\
    \\list.cct-list {
    \\    background-color: transparent;
    \\    color: #f5f5f7;
    \\    padding: 6px 8px;
    \\}
    \\list.cct-list row {
    \\    padding: 6px 10px;
    \\    min-height: 40px;
    \\    border-radius: 8px;
    \\    margin: 1px 0;
    \\    background-color: transparent;
    \\    color: #f5f5f7;
    \\}
    \\list.cct-list row:hover {
    \\    background-color: rgba(255, 255, 255, 0.06);
    \\}
    \\list.cct-list row:selected,
    \\list.cct-list row:selected:focus {
    \\    background-color: #0a84ff;
    \\    color: #ffffff;
    \\}
    \\
    \\/* Icon slot to the left of each row. Real app icons (loaded pixbufs)
    \\   render as-is; the glyph fallback (a plain label when no app icon
    \\   is available) gets a tinted rounded-square "badge" background so
    \\   it still reads as an icon rather than a stray character —
    \\   Raycast's app icons are always full squares/squircles, never bare
    \\   glyphs floating on the row background. */
    \\label.cct-icon {
    \\    background-color: rgba(255, 255, 255, 0.06);
    \\    border-radius: 7px;
    \\    font-size: 15px;
    \\    min-width: 22px;
    \\    min-height: 22px;
    \\}
    \\list.cct-list row:selected label.cct-icon {
    \\    background-color: rgba(255, 255, 255, 0.16);
    \\}
    \\
    \\label.cct-base {
    \\    font-size: 14px;
    \\    font-weight: 500;
    \\    color: #f5f5f7;
    \\}
    \\label.cct-path {
    \\    font-size: 12px;
    \\    font-weight: 400;
    \\    color: #8e8e93;
    \\}
    \\/* Trailing type chip ("Application" / "Folder" / "PDF" / ...) —
    \\   Raycast shows this on the far right of every row. */
    \\label.cct-kind {
    \\    font-size: 11px;
    \\    font-weight: 400;
    \\    color: #8e8e93;
    \\    margin-left: 10px;
    \\}
    \\list.cct-list row:selected label.cct-kind {
    \\    color: rgba(255, 255, 255, 0.85);
    \\}
    \\list.cct-list row:selected label.cct-base {
    \\    color: #ffffff;
    \\}
    \\list.cct-list row:selected label.cct-path {
    \\    color: #ffffff;
    \\}
    \\
    \\label.cct-empty {
    \\    color: #8e8e93;
    \\    font-size: 13px;
    \\    padding: 24px;
    \\}
    \\
    \\box.cct-hint-bar,
    \\.cct-hint-bar {
    \\    background-color: rgba(255, 255, 255, 0.03);
    \\    border-top: 1px solid rgba(255, 255, 255, 0.08);
    \\    min-height: 36px;
    \\    padding: 6px 12px;
    \\}
    \\
    \\/* Bottom-left app identity — every Raycast surface anchors an
    \\   icon+name in this corner, with contextual actions on the right
    \\   (already handled by .cct-hint below). */
    \\label.cct-brand,
    \\.cct-brand {
    \\    color: #8e8e93;
    \\    font-size: 12px;
    \\    font-weight: 500;
    \\}
    \\
    \\label.cct-hint,
    \\.cct-hint {
    \\    color: #8e8e93;
    \\    font-size: 12px;
    \\    margin: 0 6px;
    \\}
    \\label.cct-hint .key,
    \\.cct-hint .key {
    \\    font-family: "SF Mono", "JetBrains Mono", "Menlo", "Consolas", monospace;
    \\    color: #f5f5f7;
    \\    background-color: rgba(255, 255, 255, 0.1);
    \\    padding: 1px 6px;
    \\    border-radius: 4px;
    \\    margin-right: 4px;
    \\    font-size: 11px;
    \\}
    \\
;
