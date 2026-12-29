//! Fixed-width numeric histogram. Integer bucket assignment never passes through float.
const schema_mod = @import("../model/schema.zig");
const datetime_mod = @import("../time/datetime.zig");
const typed_mod = @import("../values/typed.zig");
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");
const Type = schema_mod.FieldType;
pub const Interval = union(enum) {
    calendar: datetime_mod.Calendar,
    integer: struct { width: u64, offset: i64 = 0 },
    float: struct { width: f64, offset: f64 = 0 },
};
/// Closed bounds in the field's sortable numeric encoding.
pub const Bounds = struct { min: u64, max: u64 };
pub const Options = struct {
    hard_bounds: ?Bounds = null,
    extended_bounds: ?Bounds = null,
    interval: Interval,
    min_doc_count: u64 = 1,
    max_buckets: usize = 100000,
    max_bytes: usize = 32 * 1024 * 1024,
    max_work: usize = 10000000,
    cancelled: ?*const std.atomic.Value(bool) = null,
};
pub const Key = union(enum) { integer: i128, float: f64 };

/// Exact branchless unsigned 64-bit division by a runtime constant divisor `d >= 1`
/// (Warren, Hacker's Delight 2nd ed. §10-9). Avoids hardware `udiv`/`sdiv` while
/// remaining 100% exact across all `u64` dividends and divisors without float conversion.
pub const FastDivU64 = struct {
    mult: u64,
    sh1: u6,
    sh2: u6,

    pub fn init(d: u64) FastDivU64 {
        std.debug.assert(d >= 1);
        if (d & (d - 1) == 0) {
            return .{ .mult = 0, .sh1 = 0, .sh2 = @intCast(@ctz(d)) };
        }
        const l: u7 = @intCast(64 - @clz(d - 1));
        const pow2_l: u128 = @as(u128, 1) << l;
        const m_prime: u128 = ((@as(u128, 1) << 64) * (pow2_l - d)) / d + 1;
        return .{ .mult = @intCast(m_prime), .sh1 = 1, .sh2 = @intCast(l - 1) };
    }

    pub inline fn div(self: FastDivU64, n: u64) u64 {
        const t: u64 = @truncate((@as(u128, self.mult) * @as(u128, n)) >> 64);
        return (t + ((n - t) >> self.sh1)) >> self.sh2;
    }

    pub inline fn divFloorI64(self: FastDivU64, x: i64) i128 {
        if (x >= 0) return @intCast(self.div(@bitCast(x)));
        // Two's complement identity: for x < 0, x = -(~x + 1), so
        // floor(x / w) = -(floor((~x) / w) + 1), avoiding overflow at minInt(i64).
        const u: u64 = @bitCast(~x);
        return -@as(i128, self.div(u)) - 1;
    }
};

const BucketSpec = struct { kind: Type, interval: Interval, fast_div: ?FastDivU64 = null };

/// Immutable request-owned bucketing, without collector counts or work state.
/// Calendar zones retain their existing borrow contract: the caller keeps the
/// zone immutable and alive until every consumer of this plan has finished.
pub const Bucketing = opaque {
    fn spec(self: *const Bucketing) *const BucketSpec {
        return @ptrCast(@alignCast(self));
    }
    pub fn prepare(a: std.mem.Allocator, kind: Type, interval: Interval) !*const Bucketing {
        try validateInterval(kind, interval);
        const prepared = try a.create(BucketSpec);
        prepared.* = .{
            .kind = kind,
            .interval = interval,
            .fast_div = if (interval == .integer and interval.integer.offset == 0) FastDivU64.init(interval.integer.width) else null,
        };
        return @ptrCast(prepared);
    }
    pub fn bucketIndex(self: *const Bucketing, encoded: u64) !i128 {
        const prepared = self.spec();
        if (!typed_mod.validNumericEncoding(prepared.kind, encoded)) return error.CorruptFile;
        return bucketIndexFor(prepared.kind, prepared.interval, prepared.fast_div, encoded);
    }
    pub fn key(self: *const Bucketing, index: i128) !Key {
        return keyFor(self.spec().interval, index);
    }
};

