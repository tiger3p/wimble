//! Raw little-endian f32 row arithmetic. Storage, validation policy and score
//! conventions belong to callers; this kernel neither allocates nor owns rows.
const std = @import("std");
const builtin = @import("builtin");

pub const Metric = enum(u8) { cosine, dot, l2, manhattan };
/// Canonical persisted/query norm: promote f32 values before calling add, in
/// dimension order. No reassociation is allowed in this format definition.
pub const SquaredNorm = struct {
    value: f64 = 0,
    pub inline fn add(self: *SquaredNorm, value: f64) void {
        self.value += value * value;
    }
};
pub const Sums = struct {
    dot: f64 = 0,
    squared_norm: f64 = 0,
    squared_distance: f64 = 0,
    absolute_distance: f64 = 0,
    finite: bool = true,
};

pub const NavigationSums = struct {
    primary: f32 = 0,
    squared_norm: f32 = 0,
    finite: bool = true,
};

pub inline fn cosineScore(dot: f64, query_norm: f64, doc_norm: f64) f64 {
    const product_norm = query_norm * doc_norm;
    const denom = if (product_norm > 0 and std.math.isFinite(product_norm))
        @sqrt(product_norm)
    else
        @sqrt(query_norm) * @sqrt(doc_norm);
    if (denom == 0 or !std.math.isFinite(denom)) return 0;
    return std.math.clamp(dot / denom, -1, 1);
}

const NavRhs = enum { query, raw_bytes, aligned_f32 };

inline fn metricTerm(comptime metric: Metric, a: anytype, b: anytype) @TypeOf(a) {
    return switch (metric) {
        .cosine, .dot => a * b,
        .l2 => blk: {
            const d = a - b;
            break :blk d * d;
        },
        .manhattan => @abs(a - b),
    };
}

inline fn loadLeWords(comptime Int: type, comptime lanes: comptime_int, words: anytype, offset: usize) @Vector(lanes, Int) {
    const V = @Vector(lanes, Int);
    var bits: V = words[offset..][0..lanes].*;
    if (builtin.cpu.arch.endian() == .big) bits = @byteSwap(bits);
    return bits;
}

