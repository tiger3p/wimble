//! Bounded indexing analysis; graph loss requires an explicit persisted policy.
const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const analysis = @import("analyzer.zig");
const graph = @import("graph.zig");
const synonyms = @import("synonyms.zig");
const query_memory_mod = @import("../runtime/memory.zig");
const execution = @import("../runtime/execution.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

pub const Options = struct {
    mode: enum { reject, flatten } = .reject,
    max_tokens: usize = 4096,
    max_bytes: usize = 16 * 1024 * 1024,
    max_work: usize = 1_000_000,
    pub fn validate(self: Options) !void {
        if (self.max_tokens == 0 or self.max_tokens > 1_000_000 or self.max_bytes == 0 or self.max_work == 0) return error.InvalidAnalyzerConfig;
    }
};
pub const Result = struct { tokens: []const analysis.PositionedToken, end_position: u32, end_offset: u32 };
pub fn collect(arena: std.mem.Allocator, analyzer: *const analysis.Analyzer, input: []const u8, map: ?*const synonyms.Map, keep_original: bool, options: Options) !Result {
    return collectImpl(false, arena, analyzer, input, map, keep_original, options);
}
/// Reanalysis during search also consumes the enclosing request's work budget.
pub fn collectRequest(arena: std.mem.Allocator, analyzer: *const analysis.Analyzer, input: []const u8, map: ?*const synonyms.Map, keep_original: bool, options: Options) !Result {
    return collectImpl(true, arena, analyzer, input, map, keep_original, options);
}
fn collectImpl(comptime request: bool, arena: std.mem.Allocator, analyzer: *const analysis.Analyzer, input: []const u8, map: ?*const synonyms.Map, keep_original: bool, options: Options) !Result {
    try options.validate();
    if (request) try execution.charge(0);
    var memory = query_memory_mod.Budget{ .backing = arena, .max_bytes = options.max_bytes };
    return bounded(request, memory.allocator(), analyzer, input, map, keep_original, options) catch |err| return if (err == error.OutOfMemory and memory.limited) error.QueryTooComplex else err;
}
fn bounded(comptime request: bool, a: std.mem.Allocator, analyzer: *const analysis.Analyzer, input: []const u8, map: ?*const synonyms.Map, keep_original: bool, options: Options) !Result {
    var stream = try analyzer.tokenStream(a, input);
    var tokens: std.ArrayList(analysis.PositionedToken) = .empty;
    var position: u32 = 0;
    var work: usize = 0;
    while (stream.next()) {
        const token = stream.token;
        if (tokens.items.len == options.max_tokens or token.text.len + 1 > options.max_work -| work) return error.QueryTooComplex;
        work += token.text.len + 1;
        if (request) try execution.charge(token.text.len + 1);
        position = std.math.add(u32, position, token.increment) catch return error.TooManyPositions;
        if (position == 0 or token.position_length == 0 or token.start > token.end or token.end > input.len) return error.InvalidTokenGraph;
        if (options.mode == .reject and token.position_length != 1) return error.UnsupportedIndexTokenGraph;
        try tokens.append(a, .{ .text = try a.dupe(u8, token.text), .pos = position - 1, .position_length = token.position_length, .start = token.start, .end = token.end });
    }
    const final = try stream.end();
    // An external stream may cancel the request while ending without tokens.
    if (request) try execution.charge(0);
    var expanded: []const analysis.PositionedToken = tokens.items;
    const stage_work = (options.max_work -| work) / @as(usize, if (map != null) 2 else 1);
    if (map) |rules| {
        if (options.mode != .flatten) return error.UnsupportedIndexTokenGraph;
        const limits = synonyms.Limits{ .max_tokens = options.max_tokens, .max_work = stage_work, .max_bytes = options.max_bytes };
        expanded = (if (request) try rules.expandRequest(a, expanded, keep_original, limits) else try rules.expand(a, expanded, keep_original, limits)).tokens;
    }
    const flattened = if (options.mode == .flatten) try graph.flatten(a, expanded, .{ .max_tokens = options.max_tokens, .max_bytes = options.max_bytes, .max_work = stage_work }) else graph.Flat{ .tokens = expanded, .terminal = position };
    return .{ .tokens = flattened.tokens, .end_position = std.math.add(u32, flattened.terminal, final.increment) catch return error.TooManyPositions, .end_offset = final.offset };
}

test "request reanalysis charges tokens and synonym expansion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const analyzer = try analysis.configured(a, "whitespace", false, &.{}, null);
    var scope = execution.Scope{ .cancelled = null, .max_work = 3, .local_only = true };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.QueryTooComplex, collectRequest(a, &analyzer, "a b c", null, true, .{}));
    scope.work.store(0, .monotonic);
    scope.max_work = 10;
    var map = try synonyms.Map.init(a, &.{.{ .input = &.{"a"}, .output = &.{ "one", "two", "three" } }}, .{});
    defer map.deinit();
    try std.testing.expectError(error.QueryTooComplex, collectRequest(a, &analyzer, "a", &map, false, .{ .mode = .flatten }));
    var cancelled = std.atomic.Value(bool).init(true);
    scope.cancelled = &cancelled;
    try std.testing.expectError(error.SearchCancelled, collectRequest(a, &analyzer, "a", null, true, .{}));
    const Empty = struct {
        fn create(ctx: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: ?analysis.TokenStream) analysis.AnalysisError!analysis.TokenStream {
            return .{ .ctx = ctx.?, .nextFn = next };
        }
        fn next(ctx: *anyopaque, _: *analysis.TokenStream) bool {
            const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx));
            flag.store(true, .release);
            return false;
        }
    };
    cancelled.store(false, .release);
    const external = analysis.Analyzer{ .name = "empty-cancelling", .tokenizer = .{ .ctx = &cancelled, .createFn = Empty.create } };
    try std.testing.expectError(error.SearchCancelled, collectRequest(a, &external, "", null, true, .{}));
}

