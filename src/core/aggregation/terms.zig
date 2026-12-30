//! Exact terms aggregation over all live query matches; never over search top-K.
const strings_mod = @import("../values/strings.zig");
const view_mod = @import("../values/view.zig");
const execution_mod = @import("../runtime/execution.zig");
const selection_mod = @import("../values/selection.zig");

const std = @import("std");
pub const Bucket = struct { key: []const u8, count: u64 };
pub const Options = struct {
    limit: usize = 10,
    order: enum { count_desc, key_asc } = .count_desc,
    max_buckets: usize = 100_000,
    max_bytes: usize = 32 * 1024 * 1024,
    max_work: usize = 10_000_000,
    cancelled: ?*const std.atomic.Value(bool) = null,
};
pub const Result = struct {
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    matched_docs: u64,
    missing_docs: u64,
    other_docs: u64,
    buckets: []const Bucket,
    pub fn deinit(self: *Result) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};
/// Per-segment counts for an immutable, unmodified string column. The linked
/// first-seen order preserves bucket-limit failure order without a second list.
pub const OrdinalAccumulator = struct {
    const none = std.math.maxInt(u32);
    const WorkMode = enum { dynamic, pinned, none };
    // A validated sorted-set row contains each ordinal at most once, so a
    // segment-local count cannot exceed its u32 document count. Keeping the
    // hot entry at 16 bytes avoids carrying a wider count through every row.
    const Entry = struct { length: usize = 0, count: u32 = 0, next: u32 = none };
    entries: []Entry,
    first: u32 = none,
    last: u32 = none,

    pub fn init(allocator: std.mem.Allocator, column: strings_mod.Field) !OrdinalAccumulator {
        const entries = try allocator.alloc(Entry, column.count);
        @memset(entries, .{});
        return .{ .entries = entries };
    }

    pub fn collect(self: *OrdinalAccumulator, scratch: std.mem.Allocator, collector: *Collector, column: strings_mod.Field, doc: u32) !void {
        try self.collectCore(.dynamic, scratch, collector, column, doc, {});
    }

    /// Match-all owns candidate movement here. The reader supplies one local
    /// work span for the segment and this method keeps the original charge order.
    pub fn collectMatchAll(
        self: *OrdinalAccumulator,
        comptime scoped: bool,
        comptime check_deleted: bool,
        scratch: std.mem.Allocator,
        collector: *Collector,
        column: strings_mod.Field,
        doc: u32,
        deleted: if (check_deleted) bool else void,
        work: if (scoped) *?execution_mod.LocalWork else void,
    ) !void {
        if (scoped) try collector.chargePinnedExecution(if (work.*) |*borrowed| borrowed else null, 1);
        if (check_deleted and deleted) return;
        try self.collectCore(if (scoped) .pinned else .none, scratch, collector, column, doc, work);
    }

    fn collectCore(
        self: *OrdinalAccumulator,
        comptime mode: WorkMode,
        scratch: std.mem.Allocator,
        collector: *Collector,
        column: strings_mod.Field,
        doc: u32,
        work: if (mode == .pinned) *?execution_mod.LocalWork else void,
    ) !void {
        const ordinals = try column.ordinalsFor(doc);
        try collector.chargeFor(mode, if (mode == .pinned) (if (work.*) |*borrowed| borrowed else null) else {}, 1);
        collector.matched += 1;
        if (ordinals.len() == 0) collector.missing += 1;
        var stack_buf: [512]u8 = undefined;
        for (0..ordinals.len()) |index| {
            const ordinal = try ordinals.at(index);
            if (ordinal >= self.entries.len) return error.CorruptFile;
            const entry = &self.entries[ordinal];
            if (entry.count == 0) {
                const text: []const u8 = if (column.paged != null) blk_p: {
                    const tlen = try column.termLen(ordinal);
                    if (tlen <= stack_buf.len) break :blk_p try column.readTermInto(ordinal, &stack_buf);
                    break :blk_p try column.term(scratch, ordinal);
                } else try column.term(scratch, ordinal);
                try collector.chargeFor(mode, if (mode == .pinned) (if (work.*) |*borrowed| borrowed else null) else {}, 1 + text.len);
                if (mode == .pinned) {
                    const had_borrow = work.* != null;
                    if (work.*) |*borrowed| borrowed.finish();
                    work.* = null;
                    try collector.ensureValue(text);
                    if (had_borrow) work.* = collector.borrowExecutionWork();
                } else {
                    try collector.ensureValue(text);
                }
                entry.length = text.len;
                if (self.last == none) self.first = ordinal else self.entries[self.last].next = ordinal;
                self.last = ordinal;
            } else try collector.chargeFor(mode, if (mode == .pinned) (if (work.*) |*borrowed| borrowed else null) else {}, 1 + entry.length);
            entry.count += 1;
        }
    }

    pub fn flush(self: *const OrdinalAccumulator, scratch: std.mem.Allocator, collector: *Collector, column: strings_mod.Field) !void {
        var ordinal = self.first;
        var stack_buf: [512]u8 = undefined;
        while (ordinal != none) {
            const entry = self.entries[ordinal];
            const text: []const u8 = if (column.paged != null) blk_p: {
                const tlen = try column.termLen(ordinal);
                if (tlen <= stack_buf.len) break :blk_p try column.readTermInto(ordinal, &stack_buf);
                break :blk_p try column.term(scratch, ordinal);
            } else try column.term(scratch, ordinal);
            const count = collector.counts.getPtr(text) orelse return error.CorruptFile;
            count.* += @as(u64, entry.count);
            ordinal = entry.next;
        }
    }
};
pub const Collector = struct {
    allocator: std.mem.Allocator,
    options: Options,
    counts: std.StringHashMapUnmanaged(u64) = .empty,
    work: usize = 0,
    matched: u64 = 0,
    missing: u64 = 0,
    execution_scope: ?*execution_mod.Scope = null,
    scope_pinned: bool = false,
    /// The synchronous aggregate call owns this scope for the collector's full
    /// lifetime. Standalone collector users retain dynamic current-scope lookup.
    pub fn pinExecutionScope(self: *Collector) void {
        std.debug.assert(!self.scope_pinned);
        self.execution_scope = execution_mod.borrowCurrent();
        self.scope_pinned = true;
    }
    fn scope(self: *const Collector) ?*execution_mod.Scope {
        return if (self.scope_pinned) self.execution_scope else execution_mod.borrowCurrent();
    }
    pub fn borrowExecutionWork(self: *const Collector) ?execution_mod.LocalWork {
        return execution_mod.borrowLocalWork(self.scope());
    }
    pub fn hasExecutionScope(self: *const Collector) bool {
        std.debug.assert(self.scope_pinned);
        return self.execution_scope != null;
    }
    pub fn collectRow(self: *Collector, scratch: std.mem.Allocator, row: view_mod.BytesRow) !void {
        try self.charge(1);
        self.matched += 1;
        if (row.len() == 0) self.missing += 1;
        const is_paged = switch (row) {
            .stored => |v| v.paged != null,
            .strings => |v| v.field.paged != null,
            .overlay => |v| v.paged != null,
            else => false,
        };
        var stack_buf: [512]u8 = undefined;
        for (0..row.len()) |i| {
            const text: []const u8 = if (is_paged) blk_p: {
                const tlen = try row.byteLen(i);
                if (tlen <= stack_buf.len) break :blk_p try row.readInto(i, &stack_buf);
                break :blk_p try row.at(scratch, i);
            } else try row.at(scratch, i);
            try self.charge(1 + text.len);
            try self.addValue(text);
        }
    }
    fn charge(self: *Collector, cost: usize) !void {
        try self.chargeExecution(null, cost);
        try self.chargeOwn(cost);
    }
    fn chargeFor(self: *Collector, comptime mode: OrdinalAccumulator.WorkMode, work: if (mode == .pinned) ?*execution_mod.LocalWork else void, cost: usize) !void {
        switch (mode) {
            .dynamic => try self.chargeExecution(null, cost),
            .pinned => try self.chargePinnedExecution(work, cost),
            .none => {},
        }
        try self.chargeOwn(cost);
    }
    fn chargeOwn(self: *Collector, cost: usize) !void {
        if (cost > self.options.max_work -| self.work) return error.QueryTooComplex;
        self.work += cost;
    }
    inline fn chargeExecution(self: *const Collector, work: ?*execution_mod.LocalWork, cost: usize) !void {
        if (work) |borrowed| try borrowed.charge(cost) else try execution_mod.chargeScope(self.scope(), cost);
    }
    inline fn chargePinnedExecution(self: *const Collector, work: ?*execution_mod.LocalWork, cost: usize) !void {
        std.debug.assert(self.scope_pinned and self.execution_scope != null);
        if (work) |borrowed| try borrowed.charge(cost) else try execution_mod.chargeScope(self.execution_scope, cost);
    }
    pub fn collect(self: *Collector, value: ?[]const u8) !void {
        const cost = 1 + if (value) |v| v.len else @as(usize, 0);
        try self.charge(cost);
        self.matched += 1;
        const text = value orelse {
            self.missing += 1;
            return;
        };
        try self.addValue(text);
    }
    fn addValue(self: *Collector, text: []const u8) !void {
        try self.ensureValue(text);
        self.counts.getPtr(text).?.* += 1;
    }
    fn ensureValue(self: *Collector, text: []const u8) !void {
        if (self.counts.contains(text)) return;
        if (self.counts.count() == self.options.max_buckets) return error.QueryTooComplex;
        const key = try self.allocator.dupe(u8, text);
        try self.counts.put(self.allocator, key, 0);
    }
    pub fn finish(self: *Collector) !struct { buckets: []const Bucket, other_docs: u64 } {
        try self.charge(0);
        const buckets = try self.allocator.alloc(Bucket, self.counts.count());
        errdefer self.allocator.free(buckets);
        var it = self.counts.iterator();
        var index: usize = 0;
        while (it.next()) |entry| {
            try self.charge(1);
            buckets[index] = .{ .key = entry.key_ptr.*, .count = entry.value_ptr.* };
            index += 1;
        }
        try selection_mod.sortBy(Bucket, buckets, self, struct {
            fn less(context: *Collector, a: Bucket, b: Bucket) !bool {
                try context.charge(1);
                if (context.options.order == .count_desc and a.count != b.count) return a.count > b.count;
                try context.charge(@min(a.key.len, b.key.len));
                return std.mem.lessThan(u8, a.key, b.key);
            }
        }.less);
        const limit = @min(buckets.len, self.options.limit);
        var other: u64 = 0;
        for (buckets[limit..]) |bucket| {
            try self.charge(1);
            other += bucket.count;
        }
        return .{ .buckets = buckets[0..limit], .other_docs = other };
    }
    pub fn ownBuckets(self: *Collector, a: std.mem.Allocator, selected: []const Bucket) ![]const Bucket {
        const output = try a.alloc(Bucket, selected.len);
        for (output, selected) |*out, bucket| {
            try self.charge(1 + bucket.key.len);
            out.* = .{ .key = try a.dupe(u8, bucket.key), .count = bucket.count };
        }
        return output;
    }
};

