//! JSON string analysis into path-qualified posting terms and original JSON byte
//! coordinates. The caller's arena owns output and all failure-path allocations.
const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const json = @import("fields.zig");
const path_mod = @import("path.zig");
const schema_mod = @import("../model/schema.zig");
const cf = @import("../analysis/char_filter.zig");
const multiterm_mod = @import("../query/multiterm.zig");
const execution_mod = @import("../runtime/execution.zig");
const formats_mod = @import("../storage/formats.zig");
const query_memory_mod = @import("../runtime/memory.zig");
const indexing_mod = @import("../analysis/indexing.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");
const positions_mod = @import("../query/positions.zig");
const vector_index_mod = @import("../vector/index.zig");

const std = @import("std");
const TestIndex = index_mod.Index;
const A = std.mem.Allocator;

pub const Token = struct { term: []const u8, position: u32, start: u32, end: u32 };
pub const Result = struct { tokens: []const Token, end_position: u32 };
/// Intersect one complete path prefix before running the text matcher. The final
/// slash belongs to the prefix, so matching cannot enter a sibling or child path.
/// The prefix and matcher storage are owned by the caller's request arena.
pub const ScopedMatcher = struct {
    matcher: *multiterm_mod.Matcher,
    path_prefix: []const u8,
    literal_prefix: []const u8 = "",
    depth: usize = 0,

    pub fn resetPath(self: *@This()) void {
        self.depth = 0;
        self.matcher.resetPath();
    }
    /// The FST point-seeks this exact byte path before enumerating its suffixes.
    /// No concatenated path/text allocation; general matchers retain their state.
    pub fn enterLiteralPrefix(self: *@This()) multiterm_mod.Matcher.Error!void {
        std.debug.assert(self.depth == 0);
        const literal = if (self.matcher.query.kind == .prefix) self.matcher.query.text else self.literal_prefix;
        try self.matcher.charge(self.path_prefix.len);
        try self.matcher.enterLiteralPrefix(literal);
        self.depth = self.path_prefix.len + literal.len;
    }
    pub fn push(self: *@This(), byte: u8) multiterm_mod.Matcher.Error!bool {
        if (self.depth < self.path_prefix.len) {
            try self.matcher.charge(1);
            if (byte != self.path_prefix[self.depth]) return false;
        } else if (!try self.matcher.push(byte)) return false;
        self.depth += 1;
        return true;
    }
    pub fn pop(self: *@This()) void {
        if (self.depth > self.path_prefix.len) self.matcher.pop();
        self.depth -= 1;
    }
    pub fn accept(self: *@This()) bool {
        return self.depth >= self.path_prefix.len and self.matcher.accept();
    }
    pub inline fn nextLiveByte(self: *const @This(), min_byte: u8) ?u8 {
        if (self.depth < self.path_prefix.len) {
            const want = self.path_prefix[self.depth];
            return if (want >= min_byte) want else null;
        }
        return self.matcher.nextLiveByte(min_byte);
    }
};
pub fn decode(a: A, value: []const u8) !struct { path: []const []const u8, text: []const u8 } {
    if (value.len < 10 or value[0] != '@') return error.CorruptFile;
    const separator = std.mem.indexOfScalar(u8, value, '/') orelse return error.CorruptFile;
    const hex = value[1..separator];
    if (hex.len % 2 != 0 or hex.len > 32 * 1024) return error.CorruptFile;
    const bytes = try a.alloc(u8, hex.len / 2);
    for (bytes, 0..) |*out, i| {
        const pair = hex[i * 2 ..][0..2];
        for (pair) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.CorruptFile;
        out.* = std.fmt.parseInt(u8, pair, 16) catch return error.CorruptFile;
    }
    var path: std.ArrayList([]const u8) = .empty;
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (bytes.len - offset < 4 or path.items.len == 128) return error.CorruptFile;
        const size = std.mem.readInt(u32, bytes[offset..][0..4], .little);
        offset += 4;
        if (size > bytes.len - offset) return error.CorruptFile;
        const key = bytes[offset..][0..size];
        if (!std.unicode.utf8ValidateSlice(key)) return error.CorruptFile;
        try path.append(a, key);
        offset += size;
    }
    const text = value[separator + 1 ..];
    if (path.items.len == 0 or !std.unicode.utf8ValidateSlice(text)) return error.CorruptFile;
    return .{ .path = path.items, .text = text };
}
pub fn prefix(a: A, path: []const []const u8, options: json.Options) ![]const u8 {
    if (path.len == 0 or path.len > 128) return error.InvalidQuery;
    var input_bytes: usize = 0;
    for (path) |part| {
        if (!path_mod.fitsSegment(input_bytes, part.len)) return error.InvalidQuery;
        input_bytes += part.len + 4;
    }
    try execution_mod.charge(input_bytes + 1);
    const prepared = try json.prepare(a, .{ .field = 0, .path = path }, options);
    const size = std.math.mul(usize, prepared.encoded_path.len, 2) catch return error.InvalidQuery;
    if (size + 2 > formats_mod.max_term_len) return error.TermTooLong;
    const result = try a.alloc(u8, size + 2);
    result[0] = '@';
    const hex = "0123456789abcdef";
    for (prepared.encoded_path, 0..) |byte, i| {
        result[1 + i * 2] = hex[byte >> 4];
        result[2 + i * 2] = hex[byte & 15];
    }
    result[result.len - 1] = '/';
    return result;
}
pub fn term(a: A, path: []const []const u8, options: json.Options, value: []const u8) ![]const u8 {
    return qualified(a, try prefix(a, path, options), value);
}
fn qualified(a: A, p: []const u8, value: []const u8) ![]const u8 {
    try execution_mod.charge(p.len + value.len + 1);
    if (value.len > formats_mod.max_term_len -| p.len) return error.TermTooLong;
    return std.mem.concat(a, u8, &.{ p, value });
}
const Leaf = struct { path: []const []const u8, text: []const u8, spans: []const cf.Span, origin: u32 };
/// Decoded source coordinates owned by the caller's arena. No raw JSON borrow
/// or validity tag escapes preparation; analysis consumes only these facts.
pub const Input = struct {
    leaves: []const Leaf,
    requested_bytes: usize,
};
pub const Document = struct { encoded: []const u8, input: Input };

