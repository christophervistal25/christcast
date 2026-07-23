const std = @import("std");
const codepoints = @import("codepoints.zig");

// fzf-style scoring constants — direct port of internal/score/score.go.
pub const score_match: i64 = 16;
pub const score_gap_start: i64 = -3;
pub const score_gap_extend: i64 = -1;
pub const bonus_boundary: i64 = 8;
pub const bonus_non_word: i64 = 8;
pub const bonus_camel: i64 = 7;
pub const bonus_consecutive: i64 = 4;
pub const bonus_first_char_multiplier: i64 = 2;

const CharClass = enum { non_word, lower, upper, digit };

fn classOf(cp: u21) CharClass {
    if (cp < 0x80) {
        const c: u8 = @intCast(cp);
        if (c >= 'a' and c <= 'z') return .lower;
        if (c >= 'A' and c <= 'Z') return .upper;
        if (c >= '0' and c <= '9') return .digit;
        return .non_word;
    }
    // Non-ASCII: treat consistently with Go's unicode.IsLower/IsUpper/IsDigit
    // for the Latin-1 supplement range used elsewhere in this port; anything
    // further out is classed non_word (matches Go only for the common case,
    // acceptable given normalize's own ASCII+Latin-1 scope).
    if (cp >= 0x00E0 and cp <= 0x00FE and cp != 0x00F7) return .lower;
    if (cp >= 0x00C0 and cp <= 0x00DE and cp != 0x00D7) return .upper;
    return .non_word;
}

fn bonusFor(prev: CharClass, cur: CharClass) i64 {
    if (prev == .non_word and cur != .non_word) return bonus_boundary;
    if ((prev == .lower and cur == .upper) or (prev != .digit and cur == .digit)) return bonus_camel;
    if (cur == .non_word) return bonus_non_word;
    return 0;
}

/// Runs a greedy fzf v1-style fuzzy match. Returns -1 if pattern codepoints
/// cannot be matched in order. Both inputs should already be folded for
/// case handling by the caller (matches Go's contract).
pub fn match(allocator: std.mem.Allocator, text: []const u8, pattern: []const u8) !i64 {
    if (pattern.len == 0) return 0;

    const tr = try codepoints.decodeAlloc(allocator, text);
    defer allocator.free(tr);
    const pr = try codepoints.decodeAlloc(allocator, pattern);
    defer allocator.free(pr);
    if (pr.len == 0) return 0;

    // Forward scan to find an end index covering all pattern codepoints.
    var pidx: usize = 0;
    var sidx: i64 = -1;
    var eidx: i64 = -1;
    for (tr, 0..) |r, i| {
        if (r == pr[pidx]) {
            if (sidx < 0) sidx = @intCast(i);
            pidx += 1;
            if (pidx == pr.len) {
                eidx = @intCast(i + 1);
                break;
            }
        }
    }
    if (eidx < 0) return -1;

    // Tighten left: scan back from eidx.
    pidx = pr.len - 1;
    var i: i64 = eidx - 1;
    while (i >= sidx) : (i -= 1) {
        const ui: usize = @intCast(i);
        if (tr[ui] == pr[pidx]) {
            if (pidx == 0) {
                sidx = i;
                break;
            }
            pidx -= 1;
        }
    }

    return calc(tr, pr, @intCast(sidx), @intCast(eidx));
}

fn calc(text: []const u21, pattern: []const u21, sidx: usize, eidx: usize) i64 {
    var pidx: usize = 0;
    var score: i64 = 0;
    var in_gap = false;
    var consecutive: i64 = 0;
    var first_bonus: i64 = 0;
    var prev_class: CharClass = .non_word;
    if (sidx > 0) prev_class = classOf(text[sidx - 1]);

    var i: usize = sidx;
    while (i < eidx) : (i += 1) {
        const r = text[i];
        const cls = classOf(r);
        if (pidx < pattern.len and r == pattern[pidx]) {
            score += score_match;
            var b = bonusFor(prev_class, cls);
            if (consecutive == 0) {
                first_bonus = b;
            } else {
                if (b >= bonus_boundary and b > first_bonus) first_bonus = b;
                if (b < first_bonus) b = first_bonus;
                if (bonus_consecutive > b) b = bonus_consecutive;
            }
            if (pidx == 0) {
                score += b * bonus_first_char_multiplier;
            } else {
                score += b;
            }
            in_gap = false;
            consecutive += 1;
            pidx += 1;
        } else {
            if (in_gap) {
                score += score_gap_extend;
            } else {
                score += score_gap_start;
            }
            in_gap = true;
            consecutive = 0;
            first_bonus = 0;
        }
        prev_class = cls;
    }
    return score;
}

const t = std.testing;

test "match basic" {
    const Case = struct { text: []const u8, pat: []const u8, want_match: bool };
    const cases = [_]Case{
        .{ .text = "readme", .pat = "readme", .want_match = true },
        .{ .text = "readme.md", .pat = "readme", .want_match = true },
        .{ .text = "README.md", .pat = "readme", .want_match = false }, // case-sensitive at this layer
        .{ .text = "my_project.go", .pat = "proj", .want_match = true },
        .{ .text = "unrelated", .pat = "xyz", .want_match = false },
    };
    for (cases) |c| {
        const got = try match(t.allocator, c.text, c.pat);
        if (c.want_match) {
            try t.expect(got > 0);
        } else {
            try t.expectEqual(@as(i64, -1), got);
        }
    }
}

test "match prefers boundary" {
    const a = try match(t.allocator, "my_project.go", "proj");
    const b = try match(t.allocator, "subproject_xyz", "proj");
    try t.expect(a > b);
}

// Golden values generated from the live Go implementation
// (internal/score/score.go) via `go run` on a set of tricky cases: camelCase
// boundaries, a full consecutive-match run, multiple single-char gaps, one
// long gap (start + extend), and boundary-vs-no-boundary comparisons.
// Exact score equality here is what proves this port is behaviorally
// identical, not just "matches something > 0".
test "golden values match Go implementation exactly" {
    const Case = struct { text: []const u8, pat: []const u8, want: i64 };
    const cases = [_]Case{
        .{ .text = "myfilename", .pat = "mfn", .want = 56 },
        .{ .text = "aaaa", .pat = "aaaa", .want = 104 },
        .{ .text = "a_b_c_d", .pat = "abcd", .want = 95 },
        .{ .text = "axxxxxxxxxxb", .pat = "ab", .want = 36 },
        .{ .text = "my_project.go", .pat = "proj", .want = 104 },
        .{ .text = "subproject_xyz", .pat = "proj", .want = 76 },
        .{ .text = "readme.md", .pat = "readme", .want = 152 },
    };
    for (cases) |c| {
        const got = try match(t.allocator, c.text, c.pat);
        try t.expectEqual(c.want, got);
    }
}
