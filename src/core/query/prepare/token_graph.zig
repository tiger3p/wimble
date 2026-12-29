//! Bounded finite-path compilation for analyzed phrase token graphs.
//! All returned storage belongs to the caller arena, including copied term bytes.
const analysis = @import("../../analysis/analyzer.zig");
const search = @import("../model.zig");
const graph = @import("../../analysis/graph.zig");
const execution_mod = @import("../../runtime/execution.zig");

const std = @import("std");

const Token = analysis.PositionedToken;

pub const Limits = graph.Limits;
pub const Flat = graph.Flat;
pub const flatten = graph.flatten;
const chargeWork = graph.chargeWork;

const Frame = struct { vertex: u32, next: usize = 0, depth: usize, query_pos: u32 };

/// Position length is a graph edge, not a required document distance.
/// A selected long edge occupies one phrase position. Real uncovered holes remain gaps.
pub fn phrase(arena: std.mem.Allocator, field: u16, tokens: []const Token, slop: u32, limits: Limits) !search.Node {
    if (tokens.len == 0) return .match_none;
    if (tokens.len > limits.max_tokens or limits.max_paths == 0) return error.QueryTooComplex;
    try execution_mod.charge(0);
    var terminal: u32 = 0;
    for (tokens, 0..) |token, i| {
        if (token.position_length == 0 or (i > 0 and token.pos < tokens[i - 1].pos)) return error.InvalidTokenGraph;
        terminal = @max(terminal, std.math.add(u32, token.pos, token.position_length) catch return error.InvalidTokenGraph);
    }
    // Scratch is independent of the result arena and always reclaimed.
    const frames = try arena.alloc(Frame, tokens.len + 1);
    defer arena.free(frames);
    const path = try arena.alloc(usize, tokens.len);
    defer arena.free(path);
    const positions = try arena.alloc(u32, tokens.len);
    defer arena.free(positions);
    var nodes: std.ArrayList(search.Node) = .empty;
    var count: usize = 1;
    frames[0] = .{ .vertex = tokens[0].pos, .depth = 0, .query_pos = 0 };
    var work: usize = 0;
    defer if (limits.work_counter) |counter| {
        counter.* += work;
    };
    var bytes: usize = 0;
    while (count > 0) {
        try chargeWork(&work, limits.max_work, 1);
        const frame = &frames[count - 1];
        if (frame.vertex == terminal) {
            if (nodes.items.len >= limits.max_paths) return error.QueryTooComplex;
            var required = std.math.mul(usize, frame.depth, @sizeOf([]const u8) + @sizeOf(u32)) catch return error.QueryTooComplex;
            for (path[0..frame.depth]) |id| required = std.math.add(usize, required, tokens[id].text.len) catch return error.QueryTooComplex;
            required = std.math.add(usize, required, @sizeOf(search.Node)) catch return error.QueryTooComplex;
            if (required > limits.max_bytes - bytes) return error.QueryTooComplex;
            bytes += required;
            const terms = try arena.alloc([]const u8, frame.depth);
            for (terms, path[0..frame.depth]) |*term, id| term.* = try arena.dupe(u8, tokens[id].text);
            const node: search.Node = if (terms.len == 1)
                .{ .term = .{ .field = field, .term = terms[0] } }
            else
                .{ .phrase = .{ .field = field, .terms = terms, .positions = try arena.dupe(u32, positions[0..frame.depth]), .slop = slop } };
            try nodes.append(arena, node);
            count -= 1;
            continue;
        }
        var chosen: ?usize = null;
        while (frame.next < tokens.len) {
            try chargeWork(&work, limits.max_work, 1);
            const i = frame.next;
            frame.next += 1;
            if (tokens[i].pos > frame.vertex) break;
            if (tokens[i].pos == frame.vertex) {
                chosen = i;
                break;
            }
        }
        if (chosen) |id| {
            path[frame.depth] = id;
            positions[frame.depth] = frame.query_pos;
            frames[count] = .{
                .vertex = tokens[id].pos + tokens[id].position_length,
                .next = lowerBound(tokens, tokens[id].pos + tokens[id].position_length),
                .depth = frame.depth + 1,
                .query_pos = std.math.add(u32, frame.query_pos, 1) catch return error.InvalidTokenGraph,
            };
            count += 1;
            continue;
        }
        // No outgoing edge: only globally uncovered positions are stop-word holes.
        // Do not connect a dead branch through the middle of a different long edge.
        const first = lowerBound(tokens, frame.vertex);
        if (first < tokens.len and tokens[first].pos == frame.vertex) {
            count -= 1;
            continue;
        }
        var next_vertex = terminal;
        var covered = false;
        var outgoing = false;
        for (tokens) |token| {
            try chargeWork(&work, limits.max_work, 1);
            if (token.pos == frame.vertex) outgoing = true;
            if (token.pos < frame.vertex and token.pos + token.position_length > frame.vertex) covered = true;
            if (token.pos > frame.vertex) next_vertex = @min(next_vertex, token.pos);
        }
        if (!outgoing and !covered and next_vertex < terminal) {
            frame.query_pos = std.math.add(u32, frame.query_pos, next_vertex - frame.vertex) catch return error.InvalidTokenGraph;
            frame.vertex = next_vertex;
            frame.next = lowerBound(tokens, next_vertex);
        } else count -= 1;
    }
    if (nodes.items.len == 0) return .match_none;
    if (nodes.items.len == 1) return nodes.items[0];
    return .{ .boolean = .{ .shoulds = try nodes.toOwnedSlice(arena) } };
}

