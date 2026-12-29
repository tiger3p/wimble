//! Low-level token graph projection and resource limits, independent of query ASTs.
const analyzer_mod = @import("analyzer.zig");
const execution_mod = @import("../runtime/execution.zig");
const query_memory_mod = @import("../runtime/memory.zig");

const std = @import("std");
const Token = analyzer_mod.PositionedToken;

pub const Limits = struct {
    max_tokens: usize = 4096,
    max_paths: usize = 256,
    max_work: usize = 100000,
    max_bytes: usize = 16 * 1024 * 1024,
    /// Optional accounting for phrase graph traversal in a larger preparation.
    work_counter: ?*usize = null,
};
pub fn chargeWork(work: *usize, maximum: usize, amount: usize) !void {
    try execution_mod.charge(amount);
    if (amount > maximum -| work.*) return error.QueryTooComplex;
    work.* += amount;
}

pub const Flat = struct { tokens: []const Token, terminal: u32 };
/// Lossy index projection: longest-path vertex depths, then discard edge lengths.
/// Genuine uncovered holes retain their width; disconnected covered branches fail.
/// Returned tokens and text are owned by the caller arena. Never use for query graphs.
pub fn flatten(arena: std.mem.Allocator, tokens: []const Token, limits: Limits) !Flat {
    if (tokens.len == 0) return .{ .tokens = &.{}, .terminal = 0 };
    if (tokens.len > limits.max_tokens) return error.QueryTooComplex;
    try execution_mod.charge(0);
    var budget = query_memory_mod.Budget{ .backing = arena, .max_bytes = limits.max_bytes };
    return flattenBounded(budget.allocator(), tokens, limits.max_work) catch |err| return if (err == error.OutOfMemory and budget.limited) error.QueryTooComplex else err;
}

