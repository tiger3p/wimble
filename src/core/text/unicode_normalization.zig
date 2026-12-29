//! Version-pinned Unicode 16 normalization. No locale or case-folding behavior.
const data = @import("data/unicode_normalization_data.zig");

const std = @import("std");

pub const Form = enum { nfc, nfd, nfkc, nfkd };
pub const Options = struct { max_scalars: usize = 4 * 1024 * 1024, max_bytes: usize = 16 * 1024 * 1024 };
fn combining(cp: u21) u8 {
    var lo: usize = 0;
    var hi = data.combining.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (data.combining[mid][0] < cp) lo = mid + 1 else hi = mid;
    }
    return if (lo < data.combining.len and data.combining[lo][0] == cp) @intCast(data.combining[lo][1]) else 0;
}
fn append(a: std.mem.Allocator, list: *std.ArrayList(u21), cp: u21, limit: usize) !void {
    if (list.items.len >= limit) return error.NormalizationTooLarge;
    try list.append(a, cp);
}
fn decompose(a: std.mem.Allocator, list: *std.ArrayList(u21), cp: u21, compat: bool, limit: usize) error{ OutOfMemory, NormalizationTooLarge }!void {
    if (cp >= 0xac00 and cp < 0xac00 + 11172) {
        const s = cp - 0xac00;
        try append(a, list, 0x1100 + s / 588, limit);
        try append(a, list, 0x1161 + (s % 588) / 28, limit);
        if (s % 28 != 0) try append(a, list, 0x11a7 + s % 28, limit);
        return;
    }
    var lo: usize = 0;
    var hi = data.decompositions.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (data.decompositions[mid].cp < cp) lo = mid + 1 else hi = mid;
    }
    if (lo < data.decompositions.len and data.decompositions[lo].cp == cp) {
        const d = data.decompositions[lo];
        if (compat or !d.compatibility) {
            for (data.scalars[d.offset..][0..d.len]) |child| try decompose(a, list, child, compat, limit);
            return;
        }
    }
    try append(a, list, cp, limit);
}
fn composite(first: u21, second: u21) ?u21 {
    if (first >= 0x1100 and first < 0x1100 + 19 and second >= 0x1161 and second < 0x1161 + 21)
        return 0xac00 + ((first - 0x1100) * 21 + (second - 0x1161)) * 28;
    if (first >= 0xac00 and first < 0xac00 + 11172 and (first - 0xac00) % 28 == 0 and second > 0x11a7 and second < 0x11a7 + 28)
        return first + second - 0x11a7;
    var lo: usize = 0;
    var hi = data.compositions.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const p = data.compositions[mid];
        if (p[0] < first or (p[0] == first and p[1] < second)) lo = mid + 1 else hi = mid;
    }
    if (lo < data.compositions.len) {
        const p = data.compositions[lo];
        if (p[0] == first and p[1] == second) return p[2];
    }
    return null;
}
/// Owned UTF-8 result. Limits fail explicitly; results are never silently truncated.
pub fn normalize(a: std.mem.Allocator, input: []const u8, form: Form, options: Options) ![]u8 {
    if (input.len > options.max_bytes) return error.NormalizationTooLarge;
    const view = std.unicode.Utf8View.init(input) catch return error.InvalidUtf8;
    var scalars: std.ArrayList(u21) = .empty;
    defer scalars.deinit(a);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| try decompose(a, &scalars, cp, form == .nfkc or form == .nfkd, options.max_scalars);
    // Stable counting sort each non-starter run: avoids quadratic combining-mark input.
    var scratch: std.ArrayList(u21) = .empty;
    defer scratch.deinit(a);
    var i: usize = 0;
    while (i < scalars.items.len) {
        if (combining(scalars.items[i]) == 0) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < scalars.items.len and combining(scalars.items[i]) != 0) : (i += 1) {}
        const run = scalars.items[start..i];
        if (run.len < 2) continue;
        try scratch.resize(a, run.len);
        var counts = @as([256]usize, @splat(0));
        for (run) |cp| counts[combining(cp)] += 1;
        var sum: usize = 0;
        for (&counts) |*count| {
            const n = count.*;
            count.* = sum;
            sum += n;
        }
        for (run) |cp| {
            const c = combining(cp);
            scratch.items[counts[c]] = cp;
            counts[c] += 1;
        }
        @memcpy(run, scratch.items);
    }
    if ((form == .nfc or form == .nfkc) and scalars.items.len > 0) {
        var starter: ?usize = null;
        var last_class: u8 = 0;
        var count: usize = 0;
        for (scalars.items) |cp| {
            const c = combining(cp);
            if (starter) |s| {
                if (last_class == 0 or last_class < c) {
                    if (composite(scalars.items[s], cp)) |joined| {
                        scalars.items[s] = joined;
                        continue;
                    }
                }
            }
            if (c == 0) starter = count;
            scalars.items[count] = cp;
            count += 1;
            last_class = c;
        }
        scalars.items.len = count;
    }
    var bytes: usize = 0;
    for (scalars.items) |cp| {
        bytes = std.math.add(usize, bytes, std.unicode.utf8CodepointSequenceLength(cp) catch unreachable) catch return error.NormalizationTooLarge;
        if (bytes > options.max_bytes) return error.NormalizationTooLarge;
    }
    const result = try a.alloc(u8, bytes);
    var offset: usize = 0;
    for (scalars.items) |cp| {
        var encoded: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &encoded) catch unreachable;
        @memcpy(result[offset..][0..n], encoded[0..n]);
        offset += n;
    }
    return result;
}

test "Unicode normalization canonical compatibility Hangul blocking and limits" {
    const a = std.testing.allocator;
    const cases = [_]struct { input: []const u8, form: Form, expected: []const u8 }{
        .{ .input = "e\u{301}", .form = .nfc, .expected = "é" },
        .{ .input = "é", .form = .nfd, .expected = "e\u{301}" },
        .{ .input = "각", .form = .nfd, .expected = "각" },
        .{ .input = "각", .form = .nfc, .expected = "각" },
        .{ .input = "Ａﬃ①", .form = .nfkc, .expected = "Affi1" },
        .{ .input = "Ａﬃ①", .form = .nfc, .expected = "Ａﬃ①" },
        .{ .input = "a\u{315}\u{300}", .form = .nfc, .expected = "à\u{315}" },
        .{ .input = "A\u{305}\u{301}", .form = .nfc, .expected = "A\u{305}\u{301}" },
        .{ .input = "\u{301}\u{327}", .form = .nfd, .expected = "\u{327}\u{301}" },
        .{ .input = "\u{344}", .form = .nfc, .expected = "\u{308}\u{301}" },
    };
    for (cases) |c| {
        const result = try normalize(a, c.input, c.form, .{});
        defer a.free(result);
        try std.testing.expectEqualStrings(c.expected, result);
    }
    try std.testing.expectError(error.InvalidUtf8, normalize(a, "\xff", .nfc, .{}));
    try std.testing.expectError(error.NormalizationTooLarge, normalize(a, "ﬃ", .nfkd, .{ .max_scalars = 2 }));
    try std.testing.expectError(error.NormalizationTooLarge, normalize(a, "é", .nfd, .{ .max_bytes = 2 }));
}
