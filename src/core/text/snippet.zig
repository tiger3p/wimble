//! Match ranges and bounded Unicode-safe snippet formatting.
//! Query matching lives in query/inspect/highlight; IndexReader owns the result lifetime.
const allocation_test_mod = @import("../testing/allocations.zig");
const passage_score_mod = @import("../query/score/passage.zig");
const token_offsets_mod = @import("../storage/token_offsets.zig");
const sentence_break_mod = @import("sentence_break.zig");
const index_mod = @import("../testing/index.zig");
const spans_mod = @import("../query/spans.zig");
const execution_mod = @import("../runtime/execution.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");

const std = @import("std");

const TestIndex = index_mod.Index;
const A = std.mem.Allocator;
pub const Range = struct { start: u32, end: u32 };
pub const Options = struct {
    max_bytes: usize = 32 * 1024 * 1024,
    max_work: usize = 1_000_000,
    max_ranges: usize = 100_000,
    max_passages: usize = 3,
    passage_chars: usize = 160,
    /// Sentence punctuation with bounded scalar-length fallback; not locale UAX-29.
    passage_mode: enum { window, sentence, unicode_sentence } = .window,
    /// Unicode16 default rules plus CLDR46 locale suppression/fallback to root.
    sentence_locale: []const u8 = "root",
    sentence_suppressions: []const []const u8 = &.{},
    /// BM25 passage lengths and starts count Unicode scalars; result ranges are bytes.
    passage_scorer: enum { match_count, bm25 } = .match_count,
    passage_parameters: passage_score_mod.Parameters = .{},
};
pub const Passage = struct { start: u32, end: u32, matches: usize, html: []const u8, score: f32 = 0 };
pub const Result = struct {
    allocator: A,
    storage: *std.heap.ArenaAllocator,
    matched: bool,
    text: []const u8,
    ranges: []const Range,
    /// Byte ranges of original values within text, separated by the field's offset gap.
    values: []const Range = &.{},
    passages: []const Passage,
    pub fn deinit(self: *Result) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};
