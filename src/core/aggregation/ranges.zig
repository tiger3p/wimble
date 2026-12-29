//! Exact numeric range document/value counts over all live query matches.
const schema_mod = @import("../model/schema.zig");
const typed_mod = @import("../values/typed.zig");
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");
pub const Range = struct {
    from: ?u64 = null,
    to: ?u64 = null,
    pub fn fromText(kind: schema_mod.FieldType, lower: ?[]const u8, upper: ?[]const u8) !Range {
        const range = Range{ .from = if (lower) |v| try parseBoundary(kind, v) else null, .to = if (upper) |v| try parseBoundary(kind, v) else null };
        try range.validate(kind);
        return range;
    }
    pub fn validate(self: Range, kind: schema_mod.FieldType) !void {
        if (!kind.isNumeric()) return error.NotNumericField;
        if (self.from != null and self.to != null and self.from.? >= self.to.?) return error.InvalidQuery;
        for ([_]?u64{ self.from, self.to }) |boundary| if (boundary) |value| {
            if (!validEncoding(kind, value)) return error.InvalidNumber;
        };
    }
};
pub const validEncoding = typed_mod.validNumericEncoding;
pub const parseBoundary = typed_mod.parseBoundary;

pub const Bucket = struct { range: Range, doc_count: u64 = 0, value_count: u64 = 0 };
pub const Options = struct { max_buckets: usize = 1024, max_bytes: usize = 32 * 1024 * 1024, max_work: usize = 10000000, cancelled: ?*const std.atomic.Value(bool) = null };
pub const Result = struct {
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    matched_docs: u64,
    missing_docs: u64,
    outside_docs: u64,
    buckets: []const Bucket,
    pub fn deinit(self: *Result) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};
/// Borrow request-owned range definitions; only search-order arrays are owned.
/// The caller keeps definitions alive and unchanged for every visit.
pub const Plan = RangePlan(Range);

// A standalone collector already owns ranges in its result buckets. Use those
// same rows instead of allocating a second range representation for the plan.
fn RangePlan(comptime T: type) type {
    return struct {
        const Self = @This();
        values: []const T,
        order: []usize,
        subtree_end: []?u64,
        pub fn range(self: *const Self, index: usize) Range {
            return if (T == Range) self.values[index] else self.values[index].range;
        }
        pub fn init(a: std.mem.Allocator, values: []const T, options: Options) !Self {
            try validate(values, options);
            return initValidated(a, values);
        }
        /// Field-aware request preparation establishes range encodings once.
        /// Workers and child buckets borrow this immutable search plan.
        pub fn prepare(a: std.mem.Allocator, kind: schema_mod.FieldType, values: []const T, options: Options, budget: anytype) !Self {
            comptime std.debug.assert(T == Range);
            try validateSize(values.len, options);
            for (values) |value| {
                try budget.charge(1);
                try value.validate(kind);
            }
            return initValidated(a, values);
        }
        fn validateSize(count: usize, options: Options) !void {
            if (count == 0) return error.InvalidQuery;
            if (count > options.max_buckets) return error.QueryTooComplex;
        }
        fn validate(values: []const T, options: Options) !void {
            try validateSize(values.len, options);
            for (values) |value| {
                const current = if (T == Range) value else value.range;
                if (current.from != null and current.to != null and current.from.? >= current.to.?) return error.InvalidQuery;
            }
        }
        // Only this module's checked constructors enter here. Order/end storage
        // does not repeat the input proof owned by their pre-allocation checks.
        fn initValidated(a: std.mem.Allocator, values: []const T) !Self {
            const order = try a.alloc(usize, values.len);
            errdefer a.free(order);
            const ends = try a.alloc(?u64, values.len);
            errdefer a.free(ends);
            var result = Self{ .values = values, .order = order, .subtree_end = ends };
            for (order, 0..) |*index, n| index.* = n;
            std.mem.sort(usize, order, &result, struct {
                fn less(plan: *const Self, x: usize, y: usize) bool {
                    const left = plan.range(x).from orelse 0;
                    const right = plan.range(y).from orelse 0;
                    return if (left == right) x < y else left < right;
                }
            }.less);
            _ = result.build(0, order.len);
            return result;
        }
        // Balanced implicit tree; no counts or document progress live here.
        fn build(self: *Self, lo: usize, hi: usize) ?u64 {
            const mid = lo + (hi - lo) / 2;
            var end = self.range(self.order[mid]).to;
            if (lo < mid) end = unionEnd(end, self.build(lo, mid));
            if (mid + 1 < hi) end = unionEnd(end, self.build(mid + 1, hi));
            self.subtree_end[mid] = end;
            return end;
        }
        fn unionEnd(left: ?u64, right: ?u64) ?u64 {
            return if (left != null and right != null) @max(left.?, right.?) else null;
        }
        pub fn visit(self: *const Self, encoded: u64, visitor: anytype) !void {
            return self.visitRange(0, self.order.len, encoded, visitor);
        }
        fn visitRange(self: *const Self, lo: usize, hi: usize, encoded: u64, visitor: anytype) !void {
            if (lo == hi) return;
            try visitor.chargeRange();
            const mid = lo + (hi - lo) / 2;
            if (self.subtree_end[mid]) |end| if (encoded >= end) return;
            if (encoded < (self.range(self.order[lo]).from orelse 0)) return;
            const index = self.order[mid];
            const current = self.range(index);
            if (encoded >= (current.from orelse 0) and (current.to == null or encoded < current.to.?)) try visitor.acceptRange(index);
            try self.visitRange(lo, mid, encoded, visitor);
            try self.visitRange(mid + 1, hi, encoded, visitor);
        }
    };
}

