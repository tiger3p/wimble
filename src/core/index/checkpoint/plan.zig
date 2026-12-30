//! Immutable export input and exact column encoder sizes. No files are written.
const std = @import("std");
const Snapshot = @import("../read/query_snapshot.zig").Snapshot;
const native = @import("../read/native_base.zig");
const columns = @import("columns.zig");
const integrity = @import("../catalog/integrity.zig");
const A = std.mem.Allocator;
const payload = @import("../read/payload_index.zig");
const deletion = @import("../../storage/deletions.zig");
const delta = @import("../../values/delta.zig");
const metadata = @import("../catalog/segment.zig");
const manifest = @import("../catalog/manifest.zig");
const Budget = @import("../../runtime/memory.zig").Budget;
pub const DirtyField = struct { layout: native.LayoutId, field: u16 };
pub const Field = struct { segment: u32, field: u16, ids: []const u32, encoded_bytes: u64, encoder_heap_bound: usize, payload_heap_bound: usize, reference: delta.Ref = undefined, stamp: u64 = 0 };
pub const Usage = struct {
    retained_bytes: usize,
    column_bytes: u64,
    native_bytes: u64,
    native_files: usize,
    column_encoder_heap_bound: usize,
    reader_open_additional_heap_bound: usize = 0,
    output_bytes_bound: u64 = 0,
    simultaneous_mapping_bytes_bound: u64 = 0,
    payload_heap_bound: usize = 0,
    export_heap_bound: usize = 0,
    reopen_heap_bound: usize = 0,
};

fn replaceRef(a: A, meta: *metadata.SegmentMeta, replacement: delta.Ref) !void {
    var found = false;
    for (meta.column_views) |ref| if (ref.field == replacement.field) {
        found = true;
    };
    const refs = try a.alloc(delta.Ref, meta.column_views.len + @intFromBool(!found));
    @memcpy(refs[0..meta.column_views.len], meta.column_views);
    if (found) {
        for (refs) |*ref| if (ref.field == replacement.field) {
            ref.* = replacement;
        };
    } else refs[refs.len - 1] = replacement;
    std.mem.sort(delta.Ref, refs, {}, struct {
        fn less(_: void, left: delta.Ref, right: delta.Ref) bool {
            return left.field < right.field;
        }
    }.less);
    a.free(meta.column_views);
    meta.column_views = refs;
    for (meta.updated_fields) |field| if (field == replacement.field) return;
    const updated = try a.alloc(u16, meta.updated_fields.len + 1);
    @memcpy(updated[0..meta.updated_fields.len], meta.updated_fields);
    updated[updated.len - 1] = replacement.field;
    std.mem.sort(u16, updated, {}, std.sort.asc(u16));
    a.free(meta.updated_fields);
    meta.updated_fields = updated;
}

