//! Query-owned scoring configuration and optional pure custom provider.
const explanation_mod = @import("../inspect/explanation.zig");
const index_mod = @import("../../testing/index.zig");

// Test-only module dependencies.
const lib_mod = @import("../../root.zig");
const query_memory_mod = @import("../../runtime/memory.zig");

const std = @import("std");

const TestIndex = index_mod.Index;
/// Callbacks must be pure, thread-safe, and return a finite nonnegative score.
/// Context is immutable bytes, copied during preparation. Function code must remain loaded.
pub const Provider = struct {
    name: []const u8,
    version: u64 = 1,
    context: []const u8 = &.{},
    /// Optional immutable provider handle forwarded via `Inputs.handle`.
    /// Never hashed into paging fingerprints (only `name`, `version`, `context`,
    /// and statistic flags participate in continuation hashes).
    handle: ?*anyopaque = null,
    requires_ttf: bool = false,
    requires_collection_stats: bool = false,
    score: *const fn ([]const u8, Inputs) f32,
    /// Optional pure diagnostics. The sink owns copied labels and charges the
    /// same node/byte budget as the enclosing explanation; errors propagate.
    explain: ?*const fn ([]const u8, Inputs, *ExplanationSink) anyerror!void = null,
};
pub const ExplanationSink = struct {
    context: *explanation_mod.Context,
    /// Optional transient storage for the factor list backing. Nodes and their
    /// labels remain owned by context.
    list_allocator: ?std.mem.Allocator = null,
    factors: std.ArrayList(explanation_mod.Node) = .empty,
    pub fn tree(self: *ExplanationSink, value: explanation_mod.Node) !void {
        try self.factors.append(self.list_allocator orelse self.context.allocator, try self.context.copy(value, 0));
    }
    pub fn factor(self: *ExplanationSink, value: f32, label: []const u8) !void {
        if (!std.math.isFinite(value) or !std.unicode.utf8ValidateSlice(label)) return error.InvalidExplanation;
        try self.factors.append(self.list_allocator orelse self.context.allocator, try self.context.factor(value, label));
    }
};
pub const Term = struct { text: []const u8, doc_freq: u64, total_term_freq: ?u64 = null, field: ?u16 = null };
pub const Inputs = struct {
    kind: enum { term, phrase, span },
    field: u16,
    documents: u64,
    max_doc: u64,
    sum_doc_freq: ?u64,
    total_tokens: u64,
    /// Effective statistics used for scoring, including blended rewrite adjustments.
    terms: []const Term,
    /// Unblended scoring-corpus statistics in the same order as terms.
    /// Explicit corpus inputs use global counters here, not local posting DF.
    physical_terms: []const Term,
    /// Effective BM25 IDF sum; blended rewrites may substitute a shared DF here.
    idf: f32,
    average_length: f32,
    frequency: f32,
    length: u32,
    /// Optional immutable provider handle forwarded from `Provider.handle`.
    handle: ?*anyopaque = null,
};
pub const BM25 = struct {
    provider: ?Provider = null,
    k1: f32 = 1.2,
    b: f32 = 0.75,

    pub fn validate(self: BM25) error{InvalidQuery}!void {
        if (self.provider) |provider| {
            if (provider.name.len == 0 or provider.name.len > 1024 or provider.context.len > 1024 * 1024 or !std.unicode.utf8ValidateSlice(provider.name)) return error.InvalidQuery;
        }
        if (!std.math.isFinite(self.k1) or self.k1 < 0 or
            !std.math.isFinite(self.b) or self.b < 0 or self.b > 1) return error.InvalidQuery;
    }
    pub fn tf(self: BM25, frequency: f32, length: u32, average: f32) f32 {
        if (frequency <= 0) return 0;
        if (self.k1 == 0) return 1;
        const len: f32 = @floatFromInt(length);
        const avg = if (average > 0) average else 1;
        const numerator: f32 = self.k1 + 1;
        const denominator = frequency + self.k1 * (1 - self.b + self.b * len / avg);
        // Keep historical f32 arithmetic for ordinary inputs; widen only overflow cases.
        const product = frequency * numerator;
        if (std.math.isFinite(product) and std.math.isFinite(denominator)) return product / denominator;
        const f: f64 = frequency;
        const k: f64 = self.k1;
        const b: f64 = self.b;
        return @floatCast(f * (k + 1) / (f + k * (1 - b + b * @as(f64, len) / @as(f64, avg))));
    }
};

pub fn bm25Idf(num_docs: u64, doc_freq: u64) f32 {
    const n: f32 = @floatFromInt(num_docs);
    const df: f32 = @floatFromInt(doc_freq);
    return @log(1.0 + (n - df + 0.5) / (df + 0.5));
}

test "BM25 parameter validation and independent boundary formulas" {
    try std.testing.expectError(error.InvalidQuery, (BM25{ .k1 = -1 }).validate());
    try std.testing.expectError(error.InvalidQuery, (BM25{ .b = std.math.nan(f32) }).validate());
    try std.testing.expectError(error.InvalidQuery, (BM25{ .b = 1.01 }).validate());
    try std.testing.expectEqual(@as(f32, 1), (BM25{ .k1 = 0, .b = 1 }).tf(2, 0, 10));
    try std.testing.expectEqual(@as(f32, 0), (BM25{ .k1 = 0 }).tf(0, 0, 10));
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), (BM25{ .k1 = 2, .b = 0 }).tf(2, 50, 10), 0.000001);
    try std.testing.expect(std.math.isFinite((BM25{ .k1 = std.math.floatMax(f32) }).tf(1e30, 100, 10)));
}