fn lowerBound(tokens: []const Token, position: u32) usize {
    var lo: usize = 0;
    var hi = tokens.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (tokens[mid].pos < position) lo = mid + 1 else hi = mid;
    }
    return lo;
}

test "token graph preserves synonym paths holes and resource limits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const tokens = [_]Token{
        .{ .text = "ny", .pos = 0, .position_length = 2, .start = 0, .end = 8 },
        .{ .text = "new", .pos = 0, .start = 0, .end = 3 },
        .{ .text = "york", .pos = 1, .start = 4, .end = 8 },
        .{ .text = "city", .pos = 2, .start = 9, .end = 13 },
    };
    const result = try phrase(a, 0, &tokens, 2, .{});
    try std.testing.expectEqual(@as(usize, 2), result.boolean.shoulds.len);
    const short = result.boolean.shoulds[0].phrase;
    const long = result.boolean.shoulds[1].phrase;
    try std.testing.expectEqualStrings("ny", short.terms[0]);
    try std.testing.expectEqualStrings("city", short.terms[1]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, short.positions);
    try std.testing.expectEqualStrings("york", long.terms[1]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, long.positions);
    try std.testing.expectEqual(@as(u32, 2), long.slop);
    try std.testing.expectError(error.QueryTooComplex, phrase(a, 0, &tokens, 0, .{ .max_paths = 1 }));
    try std.testing.expectError(error.QueryTooComplex, phrase(a, 0, &tokens, 0, .{ .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, phrase(a, 0, &tokens, 0, .{ .max_bytes = 1 }));
    const holes = [_]Token{ .{ .text = "a", .pos = 1, .start = 0, .end = 1 }, .{ .text = "b", .pos = 4, .start = 4, .end = 5 } };
    const hole = try phrase(a, 0, &holes, 0, .{});
    try std.testing.expectEqualSlices(u32, &.{ 0, 3 }, hole.phrase.positions);
    var invalid = tokens;
    invalid[0].position_length = 0;
    try std.testing.expectError(error.InvalidTokenGraph, phrase(a, 0, &invalid, 0, .{}));
}

test "token graph traversal shares parent work and cancellation" {
    const tokens = [_]Token{
        .{ .text = "a", .pos = 0, .start = 0, .end = 1 },
        .{ .text = "b", .pos = 1, .start = 2, .end = 3 },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 3 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.QueryTooComplex, flatten(a, &tokens, .{}));
    try std.testing.expectEqual(@as(usize, 3), scope.work.load(.monotonic));
    scope.work.store(0, .monotonic);
    var work: usize = 0;
    try std.testing.expectError(error.QueryTooComplex, phrase(a, 0, &tokens, 0, .{ .work_counter = &work }));
    try std.testing.expectEqual(@as(usize, 3), scope.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 3), work);
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, flatten(a, &tokens, .{}));
    try std.testing.expectError(error.SearchCancelled, phrase(a, 0, &tokens, 0, .{}));
}