pub const Context = struct {
    allocator: A,
    /// Optional actually-freeing scratch allocator, sharing the retained byte cap.
    scratch_allocator: ?A = null,
    options: Options,
    work: usize = 0,
    ranges: std.ArrayList(Range) = .empty,
    value_ranges: []const Range = &.{},
    /// Structured JSON must not paint syntax or unrelated leaves between tokens.
    individual_token_ranges: bool = false,
    document_terms: std.StringHashMapUnmanaged(struct { id: u32, frequency: u32 }) = .empty,
    score_events: std.ArrayList(struct { term: u32, range: Range }) = .empty,
    pub fn documentTokens(self: *Context, tokens: []const token_offsets_mod.Entry) !void {
        if (self.options.passage_scorer != .bm25) return;
        try self.options.passage_parameters.validate();
        const scratch = self.scratch_allocator orelse self.allocator;
        for (tokens) |token| {
            try self.charge(token.term.len + 1);
            const term = try self.document_terms.getOrPut(scratch, token.term);
            if (!term.found_existing) term.value_ptr.* = .{ .id = self.document_terms.count() - 1, .frequency = 0 };
            term.value_ptr.frequency = std.math.add(u32, term.value_ptr.frequency, 1) catch return error.QueryTooComplex;
        }
    }
    pub fn scoreToken(self: *Context, token: token_offsets_mod.Entry) !void {
        if (self.individual_token_ranges) try self.add(token.start, token.end);
        if (self.options.passage_scorer != .bm25 or token.start == token.end) return;
        try self.charge(token.term.len + 1);
        if (self.score_events.items.len >= self.options.max_ranges) return error.QueryTooComplex;
        const term = self.document_terms.get(token.term) orelse return error.CorruptFile;
        try self.score_events.append(self.scratch_allocator orelse self.allocator, .{ .term = term.id, .range = .{ .start = token.start, .end = token.end } });
    }
    pub fn scorePosition(self: *Context, tokens: []const token_offsets_mod.Entry, term: []const u8, position: u32) !void {
        if (self.options.passage_scorer != .bm25 and !self.individual_token_ranges) return;
        for (try self.positionTokens(tokens, position, position)) |token| {
            try self.charge(1 + @min(token.term.len, term.len));
            if (std.mem.eql(u8, token.term, term)) try self.scoreToken(token);
        }
    }
    pub fn scoreSource(self: *Context, tokens: []const token_offsets_mod.Entry, first: u32, last: u32, source: spans_mod.Source, depth: usize) anyerror!void {
        if (self.options.passage_scorer != .bm25 and !self.individual_token_ranges) return;
        try self.charge(1);
        if (depth > 64) return error.QueryTooComplex;
        switch (source) {
            .term => |term| for (try self.positionTokens(tokens, first, last)) |token| {
                try self.charge(1 + @min(token.term.len, term.len));
                if (std.mem.eql(u8, token.term, term)) try self.scoreToken(token);
            },
            .or_sources, .phrase => |children| for (children) |child| try self.scoreSource(tokens, first, last, child, depth + 1),
            .near => |near| for (near.sources) |child| try self.scoreSource(tokens, first, last, child, depth + 1),
            .positioned => |positioned| for (positioned.terms) |term| try self.scoreSource(tokens, first, last, .{ .term = term }, depth + 1),
            .filter => |v| try self.scoreSource(tokens, first, last, v.source.*, depth + 1),
            .repeating => |v| try self.scoreSource(tokens, first, last, v.source.*, depth + 1),
            .position_range => |v| try self.scoreSource(tokens, first, last, v.source.*, depth + 1),
            .extend => |v| try self.scoreSource(tokens, first, last, v.source.*, depth + 1),
            .relation => |v| try self.scoreSource(tokens, first, last, v.source.*, depth + 1),
            .excluding => |v| try self.scoreSource(tokens, first, last, v.include.*, depth + 1),
            .containing, .within => |pair| {
                try self.scoreSource(tokens, first, last, pair.big.*, depth + 1);
                try self.scoreSource(tokens, first, last, pair.little.*, depth + 1);
            },
            .field_mask => for (try self.positionTokens(tokens, first, last)) |token| {
                try self.charge(1);
                // Projected matches use target text's term identity/frequency.
                try self.scoreToken(token);
            },
            .none => {},
        }
    }
    pub fn charge(self: *Context, n: usize) !void {
        try execution_mod.charge(n);
        if (n > self.options.max_work -| self.work) return error.QueryTooComplex;
        self.work += n;
    }
    fn firstValue(self: *Context, start: u32) !usize {
        var lo: usize = 0;
        var hi = self.value_ranges.len;
        while (lo < hi) {
            try self.charge(1);
            const mid = lo + (hi - lo) / 2;
            if (self.value_ranges[mid].end <= start) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
    fn appendRange(self: *Context, start: u32, end: u32) !void {
        try self.charge(1);
        if (start >= end) return;
        if (self.ranges.items.len == self.options.max_ranges) return error.QueryTooComplex;
        try self.ranges.append(self.allocator, .{ .start = start, .end = end });
    }
    pub fn add(self: *Context, start: u32, end: u32) !void {
        if (start > end) return error.CorruptFile;
        if (start == end) return;
        if (self.value_ranges.len == 0) return self.appendRange(start, end);
        // A valid phrase may cross values when slop permits. Preserve query match
        // semantics, but never highlight the artificial separator.
        const first = try self.firstValue(start);
        const last = try self.firstValue(end - 1);
        if (first >= self.value_ranges.len or last >= self.value_ranges.len or start < self.value_ranges[first].start or end - 1 < self.value_ranges[last].start) return error.CorruptFile;
        for (self.value_ranges[first..]) |value| {
            if (value.start >= end) break;
            try self.appendRange(@max(start, value.start), @min(end, value.end));
        }
    }
    // Tokens are the validated position-sorted slice for one field. Preserve
    // every stacked token at the boundary without scanning unrelated positions.
    fn positionBound(self: *Context, tokens: []const token_offsets_mod.Entry, position: u32, after: bool) !usize {
        var lo: usize = 0;
        var hi = tokens.len;
        while (lo < hi) {
            try self.charge(1);
            const mid = lo + (hi - lo) / 2;
            const p = tokens[mid].position;
            if (p < position or (after and p == position)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
    fn positionTokens(self: *Context, tokens: []const token_offsets_mod.Entry, first: u32, last: u32) ![]const token_offsets_mod.Entry {
        if (first > last) return error.CorruptFile;
        const begin = try self.positionBound(tokens, first, false);
        const end = try self.positionBound(tokens, last, true);
        return tokens[begin..end];
    }
    pub fn positions(self: *Context, tokens: []const token_offsets_mod.Entry, first: u32, last: u32) !void {
        const span = try self.positionTokens(tokens, first, last);
        if (span.len == 0 or span[0].position != first or span[span.len - 1].position != last) return error.CorruptFile;
        var start = span[0].start;
        var end = span[0].end;
        for (span) |token| {
            try self.charge(1);
            start = @min(start, token.start);
            end = @max(end, token.end);
        }
        try self.add(start, end);
    }
    pub fn normalize(self: *Context, text: []const u8) !void {
        try self.charge(text.len);
        if (text.len > std.math.maxInt(u32)) return error.CorruptFile;
        if (self.ranges.items.len > 1) try self.charge(std.math.mul(usize, self.ranges.items.len, std.math.log2_int_ceil(usize, self.ranges.items.len)) catch return error.QueryTooComplex);
        if (!std.unicode.utf8ValidateSlice(text)) return error.CorruptFile;
        var prev_end: u32 = 0;
        for (self.value_ranges) |v| {
            try self.charge(1);
            if (v.start < prev_end or v.start > v.end or v.end > text.len or !boundary(text, v.start) or !boundary(text, v.end)) return error.CorruptFile;
            prev_end = v.end;
        }
        std.mem.sort(Range, self.ranges.items, {}, less);
        var length: usize = 0;
        for (self.ranges.items) |r| {
            if (r.end > text.len or !boundary(text, r.start) or !boundary(text, r.end)) return error.CorruptFile;
            if (length > 0 and r.start < self.ranges.items[length - 1].end) {
                self.ranges.items[length - 1].end = @max(self.ranges.items[length - 1].end, r.end);
            } else {
                self.ranges.items[length] = r;
                length += 1;
            }
        }
        self.ranges.items.len = length;
    }
    /// Deterministic match-centered windows, ranked by match count then start.
    /// A single long match is kept whole, even if it exceeds passage_chars.
    pub fn passages(self: *Context, text: []const u8) ![]const Passage {
        const a = self.allocator;
        var candidates: std.ArrayList(Passage) = .empty;
        if (self.options.passage_mode != .window) {
            try self.sentences(text, &candidates);
        } else for (self.ranges.items) |r| {
            try self.charge(1);
            var bounds = Range{ .start = 0, .end = @intCast(text.len) };
            if (self.value_ranges.len > 0) {
                const index = try self.firstValue(r.start);
                if (index >= self.value_ranges.len) return error.CorruptFile;
                bounds = self.value_ranges[index];
                if (r.start < bounds.start or r.end > bounds.end) return error.CorruptFile;
            }
            var start: usize = r.start;
            var context_chars = self.options.passage_chars / 4;
            while (start > bounds.start and context_chars > 0) : (context_chars -= 1) {
                start -= 1;
                while (!boundary(text, start)) start -= 1;
                try self.charge(1);
            }
            var end = start;
            var chars: usize = 0;
            while (end < bounds.end and chars < self.options.passage_chars) : (chars += 1) {
                end += std.unicode.utf8ByteSequenceLength(text[end]) catch return error.CorruptFile;
                try self.charge(1);
            }
            end = @max(end, r.end);
            if (candidates.items.len > 0 and r.end <= candidates.items[candidates.items.len - 1].end) {
                candidates.items[candidates.items.len - 1].matches += 1;
                continue;
            }
            // Disjoint windows, never duplicate a highlighted occurrence across passages.
            if (candidates.items.len > 0) {
                const last = &candidates.items[candidates.items.len - 1];
                last.end = @min(last.end, r.start);
                start = @max(start, last.end);
            }
            try candidates.append(a, .{ .start = @intCast(start), .end = @intCast(end), .matches = 1, .html = "" });
        }
        if (candidates.items.len > 1) try self.charge(std.math.mul(usize, candidates.items.len, std.math.log2_int_ceil(usize, candidates.items.len)) catch return error.QueryTooComplex);
        if (self.options.passage_scorer == .bm25) try self.scorePassages(text, candidates.items);
        std.mem.sort(Passage, candidates.items, self.options.passage_scorer == .bm25, struct {
            fn lt(scored: bool, x: Passage, y: Passage) bool {
                if (scored) return x.score > y.score or (x.score == y.score and x.start < y.start);
                return x.matches > y.matches or (x.matches == y.matches and x.start < y.start);
            }
        }.lt);
        const selected = candidates.items[0..@min(candidates.items.len, self.options.max_passages)];
        std.mem.sort(Passage, selected, {}, struct {
            fn lt(_: void, x: Passage, y: Passage) bool {
                return x.start < y.start;
            }
        }.lt);
        var range_index: usize = 0;
        for (selected) |*p| {
            try self.charge(p.end - p.start);
            var html: std.ArrayList(u8) = .empty;
            var offset: usize = p.start;
            while (range_index < self.ranges.items.len and self.ranges.items[range_index].end <= p.start) : (range_index += 1) {}
            while (range_index < self.ranges.items.len and self.ranges.items[range_index].start < p.end) : (range_index += 1) {
                const r = self.ranges.items[range_index];
                if (r.start < offset or r.end > p.end) return error.CorruptFile;
                try escape(&html, a, text[offset..r.start]);
                try html.appendSlice(a, "<mark>");
                try escape(&html, a, text[r.start..r.end]);
                try html.appendSlice(a, "</mark>");
                offset = r.end;
            }
            try escape(&html, a, text[offset..p.end]);
            p.html = html.items;
        }
        return selected;
    }

    fn scorePassages(self: *Context, text: []const u8, candidates: []Passage) !void {
        const scoring = passage_score_mod;
        try self.options.passage_parameters.validate();
        const scratch = self.scratch_allocator orelse self.allocator;
        // Public ranges address UTF8 bytes. Passage scoring counts Unicode scalars.
        const coordinates = try scratch.alloc(u32, text.len + 1);
        defer scratch.free(coordinates);
        var at: usize = 0;
        var units: u32 = 0;
        while (at < text.len) {
            try self.charge(1);
            coordinates[at] = units;
            const width = std.unicode.utf8ByteSequenceLength(text[at]) catch return error.CorruptFile;
            _ = std.unicode.utf8Decode(text[at..][0..width]) catch return error.CorruptFile;
            units = std.math.add(u32, units, 1) catch return error.QueryTooComplex;
            at += width;
        }
        coordinates[at] = units;
        const Event = @TypeOf(self.score_events.items[0]);
        if (self.score_events.items.len > 1) try self.charge(std.math.mul(usize, self.score_events.items.len, std.math.log2_int_ceil(usize, self.score_events.items.len)) catch return error.QueryTooComplex);
        std.mem.sort(Event, self.score_events.items, {}, struct {
            fn lt(_: void, x: Event, y: Event) bool {
                if (x.range.start != y.range.start) return x.range.start < y.range.start;
                if (x.range.end != y.range.end) return x.range.end < y.range.end;
                return x.term < y.term;
            }
        }.lt);
        var used: usize = 0;
        for (self.score_events.items) |event| {
            try self.charge(1);
            if (event.range.start >= event.range.end or event.range.end > text.len or !boundary(text, event.range.start) or !boundary(text, event.range.end)) return error.CorruptFile;
            if (used > 0 and std.meta.eql(self.score_events.items[used - 1], event)) continue;
            self.score_events.items[used] = event;
            used += 1;
        }
        self.score_events.items.len = used;
        const terms = try scratch.alloc(scoring.Term, self.document_terms.count());
        defer scratch.free(terms);
        @memset(terms, .{ .passage_frequency = 0, .document_term_frequency = 0 });
        var document_terms = self.document_terms.valueIterator();
        while (document_terms.next()) |term| terms[term.id].document_term_frequency = term.frequency;
        var first: usize = 0;
        for (candidates) |*passage| {
            try self.charge(terms.len);
            for (terms) |*term| term.passage_frequency = 0;
            while (first < self.score_events.items.len and self.score_events.items[first].range.end <= passage.start) : (first += 1) try self.charge(1);
            for (self.score_events.items[first..]) |event| {
                try self.charge(1);
                if (event.range.start >= passage.end) break;
                if (event.range.start < passage.start or event.range.end > passage.end) return error.CorruptFile;
                terms[event.term].passage_frequency += 1;
            }
            var sum: f64 = 0;
            for (terms) |term| if (term.passage_frequency != 0) {
                sum += self.options.passage_parameters.tf(term.passage_frequency, coordinates[passage.end] - coordinates[passage.start]) * self.options.passage_parameters.weight(units, term.document_term_frequency);
            };
            passage.score = @floatCast(sum * self.options.passage_parameters.norm(coordinates[passage.start]));
            if (!std.math.isFinite(passage.score)) return error.InvalidQuery;
        }
    }

    /// One pass through source values. Never split a matching range or cross values.
    fn sentences(self: *Context, text: []const u8, out: *std.ArrayList(Passage)) !void {
        const unicode_mode = self.options.passage_mode == .unicode_sentence;
        const defaults = if (unicode_mode) try sentence_break_mod.localeSuppressions(self.options.sentence_locale) else &.{};
        if (self.options.sentence_suppressions.len > 1024 - defaults.len) return error.InvalidQuery;
        const scratch = self.scratch_allocator orelse self.allocator;
        const suppressions = try scratch.alloc([]const u8, defaults.len + self.options.sentence_suppressions.len);
        defer scratch.free(suppressions);
        @memcpy(suppressions[0..defaults.len], defaults);
        @memcpy(suppressions[defaults.len..], self.options.sentence_suppressions);
        const single = [_]Range{.{ .start = 0, .end = @intCast(text.len) }};
        const values = if (self.value_ranges.len == 0) &single else self.value_ranges;
        var range_index: usize = 0;
        for (values) |value| {
            if (value.start > value.end or value.end > text.len or !boundary(text, value.start) or !boundary(text, value.end)) return error.CorruptFile;
            var start: usize = value.start;
            var at = start;
            var chars: usize = 0;
            var matches: usize = 0;
            const boundaries = if (unicode_mode) try sentence_break_mod.boundaries(scratch, text[value.start..value.end], suppressions, self) else &.{};
            defer if (unicode_mode) scratch.free(boundaries);
            var boundary_index: usize = 1;
            var pending = false;
            while (at < value.end) {
                try self.charge(1);
                const width = std.unicode.utf8ByteSequenceLength(text[at]) catch return error.CorruptFile;
                const cp = std.unicode.utf8Decode(text[at..][0..width]) catch return error.CorruptFile;
                at += width;
                chars += 1;
                while (range_index < self.ranges.items.len and self.ranges.items[range_index].end <= at) : (range_index += 1) {
                    if (self.ranges.items[range_index].start < start) return error.CorruptFile;
                    matches += 1;
                }
                // Delay punctuation/length boundaries that would bisect a phrase match.
                const in_match = range_index < self.ranges.items.len and self.ranges.items[range_index].start < at and self.ranges.items[range_index].end > at;
                const punctuation = cp == '.' or cp == '!' or cp == '?' or cp == '\n' or cp == 0x3002 or cp == 0xff01 or cp == 0xff1f;
                if (unicode_mode) {
                    while (boundary_index < boundaries.len and value.start + boundaries[boundary_index] <= at) : (boundary_index += 1) pending = true;
                }
                if (at == value.end or (!in_match and (if (unicode_mode) pending else punctuation or chars >= self.options.passage_chars))) {
                    if (matches > 0) try out.append(self.allocator, .{ .start = @intCast(start), .end = @intCast(at), .matches = matches, .html = "" });
                    start = at;
                    chars = 0;
                    matches = 0;
                    pending = false;
                }
            }
            // All matching ranges belong to exactly one completed value passage.
            if (matches != 0) return error.CorruptFile;
        }
        if (range_index != self.ranges.items.len) return error.CorruptFile;
    }
};
fn less(_: void, a: Range, b: Range) bool {
    return a.start < b.start or (a.start == b.start and a.end < b.end);
}
fn boundary(text: []const u8, at: usize) bool {
    return at == text.len or text[at] & 0xc0 != 0x80;
}
fn escape(out: *std.ArrayList(u8), a: A, text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&#39;"),
        else => try out.append(a, c),
    };
}

test "highlight BM25 rare passage phrase events duplicate clauses and result lifetime" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .stored = true, .offsets = true, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const text = "a a a a a a a a a a filler filler filler . z .";
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = text }} });
    const phrase_text = "a b . a gap b . a b .";
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = phrase_text }} });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "😀 한 ." }, .{ .field_id = 0, .value = "한 ." } } });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    var result: Result = undefined;
    {
        defer reader.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const query = try zs.query_parser.parse(arena.allocator(), &reader.schema, "body:a OR body:z");
        const options = Options{ .passage_mode = .sentence, .max_passages = 1, .passage_scorer = .bm25 };
        try allocation_test_mod.checkAllFailures(a, struct {
            fn run(allocator: A, r: *zs.IndexReader, q: zs.search.Query, opts: Options) !void {
                var output = try r.highlight(allocator, q, .{ .segment_ord = 0, .doc_id = 0 }, 0, opts);
                defer output.deinit();
                try std.testing.expect(output.passages[0].score > 0);
            }
        }.run, .{ &reader, query, options });
        result = try reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, options);
        errdefer result.deinit();
        try std.testing.expect(std.mem.indexOf(u8, result.passages[0].html, "<mark>z</mark>") != null);
        var counted = try reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{ .passage_mode = .sentence, .max_passages = 1 });
        defer counted.deinit();
        try std.testing.expectEqual(@as(usize, 10), counted.passages[0].matches);
        const repeated_query = try zs.query_parser.parse(arena.allocator(), &reader.schema, "body:a OR body:z OR body:a OR body:z");
        var repeated = try reader.highlight(a, repeated_query, .{ .segment_ord = 0, .doc_id = 0 }, 0, options);
        defer repeated.deinit();
        try std.testing.expectEqual(result.passages[0].score, repeated.passages[0].score);
        const phrase = try zs.query_parser.parse(arena.allocator(), &reader.schema, "body:\"a b\"");
        var ph = try reader.highlight(a, phrase, .{ .segment_ord = 0, .doc_id = 1 }, 0, .{ .passage_mode = .sentence, .passage_scorer = .bm25 });
        defer ph.deinit();
        try std.testing.expectEqual(@as(usize, 2), ph.passages.len);
        try std.testing.expect(ph.passages[0].score > 0);
        try std.testing.expect(std.mem.indexOf(u8, ph.passages[0].html, "gap") == null);
        const slop = try zs.query_parser.parse(arena.allocator(), &reader.schema, "body:\"a b\"~1");
        var sloppy = try reader.highlight(a, slop, .{ .segment_ord = 0, .doc_id = 1 }, 0, .{ .passage_mode = .sentence, .passage_scorer = .bm25 });
        defer sloppy.deinit();
        try std.testing.expectEqual(@as(usize, 3), sloppy.passages.len);
        const expected = passage_score_mod.score(.{}, phrase_text.len, sloppy.passages[1].start, sloppy.passages[1].end - sloppy.passages[1].start, &.{ .{ .passage_frequency = 1, .document_term_frequency = 3 }, .{ .passage_frequency = 1, .document_term_frequency = 3 } });
        try std.testing.expectApproxEqAbs(expected, sloppy.passages[1].score, 0.000001);
        const term_source = zs.spans.Source{ .term = "a" };
        const exclude = zs.spans.Source{ .term = "gap" };
        const excluded = zs.search.Query{ .root = .{ .span = .{ .field = 0, .source = .{ .excluding = .{ .include = &term_source, .exclude = &exclude, .post = 1 } } } } };
        var positive_only = try reader.highlight(a, excluded, .{ .segment_ord = 0, .doc_id = 1 }, 0, .{ .passage_mode = .sentence, .passage_scorer = .bm25 });
        defer positive_only.deinit();
        try std.testing.expectEqual(@as(usize, 2), positive_only.passages.len);
        try std.testing.expect(positive_only.passages[0].score > 0);
        const extended = zs.search.Query{ .root = .{ .interval = .{ .field = 0, .source = zs.intervals.extend(&term_source, 5, 5) } } };
        const matching = try reader.matchingIntervals(arena.allocator(), extended, .{ .segment_ord = 0, .doc_id = 1, .score = 0 });
        try std.testing.expectEqual(@as(usize, 3), matching.len);
        for (matching, [_]Range{ .{ .start = 0, .end = 6 }, .{ .start = 0, .end = 9 }, .{ .start = 2, .end = 13 } }) |match, expected_range| {
            try std.testing.expectEqual(expected_range.start, match.start);
            try std.testing.expectEqual(expected_range.end, match.end);
        }
        var actual_offsets = try reader.highlight(a, extended, .{ .segment_ord = 0, .doc_id = 1 }, 0, .{ .passage_mode = .sentence, .passage_scorer = .bm25 });
        defer actual_offsets.deinit();
        try std.testing.expectEqual(@as(usize, 3), actual_offsets.passages.len);
        for (actual_offsets.passages) |passage| try std.testing.expect(passage.score > 0);
        const korean = try zs.query_parser.parse(arena.allocator(), &reader.schema, "body:한");
        var unicode_result = try reader.highlight(a, korean, .{ .segment_ord = 0, .doc_id = 2 }, 0, .{ .passage_mode = .unicode_sentence, .passage_scorer = .bm25 });
        defer unicode_result.deinit();
        try std.testing.expectEqual(@as(usize, 2), unicode_result.passages.len);
        // The emoji contributes one scalar, while UTF8 byte ranges remain unchanged.
        const scalar_score = passage_score_mod.score(.{}, 9, 0, 5, &.{.{ .passage_frequency = 1, .document_term_frequency = 2 }});
        try std.testing.expectApproxEqAbs(scalar_score, unicode_result.passages[0].score, 0.000001);
        try std.testing.expectError(error.InvalidQuery, reader.highlight(a, korean, .{ .segment_ord = 0, .doc_id = 2 }, 0, .{ .passage_scorer = .bm25, .passage_parameters = .{ .pivot = 1 } }));
        try std.testing.expectError(error.QueryTooComplex, reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{ .passage_scorer = .bm25, .max_work = 3 }));
        try std.testing.expectError(error.QueryTooComplex, reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{ .passage_scorer = .bm25, .max_bytes = 100 }));
    }
    defer result.deinit();
    try std.testing.expect(std.math.isFinite(result.passages[0].score));
    try std.testing.expectEqualStrings(text, result.text);
    try std.testing.expect(std.mem.indexOf(u8, result.passages[0].html, "<mark>z</mark>") != null);
}

