//! Immutable field/similarity preparation, shared by all term/segment cursors
//! in one request. Contains no IDF and owns no query results.

const formats = @import("../../storage/formats.zig");

const std = @import("std");

pub const NormTable = struct {
    values: [256]f32,
    /// Proof for all validated u32 posting frequencies, established once.
    finite_denominator: bool,

    pub fn init(self: *NormTable, k1: f32, b: f32, average: f32) void {
        const avg = if (average > 0) average else 1;
        const one_minus_b = 1 - b;
        self.finite_denominator = true;
        const maximum_frequency: f32 = @floatFromInt(std.math.maxInt(u32));
        for (&self.values, 0..) |*value, id| {
            const len: f32 = @floatFromInt(formats.dequantizeLen(@intCast(id)));
            value.* = k1 * (one_minus_b + b * len / avg);
            if (value.* < 0 or !std.math.isFinite(value.* + maximum_frequency)) self.finite_denominator = false;
        }
    }
};

/// Decode the optional per-document norm consistently for scoring and explanation.
pub fn documentLength(norms: []const u8, doc: u32) u32 {
    if (doc >= norms.len) return 1;
    return formats.dequantizeLen(norms[doc]);
}
