//! Deterministic, bounded corruption campaign over the ten fixture kinds below.
//! Mutations may remain valid: this checks bounded execution and allowed errors,
//! not rejection of every changed byte or coverage of every persisted codec.

const column_codec = @import("columns.zig");
const deletion_codec = @import("deletions.zig");
const norm_file = @import("norms.zig");
const f = @import("formats.zig");
const vectors = @import("../vector/column.zig");
const presence = @import("../values/presence.zig");

const std = @import("std");

const Allocator = std.mem.Allocator;
const Kind = enum { norms, postings, postings_multi, terms, store, columns, deletion, vector, presence, lz4 };

fn exercise(kind: Kind, image: []u8, positions_image: []const u8, start_offset: u64, a: Allocator) !void {
    switch (kind) {
        .norms => {
            var columns: std.ArrayList([]const u8) = .empty;
            try norm_file.parseFieldNorms(a, image, &columns);
            if (columns.items.len != 1 or columns.items[0].len != 3) return error.CorruptFile;
        },
        .postings, .postings_multi => {
            var it = try f.PostingsIterator.init(a, image, positions_image, start_offset, true);
            const docs: u32 = if (kind == .postings_multi) 129 else 3;
            if (it.df != docs) return error.CorruptFile;
            it.doc_limit = docs;
            var count: usize = 0;
            var previous: ?u32 = null;
            while (try it.nextDoc()) {
                if (it.doc() >= docs or it.freq() > 4) return error.CorruptFile;
                if (previous) |p| if (it.doc() <= p) return error.CorruptFile;
                previous = it.doc();
                _ = try it.positions();
                count += 1;
            }
            if (count != docs) return error.CorruptFile;
            var seeking = try f.PostingsIterator.init(a, image, positions_image, start_offset, true);
            seeking.doc_limit = docs;
            if (try seeking.advance(docs - 1)) _ = try seeking.positions();
            _ = try seeking.nextDoc();
            var skipping = try f.PostingsIterator.init(a, image, positions_image, start_offset, true);
            skipping.doc_limit = docs;
            if (try skipping.nextDoc()) {
                _ = try skipping.positions();
                if (skipping.blockLastDoc()) |last_doc| {
                    if (last_doc < std.math.maxInt(u32) and try skipping.advance(last_doc + 1)) _ = try skipping.positions();
                }
            }
            var full = try f.PostingsIterator.init(a, image, positions_image, start_offset, true);
            var expanded_count: usize = 0;
            while (try full.nextDoc()) {
                _ = try full.positions();
                expanded_count += 1;
            }
            if (expanded_count != docs) return error.CorruptFile;
        },
        .terms => {
            var dict = try f.TermDictReader.init(a, image);
            defer dict.deinit();
            if (dict.sections.len != 1 or dict.sections[0].field_id != 0 or dict.sections[0].num_terms != 4) return error.CorruptFile;
            var it = dict.iterate(0);
            defer it.deinit();
            var count: usize = 0;
            while (try it.next()) |entry| {
                count += 1;
                if (count > 4 or entry.term.len > 32766) return error.CorruptFile;
                _ = try dict.lookup(0, entry.term);
            }
            if (count != 4) return error.CorruptFile;
        },
        .store => {
            var r = try f.DocStoreReader.init(a, image);
            defer r.deinit();
            if (r.num_blocks != 2) return error.CorruptFile;
            for (0..65) |doc| _ = try r.getDoc(a, @intCast(doc));
        },
        .columns => {
            var r = try column_codec.ColumnReader.init(image);
            if (r.num_cols != 1 or (try r.columnInfo(0)).num_values != 129) return error.CorruptFile;
            var cursor = try r.cursor(0);
            for (0..129) |doc| _ = try cursor.get(@intCast(doc));
            _ = try r.getValue(0, 0);
        },
        .deletion => {
            var r = try deletion_codec.DelBitmap.parse(a, image);
            defer r.deinit(a);
            if (r.num_docs != 3) return error.CorruptFile;
            for (0..3) |doc| _ = r.isDeleted(@intCast(doc));
        },
        .vector => {
            // Recompute CRC so semantic bytes are parsed, rather than rejected by CRC alone.
            if (image.len >= 4) std.mem.writeInt(u32, image[image.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(image[0 .. image.len - 4]), .little);
            const r = try vectors.Reader.init(image);
            if (r.num_docs != 3 or r.num_fields != 1) return error.CorruptFile;
            const field = r.field(0) orelse return error.CorruptFile;
            if (field.dimensions != 2) return error.CorruptFile;
            for (0..3) |doc| if (r.present(field, @intCast(doc))) {
                _ = try r.get(a, field, @intCast(doc));
                _ = try r.score(field, @intCast(doc), &.{ 1, 0 });
            };
        },
        .presence => {
            if (image.len >= 4) std.mem.writeInt(u32, image[image.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(image[0 .. image.len - 4]), .little);
            const r = try presence.Reader.init(image, 3, 1);
            for (0..3) |doc| _ = presence.contains(r.column(0), @intCast(doc));
        },
        .lz4 => {
            const out = try a.alloc(u8, 64);
            try f.lz4Decompress(image, out);
        },
    }
}

fn campaign(kind: Kind, original: []const u8, original_positions: []const u8) !void {
    try campaignAt(kind, original, original_positions, 0);
}

fn campaignAt(kind: Kind, original: []const u8, original_positions: []const u8, start_offset: u64) !void {
    // Every truncation and every single-bit mutation in either paired image,
    // with the other image held valid. FBA bounds hostile allocations.
    var memory: [512 * 1024]u8 = undefined;
    var state = std.heap.FixedBufferAllocator.init(&memory);
    const gpa = std.testing.allocator;
    const bytes = try gpa.dupe(u8, original);
    defer gpa.free(bytes);
    const positions_bytes = try gpa.dupe(u8, original_positions);
    defer gpa.free(positions_bytes);
    try exercise(kind, bytes, positions_bytes, start_offset, state.allocator());
    const originals = [_][]const u8{ original, original_positions };
    const images = [_][]u8{ bytes, positions_bytes };
    for (originals, images, 0..) |source, target, image_index| {
        if (image_index == 1 and source.len == 0) continue;
        for (0..source.len + 1) |len| {
            state.reset();
            @memcpy(bytes, original);
            @memcpy(positions_bytes, original_positions);
            exercise(kind, if (image_index == 0) bytes[0..len] else bytes, if (image_index == 1) positions_bytes[0..len] else positions_bytes, start_offset, state.allocator()) catch |err| switch (err) {
                error.CorruptFile, error.MalformedVarint, error.OutOfMemory, error.InvalidVector => {},
                else => return err,
            };
        }
        for (0..source.len) |offset| for (0..8) |bit| {
            state.reset();
            @memcpy(bytes, original);
            @memcpy(positions_bytes, original_positions);
            target[offset] ^= @as(u8, 1) << @as(u3, @intCast(bit));
            exercise(kind, bytes, positions_bytes, start_offset, state.allocator()) catch |err| switch (err) {
                error.CorruptFile, error.MalformedVarint, error.OutOfMemory, error.InvalidVector => {},
                else => return err,
            };
        };
    }
}

test "selected codec fixtures survive all truncations and bit mutations under bounded allocation" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var bytes: std.ArrayList(u8) = .empty;
    try norm_file.writeFieldNorms(&bytes, a, &.{&.{ 1, 2, 3 }});
    try campaign(.norms, bytes.items, &.{});
    bytes = .empty;
    var sink_state = f.ListSink{ .gpa = a, .list = &bytes };
    var sink = sink_state.sink();
    var positions_bytes: std.ArrayList(u8) = .empty;
    var positions_sink_state = f.ListSink{ .gpa = a, .list = &positions_bytes };
    var positions_sink = positions_sink_state.sink();
    const compact_off = try @import("../testing/postings.zig").writePostings(&sink, &positions_sink, a, &.{ 0, 1, 2 }, &.{ 1, 2, 1 }, &.{ 0, 1, 3, 2 }, true, null);
    try std.testing.expectEqual(@as(usize, 0), positions_bytes.items.len);
    try campaignAt(.postings, bytes.items, positions_bytes.items, compact_off);
    bytes = .empty;
    sink_state = .{ .gpa = a, .list = &bytes };
    sink = sink_state.sink();
    positions_bytes = .empty;
    positions_sink_state = .{ .gpa = a, .list = &positions_bytes };
    positions_sink = positions_sink_state.sink();
    var docs: [129]u32 = undefined;
    var freqs: [129]u32 = undefined;
    var positions: [129]u32 = undefined;
    for (&docs, &freqs, &positions, 0..) |*doc, *freq, *position, i| {
        doc.* = @intCast(i);
        freq.* = 1;
        position.* = @intCast(i);
    }
    const multi_off = try @import("../testing/postings.zig").writePostings(&sink, &positions_sink, a, &docs, &freqs, &positions, true, null);
    try std.testing.expect(positions_bytes.items.len != 0);
    try campaignAt(.postings_multi, bytes.items, positions_bytes.items, multi_off);
    bytes = .empty;
    sink_state = .{ .gpa = a, .list = &bytes };
    var dict = try f.TermDictWriter.init(a, sink_state.sink());
    defer dict.deinit();
    try dict.beginField(0);
    for ([_][]const u8{ "", "alpha", "alphabet", "한국어" }, 0..) |term, i| try dict.addTerm(term, .{ .doc_freq = 1, .postings_offset = i });
    try dict.endField();
    try dict.finish();
    try campaign(.terms, bytes.items, &.{});
    bytes = .empty;
    sink_state = .{ .gpa = a, .list = &bytes };
    var store = try f.DocStoreWriter.init(a, sink_state.sink());
    defer store.deinit();
    for (0..65) |doc| try store.addDoc(&.{.{ .field_id = 0, .value = try std.fmt.allocPrint(a, "stored-{d}", .{doc}) }});
    try store.finish();
    try campaign(.store, bytes.items, &.{});
    bytes = .empty;
    var values: [129]u64 = undefined;
    for (&values, 0..) |*v, i| v.* = i * 977;
    try column_codec.writeColumns(&bytes, a, 129, &.{.{ .field_id = 0, .values = &values }});
    try campaign(.columns, bytes.items, &.{});
    bytes = .empty;
    var del = try deletion_codec.DelBitmap.init(a, 3);
    del.deleteDoc(1);
    try del.serialize(&bytes, a);
    try campaign(.deletion, bytes.items, &.{});
    bytes = .empty;
    try vectors.write(&bytes, a, 3, &.{.{ .field_id = 0, .dimensions = 2, .metric = .cosine, .values = &.{ 1, 0, 0, 1, 1, 1 }, .present = &.{ true, true, true } }});
    try campaign(.vector, bytes.items, &.{});
    bytes = .empty;
    var bits = [_]u8{7};
    const column: std.ArrayList(u8) = .{ .items = &bits, .capacity = 1, .pointer_stability = .{} };
    try presence.write(&bytes, a, 3, &.{column});
    try campaign(.presence, bytes.items, &.{});
    var compressed: [128]u8 = undefined;
    const length = f.lz4Compress(&@as([16 * 4:0]u8, comptime repeat: {
        @setEvalBranchQuota(1016);
        var repeated_bytes: [16 * 4:0]u8 = undefined;
        for (0..4) |i| @memcpy(repeated_bytes[i * 16 ..][0..16], "abcdefghijklmnop");
        repeated_bytes[16 * 4] = 0;
        break :repeat repeated_bytes;
    }), &compressed).written;
    try campaign(.lz4, compressed[0..length], &.{});
}
