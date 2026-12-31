//! Immutable checksum ledger for every published segment/deletion generation.

const allocation_test_mod = @import("../../testing/allocations.zig");
const checksum_mod = @import("../../storage/checksum.zig");
const payload_index_mod = @import("../read/payload_index.zig");
const vector_extra_mod = @import("../../vector/extra.zig");
const json_text_mod = @import("../../json/text.zig");
const json_fields_mod = @import("../../json/fields.zig");
const index_mod = @import("../../testing/index.zig");
const typed_values = @import("../../values/typed.zig");
const formats = @import("../../storage/formats.zig");
const directory = @import("directory.zig");
const manifest = @import("manifest.zig");
const segment = @import("segment.zig");
const schema_mod = @import("../../model/schema.zig");
const reader_mod = @import("../read/reader.zig");
const presence = @import("../../values/presence.zig");
const vectors = @import("../../vector/column.zig");
const varint = @import("../../storage/varint.zig");
const analyzer_mod = @import("../../analysis/analyzer.zig");
const segment_reader_mod = @import("../read/segment_reader.zig");
const indexing_mod = @import("../../analysis/indexing.zig");
const inversion_mod = @import("../prepare/inversion.zig");

// Test-only module dependencies.
const norm_file = @import("../../storage/norms.zig");
const writer_mod = @import("../write/writer.zig");

const std = @import("std");

const TestIndex = index_mod.Index;

const Allocator = std.mem.Allocator;
const Entry = struct { ext: []const u8, size: u64, crc32: u32 };
pub const FileReceipt = Entry;
const Ledger = struct {
    format_version: u16,
    files: []const Entry,
    files_crc32: u32,
};

fn entriesChecksum(entries: []const Entry) u32 {
    var hash = checksum_mod.Crc32.init();
    var word: [8]u8 = undefined;
    std.mem.writeInt(u64, &word, entries.len, .little);
    hash.update(&word);
    for (entries) |entry| {
        std.mem.writeInt(u64, &word, entry.ext.len, .little);
        hash.update(&word);
        hash.update(entry.ext);
        std.mem.writeInt(u64, &word, entry.size, .little);
        hash.update(&word);
        std.mem.writeInt(u32, word[0..4], entry.crc32, .little);
        hash.update(word[0..4]);
    }
    return hash.final();
}

fn validateLedger(a: Allocator, ledger: Ledger, exts: []const []const u8) !void {
    if (ledger.format_version != formats.format_version) return error.CorruptFile;
    if (ledger.files_crc32 != entriesChecksum(ledger.files)) return error.CorruptFile;
    if (ledger.files.len != exts.len) return error.CorruptFile;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(a);
    for (exts, ledger.files) |ext, entry| {
        if (!std.mem.eql(u8, ext, entry.ext)) return error.CorruptFile;
        if ((try names.getOrPut(a, entry.ext)).found_existing) return error.CorruptFile;
    }
}

pub fn ledgerMaxBytes(exts: []const []const u8) !usize {
    // Current-format ledgers are compact JSON produced by Stringify. Six bytes
    // per extension byte also admits its longest equivalent JSON escape.
    var size: usize = 128;
    for (exts) |ext| {
        const escaped = std.math.mul(usize, ext.len, 6) catch return error.CorruptFile;
        size = std.math.add(usize, size, 64 + escaped) catch return error.CorruptFile;
    }
    return size;
}

pub const Resources = struct { heap_bytes_bound: usize, ledger_bytes_bound: usize, request_bytes: usize, request_calls: usize, padding_bytes: usize };
/// Covers canonical ledger generation/check/derived reuse. Only metadata is
/// simulated; file hashes/mappings and the IO backend are not executed.
pub fn resourceBound(a: Allocator, meta: *const segment.SegmentMeta, schema: *const schema_mod.Schema) !Resources {
    var temporary = std.heap.ArenaAllocator.init(a);
    defer temporary.deinit();
    var trace = @import("../../storage/allocation_trace.zig").Trace{ .backing = temporary.allocator() };
    const allocator = trace.allocator();
    const exts = try fileExtensions(allocator, meta, schema);
    const entries = try allocator.alloc(Entry, exts.len);
    for (entries, exts) |*entry, ext| entry.* = .{ .ext = ext, .size = std.math.maxInt(u64), .crc32 = std.math.maxInt(u32) };
    const bytes = try std.json.Stringify.valueAlloc(allocator, Ledger{ .format_version = formats.format_version, .files = entries, .files_crc32 = std.math.maxInt(u32) }, .{});
    var parsed = try std.json.parseFromSlice(Ledger, allocator, bytes, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    parsed.value.files_crc32 = entriesChecksum(parsed.value.files);
    try validateLedger(allocator, parsed.value, exts);
    var reuse: std.StringHashMapUnmanaged(Entry) = .empty;
    defer reuse.deinit(allocator);
    for (entries) |entry| try reuse.put(allocator, entry.ext, entry);
    const leaky = try std.json.parseFromSliceLeaky(Ledger, allocator, bytes, .{ .allocate = .alloc_always });
    _ = leaky;
    const arena = @import("../../runtime/arena_cost.zig");
    const bound = try arena.heapBound(0, trace.requested_bytes, trace.alignment_padding_bytes, trace.allocation_calls);
    const maximum = try ledgerMaxBytes(exts);
    // Directory owns the bounded raw ledger read, outside the private arena.
    return .{ .heap_bytes_bound = try std.math.add(usize, bound, try std.math.mul(usize, std.ArrayList(u8).growCapacity(maximum), 2)), .ledger_bytes_bound = maximum, .request_bytes = trace.requested_bytes, .request_calls = trace.allocation_calls, .padding_bytes = trace.alignment_padding_bytes };
}

/// Extension names and their array borrow the caller's scratch arena.
pub fn fileExtensions(gpa: Allocator, meta: *const segment.SegmentMeta, schema: *const schema_mod.Schema) ![][]const u8 {
    var exts: std.ArrayList([]const u8) = .empty;
    try exts.appendSlice(gpa, &.{ directory.ext_term, directory.ext_idx, directory.ext_pos, directory.ext_store, directory.ext_fieldnorm, directory.ext_presence });
    var numeric = false;
    var vector = false;
    for (schema.fields.items) |f| {
        numeric = numeric or (f.type.isNumeric() and !f.multi_valued);
        vector = vector or f.type == .vector;
    }
    for (schema.fields.items, 0..) |def, fid| if (payload_index_mod.configured(def)) {
        var name: [64]u8 = undefined;
        try exts.append(gpa, try gpa.dupe(u8, try payload_index_mod.baseExt(&name, @intCast(fid))));
    };
    try exts.append(gpa, directory.ext_term_stats);
    if (meta.has_offsets) try exts.append(gpa, directory.ext_offsets);
    if (schema.numBinaryValues() > 0) try exts.append(gpa, directory.ext_binary);
    if (meta.has_string_values) try exts.append(gpa, directory.ext_strings);
    if (meta.has_numeric_lists) try exts.append(gpa, directory.ext_numeric_lists);
    if (numeric) try exts.append(gpa, directory.ext_column);
    if (vector) try exts.append(gpa, directory.ext_vector);
    if (vector_extra_mod.expected(schema)) try exts.append(gpa, "vextra");
    if (meta.has_vector_graph) {
        if (!vector) return error.CorruptFile;
        try exts.append(gpa, directory.ext_graph);
    }
    if (meta.del_gen > 0) try exts.append(gpa, try std.fmt.allocPrint(gpa, "del.{d}", .{meta.del_gen}));
    for (meta.column_views) |ref| {
        var name: [64]u8 = undefined;
        if (ref.base != 0) try exts.append(gpa, try gpa.dupe(u8, try ref.ext(&name, ref.base)));
        if (ref.delta != 0) try exts.append(gpa, try gpa.dupe(u8, try ref.ext(&name, ref.delta)));
        if (payload_index_mod.configured(schema.field(ref.field))) {
            if (ref.base != 0) try exts.append(gpa, try gpa.dupe(u8, try payload_index_mod.overlayExt(&name, ref.field, ref.base)));
            if (ref.delta != 0) try exts.append(gpa, try gpa.dupe(u8, try payload_index_mod.overlayExt(&name, ref.field, ref.delta)));
        }
    }
    return exts.toOwnedSlice(gpa);
}

pub fn write(gpa: Allocator, dir: *directory.Directory, meta: *const segment.SegmentMeta, schema: *const schema_mod.Schema) !void {
    return writeImpl(gpa, dir, meta, null, schema, null);
}

fn parseLedger(arena: Allocator, bytes: []const u8, exts: []const []const u8) !Ledger {
    const ledger = std.json.parseFromSliceLeaky(Ledger, arena, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptFile,
    };
    try validateLedger(arena, ledger, exts);
    return ledger;
}

/// Borrow immutable file receipts from a validated ledger into caller scratch.
/// The receipts preserve original checksums; this does not re-bless file bytes.
pub fn readReceipts(arena: Allocator, dir: *const directory.Directory, meta: *const segment.SegmentMeta, schema: *const schema_mod.Schema) ![]const FileReceipt {
    const exts = try fileExtensions(arena, meta, schema);
    var name: [96]u8 = undefined;
    const bytes = try dir.readSegmentFileAllocMax(arena, meta.idSlice(), try meta.ledgerExt(&name), try ledgerMaxBytes(exts));
    return (try parseLedger(arena, bytes, exts)).files;
}

/// Derive only across one immutable segment. Unchanged filenames keep their
/// original checksum: later corruption must not be blessed by another update.
/// Required ledger checksums are validated before reusing immutable entries.
pub fn writeDerived(gpa: Allocator, dir: *directory.Directory, meta: *const segment.SegmentMeta, previous: *const segment.SegmentMeta, schema: *const schema_mod.Schema) !void {
    if (!std.mem.eql(u8, &meta.id, &previous.id) or meta.num_docs != previous.num_docs or
        (meta.del_gen == previous.del_gen and meta.del_stamp != previous.del_stamp) or
        !std.mem.eql(u64, meta.total_tokens, previous.total_tokens) or !std.mem.eql(u32, meta.doc_counts, previous.doc_counts)) return error.CorruptFile;
    return writeImpl(gpa, dir, meta, previous, schema, null);
}

/// The exclusive producer has finished these immutable files. Borrow the
/// opened segment's exact images/verified receipts until the ledger is written.
/// Schema and metadata describe that same segment; no Reader ownership moves.
pub fn writeOpened(gpa: Allocator, dir: *directory.Directory, opened: *const segment_reader_mod.SegmentReader, schema: *const schema_mod.Schema) !void {
    return writeImpl(gpa, dir, opened.meta, null, schema, opened);
}

fn openedReceipt(opened: ?*const segment_reader_mod.SegmentReader, ext: []const u8) ?FileReceipt {
    const reader = opened orelse return null;
    if (reader.integrityReceipt(ext)) |receipt| return .{ .ext = ext, .size = receipt.size, .crc32 = receipt.crc32 };
    if (reader.integrityBytes(ext)) |image| return .{ .ext = ext, .size = image.len, .crc32 = checksum_mod.Crc32.hash(image) };
    return null;
}

fn writeImpl(gpa: Allocator, dir: *directory.Directory, meta: *const segment.SegmentMeta, previous: ?*const segment.SegmentMeta, schema: *const schema_mod.Schema, opened: ?*const segment_reader_mod.SegmentReader) !void {
    var name_buffer: [96]u8 = undefined;
    const name = try meta.ledgerExt(&name_buffer);
    // Already published ledgers are immutable. Check before calculating a second,
    // unused full set of file hashes (commit commonly revisits an NRT ledger).
    if (try dir.segmentFileExists(meta.idSlice(), name)) return try checkImpl(gpa, dir, meta, schema, opened);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reuse: std.StringHashMapUnmanaged(Entry) = .empty;
    if (previous) |old| old_ledger: {
        var old_name: [96]u8 = undefined;
        const old_exts = try fileExtensions(arena, old, schema);
        const bytes = dir.readSegmentFileAllocMax(arena, old.idSlice(), try old.ledgerExt(&old_name), try ledgerMaxBytes(old_exts)) catch |err| switch (err) {
            error.FileNotFound => break :old_ledger, // A freshly flushed NRT segment has no ledger yet.
            else => return err,
        };
        const ledger = try parseLedger(arena, bytes, old_exts);
        for (ledger.files) |entry| try reuse.put(arena, entry.ext, entry);
    }
    const exts = try fileExtensions(arena, meta, schema);
    const entries = try arena.alloc(Entry, exts.len);
    for (exts, entries) |ext, *entry| {
        if (reuse.get(ext)) |unchanged| {
            entry.* = unchanged;
            continue;
        }
        if (openedReceipt(opened, ext)) |receipt| {
            entry.* = receipt;
            continue;
        }
        const crc = try dir.segmentFileCrc32(meta.idSlice(), ext);
        entry.* = .{ .ext = ext, .size = crc.bytes, .crc32 = crc.crc32 };
    }
    const json = try std.json.Stringify.valueAlloc(arena, Ledger{ .format_version = formats.format_version, .files = entries, .files_crc32 = entriesChecksum(entries) }, .{});
    try dir.writeSegmentFile(meta.idSlice(), name, json);
}

pub fn check(gpa: Allocator, dir: *directory.Directory, meta: *const segment.SegmentMeta, schema: *const schema_mod.Schema) !void {
    return checkImpl(gpa, dir, meta, schema, null);
}

fn checkImpl(gpa: Allocator, dir: *directory.Directory, meta: *const segment.SegmentMeta, schema: *const schema_mod.Schema, opened: ?*const segment_reader_mod.SegmentReader) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var name_buffer: [96]u8 = undefined;
    const name = try meta.ledgerExt(&name_buffer);
    const exts = try fileExtensions(arena, meta, schema);
    const bytes = try dir.readSegmentFileAllocMax(arena, meta.idSlice(), name, try ledgerMaxBytes(exts));
    const ledger = try parseLedger(arena, bytes, exts);
    for (ledger.files) |entry| {
        const ext = entry.ext;
        if (openedReceipt(opened, ext)) |receipt| {
            if (entry.size != receipt.size or entry.crc32 != receipt.crc32) return error.CorruptFile;
            continue;
        }
        const crc = try dir.segmentFileCrc32(meta.idSlice(), ext);
        if (entry.size != crc.bytes or entry.crc32 != crc.crc32) return error.CorruptFile;
    }
}

