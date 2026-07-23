const std = @import("std");

/// Decodes a UTF-8 string into an owned slice of codepoints. Matches Go's
/// `for _, r := range s`: invalid byte sequences are replaced with U+FFFD
/// and decoding advances one byte, rather than failing the whole string —
/// Linux paths are arbitrary byte sequences, not guaranteed valid UTF-8
/// (legacy Latin-1 filenames from old transfers are a realistic case), and
/// this must not fail index build/load/search over one bad name.
pub fn decodeAlloc(allocator: std.mem.Allocator, s: []const u8) ![]u21 {
    var out = std.ArrayList(u21).init(allocator);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try out.append(std.unicode.replacement_character);
            i += 1;
            continue;
        };
        if (i + seq_len > s.len) {
            try out.append(std.unicode.replacement_character);
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + seq_len]) catch {
            try out.append(std.unicode.replacement_character);
            i += 1;
            continue;
        };
        try out.append(cp);
        i += seq_len;
    }
    return out.toOwnedSlice();
}

/// Encodes a slice of codepoints back into an owned UTF-8 string.
pub fn encodeAlloc(allocator: std.mem.Allocator, cps: []const u21) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var buf: [4]u8 = undefined;
    for (cps) |cp| {
        const n = try std.unicode.utf8Encode(cp, &buf);
        try out.appendSlice(buf[0..n]);
    }
    return out.toOwnedSlice();
}

test "decodeAlloc/encodeAlloc round-trip ASCII" {
    const allocator = std.testing.allocator;
    const cps = try decodeAlloc(allocator, "readme");
    defer allocator.free(cps);
    try std.testing.expectEqual(@as(usize, 6), cps.len);
    const back = try encodeAlloc(allocator, cps);
    defer allocator.free(back);
    try std.testing.expectEqualStrings("readme", back);
}

test "decodeAlloc multi-byte UTF-8" {
    const allocator = std.testing.allocator;
    const cps = try decodeAlloc(allocator, "café");
    defer allocator.free(cps);
    // c, a, f, é (single codepoint U+00E9) => 4 codepoints
    try std.testing.expectEqual(@as(usize, 4), cps.len);
    try std.testing.expectEqual(@as(u21, 0x00E9), cps[3]);
}

test "decodeAlloc substitutes U+FFFD for invalid bytes instead of failing" {
    const allocator = std.testing.allocator;
    // "caf" + a lone invalid continuation byte 0xE9 (not a valid UTF-8
    // start byte alone) + ".txt" — a real Linux filename could contain
    // arbitrary bytes like this (e.g. from a legacy Latin-1 transfer).
    const cps = try decodeAlloc(allocator, "caf\xE9.txt");
    defer allocator.free(cps);
    try std.testing.expectEqual(@as(usize, 8), cps.len); // c,a,f,<FFFD>,.,t,x,t
    try std.testing.expectEqual(@as(u21, 'c'), cps[0]);
    try std.testing.expectEqual(@as(u21, 'a'), cps[1]);
    try std.testing.expectEqual(@as(u21, 'f'), cps[2]);
    try std.testing.expectEqual(std.unicode.replacement_character, cps[3]);
    try std.testing.expectEqual(@as(u21, '.'), cps[4]);
}