inline fn f32NavKernel(
    comptime metric: Metric,
    comptime check_finite: bool,
    comptime rhs_kind: NavRhs,
    lhs: if (rhs_kind == .aligned_f32) []align(64) const f32 else []const u8,
    rhs: if (rhs_kind == .aligned_f32) []align(64) const f32 else if (rhs_kind == .query) []const f32 else []const u8,
) NavigationSums {
    const count = if (rhs_kind == .aligned_f32) lhs.len else lhs.len / 4;
    if (rhs_kind == .aligned_f32) {
        std.debug.assert(lhs.len == rhs.len and lhs.len % 16 == 0);
    } else if (rhs_kind == .query) {
        std.debug.assert(lhs.len / 4 == rhs.len and lhs.len % 4 == 0);
    } else {
        std.debug.assert(lhs.len == rhs.len and lhs.len % 4 == 0);
    }
    const wa = if (rhs_kind == .aligned_f32) lhs else std.mem.bytesAsSlice(u32, lhs);
    const wb = if (rhs_kind == .raw_bytes) std.mem.bytesAsSlice(u32, rhs) else rhs;
    const F = @Vector(4, f32);
    const U = @Vector(4, u32);
    const exponent: U = @splat(0x7f800000);
    var invalid = [4]@Vector(4, bool){ @splat(false), @splat(false), @splat(false), @splat(false) };
    var primary = [4]F{ @splat(0), @splat(0), @splat(0), @splat(0) };
    var norm = [4]F{ @splat(0), @splat(0), @splat(0), @splat(0) };
    var i: usize = 0;
    while (count - i >= 16) : (i += 16) {
        inline for (0..4) |k| {
            const off = i + k * 4;
            const va: F = if (rhs_kind == .aligned_f32) wa[off..][0..4].* else blk: {
                const bits = loadLeWords(u32, 4, wa, off);
                if (check_finite) invalid[k] |= (bits & exponent) == exponent;
                break :blk @bitCast(bits);
            };
            const vb: F = if (rhs_kind == .raw_bytes)
                @bitCast(loadLeWords(u32, 4, wb, off))
            else
                wb[off..][0..4].*;
            switch (metric) {
                .dot, .cosine => primary[k] = @mulAdd(F, va, vb, primary[k]),
                .l2 => {
                    const d = va - vb;
                    primary[k] = @mulAdd(F, d, d, primary[k]);
                },
                .manhattan => primary[k] += @abs(va - vb),
            }
            if (check_finite and metric == .cosine) norm[k] = @mulAdd(F, va, va, norm[k]);
        }
    }
    var primary_acc: F = (primary[0] + primary[1]) + (primary[2] + primary[3]);
    if (rhs_kind == .aligned_f32) {
        return .{ .primary = @reduce(.Add, primary_acc) };
    }
    var norm_acc: F = (norm[0] + norm[1]) + (norm[2] + norm[3]);
    var invalid_acc: @Vector(4, bool) = (invalid[0] | invalid[1]) | (invalid[2] | invalid[3]);
    while (count - i >= 4) : (i += 4) {
        const bits = loadLeWords(u32, 4, wa, i);
        if (check_finite) invalid_acc |= (bits & exponent) == exponent;
        const va: F = @bitCast(bits);
        const vb: F = if (rhs_kind == .raw_bytes)
            @bitCast(loadLeWords(u32, 4, wb, i))
        else
            wb[i..][0..4].*;
        switch (metric) {
            .dot, .cosine => primary_acc = @mulAdd(F, va, vb, primary_acc),
            .l2 => {
                const d = va - vb;
                primary_acc = @mulAdd(F, d, d, primary_acc);
            },
            .manhattan => primary_acc += @abs(va - vb),
        }
        if (check_finite and metric == .cosine) norm_acc = @mulAdd(F, va, va, norm_acc);
    }
    var first = @reduce(.Add, primary_acc);
    var second = @reduce(.Add, norm_acc);
    var finite = if (check_finite) !@reduce(.Or, invalid_acc) else true;
    for (wa[i..], wb[i..]) |raw_a, raw_b| {
        const bits_a = if (builtin.cpu.arch.endian() == .big) @byteSwap(raw_a) else raw_a;
        if (check_finite) finite = finite and bits_a & 0x7f800000 != 0x7f800000;
        const va: f32 = @bitCast(bits_a);
        const vb: f32 = if (rhs_kind == .raw_bytes)
            @bitCast(if (builtin.cpu.arch.endian() == .big) @byteSwap(raw_b) else raw_b)
        else
            raw_b;
        first += metricTerm(metric, va, vb);
        if (check_finite and metric == .cosine) second += va * va;
    }
    return .{ .primary = first, .squared_norm = second, .finite = finite };
}

