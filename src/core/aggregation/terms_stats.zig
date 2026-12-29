//! Terms buckets with a numeric statistics child over each bucket's documents.
const stats = @import("numeric.zig");
const terms_mod = @import("terms.zig");
const selection_mod = @import("../values/selection.zig");
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");

pub const Options = struct {
    limit: usize = 10,
    order: @FieldType(terms_mod.Options, "order") = .count_desc,
    max_buckets: usize = 100_000,
    max_bytes: usize = 32 * 1024 * 1024,
    max_work: usize = 10_000_000,
    cancelled: ?*const std.atomic.Value(bool) = null,
    extended: bool = false,
};
pub const Bucket = struct { key: []const u8, doc_count: u64, stats: stats.Result };
pub const Result = struct {
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    matched_docs: u64,
    missing_bucket_docs: u64,
    other_docs: u64,
    buckets: []const Bucket,
    pub fn deinit(self: *Result) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};
pub const Collector = struct {
    allocator: std.mem.Allocator,
    options: Options,
    groups: std.StringHashMapUnmanaged(stats.Collector) = .empty,
    matched: u64 = 0,
    missing: u64 = 0,
    work: usize = 0,
    pub fn charge(self: *Collector, amount: usize) !void {
        try execution_mod.charge(amount);
        if (amount > self.options.max_work -| self.work) return error.QueryTooComplex;
        self.work += amount;
    }
    /// Each term must occur at most once for this document (sorted-set docvalues).
    pub fn collect(self: *Collector, key: []const u8, contribution: *const stats.Collector) !void {
        try self.charge(1 + key.len);
        if (self.groups.getPtr(key)) |group| {
            try group.merge(contribution);
            return;
        }
        if (self.groups.count() >= self.options.max_buckets) return error.QueryTooComplex;
        const owned = try self.allocator.dupe(u8, key);
        var group = stats.Collector{ .kind = contribution.kind, .extended = self.options.extended, .max_work = self.options.max_work };
        try group.merge(contribution);
        try self.groups.put(self.allocator, owned, group);
    }
    pub fn finish(self: *Collector) !struct { buckets: []const Bucket, other_docs: u64 } {
        try self.charge(0);
        const Item = struct { key: []const u8, value: *stats.Collector };
        const items = try self.allocator.alloc(Item, self.groups.count());
        var it = self.groups.iterator();
        var i: usize = 0;
        while (it.next()) |entry| {
            try self.charge(1);
            items[i] = .{ .key = entry.key_ptr.*, .value = entry.value_ptr };
            i += 1;
        }
        try selection_mod.sortBy(Item, items, self, struct {
            fn less(ctx: *Collector, left: Item, right: Item) !bool {
                try ctx.charge(1);
                if (ctx.options.order == .count_desc and left.value.matched != right.value.matched) return left.value.matched > right.value.matched;
                try ctx.charge(@min(left.key.len, right.key.len));
                return std.mem.lessThan(u8, left.key, right.key);
            }
        }.less);
        const count = @min(items.len, self.options.limit);
        const output = try self.allocator.alloc(Bucket, count);
        for (output, items[0..count]) |*bucket, entry| {
            try self.charge(1);
            bucket.* = .{ .key = entry.key, .doc_count = entry.value.matched, .stats = try entry.value.finish() };
        }
        var other: u64 = 0;
        for (items[count..]) |entry| {
            try self.charge(1);
            other = std.math.add(u64, other, entry.value.matched) catch return error.NumericOverflow;
        }
        return .{ .buckets = output, .other_docs = other };
    }
    pub fn ownBuckets(self: *Collector, allocator: std.mem.Allocator, buckets: []const Bucket) ![]const Bucket {
        const owned = try allocator.alloc(Bucket, buckets.len);
        for (owned, buckets) |*out, bucket| {
            try self.charge(1 + bucket.key.len);
            out.* = bucket;
            out.key = try allocator.dupe(u8, bucket.key);
        }
        return owned;
    }
};

test "ZS-389 terms_stats Collector.finish enforces max_work and cancellation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var col = Collector{ .allocator = arena.allocator(), .options = .{ .limit = 2, .max_work = 100 } };
    var c1 = stats.Collector{ .kind = .u64, .max_work = 100 };
    try c1.document(true);
    try c1.value(10);
    try col.collect("a", &c1);
    try col.collect("b", &c1);
    try col.collect("c", &c1);

    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    scope.enter();
    const cancel_res = col.finish();
    scope.leave();
    try std.testing.expectError(error.SearchCancelled, cancel_res);

    col.options.max_work = col.work + 1;
    try std.testing.expectError(error.QueryTooComplex, col.finish());
}