pub fn checkIndex(gpa: Allocator, io: std.Io, path: []const u8) !void {
    return checkIndexWithProviders(gpa, io, path, &.{});
}
pub fn checkIndexWithProviders(gpa: Allocator, io: std.Io, path: []const u8, providers: []const analyzer_mod.Provider) !void {
    var dir = try directory.Directory.open(gpa, io, path);
    defer dir.close();
    var guard = try dir.snapshotGuard(.shared);
    defer guard.deinit();
    var mn = (try manifest.readWithProviders(gpa, &dir, providers)) orelse return error.IndexNotFound;
    defer mn.deinit();
    for (mn.segments.items) |*meta| try check(gpa, &dir, meta, &mn.schema);
    // Use exactly the manifest just checked, even if a later commit is published.
    var reader = try reader_mod.IndexReader.openSnapshot(gpa, io, &dir, &mn);
    defer reader.deinit();
    for (reader.segments) |*seg| try checkStructure(gpa, &reader.schema, seg);
}

// Offline structural verification. Queries do not pay for this full traversal.
// Scratch is reused per document/term; counts use one u32 per physical document.
fn checkStructure(gpa: Allocator, schema: *const schema_mod.Schema, seg: *segment_reader_mod.SegmentReader) !void {
    try seg.payload.verify(gpa, seg);
    if (seg.strings_reader) |strings| try strings.validateContents();
    for (seg.term_dict.sections, 0..) |section, i| {
        if (section.field_id >= schema.numFields() or !schema.field(section.field_id).indexed) return error.CorruptFile;
        if (i > 0 and section.field_id <= seg.term_dict.sections[i - 1].field_id) return error.CorruptFile;
    }
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const seen = try gpa.alloc(bool, schema.numFields());
    defer gpa.free(seen);
    // Snapshot construction validates overlay events only. Offline integrity
    // also checks source text, including older rows hidden by a newer delta.
    for (seg.columns.fields) |overlay| {
        const def = schema.field(overlay.ref.field);
        if (def.type != .json) continue;
        for ([_]@TypeOf(overlay.base){ overlay.base, overlay.changes }) |maybe| if (maybe) |image| {
            for (0..image.rows) |ordinal| {
                if (!scratch.reset(.retain_capacity)) return error.OutOfMemory;
                const row = try image.rowAt(@intCast(ordinal));
                for (0..row.len()) |i| try typed_values.validate(def, try row.value(scratch.allocator(), i));
            }
        };
    }
    for (schema.fields.items, 0..) |def, fid| {
        const bits = seg.presence_reader.column(@intCast(fid));
        if (seg.meta.num_docs % 8 != 0 and bits.len > 0) {
            const mask = (@as(u8, 1) << @as(u3, @intCast(seg.meta.num_docs % 8))) - 1;
            if (bits[bits.len - 1] & ~mask != 0) return error.CorruptFile;
        }
        if (def.type.isBinaryColumn()) {
            const col = (try seg.binary_reader.?.field(@intCast(fid))) orelse return error.CorruptFile;
            for (0..seg.meta.num_docs) |doc| {
                if (!scratch.reset(.retain_capacity)) return error.OutOfMemory;
                const row = try col.row(@intCast(doc));
                if ((row.len() != 0) != presence.contains(bits, @intCast(doc))) return error.CorruptFile;
                for (0..row.len()) |i| try typed_values.validate(def, try row.at(scratch.allocator(), i));
            }
        }
        if (def.fast and (def.type == .text or def.type == .string)) {
            const column = (try (seg.strings_reader orelse return error.CorruptFile).field(@intCast(fid))) orelse return error.CorruptFile;
            for (0..seg.meta.num_docs) |doc| if (((try column.ordinalsFor(@intCast(doc))).len() != 0) != presence.contains(bits, @intCast(doc))) return error.CorruptFile;
        }
        if (def.type.isNumeric() and def.multi_valued) {
            const column = (try (seg.numeric_reader orelse return error.CorruptFile).field(@intCast(fid))) orelse return error.CorruptFile;
            for (0..seg.meta.num_docs) |doc| {
                const row = try column.row(@intCast(doc));
                if ((row.len() != 0) != presence.contains(bits, @intCast(doc))) return error.CorruptFile;
                if (def.type == .f64 or def.type == .f32 or def.type == .boolean) for (0..row.len()) |i| {
                    const value = try row.at(i);
                    if (!typed_values.validNumericEncoding(def.type, value)) return error.CorruptFile;
                };
            }
        }
        if (def.type.isNumeric() and !def.multi_valued) {
            const cr = seg.column_reader orelse return error.CorruptFile;
            var cursor = try cr.cursor((try cr.columnForField(@intCast(fid))) orelse return error.CorruptFile);
            for (0..seg.meta.num_docs) |doc| {
                const value = try cursor.get(@intCast(doc));
                if ((def.type == .f64 or def.type == .f32 or def.type == .boolean) and presence.contains(bits, @intCast(doc))) {
                    if (!typed_values.validNumericEncoding(def.type, value)) return error.CorruptFile;
                }
            }
        }
        if (def.type == .vector) {
            const dense = if (def.vector_kind == .dense) seg.vector_reader.?.field(@intCast(fid)) orelse return error.CorruptFile else null;
            const ext_field = if (def.vector_kind != .dense or def.vector_index.quantization != .none) seg.vector_extra.?.field(@intCast(fid)) orelse return error.CorruptFile else null;
            const muvera_fde_vr = if (def.vector_kind == .multi_dense and def.vector_index.quantization == .binary and ext_field.?.fde_index) try ext_field.?.fdeVectors() else null;
            const muvera_fde_qr = if (def.vector_kind == .multi_dense and def.vector_index.quantization == .binary and ext_field.?.fde_index) (try ext_field.?.fdeQuantizedReader()) orelse return error.CorruptFile else null;
            for (0..seg.meta.num_docs) |doc| {
                const doc_u32: u32 = @intCast(doc);
                const present = if (dense) |field| seg.vector_reader.?.present(field, doc_u32) else ext_field.?.present(doc_u32);
                if (present != presence.contains(bits, doc_u32)) return error.CorruptFile;
                if (present and def.vector_index.quantization == .binary) {
                    var qrow_buf: [512]u8 = undefined;
                    if (def.vector_kind == .dense) {
                        const row = try ext_field.?.readFixedRow(doc_u32, &qrow_buf);
                        for (0..def.dimensions) |dimension| {
                            const encoded = row[dimension / 8] & (@as(u8, 1) << @as(u3, @intCast(dimension % 8))) != 0;
                            if (encoded != (seg.vector_reader.?.value(dense.?, doc_u32, dimension) > 0)) return error.CorruptFile;
                        }
                    } else if (def.vector_kind == .multi_dense) {
                        if (ext_field.?.fde_index) {
                            const fde_vf = muvera_fde_vr.?.field(@intCast(fid)) orelse return error.CorruptFile;
                            const fde_qf = muvera_fde_qr.?.field(@intCast(fid)) orelse return error.CorruptFile;
                            const row = try fde_qf.readFixedRow(doc_u32, &qrow_buf);
                            for (0..fde_vf.dimensions) |dimension| {
                                const encoded = row[dimension / 8] & (@as(u8, 1) << @as(u3, @intCast(dimension % 8))) != 0;
                                if (encoded != (muvera_fde_vr.?.value(fde_vf, doc_u32, dimension) > 0)) return error.CorruptFile;
                            }
                        } else {
                            const range = ext_field.?.multiRowRange(doc_u32) orelse return error.CorruptFile;
                            const rows_vr = ext_field.?.rows();
                            const rows_vf = rows_vr.field(@intCast(fid)) orelse return error.CorruptFile;
                            const q_src = ext_field.?.rowQuantizedSource();
                            const stride = vector_extra_mod.navigationRowBytes(.binary, def.dimensions);
                            for (0..range.count) |r_idx| {
                                const tok_ord = range.first + @as(u32, @intCast(r_idx));
                                try q_src.readExact(@as(u64, tok_ord) * stride, qrow_buf[0..stride]);
                                for (0..def.dimensions) |dimension| {
                                    const encoded = qrow_buf[dimension / 8] & (@as(u8, 1) << @as(u3, @intCast(dimension % 8))) != 0;
                                    if (encoded != (rows_vr.value(rows_vf, tok_ord, dimension) > 0)) return error.CorruptFile;
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    for (0..seg.meta.num_docs) |doc| {
        if (!scratch.reset(.retain_capacity)) return error.OutOfMemory;
        const arena = scratch.allocator();
        @memset(seen, false);
        // This is a private reader: no concurrent stored-field users exist.
        const fields = try seg.docstore.getDoc(arena, @intCast(doc));
        if (doc == seg.docstore.cached_first_doc) try checkStoredBlock(seg.docstore.cached_bytes, seg.docstore.cached_docs);
        for (fields) |field| {
            if (field.field_id >= schema.numFields()) return error.CorruptFile;
            if (seen[field.field_id] and !schema.field(field.field_id).multi_valued) return error.CorruptFile;
            seen[field.field_id] = true;
            const def = schema.field(field.field_id);
            if (!def.stored) return error.CorruptFile;
            if (seg.meta.columnUpdated(field.field_id)) {
                if (def.type.isNumeric()) {
                    _ = typed_values.parseNumeric(def.type, field.value) catch return error.CorruptFile;
                } else if (def.type != .binary and !std.unicode.utf8ValidateSlice(field.value)) return error.CorruptFile;
                continue; // Stored input and independently mutable docvalues are separate representations.
            }
            if (!presence.contains(seg.presence_reader.column(field.field_id), @intCast(doc))) return error.CorruptFile;
            if (def.type.isNumeric()) {
                const value = typed_values.parseNumeric(def.type, field.value) catch return error.CorruptFile;
                if (def.multi_valued) {
                    const column = (try seg.numeric_reader.?.field(field.field_id)) orelse return error.CorruptFile;
                    if (!try (try column.row(@intCast(doc))).containsRange(value, value)) return error.CorruptFile;
                } else if (value != try seg.columnValue(field.field_id, @intCast(doc))) return error.CorruptFile;
            } else if (def.type == .vector) {
                const input = vector_extra_mod.parseJson(arena, field.value, def.vector_kind, def.dimensions, def.metric) catch |err| return if (err == error.OutOfMemory) err else error.CorruptFile;
                if (input == .dense) {
                    const vr = seg.vector_reader.?;
                    const vf = vr.field(field.field_id).?;
                    for (input.dense, 0..) |value, dim| {
                        const expected = vectors.storedValue(def.vector_datatype, value) catch return error.CorruptFile;
                        if (@as(u32, @bitCast(expected)) != @as(u32, @bitCast(vr.value(vf, @intCast(doc), dim)))) return error.CorruptFile;
                    }
                } else {
                    const stored = (try seg.vector_extra.?.field(field.field_id).?.get(arena, @intCast(doc))) orelse return error.CorruptFile;
                    switch (input) {
                        .sparse => |v| if (!std.mem.eql(u32, v.indices, stored.sparse.indices) or !std.mem.eql(f32, v.values, stored.sparse.values)) return error.CorruptFile,
                        .multi_dense => |v| {
                            if (v.rows != stored.multi_dense.rows or v.values.len != stored.multi_dense.values.len) return error.CorruptFile;
                            for (v.values, stored.multi_dense.values) |value, got| {
                                const expected = vectors.storedValue(def.vector_datatype, value) catch return error.CorruptFile;
                                if (@as(u32, @bitCast(expected)) != @as(u32, @bitCast(got))) return error.CorruptFile;
                            }
                        },
                        .dense => unreachable,
                    }
                }
            } else if (def.indexed and !std.unicode.utf8ValidateSlice(field.value)) return error.CorruptFile;
            if (def.fast and (def.type == .text or def.type == .string)) {
                const column = (try seg.strings_reader.?.field(field.field_id)) orelse return error.CorruptFile;
                const wanted = (try column.lookup(field.value)) orelse return error.CorruptFile;
                const ords = try column.ordinalsFor(@intCast(doc));
                var found = false;
                for (0..ords.len()) |i| if (try ords.at(i) == wanted) {
                    found = true;
                    break;
                };
                if (!found) return error.CorruptFile;
            }
        }
        // Reanalyse stored values independently, preserving per-field value order,
        // cumulative positions, stream end state and configured offset gap.
        for (schema.fields.items, 0..) |def, fid| {
            if (!def.offsets or !def.stored) continue;
            var offsets = try seg.offsets_reader.?.iteratorAlloc(arena, @intCast(doc));
            defer offsets.deinit();
            var position: u32 = 0;
            var byte_base: u32 = 0;
            var first = true;
            for (fields) |field| {
                if (field.field_id != fid) continue;
                if (!first) position = std.math.add(u32, position, def.position_gap) catch return error.CorruptFile;
                first = false;
                if (def.type == .json and def.json_options.analyzed_strings) {
                    const indexed = try json_text_mod.analyze(arena, schema, @intCast(fid), field.value, position, byte_base);
                    var dedup = inversion_mod.PositionDedup{ .scratch = arena };
                    for (indexed.tokens) |analyzed| {
                        if (!try dedup.accept(analyzed.position, analyzed.term)) continue;
                        const token = blk: {
                            while (try offsets.next()) |entry| if (entry.field == fid) break :blk entry;
                            return error.CorruptFile;
                        };
                        if (analyzed.position != token.position or analyzed.start != token.start or analyzed.end != token.end or !std.mem.eql(u8, analyzed.term, token.term)) return error.CorruptFile;
                    }
                    position = indexed.end_position;
                    byte_base = std.math.add(u32, byte_base, @intCast(field.value.len)) catch return error.CorruptFile;
                    byte_base = std.math.add(u32, byte_base, def.offset_gap) catch return error.CorruptFile;
                    continue;
                }
                if (def.index_graph.mode == .flatten) {
                    const analyzer = try schema.configureAnalyzer(arena, def);
                    const indexed = try indexing_mod.collect(arena, &analyzer, field.value, schema.indexSynonymMap(@intCast(fid)), def.index_synonym_keep_original, def.index_graph);
                    var dedup = inversion_mod.PositionDedup{ .scratch = arena };
                    for (indexed.tokens) |analyzed| {
                        const pos = std.math.add(u32, position, analyzed.pos) catch return error.CorruptFile;
                        if (!try dedup.accept(pos, analyzed.text)) continue;
                        const token = blk: {
                            while (try offsets.next()) |entry| if (entry.field == fid) break :blk entry;
                            return error.CorruptFile;
                        };
                        const start = std.math.add(u32, byte_base, analyzed.start) catch return error.CorruptFile;
                        const end = std.math.add(u32, byte_base, analyzed.end) catch return error.CorruptFile;
                        if (pos != token.position or start != token.start or end != token.end or !std.mem.eql(u8, analyzed.text, token.term)) return error.CorruptFile;
                    }
                    position = std.math.add(u32, position, indexed.end_position) catch return error.CorruptFile;
                    byte_base = std.math.add(u32, byte_base, indexed.end_offset) catch return error.CorruptFile;
                    byte_base = std.math.add(u32, byte_base, def.offset_gap) catch return error.CorruptFile;
                    continue;
                }
                var stream = try (&(try schema.configureAnalyzer(arena, def))).tokenStream(arena, field.value);
                var dedup = inversion_mod.PositionDedup{ .scratch = arena };
                while (stream.next()) {
                    position = std.math.add(u32, position, stream.token.increment) catch return error.CorruptFile;
                    if (position == 0) return error.CorruptFile;
                    if (!try dedup.accept(position - 1, stream.token.text)) continue;
                    const token = blk: {
                        while (try offsets.next()) |entry| if (entry.field == fid) break :blk entry;
                        return error.CorruptFile;
                    };
                    const start = std.math.add(u32, byte_base, stream.token.start) catch return error.CorruptFile;
                    const end = std.math.add(u32, byte_base, stream.token.end) catch return error.CorruptFile;
                    if (position - 1 != token.position or start != token.start or end != token.end or !std.mem.eql(u8, stream.token.text, token.term)) return error.CorruptFile;
                }
                const final = stream.end() catch |err| switch (err) {
                    error.ExternalAnalyzerFailure => return error.ExternalAnalyzerFailure,
                    else => return error.CorruptFile,
                };
                position = std.math.add(u32, position, final.increment) catch return error.CorruptFile;
                byte_base = std.math.add(u32, byte_base, final.offset) catch return error.CorruptFile;
                byte_base = std.math.add(u32, byte_base, def.offset_gap) catch return error.CorruptFile;
            }
            while (try offsets.next()) |entry| if (entry.field == fid) return error.CorruptFile;
        }
        if (seg.offsets_reader) |offsets| {
            var it = try offsets.iteratorAlloc(arena, @intCast(doc));
            defer it.deinit();
            while (try it.next()) |entry| {
                if (!schema.field(entry.field).offsets or !presence.contains(seg.presence_reader.column(entry.field), @intCast(doc))) return error.CorruptFile;
                const posting = (try seg.term_dict.lookup(entry.field, entry.term)) orelse return error.CorruptFile;
                var local = std.heap.ArenaAllocator.init(gpa);
                defer local.deinit();
                var cursor = try formats.PostingsIterator.initSource(local.allocator(), seg.idx_reader.byteSource(), seg.pos_reader.byteSource(), posting, true);
                if (!try cursor.advance(@intCast(doc)) or cursor.doc() != doc) return error.CorruptFile;
                const positions = try cursor.positions();
                if (std.mem.indexOfScalar(u32, positions, entry.position) == null) return error.CorruptFile;
            }
        }
        for (schema.fields.items, 0..) |def, fid| {
            if (seg.meta.columnUpdated(@intCast(fid))) continue;
            if (def.stored and seen[fid] != presence.contains(seg.presence_reader.column(@intCast(fid)), @intCast(doc))) return error.CorruptFile;
            if (def.stored and def.type.isBinaryColumn()) {
                const col = (try seg.binary_reader.?.field(@intCast(fid))) orelse return error.CorruptFile;
                const row = try col.row(@intCast(doc));
                var i: usize = 0;
                for (fields) |field| if (field.field_id == fid) {
                    if (i >= row.len()) return error.CorruptFile;
                    const image = try row.at(arena, i);
                    const canonical = if (def.type == .json and try json_fields_mod.source(image, def.json_options) == null)
                        json_fields_mod.encodeStored(arena, def.json_options, field.value) catch |err| return if (err == error.OutOfMemory) err else error.CorruptFile
                    else if (def.type.isTypedColumn())
                        typed_values.encode(arena, def, field.value) catch |err| return if (err == error.OutOfMemory) err else error.CorruptFile
                    else
                        field.value;
                    if (!std.mem.eql(u8, canonical, image)) return error.CorruptFile;
                    i += 1;
                };
                if (i != row.len()) return error.CorruptFile;
            }
            if (def.stored and def.multi_valued and def.type.isNumeric()) {
                var values: std.ArrayList(u64) = .empty;
                for (fields) |field| if (field.field_id == fid) try values.append(arena, typed_values.parseNumeric(def.type, field.value) catch return error.CorruptFile);
                std.mem.sort(u64, values.items, {}, std.sort.asc(u64));
                const column = (try seg.numeric_reader.?.field(@intCast(fid))) orelse return error.CorruptFile;
                const row = try column.row(@intCast(doc));
                if (row.len() != values.items.len) return error.CorruptFile;
                for (values.items, 0..) |value, i| if (value != try row.at(i)) return error.CorruptFile;
            }
            if (def.stored and def.fast and (def.type == .text or def.type == .string)) {
                const column = (try seg.strings_reader.?.field(@intCast(fid))) orelse return error.CorruptFile;
                const ords = try column.ordinalsFor(@intCast(doc));
                for (0..ords.len()) |i| {
                    const value = try column.term(arena, try ords.at(i));
                    var found = false;
                    for (fields) |field| if (field.field_id == fid and std.mem.eql(u8, value, field.value)) {
                        found = true;
                        break;
                    };
                    if (!found) return error.CorruptFile;
                }
            }
        }
    }
    const counts = try gpa.alloc(u32, seg.meta.num_docs);
    defer gpa.free(counts);
    var previous: std.ArrayList(u8) = .empty;
    defer previous.deinit(gpa);
    var posting_end: usize = 0;
    var positions_end: usize = 0;
    for (schema.fields.items, 0..) |def, fid| {
        @memset(counts, 0);
        previous.clearRetainingCapacity();
        var terms = seg.term_dict.iterate(@intCast(fid));
        defer terms.deinit();
        var num_terms: u64 = 0;
        var sum_doc_freq: u64 = 0;
        var total_tokens: u64 = 0;
        while (try terms.next()) |entry| {
            if (!def.isLexical() or entry.term.len > 32766 or !std.unicode.utf8ValidateSlice(entry.term)) return error.CorruptFile;
            if (def.type == .json) {
                var key_arena = std.heap.ArenaAllocator.init(gpa);
                defer key_arena.deinit();
                _ = try json_text_mod.decode(key_arena.allocator(), entry.term);
            }
            if (num_terms > 0 and !std.mem.lessThan(u8, previous.items, entry.term)) return error.CorruptFile;
            previous.clearRetainingCapacity();
            try previous.appendSlice(gpa, entry.term);
            num_terms += 1;
            if (!scratch.reset(.retain_capacity)) return error.OutOfMemory;
            var postings = try formats.PostingsIterator.initSource(scratch.allocator(), seg.idx_reader.byteSource(), seg.pos_reader.byteSource(), entry.postings_offset, def.positions);
            if (postings.df == 0 or postings.blocks_start != posting_end) return error.CorruptFile;
            postings.doc_limit = seg.meta.num_docs;
            var previous_doc: ?u32 = null;
            var df: u64 = 0;
            while (try postings.nextDoc()) {
                const doc = postings.doc();
                const freq = postings.freq();
                if (doc >= seg.meta.num_docs or !presence.contains(seg.presence_reader.column(@intCast(fid)), doc)) return error.CorruptFile;
                if (previous_doc) |prev| if (doc <= prev) return error.CorruptFile;
                previous_doc = doc;
                counts[doc] = std.math.add(u32, counts[doc], freq) catch return error.CorruptFile;
                total_tokens = std.math.add(u64, total_tokens, freq) catch return error.CorruptFile;
                df += 1;
                const bounds = postings.blockBounds() orelse return error.CorruptFile;
                const norm = if (schema.normColumnOf(@intCast(fid))) |col| seg.fieldNorm(col, doc) else 1;
                if (bounds.max_freq < freq or bounds.min_norm > norm) return error.CorruptFile;
                if (def.positions) {
                    const positions = try postings.positions();
                    if (def.offsets) {
                        var offsets = try seg.offsets_reader.?.iteratorAlloc(scratch.allocator(), doc);
                        defer offsets.deinit();
                        var matched: usize = 0;
                        while (try offsets.next()) |token| {
                            if (token.field != fid or !std.mem.eql(u8, token.term, entry.term)) continue;
                            if (matched >= positions.len or positions[matched] != token.position) return error.CorruptFile;
                            matched += 1;
                        }
                        if (matched != positions.len) return error.CorruptFile;
                    }
                    if (positions.len != freq) return error.CorruptFile;
                    for (positions, 0..) |pos, i| if (i > 0 and pos <= positions[i - 1]) return error.CorruptFile;
                }
            }
            if (df != postings.df) return error.CorruptFile;
            sum_doc_freq = std.math.add(u64, sum_doc_freq, df) catch return error.CorruptFile;
            // positions() has established this term's lazy directory/span
            // proof. Only this offline pass checks coverage between terms.
            if (postings.separate_positions) {
                if (postings.positions_start != positions_end) return error.CorruptFile;
                positions_end = postings.positions_end;
            }
            posting_end = if (postings.compact)
                postings.block_end
            else
                postings.base + postings.header_len + @as(usize, postings.num_blocks) * 20;
        }
        if (seg.term_dict.sectionFor(@intCast(fid))) |section| if (section.num_terms != num_terms) return error.CorruptFile;
        var doc_count: u64 = 0;
        for (counts, 0..) |count, doc| {
            if (count > 0) doc_count += 1;
            if (schema.normColumnOf(@intCast(fid))) |col| if (seg.norm_columns[col][doc] != formats.quantizeLen(count)) return error.CorruptFile;
        }
        const field_stats = seg.term_stats.field(@intCast(fid)).?;
        if (field_stats.terms != num_terms or field_stats.sum_doc_freq != sum_doc_freq or field_stats.sum_total_term_freq != total_tokens) return error.CorruptFile;
        if (total_tokens != seg.meta.total_tokens[fid] or doc_count != seg.meta.doc_counts[fid]) return error.CorruptFile;
    }
    if (posting_end != seg.idx_reader.len()) return error.CorruptFile;
    if (positions_end != seg.pos_reader.len()) return error.CorruptFile;
}

fn checkStoredBlock(bytes: []const u8, docs: u32) !void {
    var off: usize = 0;
    for (0..docs) |_| {
        if (off > bytes.len or bytes.len - off < 2) return error.CorruptFile;
        const fields = formats.getU16(bytes, off);
        off += 2;
        for (0..fields) |_| {
            if (off > bytes.len or bytes.len - off < 2) return error.CorruptFile;
            off += 2;
            var cursor = varint.Cursor.init(bytes[off..]);
            const len = cursor.readU32() catch return error.CorruptFile;
            off += cursor.pos;
            if (len > bytes.len - off) return error.CorruptFile;
            off += len;
        }
    }
    if (off != bytes.len) return error.CorruptFile;
}
test "storage derived ledgers preserve immutable checksums and reject corrupt provenance" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "n", .type = .u64 });
    var writer = try writer_mod.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "1" }} });
    try writer.commit();
    var previous = try writer.mn.segments.items[0].clone(a);
    defer previous.deinit(a);
    _ = try writer.deleteQuery(.{ .root = .match_all });
    try writer.flushPendingDeletes();
    const next = &writer.mn.segments.items[0];
    var old_name_buffer: [96]u8 = undefined;
    const old_name = try previous.ledgerExt(&old_name_buffer);
    var next_name_buffer: [96]u8 = undefined;
    const next_name = try next.ledgerExt(&next_name_buffer);
    const old_bytes = try writer.dir.readSegmentFileAlloc(a, previous.idSlice(), old_name);
    defer a.free(old_bytes);
    const parsed = try std.json.parseFromSlice(Ledger, a, old_bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(entriesChecksum(parsed.value.files), parsed.value.files_crc32);
    try check(a, &writer.dir, next, &schema);

    for ([_][]const u8{ directory.ext_store, directory.ext_pos }) |ext| {
        const original = try writer.dir.readSegmentFileAlloc(a, previous.idSlice(), ext);
        defer a.free(original);
        const corrupted = try a.alloc(u8, @max(original.len, 1));
        defer a.free(corrupted);
        @memcpy(corrupted[0..original.len], original);
        if (original.len == 0) corrupted[0] = 1 else corrupted[0] ^= 1;
        try writer.dir.deleteSegmentFileChecked(previous.idSlice(), ext);
        try writer.dir.writeSegmentFile(previous.idSlice(), ext, corrupted);
        try writer.dir.deleteSegmentFileChecked(next.idSlice(), next_name);
        try writeDerived(a, &writer.dir, next, &previous, &schema);
        // Rehashing would bless corruption, including an originally empty stream.
        try std.testing.expectError(error.CorruptFile, check(a, &writer.dir, next, &schema));
        try writer.dir.deleteSegmentFileChecked(previous.idSlice(), ext);
        try writer.dir.writeSegmentFile(previous.idSlice(), ext, original);
        try check(a, &writer.dir, next, &schema);
    }

    const entries = try a.dupe(Entry, parsed.value.files);
    defer a.free(entries);
    for (0..3) |case| {
        @memcpy(entries, parsed.value.files);
        var bad = parsed.value;
        bad.files = entries;
        switch (case) {
            0 => entries[0].size += 1, // Stale own CRC.
            1 => entries[1] = entries[0], // Well-checksummed duplicate.
            2 => std.mem.swap(Entry, &entries[0], &entries[1]), // Well-checksummed wrong order.
            else => unreachable,
        }
        if (case != 0) bad.files_crc32 = entriesChecksum(entries);
        const malformed = try std.json.Stringify.valueAlloc(a, bad, .{});
        defer a.free(malformed);
        try writer.dir.deleteSegmentFileChecked(previous.idSlice(), old_name);
        try writer.dir.writeSegmentFile(previous.idSlice(), old_name, malformed);
        try writer.dir.deleteSegmentFileChecked(next.idSlice(), next_name);
        try std.testing.expectError(error.CorruptFile, writeDerived(a, &writer.dir, next, &previous, &schema));
        try std.testing.expect(!try writer.dir.segmentFileExists(next.idSlice(), next_name));
    }
    try writer.dir.deleteSegmentFileChecked(previous.idSlice(), old_name);
    try writer.dir.writeSegmentFile(previous.idSlice(), old_name, old_bytes);
    var wrong_source = previous;
    wrong_source.num_docs += 1;
    try std.testing.expectError(error.CorruptFile, writeDerived(a, &writer.dir, next, &wrong_source, &schema));
    wrong_source = previous;
    wrong_source.id[0] = if (wrong_source.id[0] == '0') '1' else '0';
    try std.testing.expectError(error.CorruptFile, writeDerived(a, &writer.dir, next, &wrong_source, &schema));
    wrong_source = previous;
    wrong_source.del_gen = next.del_gen;
    wrong_source.del_stamp = next.del_stamp + 1;
    try std.testing.expectError(error.CorruptFile, writeDerived(a, &writer.dir, next, &wrong_source, &schema));

    // Fresh NRT segments have no previous ledger. Hash all their files normally.
    try writer.dir.deleteSegmentFileChecked(previous.idSlice(), old_name);
    try writeDerived(a, &writer.dir, next, &previous, &schema);
    try check(a, &writer.dir, next, &schema);
    try writer.dir.writeSegmentFile(previous.idSlice(), old_name, old_bytes);
    const Allocation = struct {
        fn run(allocator: Allocator, dir: *directory.Directory, current: *const segment.SegmentMeta, before: *const segment.SegmentMeta, definition: *const schema_mod.Schema) !void {
            var buffer: [96]u8 = undefined;
            const name = try current.ledgerExt(&buffer);
            try dir.deleteSegmentFileChecked(current.idSlice(), name);
            defer dir.deleteSegmentFile(current.idSlice(), name);
            try writeDerived(allocator, dir, current, before, definition);
            try check(std.testing.allocator, dir, current, definition);
        }
    };
    try allocation_test_mod.checkAllFailures(a, Allocation.run, .{ &writer.dir, next, &previous, &schema });
    try writeDerived(a, &writer.dir, next, &previous, &schema);
    try check(a, &writer.dir, next, &schema);
}

test "deletion inherits immutable checksums instead of blessing structurally valid corruption" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    var writer = try writer_mod.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha" }} });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "beta" }} });
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    const meta = writer.mn.segments.items[0];
    const original = try writer.dir.readSegmentFileAlloc(a, meta.idSlice(), directory.ext_fieldnorm);
    defer a.free(original);
    const corrupt = try a.dupe(u8, original);
    defer a.free(corrupt);
    corrupt[corrupt.len - 1] ^= 1; // Another valid norm, with a different immutable checksum.
    var columns: std.ArrayList([]const u8) = .empty;
    defer columns.deinit(a);
    try norm_file.parseFieldNorms(a, corrupt, &columns);
    try writer.dir.deleteSegmentFileChecked(meta.idSlice(), directory.ext_fieldnorm);
    try writer.dir.writeSegmentFile(meta.idSlice(), directory.ext_fieldnorm, corrupt);
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteExactTerm("body", "alpha"));
    try std.testing.expectError(error.CorruptFile, writer.commit());
    try std.testing.expect(writer.failed);
    try writer.dir.deleteSegmentFileChecked(meta.idSlice(), directory.ext_fieldnorm);
    try writer.dir.writeSegmentFile(meta.idSlice(), directory.ext_fieldnorm, original);
    try writer.rollback();
    try writer.commit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    try std.testing.expectEqual(@as(u64, 2), try pinned.count(scratch.allocator(), .{ .root = .match_all }));
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteExactTerm("body", "alpha"));
    try writer.commit();
    try checkIndex(a, io, path);
    var reopened = try reader_mod.IndexReader.open(a, io, path);
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reopened.count(scratch.allocator(), .{ .root = .match_all }));
}