pub const ExportPlan = opaque {
    const Data = struct { allocator: A, heap: Budget, storage: std.heap.ArenaAllocator, snapshot: *Snapshot, fields: []const Field, usage: Usage, metadata: []const metadata.SegmentMeta = &.{} };
    fn data(self: *const ExportPlan) *Data {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn snapshot(self: *const ExportPlan) *const Snapshot {
        return self.data().snapshot;
    }
    pub fn fields(self: *const ExportPlan) []const Field {
        return self.data().fields;
    }
    pub fn usage(self: *const ExportPlan) Usage {
        return self.data().usage;
    }
    pub fn outputView(self: *const ExportPlan) manifest.View {
        return .{ .schema = &self.snapshot().reader().schema, .segments = self.data().metadata };
    }
    pub fn destroy(self: *ExportPlan) void {
        const d = self.data();
        const a = d.allocator;
        d.snapshot.release();
        d.storage.deinit();
        a.destroy(d);
    }
    pub fn create(a: A, input: *const Snapshot, dirty: []const DirtyField) !*ExportPlan {
        const d = try a.create(Data);
        errdefer a.destroy(d);
        d.* = .{ .allocator = a, .heap = .{ .backing = a, .max_bytes = std.math.maxInt(usize), .refund = true }, .storage = undefined, .snapshot = try input.retain(), .fields = undefined, .usage = .{ .retained_bytes = 0, .column_bytes = 0, .native_bytes = 0, .native_files = 0, .column_encoder_heap_bound = 0 } };
        d.storage = .init(d.heap.allocator());
        errdefer {
            d.snapshot.release();
            d.storage.deinit();
        }
        const arena = d.storage.allocator();
        const reader = input.reader();
        const layouts = reader.native_base.layouts();
        var ordinals: std.AutoHashMapUnmanaged(native.LayoutId, u32) = .empty;
        for (layouts, 0..) |layout, i| try ordinals.put(arena, layout.id, @intCast(i));
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        const work = try arena.alloc(Field, dirty.len);
        var used: usize = 0;
        for (dirty) |field| {
            const ordinal = ordinals.get(field.layout) orelse return error.InvalidLayout;
            if (field.field >= reader.schema.numFields() or !reader.schema.field(field.field).canUpdateColumn()) return error.InvalidColumnField;
            const key = (@as(u64, ordinal) << 16) | field.field;
            if ((try seen.getOrPut(arena, key)).found_existing) return error.DuplicateField;
            const segment = &reader.segments[ordinal];
            const ids = try columns.changedDocuments(arena, segment, field.field);
            if (ids.len == 0) continue;
            const measured = try columns.measure(a, segment, field.field, reader.schema.field(field.field), ids);
            const size = measured.bytes;
            const def = reader.schema.field(field.field);
            const payload_values = if (def.type.isNumeric() and !def.multi_valued) segment.meta.num_docs else size / @sizeOf(u64);
            const payload_cost = try payload.resourceBound(a, def, payload_values, size);
            work[used] = .{ .segment = ordinal, .field = field.field, .ids = ids, .encoded_bytes = size, .encoder_heap_bound = measured.heap_request_bound, .payload_heap_bound = payload_cost.heap_bytes_bound };
            d.usage.payload_heap_bound = @max(d.usage.payload_heap_bound, payload_cost.heap_bytes_bound);
            d.usage.column_encoder_heap_bound = @max(d.usage.column_encoder_heap_bound, measured.heap_request_bound);
            used += 1;
            d.usage.column_bytes = std.math.add(u64, d.usage.column_bytes, size) catch return error.ExportTooLarge;
        }
        d.fields = work[0..used];
        std.mem.sort(Field, work[0..used], {}, struct {
            fn less(_: void, left: Field, right: Field) bool {
                return left.segment < right.segment or (left.segment == right.segment and left.field < right.field);
            }
        }.less);
        const Segment = @import("../read/segment_reader.zig").SegmentReader;
        const open_counts = try arena.alloc(Segment.OpenCounts, reader.segments.len);
        const prepared_metadata = try arena.alloc(metadata.SegmentMeta, reader.segments.len);
        d.metadata = prepared_metadata;
        var next_field: usize = 0;
        var additions: u64 = d.usage.column_bytes;
        var output_ledgers: u64 = 0;
        var input_ledgers: u64 = 0;
        for (reader.segments, 0..) |segment, ordinal| {
            var prepared = try segment.meta.clone(arena);
            prepared.id = metadata.newSegmentId(reader.dir.io);
            for (0..reader.schema.numFields()) |fid| if (segment.columns.memoryFor(@intCast(fid)) != null) {
                if (!seen.contains((@as(u64, ordinal) << 16) | @as(u64, @intCast(fid)))) return error.IncompleteExport;
            };
            var json_refs: usize = 0;
            for (segment.meta.column_views) |ref| if (reader.schema.field(ref.field).type == .json) {
                json_refs += 1;
            };
            var refs = segment.meta.column_views.len;
            const extensions = try integrity.fileExtensions(arena, segment.meta, &reader.schema);
            var output_extensions: std.ArrayList([]const u8) = .empty;
            try output_extensions.appendSlice(arena, extensions);
            input_ledgers = try std.math.add(u64, input_ledgers, try integrity.ledgerMaxBytes(extensions));
            while (next_field < d.fields.len and d.fields[next_field].segment == ordinal) : (next_field += 1) {
                const field = &work[next_field];
                const def = reader.schema.field(field.field);
                refs += 1; // Overcounts replaced refs without another lookup.
                if (def.type == .json) json_refs += 1;
                var previous = delta.Ref{ .field = field.field };
                for (segment.meta.column_views) |ref| if (ref.field == field.field) {
                    previous = ref;
                };
                const stamp = try std.math.add(u64, @max(previous.base, previous.delta), 1);
                field.stamp = stamp;
                field.reference = .{ .field = field.field, .base = if (field.ids.len == segment.meta.num_docs) stamp else previous.base, .delta = if (field.ids.len == segment.meta.num_docs) 0 else stamp };
                try replaceRef(arena, &prepared, field.reference);
                var name: [64]u8 = undefined;
                try output_extensions.append(arena, try arena.dupe(u8, try previous.ext(&name, stamp)));
                if (payload.configured(def)) {
                    const count = if (def.type.isNumeric() and !def.multi_valued) segment.meta.num_docs else field.encoded_bytes / @sizeOf(u64);
                    additions = try std.math.add(u64, additions, try payload.outputBound(def, count, field.encoded_bytes, 1));
                    try output_extensions.append(arena, try arena.dupe(u8, try payload.overlayExt(&name, field.field, stamp)));
                }
            }
            if (next_field != 0 and d.fields[next_field - 1].segment == ordinal) prepared.column_view_stamp = try std.math.add(u64, prepared.column_view_stamp, 1);
            open_counts[ordinal] = .{ .docs = segment.meta.num_docs, .term_sections = segment.term_dict.sections.len, .column_refs = refs, .json_refs = json_refs, .deletion = segment.meta.del_gen != 0 or segment.del != null, .paged_blocks = reader.dir.paged_blocks or segment.sourceDirectory().paged_blocks };
            const deleted = if (segment.del) |mask| mask.deleted_count else 0;
            if (deleted != segment.meta.deleted) {
                additions = try std.math.add(u64, additions, deletion.imageBytes(segment.meta.num_docs));
                const generation = try std.math.add(u32, segment.meta.del_gen, 1);
                prepared.del_gen = generation;
                prepared.del_stamp = generation;
                prepared.deleted = deleted;
                try output_extensions.append(arena, try std.fmt.allocPrint(arena, "del.{d}", .{generation}));
            }
            prepared_metadata[ordinal] = prepared;
            output_ledgers = try std.math.add(u64, output_ledgers, try integrity.ledgerMaxBytes(output_extensions.items));
            for (extensions) |ext| {
                const source = segment.sourceDirectory();
                const file_size = try source.segmentFileSize(segment.meta.idSlice(), ext);
                d.usage.native_bytes = std.math.add(u64, d.usage.native_bytes, file_size) catch return error.ExportTooLarge;
                d.usage.native_files += 1;
            }
        }
        // Includes obsolete files as an upper bound; no extra row/file-content
        // scan. Mapping address extents are neither RSS nor reclaimable bytes.
        d.usage.output_bytes_bound = try std.math.add(u64, d.usage.native_bytes, try std.math.add(u64, additions, output_ledgers));
        d.usage.simultaneous_mapping_bytes_bound = try std.math.add(u64, d.usage.output_bytes_bound, try std.math.add(u64, d.usage.native_bytes, input_ledgers));
        d.usage.reader_open_additional_heap_bound = try @import("../read/reader.zig").IndexReader.openAdditionalHeapBound(&reader.schema, open_counts);
        const costs = try @import("cost.zig").measure(a, @ptrCast(d));
        d.usage.export_heap_bound = costs.export_heap_bound;
        d.usage.reopen_heap_bound = costs.reopen_heap_bound;
        d.usage.retained_bytes = try std.math.add(usize, @sizeOf(Data), d.heap.requested);
        return @ptrCast(d);
    }
};
