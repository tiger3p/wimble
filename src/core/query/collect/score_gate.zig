//! Validate borrowed score blocks and select candidates before collector calls.
//! A batch-entry threshold is conservative: collectors must recheck a threshold
//! that rises while consuming the selected candidates.
const field_order_mod = @import("field_order.zig");
const transport = @import("../execute/stream.zig");

const std = @import("std");
const Hit = field_order_mod.Hit;

pub inline fn better(a: Hit, b: Hit) bool {
    if (a.score != b.score) return a.score > b.score;
    if (a.segment_ord != b.segment_ord) return a.segment_ord < b.segment_ord;
    return a.doc_id < b.doc_id;
}

fn compareEight(docs: @Vector(8, u32), scores: @Vector(8, f32), segment: u32, boundary: Hit, comptime before: bool) u8 {
    const limit: @Vector(8, f32) = @splat(boundary.score);
    const strict: u8 = @bitCast(if (before) scores > limit else scores < limit);
    const equal: u8 = @bitCast(scores == limit);
    const address: u8 = if (segment == boundary.segment_ord)
        @bitCast(if (before) docs < @as(@Vector(8, u32), @splat(boundary.doc_id)) else docs > @as(@Vector(8, u32), @splat(boundary.doc_id)))
    else if (if (before) segment < boundary.segment_ord else segment > boundary.segment_ord)
        255
    else
        0;
    return strict | (equal & address);
}

pub fn select(docs: []const u32, scores: []const f32, live: transport.Mask, segment: u32, after: ?Hit, threshold: ?Hit) error{InvalidScore}!transport.Mask {
    std.debug.assert(docs.len == scores.len and docs.len <= transport.capacity);
    std.debug.assert(live & ~transport.fullMask(docs.len) == 0);
    var result: transport.Mask = 0;
    var at: usize = 0;
    while (at < docs.len) : (at += 8) {
        const shift: u7 = @intCast(at);
        var active: u8 = @truncate(live >> shift);
        if (active == 0) continue;
        if (active == 255 and at + 8 <= docs.len) {
            const values: @Vector(8, f32) = scores[at..][0..8].*;
            const finite: u8 = @bitCast(@abs(values) < @as(@Vector(8, f32), @splat(std.math.inf(f32))));
            if (finite != 255) return error.InvalidScore;
            const documents: @Vector(8, u32) = docs[at..][0..8].*;
            if (after) |anchor| active &= compareEight(documents, values, segment, anchor, false);
            if (threshold) |cutoff| active &= compareEight(documents, values, segment, cutoff, true);
            result |= @as(transport.Mask, active) << shift;
        } else {
            // Inactive scores/documents may be uninitialized. Never read them,
            // even merely to mask away their comparison result afterwards.
            while (active != 0) {
                const lane: usize = @ctz(active);
                const slot = at + lane;
                const score = scores[slot];
                if (!std.math.isFinite(score)) return error.InvalidScore;
                const hit = Hit{ .score = score, .segment_ord = segment, .doc_id = docs[slot] };
                const eligible = (if (after) |anchor| better(anchor, hit) else true) and
                    (if (threshold) |cutoff| better(hit, cutoff) else true);
                if (eligible) result |= @as(transport.Mask, 1) << @as(u7, @intCast(slot));
                active &= active - 1;
            }
        }
    }
    return result;
}

