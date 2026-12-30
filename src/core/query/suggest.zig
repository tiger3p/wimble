//! Pure-Zig FST term suggester (prefix, fuzzy, fuzzy_prefix) with exact live
//! document frequencies. Deleted documents never produce ghost suggestions.
const std = @import("std");
const reader_mod = @import("../index/read/reader.zig");
const segment_reader_mod = @import("../index/read/segment_reader.zig");
const multiterm_mod = @import("multiterm.zig");
const posting_codec = @import("../storage/postings.zig");
const execution_mod = @import("../runtime/execution.zig");
const text_mod = @import("../json/text.zig");
const index_mod = @import("../testing/index.zig");
const schema_mod = @import("../model/schema.zig");
const writer_mod = @import("../index/write/writer.zig");

const A = std.mem.Allocator;

pub const Kind = enum { prefix, fuzzy, fuzzy_prefix };

pub const Request = struct {
    field: u16,
    text: []const u8,
    kind: Kind = .prefix,
    size: u32 = 5,
    max_edits: u8 = 1,
    prefix_length: u32 = 0,
    transpositions: bool = true,
    max_work: usize = 1_000_000,
};

pub const Option = struct {
    text: []const u8,
    score: f32,
    doc_freq: u64,
};

pub const Result = struct {
    allocator: A,
    options: []Option,

    pub fn deinit(self: *Result) void {
        for (self.options) |opt| self.allocator.free(opt.text);
        self.allocator.free(self.options);
        self.* = undefined;
    }
};

pub fn computeScore(boost: f32, doc_freq: u64) f32 {
    if (doc_freq == 0 or !std.math.isFinite(boost) or boost <= 0) return 0;
    const raw: f64 = @as(f64, boost) * (1.0 + @log(@as(f64, @floatFromInt(doc_freq))));
    const out: f32 = @floatCast(raw);
    return if (std.math.isFinite(out)) out else std.math.floatMax(f32);
}

pub fn betterOption(a: Option, b: Option) bool {
    if (a.score != b.score) return a.score > b.score;
    if (a.doc_freq != b.doc_freq) return a.doc_freq > b.doc_freq;
    return std.mem.order(u8, a.text, b.text) == .lt;
}

fn liveDocFreq(arena: A, seg: *const segment_reader_mod.SegmentReader, postings_offset: u64, has_positions: bool) !u64 {
    const df = try posting_codec.postingsDocFreqSource(seg.idx_reader.byteSource(), postings_offset);
    if (df == 0 or df > seg.meta.num_docs) return error.CorruptFile;
    const has_deletions = if (seg.del) |d| d.deleted_count != 0 else false;
    if (!has_deletions) {
        return df;
    }
    var it = try posting_codec.PostingsIterator.initSource(arena, seg.idx_reader.byteSource(), seg.pos_reader.byteSource(), postings_offset, has_positions);
    it.doc_limit = seg.meta.num_docs;
    var live: u64 = 0;
    while (try it.nextDocs()) |docs| {
        try execution_mod.charge(docs.len);
        for (docs) |doc| {
            if (!seg.isDeleted(doc)) live += 1;
        }
    }
    return live;
}

const SegmentCursor = struct {
    seg: *const segment_reader_mod.SegmentReader,
    matcher: multiterm_mod.Matcher,
    scoped: text_mod.ScopedMatcher,
    it: @import("../storage/terms.zig").TermDictReader.Iterator,
    current: ?@import("../storage/terms.zig").TermDictReader.Iterator.Entry = null,
    boost: f32 = 0,
    active: bool = false,

    fn deinit(self: *SegmentCursor) void {
        if (!self.active) return;
        self.it.deinit();
        self.matcher.deinit();
        self.active = false;
    }

    fn advance(self: *SegmentCursor, total_work: *usize, max_work: usize) !void {
        while (true) {
            const before = self.matcher.work;
            const entry = (try self.it.nextFiltered(&self.scoped)) orelse {
                self.current = null;
                return;
            };
            const delta = self.matcher.work - before;
            total_work.* = std.math.add(usize, total_work.*, delta) catch return error.QueryTooComplex;
            if (total_work.* > max_work) return error.QueryTooComplex;
            try execution_mod.charge(1 + entry.term.len);
            const boost = self.matcher.boost();
            if (!std.math.isFinite(boost) or boost <= 0) continue;
            self.current = entry;
            self.boost = boost;
            return;
        }
    }
};