test "split positions retain phrase snapshots through merge and rollback" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .positions = true, .offsets = true });
    _ = try schema.addField(.{ .name = "plain", .type = .text, .positions = false });
    var writer = try writer_mod.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..129) |_| try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "alpha beta" },
        .{ .field_id = 1, .value = "alpha" },
    } });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "gamma" },
        .{ .field_id = 1, .value = "gamma" },
    } });
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    try std.testing.expectEqual(@as(usize, 2), pinned.segments.len);
    try std.testing.expect(pinned.segments[0].pos_reader.len() > 0);
    try std.testing.expectEqual(@as(u64, 0), pinned.segments[1].pos_reader.len());
    for (pinned.segments) |*seg| try std.testing.expect(try writer.dir.segmentFileExists(seg.meta.idSlice(), directory.ext_pos));
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    try std.testing.expectEqual(@as(u64, 129), try pinned.count(scratch.allocator(), .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } } }));
    try checkIndex(a, io, fixture.path());
    try writer.optimize();
    try checkIndex(a, io, fixture.path());
    try std.testing.expectEqual(@as(usize, 1), writer.mn.segments.items.len);
    for (pinned.segments) |*seg| try std.testing.expect(!try writer.dir.segmentFileExists(seg.meta.idSlice(), directory.ext_pos));
    // Unlinked input mappings, including positions, remain owned by this reader.
    try std.testing.expectEqual(@as(u64, 129), try pinned.count(scratch.allocator(), .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } } }));
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha beta" }} });
    var uncommitted = try writer.reader();
    defer uncommitted.deinit();
    try writer.rollback();
    try std.testing.expectEqual(@as(u64, 130), try uncommitted.count(scratch.allocator(), .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } } }));
    var reopened = try reader_mod.IndexReader.open(a, io, fixture.path());
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 129), try reopened.count(scratch.allocator(), .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } } }));
}