inline fn floatRawKernel(
    comptime FloatT: type,
    comptime metric: Metric,
    comptime check_finite: bool,
    comptime rhs_is_query: bool,
    row_a: []const u8,
    rhs: if (rhs_is_query) []const f32 else []const u8,
) Sums {
    const IntT = if (FloatT == f32) u32 else u16;
    const elem_bytes = @sizeOf(IntT);
    const exp_bits: IntT = if (FloatT == f32) 0x7f800000 else 0x7c00;
    const count = row_a.len / elem_bytes;
    if (rhs_is_query) {
        std.debug.assert(count == rhs.len and row_a.len % elem_bytes == 0);
    } else {
        std.debug.assert(row_a.len == rhs.len and row_a.len % elem_bytes == 0);
    }
    const wa = std.mem.bytesAsSlice(IntT, row_a);
    const wb = if (rhs_is_query) rhs else std.mem.bytesAsSlice(IntT, rhs);
    const D = @Vector(4, f64);
    const FV = @Vector(4, FloatT);
    const UV = @Vector(4, IntT);
    const exp_mask: UV = @splat(exp_bits);
    var invalid: @Vector(4, bool) = @splat(false);
    var cosine_dot: D = @splat(0);
    var cosine_norm: SquaredNorm = .{};
    var sum: f64 = 0;
    var i: usize = 0;
    if (FloatT == f32 and rhs_is_query and metric == .cosine and !check_finite) {
        // 4x4-wide f64 SIMD saturates NEON/AVX FMA pipelines while preserving
        // full 53-bit f64 precision on immutable validated rows.
        var dots = [4]D{ @splat(0), @splat(0), @splat(0), @splat(0) };
        while (count - i >= 16) : (i += 16) {
            inline for (0..4) |k| {
                const off = i + k * 4;
                const va: D = @floatCast(@as(FV, @bitCast(loadLeWords(IntT, 4, wa, off))));
                const vb: D = @floatCast(@as(@Vector(4, f32), wb[off..][0..4].*));
                dots[k] += va * vb;
            }
        }
        cosine_dot = (dots[0] + dots[1]) + (dots[2] + dots[3]);
    }
    while (count - i >= 4) : (i += 4) {
        const bits_a = loadLeWords(IntT, 4, wa, i);
        if (check_finite) invalid |= (bits_a & exp_mask) == exp_mask;
        const va: D = @floatCast(@as(FV, @bitCast(bits_a)));
        const vb: D = if (rhs_is_query)
            @floatCast(@as(@Vector(4, f32), wb[i..][0..4].*))
        else
            @floatCast(@as(FV, @bitCast(loadLeWords(IntT, 4, wb, i))));
        if (metric == .cosine or !rhs_is_query) {
            cosine_dot += metricTerm(metric, va, vb);
            if (check_finite and metric == .cosine) inline for (0..4) |lane| cosine_norm.add(va[lane]);
        } else {
            const products = metricTerm(metric, va, vb);
            inline for (0..4) |lane| sum += products[lane];
        }
    }
    var primary = if (metric == .cosine or !rhs_is_query) @reduce(.Add, cosine_dot) else sum;
    var finite = if (check_finite) !@reduce(.Or, invalid) else true;
    for (wa[i..], wb[i..]) |raw_a, raw_b| {
        const bits_a = if (builtin.cpu.arch.endian() == .big) @byteSwap(raw_a) else raw_a;
        if (check_finite) finite = finite and bits_a & exp_bits != exp_bits;
        const va: f64 = @as(FloatT, @bitCast(bits_a));
        const vb: f64 = if (rhs_is_query)
            raw_b
        else
            @as(FloatT, @bitCast(if (builtin.cpu.arch.endian() == .big) @byteSwap(raw_b) else raw_b));
        primary += metricTerm(metric, va, vb);
        if (check_finite and metric == .cosine) cosine_norm.add(va);
    }
    return switch (metric) {
        .cosine => .{ .dot = primary, .squared_norm = cosine_norm.value, .finite = finite },
        .dot => .{ .dot = primary, .finite = finite },
        .l2 => .{ .squared_distance = primary, .finite = finite },
        .manhattan => .{ .absolute_distance = primary, .finite = finite },
    };
}

inline fn u8Kernel(comptime metric: Metric, comptime rhs_is_query: bool, row_a: []const u8, rhs: if (rhs_is_query) []const f32 else []const u8) Sums {
    std.debug.assert(row_a.len == rhs.len);
    const lanes = 16;
    const Bytes = @Vector(lanes, u8);
    const Floats = @Vector(lanes, f32);
    const Integers = @Vector(lanes, u32);
    const zero: Floats = @splat(0);
    const max_u8: Floats = @splat(255);
    var primary: Integers = @splat(0);
    var secondary: Integers = @splat(0);
    var i: usize = 0;
    while (row_a.len - i >= lanes) : (i += lanes) {
        const va: Integers = @intCast(@as(Bytes, row_a[i..][0..lanes].*));
        const vb: Integers = if (rhs_is_query)
            @intFromFloat(@min(@max(@as(Floats, rhs[i..][0..lanes].*), zero), max_u8))
        else
            @intCast(@as(Bytes, rhs[i..][0..lanes].*));
        if (metric == .dot or metric == .cosine) {
            primary += va * vb;
            if (rhs_is_query and metric == .cosine) secondary += va * va;
        } else {
            const diff = @max(va, vb) - @min(va, vb);
            primary += if (metric == .l2) diff * diff else diff;
        }
    }
    var first: u32 = @reduce(.Add, primary);
    var second: u32 = @reduce(.Add, secondary);
    for (row_a[i..], rhs[i..]) |raw_a, raw_b| {
        const va: u32 = raw_a;
        const vb: u32 = if (rhs_is_query) @intFromFloat(std.math.clamp(raw_b, 0, 255)) else raw_b;
        if (metric == .dot or metric == .cosine) {
            first += va * vb;
            if (rhs_is_query and metric == .cosine) second += va * va;
        } else {
            const diff = @max(va, vb) - @min(va, vb);
            first += if (metric == .l2) diff * diff else diff;
        }
    }
    const sum: f64 = @floatFromInt(first);
    return switch (metric) {
        .cosine => .{ .dot = sum, .squared_norm = @floatFromInt(second) },
        .dot => .{ .dot = sum },
        .l2 => .{ .squared_distance = sum },
        .manhattan => .{ .absolute_distance = sum },
    };
}