test "highlight passage ranking overlap escaping and Unicode boundaries" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var context = Context{ .allocator = a, .options = .{ .max_passages = 2, .passage_chars = 5 } };
    const text = "a xx b c yy 검색 zz <&>";
    try context.add(0, 1);
    try context.add(5, 6);
    try context.add(7, 8);
    try context.add(12, 18);
    try context.add(12, 18); // Duplicate Unicode match coalesces.
    try context.normalize(text);
    const passages = try context.passages(text);
    try std.testing.expectEqual(@as(usize, 2), passages.len);
    try std.testing.expectEqual(@as(usize, 2), passages[1].matches);
    try std.testing.expect(std.mem.indexOf(u8, passages[1].html, "<mark>b</mark>") != null);
    var escaped: std.ArrayList(u8) = .empty;
    try escape(&escaped, a, "<&>\"'");
    try std.testing.expectEqualStrings("&lt;&amp;&gt;&quot;&#39;", escaped.items);
    var invalid = Context{ .allocator = a, .options = .{} };
    try invalid.add(13, 18);
    try std.testing.expectError(error.CorruptFile, invalid.normalize(text));
}

test "highlight sentence passages preserve phrase value boundaries and budgets" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const text = "alpha. alpha beta! 검색。<&>";
    var context = Context{ .allocator = a, .options = .{ .passage_mode = .sentence, .max_passages = 2 } };
    for ([_]Range{ .{ .start = 0, .end = 5 }, .{ .start = 7, .end = 12 }, .{ .start = 13, .end = 17 }, .{ .start = 19, .end = 25 } }) |r| try context.add(r.start, r.end);
    try context.normalize(text);
    const selected = try context.passages(text);
    try std.testing.expectEqual(@as(usize, 2), selected.len);
    try std.testing.expectEqualStrings("<mark>alpha</mark>.", selected[0].html);
    try std.testing.expectEqualStrings(" <mark>alpha</mark> <mark>beta</mark>!", selected[1].html);
    var phrase = Context{ .allocator = a, .options = .{ .passage_mode = .sentence, .passage_chars = 3 } };
    try phrase.add(0, 12);
    try phrase.normalize(text);
    const long = try phrase.passages(text);
    try std.testing.expectEqual(@as(u32, 12), long[0].end);
    try std.testing.expectEqualStrings("<mark>alpha. alpha</mark>", long[0].html);
    var multi = Context{ .allocator = a, .options = .{ .passage_mode = .sentence }, .value_ranges = &.{ .{ .start = 0, .end = 2 }, .{ .start = 5, .end = 8 } } };
    try multi.add(0, 8);
    try multi.normalize("ab\n\n\n<&>");
    const parts = try multi.passages("ab\n\n\n<&>");
    try std.testing.expectEqualStrings("<mark>ab</mark>", parts[0].html);
    try std.testing.expectEqualStrings("<mark>&lt;&amp;&gt;</mark>", parts[1].html);
    context.options.max_work = context.work + 1;
    try std.testing.expectError(error.QueryTooComplex, context.passages(text));
}