test "split positions require an empty file for inline and position-free terms" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .positions = false });
    _ = try schema.addField(.{ .name = "title", .type = .text, .positions = true });
    var writer = try writer_mod.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "alpha beta" },
        .{ .field_id = 1, .value = "alpha beta" },
    } });
    try writer.commit();
    const meta = &writer.mn.segments.items[0];
    {
        var reader = try reader_mod.IndexReader.open(a, io, fixture.path());
        defer reader.deinit();
        try std.testing.expectEqual(@as(u64, 0), reader.segments[0].pos_reader.len());
        try std.testing.expect(!reader.segments[0].pos_reader.isMapped());
    }
    try checkIndex(a, io, fixture.path());
    try writer.dir.deleteSegmentFileChecked(meta.idSlice(), directory.ext_pos);
    // Reader open must release earlier mappings when the required stream is absent.
    try std.testing.expectError(error.FileNotFound, reader_mod.IndexReader.open(a, io, fixture.path()));
    try std.testing.expectError(error.FileNotFound, check(a, &writer.dir, meta, &schema));
    try writer.dir.writeSegmentFile(meta.idSlice(), directory.ext_pos, &.{});
    try checkIndex(a, io, fixture.path());

    try writer.dir.deleteSegmentFileChecked(meta.idSlice(), directory.ext_pos);
    try writer.dir.writeSegmentFile(meta.idSlice(), directory.ext_pos, &.{0});
    var ledger_buffer: [96]u8 = undefined;
    try writer.dir.deleteSegmentFileChecked(meta.idSlice(), try meta.ledgerExt(&ledger_buffer));
    try write(a, &writer.dir, meta, &schema);
    try check(a, &writer.dir, meta, &schema);
    // A checksum-valid byte cannot be hidden in an unused positions stream.
    try std.testing.expectError(error.CorruptFile, checkIndex(a, io, fixture.path()));
}

