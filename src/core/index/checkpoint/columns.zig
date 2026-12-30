//! One column encoding path for export planning and actual file output.
const std = @import("std");
const Segment = @import("../read/segment_reader.zig").SegmentReader;
const FieldDef = @import("../../model/schema.zig").FieldDef;
const codec = @import("../../values/delta.zig");
const values = @import("../../values/view.zig");
const binary = @import("../../values/binary.zig");
const spatial = @import("../../spatial/tree.zig");
const bytes = @import("../../storage/io.zig");

pub const Measurement = struct { bytes: u64, heap_request_bound: usize };
/// Compute exact output size and encoder heap bound without running a full
/// duplicate encode pass for ordinary numeric/string/binary/JSON columns.
/// Spatial columns still use a deterministic dry-run because bulk-loaded tree
/// splits depend on coordinate layout.
pub fn measure(a: std.mem.Allocator, segment: *const Segment, field: u16, definition: FieldDef, ids: []const u32) !Measurement {
    if (binary.spatialSpec(definition) == null) {
        const full = ids.len == segment.meta.num_docs;
        const kind = values.kind(definition);
        var total: u64 = 18; // delta.Writer header
        for (ids) |doc| {
            if (kind == .numeric) {
                const row = try segment.numericRow(field, doc);
                if (row.len() > std.math.maxInt(u32)) return error.CorruptFile;
                const row_bytes = std.math.add(u64, 4, std.math.mul(u64, row.len(), 8) catch return error.ExportTooLarge) catch return error.ExportTooLarge;
                total = std.math.add(u64, total, row_bytes) catch return error.ExportTooLarge;
            } else {
                const row = if (kind == .strings) try segment.stringRow(field, doc) else try segment.binaryRow(field, doc);
                if (row.len() > std.math.maxInt(u32)) return error.CorruptFile;
                var row_bytes: u64 = std.math.add(u64, 4, std.math.mul(u64, @as(u64, row.len()) + 1, 4) catch return error.ExportTooLarge) catch return error.ExportTooLarge;
                for (0..row.len()) |i| {
                    const vlen = try row.byteLen(i);
                    row_bytes = std.math.add(u64, row_bytes, vlen) catch return error.ExportTooLarge;
                    if (row_bytes > std.math.maxInt(u32)) return error.FieldTooLong;
                }
                total = std.math.add(u64, total, row_bytes) catch return error.ExportTooLarge;
            }
        }
        if (!full) {
            total = std.math.add(u64, total, std.math.mul(u64, ids.len, 4) catch return error.ExportTooLarge) catch return error.ExportTooLarge;
        }
        const offsets_len = std.math.add(usize, ids.len, 1) catch return error.ExportTooLarge;
        const offsets_bytes = std.math.mul(u64, offsets_len, @sizeOf(u64)) catch return error.ExportTooLarge;
        total = std.math.add(u64, total, offsets_bytes) catch return error.ExportTooLarge;
        total = std.math.add(u64, total, 20) catch return error.ExportTooLarge; // footer (row_end + table + crc32)
        const heap_bound = std.math.mul(usize, offsets_len, @sizeOf(u64)) catch return error.ExportTooLarge;
        return .{ .bytes = total, .heap_request_bound = heap_bound };
    }
    var trace = @import("../../storage/allocation_trace.zig").Trace{ .backing = a };
    var counter: Counter = .{};
    const size = emit(trace.allocator(), counter.sink(), segment, field, definition, ids) catch |err| return if (trace.overflowed) error.ExportTooLarge else err;
    return .{ .bytes = size, .heap_request_bound = trace.requested_bytes };
}

pub fn emit(a: std.mem.Allocator, sink: bytes.Sink, segment: *const Segment, field: u16, definition: FieldDef, ids: []const u32) !u64 {
    const full = ids.len == segment.meta.num_docs;
    const kind = values.kind(definition);
    const spec = binary.spatialSpec(definition);
    var writer = if (spec != null)
        try codec.Writer.initSpatial(a, sink, field, segment.meta.num_docs, if (full) null else ids)
    else
        try codec.Writer.init(a, sink, kind, field, segment.meta.num_docs, if (full) null else ids);
    defer writer.deinit();
    try writer.offsets.ensureTotalCapacityPrecise(a, ids.len + 1);
    var points: std.ArrayList(spatial.Point) = .empty;
    defer points.deinit(a);
    var owned_coords: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_coords.items) |buf| a.free(buf);
        owned_coords.deinit(a);
    }
    for (ids) |doc| {
        if (kind == .numeric) {
            try writer.numeric(try segment.numericRow(field, doc));
        } else {
            const row = if (kind == .strings) try segment.stringRow(field, doc) else try segment.binaryRow(field, doc);
            try writer.binary(row);
            if (spec) |s| {
                const width = @as(usize, s.dimensions) * s.bytes_per_axis;
                for (0..row.len()) |i| {
                    const coord_slice: []const u8 = switch (row) {
                        .empty => unreachable,
                        .slice => |v| try s.coordinates(v[i]),
                        .stored => |v| if (v.paged != null) blk_sp: {
                            var tmp: [128]u8 = undefined;
                            const c = try v.readCoordinates(i, s, &tmp);
                            const duped = try a.dupe(u8, c);
                            errdefer a.free(duped);
                            try owned_coords.append(a, duped);
                            break :blk_sp duped[0..width];
                        } else try s.coordinates(try v.at(a, i)),
                        .overlay => |v| if (v.paged != null) blk_ov: {
                            var tmp: [128]u8 = undefined;
                            const c = try v.readCoordinates(i, s, &tmp);
                            const duped = try a.dupe(u8, c);
                            errdefer a.free(duped);
                            try owned_coords.append(a, duped);
                            break :blk_ov duped[0..width];
                        } else try s.coordinates(try v.value(a, i)),
                        .strings => return error.CorruptFile,
                    };
                    try points.append(a, .{ .doc = doc, .value = coord_slice });
                }
            }
        }
    }
    if (spec) |s| try writer.finishSpatial(s, points.items) else try writer.finish();
    return writer.sink.pos;
}

pub const Counter = @import("../../storage/sink_budget.zig").Counting;

/// Merge sorted persisted delta IDs with RAM overrides. Current rows are read
/// later through the snapshot's common value source, including explicit clears.
pub fn changedDocuments(a: std.mem.Allocator, segment: *const Segment, field: u16) ![]u32 {
    const old = if (segment.columns.field(field)) |column| column.changes else null;
    var iterator = if (segment.columns.ram) |ram| ram.iterator(field) else null;
    var next = if (iterator) |*it| it.next() else null;
    var index: u32 = 0;
    var result: std.ArrayList(u32) = .empty;
    errdefer result.deinit(a);
    const capacity = @as(usize, if (old) |value| value.rows else 0) +
        @as(usize, if (segment.columns.ram) |ram| ram.count(field) else 0);
    try result.ensureTotalCapacityPrecise(a, @min(capacity, segment.meta.num_docs));
    while ((old != null and index < old.?.rows) or next != null) {
        const from_file: ?u32 = if (old != null and index < old.?.rows) try old.?.doc(index) else null;
        const doc = if (from_file == null) next.?.doc else if (next == null) from_file.? else @min(from_file.?, next.?.doc);
        result.appendAssumeCapacity(doc);
        if (from_file == doc) index += 1;
        if (next != null and next.?.doc == doc) next = iterator.?.next();
    }
    return result.toOwnedSlice(a);
}
