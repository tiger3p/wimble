//! Snapshot-wide multi-term expansion inside bounded Span/Interval trees.
const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const spans = @import("spans.zig");
const reader_mod = @import("../index/read/reader.zig");
const multiterm = @import("multiterm.zig");
const query_memory_mod = @import("../runtime/memory.zig");

const text_mod = @import("../json/text.zig");
const term_selection_mod = @import("prepare/term_selection.zig");
const analyzer_mod = @import("../analysis/analyzer.zig");
const token_graph_mod = @import("prepare/token_graph.zig");
const search_mod = @import("model.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");
const prepare_mod = @import("prepare/context.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

pub const Pattern = struct {
    kind: multiterm.Kind,
    /// Exact path into an analyzed JSON field; pattern text matches only tokens.
    json_path: ?[]const []const u8 = null,
    text: []const u8,
    upper: []const u8 = "",
    include_lower: bool = true,
    include_upper: bool = true,
    max_edits: u8 = 2,
    prefix_length: usize = 0,
    transpositions: bool = true,
    max_expansions: usize = 128,
};
/// Literal and pattern bytes are indexed terms, without implicit text analysis.
pub const Source = union(enum) {
    term: []const u8,
    pattern: Pattern,
    any: []const Source,
    near: struct { sources: []const Source, slop: u32 = 0, ordered: bool = true },
    phrase: []const Source,
    repeating: struct { source: *const Source, count: u16 },
    filter: struct { source: *const Source, max_gaps: ?u32 = null, max_width: ?u32 = null },
    position_range: struct { source: *const Source, start: u32 = 0, end: u32 },
    excluding: struct { include: *const Source, exclude: *const Source, pre: u32 = 0, post: u32 = 0 },
    containing: Pair,
    within: Pair,
    none: void,
    relation: struct { source: *const Source, reference: *const Source, kind: spans.RelationKind },
    at_least: struct { sources: []const Source, minimum: usize },
    analyzed: struct { text: []const u8, synonyms: bool = true, json_path: ?[]const []const u8 = null },
    field_mask: struct { field: []const u8, source: *const Source },
    extend: struct { source: *const Source, before: u32 = 0, after: u32 = 0 },
};
pub const Pair = struct { big: *const Source, little: *const Source };
pub const Request = struct {
    field: []const u8,
    mode: enum { span, interval } = .interval,
    source: Source,
    pivot: f32 = 1,
    exponent: f32 = 1,
    max_work: usize = 1_000_000,
    max_intervals: usize = 100_000,
    max_bytes: usize = 32 * 1024 * 1024,
};

pub fn prepare(reader: *const reader_mod.IndexReader, allocator: std.mem.Allocator, request: Request) !reader_mod.PreparedQuery {
    const field = reader.schema.fieldByName(request.field) orelse return error.UnknownField;
    const def = reader.schema.field(field);
    if (!def.indexed or !def.positions or (def.type != .text and def.type != .string and !(def.type == .json and def.json_options.analyzed_strings))) return error.InvalidQuery;
    if (request.max_work == 0 or request.max_bytes == 0 or request.max_intervals == 0) return error.QueryTooComplex;
    if (request.mode == .span and (request.pivot != 1 or request.exponent != 1)) return error.InvalidQuery;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var memory = query_memory_mod.Budget{ .backing = scratch.allocator(), .max_bytes = request.max_bytes };
    var builder = Builder{ .reader = reader, .arena = memory.allocator(), .field = field, .max_work = request.max_work, .interval_mode = request.mode == .interval };
    const source = builder.build(request.source, 0) catch |err| {
        if (err == error.OutOfMemory and memory.limited) return error.QueryTooComplex;
        return err;
    };
    // prepare deep-copies the expanded tree and binds it to this snapshot.
    return reader.prepare(allocator, .{ .root = if (request.mode == .span) .{ .span = .{ .field = field, .source = source, .max_work = request.max_work, .max_intervals = request.max_intervals, .max_bytes = request.max_bytes } } else .{ .interval = .{ .field = field, .source = source, .pivot = request.pivot, .exponent = request.exponent, .max_work = request.max_work, .max_intervals = request.max_intervals, .max_bytes = request.max_bytes } } });
}

/// Bounded JSON transport; unknown fields and malformed union tags are errors.
pub fn prepareJson(reader: *const reader_mod.IndexReader, allocator: std.mem.Allocator, input: []const u8) !reader_mod.PreparedQuery {
    if (input.len > 1024 * 1024) return error.QueryTooComplex;
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (input) |byte| {
        if (quoted) {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (byte == '\\') escaped = true else if (byte == '"') quoted = false;
        } else switch (byte) {
            '"' => quoted = true,
            '{', '[' => {
                depth += 1;
                if (depth > 64) return error.QueryTooComplex;
            },
            '}', ']' => {
                if (depth == 0) return error.InvalidQuery;
                depth -= 1;
            },
            else => {},
        }
    }
    const parsed = std.json.parseFromSlice(Request, allocator, input, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidQuery,
    };
    defer parsed.deinit();
    return prepare(reader, allocator, parsed.value);
}

test "extended intervals synthetic bounds actual highlight variable phrase rewrite and lifetime" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true, .offsets = true, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const documents = [_][]const u8{ "a b x x c", "a b c", "a b c x d", "b d", "a b c d" };
    for (documents) |text| try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = text }} });
    try writer.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var extension = try prepareJson(&old, a,
        \\{"field":"body","source":{"phrase":[{"term":"a"},{"extend":{"source":{"term":"b"},"after":2}},{"term":"c"}]}}
    );
    defer extension.deinit();
    const hits = try old.searchPrepared(arena, &extension, 20);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqual(@as(u32, 0), hits[0].doc_id);
    try std.testing.expectEqualDeep(hits, try old.searchExhaustivePrepared(arena, &extension, 20));
    const ranges = try old.matchingIntervalsPrepared(arena, &extension, hits[0]);
    try std.testing.expectEqual(@as(u32, 0), ranges[0].start);
    try std.testing.expectEqual(@as(u32, 5), ranges[0].end);
    var highlighted = try old.highlightPrepared(a, &extension, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlighted.deinit();
    try std.testing.expectEqual(@as(u32, @intCast(documents[0].len)), highlighted.ranges[0].end);
    var root = try prepareJson(&old, a,
        \\{"field":"body","source":{"extend":{"source":{"term":"b"},"before":5,"after":4294967295}}}
    );
    defer root.deinit();
    const root_ranges = try old.matchingIntervalsPrepared(arena, &root, .{ .segment_ord = 0, .doc_id = 0, .score = 0 });
    try std.testing.expectEqual(@as(u32, 0), root_ranges[0].start);
    try std.testing.expectEqual(std.math.maxInt(u32), root_ranges[0].end);
    try std.testing.expectEqual(@as(u32, 1), root_ranges[0].offset_start.?);
    try std.testing.expectEqual(@as(u32, 2), root_ranges[0].offset_end.?);
    var root_highlight = try old.highlightPrepared(a, &root, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer root_highlight.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, &.{.{ .start = 2, .end = 3 }}, root_highlight.ranges);
    var unordered = try prepareJson(&old, a,
        \\{"field":"body","source":{"near":{"ordered":false,"slop":4294967295,"sources":[{"extend":{"source":{"term":"b"},"before":5,"after":100}},{"term":"a"}]}}}
    );
    defer unordered.deinit();
    var unordered_highlight = try old.highlightPrepared(a, &unordered, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer unordered_highlight.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, &.{.{ .start = 0, .end = 3 }}, unordered_highlight.ranges);
    var rewritten = try prepareJson(&old, a,
        \\{"field":"body","source":{"phrase":[{"any":[{"phrase":[{"term":"a"},{"term":"b"},{"term":"c"},{"term":"x"}]},{"term":"b"}]},{"term":"d"}]}}
    );
    defer rewritten.deinit();
    const matches = try old.searchPrepared(arena, &rewritten, 20);
    try std.testing.expectEqual(@as(usize, 2), matches.len);
    var ids: [5]bool = @splat(false);
    for (matches) |hit| ids[hit.doc_id] = true;
    try std.testing.expectEqualDeep([_]bool{ false, false, true, true, false }, ids);
    try std.testing.expectEqualDeep(matches, try old.searchExhaustivePrepared(arena, &rewritten, 20));
    var empty = try prepareJson(&old, a,
        \\{"field":"body","source":{"phrase":[{"any":[]},{"term":"a"},{"term":"b"}]}}
    );
    defer empty.deinit();
    try std.testing.expectEqual(@as(u64, 0), try old.countPrepared(arena, &empty));
    try std.testing.expectError(error.InvalidQuery, prepareJson(&old, a,
        \\{"field":"body","mode":"span","source":{"extend":{"source":{"term":"b"},"after":2}}}
    ));
    var cycle: Source = undefined;
    cycle = .{ .extend = .{ .source = &cycle } };
    try std.testing.expectError(error.QueryTooComplex, prepare(&old, a, .{ .field = "body", .source = cycle }));
    try allocation_test_mod.checkAllFailures(a, struct {
        fn run(allocator: std.mem.Allocator, reader: *const reader_mod.IndexReader) !void {
            var query = try prepareJson(reader, allocator,
                \\{"field":"body","source":{"phrase":[{"extend":{"source":{"any":[{"term":"a"},{"phrase":[{"term":"a"},{"term":"b"}]}]},"after":1}},{"term":"c"}]}}
            );
            defer query.deinit();
        }
    }.run, .{&old});
    _ = try writer.deleteExactTerm("body", "x");
    try writer.optimize();
    try writer.commit();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    try std.testing.expectError(error.StalePreparedQuery, current.countPrepared(arena, &extension));
    try std.testing.expectEqual(@as(u64, 1), try old.countPrepared(arena, &extension));
}