test "split positions reject checksum-valid gaps overlap and unconsumed bytes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .positions = true });
    var writer = try writer_mod.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    const document_count = formats.postings_block_len + 1;
    for (0..document_count) |_| try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha beta" }} });
    try writer.commit();
    const meta = &writer.mn.segments.items[0];
    const original_idx = try writer.dir.readSegmentFileAlloc(a, meta.idSlice(), directory.ext_idx);
    defer a.free(original_idx);
    const original_pos = try writer.dir.readSegmentFileAlloc(a, meta.idSlice(), directory.ext_pos);
    defer a.free(original_pos);
    const locations = blk: {
        var reader = try reader_mod.IndexReader.open(a, io, fixture.path());
        defer reader.deinit();
        break :blk [2]usize{
            @intCast((try reader.segments[0].term_dict.lookup(0, "alpha")) orelse return error.CorruptFile),
            @intCast((try reader.segments[0].term_dict.lookup(0, "beta")) orelse return error.CorruptFile),
        };
    };
    const directories = [2]usize{
        @intCast(formats.getU64(original_idx, locations[0] + 16)),
        @intCast(formats.getU64(original_idx, locations[1] + 16)),
    };
    const Mutation = enum { trailing_positions, reused_directory, leading_gap, truncated_directory, trailing_postings };
    for (std.enums.values(Mutation)) |mutation| {
        const idx = try a.alloc(u8, original_idx.len + @intFromBool(mutation == .trailing_postings));
        defer a.free(idx);
        @memcpy(idx[0..original_idx.len], original_idx);
        const pos_len = original_pos.len + @as(usize, @intFromBool(mutation == .trailing_positions or mutation == .leading_gap)) - @intFromBool(mutation == .truncated_directory);
        const pos = try a.alloc(u8, pos_len);
        defer a.free(pos);
        if (mutation == .leading_gap) {
            pos[0] = 0;
            @memcpy(pos[1..], original_pos);
            // Individually valid term streams, shifted together by one byte.
            // Only cross-term/file coverage proves the leading byte is illegal.
            for (locations, directories) |location, table| {
                std.mem.writeInt(u64, idx[location + 16 ..][0..8], table + 1, .little);
                const directory_entries = 1 + (document_count + formats.postings_block_len - 1) / formats.postings_block_len;
                for (0..directory_entries) |entry| {
                    const at = table + entry * 8;
                    std.mem.writeInt(u64, pos[at + 1 ..][0..8], formats.getU64(original_pos, at) + 1, .little);
                }
            }
        } else {
            const copied = @min(original_pos.len, pos.len);
            @memcpy(pos[0..copied], original_pos[0..copied]);
            if (mutation == .trailing_positions) pos[pos.len - 1] = 0;
        }
        if (mutation == .reused_directory)
            std.mem.writeInt(u64, idx[locations[1] + 16 ..][0..8], directories[0], .little);
        if (mutation == .trailing_postings) idx[idx.len - 1] = 0;
        try writer.dir.deleteSegmentFileChecked(meta.idSlice(), directory.ext_idx);
        try writer.dir.writeSegmentFile(meta.idSlice(), directory.ext_idx, idx);
        try writer.dir.deleteSegmentFileChecked(meta.idSlice(), directory.ext_pos);
        try writer.dir.writeSegmentFile(meta.idSlice(), directory.ext_pos, pos);
        var ledger_buffer: [96]u8 = undefined;
        try writer.dir.deleteSegmentFileChecked(meta.idSlice(), try meta.ledgerExt(&ledger_buffer));
        try write(a, &writer.dir, meta, &schema);
        try check(a, &writer.dir, meta, &schema);
        try std.testing.expectError(error.CorruptFile, checkIndex(a, io, fixture.path()));
    }
}

test "split positions sink failures never publish partial segments and rollback can retry" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Fault = struct {
        phase: directory.Directory.Phase,
        calls: usize = 0,
        fn check(ctx: *anyopaque, phase: directory.Directory.Phase) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (phase != self.phase) return;
            self.calls += 1;
            // Installed after document staging: posting_output creates and
            // finishes term, idx, then pos. This is the positions sink only.
            if (self.calls == 3) return error.InjectedPositionSinkFailure;
        }
    };
    for ([_]directory.Directory.Phase{ .segment_created, .segment_written, .segment_synced }) |phase| {
        var fixture = try TestIndex.init();
        defer fixture.deinit();
        var schema = schema_mod.Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "body", .type = .text, .positions = true });
        var writer = try writer_mod.IndexWriter.create(a, io, fixture.path(), &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "stable" }} });
        try writer.commit();
        const committed_id = writer.mn.segments.items[0].id;
        var pinned = try writer.reader();
        defer pinned.deinit();
        const document_count = formats.postings_block_len + 1;
        for (0..document_count) |_| try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha beta" }} });
        const pending_id = writer.output.?.id;
        var fault = Fault{ .phase = phase };
        writer.dir.fault = .{ .ctx = &fault, .check = Fault.check };
        try std.testing.expectError(error.InjectedPositionSinkFailure, writer.commit());
        writer.dir.fault = null;
        try std.testing.expectEqual(@as(usize, 3), fault.calls);
        try std.testing.expect(writer.failed);
        try std.testing.expectEqual(@as(usize, 1), writer.mn.segments.items.len);
        try std.testing.expectEqualSlices(u8, &committed_id, writer.mn.segments.items[0].idSlice());
        try std.testing.expect(try writer.dir.segmentFileExists(&pending_id, directory.ext_pos));
        if (phase != .segment_created) {
            const bytes = try writer.dir.readSegmentFileAlloc(a, &pending_id, directory.ext_pos);
            defer a.free(bytes);
            try std.testing.expect(bytes.len > 0);
        }
        try checkIndex(a, io, fixture.path());
        var committed = try reader_mod.IndexReader.open(a, io, fixture.path());
        defer committed.deinit();
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try std.testing.expectEqual(@as(u64, 1), try committed.count(scratch.allocator(), .{ .root = .match_all }));
        try std.testing.expectEqual(@as(u64, 1), try pinned.count(scratch.allocator(), .{ .root = .{ .term = .{ .field = 0, .term = "stable" } } }));
        try std.testing.expectError(error.WriterFailed, writer.commit());
        try writer.rollback();
        try std.testing.expect(!try writer.dir.segmentFileExists(&pending_id, directory.ext_pos));
        for (0..document_count) |_| try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha beta" }} });
        try writer.commit();
        try checkIndex(a, io, fixture.path());
        var retried = try reader_mod.IndexReader.open(a, io, fixture.path());
        defer retried.deinit();
        try std.testing.expectEqual(@as(u64, document_count), try retried.count(scratch.allocator(), .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } } }));
        try std.testing.expectEqual(@as(u64, 1), try committed.count(scratch.allocator(), .{ .root = .match_all }));
    }
}