fn validateInterval(kind: Type, interval: Interval) !void {
    switch (interval) {
        .calendar => |v| {
            if (kind != .date) return error.InvalidQuery;
            try v.validate();
        },
        .integer => |v| if ((kind != .i64 and kind != .u64 and kind != .date) or v.width == 0) return error.InvalidQuery,
        .float => |v| if ((kind != .f64 and kind != .f32) or !std.math.isFinite(v.width) or v.width <= 0 or !std.math.isFinite(v.offset)) return error.InvalidQuery,
    }
}
fn bucketIndexFor(kind: Type, interval: Interval, fast_div: ?FastDivU64, encoded: u64) !i128 {
    return switch (interval) {
        .calendar => |v| v.index(@bitCast(encoded ^ (@as(u64, 1) << 63))),
        .integer => |v| blk: {
            if (v.offset == 0) {
                if (fast_div) |fd| {
                    if (kind == .u64 or kind == .boolean) break :blk @as(i128, fd.div(encoded));
                    const signed: i64 = @bitCast(encoded ^ (@as(u64, 1) << 63));
                    break :blk fd.divFloorI64(signed);
                }
                if (kind == .u64 or kind == .boolean) {
                    break :blk @as(i128, encoded / v.width);
                }
                if (v.width <= @as(u64, std.math.maxInt(i64))) {
                    const signed: i64 = @bitCast(encoded ^ (@as(u64, 1) << 63));
                    break :blk @as(i128, @divFloor(signed, @as(i64, @intCast(v.width))));
                }
            }
            const number: i128 = if ((kind == .u64 or kind == .boolean)) encoded else @as(i64, @bitCast(encoded ^ (@as(u64, 1) << 63)));
            break :blk @divFloor(number - v.offset, @as(i128, v.width));
        },
        .float => |v| blk: {
            const sign = @as(u64, 1) << 63;
            const number: f64 = @bitCast(if (encoded & sign != 0) encoded ^ sign else ~encoded);
            const raw64 = (number - v.offset) / v.width;
            if (std.math.isFinite(raw64) and @abs(raw64) < 0x1p20) {
                const q64 = @floor(raw64);
                const frac = raw64 - q64;
                if ((frac > 1e-7 and frac < (1.0 - 1e-7)) or (v.offset == 0 and @mulAdd(f64, q64, v.width, -number) == 0.0)) {
                    break :blk @intFromFloat(q64);
                }
            }
            const quotient = @floor((@as(f128, number) - @as(f128, v.offset)) / @as(f128, v.width));
            // Avoid undefined conversion and silently collapsing huge bucket coordinates.
            if (!std.math.isFinite(quotient) or quotient < -0x1p127 or quotient >= 0x1p127) return error.NumericOverflow;
            break :blk @intFromFloat(quotient);
        },
    };
}
fn keyFor(interval: Interval, index: i128) !Key {
    return switch (interval) {
        .calendar => |v| .{ .integer = try v.key(index) },
        .integer => |v| .{ .integer = std.math.add(i128, std.math.mul(i128, index, v.width) catch return error.NumericOverflow, v.offset) catch return error.NumericOverflow },
        .float => |v| blk: {
            const number: f64 = @floatCast(@as(f128, @floatFromInt(index)) * @as(f128, v.width) + @as(f128, v.offset));
            if (!std.math.isFinite(number)) return error.NumericOverflow;
            break :blk .{ .float = if (number == 0) 0 else number };
        },
    };
}
pub const Bucket = struct { key: Key, doc_count: u64, value_count: u64 };
pub const Result = struct {
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    matched_docs: u64,
    missing_docs: u64,
    buckets: []const Bucket,
    pub fn deinit(self: *Result) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};
