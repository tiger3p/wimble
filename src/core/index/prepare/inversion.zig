//! Shared synchronous document inversion. Token text is borrowed only during sink calls.
const std = @import("std");
const schema_mod = @import("../../model/schema.zig");
const document_mod = @import("document.zig");
const analysis = @import("../../analysis/analyzer.zig");
const indexing_mod = @import("../../analysis/indexing.zig");
const text_mod = @import("../../json/text.zig");

/// Per-field-value deduplicator for stacked positions (same `pos`, identical `term`).
/// Fast path when positions strictly increase uses only an inline stack copy (0 heap allocs).
pub const PositionDedup = struct {
    scratch: std.mem.Allocator,
    last_pos: ?u32 = null,
    first_inline: [64]u8 = undefined,
    first_heap: []const u8 = &.{},
    first_len: usize = 0,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    fn firstTerm(self: *const PositionDedup) []const u8 {
        return if (self.first_len <= self.first_inline.len)
            self.first_inline[0..self.first_len]
        else
            self.first_heap;
    }

    pub fn accept(self: *PositionDedup, pos: u32, term: []const u8) std.mem.Allocator.Error!bool {
        if (self.last_pos == null or pos != self.last_pos.?) {
            self.last_pos = pos;
            self.seen.clearRetainingCapacity();
            self.first_len = term.len;
            if (term.len <= self.first_inline.len) {
                @memcpy(self.first_inline[0..term.len], term);
            } else {
                self.first_heap = try self.scratch.dupe(u8, term);
            }
            return true;
        }
        const first = self.firstTerm();
        if (std.mem.eql(u8, term, first)) return false;
        if (self.seen.count() == 0) {
            try self.seen.put(self.scratch, try self.scratch.dupe(u8, first), {});
        }
        const gop = try self.seen.getOrPut(self.scratch, term);
        if (gop.found_existing) return false;
        gop.key_ptr.* = try self.scratch.dupe(u8, term);
        return true;
    }
};