test "ZS-362 checkIndex accepts stored float16 and uint8 dense, sparse, and multi_dense vectors" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "d16", .type = .vector, .dimensions = 2, .metric = .cosine, .vector_datatype = .float16, .stored = true });
    _ = try schema.addField(.{ .name = "d8", .type = .vector, .dimensions = 2, .metric = .manhattan, .vector_datatype = .uint8, .stored = true });
    _ = try schema.addField(.{ .name = "m16", .type = .vector, .vector_kind = .multi_dense, .dimensions = 2, .metric = .dot, .vector_datatype = .float16, .stored = true });
    _ = try schema.addField(.{ .name = "m8", .type = .vector, .vector_kind = .multi_dense, .dimensions = 2, .metric = .l2, .vector_datatype = .uint8, .stored = true });
    _ = try schema.addField(.{ .name = "s16", .type = .vector, .vector_kind = .sparse, .metric = .dot, .vector_datatype = .float16, .stored = true });
    _ = try schema.addField(.{ .name = "s8", .type = .vector, .vector_kind = .sparse, .metric = .dot, .vector_datatype = .uint8, .stored = true });
    var writer = try writer_mod.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addDocument(.{
        .fields = &.{
            .{ .field = 0, .value = .{ .vector = .{ .dense = &.{ 0.3333, -0.7777 } } } },
            .{ .field = 1, .value = .{ .vector = .{ .dense = &.{ -10.0, 254.9 } } } },
            .{ .field = 2, .value = .{ .vector = .{ .multi_dense = .{ .values = &.{ 0.1234, 2.7182, -0.6666, 1.4142 }, .rows = 2 } } } },
            .{ .field = 3, .value = .{ .vector = .{ .multi_dense = .{ .values = &.{ 1.9, 300.0, -5.0, 42.7 }, .rows = 2 } } } },
            .{ .field = 4, .value = .{ .vector = .{ .sparse = .{ .indices = &.{ 1, 7 }, .values = &.{ 0.3333, 2.75 } } } } },
            .{ .field = 5, .value = .{ .vector = .{ .sparse = .{ .indices = &.{ 2, 9 }, .values = &.{ -1.25, 19.875 } } } } },
        },
    });
    try writer.commit();
    try checkIndex(a, io, fixture.path());
}

test "ZS-491 paged_blocks serves term, postings, positions, offsets, store, merge, highlight, and integrity without mmap" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .indexed = true, .stored = true, .positions = true, .offsets = true });
    _ = try schema.addField(.{ .name = "tag", .type = .text, .indexed = true, .stored = true, .positions = false });

    var writer = try writer_mod.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    writer.dir.paged_blocks = true;

    // Segment 1: > 128 docs so `.idx` has multi-block skip tables AND `.pos` is non-empty!
    for (0..150) |i| {
        const body = try std.fmt.allocPrint(a, "alpha beta gamma common term{d} search engine", .{i});
        defer a.free(body);
        const tag = try std.fmt.allocPrint(a, "grp{d}", .{i % 5});
        defer a.free(tag);
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = body },
            .{ .field_id = 1, .value = tag },
        } });
    }
    try writer.commit();

    // Segment 2: compact single-block postings + delete some docs from Segment 1.
    for (150..180) |i| {
        const body = try std.fmt.allocPrint(a, "alpha delta compact term{d} wimble", .{i});
        defer a.free(body);
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = body },
            .{ .field_id = 1, .value = "grp0" },
        } });
    }
    try writer.commit();
    _ = try writer.deleteTerm("body", "term10");
    _ = try writer.deleteTerm("body", "term160");
    try writer.commit();

    // Verify open with `paged_blocks = true`: zero segment files use `mmap`!
    {
        var reader = try writer.reader();
        defer reader.deinit();
        try std.testing.expectEqual(@as(usize, 2), reader.segments.len);
        for (reader.segments) |*seg| {
            try std.testing.expect(!seg.term_reader.isMapped());
            try std.testing.expect(!seg.idx_reader.isMapped());
            try std.testing.expect(!seg.pos_reader.isMapped());
            try std.testing.expect(!seg.offsets_reader_file.?.isMapped());
            try std.testing.expect(seg.store_map.map == null);
            try std.testing.expect(seg.term_stats_map.map == null);
            try std.testing.expect(seg.presence_map.map == null);
        }

        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        // Term, phrase (multi-block + compact), prefix, fuzzy, and highlight queries!
        try std.testing.expectEqual(@as(u64, 178), try reader.count(scratch.allocator(), .{ .root = .{ .term = .{ .field = 0, .term = "alpha" } } }));
        try std.testing.expectEqual(@as(u64, 149), try reader.count(scratch.allocator(), .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta", "gamma" } } } }));
        try std.testing.expectEqual(@as(u64, 29), try reader.count(scratch.allocator(), .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "delta" } } } }));
        try std.testing.expectEqual(@as(u64, 149), try reader.count(scratch.allocator(), .{ .root = .{ .multi_term = .{ .field = 0, .kind = .prefix, .text = "gam" } } }));
        try std.testing.expectEqual(@as(u64, 29), try reader.count(scratch.allocator(), .{ .root = .{ .multi_term = .{ .field = 0, .kind = .fuzzy, .text = "wimbl", .max_edits = 1 } } }));

        var res = try reader.searchOwned(a, .{ .root = .{ .term = .{ .field = 0, .term = "term155" } } }, &.{}, 5, null, .{});
        defer res.deinit();
        try std.testing.expectEqual(@as(usize, 1), res.page.hits.len);
        var hl = try reader.highlight(a, .{ .root = .{ .term = .{ .field = 0, .term = "term155" } } }, .{ .segment_ord = res.page.hits[0].segment_ord, .doc_id = res.page.hits[0].doc_id }, 0, .{});
        defer hl.deinit();
        try std.testing.expect(hl.matched);
        try std.testing.expect(hl.passages.len >= 1);
    }

    // Merge segments under `paged_blocks = true` and verify full integrity check!
    try writer.optimize();
    {
        var reader = try writer.reader();
        defer reader.deinit();
        try std.testing.expectEqual(@as(usize, 1), reader.segments.len);
        const seg = &reader.segments[0];
        try std.testing.expect(!seg.term_reader.isMapped());
        try std.testing.expect(!seg.idx_reader.isMapped());
        try std.testing.expect(!seg.pos_reader.isMapped());
        try std.testing.expect(!seg.offsets_reader_file.?.isMapped());
        try std.testing.expect(seg.pos_reader.len() > 0);
        try check(a, &writer.dir, &writer.mn.segments.items[0], &schema);

        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try std.testing.expectEqual(@as(u64, 178), try reader.count(scratch.allocator(), .{ .root = .{ .term = .{ .field = 0, .term = "alpha" } } }));
        try std.testing.expectEqual(@as(u64, 149), try reader.count(scratch.allocator(), .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta", "gamma" } } } }));
        try std.testing.expectEqual(@as(u64, 29), try reader.count(scratch.allocator(), .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "delta" } } } }));
    }
}