test "Unicode sentence highlight locale original bytes phrase multi values errors allocation and ownership" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var definition = zs.schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "body", .type = .text, .stored = true, .offsets = true, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, path, &definition);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "Mr. Smith paid 3.14. Next! 그는 왔다。" }, .{ .field_id = 0, .value = "Dr. Jones left." } } });
    try writer.commit();
    var result = blk: {
        var reader = try zs.IndexReader.open(a, io, path);
        defer reader.deinit();
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const query = try zs.query_parser.parse(scratch.allocator(), &reader.schema, "body:smith OR body:jones");
        const options = Options{ .passage_mode = .unicode_sentence, .sentence_locale = "en-US", .sentence_suppressions = &.{"Dr."}, .passage_chars = 3 };
        try allocation_test_mod.checkAllFailures(a, struct {
            fn run(allocator: A, r: *zs.IndexReader, q: zs.search.Query, opts: Options) !void {
                var output = try r.highlight(allocator, q, .{ .segment_ord = 0, .doc_id = 0 }, 0, opts);
                defer output.deinit();
                try std.testing.expectEqual(@as(usize, 2), output.passages.len);
            }
        }.run, .{ &reader, query, options });
        var root = try reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{ .passage_mode = .unicode_sentence });
        defer root.deinit();
        try std.testing.expectEqualStrings("<mark>Smith</mark> paid 3.14. ", root.passages[0].html);
        try std.testing.expectError(error.QueryTooComplex, reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{ .passage_mode = .unicode_sentence, .max_bytes = 100 }));
        try std.testing.expectError(error.QueryTooComplex, reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{ .passage_mode = .unicode_sentence, .max_work = 100 }));
        try std.testing.expectError(error.InvalidQuery, reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{ .passage_mode = .unicode_sentence, .sentence_suppressions = &.{""} }));
        break :blk try reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, options);
    };
    defer result.deinit();
    try std.testing.expectEqualStrings("Mr. <mark>Smith</mark> paid 3.14. ", result.passages[0].html);
    try std.testing.expectEqualStrings("Dr. <mark>Jones</mark> left.", result.passages[1].html);
    try std.testing.expect(result.passages[0].end <= result.values[0].end);
    try std.testing.expect(result.passages[1].start >= result.values[1].start);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var phrase = Context{ .allocator = arena.allocator(), .options = .{ .passage_mode = .unicode_sentence, .passage_chars = 3 } };
    try phrase.add(0, 13);
    try phrase.normalize("First. Second.");
    const passages = try phrase.passages("First. Second.");
    try std.testing.expectEqualStrings("<mark>First. Second</mark>", passages[0].html);
}