/// Request-owned policy. Each collecting owner retains its own counts and work.
pub const Plan = struct {
    kind: Type,
    options: Options,
    fast_div: ?FastDivU64 = null,

    pub fn init(kind: Type, options: Options) !Plan {
        if (options.max_buckets == 0 or options.max_work == 0 or options.max_bytes == 0) return error.InvalidQuery;
        try validateInterval(kind, options.interval);
        for ([_]?Bounds{ options.hard_bounds, options.extended_bounds }) |bounds| if (bounds) |b| {
            if (b.min > b.max or !typed_mod.validNumericEncoding(kind, b.min) or !typed_mod.validNumericEncoding(kind, b.max)) return error.InvalidQuery;
        };
        if (options.extended_bounds) |extended| {
            if (options.min_doc_count != 0) return error.InvalidQuery;
            if (options.hard_bounds) |hard| if (extended.min < hard.min or extended.max > hard.max) return error.InvalidQuery;
        }
        return .{
            .kind = kind,
            .options = options,
            .fast_div = if (options.interval == .integer and options.interval.integer.offset == 0) FastDivU64.init(options.interval.integer.width) else null,
        };
    }
    /// The numeric input owner establishes canonical encoding before this call.
    pub fn bucketIndex(self: *const Plan, encoded: u64) !i128 {
        return bucketIndexFor(self.kind, self.options.interval, self.fast_div, encoded);
    }
    pub fn key(self: *const Plan, index: i128) !Key {
        return keyFor(self.options.interval, index);
    }
    pub fn validatePartialBucket(self: *const Plan, index: i128, candidate: Key) !void {
        if (self.options.hard_bounds) |bounds| {
            const min_idx = try self.bucketIndex(bounds.min);
            const max_idx = try self.bucketIndex(bounds.max);
            if (index < min_idx or index > max_idx) return error.InvalidQuery;
        }
        const expected = self.key(index) catch return error.InvalidQuery;
        const equal = switch (expected) {
            .integer => |v| candidate == .integer and candidate.integer == v,
            .float => |v| candidate == .float and @as(u64, @bitCast(candidate.float)) == @as(u64, @bitCast(v)),
        };
        if (!equal) return error.InvalidQuery;
    }
    pub fn enumerate(self: *const Plan, a: std.mem.Allocator, counts: anytype) !Enumeration {
        const indices = try a.alloc(i128, counts.count());
        errdefer a.free(indices);
        var iterator = counts.keyIterator();
        for (indices) |*index| index.* = iterator.next().?.*;
        std.mem.sort(i128, indices, {}, std.sort.asc(i128));
        const n = indices.len;
        if (n == 0 and self.options.extended_bounds == null) return .{ .plan = self, .indices = indices };
        var first: i128 = if (n > 0) indices[0] else try self.bucketIndex(self.options.extended_bounds.?.min);
        var last: i128 = if (n > 0) indices[n - 1] else try self.bucketIndex(self.options.extended_bounds.?.max);
        if (self.options.extended_bounds) |bounds| {
            first = @min(first, try self.bucketIndex(bounds.min));
            last = @max(last, try self.bucketIndex(bounds.max));
        }
        if (self.options.hard_bounds) |bounds| {
            first = @max(first, try self.bucketIndex(bounds.min));
            last = @min(last, try self.bucketIndex(bounds.max));
        }
        var total: usize = if (first > last) 0 else n;
        if (first <= last and self.options.min_doc_count == 0) {
            const distance = std.math.sub(i128, last, first) catch return error.QueryTooComplex;
            if (distance >= self.options.max_buckets) return error.QueryTooComplex;
            total = @as(usize, @intCast(distance)) + 1;
        }
        return .{ .plan = self, .indices = indices, .first = first, .total = total };
    }
};

/// Call-local ordering scratch. The count owner and plan outlive this borrow.
pub const Enumeration = struct {
    plan: *const Plan,
    indices: []i128,
    first: i128 = 0,
    total: usize = 0,
    position: usize = 0,
    previous: ?Key = null,
    pub const Selected = struct { index: i128, key: Key };
    pub fn deinit(self: *Enumeration, a: std.mem.Allocator) void {
        a.free(self.indices);
    }
    pub fn next(self: *Enumeration, counts: anytype, work: *usize, limit: usize) !?Selected {
        while (self.position < self.total) {
            try execution_mod.charge(1);
            if (work.* >= limit) return error.QueryTooComplex;
            work.* += 1;
            const index = if (self.plan.options.min_doc_count == 0) self.first + @as(i128, @intCast(self.position)) else self.indices[self.position];
            self.position += 1;
            const docs = if (counts.get(index)) |count| count.docs else 0;
            if (docs < self.plan.options.min_doc_count) continue;
            const current = try self.plan.key(index);
            if (self.plan.options.interval == .calendar and self.plan.options.interval.calendar.zone != null) {
                const next_key = try self.plan.options.interval.calendar.key(index + 1);
                if (current.integer >= next_key) {
                    if (current.integer == next_key and docs == 0) continue;
                    return error.InvalidTimezone;
                }
            }
            if (self.previous) |previous| if (current == .float and current.float <= previous.float) return error.NumericOverflow;
            self.previous = current;
            return .{ .index = index, .key = current };
        }
        return null;
    }
};

