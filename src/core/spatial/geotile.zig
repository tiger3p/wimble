//! Web Mercator map-tile projection of stored, quantized geo_point values.
//! This does not cover a line/polygon's intersected tiles or index new geometry.
const geo = @import("geo.zig");
const std = @import("std");

pub const max_precision: u8 = 29;
pub const mercator_latitude: f64 = 85.0511287798066;

pub fn validate(precision: u8) error{InvalidSpatialSource}!void {
    if (precision > max_precision) return error.InvalidSpatialSource;
}

pub const Tile = struct { zoom: u8, x: u32, y: u32 };

/// The source preparation owns precision validation; the mapped row/iterator
/// owns the eight-byte geo encoding proof. No coordinates are normalized here.
/// Longitude -180 belongs to the first column and +180's stored cell to the last.
/// Mercator's polar caps clamp to the first/last row, rather than becoming missing.
pub fn tile(bytes: []const u8, precision: u8) Tile {
    @setFloatMode(.strict);
    std.debug.assert(bytes.len == 8 and precision <= max_precision);
    if (precision == 0) return .{ .zoom = 0, .x = 0, .y = 0 };
    const shift: u5 = @intCast(32 - precision);
    // The biased longitude is already the exact fraction of a world turn.
    // Avoid a floating round trip at high-zoom longitude tile boundaries.
    const x = std.mem.readInt(u32, bytes[4..8], .big) >> shift;
    const count = @as(u32, 1) << @as(u5, @intCast(precision));
    const latitude = geo.decode(bytes).lat;
    const y: u32 = if (latitude >= mercator_latitude) 0 else if (latitude <= -mercator_latitude) count - 1 else blk: {
        const sine = @sin(latitude * (std.math.pi / 180.0));
        const normalized = 0.5 - @log((1.0 + sine) / (1.0 - sine)) / (4.0 * std.math.pi);
        const row = @floor(normalized * @as(f64, @floatFromInt(count)));
        break :blk @intFromFloat(@min(@as(f64, @floatFromInt(count - 1)), @max(0.0, row)));
    };
    return .{ .zoom = precision, .x = x, .y = y };
}

/// The caller's document scratch allocator owns the temporary key. Existing
/// terms/tuple collectors copy only keys that they retain into their own arena.
pub fn key(a: std.mem.Allocator, bytes: []const u8, precision: u8) ![]const u8 {
    const value = tile(bytes, precision);
    return std.fmt.allocPrint(a, "{d}/{d}/{d}", .{ value.zoom, value.x, value.y });
}

test "geotile quantized endpoints Mercator caps and independent map tiles" {
    const Case = struct { point: geo.Point, zoom: u8, expected: Tile };
    // Expected low-zoom cells follow world quadrants. Museum examples are
    // independently published at:
    // https://www.elastic.co/docs/reference/aggregations/search-aggregations-bucket-geotilegrid-aggregation
    const cases = [_]Case{
        .{ .point = .{ .lat = 0, .lon = 0 }, .zoom = 0, .expected = .{ .zoom = 0, .x = 0, .y = 0 } },
        .{ .point = .{ .lat = 90, .lon = 180 }, .zoom = 0, .expected = .{ .zoom = 0, .x = 0, .y = 0 } },
        .{ .point = .{ .lat = -90, .lon = -180 }, .zoom = 0, .expected = .{ .zoom = 0, .x = 0, .y = 0 } },
        .{ .point = .{ .lat = 0, .lon = -180 }, .zoom = 29, .expected = .{ .zoom = 29, .x = 0, .y = 268435456 } },
        .{ .point = .{ .lat = 0, .lon = 180 }, .zoom = 29, .expected = .{ .zoom = 29, .x = 536870911, .y = 268435456 } },
        .{ .point = .{ .lat = 0, .lon = 0 }, .zoom = 29, .expected = .{ .zoom = 29, .x = 268435456, .y = 268435456 } },
        .{ .point = .{ .lat = 90, .lon = 0 }, .zoom = 29, .expected = .{ .zoom = 29, .x = 268435456, .y = 0 } },
        .{ .point = .{ .lat = -90, .lon = 0 }, .zoom = 29, .expected = .{ .zoom = 29, .x = 268435456, .y = 536870911 } },
        .{ .point = .{ .lat = 86, .lon = 0 }, .zoom = 29, .expected = .{ .zoom = 29, .x = 268435456, .y = 0 } },
        .{ .point = .{ .lat = -86, .lon = 0 }, .zoom = 29, .expected = .{ .zoom = 29, .x = 268435456, .y = 536870911 } },
        .{ .point = .{ .lat = 45, .lon = -90 }, .zoom = 1, .expected = .{ .zoom = 1, .x = 0, .y = 0 } },
        .{ .point = .{ .lat = -45, .lon = 90 }, .zoom = 1, .expected = .{ .zoom = 1, .x = 1, .y = 1 } },
        .{ .point = .{ .lat = 52.374081, .lon = 4.912350 }, .zoom = 8, .expected = .{ .zoom = 8, .x = 131, .y = 84 } },
        .{ .point = .{ .lat = 48.861111, .lon = 2.336389 }, .zoom = 8, .expected = .{ .zoom = 8, .x = 129, .y = 88 } },
    };
    for (cases) |case| {
        const bytes = try geo.encode(case.point);
        try std.testing.expectEqual(case.expected, tile(&bytes, case.zoom));
    }
    // Adjacent encoded longitudes straddle an exact high-zoom tile boundary.
    var bytes = try geo.encode(.{ .lat = 0, .lon = 0 });
    std.mem.writeInt(u32, bytes[4..8], 0x7fffffff, .big);
    try std.testing.expectEqual(@as(u32, 268435455), tile(&bytes, 29).x);
    std.mem.writeInt(u32, bytes[4..8], 0x80000007, .big);
    try std.testing.expectEqual(@as(u32, 268435456), tile(&bytes, 29).x);
    std.mem.writeInt(u32, bytes[4..8], 0x80000008, .big);
    try std.testing.expectEqual(@as(u32, 268435457), tile(&bytes, 29).x);
    // One stored latitude step either side of the equator. Row boundaries are
    // north-inclusive and south-exclusive, except for the clamped final row.
    std.mem.writeInt(u32, bytes[0..4], 0x80000001, .big);
    try std.testing.expectEqual(@as(u32, 268435455), tile(&bytes, 29).y);
    std.mem.writeInt(u32, bytes[0..4], 0x7fffffff, .big);
    try std.testing.expectEqual(@as(u32, 268435456), tile(&bytes, 29).y);
    const formatted = try key(std.testing.allocator, &(try geo.encode(.{ .lat = -90, .lon = 180 })), 29);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("29/536870911/536870911", formatted);
    try validate(0);
    try validate(29);
    try std.testing.expectError(error.InvalidSpatialSource, validate(30));
    try std.testing.expectError(error.InvalidSpatialSource, validate(255));
}