/// Column encoding and source traversal share one checked preparation lifetime.
/// Allocator belongs to the caller's arena, including partial failure cleanup.
/// The encoded image has the column allocator budget; source scratch retains
/// the separate analyzed-text budget, including subsequent analyzer allocations.
pub fn prepare(a: A, options: json.Options, raw: []const u8) !Document {
    const encoded = try json.encode(a, options, raw);
    return .{ .encoded = encoded, .input = try sourceInput(a, options, raw) };
}
fn sourceInput(a: A, options: json.Options, raw: []const u8) !Input {
    var memory = query_memory_mod.Budget{ .backing = a, .max_bytes = options.max_bytes };
    const bounded_a = memory.allocator();
    try execution_mod.charge(raw.len + 1);
    const leaves = decodeSource(bounded_a, options, raw) catch |err| return if (err == error.OutOfMemory and memory.limited) error.QueryTooComplex else err;
    return .{ .leaves = leaves, .requested_bytes = memory.requested };
}
fn decodeSource(a: A, options: json.Options, raw: []const u8) ![]const Leaf {
    var source = Source{ .a = a, .raw = raw, .options = options };
    try source.value(0);
    source.spaces();
    if (source.at != raw.len) return error.InvalidJson;
    return source.leaves.items;
}
const Source = struct {
    a: A,
    raw: []const u8,
    options: json.Options,
    at: usize = 0,
    leaves: std.ArrayList(Leaf) = .empty,
    path: std.ArrayList([]const u8) = .empty,
    fn spaces(s: *@This()) void {
        while (s.at < s.raw.len and std.ascii.isWhitespace(s.raw[s.at])) s.at += 1;
    }
    fn take(s: *@This(), c: u8) !void {
        s.spaces();
        if (s.at == s.raw.len or s.raw[s.at] != c) return error.InvalidJson;
        s.at += 1;
    }
    fn string(s: *@This(), offsets: bool) !struct { text: []const u8, spans: []const cf.Span, origin: u32 } {
        s.spaces();
        const start = s.at;
        try s.take('"');
        var cursor = s.at;
        while (s.at < s.raw.len and s.raw[s.at] != '"') {
            if (s.raw[s.at] == '\\') s.at += 1;
            if (s.at == s.raw.len) return error.InvalidJson;
            s.at += 1;
        }
        try s.take('"');
        const decoded = try std.json.parseFromSliceLeaky([]const u8, s.a, s.raw[start..s.at], .{ .allocate = .alloc_always });
        if (!offsets) return .{ .text = decoded, .spans = &.{}, .origin = @intCast(start + 1) };
        var spans: std.ArrayList(cf.Span) = .empty;
        while (cursor < s.at - 1) {
            try execution_mod.charge(1);
            const begin = cursor;
            var width: usize = 1;
            const escaped = s.raw[cursor] == '\\';
            if (escaped) {
                cursor += 2;
                if (s.raw[begin + 1] == 'u') {
                    const high = try std.fmt.parseInt(u16, s.raw[cursor .. cursor + 4], 16);
                    cursor += 4;
                    var scalar: u21 = high;
                    if (high >= 0xd800 and high <= 0xdbff) {
                        const low = try std.fmt.parseInt(u16, s.raw[cursor + 2 .. cursor + 6], 16);
                        cursor += 6;
                        scalar = 0x10000 + (@as(u21, high) - 0xd800) * 1024 + (@as(u21, low) - 0xdc00);
                    }
                    width = std.unicode.utf8CodepointSequenceLength(scalar) catch return error.InvalidJson;
                }
            } else cursor += 1;
            try spans.appendNTimes(s.a, .{ .start = @intCast(begin), .end = @intCast(cursor), .exact = !escaped }, width);
        }
        if (spans.items.len != decoded.len) return error.InvalidJson;
        return .{ .text = decoded, .spans = spans.items, .origin = @intCast(start + 1) };
    }
    fn value(s: *@This(), depth: usize) anyerror!void {
        try execution_mod.charge(1);
        if (depth > s.options.max_depth) return error.JsonTooComplex;
        s.spaces();
        if (s.at == s.raw.len) return error.InvalidJson;
        switch (s.raw[s.at]) {
            '{' => {
                s.at += 1;
                s.spaces();
                if (s.at < s.raw.len and s.raw[s.at] == '}') {
                    s.at += 1;
                    return;
                }
                while (true) {
                    const key = try s.string(false);
                    try s.take(':');
                    const previous = s.path.items.len;
                    if (s.options.expand_dots) {
                        var parts = std.mem.splitScalar(u8, key.text, '.');
                        while (parts.next()) |part| try s.path.append(s.a, part);
                    } else try s.path.append(s.a, key.text);
                    try s.value(depth + 1);
                    s.path.items.len = previous;
                    s.spaces();
                    if (s.at < s.raw.len and s.raw[s.at] == '}') {
                        s.at += 1;
                        break;
                    }
                    try s.take(',');
                }
            },
            '[' => {
                s.at += 1;
                s.spaces();
                if (s.at < s.raw.len and s.raw[s.at] == ']') {
                    s.at += 1;
                    return;
                }
                while (true) {
                    try s.value(depth + 1);
                    s.spaces();
                    if (s.at < s.raw.len and s.raw[s.at] == ']') {
                        s.at += 1;
                        break;
                    }
                    try s.take(',');
                }
            },
            '"' => {
                const text = try s.string(true);
                if (s.leaves.items.len == s.options.max_values) return error.JsonTooComplex;
                try s.leaves.append(s.a, .{ .path = try s.a.dupe([]const u8, s.path.items), .text = text.text, .spans = text.spans, .origin = text.origin });
            },
            else => while (s.at < s.raw.len and std.mem.indexOfScalar(u8, ",]} \t\r\n", s.raw[s.at]) == null) {
                s.at += 1;
            },
        }
    }
};
pub fn analyze(a: A, schema: *const schema_mod.Schema, field: u16, raw: []const u8, position: u32, byte_base: u32) !Result {
    if (field >= schema.numFields() or schema.field(field).type != .json or !schema.field(field).json_options.analyzed_strings) return error.InvalidQuery;
    const options = schema.field(field).json_options;
    var memory = query_memory_mod.Budget{ .backing = a, .max_bytes = options.max_bytes };
    return checkedAnalysis(memory.allocator(), schema, field, raw, position, byte_base) catch |err| return if (err == error.OutOfMemory and memory.limited) error.QueryTooComplex else err;
}
fn checkedAnalysis(a: A, schema: *const schema_mod.Schema, field: u16, raw: []const u8, position: u32, byte_base: u32) !Result {
    const options = schema.field(field).json_options;
    if (raw.len > options.max_bytes) return error.JsonTooComplex;
    try execution_mod.charge(raw.len + 1);
    try json.validateText(a, options, raw);
    return analyzeLeaves(a, schema, field, try decodeSource(a, options, raw), position, byte_base);
}
/// Consumes owned decoded facts; provider execution remains at the writer's
/// original analysis boundary. Source and analyzer share one byte allowance.
pub fn analyzeInput(a: A, schema: *const schema_mod.Schema, field: u16, input: Input, position: u32, byte_base: u32) !Result {
    if (field >= schema.numFields() or schema.field(field).type != .json or !schema.field(field).json_options.analyzed_strings) return error.InvalidQuery;
    // Preparation precedes writer mutation; cancellation must remain live at
    // this consumption boundary, including JSON with no string leaves.
    try execution_mod.charge(0);
    var memory = query_memory_mod.Budget{ .backing = a, .max_bytes = schema.field(field).json_options.max_bytes, .requested = input.requested_bytes };
    return analyzeLeaves(memory.allocator(), schema, field, input.leaves, position, byte_base) catch |err| return if (err == error.OutOfMemory and memory.limited) error.QueryTooComplex else err;
}
fn analyzeLeaves(a: A, schema: *const schema_mod.Schema, field: u16, leaves: []const Leaf, position: u32, byte_base: u32) !Result {
    const def = schema.field(field);
    const options = def.json_options;
    var tokens: std.ArrayList(Token) = .empty;
    const analyzer = try schema.configureAnalyzer(a, def);
    var current = position;
    for (leaves, 0..) |leaf, i| {
        if (i != 0) current = std.math.add(u32, current, def.position_gap) catch return error.TooManyPositions;
        const indexed = try indexing_mod.collect(a, &analyzer, leaf.text, schema.indexSynonymMap(field), def.index_synonym_keep_original, def.index_graph);
        const p = try prefix(a, leaf.path, options);
        for (indexed.tokens) |token| {
            if (token.start > token.end or token.end > leaf.spans.len) return error.InvalidTokenGraph;
            const start: u32 = if (token.start < leaf.spans.len) leaf.spans[token.start].start else if (leaf.spans.len != 0) leaf.spans[leaf.spans.len - 1].end else leaf.origin;
            const end: u32 = if (token.end > token.start) leaf.spans[token.end - 1].end else start;
            try tokens.append(a, .{
                .term = try qualified(a, p, token.text),
                .position = std.math.add(u32, current, token.pos) catch return error.TooManyPositions,
                .start = std.math.add(u32, byte_base, start) catch return error.FieldTooLong,
                .end = std.math.add(u32, byte_base, end) catch return error.FieldTooLong,
            });
        }
        current = std.math.add(u32, current, indexed.end_position) catch return error.TooManyPositions;
    }
    return .{ .tokens = tokens.items, .end_position = current };
}