const Count = struct { docs: u64 = 0, values: u64 = 0, last: u64 = 0 };
pub const Collector = struct {
    allocator: std.mem.Allocator,
    plan: Plan,
    counts: std.AutoHashMapUnmanaged(i128, Count) = .empty,
    matched: u64 = 0,
    missing: u64 = 0,
    work: usize = 0,
    pub fn init(a: std.mem.Allocator, kind: Type, options: Options) !Collector {
        return .{ .allocator = a, .plan = try Plan.init(kind, options) };
    }
    pub fn document(self: *Collector, present: bool) !void {
        try self.charge();
        self.matched = std.math.add(u64, self.matched, 1) catch return error.NumericOverflow;
        if (!present) self.missing += 1;
    }
    pub fn value(self: *Collector, encoded: u64) !void {
        try self.charge();
        if (!typed_mod.validNumericEncoding(self.plan.kind, encoded)) return error.CorruptFile;
        if (self.plan.options.hard_bounds) |bounds| if (encoded < bounds.min or encoded > bounds.max) return;
        const index = try self.bucketIndex(encoded);
        if (self.counts.getPtr(index)) |count| {
            try self.increment(count);
            return;
        }
        if (self.counts.count() >= self.plan.options.max_buckets) return error.QueryTooComplex;
        try self.counts.put(self.allocator, index, .{ .docs = 1, .values = 1, .last = self.matched });
    }
    pub fn bucketIndex(self: *const Collector, encoded: u64) !i128 {
        return self.plan.bucketIndex(encoded);
    }
    /// Segment-scoped scratch accumulator for complete scalar integer columns
    /// whose validated segment summary proves a bounded bucket span (same
    /// scratch-then-flush lifecycle as `terms.OrdinalAccumulator`).
    pub const DenseAccumulator = struct {
        pub const max_span: usize = 4096;
        pub const inline_cap: usize = 256;
        base: i128,
        span: usize,
        kind: Type,
        fast_div: FastDivU64,
        hard_bounds: ?Bounds,
        inline_buf: [inline_cap]u64 = @splat(0),
        heap_buf: ?[]u64 = null,

        pub fn init(scratch: std.mem.Allocator, max_scratch_bytes: usize, collector: *const Collector, min_encoded: u64, max_encoded: u64) ?DenseAccumulator {
            const fd = collector.plan.fast_div orelse return null;
            if (collector.plan.kind != .i64 and collector.plan.kind != .u64 and collector.plan.kind != .date) return null;
            if (min_encoded > max_encoded) return null;
            var lo = min_encoded;
            var hi = max_encoded;
            if (collector.plan.options.hard_bounds) |hb| {
                if (hb.max < lo or hb.min > hi) return null;
                lo = @max(lo, hb.min);
                hi = @min(hi, hb.max);
            }
            const min_idx = collector.plan.bucketIndex(lo) catch return null;
            const max_idx = collector.plan.bucketIndex(hi) catch return null;
            if (max_idx < min_idx) return null;
            const diff = std.math.sub(i128, max_idx, min_idx) catch return null;
            if (diff >= max_span) return null;
            const span: usize = @intCast(diff + 1);
            if (span > collector.plan.options.max_buckets -| collector.counts.count()) return null;
            var acc = DenseAccumulator{
                .base = min_idx,
                .span = span,
                .kind = collector.plan.kind,
                .fast_div = fd,
                .hard_bounds = collector.plan.options.hard_bounds,
            };
            if (span > inline_cap) {
                const need_bytes = span * @sizeOf(u64);
                // Guard against speculative allocation exceeding remaining budget
                // so a declined optimization never contaminates Budget.limited.
                if (need_bytes > max_scratch_bytes) return null;
                const slice = scratch.alloc(u64, span) catch return null;
                @memset(slice, 0);
                acc.heap_buf = slice;
            }
            return acc;
        }

        pub fn deinit(self: *DenseAccumulator, scratch: std.mem.Allocator) void {
            if (self.heap_buf) |slice| {
                scratch.free(slice);
                self.heap_buf = null;
            }
        }

        fn slots(self: *DenseAccumulator) []u64 {
            return self.heap_buf orelse self.inline_buf[0..self.span];
        }

        pub fn collectCompleteBlock(self: *DenseAccumulator, collector: *Collector, values: []const u64) !void {
            if (values.len == 0) return;
            const work_needed = std.math.mul(usize, values.len, 2) catch return collector.collectCompleteScalarFallback(values);
            const can_batch = work_needed <= collector.plan.options.max_work -| collector.work and
                collector.matched <= std.math.maxInt(u64) - values.len;
            if (!can_batch) return collector.collectCompleteScalarFallback(values);
            execution_mod.charge(work_needed) catch |err| {
                if (err == error.QueryTooComplex) return collector.collectCompleteScalarFallback(values);
                return err;
            };
            collector.work += work_needed;
            collector.matched += values.len;
            const buf = self.slots();
            const base = self.base;
            const fd = self.fast_div;
            const hb = self.hard_bounds;
            if (self.kind == .u64) {
                for (values) |encoded| {
                    if (hb) |b| if (encoded < b.min or encoded > b.max) continue;
                    const idx: i128 = @as(i128, fd.div(encoded));
                    const slot: usize = @intCast(idx - base);
                    buf[slot] += 1;
                }
            } else {
                const sign = @as(u64, 1) << 63;
                for (values) |encoded| {
                    if (hb) |b| if (encoded < b.min or encoded > b.max) continue;
                    const signed: i64 = @bitCast(encoded ^ sign);
                    const idx = fd.divFloorI64(signed);
                    const slot: usize = @intCast(idx - base);
                    buf[slot] += 1;
                }
            }
        }

        /// Merge segment-local dense counts back into the canonical collector map.
        pub fn flush(self: *DenseAccumulator, collector: *Collector) !void {
            const buf = self.slots();
            for (buf, 0..) |n, slot| {
                if (n == 0) continue;
                const index = self.base + @as(i128, @intCast(slot));
                if (collector.counts.getPtr(index)) |count| {
                    count.docs = std.math.add(u64, count.docs, n) catch return error.NumericOverflow;
                    count.values = std.math.add(u64, count.values, n) catch return error.NumericOverflow;
                    count.last = collector.matched;
                } else {
                    if (collector.counts.count() >= collector.plan.options.max_buckets) return error.QueryTooComplex;
                    try collector.counts.put(collector.allocator, index, .{ .docs = n, .values = n, .last = collector.matched });
                }
            }
        }
    };
    /// Collect a batch of complete scalar documents with block-amortized work charging.
    pub fn collectCompleteBlock(self: *Collector, values: []const u64) !void {
        if (values.len == 0) return;
        const work_needed = std.math.mul(usize, values.len, 2) catch return self.collectCompleteScalarFallback(values);
        const can_batch = work_needed <= self.plan.options.max_work -| self.work and
            self.matched <= std.math.maxInt(u64) - values.len;
        if (!can_batch) return self.collectCompleteScalarFallback(values);
        execution_mod.charge(work_needed) catch |err| {
            if (err == error.QueryTooComplex) return self.collectCompleteScalarFallback(values);
            return err;
        };
        if (self.plan.kind == .f64 or self.plan.kind == .f32 or self.plan.kind == .boolean) {
            for (values) |encoded| if (!typed_mod.validNumericEncoding(self.plan.kind, encoded)) return error.CorruptFile;
        }
        self.work += work_needed;
        for (values) |encoded| {
            self.matched += 1;
            if (self.plan.options.hard_bounds) |bounds| if (encoded < bounds.min or encoded > bounds.max) continue;
            const index = try self.bucketIndex(encoded);
            if (self.counts.getPtr(index)) |count| {
                try self.increment(count);
            } else {
                if (self.counts.count() >= self.plan.options.max_buckets) return error.QueryTooComplex;
                try self.counts.put(self.allocator, index, .{ .docs = 1, .values = 1, .last = self.matched });
            }
        }
    }
    fn collectCompleteScalarFallback(self: *Collector, values: []const u64) !void {
        for (values) |encoded| {
            try self.document(true);
            try self.value(encoded);
        }
    }
    fn increment(self: *Collector, count: *Count) !void {
        count.values = std.math.add(u64, count.values, 1) catch return error.NumericOverflow;
        if (count.last != self.matched) {
            count.docs += 1;
            count.last = self.matched;
        }
    }
    fn charge(self: *Collector) !void {
        try execution_mod.charge(1);
        if (self.work >= self.plan.options.max_work) return error.QueryTooComplex;
        self.work += 1;
    }
    pub fn key(self: *const Collector, index: i128) !Key {
        return self.plan.key(index);
    }
    pub fn finish(self: *Collector) ![]const Bucket {
        return self.finishInto(self.allocator);
    }
    pub fn finishInto(self: *Collector, output_allocator: std.mem.Allocator) ![]const Bucket {
        var enumeration = try self.plan.enumerate(self.allocator, &self.counts);
        defer enumeration.deinit(self.allocator);
        var output: std.ArrayList(Bucket) = .empty;
        errdefer output.deinit(output_allocator);
        while (try enumeration.next(&self.counts, &self.work, self.plan.options.max_work)) |selected| {
            const count = self.counts.get(selected.index) orelse Count{};
            try output.append(output_allocator, .{ .key = selected.key, .doc_count = count.docs, .value_count = count.values });
        }
        return output.toOwnedSlice(output_allocator);
    }
};