test "ZS-493 paged_blocks serves all column formats, spatial trees, filter indexes, COW exports, sorts, and aggregations with zero mmap" {
    const core = @import("../../root.zig");
    const Budget = @import("../../runtime/memory.zig").Budget;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var export_fixture = try TestIndex.init();
    defer export_fixture.deinit();

    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .binary, .indexed = false, .stored = true }); // 0: .bincol
    _ = try schema.addField(.{ .name = "tag", .type = .string, .indexed = false, .stored = true, .fast = true }); // 1: .strcol
    _ = try schema.addField(.{ .name = "price", .type = .u64, .stored = true, .filter_index = true }); // 2: .column + fi.2
    _ = try schema.addField(.{ .name = "scores", .type = .i64, .stored = true, .multi_valued = true, .filter_index = true }); // 3: .numlist + fi.3
    _ = try schema.addField(.{ .name = "ip", .type = .ip, .stored = true }); // 4: .bincol + spatial tree
    _ = try schema.addField(.{ .name = "loc", .type = .geo_point, .stored = true }); // 5: .bincol + spatial tree
    _ = try schema.addField(.{ .name = "region", .type = .geo_shape, .stored = true }); // 6: .bincol + spatial tree
    _ = try schema.addField(.{ .name = "meta", .type = .json, .indexed = false, .stored = true, .json_options = .{ .indexed_paths = &.{ &.{"tier"}, &.{"items", "price"} } } }); // 7: .bincol + fi.7
    _ = try schema.addField(.{ .name = "slug", .type = .string, .indexed = false, .stored = true, .fast = true }); // 8: unique .strcol

    var writer = try writer_mod.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    writer.dir.paged_blocks = true;

    for (0..140) |i| {
        const key_val = try std.fmt.allocPrint(a, "entity-{d:0>5}", .{i});
        defer a.free(key_val);
        const tag_val = try std.fmt.allocPrint(a, "cat-{d}", .{i % 7});
        defer a.free(tag_val);
        const price_val = try std.fmt.allocPrint(a, "{d}", .{100 + i * 10});
        defer a.free(price_val);
        const score_a = try std.fmt.allocPrint(a, "{d}", .{@as(i64, @intCast(i)) - 50});
        defer a.free(score_a);
        const score_b = try std.fmt.allocPrint(a, "{d}", .{@as(i64, @intCast(i)) + 50});
        defer a.free(score_b);
        const ip_val = try std.fmt.allocPrint(a, "10.0.0.{d}", .{(i % 250) + 1});
        defer a.free(ip_val);
        const loc_val = try std.fmt.allocPrint(a, "[37.{d:0>4},127.{d:0>4}]", .{ i * 10, i * 10 });
        defer a.free(loc_val);
        const shape_val = "{\"type\":\"Polygon\",\"coordinates\":[[[126.0,36.0],[128.0,36.0],[128.0,38.0],[126.0,38.0],[126.0,36.0]]]}";
        const json_val = try std.fmt.allocPrint(a, "{{\"tier\":\"t{d}\",\"items\":[{{\"color\":\"red\",\"price\":{d}}},{{\"color\":\"blue\",\"price\":999}}]}}", .{ i % 4, i * 5 });
        defer a.free(json_val);
        const slug_val = try std.fmt.allocPrint(a, "slug-{d:0>5}", .{i});
        defer a.free(slug_val);

        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = key_val },
            .{ .field_id = 1, .value = tag_val },
            .{ .field_id = 2, .value = price_val },
            .{ .field_id = 3, .value = score_a },
            .{ .field_id = 3, .value = score_b },
            .{ .field_id = 4, .value = ip_val },
            .{ .field_id = 5, .value = loc_val },
            .{ .field_id = 6, .value = shape_val },
            .{ .field_id = 7, .value = json_val },
            .{ .field_id = 8, .value = slug_val },
        } });
        if (i == 79) try writer.commit();
    }
    try writer.commit();

    var reader = try writer.reader();
    defer reader.deinit();
    for (reader.segments) |*seg| {
        try std.testing.expect(!seg.term_reader.isMapped());
        try std.testing.expect(!seg.idx_reader.isMapped());
        try std.testing.expect(!seg.pos_reader.isMapped());
        try std.testing.expect(!seg.binary_file.?.isMapped());
        try std.testing.expect(!seg.strings_file.?.isMapped());
        try std.testing.expect(!seg.numeric_file.?.isMapped());
        try std.testing.expect(!seg.column_owner.?.isMapped());
        try std.testing.expect(seg.store_map.map == null);
        try std.testing.expect(seg.term_stats_map.map == null);
        try std.testing.expect(seg.presence_map.map == null);
        for (seg.payload.fields) |*pf| try std.testing.expect(!pf.isMapped());
    }

    // Native key tie-order preparation (`prepareNativeKeys` over paged `.bincol` and `.strcol`)
    const TieOrder = @import("../../query/frame/tie.zig").PreparedTieOrder;
    const bin_tie = try TieOrder.prepareNativeKeys(a, &reader, 0, "ns/");
    defer bin_tie.release();
    try std.testing.expectError(error.InvalidTieOrder, TieOrder.prepareNativeKeys(a, &reader, 1, "ns/"));
    const str_tie = try TieOrder.prepareNativeKeys(a, &reader, 8, "ns/");
    defer str_tie.release();

    // Test COW column overlays + `ValueExportPlan` under exact `export_heap_bound` Budget with `paged_blocks = true`!
    const base = try reader.captureBase();
    defer base.release();
    const empty_vals = try core.ValueImage.empty(a, base);
    defer empty_vals.release();
    const row_tag = try core.PreparedRow.prepare(a, base.schemaBinding(), 1, &.{.{ .field = 1, .value = .{ .string = "cat-updated" } }});
    defer row_tag.release();
    const row_price = try core.PreparedRow.prepare(a, base.schemaBinding(), 2, &.{.{ .field = 2, .value = .{ .u64 = 999_999 } }});
    defer row_price.release();
    const row_loc = try core.PreparedRow.prepare(a, base.schemaBinding(), 5, &.{.{ .field = 5, .value = .{ .geo_point = .{ .lat = 35.1, .lon = 129.0 } } }});
    defer row_loc.release();
    const row_json = try core.PreparedRow.prepare(a, base.schemaBinding(), 7, &.{.{ .field = 7, .value = .{ .json = "{\"tier\":\"vip\",\"items\":[{\"color\":\"red\",\"price\":7777}]}" } }});
    defer row_json.release();
    const updated_vals = try empty_vals.withRows(a, &.{
        .{ .address = .{ .segment = 0, .doc = 0 }, .field = 1, .row = row_tag },
        .{ .address = .{ .segment = 0, .doc = 0 }, .field = 2, .row = row_price },
        .{ .address = .{ .segment = 0, .doc = 0 }, .field = 5, .row = row_loc },
        .{ .address = .{ .segment = 0, .doc = 0 }, .field = 7, .row = row_json },
    });
    defer updated_vals.release();
    const base_live = try core.LiveImage.baseLiveness(a, base);
    defer base_live.release();
    const deleted_live = try base_live.withLiveness(a, &.{.{ .address = .{ .segment = 0, .doc = 5 }, .live = false }});
    defer deleted_live.release();
    const snap = try core.Snapshot.derive(a, base, updated_vals, deleted_live);
    defer snap.release();

    const layout0 = base.layouts()[0].id;
    const plan = try core.ValueExportPlan.create(a, snap, &.{
        .{ .layout = layout0, .field = 1 },
        .{ .layout = layout0, .field = 2 },
        .{ .layout = layout0, .field = 5 },
        .{ .layout = layout0, .field = 7 },
    });
    defer plan.destroy();

    var export_heap = Budget{ .backing = a, .max_bytes = plan.usage().export_heap_bound, .refund = true };
    var target_dir = try directory.Directory.create(export_heap.allocator(), io, export_fixture.path());
    defer target_dir.close();
    target_dir.paged_blocks = true;
    const exp_res = try core.exportValues(export_heap.allocator(), plan, .{ .directory = &target_dir });
    defer exp_res.destroy();
    try std.testing.expect(export_heap.peak_bytes <= plan.usage().export_heap_bound);

    {
        const existing_req = export_heap.requested;
        export_heap.max_bytes = existing_req + plan.usage().reopen_heap_bound;
        export_heap.peak_bytes = existing_req;
        const reopened = try core.openExportedBase(export_heap.allocator(), .{ .directory = &target_dir }, exp_res.descriptor(), &.{});
        defer reopened.release();
        try std.testing.expect(export_heap.peak_bytes <= existing_req + plan.usage().reopen_heap_bound);

        var exported_reader = try reopened.reader();
        defer exported_reader.deinit();
        for (exported_reader.segments) |*seg| {
            try std.testing.expect(!seg.binary_file.?.isMapped());
            try std.testing.expect(!seg.strings_file.?.isMapped());
            try std.testing.expect(!seg.numeric_file.?.isMapped());
            try std.testing.expect(!seg.column_owner.?.isMapped());
            for (seg.columns.fields) |*cf| try std.testing.expect(!cf.isMapped());
            for (seg.payload.fields) |*pf| try std.testing.expect(!pf.isMapped());
            try checkStructure(a, &exported_reader.schema, seg);
        }

        var qarena = std.heap.ArenaAllocator.init(a);
        defer qarena.deinit();
        const qa = qarena.allocator();
        // Verify numeric range, multi-valued numeric range, IP CIDR, geo_box, geo_shape, JSON path, JSON nested, sorts, and aggregations!
        const shape_mod = @import("../../spatial/shape.zig");
        try std.testing.expectEqual(@as(u64, 1), try exported_reader.count(qa, .{ .root = .{ .range = .{ .field = 2, .min = 999_999, .max = 999_999 } } }));
        try std.testing.expectEqual(@as(u64, 139), try exported_reader.count(qa, .{ .root = .{ .range = .{ .field = 3, .min = typed_values.parseNumeric(.i64, "-1000") catch unreachable, .max = typed_values.parseNumeric(.i64, "1000") catch unreachable } } }));
        try std.testing.expectEqual(@as(u64, 139), try exported_reader.count(qa, .{ .root = .{ .ip_range = try typed_values.cidr(4, "10.0.0.0/24") } }));
        try std.testing.expectEqual(@as(u64, 1), try exported_reader.count(qa, .{ .root = .{ .geo_box = .{ .field = 5, .min_lat = 34.5, .max_lat = 35.5, .min_lon = 128.5, .max_lon = 129.5 } } }));
        const qshape_bytes = try shape_mod.encodeText(a, "{\"type\":\"Point\",\"coordinates\":[127.0,37.0]}");
        defer a.free(qshape_bytes);
        try std.testing.expectEqual(@as(u64, 139), try exported_reader.count(qa, .{ .root = .{ .geo_shape = .{ .field = 6, .relation = .intersects, .input = .{ .encoded = qshape_bytes } } } }));
        try std.testing.expectEqual(@as(u64, 1), try exported_reader.count(qa, .{ .root = .{ .json_path = .{ .field = 7, .path = &.{"tier"}, .predicate = .{ .equal = .{ .string = "vip" } } } } }));

        // String + numeric sorts + search_after + sort_plan
        const sorts = [_]core.search.SortSpec{ .{ .field = 1, .kind = .string }, .{ .field = 2, .kind = .numeric, .desc = true } };
        var splan = try exported_reader.prepareSort(a, &sorts, .{});
        defer splan.deinit();
        var p1 = try exported_reader.searchOwned(a, .{ .root = .match_all }, &sorts, 5, null, .{ .sort_plan = &splan });
        defer p1.deinit();
        try std.testing.expectEqual(@as(usize, 5), p1.page.hits.len);
        var p2 = try exported_reader.searchOwned(a, .{ .root = .match_all }, &sorts, 5, p1.page.next, .{ .sort_plan = &splan });
        defer p2.deinit();
        try std.testing.expectEqual(@as(usize, 5), p2.page.hits.len);

        // Terms, composite, nested -> top_hits aggregations
        var terms_agg = try exported_reader.aggregateTerms(a, .{ .root = .match_all }, 1, .{ .limit = 10 });
        defer terms_agg.deinit();
        try std.testing.expectEqual(@as(u64, 139), terms_agg.matched_docs);

        var tree_agg = try exported_reader.aggregateTree(a, .{ .root = .match_all }, &.{
            .{ .name = "by_tag", .field = 1, .kind = .{ .terms = .{ .limit = 10 } } },
            .{ .name = "comp", .kind = .{ .composite = .{ .size = 10, .sources = &.{ .{ .field = 1 }, .{ .field = 2 } } } } },
            .{ .name = "items_nested", .field = 7, .kind = .{ .nested = .{ .path = &.{"items"} } }, .children = &.{
                .{ .name = "top", .kind = .{ .top_hits = .{ .size = 2, .sorts = &.{.{ .field = 2, .kind = .numeric, .desc = true }}, .projections = &.{.{ .field = 7, .json = .{ .path = &.{"items", "color"}, .type = .string } }} } } },
            } },
        }, .{});
        defer tree_agg.deinit();
        try std.testing.expectEqual(@as(usize, 8), tree_agg.aggregations[0].buckets.len);
        try std.testing.expect(tree_agg.aggregations[1].buckets.len > 0);
        try std.testing.expectEqual(@as(usize, 2), tree_agg.aggregations[2].buckets[0].children[0].top_hits.?.len);
    }

    // Optimize merge on the multi-segment index under `paged_blocks = true`
    try writer.optimize();
    try writer.commit();
    {
        var merged = try writer.reader();
        defer merged.deinit();
        try std.testing.expectEqual(@as(usize, 1), merged.segments.len);
        const seg = &merged.segments[0];
        try std.testing.expect(!seg.binary_file.?.isMapped());
        try std.testing.expect(!seg.strings_file.?.isMapped());
        try std.testing.expect(!seg.numeric_file.?.isMapped());
        try std.testing.expect(!seg.column_owner.?.isMapped());
        for (seg.payload.fields) |*pf| try std.testing.expect(!pf.isMapped());
        try checkStructure(a, &merged.schema, seg);
    }
}