test "JSON analyzed source paths surrogate escapes offsets positions and prefix identity" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json, .analyzer = "whitespace", .position_gap = 10, .json_options = .{ .analyzed_strings = true } });
    const raw = "{\"a.b\":[\"HELLO \\uD83D\\uDE00\",\"end\"],\"a\":{\"b\":\"\\u00e9\"},\"n\":123}";
    const result = try analyze(alloc, &schema, 0, raw, 5, 7);
    try std.testing.expectEqual(@as(usize, 4), result.tokens.len);
    try std.testing.expectEqualStrings(try term(alloc, &.{"a.b"}, .{}, "hello"), result.tokens[0].term);
    try std.testing.expectEqualStrings(try term(alloc, &.{"a.b"}, .{}, "😀"), result.tokens[1].term);
    try std.testing.expectEqualStrings(try term(alloc, &.{ "a", "b" }, .{}, "é"), result.tokens[3].term);
    try std.testing.expect(!std.mem.eql(u8, result.tokens[0].term, try term(alloc, &.{ "a", "b" }, .{}, "hello")));
    const first = std.mem.indexOf(u8, raw, "HELLO").?;
    const escaped = std.mem.indexOf(u8, raw, "\\uD83D").?;
    const accented = std.mem.indexOf(u8, raw, "\\u00e9").?;
    try std.testing.expectEqual(@as(u32, @intCast(first + 7)), result.tokens[0].start);
    try std.testing.expectEqual(@as(u32, @intCast(first + 12)), result.tokens[0].end);
    try std.testing.expectEqual(@as(u32, @intCast(escaped + 7)), result.tokens[1].start);
    try std.testing.expectEqual(@as(u32, @intCast(escaped + 19)), result.tokens[1].end);
    try std.testing.expectEqual(@as(u32, @intCast(accented + 7)), result.tokens[3].start);
    try std.testing.expectEqual(@as(u32, @intCast(accented + 13)), result.tokens[3].end);
    for (result.tokens, [_]u32{ 5, 6, 17, 28 }) |token, pos| try std.testing.expectEqual(pos, token.position);
    try std.testing.expectEqual(@as(u32, 29), result.end_position);
    const null_key = try term(alloc, &.{"\x00"}, .{}, "value");
    try std.testing.expect(std.unicode.utf8ValidateSlice(null_key));
    var empty_matcher = try multiterm_mod.Matcher.init(a, .{ .field = 0, .kind = .regex, .text = "" });
    defer empty_matcher.deinit();
    const empty_prefix = try prefix(alloc, &.{"a.b"}, .{});
    var scoped = ScopedMatcher{ .matcher = &empty_matcher, .path_prefix = empty_prefix };
    try std.testing.expect(!scoped.accept());
    try std.testing.expect(!try scoped.push('x'));
    for (empty_prefix) |byte| try std.testing.expect(try scoped.push(byte));
    try std.testing.expect(scoped.accept());
    try std.testing.expect(!try scoped.push('x'));
    try std.testing.expect(scoped.accept());
    for (empty_prefix) |_| scoped.pop();
    try std.testing.expect(!scoped.accept());
    try std.testing.expectError(error.InvalidJson, analyze(alloc, &schema, 0, "{\"n\":1,\"n\":2}", 0, 0));
}