test "terms collector finish preserves order ties other counts and parent execution budget" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var collector = Collector{ .allocator = arena.allocator(), .options = .{ .limit = 2 } };
    for ([_][]const u8{ "b", "a", "b", "c", "c" }) |value| try collector.collect(value);
    try collector.collect(null);
    const result = try collector.finish();
    try std.testing.expectEqual(@as(u64, 6), collector.matched);
    try std.testing.expectEqual(@as(u64, 1), collector.missing);
    try std.testing.expectEqualStrings("b", result.buckets[0].key);
    try std.testing.expectEqualStrings("c", result.buckets[1].key);
    try std.testing.expectEqual(@as(u64, 2), result.buckets[0].count);
    try std.testing.expectEqual(@as(u64, 1), result.other_docs);
    collector.options.order = .key_asc;
    const alphabetical = try collector.finish();
    try std.testing.expectEqualStrings("a", alphabetical.buckets[0].key);
    try std.testing.expectEqualStrings("b", alphabetical.buckets[1].key);
    try std.testing.expectEqual(@as(u64, 2), alphabetical.other_docs);
    const execution = execution_mod;
    {
        var scope = execution.Scope{ .cancelled = null, .max_work = 4 };
        scope.enter();
        defer scope.leave();
        // Three bucket copies fit; the bounded failure occurs inside sorting.
        try std.testing.expectError(error.QueryTooComplex, collector.finish());
        try std.testing.expectEqual(@as(usize, 4), scope.work.load(.monotonic));
    }
    {
        var scope = execution.Scope{ .cancelled = null, .max_work = 1 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.QueryTooComplex, collector.collect("too large"));
        try std.testing.expectEqual(@as(u64, 6), collector.matched);
    }
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 1000 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.SearchCancelled, collector.collect(null));
    try std.testing.expectError(error.SearchCancelled, collector.finish());
}