/// ANN traversal only. Final candidates are rescored by the canonical f64
/// kernel, while navigation follows the f32 metric used by the stored vectors
/// and competing HNSW implementations. Four lanes match the native NEON
/// reduction width without changing the exact score or tie contract.
pub fn navigation(comptime metric: Metric, comptime check_finite: bool, row: []const u8, query: []const f32) NavigationSums {
    return f32NavKernel(metric, check_finite, .query, row, query);
}

/// Row-to-row f32 SIMD kernel for HNSW graph construction over validated finite
/// little-endian f32 vector rows. Uses 4x4-wide accumulators to saturate NEON/AVX
/// FMA pipes; callers fall back to `rawRows` (f64 SIMD) if the f32 sum overflows.
pub fn navigationRows(comptime metric: Metric, row_a: []const u8, row_b: []const u8) f32 {
    return f32NavKernel(metric, false, .raw_bytes, row_a, row_b).primary;
}

/// 64-byte-aligned native-endian f32 row-to-row kernel for HNSW construction.
/// `row_a.len == row_b.len` must be a multiple of 16 with zero-padded tail.
pub fn navigationAligned(comptime metric: Metric, row_a: []align(64) const f32, row_b: []align(64) const f32) f32 {
    return f32NavKernel(metric, false, .aligned_f32, row_a, row_b).primary;
}

/// Exact f64 SIMD row-to-row fallback for extreme f32 vectors whose f32 sum overflows.
pub fn rawRows(comptime metric: Metric, row_a: []const u8, row_b: []const u8) f64 {
    const s = floatRawKernel(f32, metric, false, false, row_a, row_b);
    return switch (metric) {
        .cosine, .dot => s.dot,
        .l2 => s.squared_distance,
        .manhattan => s.absolute_distance,
    };
}

/// Vectorized row-to-row kernel for stored little-endian f16 rows.
pub fn rawRows16(comptime metric: Metric, row_a: []const u8, row_b: []const u8) f64 {
    const s = floatRawKernel(f16, metric, false, false, row_a, row_b);
    return switch (metric) {
        .cosine, .dot => s.dot,
        .l2 => s.squared_distance,
        .manhattan => s.absolute_distance,
    };
}

/// Exact integer SIMD row-to-row kernel for stored uint8 rows (fits u32 up to 4096 dims).
pub fn rawRows8(comptime metric: Metric, row_a: []const u8, row_b: []const u8) f64 {
    const s = u8Kernel(metric, false, row_a, row_b);
    return switch (metric) {
        .cosine, .dot => s.dot,
        .l2 => s.squared_distance,
        .manhattan => s.absolute_distance,
    };
}