fn worseOption(lhs: Option, rhs: Option) bool {
    return betterOption(rhs, lhs);
}

fn pushTopOption(scratch: A, heap: *std.ArrayList(Option), cap: usize, text: []const u8, score: f32, doc_freq: u64) !void {
    const cand = Option{ .text = text, .score = score, .doc_freq = doc_freq };
    if (heap.items.len < cap) {
        const copy = try scratch.dupe(u8, text);
        errdefer scratch.free(copy);
        try heap.append(scratch, .{ .text = copy, .score = score, .doc_freq = doc_freq });
        var i = heap.items.len - 1;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (!worseOption(heap.items[i], heap.items[parent])) break;
            std.mem.swap(Option, &heap.items[i], &heap.items[parent]);
            i = parent;
        }
        return;
    }
    if (!betterOption(cand, heap.items[0])) return;
    const copy = try scratch.dupe(u8, text);
    scratch.free(heap.items[0].text);
    heap.items[0] = .{ .text = copy, .score = score, .doc_freq = doc_freq };
    var i: usize = 0;
    const n = heap.items.len;
    while (true) {
        const left = i * 2 + 1;
        if (left >= n) break;
        const right = left + 1;
        const child = if (right < n and worseOption(heap.items[right], heap.items[left])) right else left;
        if (!worseOption(heap.items[child], heap.items[i])) break;
        std.mem.swap(Option, &heap.items[i], &heap.items[child]);
        i = child;
    }
}