test "JSON analyzed postings phrase graph BM25 highlight filters update merge snapshot and errors" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json, .analyzer = "whitespace", .offsets = true, .multi_valued = true, .position_gap = 10, .json_options = .{ .analyzed_strings = true } });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "graph", .type = .json, .offsets = true, .stop_words = &.{"the"}, .query_synonyms = &.{.{ .input = "ny", .output = "new york" }}, .json_options = .{ .analyzed_strings = true, .expand_dots = true } });
    _ = try schema.addField(.{ .name = "vec", .type = .vector, .dimensions = 2, .metric = .l2 });
    const docs = [_][]const u8{
        "{\"title\":\"RED fox\",\"arr\":[\"red\",\"fox\"],\"a.b\":\"literal\",\"a\":{\"b\":\"nested\"},\"emoji\":\"\\uD83D\\uDE00\",\"n\":123,\"s\":\"123\"}",
        "{\"title\":\"red red fox\",\"n\":124}",
        "{\"other\":\"red fox\",\"flag\":true}",
        "{}",
    };
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    for (docs, 0..) |doc, i| {
        const id = [_]u8{@as(u8, @intCast(i)) + 'A'};
        const vector = [2]f32{ @floatFromInt(i), 0 };
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = doc }, .{ .field_id = 1, .value = &id }, .{ .field_id = 2, .value = if (i == 0) "{\"place.name\":\"new york city\",\"hole\":\"red the fox\"}" else "{\"place\":{\"name\":\"ny city\"},\"hole\":\"red fox\"}" } }, .vectors = &.{.{ .field_id = 3, .values = &vector }} });
        if (i == 0) try w.flushSegment();
    }
    try w.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]struct { query: []const u8, count: u64 }{
        .{ .query = "meta.title:red", .count = 2 },
        .{ .query = "meta.title:r*", .count = 2 },
        .{ .query = "meta.title:/r.d/", .count = 2 },
        .{ .query = "meta.title:rxd~1", .count = 2 },
        .{ .query = "meta.other:r*", .count = 1 },
        .{ .query = "meta.a\\.b:/literal/", .count = 1 },
        .{ .query = "meta.a.b:/literal/", .count = 0 },
        .{ .query = "meta.title:\"red fox\"", .count = 2 },
        .{ .query = "meta.other:\"red fox\"", .count = 1 },
        .{ .query = "meta.arr:\"red fox\"", .count = 0 },
        .{ .query = "meta.arr:\"red fox\"~10", .count = 1 },
        .{ .query = "meta.a\\.b:literal", .count = 1 },
        .{ .query = "meta.a.b:nested", .count = 1 },
        .{ .query = "meta.a.b:literal", .count = 0 },
        .{ .query = "meta.emoji:😀", .count = 1 },
        .{ .query = "meta.n:123", .count = 1 },
        .{ .query = "meta.s:123", .count = 0 },
        .{ .query = "meta.s:\"123\"", .count = 1 },
        .{ .query = "meta.flag:true", .count = 1 },
        .{ .query = "graph.place.name:\"ny city\"", .count = 4 },
        .{ .query = "graph.place\\.name:\"ny city\"", .count = 4 },
        .{ .query = "graph.hole:\"red the fox\"", .count = 1 },
        .{ .query = "graph.hole:\"red fox\"", .count = 3 },
    }) |case| {
        const query = try zs.query_parser.parse(alloc, &old.schema, case.query);
        const count = try old.count(alloc, query);
        if (count != case.count) std.debug.print("JSON query {s}: expected {d}, got {d}\n", .{ case.query, case.count, count });
        try std.testing.expectEqual(case.count, count);
        try std.testing.expectEqualSlices(zs.search.Hit, try old.searchExhaustive(alloc, query, 10), try old.search(alloc, query, 10));
    }
    for ([_]multiterm_mod.Kind{ .prefix, .wildcard, .regex, .fuzzy, .fuzzy_prefix }) |kind| {
        const pattern: []const u8 = switch (kind) {
            .prefix => "r",
            .wildcard => "r*d",
            .regex => "r.d",
            .fuzzy, .fuzzy_prefix => "rxd",
            else => unreachable,
        };
        const scoped_query = zs.search.Query{ .root = .{ .multi_term = .{ .field = 0, .json_path = &.{"title"}, .kind = kind, .text = pattern, .max_edits = 1, .rewrite = .top_terms_blended } } };
        try std.testing.expectEqual(@as(u64, 2), try old.count(alloc, scoped_query));
        try std.testing.expectEqualSlices(zs.search.Hit, try old.searchExhaustive(alloc, scoped_query, 10), try old.search(alloc, scoped_query, 10));
    }
    const descendant = zs.search.Query{ .root = .{ .multi_term = .{ .field = 0, .json_path = &.{ "title", "child" }, .kind = .wildcard, .text = "*" } } };
    try std.testing.expectEqual(@as(u64, 0), try old.count(alloc, descendant));
    const capped = zs.search.Query{ .root = .{ .multi_term = .{ .field = 0, .json_path = &.{"title"}, .kind = .prefix, .text = "", .max_expansions = 1 } } };
    try std.testing.expectError(error.TooManyTerms, old.count(alloc, capped));
    var invalid_scope = capped;
    invalid_scope.root.multi_term.json_path = null;
    try std.testing.expectError(error.InvalidQuery, old.count(alloc, invalid_scope));
    invalid_scope.root.multi_term.json_path = &.{};
    try std.testing.expectError(error.InvalidQuery, old.count(alloc, invalid_scope));
    invalid_scope.root.multi_term.json_path = &.{"title"};
    invalid_scope.root.multi_term.field = 1;
    try std.testing.expectError(error.InvalidQuery, old.count(alloc, invalid_scope));
    var positional = try positions_mod.prepareJson(&old, a,
        \\{"field":"meta","source":{"phrase":[{"pattern":{"kind":"wildcard","text":"r*d","json_path":["title"]}},{"pattern":{"kind":"prefix","text":"fo","json_path":["title"]}}]}}
    );
    defer positional.deinit();
    try std.testing.expectEqual(@as(u64, 2), try old.countPrepared(alloc, &positional));
    const query = try zs.query_parser.parse(alloc, &old.schema, "meta.title:red");
    const hits = try old.search(alloc, query, 10);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    // Independent BM25: three string-bearing JSON documents, total13 tokens,
    // title:red df2, root token lengths8,3,2. Typed leaves do not add norms.
    const idf: f64 = @log(1.0 + 1.5 / 2.5);
    for (hits, [_]u32{ 1, 0 }) |hit, segment| {
        try std.testing.expectEqual(segment, hit.segment_ord);
        try std.testing.expectEqual(@as(u32, 0), hit.doc_id);
        const frequency: f64 = if (hit.segment_ord == 0) 1 else 2;
        const length: f64 = if (hit.segment_ord == 0) 8 else 3;
        const expected: f32 = @floatCast(idf * frequency * 2.2 / (frequency + 1.2 * (0.25 + 0.75 * length / (13.0 / 3.0))));
        try std.testing.expectApproxEqAbs(expected, hit.score, 0.00001);
    }
    var prepared = try old.prepare(a, query);
    defer prepared.deinit();
    for ([_]vector_index_mod.Options{ .{ .mode = .exact }, .{ .mode = .ann, .visit_limit = 1 } }) |options| {
        const result = try old.knnSearchPrepared(alloc, 3, &.{ 3, 0 }, 1, &prepared, options);
        try std.testing.expectEqual(@as(usize, 1), result.hits.len);
        const address = result.hits[0];
        const fields = try old.storedFieldsEncoded(alloc, .{ .segment_ord = address.segment_ord, .doc_id = address.doc_id, .score = 0 });
        var identifiers: usize = 0;
        for (fields) |field| if (field.field_id == 1) {
            identifiers += 1;
            try std.testing.expectEqualStrings("B", field.value);
        };
        try std.testing.expectEqual(@as(usize, 1), identifiers);
    }
    var offsets = try old.termOffsets(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer offsets.deinit();
    try std.testing.expectEqual(@as(usize, 8), offsets.entries.len);
    const emoji = try zs.query_parser.parse(alloc, &old.schema, "meta.emoji:😀");
    var highlighted = try old.highlight(a, emoji, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlighted.deinit();
    try std.testing.expectEqual(@as(usize, 1), highlighted.ranges.len);
    try std.testing.expectEqualStrings("\\uD83D\\uDE00", highlighted.text[highlighted.ranges[0].start..highlighted.ranges[0].end]);
    var explanation = try old.explain(a, query, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer explanation.deinit();
    try std.testing.expect(explanation.root.matched);
    try std.testing.expect(std.mem.indexOf(u8, explanation.root.description, "JSON path=[\"title\"] term=red") != null);
    try std.testing.expectEqual(@as(usize, 1), try w.updateEncodedDocument("id", "B", .{ .fields = &.{ .{ .field_id = 0, .value = "{\"title\":\"blue fox\"}" }, .{ .field_id = 1, .value = "B" } } }));
    var nrt = try w.reader();
    defer nrt.deinit();
    try std.testing.expectEqual(@as(u64, 1), try nrt.count(alloc, query));
    try std.testing.expectEqual(@as(u64, 2), try old.countPrepared(alloc, &prepared));
    try std.testing.expectError(error.StalePreparedQuery, nrt.countPrepared(alloc, &prepared));
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(query));
    try w.optimize();
    try w.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(u64, 0), try merged.count(alloc, query));
    try std.testing.expectEqual(@as(u64, 1), try merged.count(alloc, try zs.query_parser.parse(alloc, &merged.schema, "meta.title:blue")));
    try zs.integrity.checkIndex(a, io, path);
}

