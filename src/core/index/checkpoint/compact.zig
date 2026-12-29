//! Fixed-snapshot compaction and the merge owner's actual address receipt.
const std = @import("std");
const A = std.mem.Allocator;
const Snapshot = @import("../read/query_snapshot.zig").Snapshot;
const native = @import("../read/native_base.zig");
const plan_mod = @import("plan.zig");
const exported = @import("export.zig");
const output = @import("output.zig");
const manifest = @import("../catalog/manifest.zig");
const metadata = @import("../catalog/segment.zig");
const integrity = @import("../catalog/integrity.zig");
const merge = @import("../maintenance/merge_engine.zig");
const IndexReader = @import("../read/reader.zig").IndexReader;
pub const MovedAddress = struct { layout: native.LayoutId, doc: u32 };
pub const Relocated = struct { before: MovedAddress, after: ?MovedAddress };
pub const Usage = struct { staged_column_bytes: u64, output_bytes: u64, relocation_bytes: usize };

pub const CompactionResult = opaque {
    const Data = struct { allocator: A, backing: *exported.ExportResult, addresses: []Relocated, usage: Usage };
    fn data(self: *const CompactionResult) *Data {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn base(self: *const CompactionResult) *const native.NativeBase {
        return self.data().backing.base();
    }
    pub fn addresses(self: *const CompactionResult) []const Relocated {
        return self.data().addresses;
    }
    pub fn descriptor(self: *const CompactionResult) exported.Descriptor {
        return self.data().backing.descriptor();
    }
    pub fn usage(self: *const CompactionResult) Usage {
        return self.data().usage;
    }
    pub fn destroy(self: *CompactionResult) void {
        const d = self.data();
        const a = d.allocator;
        d.backing.destroy();
        a.free(d.addresses);
        a.destroy(d);
    }
};

/// Inputs remain caller-owned. Target is exclusively borrowed and empty.
/// Native file values merge directly from retained source namespaces. RAM
/// columns are materialized only when present. No input files mutate.
pub fn compactSnapshot(a: A, snapshot: *const Snapshot, target: exported.Target) !*CompactionResult {
    var empty = try output.Stage.init(a, target.directory);
    empty.deinit();
    var keep = false;
    defer if (!keep) output.cleanupExclusive(target.directory);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const reader = snapshot.reader();
    const native_input = merge.NativeInput.prepare(snapshot);
    var staged: ?*exported.ExportResult = null;
    defer if (staged) |result| result.destroy();
    var staged_reader: ?IndexReader = null;
    defer if (staged_reader) |*view| view.deinit();
    var input = reader;
    if (native_input == null) {
        var dirty: std.ArrayList(plan_mod.DirtyField) = .empty;
        for (reader.segments, reader.native_base.layouts()) |segment, layout| {
            for (0..reader.schema.numFields()) |fid| if (segment.columns.memoryFor(@intCast(fid)) != null) try dirty.append(scratch.allocator(), .{ .layout = layout.id, .field = @intCast(fid) });
        }
        const plan = try plan_mod.ExportPlan.create(a, snapshot, dirty.items);
        defer plan.destroy();
        staged = try exported.exportValues(a, plan, target);
        staged_reader = try staged.?.base().reader();
        input = &staged_reader.?;
    }
    var mn = manifest.Manifest{ .gpa = a, .schema = try input.schema.clone(a) };
    var consumed = false;
    defer if (!consumed) mn.deinit();
    try mn.segments.ensureTotalCapacity(a, input.segments.len);
    for (input.segments) |segment| mn.segments.appendAssumeCapacity(try segment.meta.clone(a));
    var receipt = try merge.compactAll(.{ .gpa = a, .io = target.directory.io, .dir = target.directory, .schema = &mn.schema, .segments = &mn.segments, .native_input = native_input }, a);
    defer receipt.deinit();
    var layouts: [1]native.DocumentLayout = undefined;
    const result_layouts = if (receipt.output != null) layouts[0..1] else layouts[0..0];
    if (receipt.output != null) {
        std.Io.random(target.directory.io, &layouts[0].id);
        layouts[0].docs = mn.segments.items[0].num_docs;
        try integrity.write(a, target.directory, &mn.segments.items[0], &mn.schema);
    }
    var count: usize = 0;
    for (receipt.entries) |entry| count = try std.math.add(usize, count, entry.documents.len);
    const relocation = try a.alloc(Relocated, count);
    errdefer a.free(relocation);
    var offset: usize = 0;
    for (receipt.entries, input.native_base.layouts(), input.segments) |entry, layout, segment| {
        if (!std.mem.eql(u8, &entry.input, &segment.meta.id) or entry.documents.len != layout.docs) return error.InvalidRelocation;
        for (entry.documents, 0..) |doc, old| {
            relocation[offset] = .{ .before = .{ .layout = layout.id, .doc = @intCast(old) }, .after = if (doc == std.math.maxInt(u32)) null else .{ .layout = layouts[0].id, .doc = doc } };
            offset += 1;
        }
    }
    std.mem.sort(Relocated, relocation, {}, struct {
        fn less(_: void, l: Relocated, r: Relocated) bool {
            return switch (std.mem.order(u8, &l.before.layout, &r.before.layout)) {
                .lt => true,
                .gt => false,
                .eq => l.before.doc < r.before.doc,
            };
        }
    }.less);
    const d = try a.create(CompactionResult.Data);
    errdefer a.destroy(d);
    const staged_column_bytes = if (staged) |result| result.usage().column_bytes else 0;
    if (staged_reader) |*view| view.deinit();
    staged_reader = null;
    if (staged) |result| {
        for (result.descriptor().files) |file| try target.directory.deleteSegmentFileChecked(&file.segment, file.ext);
        result.destroy();
        staged = null;
    }
    consumed = true;
    const backing = try exported.finishFileSet(a, target, mn, result_layouts, reader.snapshot_hash, .{ .linked_bytes = 0, .copied_bytes = 0, .column_bytes = 0 });
    errdefer backing.destroy();
    var bytes: u64 = 0;
    for (backing.descriptor().files) |file| bytes = try std.math.add(u64, bytes, file.bytes);
    const usage = Usage{ .staged_column_bytes = staged_column_bytes, .output_bytes = bytes, .relocation_bytes = try std.math.mul(usize, relocation.len, @sizeOf(Relocated)) };
    d.* = .{ .allocator = a, .backing = backing, .addresses = relocation, .usage = usage };
    keep = true;
    return @ptrCast(d);
}