/// Scan FST dictionaries across all segments of `reader` via k-way lexicographical merge,
/// aggregating exact live document frequencies in O(req.size + segments.len) memory.
pub fn suggest(reader: *const reader_mod.IndexReader, req: Request, a: A, scratch: A) !Result {
    try execution_mod.charge(1);
    if (req.field >= reader.schema.numFields()) return error.InvalidQuery;
    if (req.size == 0 or req.max_edits > 2 or req.max_work == 0) return error.InvalidQuery;
    if (!std.unicode.utf8ValidateSlice(req.text)) return error.InvalidQuery;

    const def = reader.schema.field(req.field);
    if (!def.indexed or (def.type != .text and def.type != .string)) return error.InvalidQuery;

    var arena_state = std.heap.ArenaAllocator.init(scratch);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const normalized = try reader.schema.normalizeField(arena, def, req.text);

    const multi_kind: multiterm_mod.Kind = switch (req.kind) {
        .prefix => .prefix,
        .fuzzy => .fuzzy,
        .fuzzy_prefix => .fuzzy_prefix,
    };
    const mt_query = multiterm_mod.Query{
        .field = req.field,
        .kind = multi_kind,
        .text = normalized,
        .max_edits = req.max_edits,
        .transpositions = req.transpositions,
        .max_expansions = 1,
        .max_work = req.max_work,
        .prefix_length = req.prefix_length,
        .rewrite = .constant_score,
    };

    var prefix_buffer: [256]u8 = undefined;
    var literal_prefix: []const u8 = "";
    {
        var probe = try multiterm_mod.Matcher.init(arena, mt_query);
        defer probe.deinit();
        literal_prefix = try arena.dupe(u8, try probe.literalPrefix(&prefix_buffer));
    }
    if (reader.segments.len == 0) return .{ .allocator = a, .options = &.{} };

    const cursors = try scratch.alloc(SegmentCursor, reader.segments.len);
    defer {
        for (cursors) |*cursor| cursor.deinit();
        scratch.free(cursors);
    }
    for (cursors) |*cursor| cursor.active = false;

    var total_work: usize = 0;
    for (reader.segments, cursors) |*seg, *cursor| {
        cursor.* = .{
            .seg = seg,
            .matcher = try multiterm_mod.Matcher.init(arena, mt_query),
            .scoped = undefined,
            .it = seg.term_dict.iterateWithAllocator(req.field, arena),
            .active = true,
        };
        cursor.scoped = .{
            .matcher = &cursor.matcher,
            .path_prefix = "",
            .literal_prefix = literal_prefix,
        };
        cursor.scoped.resetPath();
        const before_seek = cursor.matcher.work;
        if (req.kind == .prefix or literal_prefix.len != 0) {
            try cursor.it.seekPrefixPartsFiltered(&.{ "", literal_prefix }, &cursor.scoped);
        }
        const seek_delta = cursor.matcher.work - before_seek;
        total_work = std.math.add(usize, total_work, seek_delta) catch return error.QueryTooComplex;
        if (total_work > req.max_work) return error.QueryTooComplex;
        try cursor.advance(&total_work, req.max_work);
    }

    var heap: std.ArrayList(Option) = .empty;
    defer {
        for (heap.items) |opt| scratch.free(opt.text);
        heap.deinit(scratch);
    }
    var term_buf: std.ArrayList(u8) = .empty;
    defer term_buf.deinit(scratch);

    var postings_arena_state = std.heap.ArenaAllocator.init(scratch);
    defer postings_arena_state.deinit();

    while (true) {
        var min_term: ?[]const u8 = null;
        for (cursors) |*cursor| {
            const entry = cursor.current orelse continue;
            if (min_term == null or std.mem.order(u8, entry.term, min_term.?) == .lt) {
                min_term = entry.term;
            }
        }
        const term = min_term orelse break;
        term_buf.clearRetainingCapacity();
        try term_buf.appendSlice(scratch, term);

        var total_df: u64 = 0;
        var max_boost: f32 = 0;
        for (cursors) |*cursor| {
            const entry = cursor.current orelse continue;
            if (!std.mem.eql(u8, entry.term, term_buf.items)) continue;
            _ = postings_arena_state.reset(.retain_capacity);
            const df = try liveDocFreq(postings_arena_state.allocator(), cursor.seg, entry.postings_offset, def.positions);
            if (df != 0) {
                total_df = std.math.add(u64, total_df, df) catch return error.CorruptFile;
                max_boost = @max(max_boost, cursor.boost);
            }
            try cursor.advance(&total_work, req.max_work);
        }
        if (total_df == 0 or max_boost <= 0) continue;
        try pushTopOption(scratch, &heap, @as(usize, req.size), term_buf.items, computeScore(max_boost, total_df), total_df);
    }

    if (heap.items.len == 0) {
        return .{ .allocator = a, .options = &.{} };
    }
    const sort_work = std.math.mul(usize, heap.items.len, 1 + std.math.log2_int(usize, heap.items.len)) catch return error.QueryTooComplex;
    try execution_mod.charge(sort_work);

    std.mem.sort(Option, heap.items, {}, struct {
        fn less(_: void, lhs: Option, rhs: Option) bool {
            return betterOption(lhs, rhs);
        }
    }.less);

    const out = try a.alloc(Option, heap.items.len);
    errdefer a.free(out);
    var copied: usize = 0;
    errdefer for (out[0..copied]) |opt| a.free(opt.text);

    for (heap.items, out) |item, *dst| {
        dst.* = .{
            .text = try a.dupe(u8, item.text),
            .score = item.score,
            .doc_freq = item.doc_freq,
        };
        copied += 1;
    }
    return .{ .allocator = a, .options = out };
}