test "numeric histogram exact signed floor duplicate docs and bounded empty buckets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = try Collector.init(arena.allocator(), .i64, .{ .interval = .{ .integer = .{ .width = 10 } }, .min_doc_count = 0 });
    try c.document(true);
    for ([_]i64{ -11, -1, -1, 20 }) |v| try c.value(@as(u64, @bitCast(v)) ^ (@as(u64, 1) << 63));
    try c.document(false);
    const buckets = try c.finish();
    try std.testing.expectEqual(@as(usize, 5), buckets.len);
    for (buckets, [_]i128{ -20, -10, 0, 10, 20 }, [_]u64{ 1, 1, 0, 0, 1 }, [_]u64{ 1, 2, 0, 0, 1 }) |bucket, key, docs, values| {
        try std.testing.expectEqual(key, bucket.key.integer);
        try std.testing.expectEqual(docs, bucket.doc_count);
        try std.testing.expectEqual(values, bucket.value_count);
    }
    var large = try Collector.init(arena.allocator(), .u64, .{ .interval = .{ .integer = .{ .width = 1 } } });
    try large.document(true);
    try large.value(std.math.maxInt(u64));
    try std.testing.expectEqual(@as(i128, std.math.maxInt(u64)), (try large.finish())[0].key.integer);
}

