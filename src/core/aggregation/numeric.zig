//! Scalar/multivalue numeric statistics; integer sums retain exact 128-bit precision.
const schema_mod = @import("../model/schema.zig");
const float_mod = @import("../values/float.zig");
const typed_mod = @import("../values/typed.zig");
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");
const Type = schema_mod.FieldType;
pub const Options = struct { extended: bool = false, max_bytes: usize = 32 * 1024 * 1024, max_work: usize = 10000000, cancelled: ?*const std.atomic.Value(bool) = null };
pub const Sum = union(enum) { unsigned: u128, signed: i128, float: f64 };
pub const Partial = struct {
    kind: Type,
    extended: bool = false,
    matched: u64 = 0,
    missing: u64 = 0,
    count: u64 = 0,
    min: ?u64 = null,
    max: ?u64 = null,
    unsigned_sum: u128 = 0,
    signed_sum: i128 = 0,
    float_sum: f128 = 0,
    correction: f128 = 0,
    mean: f128 = 0,
    m2: f128 = 0,
};
pub const Result = struct {
    matched_docs: u64,
    missing_docs: u64,
    count: u64,
    /// Sortable encodings preserve the exact source numeric min/max (including large integers).
    min_encoded: ?u64,
    max_encoded: ?u64,
    sum: Sum,
    average: ?f64,
    variance_population: ?f64 = null,
    variance_sample: ?f64 = null,
    stddev_population: ?f64 = null,
    stddev_sample: ?f64 = null,
};
pub const Collector = struct {
    kind: Type,
    extended: bool = false,
    mean: f128 = 0,
    m2: f128 = 0,
    max_work: usize,
    work: usize = 0,
    matched: u64 = 0,
    missing: u64 = 0,
    count: u64 = 0,
    min: ?u64 = null,
    max: ?u64 = null,
    unsigned_sum: u128 = 0,
    signed_sum: i128 = 0,
    float_sum: f128 = 0,
    correction: f128 = 0,
    pub fn document(self: *Collector, present: bool) !void {
        try self.charge();
        self.matched = std.math.add(u64, self.matched, 1) catch return error.NumericOverflow;
        if (!present) self.missing += 1;
    }
    pub fn value(self: *Collector, encoded: u64) !void {
        try self.charge();
        if (self.kind == .boolean and encoded > 1) return error.CorruptFile;
        self.count = std.math.add(u64, self.count, 1) catch return error.NumericOverflow;
        self.min = if (self.min) |v| @min(v, encoded) else encoded;
        self.max = if (self.max) |v| @max(v, encoded) else encoded;
        switch (self.kind) {
            .u64, .boolean => self.unsigned_sum = std.math.add(u128, self.unsigned_sum, encoded) catch return error.NumericOverflow,
            .i64, .date => self.signed_sum = std.math.add(i128, self.signed_sum, @as(i64, @bitCast(encoded ^ (@as(u64, 1) << 63)))) catch return error.NumericOverflow,
            .f64, .f32 => {
                const sign = @as(u64, 1) << 63;
                const number: f64 = @bitCast(if (encoded & sign != 0) encoded ^ sign else ~encoded);
                if (!float_mod.valid(encoded, self.kind == .f32)) return error.CorruptFile;
                const x: f128 = number;
                const next = self.float_sum + x;
                // Compensated sum handles large cancellation without f64 intermediate overflow.
                self.correction += if (@abs(self.float_sum) >= @abs(x)) (self.float_sum - next) + x else (x - next) + self.float_sum;
                self.float_sum = next;
            },
            else => return error.NotNumericField,
        }
        if (self.extended) {
            const x: f128 = switch (self.kind) {
                .u64, .boolean => @floatFromInt(encoded),
                .i64, .date => @floatFromInt(@as(i64, @bitCast(encoded ^ (@as(u64, 1) << 63)))),
                .f64, .f32 => @as(f64, @bitCast(if (encoded & (@as(u64, 1) << 63) != 0) encoded ^ (@as(u64, 1) << 63) else ~encoded)),
                else => unreachable,
            };
            const delta = x - self.mean;
            self.mean += delta / @as(f128, @floatFromInt(self.count));
            self.m2 += delta * (x - self.mean);
        }
    }
    /// Collect a batch of complete scalar documents (1 value per doc) with
    /// block-amortized work charging and hoisted field-type dispatch.
    /// Falls back to per-element accounting whenever a work/overflow boundary
    /// could trigger mid-block so exact budget failure semantics are preserved.
    pub fn collectCompleteBlock(self: *Collector, values: []const u64) !void {
        if (values.len == 0) return;
        const work_needed = std.math.mul(usize, values.len, 2) catch return self.collectCompleteScalarFallback(values);
        const can_batch = work_needed <= self.max_work -| self.work and
            self.matched <= std.math.maxInt(u64) - values.len and
            self.count <= std.math.maxInt(u64) - values.len;
        if (!can_batch) return self.collectCompleteScalarFallback(values);
        execution_mod.charge(work_needed) catch |err| {
            if (err == error.QueryTooComplex) return self.collectCompleteScalarFallback(values);
            return err;
        };
        if (self.extended or self.kind == .f64 or self.kind == .f32 or self.kind == .boolean) {
            // Validate float/boolean payloads before committing batch counts,
            // preserving exact error semantics without repeating TLS charge().
            if (self.kind == .boolean) {
                for (values) |encoded| if (encoded > 1) return error.CorruptFile;
            } else if (self.kind == .f64 or self.kind == .f32) {
                for (values) |encoded| if (!float_mod.valid(encoded, self.kind == .f32)) return error.CorruptFile;
            }
            self.work += work_needed;
            for (values) |encoded| {
                self.matched += 1;
                self.count += 1;
                self.min = if (self.min) |v| @min(v, encoded) else encoded;
                self.max = if (self.max) |v| @max(v, encoded) else encoded;
                switch (self.kind) {
                    .u64, .boolean => self.unsigned_sum = std.math.add(u128, self.unsigned_sum, encoded) catch return error.NumericOverflow,
                    .i64, .date => self.signed_sum = std.math.add(i128, self.signed_sum, @as(i64, @bitCast(encoded ^ (@as(u64, 1) << 63)))) catch return error.NumericOverflow,
                    .f64, .f32 => {
                        const sign = @as(u64, 1) << 63;
                        const number: f64 = @bitCast(if (encoded & sign != 0) encoded ^ sign else ~encoded);
                        const x: f128 = number;
                        const next = self.float_sum + x;
                        self.correction += if (@abs(self.float_sum) >= @abs(x)) (self.float_sum - next) + x else (x - next) + self.float_sum;
                        self.float_sum = next;
                    },
                    else => return error.NotNumericField,
                }
                if (self.extended) {
                    const x: f128 = switch (self.kind) {
                        .u64, .boolean => @floatFromInt(encoded),
                        .i64, .date => @floatFromInt(@as(i64, @bitCast(encoded ^ (@as(u64, 1) << 63)))),
                        .f64, .f32 => @as(f64, @bitCast(if (encoded & (@as(u64, 1) << 63) != 0) encoded ^ (@as(u64, 1) << 63) else ~encoded)),
                        else => unreachable,
                    };
                    const delta = x - self.mean;
                    self.mean += delta / @as(f128, @floatFromInt(self.count));
                    self.m2 += delta * (x - self.mean);
                }
            }
            return;
        }
        var lo = self.min orelse values[0];
        var hi = self.max orelse values[0];
        switch (self.kind) {
            .i64, .date => {
                var block_sum: i128 = 0;
                const sign = @as(u64, 1) << 63;
                for (values) |encoded| {
                    if (encoded < lo) lo = encoded;
                    if (encoded > hi) hi = encoded;
                    block_sum += @as(i64, @bitCast(encoded ^ sign));
                }
                self.signed_sum = std.math.add(i128, self.signed_sum, block_sum) catch return error.NumericOverflow;
            },
            .u64 => {
                var block_sum: u128 = 0;
                for (values) |encoded| {
                    if (encoded < lo) lo = encoded;
                    if (encoded > hi) hi = encoded;
                    block_sum += encoded;
                }
                self.unsigned_sum = std.math.add(u128, self.unsigned_sum, block_sum) catch return error.NumericOverflow;
            },
            else => return error.NotNumericField,
        }
        self.work += work_needed;
        self.matched += values.len;
        self.count += values.len;
        self.min = lo;
        self.max = hi;
    }
    fn collectCompleteScalarFallback(self: *Collector, values: []const u64) !void {
        for (values) |encoded| {
            try self.document(true);
            try self.value(encoded);
        }
    }
    /// Merge disjoint document contributions; caller owns partition/deduplication semantics.
    pub fn merge(self: *Collector, other: *const Collector) !void {
        if (self.kind != other.kind) return error.NotNumericField;
        if (self.extended != other.extended) return error.InvalidQuery;
        try self.charge();
        self.matched = std.math.add(u64, self.matched, other.matched) catch return error.NumericOverflow;
        self.missing = std.math.add(u64, self.missing, other.missing) catch return error.NumericOverflow;
        const combined = std.math.add(u64, self.count, other.count) catch return error.NumericOverflow;
        if (self.extended and other.count > 0) {
            if (self.count == 0) {
                self.mean = other.mean;
                self.m2 = other.m2;
            } else {
                const delta = other.mean - self.mean;
                const right: f128 = @floatFromInt(other.count);
                const all: f128 = @floatFromInt(combined);
                self.m2 += other.m2 + delta * delta * @as(f128, @floatFromInt(self.count)) * right / all;
                self.mean += delta * right / all;
            }
        }
        self.count = combined;
        if (other.min) |v| self.min = if (self.min) |current| @min(current, v) else v;
        if (other.max) |v| self.max = if (self.max) |current| @max(current, v) else v;
        self.unsigned_sum = std.math.add(u128, self.unsigned_sum, other.unsigned_sum) catch return error.NumericOverflow;
        self.signed_sum = std.math.add(i128, self.signed_sum, other.signed_sum) catch return error.NumericOverflow;
        for ([_]f128{ other.float_sum, other.correction }) |x| {
            const next = self.float_sum + x;
            self.correction += if (@abs(self.float_sum) >= @abs(x)) (self.float_sum - next) + x else (x - next) + self.float_sum;
            self.float_sum = next;
        }
    }
    pub fn exportPartial(self: *const Collector) Partial {
        return .{
            .kind = self.kind,
            .extended = self.extended,
            .matched = self.matched,
            .missing = self.missing,
            .count = self.count,
            .min = self.min,
            .max = self.max,
            .unsigned_sum = self.unsigned_sum,
            .signed_sum = self.signed_sum,
            .float_sum = self.float_sum,
            .correction = self.correction,
            .mean = self.mean,
            .m2 = self.m2,
        };
    }
    pub fn fromPartial(partial: Partial, max_work: usize) !Collector {
        if (!partial.kind.isNumeric()) return error.NotNumericField;
        if (partial.missing > partial.matched) return error.InvalidQuery;
        if (!std.math.isFinite(partial.float_sum) or !std.math.isFinite(partial.correction) or !std.math.isFinite(partial.float_sum + partial.correction)) return error.InvalidQuery;
        if (!std.math.isFinite(partial.mean) or !std.math.isFinite(partial.m2) or partial.m2 < 0) return error.InvalidQuery;
        if (partial.count == 0) {
            if (partial.min != null or partial.max != null) return error.InvalidQuery;
        } else {
            const lo = partial.min orelse return error.InvalidQuery;
            const hi = partial.max orelse return error.InvalidQuery;
            if (!typed_mod.validNumericEncoding(partial.kind, lo) or !typed_mod.validNumericEncoding(partial.kind, hi) or lo > hi) return error.InvalidQuery;
        }
        return .{
            .kind = partial.kind,
            .extended = partial.extended,
            .mean = partial.mean,
            .m2 = partial.m2,
            .max_work = max_work,
            .matched = partial.matched,
            .missing = partial.missing,
            .count = partial.count,
            .min = partial.min,
            .max = partial.max,
            .unsigned_sum = partial.unsigned_sum,
            .signed_sum = partial.signed_sum,
            .float_sum = partial.float_sum,
            .correction = partial.correction,
        };
    }
    fn charge(self: *Collector) !void {
        try execution_mod.charge(1);
        if (self.work >= self.max_work) return error.QueryTooComplex;
        self.work += 1;
    }
    pub fn finish(self: *const Collector) !Result {
        const total: f128 = switch (self.kind) {
            .u64, .boolean => @floatFromInt(self.unsigned_sum),
            .i64, .date => @floatFromInt(self.signed_sum),
            .f64, .f32 => self.float_sum + self.correction,
            else => return error.NotNumericField,
        };
        const sum: Sum = switch (self.kind) {
            .u64, .boolean => .{ .unsigned = self.unsigned_sum },
            .i64, .date => .{ .signed = self.signed_sum },
            .f64, .f32 => blk: {
                const v: f64 = @floatCast(total);
                if (!std.math.isFinite(v)) return error.NumericOverflow;
                break :blk .{ .float = v };
            },
            else => unreachable,
        };
        var result: Result = .{ .matched_docs = self.matched, .missing_docs = self.missing, .count = self.count, .min_encoded = self.min, .max_encoded = self.max, .sum = sum, .average = if (self.count == 0) null else @floatCast(total / @as(f128, @floatFromInt(self.count))) };
        if (self.extended and self.count > 0) {
            const population = @max(@as(f128, 0), self.m2) / @as(f128, @floatFromInt(self.count));
            result.variance_population = try finite(population);
            result.stddev_population = try finite(@sqrt(population));
            if (self.count > 1) {
                const sample = @max(@as(f128, 0), self.m2) / @as(f128, @floatFromInt(self.count - 1));
                result.variance_sample = try finite(sample);
                result.stddev_sample = try finite(@sqrt(sample));
            }
        }
        return result;
    }
    fn finite(number: f128) !f64 {
        const result: f64 = @floatCast(number);
        if (!std.math.isFinite(result)) return error.NumericOverflow;
        return result;
    }
};
test "numeric statistics exact integers cancellation and limits" {
    var ints = Collector{ .kind = .u64, .max_work = 10 };
    try ints.document(true);
    try ints.value(std.math.maxInt(u64));
    try ints.value(std.math.maxInt(u64));
    try ints.document(false);
    const result = try ints.finish();
    try std.testing.expectEqual(@as(u128, std.math.maxInt(u64)) * 2, result.sum.unsigned);
    try std.testing.expectEqual(@as(u64, 1), result.missing_docs);
    const encode = struct {
        fn run(x: f64) u64 {
            const bits: u64 = @bitCast(x);
            const sign = @as(u64, 1) << 63;
            return if (bits & sign != 0) ~bits else bits ^ sign;
        }
    }.run;
    var floats = Collector{ .kind = .f64, .max_work = 10 };
    for ([_]f64{ 1e300, 1, -1e300 }) |x| try floats.value(encode(x));
    try std.testing.expectEqual(@as(f64, 1), (try floats.finish()).sum.float);
    var limited = Collector{ .kind = .u64, .max_work = 0 };
    try std.testing.expectError(error.QueryTooComplex, limited.document(true));
}

test "numeric statistics extended stable variance and partition merge" {
    var left = Collector{ .kind = .u64, .max_work = 100, .extended = true };
    var right = left;
    var all = left;
    const base: u64 = 18000000000000000000;
    for ([_]u64{ base, base + 2, base + 4, base + 6 }, 0..) |v, i| {
        try all.value(v);
        if (i < 2) try left.value(v) else try right.value(v);
    }
    try left.merge(&right);
    const result = try left.finish();
    try std.testing.expectEqual(@as(f64, 5), result.variance_population.?);
    try std.testing.expectApproxEqAbs(@as(f64, 20.0 / 3.0), result.variance_sample.?, 1e-12);
    try std.testing.expectEqualDeep(try all.finish(), result);
    var one = Collector{ .kind = .u64, .max_work = 10, .extended = true };
    try std.testing.expect((try one.finish()).variance_population == null);
    try one.value(1);
    try std.testing.expectEqual(@as(f64, 0), (try one.finish()).variance_population.?);
    try std.testing.expect((try one.finish()).variance_sample == null);
}