pub const Collector = struct {
    buckets: []Bucket,
    seen: []u64,
    plan: RangePlan(Bucket),
    max_work: usize,
    work: usize = 0,
    matched: u64 = 0,
    missing: u64 = 0,
    outside: u64 = 0,
    any: bool = false,
    pub fn init(a: std.mem.Allocator, ranges: []const Range, options: Options) !Collector {
        try Plan.validate(ranges, options);
        const buckets = try a.alloc(Bucket, ranges.len);
        errdefer a.free(buckets);
        for (buckets, ranges) |*bucket, range| bucket.* = .{ .range = range };
        const seen = try a.alloc(u64, ranges.len);
        errdefer a.free(seen);
        @memset(seen, 0);
        return .{ .buckets = buckets, .seen = seen, .plan = try RangePlan(Bucket).initValidated(a, buckets), .max_work = options.max_work };
    }
    pub fn document(self: *Collector, present: bool) !void {
        try self.charge();
        self.matched = std.math.add(u64, self.matched, 1) catch return error.NumericOverflow;
        self.any = false;
        if (present) self.outside += 1 else self.missing += 1;
    }
    pub fn value(self: *Collector, encoded: u64) !void {
        try self.charge();
        try self.plan.visit(encoded, self);
    }
    pub fn collectCompleteBlock(self: *Collector, values: []const u64) !void {
        for (values) |encoded| {
            try self.document(true);
            try self.value(encoded);
        }
    }
    pub fn chargeRange(self: *Collector) !void {
        try self.charge();
    }
    pub fn acceptRange(self: *Collector, index: usize) !void {
        const bucket = &self.buckets[index];
        bucket.value_count = std.math.add(u64, bucket.value_count, 1) catch return error.NumericOverflow;
        if (self.seen[index] != self.matched) {
            bucket.doc_count += 1;
            self.seen[index] = self.matched;
        }
        if (!self.any) {
            self.outside -= 1;
            self.any = true;
        }
    }
    fn charge(self: *Collector) !void {
        try execution_mod.charge(1);
        if (self.work >= self.max_work) return error.QueryTooComplex;
        self.work += 1;
    }
};

test "numeric range buckets separate documents duplicate values and overlapping ranges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = try Collector.init(arena.allocator(), &.{ .{ .from = 0, .to = 10 }, .{ .from = 5, .to = 20 }, .{ .from = 20 } }, .{});
    try c.document(true);
    for ([_]u64{ 5, 5, 10, 20 }) |v| try c.value(v);
    try c.document(false);
    try c.document(true);
    try c.value(std.math.maxInt(u64));
    try std.testing.expectEqual(@as(u64, 1), c.buckets[0].doc_count);
    try std.testing.expectEqual(@as(u64, 2), c.buckets[0].value_count);
    try std.testing.expectEqual(@as(u64, 1), c.buckets[1].doc_count);
    try std.testing.expectEqual(@as(u64, 3), c.buckets[1].value_count);
    try std.testing.expectEqual(@as(u64, 2), c.buckets[2].doc_count);
    try std.testing.expectEqual(@as(u64, 1), c.missing);
    try std.testing.expectEqual(@as(u64, 0), c.outside);
    try std.testing.expectError(error.InvalidQuery, Collector.init(arena.allocator(), &.{.{ .from = 10, .to = 10 }}, .{}));
}

test "numeric range tree matches exhaustive boundaries and skips disjoint subtrees" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ranges = [_]Range{ .{ .from = 10, .to = 20 }, .{ .to = 5 }, .{ .from = 3, .to = 17 }, .{}, .{ .from = 10, .to = 11 }, .{ .from = 20 } };
    var c = try Collector.init(arena.allocator(), &ranges, .{});
    var docs = @as([ranges.len]u64, @splat(0));
    var values = @as([ranges.len]u64, @splat(0));
    for (0..25) |i| {
        try c.document(true);
        const pair = [_]u64{ i, i };
        for (pair) |v| try c.value(v);
        for (ranges, 0..) |range, j| {
            if ((range.from == null or i >= range.from.?) and (range.to == null or i < range.to.?)) {
                docs[j] += 1;
                values[j] += 2;
            }
        }
    }
    for (c.buckets, 0..) |bucket, i| {
        try std.testing.expectEqual(docs[i], bucket.doc_count);
        try std.testing.expectEqual(values[i], bucket.value_count);
    }
    var disjoint: [1024]Range = undefined;
    for (&disjoint, 0..) |*range, i| range.* = .{ .from = i * 2, .to = i * 2 + 1 };
    var bounded = try Collector.init(arena.allocator(), &disjoint, .{ .max_work = 32 });
    try bounded.document(true);
    try bounded.value(1000);
    try std.testing.expectEqual(@as(u64, 1), bounded.buckets[500].doc_count);
}