test "core suggest prefix, fuzzy, fuzzy_prefix, live deletion exclusion, and deterministic ranking" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try index_mod.Index.init();
    defer fixture.deinit();

    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "title", .type = .text, .indexed = true, .stored = true });
    _ = try schema.addField(.{ .name = "sku", .type = .string, .indexed = true, .fast = true });

    var writer = try writer_mod.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();

    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "Apple laptop" }, .{ .field_id = 1, .value = "sku-1" } } });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "Apple application" }, .{ .field_id = 1, .value = "sku-2" } } });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "Apricot app" }, .{ .field_id = 1, .value = "sku-3" } } });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "Apple banana" }, .{ .field_id = 1, .value = "sku-4" } } });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "Ghostterm unique" }, .{ .field_id = 1, .value = "sku-5" } } });
    try writer.commit();

    // Delete doc with Ghostterm so it must NEVER appear in suggestions.
    _ = try writer.deleteExactTerm("sku", "sku-5");
    try writer.commit();

    var reader = try reader_mod.IndexReader.open(a, io, fixture.path());
    defer reader.deinit();

    // 1. Prefix suggest (case-normalized on analyzed text field)
    var pref = try suggest(&reader, .{ .field = 0, .text = "App", .kind = .prefix, .size = 5 }, a, a);
    defer pref.deinit();
    try std.testing.expectEqual(@as(usize, 3), pref.options.len);
    // apple has df=3, app and application have df=1 (tie broken lexicographically: app < application)
    try std.testing.expectEqualStrings("apple", pref.options[0].text);
    try std.testing.expectEqual(@as(u64, 3), pref.options[0].doc_freq);
    try std.testing.expectEqualStrings("app", pref.options[1].text);
    try std.testing.expectEqual(@as(u64, 1), pref.options[1].doc_freq);
    try std.testing.expectEqualStrings("application", pref.options[2].text);

    // 2. Deleted document's exclusive term must have 0 live df and be omitted
    var ghost = try suggest(&reader, .{ .field = 0, .text = "ghost", .kind = .prefix, .size = 5 }, a, a);
    defer ghost.deinit();
    try std.testing.expectEqual(@as(usize, 0), ghost.options.len);

    // 3. Fuzzy suggest (1 edit typo: "aple" -> "apple", "app")
    var fz = try suggest(&reader, .{ .field = 0, .text = "aple", .kind = .fuzzy, .size = 5, .max_edits = 1 }, a, a);
    defer fz.deinit();
    try std.testing.expect(fz.options.len >= 1);
    try std.testing.expectEqualStrings("apple", fz.options[0].text);
    try std.testing.expectEqual(@as(u64, 3), fz.options[0].doc_freq);

    // 4. Fuzzy-prefix suggest ("aplc" with 1 edit prefix matches "application" or "aple" -> "apple")
    var fp = try suggest(&reader, .{ .field = 0, .text = "apli", .kind = .fuzzy_prefix, .size = 5, .max_edits = 1 }, a, a);
    defer fp.deinit();
    var found_application = false;
    for (fp.options) |opt| {
        if (std.mem.eql(u8, opt.text, "application")) found_application = true;
    }
    try std.testing.expect(found_application);

    // 5. Top-1 size=1 retains highest-DF candidate ("apple", df=3) rather than lexicographical last
    var tight = try suggest(&reader, .{ .field = 0, .text = "app", .kind = .prefix, .size = 1 }, a, a);
    defer tight.deinit();
    try std.testing.expectEqual(@as(usize, 1), tight.options.len);
    try std.testing.expectEqualStrings("apple", tight.options[0].text);
    try std.testing.expectEqual(@as(u64, 3), tight.options[0].doc_freq);
}

test "ZS-364 multi-segment k-way suggest aggregates exact total live doc_freq without mid-scan eviction" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try index_mod.Index.init();
    defer fixture.deinit();

    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "title", .type = .text, .indexed = true });

    var writer = try writer_mod.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();

    // Segment 1: "alpha_winner" has df=1, while 4 lexicographically earlier terms have df=2 each.
    // A naive map prune at threshold=2 would evict "alpha_winner" after segment 1!
    for ([_][]const u8{ "alpha_a", "alpha_a", "alpha_b", "alpha_b", "alpha_c", "alpha_c", "alpha_d", "alpha_d", "alpha_winner" }) |tok| {
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = tok }} });
    }
    try writer.flushSegment();

    // Segment 2 & 3: "alpha_winner" gets +2 live docs each -> exact total live df=5 > 2!
    for (0..2) |_| {
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha_winner" }} });
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha_winner" }} });
        try writer.flushSegment();
    }
    try writer.commit();

    var reader = try reader_mod.IndexReader.open(a, io, fixture.path());
    defer reader.deinit();
    try std.testing.expect(reader.segments.len >= 3);

    var res = try suggest(&reader, .{ .field = 0, .text = "alpha_", .kind = .prefix, .size = 1 }, a, a);
    defer res.deinit();
    try std.testing.expectEqual(@as(usize, 1), res.options.len);
    try std.testing.expectEqualStrings("alpha_winner", res.options[0].text);
    try std.testing.expectEqual(@as(u64, 5), res.options[0].doc_freq);
}