/// Sink owns emitted data it retains. No writer state, files or corpus live here.
pub fn invert(schema: *const schema_mod.Schema, prepared: *document_mod.Prepared, sink: anytype) ![]const u32 {
    const doc = prepared.document;
    const scratch = prepared.arena.allocator();
    const positions = try scratch.alloc(u32, schema.numFields());
    const byte_offsets = try scratch.alloc(u32, schema.numFields());
    @memset(byte_offsets, 0);
    const lengths = try scratch.alloc(u32, schema.numFields());
    const encountered = try scratch.alloc(bool, schema.numFields());
    @memset(positions, 0);
    @memset(lengths, 0);
    @memset(encountered, false);
    // 색인 필드: 필드의 애널라이저로 분석 (A계층 — 색인/질의 대칭의 색인 쪽)
    var checked_fields = prepared.checked_fields;
    for (doc.fields, 0..) |f, input_index| {
        const def = schema.field(f.field_id);
        if (!def.indexed) continue;
        if (def.type == .json and def.json_options.analyzed_strings) {
            try sink.field(f.field_id);
            if (encountered[f.field_id]) positions[f.field_id] = std.math.add(u32, positions[f.field_id], def.position_gap) catch return error.TooManyPositions;
            encountered[f.field_id] = true;
            const indexed = try text_mod.analyzeInput(scratch, schema, f.field_id, prepared.entries[input_index].value.json.input, positions[f.field_id], byte_offsets[f.field_id]);
            var dedup = PositionDedup{ .scratch = scratch };
            var count: u32 = 0;
            for (indexed.tokens) |token| {
                if (!try dedup.accept(token.position, token.term)) continue;
                try sink.token(f.field_id, token.term, token.position);
                if (def.offsets) try sink.offset(.{ .field = f.field_id, .position = token.position, .start = token.start, .end = token.end, .term = token.term });
                count += 1;
            }
            positions[f.field_id] = indexed.end_position;

            lengths[f.field_id] = std.math.add(u32, lengths[f.field_id], count) catch return error.TooManyTokens;
            if (def.offsets) byte_offsets[f.field_id] = std.math.add(u32, byte_offsets[f.field_id], std.math.add(u32, @intCast(f.value.len), def.offset_gap) catch return error.FieldTooLong) catch return error.FieldTooLong;
            continue;
        }
        if (def.type.isNumeric() or def.type == .vector or def.type.isBinaryColumn()) continue;
        try sink.field(f.field_id);
        if (encountered[f.field_id]) positions[f.field_id] = std.math.add(u32, positions[f.field_id], def.position_gap) catch return error.TooManyPositions;
        encountered[f.field_id] = true;
        var checked: ?document_mod.Prepared.CheckedCursor = null;
        if (checked_fields.len != 0 and checked_fields[0].input_index == input_index) {
            checked = checked_fields[0].cursor();
            checked_fields = checked_fields[1..];
        }
        var final_offset: u32 = @intCast(f.value.len);
        const token_count: u32 = blk: {
            if (def.index_graph.mode == .flatten) {
                const analyzer = try schema.configureAnalyzer(scratch, def);
                const indexed = try indexing_mod.collect(scratch, &analyzer, f.value, schema.indexSynonymMap(f.field_id), def.index_synonym_keep_original, def.index_graph);
                const base = positions[f.field_id];
                var dedup = PositionDedup{ .scratch = scratch };
                var count: u32 = 0;
                for (indexed.tokens) |token| {
                    const pos = std.math.add(u32, base, token.pos) catch return error.TooManyPositions;
                    if (!try dedup.accept(pos, token.text)) continue;
                    try sink.token(f.field_id, token.text, pos);
                    if (def.offsets) try sink.offset(.{ .field = f.field_id, .position = pos, .start = std.math.add(u32, byte_offsets[f.field_id], token.start) catch return error.FieldTooLong, .end = std.math.add(u32, byte_offsets[f.field_id], token.end) catch return error.FieldTooLong, .term = token.text });
                    count += 1;
                }
                positions[f.field_id] = std.math.add(u32, base, indexed.end_position) catch return error.TooManyPositions;
                final_offset = indexed.end_offset;
                break :blk count;
            }
            if (checked == null and def.type == .text and def.analysis_chain == null and def.stop_words.len == 0 and std.mem.eql(u8, def.analyzer, "default")) {
                // 기본 체인 고속 경로 — vtable 없는 직접 구성
                var ds = try analysis.DirectDefaultStream.init(scratch, f.value);
                var acc: u32 = positions[f.field_id];
                var cnt: u32 = 0;
                while (ds.next()) |t| {
                    acc = std.math.add(u32, acc, t.increment) catch return error.TooManyPositions;
                    try sink.token(f.field_id, t.text, acc - 1);
                    if (def.offsets) try sink.offset(.{ .field = f.field_id, .position = acc - 1, .start = std.math.add(u32, byte_offsets[f.field_id], t.start) catch return error.FieldTooLong, .end = std.math.add(u32, byte_offsets[f.field_id], t.end) catch return error.FieldTooLong, .term = try scratch.dupe(u8, t.text) });
                    cnt += 1;
                }
                positions[f.field_id] = acc;
                break :blk cnt;
            }
            if (checked == null and def.type == .text and def.analysis_chain == null and def.stop_words.len == 0 and std.mem.eql(u8, def.analyzer, "whitespace")) {
                var stream = try analysis.DirectWhitespaceStream.init(scratch, f.value);
                var acc: u32 = positions[f.field_id];
                var count: u32 = 0;
                while (stream.next()) |token| {
                    acc = std.math.add(u32, acc, token.increment) catch return error.TooManyPositions;
                    try sink.token(f.field_id, token.text, acc - 1);
                    if (def.offsets) try sink.offset(.{
                        .field = f.field_id,
                        .position = acc - 1,
                        .start = std.math.add(u32, byte_offsets[f.field_id], token.start) catch return error.FieldTooLong,
                        .end = std.math.add(u32, byte_offsets[f.field_id], token.end) catch return error.FieldTooLong,
                        .term = try scratch.dupe(u8, token.text),
                    });
                    count += 1;
                }
                positions[f.field_id] = acc;
                break :blk count;
            }
            var ts = if (checked) |*cursor| cursor.stream() else try (try schema.configureAnalyzer(scratch, def)).tokenStream(scratch, f.value);
            var acc: u32 = positions[f.field_id];
            var cnt: u32 = 0;
            var dedup = PositionDedup{ .scratch = scratch };
            while (ts.next()) {
                if (ts.token.position_length != 1) return error.UnsupportedIndexTokenGraph;
                acc = std.math.add(u32, acc, ts.token.increment) catch return error.TooManyPositions;
                if (acc == 0) return error.InvalidTokenGraph;
                const pos = acc - 1;
                if (!try dedup.accept(pos, ts.token.text)) continue;
                try sink.token(f.field_id, ts.token.text, pos);
                if (def.offsets) try sink.offset(.{ .field = f.field_id, .position = pos, .start = std.math.add(u32, byte_offsets[f.field_id], ts.token.start) catch return error.FieldTooLong, .end = std.math.add(u32, byte_offsets[f.field_id], ts.token.end) catch return error.FieldTooLong, .term = try scratch.dupe(u8, ts.token.text) });
                cnt += 1;
            }
            const end_state = try ts.end();
            positions[f.field_id] = std.math.add(u32, acc, end_state.increment) catch return error.TooManyPositions;
            final_offset = end_state.offset;
            break :blk cnt;
        };
        if (def.offsets) {
            const end = std.math.add(u32, byte_offsets[f.field_id], final_offset) catch return error.FieldTooLong;
            byte_offsets[f.field_id] = std.math.add(u32, end, def.offset_gap) catch return error.FieldTooLong;
        }

        lengths[f.field_id] = std.math.add(u32, lengths[f.field_id], token_count) catch return error.TooManyTokens;
    }
    return lengths;
}

