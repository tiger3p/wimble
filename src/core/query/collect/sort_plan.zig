//! Checked construction and immutable ownership of reusable sort extrema.
//! No IndexReader dependency; collectors borrow transitive-const block views.
const search = @import("../model.zig");
const memory_mod = @import("../../runtime/memory.zig");
const execution = @import("../../runtime/execution.zig");
const schema_mod = @import("../../model/schema.zig");
const segment_mod = @import("../../index/read/segment_reader.zig");
const field_order_mod = @import("field_order.zig");
const view_mod = @import("../../values/view.zig");

const std = @import("std");
const A = std.mem.Allocator;

pub const block_docs = 128;
/// No reader ownership is transferred. Construction copies retained strings.
pub const Snapshot = struct {
    schema: *const schema_mod.Schema,
    segments: []segment_mod.SegmentReader,
    snapshot_hash: [32]u8,
};
pub const Options = struct {
    max_bytes: usize = 64 * 1024 * 1024,
    max_work: usize = 100_000_000,
    cancelled: ?*const std.atomic.Value(bool) = null,
};
pub const Entry = struct {
    hit: field_order_mod.Hit,
    values: []const field_order_mod.SortValue,
};
pub const Block = struct {
    last_doc: u32,
    best: ?Entry = null,
    worst: ?Entry = null,
};
pub const Metrics = struct {
    /// Arena-requested retained bytes, excluding the fixed owner allocation.
    bytes: usize,
    work: usize,
};
const Data = struct {
    allocator: A,
    storage: std.heap.ArenaAllocator,
    snapshot: [32]u8,
    sorts: []const field_order_mod.SortSpec,
    segments: []const []const Block,
    metrics: Metrics,
};

/// Move-only owner constructed by checked build/prepareSort. Deinit exactly
/// once, after all synchronous consumers and borrowed block views have ended.
/// Executable extrema cannot be replaced through the public handle.
pub const Plan = struct {
    const Handle = opaque {};
    handle: *const Handle,

    fn data(self: *const Plan) *const Data {
        return @ptrCast(@alignCast(self.handle));
    }
    pub fn metrics(self: *const Plan) Metrics {
        return self.data().metrics;
    }
    pub fn segmentCount(self: *const Plan) usize {
        return self.data().segments.len;
    }
    /// The segment ordinal must be below segmentCount(). The returned blocks,
    /// key arrays and text are immutable and borrowed until deinit.
    pub fn blocks(self: *const Plan, ordinal: usize) []const Block {
        return self.data().segments[ordinal];
    }
    pub fn deinit(self: *Plan) void {
        const owned = @constCast(self.data());
        const allocator = owned.allocator;
        owned.storage.deinit();
        allocator.destroy(owned);
        self.* = undefined;
    }
    pub fn validate(self: *const Plan, snapshot: [32]u8, sorts: []const field_order_mod.SortSpec) !void {
        const owned = self.data();
        if (!std.mem.eql(u8, &owned.snapshot, &snapshot)) return error.StaleSortPlan;
        // Plans describe field ordering; the public builder rejects empty sorts.
        if (sorts.len == 0) return error.InvalidSortPlan;
        if (sorts.len != owned.sorts.len) return error.InvalidSortPlan;
        for (sorts, owned.sorts) |wanted, got| if (!wanted.eql(got)) return error.InvalidSortPlan;
    }
};

fn copyEntry(entry: Entry, a: A) !Entry {
    const values = try a.dupe(search.SortValue, entry.values);
    for (values) |*value| {
        try execution.charge(value.text.len);
        value.text = try a.dupe(u8, value.text);
    }
    return .{ .hit = entry.hit, .values = values };
}