/// Register-tiled f32 SIMD dot-product micro-kernel for multi-vector MaxSim rescoring.
/// Computes `D` document rows against `Q` query rows in a single pass over the document
/// bytes (`FloatT` = `f32` or `f16`), reusing loaded query/document vectors across the
/// tile to saturate NEON/SSE/AVX FMA pipelines with zero heap allocation.
/// Callers check `std.math.isFinite` on outputs and fall back to canonical `f64`
/// `raw`/`raw16` on any extreme finite `f32` overflow or corrupt `NaN`/`Inf`.
pub inline fn dotTileFloat(
    comptime FloatT: type,
    comptime Q: usize,
    comptime D: usize,
    dims: usize,
    doc_rows: [D][]const u8,
    queries: [Q][*]const f32,
) [D][Q]f32 {
    const IntT = if (FloatT == f32) u32 else u16;
    const F = @Vector(4, f32);
    const FV = @Vector(4, FloatT);
    var acc: [D][Q]F = @splat(@splat(@splat(0)));
    var wa: [D][]align(1) const IntT = undefined;
    inline for (0..D) |r| {
        wa[r] = std.mem.bytesAsSlice(IntT, doc_rows[r]);
    }
    var i: usize = 0;
    while (dims - i >= 4) : (i += 4) {
        var qv: [Q]F = undefined;
        inline for (0..Q) |q| {
            qv[q] = queries[q][i..][0..4].*;
        }
        inline for (0..D) |r| {
            const raw_d: FV = @bitCast(loadLeWords(IntT, 4, wa[r], i));
            const dv: F = if (FloatT == f32) raw_d else @floatCast(raw_d);
            inline for (0..Q) |q| {
                acc[r][q] = @mulAdd(F, dv, qv[q], acc[r][q]);
            }
        }
    }
    var out: [D][Q]f32 = undefined;
    inline for (0..D) |r| {
        inline for (0..Q) |q| {
            out[r][q] = @reduce(.Add, acc[r][q]);
        }
    }
    while (i < dims) : (i += 1) {
        inline for (0..D) |r| {
            const bits = wa[r][i];
            const raw_d: FloatT = @bitCast(if (builtin.cpu.arch.endian() == .big) @byteSwap(bits) else bits);
            const dv: f32 = if (FloatT == f32) raw_d else @floatCast(raw_d);
            inline for (0..Q) |q| {
                out[r][q] = @mulAdd(f32, dv, queries[q][i], out[r][q]);
            }
        }
    }
    return out;
}

test "navigation kernel preserves f32 lanes tails and finite checks" {
    const stored = [_]f32{ 1, -2, 3, 4, -5, 6, 7, -8, 9 };
    const requested = [_]f32{ 9, 8, -7, 6, 5, -4, 3, 2, -1 };
    const row = std.mem.sliceAsBytes(&stored);
    var dot: f32 = 0;
    var l2: f32 = 0;
    for (stored, requested) |value, query| {
        dot += value * query;
        const difference = value - query;
        l2 += difference * difference;
    }
    try std.testing.expectEqual(dot, navigation(.dot, true, row, &requested).primary);
    try std.testing.expectEqual(l2, navigation(.l2, true, row, &requested).primary);
    var invalid = stored;
    invalid[4] = std.math.inf(f32);
    try std.testing.expect(!navigation(.dot, true, std.mem.sliceAsBytes(&invalid), &requested).finite);
}

/// The caller has resolved and bounded one complete row. A checked caller
/// retains finite validation even when its borrowed image has mutable aliases.
/// Cosine dot uses independent f64 lanes before its final reduction. Checked
/// rows calculate the canonical ordered norm; immutable callers supply their
/// persisted norm. Dot and L2 retain dimension order.
pub fn raw(comptime metric: Metric, comptime check_finite: bool, row: []const u8, query: []const f32) Sums {
    return floatRawKernel(f32, metric, check_finite, true, row, query);
}

/// Half-precision stored rows use the same ordered f64 accumulation contract.
/// Vectorized 4-wide f16 -> f64 conversion matches raw() semantics and finite checking.
pub fn raw16(comptime metric: Metric, comptime check_finite: bool, row: []const u8, query: []const f32) Sums {
    return floatRawKernel(f16, metric, check_finite, true, row, query);
}

/// Unsigned byte rows and request-rounded queries are finite by construction.
pub noinline fn raw8(comptime metric: Metric, row: []const u8, query: []const f32) Sums {
    return u8Kernel(metric, true, row, query);
}

test "uint8 SIMD sums preserve vector lanes and scalar tail" {
    var row: [19]u8 = undefined;
    var query: [19]f32 = undefined;
    var dot: f64 = 0;
    var norm: f64 = 0;
    var l2: f64 = 0;
    var manhattan: f64 = 0;
    for (&row, &query, 0..) |*stored, *requested, i| {
        stored.* = @intCast((i * 17 + 3) % 256);
        requested.* = @floatFromInt((i * 29 + 11) % 256);
        const value: f64 = @floatFromInt(stored.*);
        const wanted: f64 = requested.*;
        dot += value * wanted;
        norm += value * value;
        l2 += (value - wanted) * (value - wanted);
        manhattan += @abs(value - wanted);
    }
    const cosine = raw8(.cosine, &row, &query);
    try std.testing.expectEqual(dot, cosine.dot);
    try std.testing.expectEqual(norm, cosine.squared_norm);
    try std.testing.expectEqual(dot, raw8(.dot, &row, &query).dot);
    try std.testing.expectEqual(l2, raw8(.l2, &row, &query).squared_distance);
    try std.testing.expectEqual(manhattan, raw8(.manhattan, &row, &query).absolute_distance);
}

