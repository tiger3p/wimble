//! Unicode 16 default full case folding. No locale overrides or implicit normalization.
const unicode_casefold_data_mod = @import("data/unicode_casefold_data.zig");

const std = @import("std");
const entries = unicode_casefold_data_mod.entries;

fn mapped(cp: u21) ?[]const u8 {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (entries[mid].cp < cp) lo = mid + 1 else hi = mid;
    }
    return if (lo < entries.len and entries[lo].cp == cp) entries[lo].text else null;
}

/// Exact-sized owned output, bounded before allocation, including UTF-8 validation.
pub fn fold(a: std.mem.Allocator, input: []const u8, max_bytes: usize) error{ OutOfMemory, InvalidUtf8, NormalizationTooLarge }![]u8 {
    if (input.len > max_bytes) return error.NormalizationTooLarge;
    const view = std.unicode.Utf8View.init(input) catch return error.InvalidUtf8;
    var it = view.iterator();
    var size: usize = 0;
    while (it.nextCodepointSlice()) |part| {
        const cp = std.unicode.utf8Decode(part) catch unreachable;
        const replacement = mapped(cp) orelse part;
        if (replacement.len > max_bytes - size) return error.NormalizationTooLarge;
        size += replacement.len;
    }
    const output = try a.alloc(u8, size);
    it = view.iterator();
    var offset: usize = 0;
    while (it.nextCodepointSlice()) |part| {
        const replacement = mapped(std.unicode.utf8Decode(part) catch unreachable) orelse part;
        @memcpy(output[offset..][0..replacement.len], replacement);
        offset += replacement.len;
    }
    return output;
}

test "full case folding expansions default Turkic behavior and bounded allocation" {
    const a = std.testing.allocator;
    const value = try fold(a, "Straße STRASSE ςΣσ İIı ﬃ Ꭰꭰ", 1024);
    defer a.free(value);
    try std.testing.expectEqualStrings("strasse strasse σσσ i\u{307}iı ffi ᎠᎠ", value);
    const twice = try fold(a, value, 1024);
    defer a.free(twice);
    try std.testing.expectEqualStrings(value, twice);
    try std.testing.expectError(error.InvalidUtf8, fold(a, "\xff", 10));
    try std.testing.expectError(error.NormalizationTooLarge, fold(a, "İ", 2));
    const empty = try fold(a, "", 0);
    defer a.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}
