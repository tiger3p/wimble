//! Pure score fusion shared by local and caller-prepared candidate windows.
//! Population, document identity, retrieval and ownership remain with the caller.
const std = @import("std");
pub fn reciprocalRank(weight: f32, k: f32, rank: usize) f128 {
    return @as(f128, weight) / (@as(f128, k) + @as(f128, @floatFromInt(rank)));
}
pub const Moments = struct {
    mean: f64 = 0,
    aggregate: f64 = 0,
    count: usize = 0,
    pub fn add(self: *Moments, value: f32) void {
        self.count += 1;
        const score: f64 = value;
        const delta = score - self.mean;
        self.mean += delta / @as(f64, @floatFromInt(self.count));
        self.aggregate += delta * (score - self.mean);
    }
    pub fn finish(self: Moments) Distribution {
        return .{ .mean = self.mean, .width = if (self.count < 2) 0 else 6 * @sqrt(self.aggregate / @as(f64, @floatFromInt(self.count - 1))) };
    }
};
pub const Distribution = struct {
    mean: f64,
    width: f64,
    pub fn normalize(self: Distribution, score: f32) f64 {
        return if (self.width == 0) 0.5 else 0.5 + (@as(f64, score) - self.mean) / self.width;
    }
};
test "fusion kernels preserve reciprocal ranks and sample distribution" {
    try std.testing.expectEqual(@as(f128, 0.5), reciprocalRank(2, 3, 1));
    var moments = Moments{};
    moments.add(1);
    try std.testing.expectEqual(@as(f64, 0.5), moments.finish().normalize(1));
    moments.add(3);
    const distribution = moments.finish();
    try std.testing.expectEqual(@as(f64, 2), distribution.mean);
    try std.testing.expectEqual(@as(f64, 0.5), distribution.normalize(2));
    try std.testing.expectApproxEqAbs(@as(f64, 1), distribution.normalize(1) + distribution.normalize(3), 1e-12);
}