test "row-to-row SIMD kernels match scalar f64 across f32, f16, u8 and unaligned lengths" {
    // Length 37 exercises 16-wide unrolled loop, 4-wide tail, and 1-wide scalar tail.
    const dims = 37;
    var a32: [dims]f32 = undefined;
    var b32: [dims]f32 = undefined;
    var a16: [dims]f16 = undefined;
    var b16: [dims]f16 = undefined;
    var a8: [dims]u8 = undefined;
    var b8: [dims]u8 = undefined;
    var dot32: f64 = 0;
    var l2_32: f64 = 0;
    var man32: f64 = 0;
    var dot16: f64 = 0;
    var l2_16: f64 = 0;
    var man16: f64 = 0;
    var dot8: f64 = 0;
    var l2_8: f64 = 0;
    var man8: f64 = 0;
    for (0..dims) |i| {
        const x: f32 = @floatFromInt(@as(i32, @intCast((i * 7 + 3) % 19)) - 9);
        const y: f32 = @floatFromInt(@as(i32, @intCast((i * 11 + 5) % 17)) - 8);
        a32[i] = x;
        b32[i] = y;
        dot32 += @as(f64, x) * y;
        l2_32 += @as(f64, x - y) * (x - y);
        man32 += @abs(@as(f64, x) - y);

        a16[i] = @floatCast(x);
        b16[i] = @floatCast(y);
        const x16: f64 = a16[i];
        const y16: f64 = b16[i];
        dot16 += x16 * y16;
        l2_16 += (x16 - y16) * (x16 - y16);
        man16 += @abs(x16 - y16);

        a8[i] = @intCast((i * 13 + 7) % 256);
        b8[i] = @intCast((i * 23 + 11) % 256);
        const x8: f64 = @floatFromInt(a8[i]);
        const y8: f64 = @floatFromInt(b8[i]);
        dot8 += x8 * y8;
        l2_8 += (x8 - y8) * (x8 - y8);
        man8 += @abs(x8 - y8);
    }
    // Unaligned byte slices (+1 offset mirrors column.zig present byte).
    var buf_a32: [1 + dims * 4]u8 = undefined;
    var buf_b32: [1 + dims * 4]u8 = undefined;
    for (a32, b32, 0..) |va, vb, i| {
        std.mem.writeInt(u32, buf_a32[1 + i * 4 ..][0..4], @bitCast(va), .little);
        std.mem.writeInt(u32, buf_b32[1 + i * 4 ..][0..4], @bitCast(vb), .little);
    }
    try std.testing.expectEqual(@as(f32, @floatCast(dot32)), navigationRows(.dot, buf_a32[1..], buf_b32[1..]));
    try std.testing.expectEqual(@as(f32, @floatCast(l2_32)), navigationRows(.l2, buf_a32[1..], buf_b32[1..]));
    try std.testing.expectEqual(@as(f32, @floatCast(man32)), navigationRows(.manhattan, buf_a32[1..], buf_b32[1..]));
    try std.testing.expectEqual(dot32, rawRows(.dot, buf_a32[1..], buf_b32[1..]));
    try std.testing.expectEqual(l2_32, rawRows(.l2, buf_a32[1..], buf_b32[1..]));
    try std.testing.expectEqual(man32, rawRows(.manhattan, buf_a32[1..], buf_b32[1..]));

    var buf_a16: [1 + dims * 2]u8 = undefined;
    var buf_b16: [1 + dims * 2]u8 = undefined;
    for (a16, b16, 0..) |va, vb, i| {
        std.mem.writeInt(u16, buf_a16[1 + i * 2 ..][0..2], @bitCast(va), .little);
        std.mem.writeInt(u16, buf_b16[1 + i * 2 ..][0..2], @bitCast(vb), .little);
    }
    try std.testing.expectEqual(dot16, rawRows16(.dot, buf_a16[1..], buf_b16[1..]));
    try std.testing.expectEqual(l2_16, rawRows16(.l2, buf_a16[1..], buf_b16[1..]));
    try std.testing.expectEqual(man16, rawRows16(.manhattan, buf_a16[1..], buf_b16[1..]));

    try std.testing.expectEqual(dot8, rawRows8(.dot, &a8, &b8));
    try std.testing.expectEqual(l2_8, rawRows8(.l2, &a8, &b8));
    try std.testing.expectEqual(man8, rawRows8(.manhattan, &a8, &b8));

    // Extreme f32 overflow triggers non-finite navigationRows and finite f64 rawRows fallback.
    var big_a: [4 * 4]u8 = undefined;
    var big_b: [4 * 4]u8 = undefined;
    for (0..4) |i| {
        std.mem.writeInt(u32, big_a[i * 4 ..][0..4], @bitCast(@as(f32, 1e20)), .little);
        std.mem.writeInt(u32, big_b[i * 4 ..][0..4], @bitCast(@as(f32, 1e20)), .little);
    }
    try std.testing.expect(!std.math.isFinite(navigationRows(.dot, &big_a, &big_b)));
    try std.testing.expect(std.math.isFinite(rawRows(.dot, &big_a, &big_b)));
}

