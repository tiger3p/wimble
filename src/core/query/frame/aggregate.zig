//! Typed partial aggregates. Numeric precision is independent of native sort encoding.
const std = @import("std");
const values = @import("../../values/local.zig");
const model = @import("model.zig");
const execution = @import("../../runtime/execution.zig");
const hll = @import("hll.zig");
const A = std.mem.Allocator;
const Scalar = values.Scalar;
pub const max_buckets: usize = 100_000;
pub const Sum = union(enum) { unsigned: u128, signed: i128, real: f128 };
pub const Bucket = struct { value: Scalar, documents: u64 };
pub const Result = struct {
    documents: u64,
    missing: u64,
    count: u64,
    min: ?Scalar,
    max: ?Scalar,
    sum: ?Sum,
    average: ?f128,
    terms: []const Bucket,
    cardinality: ?u64 = null,
    hll_registers: []const u8 = &.{},
};
const Hash = struct {
    pub fn hash(_: Hash, value: Scalar) u64 {
        var h = std.hash.Wyhash.init(@backingInt(std.meta.activeTag(value)));
        switch (value) {
            .bytes => |s| h.update(s),
            .unsigned => |n| h.update(std.mem.asBytes(&n)),
            .signed => |n| h.update(std.mem.asBytes(&n)),
            .real => |n| {
                const normalized: f128 = if (n == 0) 0 else n;
                h.update(std.mem.asBytes(&normalized));
            },
            .boolean => |n| h.update(&.{@intFromBool(n)}),
        }
        return h.final();
    }
    pub fn eql(_: Hash, left: Scalar, right: Scalar) bool {
        return values.compare(left, right) == .eq;
    }
};
pub const State = struct {
    allocator: A,
    kind: @FieldType(model.ValueAggregate, "kind"),
    type: values.Type,
    interval: ?f64 = null,
    offset: f64 = 0.0,
    precision: u8 = hll.default_precision,
    documents: u64 = 0,
    missing: u64 = 0,
    count: u64 = 0,
    min: ?Scalar = null,
    max: ?Scalar = null,
    unsigned: u128 = 0,
    signed: i128 = 0,
    real: f128 = 0,
    correction: f128 = 0,
    terms: std.HashMapUnmanaged(Scalar, u64, Hash, 80) = .empty,
    hll_state: hll.State = .{},
    pub fn deinit(self: *State) void {
        if (self.min) |v| free(self.allocator, v);
        if (self.max) |v| free(self.allocator, v);
        var iterator = self.terms.keyIterator();
        while (iterator.next()) |key| free(self.allocator, key.*);
        self.terms.deinit(self.allocator);
        self.hll_state.deinit(self.allocator);
    }
    fn bucketScalar(self: *const State, value: Scalar) !Scalar {
        switch (self.kind) {
            .histogram => {
                const iv = self.interval orelse return error.InvalidQuery;
                if (self.offset == 0.0 and iv >= 1.0 and iv <= 4503599627370496.0 and @trunc(iv) == iv) {
                    const iv_i64: i64 = @intFromFloat(iv);
                    switch (value) {
                        .signed => |s| if (s >= std.math.minInt(i64) and s <= std.math.maxInt(i64)) {
                            const q = @divFloor(@as(i64, @intCast(s)), iv_i64);
                            const prod: i128 = @as(i128, q) * @as(i128, iv_i64);
                            const key_f64: f64 = @floatFromInt(prod);
                            return .{ .real = if (key_f64 == 0) 0 else key_f64 };
                        },
                        .unsigned => |u| if (u <= std.math.maxInt(i64)) {
                            const q = @divFloor(@as(i64, @intCast(u)), iv_i64);
                            const prod: i128 = @as(i128, q) * @as(i128, iv_i64);
                            const key_f64: f64 = @floatFromInt(prod);
                            return .{ .real = if (key_f64 == 0) 0 else key_f64 };
                        },
                        else => {},
                    }
                }
                const n = try value.number();
                const q = @floor((n - @as(f128, self.offset)) / @as(f128, iv));
                if (!std.math.isFinite(q)) return error.NumericOverflow;
                const key_f64: f64 = @floatCast(q * @as(f128, iv) + @as(f128, self.offset));
                if (!std.math.isFinite(key_f64)) return error.NumericOverflow;
                return .{ .real = if (key_f64 == 0) 0 else key_f64 };
            },
            .date_histogram => {
                const iv_f = self.interval orelse return error.InvalidQuery;
                const iv: i128 = @intFromFloat(iv_f);
                const off: i128 = @intFromFloat(self.offset);
                const val_i: i128 = switch (value) {
                    .signed => |n| n,
                    .unsigned => |n| @intCast(n),
                    else => return error.NotNumericField,
                };
                const diff = std.math.sub(i128, val_i, off) catch return error.NumericOverflow;
                const q = @divFloor(diff, iv);
                const prod = std.math.mul(i128, q, iv) catch return error.NumericOverflow;
                const key_i = std.math.add(i128, prod, off) catch return error.NumericOverflow;
                return .{ .signed = key_i };
            },
            else => return value,
        }
    }
    pub fn document(self: *State, row: values.Row, scratch: A) !void {
        self.documents = try std.math.add(u64, self.documents, 1);
        if (row.values.len == 0) self.missing += 1;
        var seen: std.HashMapUnmanaged(Scalar, void, Hash, 80) = .empty;
        defer seen.deinit(scratch);
        const dedup_row = row.values.len > 1;
        for (row.values) |value| {
            try execution.charge(1 + if (value == .bytes) value.bytes.len else @as(usize, 0));
            self.count = try std.math.add(u64, self.count, 1);
            if (self.kind == .count) continue;
            if (self.kind == .cardinality) {
                self.hll_state.precision = self.precision;
                try self.hll_state.add(self.allocator, value);
                continue;
            }
            if (self.kind == .terms or self.kind == .histogram or self.kind == .date_histogram) {
                const key = try self.bucketScalar(value);
                if (dedup_row) {
                    const duplicate = try seen.getOrPut(scratch, key);
                    if (duplicate.found_existing) continue;
                }
                const entry = try self.terms.getOrPut(self.allocator, key);
                if (!entry.found_existing) {
                    if ((self.kind == .histogram or self.kind == .date_histogram) and self.terms.count() > max_buckets) {
                        _ = self.terms.remove(key);
                        return error.QueryTooComplex;
                    }
                    // Remove the provisional borrowed key if the owned copy fails.
                    const copy = key.clone(self.allocator) catch |err| {
                        _ = self.terms.remove(key);
                        return err;
                    };
                    entry.key_ptr.* = copy;
                    entry.value_ptr.* = 0;
                }
                entry.value_ptr.* = try std.math.add(u64, entry.value_ptr.*, 1);
                continue;
            }
            if (self.min == null or values.compare(value, self.min.?) == .lt) try replace(self.allocator, &self.min, value);
            if (self.max == null or values.compare(value, self.max.?) == .gt) try replace(self.allocator, &self.max, value);
            if (self.kind == .sum or self.kind == .avg) switch (value) {
                .unsigned => |n| self.unsigned = std.math.add(u128, self.unsigned, n) catch return error.NumericOverflow,
                .boolean => |n| self.unsigned = std.math.add(u128, self.unsigned, @intFromBool(n)) catch return error.NumericOverflow,
                .signed => |n| self.signed = std.math.add(i128, self.signed, n) catch return error.NumericOverflow,
                .real => |n| {
                    const next = self.real + n;
                    self.correction += if (@abs(self.real) >= @abs(n)) (self.real - next) + n else (n - next) + self.real;
                    self.real = next;
                    if (!std.math.isFinite(next) or !std.math.isFinite(self.correction)) return error.NumericOverflow;
                },
                else => return error.NotNumericField,
            };
        }
    }
    pub fn finish(self: *const State, a: A) !Result {
        const numeric = self.kind == .sum or self.kind == .avg;
        const sum: ?Sum = if (!numeric) null else switch (self.type.kind) {
            .u64, .boolean => .{ .unsigned = self.unsigned },
            .i64, .date, .integer => .{ .signed = self.signed },
            .f32, .f64, .real => .{ .real = self.real + self.correction },
            else => return error.NotNumericField,
        };
        const average: ?f128 = if (self.kind != .avg or self.count == 0) null else switch (sum.?) {
            .unsigned => |n| @as(f128, @floatFromInt(n)) / @as(f128, @floatFromInt(self.count)),
            .signed => |n| @as(f128, @floatFromInt(n)) / @as(f128, @floatFromInt(self.count)),
            .real => |n| n / @as(f128, @floatFromInt(self.count)),
        };
        if (sum) |total| if (total == .real and !std.math.isFinite(total.real)) return error.NumericOverflow;
        const buckets = try a.alloc(Bucket, self.terms.count());
        var iterator = self.terms.iterator();
        var i: usize = 0;
        while (iterator.next()) |entry| : (i += 1) buckets[i] = .{ .value = try entry.key_ptr.clone(a), .documents = entry.value_ptr.* };
        try @import("../../values/selection.zig").sortBy(Bucket, buckets, model.Budget{}, struct {
            fn less(budget: model.Budget, left: Bucket, right: Bucket) !bool {
                try budget.charge(1);
                return values.compare(left.value, right.value) == .lt;
            }
        }.less);
        const cardinality: ?u64 = if (self.kind == .cardinality) self.hll_state.estimate() else null;
        const hll_registers: []const u8 = if (self.kind == .cardinality) try self.hll_state.cloneRegisters(a) else &.{};
        return .{
            .documents = self.documents,
            .missing = self.missing,
            .count = self.count,
            .min = if (self.min) |v| try v.clone(a) else null,
            .max = if (self.max) |v| try v.clone(a) else null,
            .sum = sum,
            .average = average,
            .terms = buckets,
            .cardinality = cardinality,
            .hll_registers = hll_registers,
        };
    }
};
fn free(a: A, value: Scalar) void {
    if (value == .bytes) a.free(value.bytes);
}
fn replace(a: A, dst: *?Scalar, value: Scalar) !void {
    const copy = try value.clone(a);
    if (dst.*) |old| free(a, old);
    dst.* = copy;
}