test "highlight repeated phrase uses bounded position lookup" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .stored = true, .offsets = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const text = &@as([4 * 512:0]u8, comptime repeat: {
        @setEvalBranchQuota(3048);
        var bytes: [4 * 512:0]u8 = undefined;
        for (0..512) |i| @memcpy(bytes[i * 4 ..][0..4], "a b ");
        bytes[4 * 512] = 0;
        break :repeat bytes;
    });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = text }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const query = zs.search.Query{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "a", "b" } } } };
    var result = try reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{ .max_work = 100_000, .passage_scorer = .bm25, .passage_chars = 8 });
    defer result.deinit();
    try std.testing.expect(result.matched);
    try std.testing.expectEqualStrings(text, result.text);
    try std.testing.expectEqual(@as(usize, 512), result.ranges.len);
    for (result.ranges, 0..) |range, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i * 4)), range.start);
        try std.testing.expectEqual(@as(u32, @intCast(i * 4 + 3)), range.end);
    }
    try std.testing.expectEqual(@as(usize, 3), result.passages.len);
    for (result.passages) |passage| try std.testing.expect(passage.score > 0 and std.math.isFinite(passage.score));
}

test "highlight position bounds preserve stacked tokens and honor parent cancellation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var context = Context{ .allocator = arena.allocator(), .options = .{ .passage_scorer = .bm25 } };
    const tokens = [_]token_offsets_mod.Entry{
        .{ .field = 0, .position = 0, .start = 0, .end = 1, .term = "a" },
        .{ .field = 0, .position = 5, .start = 2, .end = 4, .term = "b" },
        .{ .field = 0, .position = 5, .start = 3, .end = 7, .term = "c" },
        .{ .field = 0, .position = std.math.maxInt(u32), .start = 8, .end = 9, .term = "z" },
    };
    try context.documentTokens(&tokens);
    try context.positions(&tokens, 5, 5);
    try std.testing.expectEqualDeep(Range{ .start = 2, .end = 7 }, context.ranges.items[0]);
    try context.positions(&tokens, std.math.maxInt(u32), std.math.maxInt(u32));
    try std.testing.expectEqualDeep(Range{ .start = 8, .end = 9 }, context.ranges.items[1]);
    try std.testing.expectError(error.CorruptFile, context.positions(&tokens, 4, 5));
    try context.scorePosition(&tokens, "b", 5);
    try context.scoreSource(&tokens, 5, 5, .{ .term = "c" }, 0);
    try std.testing.expectEqual(@as(usize, 2), context.score_events.items.len);
    try std.testing.expectEqualDeep(Range{ .start = 2, .end = 4 }, context.score_events.items[0].range);
    try std.testing.expectEqualDeep(Range{ .start = 3, .end = 7 }, context.score_events.items[1].range);
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 1 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.QueryTooComplex, context.positions(&tokens, 5, 5));
    try std.testing.expectEqual(@as(usize, 1), scope.work.load(.monotonic));
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, context.scorePosition(&tokens, "b", 5));
}