test "ZS-504 paged_blocks serves all vector formats, quantizations, sparse WAND, multi_dense, merge, and integrity with hard zero-mmap admission, plus plaintext on_disk mode" {
    const core = @import("../../root.zig");
    const a = std.testing.allocator;
    const io = std.testing.io;

    const ZeroMapGuard = struct {
        map_attempts: std.atomic.Value(usize) = .init(0),
        fn acquire(ctx: *anyopaque, kind: directory.Admission.Kind, bytes: u64) anyerror!void {
            _ = bytes;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (kind == .mapping) {
                _ = self.map_attempts.fetchAdd(1, .monotonic);
                return error.OutOfMemory;
            }
        }
        fn releaseMapping(_: *anyopaque, _: u64) void {}
        fn admission(self: *@This()) directory.Admission {
            return .{ .context = self, .acquire = acquire, .release_mapping = releaseMapping };
        }
    };

    // Part 1: `Directory.paged_blocks = true` with hard 0-byte mapping admission across every vector path!
    {
        var fixture = try TestIndex.init();
        defer fixture.deinit();
        var schema = schema_mod.Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "title", .type = .text, .indexed = true, .stored = true }); // 0
        _ = try schema.addField(.{ .name = "tier", .type = .u64, .stored = true, .filter_index = true }); // 1 (engages binary HNSW payload_links!)
        _ = try schema.addField(.{ .name = "v_none", .type = .vector, .dimensions = 8, .metric = .cosine, .stored = true, .vector_index = .{ .algorithm = .hnsw, .hnsw = .{ .m = 8, .ef_construction = 32 } } }); // 2
        _ = try schema.addField(.{ .name = "v_sq8", .type = .vector, .dimensions = 8, .metric = .dot, .stored = true, .vector_index = .{ .algorithm = .hnsw, .quantization = .scalar8, .hnsw = .{ .m = 8, .ef_construction = 32 } } }); // 3
        _ = try schema.addField(.{ .name = "v_bin", .type = .vector, .dimensions = 16, .metric = .cosine, .stored = true, .vector_index = .{ .algorithm = .hnsw, .quantization = .binary, .hnsw = .{ .m = 8, .ef_construction = 32 } } }); // 4
        _ = try schema.addField(.{ .name = "v_pq8", .type = .vector, .dimensions = 8, .metric = .l2, .vector_datatype = .float16, .stored = true, .vector_index = .{ .algorithm = .hnsw, .quantization = .product8, .hnsw = .{ .m = 8, .ef_construction = 32 } } }); // 5
        _ = try schema.addField(.{ .name = "v_rot4", .type = .vector, .dimensions = 8, .metric = .dot, .vector_datatype = .uint8, .stored = true, .vector_index = .{ .algorithm = .hnsw, .quantization = .rotated4, .hnsw = .{ .m = 8, .ef_construction = 32 } } }); // 6
        _ = try schema.addField(.{ .name = "v_sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot, .sparse_modifier = .idf, .stored = true }); // 7
        _ = try schema.addField(.{ .name = "v_multi", .type = .vector, .vector_kind = .multi_dense, .dimensions = 4, .metric = .cosine, .stored = true, .vector_index = .{ .algorithm = .hnsw, .quantization = .scalar8, .hnsw = .{ .m = 8, .ef_construction = 32 } } }); // 8
        _ = try schema.addField(.{ .name = "v_muvera", .type = .vector, .vector_kind = .multi_dense, .dimensions = 4, .metric = .cosine, .stored = true, .vector_index = .{ .algorithm = .muvera, .quantization = .scalar8, .hnsw = .{ .m = 8, .ef_construction = 32 }, .muvera = .{ .num_repetitions = 6, .simhash_projections = 3, .projection_dimensions = 4 } } }); // 9

        var zero_guard = ZeroMapGuard{};
        var writer = try writer_mod.IndexWriter.create(a, io, fixture.path(), &schema);
        defer writer.deinit();
        writer.dir.paged_blocks = true;
        writer.dir.resources = zero_guard.admission();

        // 300 docs across 2 segments (> 256 docs in segment 1 so sparse WAND blocks & upper HNSW layers exist).
        for (0..300) |i| {
            const fi: f32 = @floatFromInt(i + 1);
            const title = try std.fmt.allocPrint(a, "doc{d} vector engine", .{i});
            defer a.free(title);
            const tier = try std.fmt.allocPrint(a, "{d}", .{i % 6});
            defer a.free(tier);
            var v8: [8]f32 = undefined;
            for (0..8) |d| v8[d] = @sin(fi * 0.13 + @as(f32, @floatFromInt(d)) * 0.7) + 1.5;
            var v16: [16]f32 = undefined;
            for (0..16) |d| v16[d] = if (((i + d) % 3) == 0) 1.25 + @as(f32, @floatFromInt(d)) * 0.1 else -0.75 - @as(f32, @floatFromInt(d)) * 0.05;
            var vu8: [8]f32 = undefined;
            for (0..8) |d| vu8[d] = @floatFromInt(((i * 7 + d * 13) % 200) + 1);
            const mvals = [_]f32{
                @cos(fi * 0.1) + 2.0, @sin(fi * 0.1) + 2.0, 0.5, 1.0,
                0.25, @cos(fi * 0.2) + 1.5, @sin(fi * 0.2) + 1.5, 0.75,
            };
            const sp_idx = [_]u32{ 1, @intCast(2 + (i % 11)), 100 };
            const sp_val = [_]f32{ 0.5 + @as(f32, @floatFromInt(i % 9)), 2.25, if (i == 277) 50.0 else 0.1 };

            try writer.addEncodedDocument(.{
                .fields = &.{
                    .{ .field_id = 0, .value = title },
                    .{ .field_id = 1, .value = tier },
                },
                .vectors = &.{
                    .{ .field_id = 2, .values = &v8 },
                    .{ .field_id = 3, .values = &v8 },
                    .{ .field_id = 4, .values = &v16 },
                    .{ .field_id = 5, .values = &v8 },
                    .{ .field_id = 6, .values = &vu8 },
                },
                .sparse_vectors = &.{.{ .field_id = 7, .indices = &sp_idx, .values = &sp_val }},
                .multi_vectors = &.{
                    .{ .field_id = 8, .values = &mvals, .rows = 2 },
                    .{ .field_id = 9, .values = &mvals, .rows = 2 },
                },
            });
            if (i == 265) try writer.commit();
        }
        _ = try writer.deleteTerm("title", "doc5");
        _ = try writer.deleteTerm("title", "doc270");
        try writer.commit();
        try std.testing.expectEqual(@as(usize, 0), zero_guard.map_attempts.load(.monotonic));

        const verifyPagedReader = struct {
            fn run(alloc: Allocator, rdr: *reader_mod.IndexReader) !void {
                for (rdr.segments) |*seg| {
                    try std.testing.expect(!seg.vector_file.?.isMapped());
                    try std.testing.expect(!seg.vector_extra_file.?.isMapped());
                    try std.testing.expect(!seg.vector_backend.isMapped());
                    try checkStructure(alloc, &rdr.schema, seg);
                }
                var arena_state = std.heap.ArenaAllocator.init(alloc);
                defer arena_state.deinit();
                const qa = arena_state.allocator();

                const q8 = [_]f32{ 1.8, 2.1, 1.2, 0.9, 2.3, 1.7, 1.1, 2.0 };
                const q16 = [_]f32{ 1.3, -0.8, -0.9, 1.5, -0.9, -1.0, 1.9, -1.1, -1.2, 2.2, -1.2, -1.3, 2.5, -1.4, -1.5, 2.8 };
                const qu8 = [_]f32{ 10, 40, 80, 120, 160, 30, 70, 110 };

                for ([_]u16{ 2, 3, 5 }) |fid| {
                    const res = try rdr.vectorSearch(qa, fid, .{ .dense = &q8 }, 5, null, .{ .mode = .ann, .ef_search = 48 });
                    try std.testing.expectEqual(@as(usize, 5), res.hits.len);
                    try std.testing.expect(res.stats.ann_segments > 0);
                }
                // Binary HNSW with payload filter overlay (`tier` range [2..2])!
                const tier_filter: core.search.Query = .{ .root = .{ .range = .{ .field = 1, .min = 2, .max = 2 } } };
                const bin_res = try rdr.vectorSearch(qa, 4, .{ .dense = &q16 }, 5, tier_filter, .{ .mode = .ann, .ef_search = 48 });
                try std.testing.expectEqual(@as(usize, 5), bin_res.hits.len);
                try std.testing.expect(bin_res.stats.ann_segments > 0);

                const rot_res = try rdr.vectorSearch(qa, 6, .{ .dense = &qu8 }, 5, null, .{ .mode = .ann, .ef_search = 48 });
                try std.testing.expectEqual(@as(usize, 5), rot_res.hits.len);

                // Sparse WAND + IDF over paged `.vextra` (`doc277` has weight 50.0 on dim 100)!
                const sp_exact = try rdr.vectorSearch(qa, 7, .{ .sparse = .{ .indices = &.{ 1, 100 }, .values = &.{ 1.0, 2.0 } } }, 5, null, .{ .mode = .exact });
                try std.testing.expectEqual(@as(usize, 5), sp_exact.hits.len);

                // Multi-dense ANN + exact parity over paged `.vextra`!
                const qm = [_]f32{ 2.5, 2.2, 0.5, 1.0, 0.25, 1.8, 2.1, 0.75 };
                const mv_ann = try rdr.vectorSearch(qa, 8, .{ .multi_dense = .{ .values = &qm, .rows = 2 } }, 5, null, .{ .mode = .ann, .ef_search = 64 });
                const mv_exact = try rdr.vectorSearch(qa, 8, .{ .multi_dense = .{ .values = &qm, .rows = 2 } }, 5, null, .{ .mode = .exact });
                try std.testing.expectEqual(@as(usize, 5), mv_ann.hits.len);
                try std.testing.expectEqual(mv_exact.hits[0].doc_id, mv_ann.hits[0].doc_id);
                try std.testing.expectApproxEqAbs(mv_exact.hits[0].score, mv_ann.hits[0].score, 1e-5);

                const muvera_ann = try rdr.vectorSearch(qa, 9, .{ .multi_dense = .{ .values = &qm, .rows = 2 } }, 5, null, .{ .mode = .ann, .ef_search = 64 });
                const muvera_exact = try rdr.vectorSearch(qa, 9, .{ .multi_dense = .{ .values = &qm, .rows = 2 } }, 5, null, .{ .mode = .exact });
                try std.testing.expectEqual(@as(usize, 5), muvera_ann.hits.len);
                try std.testing.expect(muvera_ann.stats.ann_segments > 0);
                try std.testing.expectEqual(muvera_exact.hits[0].doc_id, muvera_ann.hits[0].doc_id);
                try std.testing.expectApproxEqAbs(muvera_exact.hits[0].score, muvera_ann.hits[0].score, 1e-5);

                // Stored/original value retrieval over paged `.vector` & `.vextra`
                var v_owned = try rdr.vectorValuesOwned(alloc, .{ .segment_ord = 0, .doc_id = 0 }, 2);
                defer v_owned.deinit();
                try std.testing.expectEqual(@as(usize, 8), v_owned.value.?.dense.len);
                var m_owned = try rdr.vectorValuesOwned(alloc, .{ .segment_ord = 0, .doc_id = 0 }, 8);
                defer m_owned.deinit();
                try std.testing.expectEqual(@as(u32, 2), m_owned.value.?.multi_dense.rows);
            }
        }.run;

        {
            var reader = try writer.reader();
            defer reader.deinit();
            try std.testing.expectEqual(@as(usize, 2), reader.segments.len);
            try verifyPagedReader(a, &reader);
        }

        // Full segment merge (`optimize()`) under `paged_blocks = true` AND 0-byte mapping admission!
        try writer.optimize();
        try std.testing.expectEqual(@as(usize, 0), zero_guard.map_attempts.load(.monotonic));
        {
            var merged = try writer.reader();
            defer merged.deinit();
            try std.testing.expectEqual(@as(usize, 1), merged.segments.len);
            try verifyPagedReader(a, &merged);
            try check(a, &writer.dir, &writer.mn.segments.items[0], &schema);
        }
    }

    // Part 2: Plaintext `vector_index.on_disk = true` (`paged_blocks == false`):
    // `.vector` originals use 0 `mmap` bytes (`!vector_file.isMapped()`), while `.hnsw` and `.vextra` quantized codes stay mapped!
    {
        var fixture = try TestIndex.init();
        defer fixture.deinit();
        var schema = schema_mod.Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{
            .name = "emb",
            .type = .vector,
            .dimensions = 8,
            .metric = .cosine,
            .vector_index = .{ .algorithm = .hnsw, .quantization = .scalar8, .on_disk = true, .hnsw = .{ .m = 8, .ef_construction = 32 } },
        });
        var writer = try writer_mod.IndexWriter.create(a, io, fixture.path(), &schema);
        defer writer.deinit();
        for (0..40) |i| {
            const fi: f32 = @floatFromInt(i + 1);
            const v = [_]f32{ fi, 1.0, 0.5, 0.25, 2.0, fi * 0.5, 0.75, 1.25 };
            try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &v }} });
        }
        try writer.commit();

        var reader = try reader_mod.IndexReader.open(a, io, fixture.path());
        defer reader.deinit();
        const seg = &reader.segments[0];
        try std.testing.expect(!seg.vector_file.?.isMapped());
        try std.testing.expect(seg.vector_extra_file.?.isMapped());
        try std.testing.expect(seg.vector_backend.isMapped());

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const q = [_]f32{ 40.0, 1.0, 0.5, 0.25, 2.0, 20.0, 0.75, 1.25 };
        const ann = try reader.vectorSearch(arena.allocator(), 0, .{ .dense = &q }, 5, null, .{ .mode = .ann, .ef_search = 32 });
        const exact = try reader.vectorSearch(arena.allocator(), 0, .{ .dense = &q }, 5, null, .{ .mode = .exact });
        try std.testing.expectEqualSlices(core.search.Hit, exact.hits, ann.hits);
        try checkIndex(a, io, fixture.path());
    }
}
