//! Bytewise dictionary order over borrowed keys. References also identify the
//! posting or frequency associated with a key, independently of sorted order.
const std = @import("std");

fn prefixOf(text: []const u8) u32 {
    if (text.len >= 4) return std.mem.readInt(u32, text[0..4], .big);
    var prefix: [4]u8 = @splat(0);
    @memcpy(prefix[0..text.len], text);
    return std.mem.readInt(u32, &prefix, .big);
}

pub const Ref = struct {
    prefix: u32,
    index: u32,

    fn less(keys: []const []const u8, lhs: Ref, rhs: Ref) bool {
        if (lhs.prefix != rhs.prefix) return lhs.prefix < rhs.prefix;
        const l = keys[lhs.index];
        const r = keys[rhs.index];
        return suffixLess(l, r);
    }
};

fn suffixLess(l: []const u8, r: []const u8) bool {
    if (@min(l.len, r.len) <= 4) return l.len < r.len;
    return std.mem.order(u8, l[4..], r[4..]) == .lt;
}

// Partition large dictionaries by bytes already present in the references.
// Four digits bound the recursion. Once a bucket has at most as many keys as
// histogram bins, direct comparison avoids another complete histogram.
fn sortPrefix(refs: []Ref, keys: []const []const u8, shift: u5) void {
    const bins = 1 << @bitSizeOf(u8);
    if (refs.len <= bins) {
        std.sort.pdq(Ref, refs, keys, Ref.less);
        return;
    }
    var ends: [bins]usize = @splat(0);
    for (refs) |ref| ends[@as(u8, @truncate(ref.prefix >> shift))] += 1;
    var next: [bins]usize = undefined;
    var total: usize = 0;
    for (&next, &ends) |*start, *end| {
        start.* = total;
        total += end.*;
        end.* = total;
    }
    var start: usize = 0;
    for (ends, 0..) |end, bin| {
        while (next[bin] < end) {
            const idx = next[bin];
            const digit: u8 = @truncate(refs[idx].prefix >> shift);
            if (digit == bin) {
                next[bin] += 1;
            } else {
                std.mem.swap(Ref, &refs[idx], &refs[next[digit]]);
                next[digit] += 1;
            }
        }
        if (end - start > 1) {
            const bucket = refs[start..end];
            if (shift == 0) std.sort.pdq(Ref, bucket, keys, Ref.less) else sortPrefix(bucket, keys, shift - 8);
        }
        start = end;
    }
}

/// The caller owns the reference array. Keys stay borrowed only during sorting.
pub fn create(a: std.mem.Allocator, keys: []const []const u8) ![]Ref {
    if (keys.len > std.math.maxInt(u32)) return error.TooManyTokens;
    const refs = try a.alloc(Ref, keys.len);
    sortInto(refs, keys);
    return refs;
}

/// The caller has reserved one reference per key before entering its seal.
pub fn sortInto(refs: []Ref, keys: []const []const u8) void {
    std.debug.assert(refs.len == keys.len and keys.len <= std.math.maxInt(u32));
    for (refs, keys, 0..) |*ref, key, i| ref.* = .{ .prefix = prefixOf(key), .index = @intCast(i) };
    sortPrefix(refs, keys, 24);
}

test "dictionary order handles zero padding binary prefixes and equal keys" {
    const keys = [_][]const u8{ "abcd\xff", "a\x00", "abcd", "abcde", "abcd\x00", "a", "\xff", "", "\x00", "a", "한국" };
    const refs = try create(std.testing.allocator, &keys);
    defer std.testing.allocator.free(refs);
    var seen: [keys.len]bool = @splat(false);
    for (refs, 0..) |ref, i| {
        try std.testing.expect(!seen[ref.index]);
        seen[ref.index] = true;
        if (i != 0) try std.testing.expect(std.mem.order(u8, keys[refs[i - 1].index], keys[ref.index]) != .gt);
    }
}

test "dictionary prefix partitions preserve permutation and suffix order" {
    var bytes: [2048][8]u8 = undefined;
    var keys: [bytes.len][]const u8 = undefined;
    var prng = std.Random.DefaultPrng.init(613);
    const random = prng.random();
    for (&bytes, &keys, 0..) |*key, *slice, i| {
        random.bytes(key);
        if (i % 3 != 0) @memcpy(key[0..4], "same");
        slice.* = key[0..if (i % 7 == 0) i % 5 else key.len];
    }
    const refs = try create(std.testing.allocator, &keys);
    defer std.testing.allocator.free(refs);
    var seen: [keys.len]bool = @splat(false);
    for (refs, 0..) |ref, i| {
        try std.testing.expect(!seen[ref.index]);
        seen[ref.index] = true;
        if (i != 0) try std.testing.expect(std.mem.order(u8, keys[refs[i - 1].index], keys[ref.index]) != .gt);
    }
}