test "ZS-362 raw8 clamps negative and out-of-range f32 queries safely across SIMD and tail lanes" {
    var row: [19]u8 = undefined;
    var query: [19]f32 = undefined;
    var clamped_q: [19]f32 = undefined;
    for (&row, &query, &clamped_q, 0..) |*r, *q, *cq, i| {
        r.* = @intCast((i * 19 + 5) % 256);
        q.* = switch (i % 5) {
            0 => -100.5,
            1 => 1e20,
            2 => 255.9,
            3 => 12.75,
            else => -0.1,
        };
        cq.* = @floatFromInt(@as(u8, @intFromFloat(std.math.clamp(q.*, 0, 255))));
    }
    inline for (.{ Metric.cosine, Metric.dot, Metric.l2, Metric.manhattan }) |m| {
        const actual = raw8(m, &row, &query);
        const expected = raw8(m, &row, &clamped_q);
        try std.testing.expectEqual(expected, actual);
    }
}

test "ZS-509 dotTileFloat matches canonical f64 across f32/f16, unaligned offsets, and tail dims" {
    inline for (.{ f32, f16 }) |FloatT| {
        const IntT = if (FloatT == f32) u32 else u16;
        const eb = @sizeOf(IntT);
        for ([_]usize{ 1, 3, 4, 5, 17, 64 }) |dims| {
            var doc_storage: [4][1 + 64 * 4]u8 = undefined;
            var doc_slices: [4][]const u8 = undefined;
            var q_storage: [4][64]f32 = undefined;
            var q_ptrs: [4][*]const f32 = undefined;
            for (0..4) |r| {
                for (0..dims) |d| {
                    const v: FloatT = @floatCast(@as(f32, @floatFromInt(@as(i32, @intCast((r * 17 + d * 7 + 3) % 23)) - 11)) * 0.25);
                    std.mem.writeInt(IntT, doc_storage[r][1 + d * eb ..][0..eb], @bitCast(v), .little);
                }
                doc_slices[r] = doc_storage[r][1 .. 1 + dims * eb];
            }
            for (0..4) |q| {
                for (0..dims) |d| {
                    q_storage[q][d] = @as(f32, @floatFromInt(@as(i32, @intCast((q * 13 + d * 5 + 1) % 19)) - 9)) * 0.3;
                }
                q_ptrs[q] = &q_storage[q];
            }
            const tiled = dotTileFloat(FloatT, 4, 4, dims, doc_slices, q_ptrs);
            for (0..4) |r| {
                for (0..4) |q| {
                    const ref = if (FloatT == f32)
                        raw(.dot, false, doc_slices[r], q_storage[q][0..dims]).dot
                    else
                        raw16(.dot, false, doc_slices[r], q_storage[q][0..dims]).dot;
                    try std.testing.expectApproxEqAbs(ref, @as(f64, tiled[r][q]), 1e-4);
                }
            }
        }
    }
}
