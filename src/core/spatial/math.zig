//! Spherical haversine distance over WGS84 coordinates, using a mean Earth radius.
//! The key is twice the haversine of the central angle, in [0,2].
const std = @import("std");

pub const earth_radius_meters: f64 = 6371008.7714;
pub const radians_per_degree: f64 = std.math.pi / 180.0;
pub const max_distance_meters: f64 = std.math.pi * earth_radius_meters;

pub fn sortKey(lat1: f64, lon1: f64, lat2: f64, lon2: f64) f64 {
    if (!std.math.isFinite(lat1) or !std.math.isFinite(lon1) or !std.math.isFinite(lat2) or !std.math.isFinite(lon2)) return std.math.nan(f64);
    // Use the shortest longitude difference so -180 and +180 are the same meridian.
    var longitude = lon1 - lon2;
    if (longitude > 180) longitude -= 360;
    if (longitude < -180) longitude += 360;
    const latitude_sine = @sin((lat1 - lat2) * radians_per_degree * 0.5);
    const longitude_sine = @sin(longitude * radians_per_degree * 0.5);
    // Longitude has no effect at either exact pole.
    const first_cosine = if (@abs(lat1) == 90) @as(f64, 0) else @cos(lat1 * radians_per_degree);
    const second_cosine = if (@abs(lat2) == 90) @as(f64, 0) else @cos(lat2 * radians_per_degree);
    const haversine = latitude_sine * latitude_sine + first_cosine * second_cosine * longitude_sine * longitude_sine;
    return 2 * @min(@as(f64, 1), @max(@as(f64, 0), haversine));
}
pub fn meters(key: f64) f64 {
    if (std.math.isNan(key)) return std.math.nan(f64);
    const haversine = @min(@as(f64, 1), @max(@as(f64, 0), key * 0.5));
    return earth_radius_meters * 2 * std.math.asin(@sqrt(haversine));
}
pub fn distance(lat1: f64, lon1: f64, lat2: f64, lon2: f64) f64 {
    return meters(sortKey(lat1, lon1, lat2, lon2));
}

test "geo math spherical distances poles antimeridian small angles and radius domain" {
    try std.testing.expectEqual(@as(f64, 0), sortKey(37.5, 127, 37.5, 127));
    try std.testing.expectEqual(@as(f64, 0), distance(0, -180, 0, 180));
    try std.testing.expectEqual(@as(f64, 0), distance(90, -123, 90, 77));
    try std.testing.expectEqual(@as(f64, 0), distance(-90, -123, -90, 77));
    try std.testing.expectApproxEqAbs(max_distance_meters * 0.5, distance(0, 0, 0, 90), 1e-8);
    try std.testing.expectApproxEqAbs(max_distance_meters, distance(-90, 0, 90, 180), 1e-8);
    const tiny = distance(0, 0, 0, 1e-9);
    try std.testing.expect(tiny > 0);
    try std.testing.expectApproxEqAbs(earth_radius_meters * radians_per_degree * 1e-9, tiny, 1e-15);
    for ([_][4]f64{ .{ 89.999999999, -179.999, 89.999999998, 179.999 }, .{ -89.999999999, 179, -89.999999998, -179 }, .{ 0.000000001, 0, -0.000000001, 179.999999999 }, .{ 37.5665, 126.978, -33.8688, 151.2093 } }) |p| {
        const key = sortKey(p[0], p[1], p[2], p[3]);
        try std.testing.expect(std.math.isFinite(key) and key >= 0 and key <= 2);
        try std.testing.expectApproxEqAbs(key, sortKey(p[2], p[3], p[0], p[1]), 1e-15);
        try std.testing.expect(std.math.isFinite(meters(key)));
    }
    try std.testing.expectEqual(@as(f64, 0), meters(-std.math.floatEps(f64)));
    try std.testing.expectEqual(max_distance_meters, meters(2 + std.math.floatEps(f64) * 2));
}