test "JSON analyzed bounded allocations cancellation char origins and index graph" {
    const a = std.testing.allocator;
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    try std.testing.expectError(error.InvalidJsonConfig, schema.addField(.{ .name = "bad", .type = .json, .indexed = false, .json_options = .{ .analyzed_strings = true } }));
    _ = try schema.addField(.{ .name = "meta", .type = .json, .json_options = .{ .analyzed_strings = true }, .index_graph = .{ .mode = .flatten }, .index_synonyms = &.{.{ .input = "ny", .output = "new york" }}, .analysis_chain = .{ .tokenizer = .whitespace, .filters = &.{.ascii_lowercase}, .char_filters = &.{.{ .kind = .mapping, .mappings = &.{.{ .from = "_", .to = " " }} }} } });
    _ = try schema.addField(.{ .name = "limited", .type = .json, .json_options = .{ .analyzed_strings = true, .max_bytes = 64 } });
    _ = try schema.addField(.{ .name = "empty", .type = .json, .json_options = .{ .analyzed_strings = true }, .analysis_chain = .{ .tokenizer = .keyword, .char_filters = &.{.{ .kind = .regex_capture, .mappings = &.{.{ .from = "^$", .to = "x" }} }} } });
    const Check = struct {
        fn run(allocator: A, s: *const schema_mod.Schema) !void {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const result = try analyze(alloc, s, 0, "{\"a\\\"/😀\":\"NY_city\",\"nul\\u0000\":\"\\u00e9\"}", 0, 0);
            try std.testing.expectEqual(@as(usize, 5), result.tokens.len);
            const decoded = try decode(alloc, result.tokens[0].term);
            try std.testing.expectEqualStrings("a\"/😀", decoded.path[0]);
            const accent = result.tokens[4];
            try std.testing.expectEqual(@as(u32, 6), accent.end - accent.start);
        }
    };
    try allocation_test_mod.checkAllFailures(a, Check.run, .{&schema});
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const empty = try analyze(alloc, &schema, 2, "{\"empty\":\"\"}", 0, 0);
    try std.testing.expectEqual(@as(usize, 1), empty.tokens.len);
    try std.testing.expectEqual(@as(u32, 10), empty.tokens[0].start);
    try std.testing.expectEqual(empty.tokens[0].start, empty.tokens[0].end);
    try std.testing.expectError(error.QueryTooComplex, analyze(alloc, &schema, 1, "{\"a\":\"test\"}", 0, 0));
    for ([_][]const u8{ "{\"a\":\"\\uD800\"}", "{\"a\":\"\\uDC00\"}", "{\"a\":\"\\q\"}" }) |raw| try std.testing.expectError(error.InvalidJson, analyze(alloc, &schema, 0, raw, 0, 0));
    try std.testing.expectError(error.CorruptFile, decode(alloc, "@01000000zz/a"));
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 100_000 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.SearchCancelled, analyze(alloc, &schema, 0, "{}", 0, 0));
    cancelled.store(false, .release);
    scope.max_work = 1;
    try std.testing.expectError(error.QueryTooComplex, analyze(alloc, &schema, 0, "{}", 0, 0));
}