test "ZS-363 sloppy repeated-term phrase highlighting preserves exact windows and validates value_ranges" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .stored = true, .offsets = true });
    var writer = try zs.IndexWriter.create(a, io, index_fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a a a" }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, index_fixture.path());
    defer reader.deinit();

    // Sloppy phrase "a a"~1 on "a a a" produces two minimal windows [0..3] ("a a") and [2..5] ("a a")
    // merged to [0..5] in ranges, with BM25 score events at positions (0, 1) and (1, 2) — never (0, 2)!
    const query = zs.search.Query{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "a", "a" }, .slop = 1 } } };
    var result = try reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{ .passage_scorer = .bm25, .passage_chars = 16 });
    defer result.deinit();
    try std.testing.expect(result.matched);
    try std.testing.expectEqual(@as(usize, 1), result.ranges.len);
    try std.testing.expectEqualDeep(Range{ .start = 0, .end = 5 }, result.ranges[0]);
    // With individual_token_ranges disabled on a 5-token doc "a a x y a":
    // only [0..3] ("a a") matches with slop=1 (distance 0); (1, 4) has distance 2 > 1.
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a a x y a" }} });
    try writer.commit();
    var reader2 = try zs.IndexReader.open(a, io, index_fixture.path());
    defer reader2.deinit();
    var res2 = try reader2.highlight(a, query, .{ .segment_ord = 1, .doc_id = 0 }, 0, .{ .passage_scorer = .bm25, .passage_chars = 16 });
    defer res2.deinit();
    try std.testing.expect(res2.matched);
    try std.testing.expectEqual(@as(usize, 1), res2.ranges.len);
    try std.testing.expectEqualDeep(Range{ .start = 0, .end = 3 }, res2.ranges[0]);

    // Context.normalize rejects invalid value_ranges in .window mode before slicing.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var bad_oob = Context{ .allocator = arena.allocator(), .options = .{}, .value_ranges = &.{.{ .start = 0, .end = 10 }} };
    try std.testing.expectError(error.CorruptFile, bad_oob.normalize("abc"));
    var bad_order = Context{ .allocator = arena.allocator(), .options = .{}, .value_ranges = &.{ .{ .start = 2, .end = 3 }, .{ .start = 1, .end = 2 } } };
    try std.testing.expectError(error.CorruptFile, bad_order.normalize("abcd"));
    var bad_utf8 = Context{ .allocator = arena.allocator(), .options = .{}, .value_ranges = &.{.{ .start = 0, .end = 1 }} };
    try std.testing.expectError(error.CorruptFile, bad_utf8.normalize("한"));
}