/// A score prefix cannot decide ties: suffix keys and document order still can.
/// Validate all visited scores, including those that lose at the prefix.
pub fn selectPrefix(scores: []const f32, live: transport.Mask, descending: bool, threshold: ?f32) error{InvalidScore}!transport.Mask {
    std.debug.assert(scores.len <= transport.capacity and live & ~transport.fullMask(scores.len) == 0);
    var result: transport.Mask = 0;
    var at: usize = 0;
    while (at < scores.len) : (at += 8) {
        const shift: u7 = @intCast(at);
        var active: u8 = @truncate(live >> shift);
        if (active == 255 and at + 8 <= scores.len) {
            const values: @Vector(8, f32) = scores[at..][0..8].*;
            if (!@reduce(.And, @abs(values) < @as(@Vector(8, f32), @splat(std.math.inf(f32))))) return error.InvalidScore;
            if (threshold) |cutoff| {
                const boundary: @Vector(8, f32) = @splat(cutoff);
                active = @bitCast(if (descending) values >= boundary else values <= boundary);
            }
            result |= @as(transport.Mask, active) << shift;
        } else while (active != 0) {
            const slot = at + @as(usize, @ctz(active));
            const score = scores[slot];
            if (!std.math.isFinite(score)) return error.InvalidScore;
            if (threshold == null or (if (descending) score >= threshold.? else score <= threshold.?)) result |= @as(transport.Mask, 1) << @as(u7, @intCast(slot));
            active &= active - 1;
        }
    }
    return result;
}

test "score block gate preserves every tail mask tie cursor and nonfinite rejection" {
    var docs: [128]u32 = undefined;
    var scores: [128]f32 = undefined;
    for (&docs, &scores, 0..) |*doc, *score, i| {
        doc.* = @intCast(i * 37 % 193);
        score.* = @as(f32, @floatFromInt(i % 11)) - 3;
    }
    const boundaries = [_]?Hit{ null, .{ .score = 2, .segment_ord = 1, .doc_id = 50 }, .{ .score = -2, .segment_ord = 0, .doc_id = 0 }, .{ .score = 7, .segment_ord = 2, .doc_id = 190 } };
    for (0..129) |n| for ([_]u32{ 0, 1, 2 }) |segment| for (boundaries) |after| for (boundaries) |threshold| {
        for ([_]transport.Mask{ transport.fullMask(n), transport.fullMask(n) & 0xa5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5 }) |live| {
            var expected: transport.Mask = 0;
            for (0..n) |i| {
                const bit = @as(transport.Mask, 1) << @as(u7, @intCast(i));
                if (live & bit == 0) continue;
                const hit = Hit{ .score = scores[i], .segment_ord = segment, .doc_id = docs[i] };
                if (after) |anchor| if (!better(anchor, hit)) continue;
                if (threshold) |cutoff| if (!better(hit, cutoff)) continue;
                expected |= bit;
            }
            try std.testing.expectEqual(expected, try select(docs[0..n], scores[0..n], live, segment, after, threshold));
        }
    };
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |invalid| {
        scores[7] = invalid;
        try std.testing.expectError(error.InvalidScore, select(docs[0..8], scores[0..8], 255, 0, boundaries[2], boundaries[3]));
        _ = try select(docs[0..8], scores[0..8], 127, 0, null, null);
        try std.testing.expectError(error.InvalidScore, selectPrefix(scores[0..8], 255, true, 100));
        _ = try selectPrefix(scores[0..8], 127, false, -100);
    }
}

test "score prefix gate retains ties across masks tails and both directions" {
    var scores: [128]f32 = undefined;
    for (&scores, 0..) |*score, i| score.* = @as(f32, @floatFromInt(i % 11)) - 3;
    for (0..129) |n| for ([_]bool{ false, true }) |desc| for ([_]?f32{ null, -3, 0, 2, 7 }) |cutoff| {
        for ([_]transport.Mask{ transport.fullMask(n), transport.fullMask(n) & 0xa5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5 }) |live| {
            var expected: transport.Mask = 0;
            for (scores[0..n], 0..) |score, i| {
                const bit = @as(transport.Mask, 1) << @as(u7, @intCast(i));
                if (live & bit == 0) continue;
                if (cutoff) |threshold| {
                    if (desc and score < threshold) continue;
                    if (!desc and score > threshold) continue;
                }
                expected |= bit;
            }
            try std.testing.expectEqual(expected, try selectPrefix(scores[0..n], live, desc, cutoff));
        }
    };
}