const Builder = struct {
    reader: *const reader_mod.IndexReader,
    arena: std.mem.Allocator,
    field: u16,
    max_work: usize,
    interval_mode: bool,
    work: usize = 0,
    nodes: usize = 0,
    fn child(self: *Builder, source: Source, depth: usize) anyerror!*spans.Source {
        const out = try self.arena.create(spans.Source);
        out.* = try self.build(source, depth + 1);
        return out;
    }
    fn children(self: *Builder, sources: []const Source, depth: usize) anyerror![]spans.Source {
        if (sources.len > 4096 - self.nodes) return error.QueryTooComplex;
        const out = try self.arena.alloc(spans.Source, sources.len);
        for (sources, out) |source, *target| target.* = try self.build(source, depth + 1);
        return out;
    }
    fn build(self: *Builder, source: Source, depth: usize) anyerror!spans.Source {
        if (depth > 64 or self.nodes >= 4096 or self.work >= self.max_work) return error.QueryTooComplex;
        self.nodes += 1;
        self.work += 1;
        return switch (source) {
            .analyzed => |input| try self.analyzed(input.text, input.synonyms, input.json_path),
            .field_mask => |masked| blk: {
                const fid = self.reader.schema.fieldByName(masked.field) orelse return error.UnknownField;
                const def = self.reader.schema.field(fid);
                if (!def.indexed or !def.positions or (def.type != .text and def.type != .string and !(def.type == .json and def.json_options.analyzed_strings))) return error.InvalidQuery;
                const prior = self.field;
                self.field = fid;
                defer self.field = prior;
                break :blk .{ .field_mask = .{ .field = fid, .source = try self.child(masked.source.*, depth) } };
            },
            .relation => |relation| .{ .relation = .{ .source = try self.child(relation.source.*, depth), .reference = try self.child(relation.reference.*, depth), .kind = relation.kind } },
            .at_least => |threshold| blk: {
                if (!self.interval_mode or threshold.minimum == 0 or threshold.minimum > threshold.sources.len or threshold.sources.len > 16) return error.InvalidQuery;
                const children_source = try self.children(threshold.sources, depth);
                var results: std.ArrayList(spans.Source) = .empty;
                const total: usize = @as(usize, 1) << @intCast(children_source.len);
                for (1..total) |mask| {
                    if (self.work >= self.max_work) return error.QueryTooComplex;
                    self.work += 1;
                    if (@popCount(mask) != threshold.minimum) continue;
                    if (threshold.minimum + 1 > 4096 - self.nodes) return error.QueryTooComplex;
                    self.nodes += threshold.minimum + 1;
                    const selected = try self.arena.alloc(spans.Source, threshold.minimum);
                    var used: usize = 0;
                    for (children_source, 0..) |child_source, i| if (mask & (@as(usize, 1) << @intCast(i)) != 0) {
                        selected[used] = child_source;
                        used += 1;
                    };
                    try results.append(self.arena, if (selected.len == 1) selected[0] else .{ .near = .{ .sources = selected, .ordered = false, .slop = std.math.maxInt(u32) } });
                }
                break :blk if (results.items.len == 1) results.items[0] else .{ .or_sources = try results.toOwnedSlice(self.arena) };
            },
            .none => .none,
            .term => |term| .{ .term = try self.arena.dupe(u8, term) },
            .pattern => |pattern| try self.expand(pattern),
            .any => |sources| .{ .or_sources = try self.children(sources, depth) },
            .phrase => |sources| .{ .phrase = try self.children(sources, depth) },
            .near => |near| blk: {
                const out = spans.Source{ .near = .{ .sources = try self.children(near.sources, depth), .slop = near.slop, .ordered = near.ordered } };
                if (!self.interval_mode) break :blk out;
                // Interval near itself is unbounded; an explicit filter carries the gap limit.
                if (self.nodes >= 4096) return error.QueryTooComplex;
                self.nodes += 1;
                const child_source = try self.arena.create(spans.Source);
                child_source.* = out;
                break :blk .{ .filter = .{ .source = child_source, .max_gaps = near.slop } };
            },
            .repeating => |repeat| .{ .repeating = .{ .source = try self.child(repeat.source.*, depth), .count = repeat.count } },
            .extend => |v| .{ .extend = .{ .source = try self.child(v.source.*, depth), .before = v.before, .after = v.after } },
            .filter => |filter| .{ .filter = .{ .source = try self.child(filter.source.*, depth), .max_gaps = filter.max_gaps, .max_width = filter.max_width } },
            .position_range => |range| .{ .position_range = .{ .source = try self.child(range.source.*, depth), .start = range.start, .end = range.end } },
            .excluding => |exclude| .{ .excluding = .{ .include = try self.child(exclude.include.*, depth), .exclude = try self.child(exclude.exclude.*, depth), .pre = exclude.pre, .post = exclude.post } },
            .containing, .within => |pair| blk: {
                const out = spans.Pair{ .big = try self.child(pair.big.*, depth), .little = try self.child(pair.little.*, depth) };
                break :blk if (source == .containing) .{ .containing = out } else .{ .within = out };
            },
        };
    }
    fn expand(self: *Builder, pattern: Pattern) !spans.Source {
        const def = self.reader.schema.field(self.field);
        if (def.type == .json) {
            if (!def.json_options.analyzed_strings or pattern.json_path == null or pattern.kind == .range) return error.InvalidQuery;
        } else if (pattern.json_path != null) return error.InvalidQuery;
        var matcher = try multiterm.Matcher.init(self.arena, .{ .field = self.field, .kind = pattern.kind, .text = pattern.text, .upper = pattern.upper, .include_lower = pattern.include_lower, .include_upper = pattern.include_upper, .max_edits = pattern.max_edits, .prefix_length = pattern.prefix_length, .transpositions = pattern.transpositions, .max_expansions = pattern.max_expansions, .max_work = self.max_work - self.work });
        defer matcher.deinit();
        const path_prefix = if (pattern.json_path) |path| try text_mod.prefix(self.arena, path, def.json_options) else "";
        if (path_prefix.len != 0) try matcher.charge(path_prefix.len + 1);
        var scoped = text_mod.ScopedMatcher{ .matcher = &matcher, .path_prefix = path_prefix };
        var selection = try term_selection_mod.Selection.init(self.arena, pattern.max_expansions, false, 4096 - self.nodes, 16 * 1024 * 1024);
        defer selection.deinit();
        for (self.reader.segments) |*segment| {
            scoped.resetPath();
            var iterator = segment.term_dict.iterateWithAllocator(self.field, self.arena);
            defer iterator.deinit();
            while (try iterator.nextFiltered(&scoped)) |entry| {
                // Selection is exhaustive and deduplicated across segments. No score truncation.
                try selection.offer(entry.term, 1, 1);
                try matcher.charge(selection.work());
            }
        }
        const selected = try selection.sorted(self.arena);
        try matcher.charge(selection.work());
        self.work += matcher.work;
        self.nodes += selected.len;
        if (selected.len == 0) return .none;
        const sources = try self.arena.alloc(spans.Source, selected.len);
        for (selected, sources) |candidate, *out| out.* = .{ .term = try self.arena.dupe(u8, candidate.term) };
        return if (sources.len == 1) sources[0] else .{ .or_sources = sources };
    }
    fn analyzed(self: *Builder, text: []const u8, use_synonyms: bool, json_path: ?[]const []const u8) !spans.Source {
        if (text.len + 1 > self.max_work -| self.work) return error.QueryTooComplex;
        self.work += text.len + 1;
        const analysis = analyzer_mod;
        var def = self.reader.schema.queryField(self.field);
        if (def.type == .json) {
            if (!def.json_options.analyzed_strings or json_path == null) return error.InvalidQuery;
            def.type = .text;
        } else if (json_path != null) return error.InvalidQuery;
        const analyzer = try self.reader.schema.configureAnalyzer(self.arena, def);
        var tokens: []const analysis.PositionedToken = try analysis.tokenizeAll(self.arena, &analyzer, text);
        if (use_synonyms) if (self.reader.schema.synonymMap(self.field)) |map| {
            tokens = (try map.expand(self.arena, tokens, def.synonym_keep_original, .{})).tokens;
        };
        if (json_path) |path| {
            const path_prefix = try text_mod.prefix(self.arena, path, def.json_options);
            if (path_prefix.len + 1 > self.max_work -| self.work) return error.QueryTooComplex;
            self.work += path_prefix.len + 1;
            const qualified = try self.arena.dupe(analysis.PositionedToken, tokens);
            for (qualified) |*token| {
                const work = path_prefix.len + token.text.len + 1;
                if (work > self.max_work -| self.work) return error.QueryTooComplex;
                self.work += work;
                token.text = try text_mod.term(self.arena, path, def.json_options, token.text);
            }
            tokens = qualified;
        }
        const graph = try token_graph_mod.phrase(self.arena, self.field, tokens, 0, .{ .max_work = self.max_work -| self.work, .work_counter = &self.work });
        return self.graphSource(graph, 0);
    }
    fn graphSource(self: *Builder, node: search_mod.Node, depth: usize) anyerror!spans.Source {
        if (depth > 64 or self.nodes >= 4096 or self.work >= self.max_work) return error.QueryTooComplex;
        self.nodes += 1;
        self.work += 1;
        return switch (node) {
            .match_none => .none,
            .term => |term| .{ .term = term.term },
            .phrase => |p| blk: {
                if (p.terms.len > 64 or p.terms.len > 4096 - self.nodes) return error.QueryTooComplex;
                self.nodes += p.terms.len;
                const positions = if (p.positions.len > 0) p.positions else fill: {
                    const sequence = try self.arena.alloc(u32, p.terms.len);
                    for (sequence, 0..) |*pos, i| pos.* = @intCast(i);
                    break :fill sequence;
                };
                break :blk .{ .positioned = .{ .terms = p.terms, .positions = positions } };
            },
            .boolean => |b| blk: {
                const sources = try self.arena.alloc(spans.Source, b.shoulds.len);
                for (sources, b.shoulds) |*out, child_node| out.* = try self.graphSource(child_node, depth + 1);
                break :blk .{ .or_sources = sources };
            },
            else => return error.InvalidTokenGraph,
        };
    }
};