test "numeric histogram float offset and invalid width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = try Collector.init(a, .f64, .{ .interval = .{ .float = .{ .width = 0.5, .offset = 0.25 } } });
    try c.document(true);
    for ([_]f64{ -0.25, 0.25, 0.75 }) |v| {
        const bits: u64 = @bitCast(v);
        const sign = @as(u64, 1) << 63;
        try c.value(if (bits & sign != 0) ~bits else bits ^ sign);
    }
    const buckets = try c.finish();
    try std.testing.expectEqual(@as(usize, 3), buckets.len);
    try std.testing.expectEqual(@as(f64, -0.25), buckets[0].key.float);
    try std.testing.expectEqual(@as(f64, 0.75), buckets[2].key.float);
    try std.testing.expectError(error.InvalidQuery, Collector.init(a, .f64, .{ .interval = .{ .float = .{ .width = 0 } } }));
}

test "prepared histogram bucketing keeps checked immutable intervals without collector allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var interval: Interval = .{ .integer = .{ .width = 10 } };
    const prepared = try Bucketing.prepare(a, .i64, interval);
    interval.integer.width = 0;
    for ([_]i64{ -11, -1, 0, 20 }, [_]i128{ -20, -10, 0, 20 }) |number, expected| {
        const encoded = @as(u64, @bitCast(number)) ^ (@as(u64, 1) << 63);
        try std.testing.expectEqual(expected, (try prepared.key(try prepared.bucketIndex(encoded))).integer);
    }
    try std.testing.expectError(error.InvalidQuery, Bucketing.prepare(a, .i64, interval));
    try std.testing.expectError(error.InvalidQuery, Bucketing.prepare(a, .string, .{ .integer = .{ .width = 1 } }));
    try std.testing.expectError(error.InvalidQuery, Bucketing.prepare(a, .u64, .{ .calendar = .{ .unit = .day } }));
    const floating = try Bucketing.prepare(a, .f64, .{ .float = .{ .width = 0.5 } });
    try std.testing.expectError(error.CorruptFile, floating.bucketIndex(0));
    var empty: [0]u8 = .{};
    var no_storage = std.heap.FixedBufferAllocator.init(&empty);
    const collector = try Collector.init(no_storage.allocator(), .u64, .{ .interval = .{ .integer = .{ .width = 10 } } });
    try std.testing.expectEqual(@as(i128, 20), (try collector.key(try collector.bucketIndex(25))).integer);
}