pub fn build(reader: Snapshot, allocator: A, sorts: []const search.SortSpec, options: Options) !Plan {
    if (options.max_bytes == 0 or sorts.len == 0 or sorts.len > 64) return error.InvalidQuery;
    for (sorts) |sort| {
        if (sort.kind == .score or sort.json != null or sort.spatial != null) return error.InvalidSortPlan;
        try sort.validate(reader.schema);
    }
    var scope = execution.Scope{ .cancelled = options.cancelled, .max_work = options.max_work };
    scope.enter();
    defer scope.leave();
    try execution.charge(0);
    // Reuse the former standalone arena-owner allocation for all private data.
    const owned = try allocator.create(Data);
    errdefer allocator.destroy(owned);
    owned.* = .{ .allocator = allocator, .storage = std.heap.ArenaAllocator.init(allocator), .snapshot = reader.snapshot_hash, .sorts = &.{}, .segments = &.{}, .metrics = .{ .bytes = 0, .work = 0 } };
    errdefer owned.storage.deinit();
    var memory = memory_mod.Budget{ .backing = owned.storage.allocator(), .max_bytes = options.max_bytes };
    var scratch_budget = memory_mod.Budget{ .backing = allocator, .max_bytes = options.max_bytes, .refund = true };
    buildBounded(reader, owned, &memory, &scratch_budget, sorts, &scope) catch |err| return if (err == error.OutOfMemory and (memory.limited or scratch_budget.limited)) error.QueryTooComplex else err;
    return .{ .handle = @ptrCast(owned) };
}

fn buildBounded(reader: Snapshot, owned: *Data, memory: *memory_mod.Budget, scratch_budget: *memory_mod.Budget, sorts: []const search.SortSpec, scope: *execution.Scope) !void {
    const arena = memory.allocator();
    var block_scratch = std.heap.ArenaAllocator.init(scratch_budget.allocator());
    defer block_scratch.deinit();
    const owned_sorts = try arena.dupe(search.SortSpec, sorts);
    const segments = try arena.alloc([]const Block, reader.segments.len);
    const context = field_order_mod.Context{ .sorts = sorts };
    var values: [64]search.SortValue = undefined;
    var best_values: [64]search.SortValue = undefined;
    var worst_values: [64]search.SortValue = undefined;
    var numeric_cursors: [64]?view_mod.NumericCursor = @splat(null);
    for (reader.segments, segments, 0..) |*segment, *output, ordinal| {
        for (sorts, 0..) |sort, index| {
            numeric_cursors[index] = if (sort.kind == .numeric) try segment.numericCursor(sort.field) else null;
        }
        const block_count = (@as(usize, segment.meta.num_docs) + block_docs - 1) / block_docs;
        const blocks = try arena.alloc(Block, block_count);
        output.* = blocks;
        for (blocks, 0..) |*block, block_id| {
            _ = block_scratch.reset(.retain_capacity);
            const begin: u32 = @intCast(block_id * block_docs);
            const end: u32 = @intCast(@min(@as(usize, begin) + block_docs, segment.meta.num_docs));
            block.* = .{ .last_doc = end - 1 };
            var best: ?field_order_mod.Entry = null;
            var worst: ?field_order_mod.Entry = null;
            for (begin..end) |doc_index| {
                try execution.charge(1 + sorts.len);
                const doc_id: u32 = @intCast(doc_index);
                if (segment.isDeleted(doc_id)) continue;
                for (sorts, values[0..sorts.len], 0..) |sort, *value, index| {
                    if (sort.kind == .numeric) {
                        const selected = try (try numeric_cursors[index].?.row(doc_id)).select(sort.selector);
                        value.* = .{ .present = selected != null, .encoded = selected orelse 0 };
                    } else {
                        const selected = try (try segment.stringRow(sort.field, doc_id)).select(block_scratch.allocator(), sort.selector);
                        value.* = .{ .present = selected != null, .encoded = 0, .text = selected orelse "" };
                    }
                }
                for (values[0..sorts.len]) |value| try execution.charge(value.text.len);
                const candidate = field_order_mod.Entry{ .hit = .{ .segment_ord = @intCast(ordinal), .doc_id = doc_id, .score = 0 }, .values = values[0..sorts.len] };
                if (best == null or context.better(candidate, best.?)) {
                    @memcpy(best_values[0..sorts.len], candidate.values);
                    best = .{ .hit = candidate.hit, .values = best_values[0..sorts.len] };
                }
                if (worst == null or context.better(worst.?, candidate)) {
                    @memcpy(worst_values[0..sorts.len], candidate.values);
                    worst = .{ .hit = candidate.hit, .values = worst_values[0..sorts.len] };
                }
            }
            if (best) |entry| block.best = try copyEntry(.{ .hit = entry.hit, .values = entry.values }, arena);
            if (worst) |entry| block.worst = try copyEntry(.{ .hit = entry.hit, .values = entry.values }, arena);
        }
    }
    owned.sorts = owned_sorts;
    owned.segments = segments;
    owned.metrics = .{ .bytes = memory.requested, .work = scope.work.load(.monotonic) };
}