test "ZS-394 deduplicates repeated (term, position) emissions across ngram, flatten, and JSON analyzed strings" {
    const core = @import("../../root.zig");
    const TestIndex = @import("../../testing/index.zig").Index;
    const a = std.testing.allocator;
    const io = std.testing.io;

    var fx = try TestIndex.init();
    defer fx.deinit();

    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    const rules = [_]@import("../../analysis/synonyms.zig").TextRule{
        .{ .input = "a", .output = "a b" },
    };
    const ngram_fid = try schema.addField(.{
        .name = "title",
        .type = .text,
        .offsets = true,
        .analysis_chain = .{
            .tokenizer = .whitespace,
            .filters = &.{ .ascii_lowercase, .ngram },
            .ngram = .{ .min_gram = 2, .max_gram = 2 },
        },
    });
    const flat_fid = try schema.addField(.{
        .name = "syn",
        .type = .text,
        .offsets = true,
        .analyzer = "whitespace",
        .index_synonyms = &rules,
        .index_synonym_keep_original = true,
        .index_graph = .{ .mode = .flatten },
    });
    const json_fid = try schema.addField(.{
        .name = "meta",
        .type = .json,
        .offsets = true,
        .analysis_chain = .{
            .tokenizer = .whitespace,
            .filters = &.{ .ascii_lowercase, .ngram },
            .ngram = .{ .min_gram = 2, .max_gram = 2 },
        },
        .json_options = .{ .analyzed_strings = true },
    });

    var writer = try core.IndexWriter.create(a, io, fx.path(), &schema);
    defer writer.deinit();
    // "banana" emits duplicate 2-grams ("an", "na") at pos 0; "a" with "a -> a b" + keep_original
    // emits duplicate "a" at pos 0; JSON leaf "banana" repeats inside analyzed_strings.
    const doc = schema_mod.Document{ .fields = &.{
        .{ .field_id = ngram_fid, .value = "banana" },
        .{ .field_id = flat_fid, .value = "a" },
        .{ .field_id = json_fid, .value = "{\"word\":\"banana\"}" },
    } };
    try writer.addEncodedDocument(doc);
    try writer.flushSegment();
    try writer.commit();

    // Offline full integrity check verifies postings, offsets, norms, and total_tokens agree.
    try core.integrity.checkIndex(a, io, fx.path());

    // DocumentStats goes through the exact same inversion boundary and reports 3 unique bigrams
    // ("ba", "an", "na") for "banana" and 2 unique tokens ("a", "b") for "a".
    const native_schema = try core.NativeSchema.copy(a, &schema);
    defer native_schema.release();
    var stats = try core.DocumentStats.analyzeEncoded(a, native_schema, doc);
    defer stats.deinit();
    try std.testing.expectEqual(@as(u32, 3), stats.fields()[ngram_fid].tokens);
    try std.testing.expectEqual(@as(usize, 3), stats.fields()[ngram_fid].terms.len);
    for (stats.fields()[ngram_fid].terms) |t| try std.testing.expectEqual(@as(u32, 1), t.frequency);
    try std.testing.expectEqual(@as(u32, 2), stats.fields()[flat_fid].tokens);
    try std.testing.expectEqual(@as(u32, 3), stats.fields()[json_fid].tokens);
}