test "numeric histogram extended empty bounds hard clipping and output limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options: Options = .{ .interval = .{ .integer = .{ .width = 10 } }, .min_doc_count = 0, .extended_bounds = .{ .min = 5, .max = 25 }, .hard_bounds = .{ .min = 5, .max = 25 } };
    var empty = try Collector.init(a, .u64, options);
    const empty_buckets = try empty.finish();
    try std.testing.expectEqual(@as(usize, 3), empty_buckets.len);
    try std.testing.expectEqual(@as(i128, 0), empty_buckets[0].key.integer);
    var c = try Collector.init(a, .u64, options);
    try c.document(true);
    for ([_]u64{ 4, 5, 25, 26 }) |v| try c.value(v);
    const buckets = try c.finish();
    try std.testing.expectEqual(@as(u64, 1), buckets[0].value_count);
    try std.testing.expectEqual(@as(u64, 0), buckets[1].value_count);
    try std.testing.expectEqual(@as(u64, 1), buckets[2].value_count);
    var limited = options;
    limited.max_buckets = 2;
    var huge = try Collector.init(a, .u64, limited);
    try std.testing.expectError(error.QueryTooComplex, huge.finish());
    var invalid = options;
    invalid.min_doc_count = 1;
    try std.testing.expectError(error.InvalidQuery, Collector.init(a, .u64, invalid));
}

test "FastDivU64 exactness across powers of two, primes, maxInt, and signed floor" {
    const divisors = [_]u64{ 1, 2, 3, 5, 7, 10, 16, 100, 10000, 65536, 1_000_000_007, (@as(u64, 1) << 63), (@as(u64, 1) << 63) + 1, std.math.maxInt(u64) - 1, std.math.maxInt(u64) };
    const u_vals = [_]u64{ 0, 1, 2, 3, 9, 10, 11, 9999, 10000, 10001, 296391, (@as(u64, 1) << 63) - 1, @as(u64, 1) << 63, std.math.maxInt(u64) - 1, std.math.maxInt(u64) };
    for (divisors) |d| {
        const fd = FastDivU64.init(d);
        for (u_vals) |n| {
            try std.testing.expectEqual(n / d, fd.div(n));
        }
        const i_vals = [_]i64{ std.math.minInt(i64), std.math.minInt(i64) + 1, -10001, -10000, -9999, -11, -10, -9, -1, 0, 1, 9, 10, 11, 10000, std.math.maxInt(i64) - 1, std.math.maxInt(i64) };
        for (i_vals) |x| {
            const expected: i128 = @divFloor(@as(i128, x), @as(i128, d));
            try std.testing.expectEqual(expected, fd.divFloorI64(x));
        }
    }
}