test "analyzed positional graph holes nested relation and owned preparation" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .stop_words = &.{"the"}, .offsets = true, .query_synonyms = &.{.{ .input = "ny", .output = "new york" }} });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for ([_][]const u8{ "a the b tail", "a b tail", "new york tail", "ny tail", "a x b" }) |text| try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = text }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]@FieldType(Request, "mode"){ .span, .interval }) |mode| {
        var query = try prepare(&reader, a, .{ .field = "body", .mode = mode, .source = .{ .analyzed = .{ .text = "a the b" } } });
        defer query.deinit();
        const hits = try reader.searchPrepared(alloc, &query, 10);
        try std.testing.expectEqual(@as(usize, 2), hits.len);
        try std.testing.expectEqualSlices(zs.search.Hit, try reader.searchExhaustivePrepared(alloc, &query, 10), hits);
        try std.testing.expect(hits[0].doc_id != hits[1].doc_id);
        for (hits) |hit| {
            try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
            try std.testing.expect(hit.doc_id == 0 or hit.doc_id == 4);
            const intervals = try reader.matchingIntervalsPrepared(alloc, &query, hit);
            try std.testing.expectEqual(@as(u32, 0), intervals[0].start);
            try std.testing.expectEqual(@as(u32, 3), intervals[0].end);
        }
        var graph = try prepare(&reader, a, .{ .field = "body", .mode = mode, .source = .{ .analyzed = .{ .text = "ny tail" } } });
        defer graph.deinit();
        try std.testing.expectEqual(@as(usize, 2), (try reader.searchPrepared(alloc, &graph, 10)).len);
        var highlight = try reader.highlightPrepared(a, &query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
        defer highlight.deinit();
        try std.testing.expectEqualStrings("<mark>a the b</mark> tail", highlight.passages[0].html);
    }
    var nested = try prepareJson(&reader, a, "{\"field\":\"body\",\"source\":{\"relation\":{\"source\":{\"analyzed\":{\"text\":\"a the b\"}},\"reference\":{\"term\":\"tail\"},\"kind\":\"before\"}}}");
    defer nested.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try reader.searchPrepared(alloc, &nested, 10)).len);
    try std.testing.expectError(error.QueryTooComplex, prepare(&reader, a, .{ .field = "body", .source = .{ .analyzed = .{ .text = "ny tail" } }, .max_work = 2 }));
}

