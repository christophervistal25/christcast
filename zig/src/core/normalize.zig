const std = @import("std");
const codepoints = @import("codepoints.zig");

/// ASCII + Latin-1 Supplement fast-path case fold. No full Unicode NFC
/// normalization and no full Unicode case-fold table — see design spec
/// (docs/superpowers/specs/2026-07-23-chriscast-zig-core-design.md) for
/// rationale. Codepoints outside these ranges pass through unchanged, so
/// filenames in non-Latin scripts are not case-folded (search still works,
/// just not case-insensitively for those characters).
fn isUpperFast(cp: u21) bool {
    if (cp >= 'A' and cp <= 'Z') return true;
    // Latin-1 Supplement uppercase block, excluding U+00D7 (multiplication sign).
    if (cp >= 0x00C0 and cp <= 0x00DE and cp != 0x00D7) return true;
    return false;
}

fn toLowerFast(cp: u21) u21 {
    if (cp >= 'A' and cp <= 'Z') return cp + 0x20;
    if (cp >= 0x00C0 and cp <= 0x00DE and cp != 0x00D7) return cp + 0x20;
    return cp;
}

/// Fold normalizes to lowercase using the fast-path table above. Used for
/// indexed keys. Caller owns the returned slice.
pub fn fold(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const cps = try codepoints.decodeAlloc(allocator, s);
    defer allocator.free(cps);
    for (cps) |*cp| cp.* = toLowerFast(cp.*);
    return codepoints.encodeAlloc(allocator, cps);
}

pub const SmartCaseQuery = struct {
    /// Always lowercased — used for trie/trigram index lookup.
    lookup_key: []u8,
    /// Original case if input had any uppercase codepoint, otherwise
    /// lowercase. Used by the scorer.
    score_query: []u8,
    case_sensitive: bool,

    pub fn deinit(self: SmartCaseQuery, allocator: std.mem.Allocator) void {
        allocator.free(self.lookup_key);
        // score_query aliases lookup_key when not case-sensitive.
        if (self.case_sensitive) allocator.free(self.score_query);
    }
};

pub fn smartCaseQuery(allocator: std.mem.Allocator, q: []const u8) !SmartCaseQuery {
    const cps = try codepoints.decodeAlloc(allocator, q);
    defer allocator.free(cps);

    var case_sensitive = false;
    for (cps) |cp| {
        if (isUpperFast(cp)) {
            case_sensitive = true;
            break;
        }
    }

    const lookup_key = try fold(allocator, q);
    if (case_sensitive) {
        const score_query = try allocator.dupe(u8, q);
        return .{ .lookup_key = lookup_key, .score_query = score_query, .case_sensitive = true };
    }
    return .{ .lookup_key = lookup_key, .score_query = lookup_key, .case_sensitive = false };
}

test "fold lowercases" {
    const allocator = std.testing.allocator;
    const got = try fold(allocator, "README");
    defer allocator.free(got);
    try std.testing.expectEqualStrings("readme", got);
}

test "smartCaseQuery all lower" {
    const allocator = std.testing.allocator;
    const r = try smartCaseQuery(allocator, "foo");
    defer r.deinit(allocator);
    try std.testing.expectEqualStrings("foo", r.lookup_key);
    try std.testing.expectEqualStrings("foo", r.score_query);
    try std.testing.expect(!r.case_sensitive);
}

test "smartCaseQuery mixed case" {
    const allocator = std.testing.allocator;
    const r = try smartCaseQuery(allocator, "Foo");
    defer r.deinit(allocator);
    try std.testing.expectEqualStrings("foo", r.lookup_key);
    try std.testing.expectEqualStrings("Foo", r.score_query);
    try std.testing.expect(r.case_sensitive);
}

// Known divergence from Go: Go folds via full Unicode NFC, so a precomposed
// "é" (U+00E9) and a decomposed "e"+combining-acute (U+0065 U+0301) fold
// equal. This port has no NFC pass, so they do NOT fold equal here — the
// combining acute (U+0301) is outside the fast-path table and passes
// through unchanged. This is the documented, deliberate limitation from
// the design spec, not a bug.
test "no NFC: composed vs decomposed do not fold equal" {
    const allocator = std.testing.allocator;
    const composed = "caf\u{00E9}"; // café, precomposed é
    const decomposed = "cafe\u{0301}"; // cafe + combining acute
    const a = try fold(allocator, composed);
    defer allocator.free(a);
    const b = try fold(allocator, decomposed);
    defer allocator.free(b);
    try std.testing.expect(!std.mem.eql(u8, a, b));
}