test "JSON analyzed multiple root values preserve positions offset gap and independently owned highlight" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json, .analyzer = "whitespace", .offsets = true, .multi_valued = true, .position_gap = 2, .offset_gap = 3, .json_options = .{ .analyzed_strings = true } });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const first = "{\"t\":\"first\"}";
    const second = "{\"t\":\"second\"}";
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = first }, .{ .field_id = 0, .value = second } } });
    try writer.commit();
    var retained: zs.highlight.Result = undefined;
    {
        var reader = try zs.IndexReader.open(a, io, path);
        defer reader.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const phrase = try zs.query_parser.parse(alloc, &reader.schema, "meta.t:\"first second\"~2");
        try std.testing.expectEqual(@as(u64, 1), try reader.count(alloc, phrase));
        try std.testing.expectEqual(@as(u64, 0), try reader.count(alloc, try zs.query_parser.parse(alloc, &reader.schema, "meta.t:\"first second\"")));
        var offsets = try reader.termOffsets(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
        defer offsets.deinit();
        try std.testing.expectEqual(@as(u32, 0), offsets.entries[0].position);
        try std.testing.expectEqual(@as(u32, 3), offsets.entries[1].position);
        try std.testing.expectEqual(@as(u32, first.len + 3 + 6), offsets.entries[1].start);
        retained = try reader.highlight(a, phrase, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    }
    defer retained.deinit();
    try std.testing.expectEqual(@as(usize, 2), retained.values.len);
    try std.testing.expectEqual(@as(usize, 2), retained.ranges.len);
    try std.testing.expectEqualStrings("first", retained.text[retained.ranges[0].start..retained.ranges[0].end]);
    try std.testing.expectEqualStrings("second", retained.text[retained.ranges[1].start..retained.ranges[1].end]);
    try zs.integrity.checkIndex(a, io, path);
}

test "JSON analyzed pinned native common hits preserving different scores positions and grammar" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json, .analyzer = "whitespace", .position_gap = 10, .json_options = .{ .analyzed_strings = true } });
    _ = try schema.addField(.{ .name = "expanded", .type = .json, .analyzer = "whitespace", .position_gap = 10, .json_options = .{ .analyzed_strings = true, .expand_dots = true } });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const input = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fixtures/json_text_docs.jsonl", alloc, .limited(100_000));
    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    while (lines.next()) |line| {
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, alloc, line, .{});
        const meta = try std.json.Stringify.valueAlloc(alloc, doc.object.get("meta").?, .{});
        const expanded = try std.json.Stringify.valueAlloc(alloc, doc.object.get("expanded").?, .{});
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = meta }, .{ .field_id = 1, .value = expanded } } });
    }
    try w.commit();
    var r = try zs.IndexReader.open(a, io, path);
    defer r.deinit();
    for ([_][]const u8{ "testdata/fixtures/tantivy_json_text.tsv", "testdata/fixtures/lucene_json_text.tsv" }, [_]usize{ 12, 11 }) |oracle_path, wanted| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, oracle_path, alloc, .limited(100_000));
        var rows = std.mem.tokenizeScalar(u8, bytes, '\n');
        var count: usize = 0;
        while (rows.next()) |row| {
            var parts = std.mem.splitScalar(u8, row, '\t');
            const text = parts.next().?;
            if (std.mem.eql(u8, text, "P")) continue;
            const expected = parts.next().?;
            const query = try zs.query_parser.parse(alloc, &r.schema, text);
            const hits = try r.search(alloc, query, 10);
            try std.testing.expectEqualSlices(zs.search.Hit, try r.searchExhaustive(alloc, query, 10), hits);
            var found = @as([4]bool, @splat(false));
            for (hits) |hit| {
                try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
                found[hit.doc_id] = true;
            }
            var ids = std.mem.tokenizeScalar(u8, expected, ',');
            var expected_count: usize = 0;
            while (ids.next()) |id| {
                try std.testing.expect(found[try std.fmt.parseInt(usize, id, 10)]);
                expected_count += 1;
            }
            try std.testing.expectEqual(expected_count, hits.len);
            count += 1;
        }
        try std.testing.expectEqual(wanted, count);
    }
    try zs.integrity.checkIndex(a, io, path);
}