test "positional relations and atLeast independent intervals scoring highlight and lifecycle" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .offsets = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const docs = [_][]const u8{ "a b c", "b a", "a", "a x c", "b c", "a a" };
    for (docs, 0..) |doc, i| {
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = doc }} });
        if (i == 2) try writer.flushSegment();
    }
    try writer.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    const term_a = Source{ .term = "a" };
    const term_b = Source{ .term = "b" };
    const ab = Source{ .phrase = &.{ term_a, term_b } };
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const Case = struct { kind: spans.RelationKind, source: *const Source = &term_a, reference: *const Source = &term_b, ids: []const usize };
    for ([_]Case{
        .{ .kind = .before, .ids = &.{0} },
        .{ .kind = .after, .ids = &.{1} },
        .{ .kind = .overlapping, .reference = &ab, .ids = &.{0} },
        .{ .kind = .not_overlapping, .ids = &.{ 0, 1, 2, 3, 5 } },
        .{ .kind = .not_contained_by, .reference = &ab, .ids = &.{ 1, 2, 3, 5 } },
        .{ .kind = .not_containing, .source = &ab, .reference = &.{ .term = "c" }, .ids = &.{0} },
        .{ .kind = .not_containing, .source = &ab, .reference = &term_a, .ids = &.{} },
        .{ .kind = .before, .reference = &.{ .term = "absent" }, .ids = &.{} },
        .{ .kind = .not_overlapping, .reference = &.{ .term = "absent" }, .ids = &.{ 0, 1, 2, 3, 5 } },
    }) |case| {
        for ([_]@FieldType(Request, "mode"){ .span, .interval }) |mode| {
            var query = try prepare(&old, a, .{ .field = "body", .mode = mode, .source = .{ .relation = .{ .kind = case.kind, .source = case.source, .reference = case.reference } } });
            defer query.deinit();
            const hits = try old.searchPrepared(arena, &query, 100);
            try std.testing.expectEqual(case.ids.len, hits.len);
            try std.testing.expectEqualDeep(try old.searchExhaustivePrepared(arena, &query, 100), hits);
            var seen: [6]bool = @splat(false);
            for (hits) |hit| seen[hit.segment_ord * 3 + hit.doc_id] = true;
            for (0..6) |id| try std.testing.expectEqual(std.mem.indexOfScalar(usize, case.ids, id) != null, seen[id]);
            if (case.kind == .before and hits.len == 1) {
                const ranges = try old.matchingIntervalsPrepared(arena, &query, hits[0]);
                try std.testing.expectEqual(@as(usize, 1), ranges.len);
                try std.testing.expectEqual(@as(u32, 0), ranges[0].start);
                try std.testing.expectEqual(@as(u32, 1), ranges[0].end);
                var highlighted = try old.highlightPrepared(a, &query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
                defer highlighted.deinit();
                try std.testing.expectEqual(@as(u32, 1), highlighted.ranges[0].end);
            }
        }
    }
    var threshold = Request{ .field = "body", .source = .{ .at_least = .{ .sources = &.{ term_a, term_b, .{ .term = "c" } }, .minimum = 2 } } };
    var query = try prepare(&old, a, threshold);
    defer query.deinit();
    const hits = try old.searchPrepared(arena, &query, 100);
    try std.testing.expectEqual(@as(usize, 4), hits.len);
    try std.testing.expectEqualDeep(try old.searchExhaustivePrepared(arena, &query, 100), hits);
    try std.testing.expectEqualDeep(hits[0..2], try old.searchPrepared(arena, &query, 2));
    var seen: [6]bool = @splat(false);
    for (hits) |hit| {
        const id = hit.segment_ord * 3 + hit.doc_id;
        try std.testing.expect(id < seen.len);
        try std.testing.expect(!seen[id]);
        seen[id] = true;
        const ranges = try old.matchingIntervalsPrepared(arena, &query, hit);
        try std.testing.expectEqual(if (id == 0) @as(usize, 2) else 1, ranges.len);
        if (id == 0) {
            try std.testing.expectEqual(@as(u32, 0), ranges[0].start);
            try std.testing.expectEqual(@as(u32, 2), ranges[0].end);
            try std.testing.expectEqual(@as(u32, 1), ranges[1].start);
            try std.testing.expectEqual(@as(u32, 3), ranges[1].end);
        } else {
            try std.testing.expect(id == 1 or id == 3 or id == 4);
            try std.testing.expectEqual(@as(u32, 0), ranges[0].start);
            try std.testing.expectEqual(if (id == 3) @as(u32, 3) else 2, ranges[0].end);
        }
        const expected: f32 = if (id == 0) 2.0 / 3.0 else if (id == 3) 1.0 / 3.0 else 0.5;
        try std.testing.expectApproxEqAbs(expected, hit.score, 0.00001);
        var explanation = try old.explainPrepared(a, &query, .{ .segment_ord = hit.segment_ord, .doc_id = hit.doc_id }, .{});
        defer explanation.deinit();
        try std.testing.expect(explanation.root.matched);
        try std.testing.expectApproxEqAbs(hit.score, explanation.root.value, 0.00001);
    }
    const nested = Request{ .field = "body", .source = .{ .relation = .{ .source = &threshold.source, .reference = &.{ .term = "c" }, .kind = .before } } };
    var nested_query = try prepare(&old, a, nested);
    defer nested_query.deinit();
    try std.testing.expectEqual(@as(u64, 1), try old.countPrepared(arena, &nested_query));
    const Failure = struct {
        fn run(allocator: std.mem.Allocator, reader: *const reader_mod.IndexReader, request: Request) !void {
            var owned_query = try prepare(reader, allocator, request);
            defer owned_query.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failure.run, .{ &old, nested });
    threshold.source.at_least.sources = &.{ term_a, term_a, term_b };
    var repeated = try prepare(&old, a, threshold);
    defer repeated.deinit();
    try std.testing.expectEqual(@as(u64, 3), try old.countPrepared(arena, &repeated));
    threshold.mode = .span;
    try std.testing.expectError(error.InvalidQuery, prepare(&old, a, threshold));
    threshold.mode = .interval;
    threshold.source.at_least.minimum = 0;
    try std.testing.expectError(error.InvalidQuery, prepare(&old, a, threshold));
    const many: [16]Source = @splat(term_a);
    threshold.source.at_least = .{ .sources = &many, .minimum = 8 };
    try std.testing.expectError(error.QueryTooComplex, prepare(&old, a, threshold));
    var limit_query = try prepare(&old, a, .{ .field = "body", .source = .{ .relation = .{ .source = &term_a, .reference = &term_b, .kind = .before } }, .max_work = 3 });
    defer limit_query.deinit();
    try std.testing.expectError(error.QueryTooComplex, old.countPrepared(arena, &limit_query));
    _ = try writer.deleteExactTerm("body", "b");
    try writer.optimize();
    try writer.commit();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    try std.testing.expectError(error.StalePreparedQuery, current.countPrepared(arena, &query));
    try std.testing.expectEqual(@as(u64, 4), try old.countPrepared(arena, &query));
    var refreshed = try prepareJson(&current, a,
        \\{"field":"body","source":{"at_least":{"minimum":2,"sources":[{"term":"a"},{"term":"b"},{"term":"c"}]}}}
    );
    defer refreshed.deinit();
    try std.testing.expectEqual(@as(u64, 1), try current.countPrepared(arena, &refreshed));
}

test "positional patterns FST expansion nested positions snapshot and limits" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true, .offsets = true, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const docs = [_][]const u8{ "quick fox", "quick red fox", "quick foxes", "slow fox", "quick α", "quick fox" };
    for (docs, 0..) |doc, i| {
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = doc }} });
        if (i == 2) try writer.flushSegment();
    }
    try writer.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    const sources = [_]Source{ .{ .term = "quick" }, .{ .pattern = .{ .kind = .prefix, .text = "fox" } } };
    var request = Request{ .field = "body", .source = .{ .phrase = &sources } };
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    for ([_]@FieldType(Request, "mode"){ .span, .interval }) |mode| {
        request.mode = mode;
        var query = try prepare(&old, a, request);
        defer query.deinit();
        const hits = try old.searchPrepared(arena, &query, 100);
        try std.testing.expectEqual(@as(usize, 3), hits.len);
        try std.testing.expectEqualDeep(try old.searchExhaustivePrepared(arena, &query, 100), hits);
        try std.testing.expectEqualDeep(hits[0..1], try old.searchPrepared(arena, &query, 1));
        var actual: [6]bool = @splat(false);
        for (hits) |hit| {
            const ordinal = hit.segment_ord * 3 + hit.doc_id;
            actual[ordinal] = true;
            const ranges = try old.matchingIntervalsPrepared(arena, &query, hit);
            try std.testing.expectEqual(@as(usize, 1), ranges.len);
            try std.testing.expectEqual(@as(u32, 0), ranges[0].start);
            try std.testing.expectEqual(@as(u32, 2), ranges[0].end);
            var highlight = try old.highlightPrepared(a, &query, .{ .segment_ord = hit.segment_ord, .doc_id = hit.doc_id }, 0, .{});
            defer highlight.deinit();
            try std.testing.expectEqual(@as(u32, 0), highlight.ranges[0].start);
            try std.testing.expectEqual(@as(u32, @intCast(docs[ordinal].len)), highlight.ranges[0].end);
        }
        try std.testing.expectEqualDeep([_]bool{ true, false, true, false, false, true }, actual);
    }
    var json_query = try prepareJson(&old, a,
        \\{"field":"body","source":{"phrase":[{"term":"quick"},{"pattern":{"kind":"regex","text":"[α-ω]"}}]}}
    );
    defer json_query.deinit();
    try std.testing.expectEqual(@as(u64, 1), try old.countPrepared(arena, &json_query));
    for ([_]struct { json: []const u8, count: u64 }{
        .{ .json =
        \\{"field":"body","source":{"near":{"sources":[{"term":"quick"},{"pattern":{"kind":"wildcard","text":"fox*"}}],"slop":0}}}
        , .count = 3 },
        .{ .json =
        \\{"field":"body","source":{"near":{"sources":[{"term":"quick"},{"pattern":{"kind":"wildcard","text":"fox*"}}],"slop":1}}}
        , .count = 4 },
        .{ .json =
        \\{"field":"body","source":{"excluding":{"include":{"pattern":{"kind":"prefix","text":"fox"}},"exclude":{"term":"red"},"pre":1}}}
        , .count = 4 },
        .{ .json =
        \\{"field":"body","source":{"phrase":[{"pattern":{"kind":"fuzzy","text":"quik","max_edits":1}},{"term":"fox"}]}}
        , .count = 2 },
    }) |case| {
        var query = try prepareJson(&old, a, case.json);
        defer query.deinit();
        try std.testing.expectEqual(case.count, try old.countPrepared(arena, &query));
    }
    const Failure = struct {
        fn run(allocator: std.mem.Allocator, reader: *const reader_mod.IndexReader, req: Request) !void {
            var query = try prepare(reader, allocator, req);
            defer query.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failure.run, .{ &old, request });
    var limited = request;
    limited.source = .{ .pattern = .{ .kind = .wildcard, .text = "*", .max_expansions = 1 } };
    try std.testing.expectError(error.TooManyTerms, prepare(&old, a, limited));
    limited = request;
    limited.max_work = 1;
    try std.testing.expectError(error.QueryTooComplex, prepare(&old, a, limited));
    limited = request;
    limited.max_bytes = 1;
    try std.testing.expectError(error.QueryTooComplex, prepare(&old, a, limited));
    try std.testing.expectError(error.InvalidQuery, prepareJson(&old, a, "{\"field\":\"body\",\"source\":{\"term\":\"quick\"},\"ignored\":1}"));
    var cycle: Source = undefined;
    cycle = .{ .filter = .{ .source = &cycle, .max_width = 1 } };
    limited = request;
    limited.source = cycle;
    try std.testing.expectError(error.QueryTooComplex, prepare(&old, a, limited));
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteExactTerm("body", "α"));
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "quick β" }} });
    try writer.optimize();
    try writer.commit();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    try std.testing.expectError(error.StalePreparedQuery, current.countPrepared(arena, &json_query));
    try std.testing.expectEqual(@as(u64, 1), try old.countPrepared(arena, &json_query));
    var new_query = try prepareJson(&current, a,
        \\{"field":"body","source":{"phrase":[{"term":"quick"},{"pattern":{"kind":"regex","text":"[α-ω]"}}]}}
    );
    defer new_query.deinit();
    const current_hits = try current.searchPrepared(arena, &new_query, 10);
    try std.testing.expectEqual(@as(usize, 1), current_hits.len);
    const stored = try current.storedFieldsEncoded(arena, current_hits[0]);
    try std.testing.expectEqualStrings("quick β", stored[0].value);
}

