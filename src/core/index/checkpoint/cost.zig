//! Additional Core requested heap for one fixed export, excluding the pinned
//! input/plan and caller-owned allocator backing, IO environment and stacks.
const std = @import("std");
const plan_mod = @import("plan.zig");
const metadata = @import("../catalog/manifest.zig");
const integrity = @import("../catalog/integrity.zig");
const directory = @import("../catalog/directory.zig");
const native = @import("../read/native_base.zig");
const output = @import("output.zig");
const exporter = @import("export.zig");
const arena_cost = @import("../../runtime/arena_cost.zig");
const Trace = @import("../../storage/allocation_trace.zig").Trace;
const A = std.mem.Allocator;
pub const Bounds = struct { export_heap_bound: usize, reopen_heap_bound: usize };
fn add(a: usize, b: usize) !usize {
    return std.math.add(usize, a, b);
}
fn mul(a: usize, b: usize) !usize {
    return std.math.mul(usize, a, b);
}
fn growth(comptime T: type, n: usize, copies: usize) !usize {
    return if (n == 0) 0 else mul(std.ArrayList(T).growCapacity(n), try mul(copies, @sizeOf(T)));
}
pub fn measure(a: A, plan: *const plan_mod.ExportPlan) !Bounds {
    const reader = plan.snapshot().reader();
    const view = plan.outputView();
    const manifest = try metadata.resourceBound(a, view);
    var temp = std.heap.ArenaAllocator.init(a);
    defer temp.deinit();
    var source_trace = Trace{ .backing = temp.allocator() };
    var recovery_trace = Trace{ .backing = temp.allocator() };
    var seen: std.AutoHashMapUnmanaged(native.LayoutId, void) = .empty;
    defer seen.deinit(recovery_trace.allocator());
    var stage_files: usize = 0;
    var stage_names: usize = 0;
    var descriptor_files: usize = 0;
    var descriptor_names: usize = 0;
    var final_bytes = manifest.encode_heap_bound;
    var final_calls = manifest.encode_request_calls;
    var final_padding = manifest.encode_padding_bytes;
    var derived_heap: usize = 0;
    var checks_heap: usize = 0;
    var deletion_heap: usize = 0;
    for (reader.segments, view.segments, 0..) |source, *target, ordinal| {
        const old = try integrity.fileExtensions(source_trace.allocator(), source.meta, &reader.schema);
        const exts = try integrity.fileExtensions(recovery_trace.allocator(), target, view.schema);
        try seen.put(recovery_trace.allocator(), reader.native_base.layouts()[ordinal].id, {});
        var all: std.ArrayList([]const u8) = .empty;
        try all.appendSlice(recovery_trace.allocator(), exts);
        try all.append(recovery_trace.allocator(), "ledger");
        stage_files = try add(stage_files, try add(old.len, try add(exts.len, 2)));
        descriptor_files = try add(descriptor_files, try add(exts.len, 1));
        for (old) |ext| stage_names = try add(stage_names, ext.len);
        for (exts) |ext| stage_names = try add(stage_names, ext.len);
        var name: [96]u8 = undefined;
        stage_names = try add(stage_names, (try source.meta.ledgerExt(&name)).len);
        const ledger_length = (try target.ledgerExt(&name)).len;
        stage_names = try add(stage_names, ledger_length);
        descriptor_names = try add(descriptor_names, ledger_length);
        const before = try integrity.resourceBound(a, source.meta, &reader.schema);
        const after = try integrity.resourceBound(a, target, view.schema);
        derived_heap = @max(derived_heap, try add(before.heap_bytes_bound, after.heap_bytes_bound));
        checks_heap = try add(checks_heap, after.heap_bytes_bound);
        final_bytes = try add(final_bytes, after.request_bytes);
        final_calls = try add(final_calls, after.request_calls);
        final_padding = try add(final_padding, after.padding_bytes);
        if (source.meta.del_gen != target.del_gen) deletion_heap = @max(deletion_heap, try growth(u8, @import("../../storage/deletions.zig").imageBytes(target.num_docs), 2));
    }
    const source_scratch = try arena_cost.heapBound(0, source_trace.requested_bytes, source_trace.alignment_padding_bytes, source_trace.allocation_calls);
    const stage_scratch = try arena_cost.heapBound(0, stage_names, 0, stage_files);
    const stage_array = try growth(output.File, stage_files, 2);
    final_bytes = try add(final_bytes, try add(try growth(exporter.File, descriptor_files, 3), try mul(descriptor_files, @sizeOf(exporter.File))));
    final_calls = try add(final_calls, try add(descriptor_files, 1));
    final_padding = try add(final_padding, try mul(try add(descriptor_files, 1), @alignOf(exporter.File) - 1));
    final_bytes = try add(final_bytes, try add(descriptor_names, try mul(view.segments.len, @sizeOf(native.DocumentLayout))));
    final_calls = try add(final_calls, try add(view.segments.len, 1));
    final_padding = try add(final_padding, @alignOf(native.DocumentLayout) - 1);
    const final_scratch = try arena_cost.heapBound(0, final_bytes, final_padding, final_calls);
    const sink = try directory.FileSink.resourceBound(0, 0);
    var export_heap = try add(manifest.clone_heap_bound, try add(source_scratch, try add(stage_scratch, stage_array)));
    export_heap = try add(export_heap, try add(plan.usage().column_encoder_heap_bound, sink.growth_peak_bytes));
    export_heap = try add(export_heap, try add(plan.usage().payload_heap_bound, try add(deletion_heap, derived_heap)));
    export_heap = try add(export_heap, try add(final_scratch, try add(checks_heap, try add(plan.usage().reader_open_additional_heap_bound, exporter.resultOwnerHeapBytes()))));
    const recovery_scratch = try arena_cost.heapBound(0, recovery_trace.requested_bytes, recovery_trace.alignment_padding_bytes, recovery_trace.allocation_calls);
    const reopen_heap = try add(manifest.decode_heap_bound, try add(recovery_scratch, try add(checks_heap, plan.usage().reader_open_additional_heap_bound)));
    return .{ .export_heap_bound = export_heap, .reopen_heap_bound = reopen_heap };
}