test "JSON prepared source owns decoded facts without raw borrow and carries analysis budget" {
    const a = std.testing.allocator;
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json, .json_options = .{ .analyzed_strings = true }, .offsets = true });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const raw = try scratch.dupe(u8, "{\"x\":\"Alpha beta\"}");
    const prepared = try prepare(scratch, schema.field(0).json_options, raw);
    @memset(raw, ' ');
    const result = try analyzeInput(scratch, &schema, 0, prepared.input, 7, 100);
    try std.testing.expectEqual(@as(usize, 2), result.tokens.len);
    try std.testing.expectEqual(@as(u32, 7), result.tokens[0].position);
    try std.testing.expectEqual(@as(u32, 106), result.tokens[0].start);
    try std.testing.expect(std.mem.endsWith(u8, result.tokens[0].term, "/alpha"));
    try json.validate(schema.field(0).json_options, prepared.encoded);
    var exhausted = prepared.input;
    exhausted.requested_bytes = schema.field(0).json_options.max_bytes;
    try std.testing.expectError(error.QueryTooComplex, analyzeInput(scratch, &schema, 0, exhausted, 0, 0));
    const empty = try prepare(scratch, schema.field(0).json_options, "{\"x\":1}");
    var cancelled = std.atomic.Value(bool).init(true);
    {
        var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 100 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.SearchCancelled, analyzeInput(scratch, &schema, 0, empty.input, 0, 0));
        try std.testing.expectEqual(@as(usize, 0), scope.work.load(.monotonic));
    }
    const AllocationCase = struct {
        fn run(backing: A, options: json.Options) !void {
            var owned = std.heap.ArenaAllocator.init(backing);
            defer owned.deinit();
            _ = try prepare(owned.allocator(), options, "{\"x\":\"a\\uD83D\\uDE00 b\"}");
        }
    };
    try allocation_test_mod.checkAllFailures(a, AllocationCase.run, .{schema.field(0).json_options});
}