test "ZS-364 overlapping multi-word synonym BM25 passage scoring covers stacked span without CorruptFile" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const text = "new york city";
    // Multi-word synonym "nyc" stacked at pos=0 spans 0..13, extending past "york" (pos=1, 4..8).
    const tokens = [_]token_offsets_mod.Entry{
        .{ .field = 0, .position = 0, .start = 0, .end = 3, .term = "new" },
        .{ .field = 0, .position = 0, .start = 0, .end = 13, .term = "nyc" },
        .{ .field = 0, .position = 1, .start = 4, .end = 8, .term = "york" },
        .{ .field = 0, .position = 2, .start = 9, .end = 13, .term = "city" },
    };
    var context = Context{
        .allocator = aa,
        .scratch_allocator = aa,
        .options = .{ .passage_scorer = .bm25, .passage_chars = 8 },
    };
    try context.documentTokens(&tokens);
    try context.positions(&tokens, 0, 1);
    try context.scoreSource(&tokens, 0, 1, .{ .phrase = &.{ .{ .term = "new" }, .{ .term = "york" } } }, 0);
    try context.scoreSource(&tokens, 0, 1, .{ .term = "nyc" }, 0);
    try context.normalize(text);
    const passages = try context.passages(text);
    try std.testing.expectEqual(@as(usize, 1), passages.len);
    try std.testing.expectEqual(@as(u32, 0), passages[0].start);
    try std.testing.expectEqual(@as(u32, 13), passages[0].end);
    try std.testing.expect(passages[0].score > 0);
}
