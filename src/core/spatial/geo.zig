//! Quantized WGS84 point values and bounded point/geometry predicates.
const execution = @import("../runtime/execution.zig");
const math = @import("math.zig");

const std = @import("std");

const A = std.mem.Allocator;
const lat_scale: f64 = 4294967296.0 / 180.0;
const lon_scale: f64 = 4294967296.0 / 360.0;
const lat_unit: f64 = 1.0 / lat_scale;
const lon_unit: f64 = 1.0 / lon_scale;
pub const Point = struct { lat: f64, lon: f64 };
pub const Box = struct { field: u16, min_lat: f64, max_lat: f64, min_lon: f64, max_lon: f64 };
pub const Distance = struct { field: u16, lat: f64, lon: f64, radius: f64 };
pub const Ring = []const Point;
pub const Polygon = struct { shell: Ring, holes: []const Ring = &.{} };
pub const Polygons = struct { field: u16, polygons: []const Polygon };
pub fn check(point: Point) !void {
    if (!std.math.isFinite(point.lat) or !std.math.isFinite(point.lon) or point.lat < -90 or point.lat > 90 or point.lon < -180 or point.lon > 180) return error.InvalidGeo;
}
fn axis(input: f64, unit: f64, maximum: f64, ceiling: bool) i32 {
    // Both closed coordinate endpoints belong to the existing signed32 grid.
    // Clamp the upper endpoint to its last representable cell before conversion.
    std.debug.assert(input >= -maximum and input <= maximum);
    const scaled = input / unit;
    const rounded = if (ceiling) @ceil(scaled) else @floor(scaled);
    return @intFromFloat(@min(@as(f64, std.math.maxInt(i32)), @max(@as(f64, std.math.minInt(i32)), rounded)));
}
fn encodeAxis(bytes: *[4]u8, value: i32) void {
    std.mem.writeInt(u32, bytes, @as(u32, @bitCast(value)) ^ 0x80000000, .big);
}
pub fn encode(point: Point) ![8]u8 {
    try check(point);
    var bytes: [8]u8 = undefined;
    encodeAxis(bytes[0..4], axis(point.lat, lat_unit, 90, false));
    encodeAxis(bytes[4..8], axis(point.lon, lon_unit, 180, false));
    return bytes;
}
pub fn decode(bytes: []const u8) Point {
    std.debug.assert(bytes.len == 8);
    const latitude: i32 = @bitCast(std.mem.readInt(u32, bytes[0..4], .big) ^ 0x80000000);
    const longitude: i32 = @bitCast(std.mem.readInt(u32, bytes[4..8], .big) ^ 0x80000000);
    return .{ .lat = @as(f64, @floatFromInt(latitude)) * lat_unit, .lon = @as(f64, @floatFromInt(longitude)) * lon_unit };
}
pub fn encodeText(a: A, text: []const u8) ![]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{ .parse_numbers = false }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidGeo;
    defer parsed.deinit();
    if (parsed.value != .array or parsed.value.array.items.len != 2) return error.InvalidGeo;
    var coords: [2]f64 = undefined;
    for (parsed.value.array.items, &coords) |item, *v| {
        if (item != .number_string) return error.InvalidGeo;
        v.* = std.fmt.parseFloat(f64, item.number_string) catch return error.InvalidGeo;
    }
    return a.dupe(u8, &(try encode(.{ .lat = coords[0], .lon = coords[1] })));
}
pub const Boxes = struct {
    low: [2][8]u8 = undefined,
    high: [2][8]u8 = undefined,
    len: usize = 0,
};
pub fn boxes(query: Box) !Boxes {
    try check(.{ .lat = query.min_lat, .lon = query.min_lon });
    try check(.{ .lat = query.max_lat, .lon = query.max_lon });
    var result = Boxes{};
    if (query.min_lat > query.max_lat or query.min_lat == 90 or (query.min_lon == 180 and query.max_lon == 180)) return result;
    const min_lon = if (query.min_lon == 180 and query.max_lon < 180) @as(f64, -180) else query.min_lon;
    var low: [8]u8 = undefined;
    var high: [8]u8 = undefined;
    encodeAxis(low[0..4], axis(query.min_lat, lat_unit, 90, true));
    encodeAxis(low[4..8], axis(min_lon, lon_unit, 180, true));
    encodeAxis(high[0..4], axis(query.max_lat, lat_unit, 90, false));
    encodeAxis(high[4..8], axis(query.max_lon, lon_unit, 180, false));
    if (std.mem.order(u8, low[0..4], high[0..4]) == .gt) return result;
    if (min_lon <= query.max_lon) {
        if (std.mem.order(u8, low[4..8], high[4..8]) == .gt) return result;
        result.low[0] = low;
        result.high[0] = high;
        result.len = 1;
    } else {
        result.low = .{ low, low };
        result.high = .{ high, high };
        encodeAxis(result.high[0][4..8], std.math.maxInt(i32));
        encodeAxis(result.low[1][4..8], std.math.minInt(i32));
        result.len = 2;
    }
    return result;
}
pub fn distanceBounds(query: Distance) !Box {
    try check(.{ .lat = query.lat, .lon = query.lon });
    if (!std.math.isFinite(query.radius) or query.radius < 0) return error.InvalidGeo;
    const rad = math.radians_per_degree;
    // Keep a conservative candidate box; the final distance uses the caller radius.
    const angle = (query.radius + 1) / math.earth_radius_meters;
    if (angle >= std.math.pi) return .{ .field = query.field, .min_lat = -90, .max_lat = 90, .min_lon = -180, .max_lon = 180 };
    const latitude = query.lat * rad;
    const min_lat = @max(-90, (latitude - angle) / rad);
    const max_lat = @min(90, (latitude + angle) / rad);
    if (min_lat <= -90 or max_lat >= 90) return .{ .field = query.field, .min_lat = min_lat, .max_lat = max_lat, .min_lon = -180, .max_lon = 180 };
    const spread = std.math.asin(@min(1, @sin(angle) / @cos(latitude))) / rad;
    var min_lon = query.lon - spread;
    var max_lon = query.lon + spread;
    if (min_lon < -180) min_lon += 360;
    if (max_lon > 180) max_lon -= 360;
    return .{ .field = query.field, .min_lat = min_lat, .max_lat = max_lat, .min_lon = min_lon, .max_lon = max_lon };
}
pub fn ringCheck(ring: Ring, vertices: *usize) !void {
    if (ring.len < 4) return error.InvalidGeo;
    if (ring.len > 65_536 -| vertices.*) return error.QueryTooComplex;
    vertices.* += ring.len;
    if (ring[0].lat != ring[ring.len - 1].lat or ring[0].lon != ring[ring.len - 1].lon) return error.InvalidGeo;
    for (ring) |point| {
        try execution.charge(1);
        try check(point);
    }
}
pub fn validate(query: Polygons) !void {
    if (query.polygons.len == 0) return error.InvalidGeo;
    if (query.polygons.len > 1024) return error.QueryTooComplex;
    var vertices: usize = 0;
    for (query.polygons) |polygon| {
        try ringCheck(polygon.shell, &vertices);
        if (polygon.holes.len > 1024) return error.QueryTooComplex;
        for (polygon.holes) |hole| try ringCheck(hole, &vertices);
    }
}
pub fn polygonBounds(field: u16, polygon: Polygon) Box {
    var result = Box{ .field = field, .min_lat = 90, .max_lat = -90, .min_lon = 180, .max_lon = -180 };
    for (polygon.shell) |point| {
        result.min_lat = @min(result.min_lat, point.lat);
        result.max_lat = @max(result.max_lat, point.lat);
        result.min_lon = @min(result.min_lon, point.lon);
        result.max_lon = @max(result.max_lon, point.lon);
    }
    return result;
}
fn inRing(point: Point, ring: Ring) !bool {
    @setFloatMode(.strict);
    var inside = false;
    for (ring[0 .. ring.len - 1], ring[1..]) |a, b| {
        try execution.charge(1);
        if (point.lat >= @min(a.lat, b.lat) and point.lat <= @max(a.lat, b.lat) and point.lon >= @min(a.lon, b.lon) and point.lon <= @max(a.lon, b.lon)) {
            const first = (b.lon - a.lon) * (point.lat - a.lat);
            const second = (point.lon - a.lon) * (b.lat - a.lat);
            if (first == second) return true;
        }
        if ((a.lat > point.lat) != (b.lat > point.lat)) {
            const intersection = (b.lon - a.lon) * (point.lat - a.lat) / (b.lat - a.lat) + a.lon;
            if (point.lon < intersection) inside = !inside;
        }
    }
    return inside;
}
pub fn contains(query: Polygons, point: Point) !bool {
    for (query.polygons) |polygon| {
        if (!try inRing(point, polygon.shell)) continue;
        var in_hole = false;
        for (polygon.holes) |hole| if (try inRing(point, hole)) {
            in_hole = true;
            break;
        };
        if (!in_hole) return true;
    }
    return false;
}
pub fn within(query: Distance, point: Point) bool {
    // Compare the same meter value exposed by distance sources. Inverting the
    // radius into a floating key can round down at an inclusive boundary.
    return math.distance(point.lat, point.lon, query.lat, query.lon) <= query.radius;
}