test "cross field positions own statistics highlight explanation and snapshot" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "raw", .type = .text, .analyzer = "whitespace", .stored = true, .offsets = true });
    _ = try schema.addField(.{ .name = "alternate", .type = .text, .analyzer = "whitespace", .stored = true, .offsets = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for ([_][2][]const u8{ .{ "a x", "x b" }, .{ "a x", "b x" }, .{ "x x", "x b" } }, 0..) |row, i| {
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = row[0] }, .{ .field_id = 1, .value = row[1] } } });
        if (i == 0) try writer.flushSegment();
    }
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a x" }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var request = Request{ .field = "raw", .source = .{ .phrase = &.{ .{ .term = "a" }, .{ .field_mask = .{ .field = "alternate", .source = &.{ .analyzed = .{ .text = "b" } } } } } } };
    for ([_]@FieldType(Request, "mode"){ .span, .interval }) |mode| {
        request.mode = mode;
        var prepared = try prepare(&reader, a, request);
        defer prepared.deinit();
        const hits = try reader.searchPrepared(alloc, &prepared, 10);
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        try std.testing.expectEqual(@as(u32, 0), hits[0].segment_ord);
        try std.testing.expectEqual(@as(u32, 0), hits[0].doc_id);
        try std.testing.expectEqualDeep(hits, try reader.searchExhaustivePrepared(alloc, &prepared, 10));
        const positions = try reader.matchingIntervalsPrepared(alloc, &prepared, hits[0]);
        try std.testing.expectEqual(@as(u32, 0), positions[0].start);
        try std.testing.expectEqual(@as(u32, 2), positions[0].end);
        var highlighted = try reader.highlightPrepared(a, &prepared, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
        defer highlighted.deinit();
        try std.testing.expectEqual(@as(u32, 0), highlighted.ranges[0].start);
        try std.testing.expectEqual(@as(u32, 3), highlighted.ranges[0].end);
        var explained = try reader.explainPrepared(a, &prepared, .{ .segment_ord = 0, .doc_id = 0 }, .{});
        defer explained.deinit();
        try std.testing.expectApproxEqAbs(hits[0].score, explained.root.value, 0.00001);
        // Inspect the actual builder/preparation pair in a test-owned arena;
        // the public owned query above does not expose its executable proof.
        var inspect_builder = Builder{ .reader = &reader, .arena = alloc, .field = 0, .max_work = request.max_work, .interval_mode = mode == .interval };
        const inspect_source = try inspect_builder.build(request.source, 0);
        const inspected = try (prepare_mod.Context{ .schema = &reader.schema, .segments = reader.segments }).prepareQuery(alloc, .{ .root = if (mode == .span)
            .{ .span = .{ .field = 0, .source = inspect_source } }
        else
            .{ .interval = .{ .field = 0, .source = inspect_source, .pivot = request.pivot, .exponent = request.exponent } } });
        const source_stats = try inspected.statistics.get(1, "b");
        try std.testing.expectEqual(@as(u64, 3), source_stats.documents);
        try std.testing.expectEqual(@as(u64, 3), source_stats.terms[0].doc_freq);
    }
    var json = try prepareJson(&reader, a, "{\"field\":\"raw\",\"source\":{\"field_mask\":{\"field\":\"alternate\",\"source\":{\"term\":\"b\"}}}}");
    defer json.deinit();
    try std.testing.expectEqual(@as(u64, 3), try reader.countPrepared(alloc, &json));
    var old = try prepare(&reader, a, request);
    defer old.deinit();
    _ = try writer.deleteExactTerm("alternate", "b");
    try writer.commit();
    try writer.optimize();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    try std.testing.expectError(error.StalePreparedQuery, current.countPrepared(alloc, &old));
    try std.testing.expectEqual(@as(u64, 1), try reader.countPrepared(alloc, &old));
    var fresh = try prepare(&current, a, request);
    defer fresh.deinit();
    try std.testing.expectEqual(@as(u64, 0), try current.countPrepared(alloc, &fresh));
    request.source = .{ .field_mask = .{ .field = "missing", .source = &.{ .term = "a" } } };
    try std.testing.expectError(error.UnknownField, prepare(&reader, a, request));
}

