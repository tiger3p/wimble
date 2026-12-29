//! Unicode 16.0 simple lowercase. No locale, context, case folding or normalization.
const unicode_lower_data_mod = @import("data/unicode_lower_data.zig");

const std = @import("std");
const pairs = unicode_lower_data_mod.pairs;
pub fn scalar(cp: u21) u21 {
    var lo: usize = 0;
    var hi: usize = pairs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (pairs[mid][0] < cp) lo = mid + 1 else hi = mid;
    }
    return if (lo < pairs.len and pairs[lo][0] == cp) pairs[lo][1] else cp;
}
/// Maximum UTF-8 byte length after Unicode 16.0 simple lowercase.
/// Only U+023A (Ⱥ -> ⱥ) and U+023E (Ⱦ -> ⱦ) expand in UTF-8 (2 bytes -> 3 bytes),
/// so output never exceeds `len + len / 2` bytes.
pub fn maxEncodedLen(len: usize) error{OutOfMemory}!usize {
    return std.math.add(usize, len, len / 2) catch return error.OutOfMemory;
}
/// Caller reserves `maxEncodedLen(input.len)` bytes (a scalar can grow from two to three bytes).
/// Input and output must not overlap.
/// Invalid bytes pass through; document/query validation owns the UTF-8 error contract.
pub fn into(input: []const u8, output: []u8, include_ascii: bool) []u8 {
    var i: usize = 0;
    var n: usize = 0;
    while (i < input.len) {
        const len = std.unicode.utf8ByteSequenceLength(input[i]) catch 0;
        const cp = if (len > 0 and len <= input.len - i) std.unicode.utf8Decode(input[i..][0..len]) catch null else null;
        if (cp) |value| {
            const mapped = if (include_ascii or value >= 128) scalar(value) else value;
            var encoded: [4]u8 = undefined;
            const written = std.unicode.utf8Encode(mapped, &encoded) catch unreachable;
            @memcpy(output[n..][0..written], encoded[0..written]);
            n += written;
            i += len;
        } else {
            output[n] = input[i];
            n += 1;
            i += 1;
        }
    }
    return output[0..n];
}
pub fn alloc(a: std.mem.Allocator, input: []const u8, include_ascii: bool) ![]u8 {
    const capacity = try maxEncodedLen(input.len);
    const buffer = try a.alloc(u8, capacity);
    defer a.free(buffer);
    return a.dupe(u8, into(input, buffer, include_ascii));
}
test "Unicode simple lowercase growth special cases and mapping invariants" {
    const a = std.testing.allocator;
    const text = try alloc(a, "ÄΣİȺẞ𐐀", true);
    defer a.free(text);
    try std.testing.expectEqualStrings("äσiⱥß𐐨", text);
    for (pairs, 0..) |pair, i| {
        if (i > 0) try std.testing.expect(pairs[i - 1][0] < pair[0]);
        try std.testing.expectEqual(pair[1], scalar(pair[0]));
        try std.testing.expectEqual(pair[1], scalar(pair[1]));
        const in_len: usize = std.unicode.utf8CodepointSequenceLength(pair[0]) catch unreachable;
        const out_len: usize = std.unicode.utf8CodepointSequenceLength(pair[1]) catch unreachable;
        try std.testing.expect(out_len <= in_len + in_len / 2);
    }
    var exact: [3]u8 = undefined;
    try std.testing.expectEqualStrings("ⱥ", into("Ⱥ", &exact, true));
    var ascii: [1]u8 = undefined;
    try std.testing.expectEqualStrings("A", into("A", &ascii, false));
    try std.testing.expectEqualStrings("a", into("A", &ascii, true));
    var invalid: [2]u8 = undefined;
    try std.testing.expectEqualSlices(u8, "\xff\xc0", into("\xff\xc0", &invalid, true));
    var empty: [0]u8 = .{};
    try std.testing.expectEqualStrings("", into("", &empty, true));
}