test "index graph synonyms persisted phrase loss offsets merge and ownership" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const rules = [_]synonyms.TextRule{
        .{ .input = "new york", .output = "ny" },
        .{ .input = "new york", .output = "big apple" },
    };
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try std.testing.expectError(error.UnsupportedIndexTokenGraph, schema.addField(.{ .name = "bad", .type = .text, .index_synonyms = &rules }));
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .offsets = true, .multi_valued = true, .index_synonyms = &rules, .index_graph = .{ .mode = .flatten } });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "new york city" }, .{ .field_id = 0, .value = "tail" } } });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "elsewhere" }} });
    try writer.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    for ([_]struct { input: []const u8, count: usize }{
        .{ .input = "body:ny", .count = 1 },
        .{ .input = "body:\"new york city\"", .count = 1 },
        .{ .input = "body:\"big apple city\"", .count = 1 },
        // Intentional index-time loss: mixed alternatives now share positions.
        .{ .input = "body:\"new apple city\"", .count = 1 },
        .{ .input = "body:\"ny city\"", .count = 0 },
        .{ .input = "body:\"city tail\"", .count = 0 },
    }) |case| {
        const query = try zs.query_parser.parse(scratch.allocator(), &old.schema, case.input);
        const top = try old.search(scratch.allocator(), query, 10);
        const exhaustive = try old.searchExhaustive(scratch.allocator(), query, 10);
        try std.testing.expectEqual(case.count, top.len);
        try std.testing.expectEqualDeep(exhaustive, top);
    }
    var offsets = try old.termOffsets(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer offsets.deinit();
    try std.testing.expectEqual(@as(u32, 103), offsets.entries[offsets.entries.len - 1].position);
    try std.testing.expectEqual(@as(u32, 14), offsets.entries[offsets.entries.len - 1].start);
    const query = try zs.query_parser.parse(scratch.allocator(), &old.schema, "body:ny");
    var highlight = try old.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlight.deinit();
    try std.testing.expectEqual(@as(u32, 0), highlight.ranges[0].start);
    try std.testing.expectEqual(@as(u32, 8), highlight.ranges[0].end);
    try writer.optimize();
    try writer.commit();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    var merged = try current.termOffsets(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer merged.deinit();
    try std.testing.expectEqualDeep(offsets.entries, merged.entries);
    try std.testing.expectEqual(@as(usize, 2), current.schema.field(0).index_synonyms.len);
}

test "index graph limits end gaps and allocation failure cleanup" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const Failure = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var schema = zs.schema.Schema.init(allocator);
            defer schema.deinit();
            _ = try schema.addField(.{ .name = "body", .type = .text, .index_synonyms = &.{.{ .input = "a", .output = "b c" }}, .index_graph = .{ .mode = .flatten } });
            var clone = try schema.clone(allocator);
            defer clone.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failure.run, .{});
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const analyzer = try analysis.configured(arena.allocator(), "default", false, &.{"the"}, .{ .tokenizer = .whitespace, .filters = &.{.stop} });
    const result = try collect(arena.allocator(), &analyzer, "the a the the", null, true, .{ .mode = .flatten });
    try std.testing.expectEqual(@as(u32, 1), result.tokens[0].pos);
    try std.testing.expectEqual(@as(u32, 4), result.end_position);
    const empty = try collect(arena.allocator(), &analyzer, "the the", null, true, .{ .mode = .flatten });
    try std.testing.expectEqual(@as(u32, 2), empty.end_position);
    try std.testing.expectError(error.QueryTooComplex, collect(arena.allocator(), &analyzer, "a b", null, true, .{ .mode = .flatten, .max_tokens = 1 }));
    try std.testing.expectError(error.QueryTooComplex, collect(arena.allocator(), &analyzer, "a b", null, true, .{ .mode = .flatten, .max_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, collect(arena.allocator(), &analyzer, "a b", null, true, .{ .mode = .flatten, .max_work = 1 }));
}

test "index graph failed document rollback restores writer" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .index_graph = .{ .mode = .flatten, .max_tokens = 1 } });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try std.testing.expectError(error.QueryTooComplex, writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a b" }} }));
    try std.testing.expectError(error.WriterFailed, writer.commit());
    try writer.rollback();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "c" }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reader.count(scratch.allocator(), .{ .root = .match_all }));
}