test "ZS-363 chained field parser depth, non-overlapping repeating intervals, and disjunction pull-up" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(a, io, index_fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a a a" }} });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a a a a" }} });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "d a a c" }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, index_fixture.path());
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();

    // 1. Chained `body:body:...` > 64 levels returns QueryTooComplex cleanly.
    var chained: std.ArrayList(u8) = .empty;
    for (0..70) |_| try chained.appendSlice(alloc, "body:");
    try chained.appendSlice(alloc, "a");
    try std.testing.expectError(error.QueryTooComplex, zs.query_parser.parse(alloc, &reader.schema, chained.items));

    // 2. Non-overlapping repeating: ordered([phrase("a","a"), phrase("a","a")]) with max_gaps=0
    //    must reject "a a a" (doc 0) and match [0, 4) on "a a a a" (doc 1).
    var rep_q = try prepareJson(&reader, a,
        \\{"field":"body","mode":"interval","source":{"filter":{"max_gaps":0,"source":{"near":{"ordered":true,"slop":4294967295,"sources":[{"phrase":[{"term":"a"},{"term":"a"}]},{"phrase":[{"term":"a"},{"term":"a"}]}]}}}}}
    );
    defer rep_q.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reader.countPrepared(alloc, &rep_q));
    const rep_hits = try reader.searchPrepared(alloc, &rep_q, 10);
    try std.testing.expectEqual(@as(usize, 1), rep_hits.len);
    try std.testing.expectEqual(@as(u32, 1), rep_hits[0].doc_id);
    const rep_ivs = try reader.matchingIntervalsPrepared(alloc, &rep_q, rep_hits[0]);
    try std.testing.expectEqual(@as(usize, 1), rep_ivs.len);
    try std.testing.expectEqual(@as(u32, 0), rep_ivs[0].start);
    try std.testing.expectEqual(@as(u32, 4), rep_ivs[0].end);

    // 3. Disjunction pull-up with repeated branch (direct & wrapped in field_mask):
    //    max_gaps=0 over ordered(["d", any(["a", phrase(["a","a"])]), "c"]) must match "d a a c" (doc 2).
    var pull_q = try prepareJson(&reader, a,
        \\{"field":"body","mode":"interval","source":{"filter":{"max_gaps":0,"source":{"near":{"ordered":true,"slop":4294967295,"sources":[{"term":"d"},{"any":[{"term":"a"},{"phrase":[{"term":"a"},{"term":"a"}]}]},{"term":"c"}]}}}}}
    );
    defer pull_q.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reader.countPrepared(alloc, &pull_q));
    const pull_hits = try reader.searchPrepared(alloc, &pull_q, 10);
    try std.testing.expectEqual(@as(u32, 2), pull_hits[0].doc_id);

    var wrapped_q = try prepareJson(&reader, a,
        \\{"field":"body","mode":"interval","source":{"filter":{"max_gaps":0,"source":{"near":{"ordered":true,"slop":4294967295,"sources":[{"term":"d"},{"any":[{"term":"a"},{"field_mask":{"field":"body","source":{"phrase":[{"term":"a"},{"term":"a"}]}}}]},{"term":"c"}]}}}}}
    );
    defer wrapped_q.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reader.countPrepared(alloc, &wrapped_q));
    const wrapped_hits = try reader.searchPrepared(alloc, &wrapped_q, 10);
    try std.testing.expectEqual(@as(u32, 2), wrapped_hits[0].doc_id);
}