test "index flatten graph longest paths holes loss and limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = [_]Token{
        .{ .text = "short", .pos = 0, .position_length = 4, .start = 0, .end = 4 },
        .{ .text = "a", .pos = 0, .start = 0, .end = 1 },
        .{ .text = "x", .pos = 0, .position_length = 2, .start = 0, .end = 4 },
        .{ .text = "b", .pos = 1, .position_length = 3, .start = 2, .end = 4 },
        .{ .text = "y", .pos = 2, .position_length = 2, .start = 0, .end = 4 },
        .{ .text = "tail", .pos = 4, .start = 5, .end = 9 },
        .{ .text = "gap", .pos = 7, .start = 10, .end = 13 },
    };
    const flat = try flatten(a, &input, .{});
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0, 1, 1, 2, 5 }, blk: {
        const positions = try a.alloc(u32, flat.tokens.len);
        for (flat.tokens, positions) |t, *p| p.* = t.pos;
        break :blk positions;
    });
    try std.testing.expectEqual(@as(u32, 6), flat.terminal);
    for (flat.tokens) |t| try std.testing.expectEqual(@as(u32, 1), t.position_length);
    try std.testing.expectError(error.QueryTooComplex, flatten(a, &input, .{ .max_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, flatten(a, &input, .{ .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, flatten(a, &input, .{ .max_tokens = 1 }));
    const broken = [_]Token{ .{ .text = "a", .pos = 0, .position_length = 3, .start = 0, .end = 1 }, .{ .text = "b", .pos = 1, .start = 0, .end = 1 } };
    try std.testing.expectError(error.InvalidTokenGraph, flatten(a, &broken, .{}));
    // Dead-end covered branch (e.g. word_delimiter preserve_original + stop word removing tail):
    // vertex 3 is reached inside covering edge 0->4 with zero outgoing edges.
    const dead_end = [_]Token{
        .{ .text = "a-b-c-the", .pos = 0, .position_length = 4, .start = 0, .end = 9 },
        .{ .text = "a", .pos = 0, .position_length = 1, .start = 0, .end = 1 },
        .{ .text = "b", .pos = 1, .position_length = 1, .start = 2, .end = 3 },
        .{ .text = "c", .pos = 2, .position_length = 1, .start = 4, .end = 5 },
        .{ .text = "next", .pos = 4, .position_length = 1, .start = 10, .end = 14 },
    };
    try std.testing.expectError(error.InvalidTokenGraph, flatten(a, &dead_end, .{}));
    const dead_end_trailing = [_]Token{
        .{ .text = "a-b-c-the", .pos = 0, .position_length = 4, .start = 0, .end = 9 },
        .{ .text = "a", .pos = 0, .position_length = 1, .start = 0, .end = 1 },
        .{ .text = "b", .pos = 1, .position_length = 1, .start = 2, .end = 3 },
        .{ .text = "c", .pos = 2, .position_length = 1, .start = 4, .end = 5 },
    };
    try std.testing.expectError(error.InvalidTokenGraph, flatten(a, &dead_end_trailing, .{}));
}
fn flattenBounded(a: std.mem.Allocator, tokens: []const Token, max_work: usize) !Flat {
    const vertices = try a.alloc(u32, try std.math.mul(usize, tokens.len, 2));
    var work: usize = 0;
    for (tokens, 0..) |token, i| {
        if (token.position_length == 0 or token.start > token.end or (i > 0 and token.pos < tokens[i - 1].pos)) return error.InvalidTokenGraph;
        vertices[2 * i] = token.pos;
        vertices[2 * i + 1] = std.math.add(u32, token.pos, token.position_length) catch return error.InvalidTokenGraph;
    }
    std.mem.sort(u32, vertices, {}, std.sort.asc(u32));
    var used: usize = 0;
    for (vertices) |vertex| {
        if (used == 0 or vertices[used - 1] != vertex) {
            vertices[used] = vertex;
            used += 1;
        }
    }
    const depths = try a.alloc(?u32, used);
    @memset(depths, null);
    depths[0] = vertices[0];
    var cursor: usize = 0;
    var covered_until: u32 = 0;
    for (vertices[0..used], 0..) |vertex, i| {
        try chargeWork(&work, max_work, 1);
        if (depths[i] == null) {
            if (vertex < covered_until or i == 0) return error.InvalidTokenGraph;
            depths[i] = std.math.add(u32, depths[i - 1].?, vertex - vertices[i - 1]) catch return error.InvalidTokenGraph;
        }
        const before = cursor;
        while (cursor < tokens.len and tokens[cursor].pos == vertex) : (cursor += 1) {
            try chargeWork(&work, max_work, 1);
            const end = vertex + tokens[cursor].position_length;
            covered_until = @max(covered_until, end);
            const dest = vertexIndex(vertices[0..used], end);
            const next = std.math.add(u32, depths[i].?, 1) catch return error.InvalidTokenGraph;
            depths[dest] = @max(depths[dest] orelse 0, next);
        }
        if (cursor == before and vertex < covered_until) return error.InvalidTokenGraph;
    }
    const result = try a.alloc(Token, tokens.len);
    for (tokens, result) |token, *out| {
        try chargeWork(&work, max_work, token.text.len + 1);
        out.* = token;
        out.text = try a.dupe(u8, token.text);
        out.pos = depths[vertexIndex(vertices[0..used], token.pos)].?;
        out.position_length = 1;
    }
    std.mem.sort(Token, result, {}, struct {
        fn less(_: void, x: Token, y: Token) bool {
            if (x.pos != y.pos) return x.pos < y.pos;
            if (x.start != y.start) return x.start < y.start;
            if (x.end != y.end) return x.end < y.end;
            return std.mem.order(u8, x.text, y.text) == .lt;
        }
    }.less);
    return .{ .tokens = result, .terminal = depths[used - 1].? };
}
fn vertexIndex(vertices: []const u32, target: u32) usize {
    var lo: usize = 0;
    var hi = vertices.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (vertices[mid] < target) lo = mid + 1 else hi = mid;
    }
    return lo;
}
