//! Query-side f32 sparse IDF shared by local and explicit corpus preparation.
const std = @import("std");
pub fn weight(original: f32, documents: u64, frequency: u64) !f32 {
    std.debug.assert(frequency <= documents);
    const n: f32 = @floatFromInt(documents);
    const df: f32 = @floatFromInt(frequency);
    const result = original * @log((n - df + 0.5) / (df + 0.5) + 1.0);
    if (!std.math.isFinite(result)) return error.InvalidVector;
    return result;
}
