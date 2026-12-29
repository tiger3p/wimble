//! BM25 passage ranking over document term frequencies and Unicode scalar lengths.
const std = @import("std");
pub const Parameters = struct {
    k1: f32 = 1.2,
    b: f32 = 0.75,
    pivot: f32 = 87,
    pub fn validate(self: Parameters) !void {
        if (!std.math.isFinite(self.k1) or self.k1 < 0 or self.k1 > 1_000_000 or !std.math.isFinite(self.b) or self.b < 0 or self.b > 1 or !std.math.isFinite(self.pivot) or self.pivot <= 1 or self.pivot > 1_000_000_000) return error.InvalidQuery;
    }
    pub fn weight(self: Parameters, content_length: u32, document_term_frequency: u32) f32 {
        const docs: f32 = 1 + @as(f32, @floatFromInt(content_length)) / self.pivot;
        const logarithm: f32 = @floatCast(@log(1 + (@as(f64, docs) + 0.5) / (@as(f64, @floatFromInt(document_term_frequency)) + 0.5)));
        return (self.k1 + 1) * logarithm;
    }
    pub fn tf(self: Parameters, frequency: u32, length: u32) f32 {
        const length_norm = self.k1 * ((1 - self.b) + self.b * (@as(f32, @floatFromInt(length)) / self.pivot));
        const freq: f32 = @floatFromInt(frequency);
        return freq / (freq + length_norm);
    }
    pub fn norm(self: Parameters, start: u32) f32 {
        const argument: f32 = self.pivot + @as(f32, @floatFromInt(start));
        const logarithm: f32 = @floatCast(@log(@as(f64, argument)));
        return 1 + 1 / logarithm;
    }
};
pub const Term = struct { passage_frequency: u32, document_term_frequency: u32 };
pub fn score(parameters: Parameters, content_length: u32, start: u32, length: u32, terms: []const Term) f32 {
    var result: f64 = 0;
    for (terms) |term| if (term.passage_frequency != 0) {
        result += parameters.tf(term.passage_frequency, length) * parameters.weight(content_length, term.document_term_frequency);
    };
    return @floatCast(result * parameters.norm(start));
}

test "passage score independent formulas ranking and constraints" {
    const fixed = Parameters{ .k1 = 0, .b = 0, .pivot = 4 };
    try fixed.validate();
    // With k1=0, one matched term has tf=1. Content=4 and document tf=1
    // yield log(8/3), with a start-zero multiplier of 1+1/log(4).
    const expected: f32 = @floatCast(@log(@as(f64, 8) / 3) * (1 + 1 / @log(@as(f64, 4))));
    try std.testing.expectApproxEqAbs(expected, score(fixed, 4, 0, 1, &.{.{ .passage_frequency = 1, .document_term_frequency = 1 }}), 0.000001);
    try std.testing.expectEqual(@as(f32, 0), score(fixed, 4, 0, 1, &.{.{ .passage_frequency = 0, .document_term_frequency = 1 }}));
    const defaults = Parameters{};
    try defaults.validate();
    try std.testing.expect(defaults.weight(1000, 1) > defaults.weight(1000, 10));
    try std.testing.expect(defaults.tf(1, 10) > defaults.tf(1, 100));
    try std.testing.expect(defaults.tf(2, 10) > defaults.tf(1, 10));
    try std.testing.expect(defaults.norm(0) > defaults.norm(100));
    try std.testing.expectError(error.InvalidQuery, (Parameters{ .k1 = -1 }).validate());
    try std.testing.expectError(error.InvalidQuery, (Parameters{ .b = 1.1 }).validate());
    try std.testing.expectError(error.InvalidQuery, (Parameters{ .pivot = 1 }).validate());
    try std.testing.expectError(error.InvalidQuery, (Parameters{ .pivot = std.math.inf(f32) }).validate());
}
