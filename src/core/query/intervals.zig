//! Minimal token intervals with explicit saturation/sigmoid scoring.
//! Span occurrence semantics and BM25 are intentionally separate.
const spans_mod = @import("spans.zig");

const std = @import("std");
pub const Source = spans_mod.Source;
pub const Query = struct {
    field: u16,
    source: Source,
    pivot: f32 = 1,
    exponent: f32 = 1,
    max_work: usize = 1_000_000,
    max_intervals: usize = 100_000,
    max_bytes: usize = 32 * 1024 * 1024,
};
pub fn term(text: []const u8) Source {
    return .{ .term = text };
}
pub fn ordered(children: []const Source) Source {
    return .{ .near = .{ .sources = children, .ordered = true, .slop = std.math.maxInt(u32) } };
}
pub fn unordered(children: []const Source) Source {
    return .{ .near = .{ .sources = children, .ordered = false, .slop = std.math.maxInt(u32) } };
}
pub fn phrase(children: []const Source) Source {
    return .{ .phrase = children };
}
pub fn maxGaps(source: *const Source, gaps: u32) Source {
    return .{ .filter = .{ .source = source, .max_gaps = gaps } };
}
pub fn maxWidth(source: *const Source, width: u32) Source {
    return .{ .filter = .{ .source = source, .max_width = width } };
}
pub fn extend(source: *const Source, before: u32, after: u32) Source {
    return .{ .extend = .{ .source = source, .before = before, .after = after } };
}
pub fn minExtent(source: Source) u32 {
    return switch (source) {
        .positioned => |p| p.positions[p.positions.len - 1] + 1,
        .field_mask => |masked| minExtent(masked.source.*),
        .extend => |v| minExtent(v.source.*) +| v.before +| v.after,
        .none => 0,
        .relation => |relation| minExtent(relation.source.*),
        .term => 1,
        .or_sources => |children| blk: {
            var minimum: u32 = std.math.maxInt(u32);
            for (children) |child| minimum = @min(minimum, minExtent(child));
            break :blk if (children.len == 0) 0 else minimum;
        },
        .near, .phrase => blk: {
            const children = if (source == .near) source.near.sources else source.phrase;
            var total: u64 = 0;
            for (children) |child| total += minExtent(child);
            break :blk @intCast(@min(total, std.math.maxInt(u32)));
        },
        // Lucene RepeatingIntervalsSource reports the child minExtent.
        .repeating => |repeat| minExtent(repeat.source.*),
        .filter => |filter| minExtent(filter.source.*),
        .position_range => |range| minExtent(range.source.*),
        .excluding => |exclude| minExtent(exclude.include.*),
        .containing => |pair| minExtent(pair.big.*),
        .within => |pair| minExtent(pair.little.*),
    };
}
pub fn score(frequency: f32, pivot: f32, exponent: f32) f32 {
    if (frequency <= 0) return 0;
    if (exponent == 1) {
        const sum = frequency + pivot;
        if (std.math.isFinite(sum)) return 1 - pivot / sum;
        return @floatCast(1.0 - @as(f64, pivot) / (@as(f64, frequency) + @as(f64, pivot)));
    }
    const ratio = @as(f64, pivot) / @as(f64, frequency);
    if (ratio == 1.0) return 0.5;
    const r = std.math.pow(f64, ratio, @as(f64, exponent));
    if (std.math.isInf(r)) return 0;
    if (r == 0) return 1;
    return @floatCast(1.0 / (1.0 + r));
}

test "ZS-363 interval score stays finite in [0, 1] for extreme finite positive inputs" {
    const cases = [_][3]f32{
        .{ 1e30, 1e30, 100 },
        .{ 1e-30, 1e-30, 100 },
        .{ 3e38, 3e38, 1 },
        .{ 1e-30, 1e30, 100 },
        .{ 1e30, 1e-30, 100 },
        .{ std.math.floatMax(f32), std.math.floatMin(f32), 2.5 },
        .{ std.math.floatMin(f32), std.math.floatMax(f32), 2.5 },
    };
    for (cases) |c| {
        const s = score(c[0], c[1], c[2]);
        try std.testing.expect(std.math.isFinite(s) and s >= 0 and s <= 1);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), score(1e30, 1e30, 100), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), score(1e-30, 1e-30, 100), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), score(3e38, 3e38, 1), 1e-6);
    try std.testing.expectEqual(@as(f32, 0), score(1e-30, 1e30, 100));
    try std.testing.expectEqual(@as(f32, 1), score(1e30, 1e-30, 100));
}