test "provider explanation callback owns factors and propagates bounded errors" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a a b" }} });
    try writer.commit();
    const Custom = struct {
        fn score(bytes: []const u8, input: Inputs) f32 {
            return input.frequency * @as(f32, @floatFromInt(bytes[0]));
        }
        fn explain(bytes: []const u8, input: Inputs, sink: *ExplanationSink) !void {
            try sink.factor(input.frequency, "observed frequency");
            var label = [_]u8{ 'w', 'e', 'i', 'g', 'h', 't' };
            try sink.factor(@floatFromInt(bytes[0]), &label);
            @memset(&label, 'x');
        }
        fn fail(_: []const u8, _: Inputs, _: *ExplanationSink) !void {
            return error.ProviderFailure;
        }
        fn invalid(_: []const u8, _: Inputs, sink: *ExplanationSink) !void {
            try sink.factor(std.math.nan(f32), "invalid");
        }
    };
    var query = zs.search.Query{ .root = .{ .term = .{ .field = 0, .term = "a" } }, .similarity = .{ .provider = .{ .name = "weighted frequency", .context = &.{3}, .score = Custom.score, .explain = Custom.explain } } };
    var retained: explanation_mod.Tree = undefined;
    {
        var reader = try zs.IndexReader.open(a, io, path);
        defer reader.deinit();
        var prepared = try reader.prepare(a, query);
        defer prepared.deinit();
        retained = try reader.explainPrepared(a, &prepared, .{ .segment_ord = 0, .doc_id = 0 }, .{});
        errdefer retained.deinit();
        try std.testing.expectError(error.QueryTooComplex, reader.explain(a, query, .{ .segment_ord = 0, .doc_id = 0 }, .{ .max_nodes = 1 }));
        query.similarity.provider.?.explain = Custom.fail;
        try std.testing.expectError(error.ProviderFailure, reader.explain(a, query, .{ .segment_ord = 0, .doc_id = 0 }, .{}));
        query.similarity.provider.?.explain = Custom.invalid;
        try std.testing.expectError(error.InvalidExplanation, reader.explain(a, query, .{ .segment_ord = 0, .doc_id = 0 }, .{}));
    }
    defer retained.deinit();
    try std.testing.expectEqual(@as(f32, 6), retained.root.value);
    const details = retained.root.details[0].details;
    const factors = details[details.len - 1].details;
    try std.testing.expectEqual(@as(f32, 2), factors[0].value);
    try std.testing.expectEqualStrings("weight", factors[1].description);
    try std.testing.expectEqual(@as(f32, 3), factors[1].value);
}

test "provider recursive explanation copies hierarchy validates depth and node byte budgets" {
    const a = std.testing.allocator;
    var memory = query_memory_mod.Budget{ .backing = a, .max_bytes = 1024 * 1024 };
    var arena = std.heap.ArenaAllocator.init(memory.allocator());
    defer arena.deinit();
    var context = explanation_mod.Context{ .allocator = arena.allocator(), .remaining = 8 };
    var sink = ExplanationSink{ .context = &context };
    var label = [_]u8{ 'l', 'e', 'a', 'f' };
    var children = [_]explanation_mod.Node{.{ .matched = false, .value = -2, .description = &label, .relation = .must_not }};
    try sink.tree(.{ .matched = true, .value = 5, .description = "sum", .details = &.{
        .{ .matched = true, .value = 7, .description = "frequency", .relation = .factor },
        .{ .matched = false, .value = 0, .description = "exclusion", .details = &children },
    } });
    @memset(&label, 'x');
    children[0].value = 999;
    const leaf = sink.factors.items[0].details[1].details[0];
    try std.testing.expectEqualStrings("leaf", leaf.description);
    try std.testing.expectEqual(@as(f32, -2), leaf.value);
    try std.testing.expect(!leaf.matched);
    try std.testing.expectEqual(explanation_mod.Relation.must_not, leaf.relation);
    try std.testing.expectError(error.InvalidExplanation, sink.tree(.{ .matched = true, .value = std.math.inf(f32), .description = "bad" }));
    try std.testing.expectError(error.InvalidExplanation, sink.tree(.{ .matched = true, .value = 0, .description = &.{0xff} }));
    context.remaining = 1;
    try std.testing.expectError(error.QueryTooComplex, sink.tree(.{ .matched = true, .value = 0, .description = "parent", .details = &children }));
    var chain: [66]explanation_mod.Node = undefined;
    for (&chain, 0..) |*n, i| n.* = .{ .matched = true, .value = 1, .description = "chain", .details = if (i + 1 == chain.len) &.{} else chain[i + 1 ..][0..1] };
    context.remaining = 100;
    try std.testing.expectError(error.QueryTooComplex, sink.tree(chain[0]));
    memory.max_bytes = memory.requested;
    context.remaining = 100;
    const large = try a.alloc(u8, 65536);
    defer a.free(large);
    @memset(large, 'a');
    try std.testing.expectError(error.OutOfMemory, sink.tree(.{ .matched = true, .value = 1, .description = large }));
    try std.testing.expect(memory.limited);
}