test "ZS-395 nested interval disjunction pull-up, repeating disjunctions, and clamped extend/minimization" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fx = try TestIndex.init();
    defer fx.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(a, io, fx.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "d a b c z" }} }); // doc 0
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "d a a c" }} }); // doc 1
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a b c a b" }} }); // doc 2
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a x x x c" }} }); // doc 3
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "q q r" }} }); // doc 4
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "m x n" }} }); // doc 5
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "m n" }} }); // doc 6
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, fx.path());
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();

    // 1. Nested .or_sources inside phrase must pull up and match doc 0 ("d a b c z").
    var q_nested = try prepareJson(&reader, a,
        \\{"field":"body","mode":"interval","source":{"phrase":[{"term":"d"},{"any":[{"term":"x"},{"phrase":[{"term":"a"},{"any":[{"term":"b"},{"phrase":[{"term":"b"},{"term":"c"}]}]}]}]},{"term":"z"}]}}
    );
    defer q_nested.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reader.countPrepared(alloc, &q_nested));

    // 2. field_mask wrapping disjunction inside .any must pull up and match doc 1 ("d a a c").
    var q_masked = try prepareJson(&reader, a,
        \\{"field":"body","mode":"interval","source":{"phrase":[{"term":"d"},{"any":[{"term":"x"},{"field_mask":{"field":"body","source":{"any":[{"term":"a"},{"phrase":[{"term":"a"},{"term":"a"}]}]}}}]},{"term":"c"}]}}
    );
    defer q_masked.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reader.countPrepared(alloc, &q_masked));

    // 3. Repeated variable-length disjunction in near(ordered=true, slop=0, [S, S]) must match doc 2 ("a b c a b").
    var q_rep = try prepareJson(&reader, a,
        \\{"field":"body","mode":"interval","source":{"near":{"ordered":true,"slop":0,"sources":[{"any":[{"phrase":[{"term":"a"},{"term":"b"}]},{"phrase":[{"term":"a"},{"term":"b"},{"term":"c"}]}]},{"any":[{"phrase":[{"term":"a"},{"term":"b"}]},{"phrase":[{"term":"a"},{"term":"b"},{"term":"c"}]}]}]}}}
    );
    defer q_rep.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reader.countPrepared(alloc, &q_rep));
    const rep_hits = try reader.searchPrepared(alloc, &q_rep, 10);
    try std.testing.expectEqual(@as(u32, 2), rep_hits[0].doc_id);

    // 4. Clamped extend("a", before=5) followed by "c" must NOT falsely match doc 3 ("a x x x c");
    //    only doc 1 ("d a a c", where "a" at pos 2 is genuinely adjacent to "c" at pos 3) matches.
    var q_ext_fp = try prepareJson(&reader, a,
        \\{"field":"body","mode":"interval","source":{"phrase":[{"extend":{"source":{"term":"a"},"before":5,"after":0}},{"term":"c"}]}}
    );
    defer q_ext_fp.deinit();
    const fp_hits = try reader.searchPrepared(alloc, &q_ext_fp, 10);
    try std.testing.expectEqual(@as(usize, 1), fp_hits.len);
    try std.testing.expectEqual(@as(u32, 1), fp_hits[0].doc_id);

    // 5. Equal-window minimization must keep minimum gaps: filter(max_gaps=0, near([extend("q", before=5), "r"])) matches doc 4 ("q q r").
    var q_ext_fn = try prepareJson(&reader, a,
        \\{"field":"body","mode":"interval","source":{"filter":{"max_gaps":0,"source":{"near":{"ordered":true,"slop":4294967295,"sources":[{"extend":{"source":{"term":"q"},"before":5,"after":0}},{"term":"r"}]}}}}}
    );
    defer q_ext_fn.deinit();
    const fn_hits = try reader.searchPrepared(alloc, &q_ext_fn, 10);
    try std.testing.expectEqual(@as(usize, 1), fn_hits.len);
    try std.testing.expectEqual(@as(u32, 4), fn_hits[0].doc_id);

    // 6. repeating(..., count=1) over multi-branch disjunction must not wrap in 1-child near (which resets inner gaps).
    var q_rep1_single = try prepareJson(&reader, a,
        \\{"field":"body","mode":"interval","source":{"filter":{"max_gaps":0,"source":{"repeating":{"count":1,"source":{"near":{"ordered":true,"slop":4294967295,"sources":[{"term":"m"},{"term":"n"}]}}}}}}}
    );
    defer q_rep1_single.deinit();
    var q_rep1_disj = try prepareJson(&reader, a,
        \\{"field":"body","mode":"interval","source":{"filter":{"max_gaps":0,"source":{"repeating":{"count":1,"source":{"any":[{"near":{"ordered":true,"slop":4294967295,"sources":[{"term":"m"},{"term":"n"}]}},{"term":"unmatched"}]}}}}}}
    );
    defer q_rep1_disj.deinit();
    const rep1_s = try reader.searchPrepared(alloc, &q_rep1_single, 10);
    const rep1_d = try reader.searchPrepared(alloc, &q_rep1_disj, 10);
    try std.testing.expectEqual(@as(usize, 1), rep1_s.len);
    try std.testing.expectEqual(@as(u32, 6), rep1_s[0].doc_id);
    try std.testing.expectEqual(@as(usize, 1), rep1_d.len);
    try std.testing.expectEqual(@as(u32, 6), rep1_d[0].doc_id);
}
