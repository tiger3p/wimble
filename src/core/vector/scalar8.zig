//! Symmetric 8-bit scalar quantization navigation codec. Originals remain authoritative.
const std = @import("std");
const builtin = @import("builtin");
const formats = @import("../storage/formats.zig");
const vectors = @import("column.zig");
const kernel = @import("kernel.zig");
const A = std.mem.Allocator;

const has_arm64_sdot = builtin.cpu.arch == .aarch64 and std.Target.aarch64.featureSetHas(builtin.cpu.features, .dotprod);

pub const Int8DotNorm = struct { dot: i64, b_norm: i64 };
pub const QuantizedRow = struct { scale: f64, norm_i64: i64 };

pub fn rowBytes(dimensions: u16) usize {
    return 8 + @as(usize, dimensions);
}

pub fn appendRow(out: *std.ArrayList(u8), a: A, datatype: vectors.Datatype, dimensions: u16, row: anytype) !void {
    var maximum: f32 = 0;
    for (0..dimensions) |dimension| {
        maximum = @max(maximum, @abs(try vectors.storedValue(datatype, row.component(dimension))));
    }
    const scale: f64 = if (maximum == 0) 1 else @as(f64, maximum) / 127;
    try formats.putU64(out, a, @bitCast(scale));
    for (0..dimensions) |dimension| {
        const stored = try vectors.storedValue(datatype, row.component(dimension));
        const quantized: i8 = @intFromFloat(std.math.clamp(@round(@as(f64, stored) / scale), -127, 127));
        try out.append(a, @bitCast(quantized));
    }
}

/// Quantize a finite f32 slice into symmetric `[-127, 127]` int8 codes.
/// Returns null when all entries are zero or non-finite.
pub fn quantizeSlice(dst: []i8, values: []const f32) ?QuantizedRow {
    std.debug.assert(dst.len == values.len);
    var max_abs: f32 = 0;
    for (values) |v| {
        if (!std.math.isFinite(v)) return null;
        max_abs = @max(max_abs, @abs(v));
    }
    if (!(max_abs > 0) or !std.math.isFinite(max_abs)) return null;
    const scale: f64 = @as(f64, max_abs) / 127.0;
    const inv_scale: f64 = 127.0 / @as(f64, max_abs);
    var norm_i64: i64 = 0;
    for (values, dst) |v, *out_q| {
        const qv: i8 = @intFromFloat(std.math.clamp(@round(@as(f64, v) * inv_scale), -127.0, 127.0));
        out_q.* = qv;
        norm_i64 += @as(i64, qv) * @as(i64, qv);
    }
    if (norm_i64 <= 0) return null;
    return .{ .scale = scale, .norm_i64 = norm_i64 };
}

/// Quantize a raw little-endian f32 row slice directly into `dst[0..dims]`.
pub fn quantizeRawF32(dst: []i8, src_bytes: []const u8) ?QuantizedRow {
    const words = std.mem.bytesAsSlice(u32, src_bytes);
    std.debug.assert(dst.len == words.len);
    var max_abs: f32 = 0;
    for (words) |w| {
        const v: f32 = @bitCast(if (builtin.cpu.arch.endian() == .big) @byteSwap(w) else w);
        if (!std.math.isFinite(v)) return null;
        max_abs = @max(max_abs, @abs(v));
    }
    if (!(max_abs > 0) or !std.math.isFinite(max_abs)) return null;
    const scale: f64 = @as(f64, max_abs) / 127.0;
    const inv_scale: f64 = 127.0 / @as(f64, max_abs);
    var norm_i64: i64 = 0;
    for (words, dst) |w, *out_q| {
        const v: f32 = @bitCast(if (builtin.cpu.arch.endian() == .big) @byteSwap(w) else w);
        const qv: i8 = @intFromFloat(std.math.clamp(@round(@as(f64, v) * inv_scale), -127.0, 127.0));
        out_q.* = qv;
        norm_i64 += @as(i64, qv) * @as(i64, qv);
    }
    if (norm_i64 <= 0) return null;
    return .{ .scale = scale, .norm_i64 = norm_i64 };
}

pub fn validateRow(row: []const u8, dimensions: u16) !void {
    if (row.len != rowBytes(dimensions)) return error.CorruptFile;
    const scale: f64 = @bitCast(formats.getU64(row, 0));
    if (!std.math.isFinite(scale) or scale <= 0) return error.CorruptFile;
    for (row[8..]) |byte| if (byte == 128) return error.CorruptFile;
}

/// Shared int8 dot-product (+ optional squared norm of `b`) kernel used by both
/// query-time `ScalarQueryDistance` and build-time `DenseBuildSource`.
/// Uses 4-way unrolled ARM64 `sdot` (64 dims/iter) when available and portable
/// `@Vector` arithmetic elsewhere; overflow-free across all `u16` dimensions.
pub fn dotAndNormInt8Simd(comptime compute_b_norm: bool, a_i8: []const i8, b_bytes: []const u8) Int8DotNorm {
    std.debug.assert(a_i8.len == b_bytes.len);
    var dot: i64 = 0;
    var b_norm: i64 = 0;
    var i: usize = 0;
    if (comptime has_arm64_sdot) {
        const V16 = @Vector(16, i8);
        const U16 = @Vector(16, u8);
        const V4I = @Vector(4, i32);
        const V4L = @Vector(4, i64);
        var dot0: V4I = @splat(0);
        var dot1: V4I = @splat(0);
        var dot2: V4I = @splat(0);
        var dot3: V4I = @splat(0);
        var nrm0: V4I = @splat(0);
        var nrm1: V4I = @splat(0);
        var nrm2: V4I = @splat(0);
        var nrm3: V4I = @splat(0);
        while (a_i8.len - i >= 64) : (i += 64) {
            const q0: V16 = a_i8[i..][0..16].*;
            const d0: V16 = @bitCast(@as(U16, b_bytes[i..][0..16].*));
            const q1: V16 = a_i8[i + 16 ..][0..16].*;
            const d1: V16 = @bitCast(@as(U16, b_bytes[i + 16 ..][0..16].*));
            const q2: V16 = a_i8[i + 32 ..][0..16].*;
            const d2: V16 = @bitCast(@as(U16, b_bytes[i + 32 ..][0..16].*));
            const q3: V16 = a_i8[i + 48 ..][0..16].*;
            const d3: V16 = @bitCast(@as(U16, b_bytes[i + 48 ..][0..16].*));
            dot0 = asm ("sdot %[acc].4s, %[x].16b, %[y].16b" : [acc] "=w" (-> V4I) : [_] "0" (dot0), [x] "w" (q0), [y] "w" (d0));
            dot1 = asm ("sdot %[acc].4s, %[x].16b, %[y].16b" : [acc] "=w" (-> V4I) : [_] "0" (dot1), [x] "w" (q1), [y] "w" (d1));
            dot2 = asm ("sdot %[acc].4s, %[x].16b, %[y].16b" : [acc] "=w" (-> V4I) : [_] "0" (dot2), [x] "w" (q2), [y] "w" (d2));
            dot3 = asm ("sdot %[acc].4s, %[x].16b, %[y].16b" : [acc] "=w" (-> V4I) : [_] "0" (dot3), [x] "w" (q3), [y] "w" (d3));
            if (compute_b_norm) {
                nrm0 = asm ("sdot %[acc].4s, %[x].16b, %[y].16b" : [acc] "=w" (-> V4I) : [_] "0" (nrm0), [x] "w" (d0), [y] "w" (d0));
                nrm1 = asm ("sdot %[acc].4s, %[x].16b, %[y].16b" : [acc] "=w" (-> V4I) : [_] "0" (nrm1), [x] "w" (d1), [y] "w" (d1));
                nrm2 = asm ("sdot %[acc].4s, %[x].16b, %[y].16b" : [acc] "=w" (-> V4I) : [_] "0" (nrm2), [x] "w" (d2), [y] "w" (d2));
                nrm3 = asm ("sdot %[acc].4s, %[x].16b, %[y].16b" : [acc] "=w" (-> V4I) : [_] "0" (nrm3), [x] "w" (d3), [y] "w" (d3));
            }
        }
        while (a_i8.len - i >= 16) : (i += 16) {
            const q0: V16 = a_i8[i..][0..16].*;
            const d0: V16 = @bitCast(@as(U16, b_bytes[i..][0..16].*));
            dot0 = asm ("sdot %[acc].4s, %[x].16b, %[y].16b" : [acc] "=w" (-> V4I) : [_] "0" (dot0), [x] "w" (q0), [y] "w" (d0));
            if (compute_b_norm) {
                nrm0 = asm ("sdot %[acc].4s, %[x].16b, %[y].16b" : [acc] "=w" (-> V4I) : [_] "0" (nrm0), [x] "w" (d0), [y] "w" (d0));
            }
        }
        dot = @reduce(.Add, @as(V4L, dot0) + @as(V4L, dot1) + @as(V4L, dot2) + @as(V4L, dot3));
        if (compute_b_norm) b_norm = @reduce(.Add, @as(V4L, nrm0) + @as(V4L, nrm1) + @as(V4L, nrm2) + @as(V4L, nrm3));
    } else {
        const V8 = @Vector(8, i8);
        const U8 = @Vector(8, u8);
        const V8S = @Vector(8, i16);
        const V4I = @Vector(4, i32);
        const V4L = @Vector(4, i64);
        var dot0: V4I = @splat(0);
        var dot1: V4I = @splat(0);
        var nrm0: V4I = @splat(0);
        var nrm1: V4I = @splat(0);
        while (a_i8.len - i >= 16) : (i += 16) {
            const qa0: V8S = @as(V8, a_i8[i..][0..8].*);
            const da0: V8S = @as(V8, @bitCast(@as(U8, b_bytes[i..][0..8].*)));
            const qa1: V8S = @as(V8, a_i8[i + 8 ..][0..8].*);
            const da1: V8S = @as(V8, @bitCast(@as(U8, b_bytes[i + 8 ..][0..8].*)));
            const p0: [8]i16 = qa0 * da0;
            const p1: [8]i16 = qa1 * da1;
            dot0 += @as(V4I, p0[0..4].*) + @as(V4I, p0[4..8].*);
            dot1 += @as(V4I, p1[0..4].*) + @as(V4I, p1[4..8].*);
            if (compute_b_norm) {
                const dn0: [8]i16 = da0 * da0;
                const dn1: [8]i16 = da1 * da1;
                nrm0 += @as(V4I, dn0[0..4].*) + @as(V4I, dn0[4..8].*);
                nrm1 += @as(V4I, dn1[0..4].*) + @as(V4I, dn1[4..8].*);
            }
        }
        dot = @reduce(.Add, @as(V4L, dot0) + @as(V4L, dot1));
        if (compute_b_norm) b_norm = @reduce(.Add, @as(V4L, nrm0) + @as(V4L, nrm1));
    }
    while (i < a_i8.len) : (i += 1) {
        const qv: i64 = a_i8[i];
        const dv: i64 = @as(i8, @bitCast(b_bytes[i]));
        dot += qv * dv;
        if (compute_b_norm) b_norm += dv * dv;
    }
    return .{ .dot = dot, .b_norm = b_norm };
}

pub fn scoreInt8Simd(comptime metric: vectors.Metric, q_i8: []const i8, q_scale: f64, q_norm_i64: i64, doc_codes: []const u8, doc_scale: f64) ?f64 {
    if (!(doc_scale > 0) or !std.math.isFinite(doc_scale)) return null;
    const sums = dotAndNormInt8Simd(metric == .cosine, q_i8, doc_codes);
    if (metric == .cosine) {
        if (sums.b_norm <= 0) return null;
        return std.math.clamp(@as(f64, @floatFromInt(sums.dot)) / @sqrt(@as(f64, @floatFromInt(q_norm_i64)) * @as(f64, @floatFromInt(sums.b_norm))), -1, 1);
    }
    const scaled = @as(f64, @floatFromInt(sums.dot)) * q_scale * doc_scale;
    return if (std.math.isFinite(scaled)) scaled else null;
}

pub fn scoreFloat(comptime metric: vectors.Metric, query: []const f32, query_norm: f64, row_codes: []const u8, scale: f64) f64 {
    const scale_f32: f32 = @floatCast(scale);
    if (std.math.isFinite(scale_f32) and (scale == 0 or scale_f32 != 0)) {
        // 4x4-wide f32 NEON SIMD path (16 i8 components/iter); falls back to f64 on overflow/underflow.
        const F = @Vector(4, f32);
        const S = @Vector(4, i8);
        const B = @Vector(4, u8);
        const sv: F = @splat(scale_f32);
        var d = [4]F{ @splat(0), @splat(0), @splat(0), @splat(0) };
        var n = [4]F{ @splat(0), @splat(0), @splat(0), @splat(0) };
        var i: usize = 0;
        while (query.len - i >= 16) : (i += 16) {
            inline for (0..4) |k| {
                const off = i + k * 4;
                const qv: F = query[off..][0..4].*;
                const bv: F = @as(F, @floatFromInt(@as(S, @bitCast(@as(B, row_codes[off..][0..4].*))))) * sv;
                if (metric == .dot or metric == .cosine) {
                    d[k] += qv * bv;
                    if (metric == .cosine) n[k] += bv * bv;
                } else if (metric == .l2) {
                    const x = qv - bv;
                    d[k] += x * x;
                } else {
                    d[k] += @abs(qv - bv);
                }
            }
        }
        var primary: f32 = @reduce(.Add, (d[0] + d[1]) + (d[2] + d[3]));
        var norm_f32: f32 = if (metric == .cosine) @reduce(.Add, (n[0] + n[1]) + (n[2] + n[3])) else 0;
        while (i < query.len) : (i += 1) {
            const a = query[i];
            const b = @as(f32, @floatFromInt(@as(i8, @bitCast(row_codes[i])))) * scale_f32;
            if (metric == .dot or metric == .cosine) {
                primary += a * b;
                if (metric == .cosine) norm_f32 += b * b;
            } else if (metric == .l2) {
                const diff = a - b;
                primary += diff * diff;
            } else {
                primary += @abs(a - b);
            }
        }
        if (std.math.isFinite(primary) and @abs(primary) >= std.math.floatMin(f32) and (metric != .cosine or (std.math.isFinite(norm_f32) and norm_f32 >= std.math.floatMin(f32)))) {
            return switch (metric) {
                .dot => primary,
                .l2, .manhattan => -primary,
                .cosine => kernel.cosineScore(primary, query_norm, norm_f32),
            };
        }
    }
    const lanes = 8;
    const Bytes = @Vector(lanes, u8);
    const Signed = @Vector(lanes, i8);
    const Doubles = @Vector(lanes, f64);
    const scale_vec: Doubles = @splat(scale);
    var v_primary: Doubles = @splat(0);
    var v_norm: Doubles = @splat(0);
    var i: usize = 0;
    while (query.len - i >= lanes) : (i += lanes) {
        const a: Doubles = @floatCast(@as(@Vector(lanes, f32), query[i..][0..lanes].*));
        const q_i8: Signed = @bitCast(@as(Bytes, row_codes[i..][0..lanes].*));
        const b: Doubles = @as(Doubles, @floatFromInt(q_i8)) * scale_vec;
        if (metric == .dot or metric == .cosine) {
            v_primary += a * b;
            if (metric == .cosine) v_norm += b * b;
        } else if (metric == .l2) {
            const diff = a - b;
            v_primary += diff * diff;
        } else {
            v_primary += @abs(a - b);
        }
    }
    var primary: f64 = @reduce(.Add, v_primary);
    var norm: f64 = if (metric == .cosine) @reduce(.Add, v_norm) else 0;
    while (i < query.len) : (i += 1) {
        const a: f64 = query[i];
        const b: f64 = @as(f64, @floatFromInt(@as(i8, @bitCast(row_codes[i])))) * scale;
        if (metric == .dot or metric == .cosine) {
            primary += a * b;
            if (metric == .cosine) norm += b * b;
        } else if (metric == .l2) {
            primary += (a - b) * (a - b);
        } else {
            primary += @abs(a - b);
        }
    }
    return switch (metric) {
        .dot => primary,
        .l2, .manhattan => -primary,
        .cosine => kernel.cosineScore(primary, query_norm, norm),
    };
}

test "scalar8 f32 underflow falls back to exact f64 arithmetic and rejects -128 codes" {
    const a = std.testing.allocator;
    const query = [_]f32{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    var row: [16]u8 = @splat(0);
    row[0] = 127;
    const tiny_scale: f64 = 1e-23 / 127.0;
    try std.testing.expectEqual(@as(f64, 0.0), scoreFloat(.cosine, &query, 1.0, &row, tiny_scale));
    const sub_scale: f64 = 1e-46;
    try std.testing.expectApproxEqAbs(@as(f64, 127.0) * sub_scale, scoreFloat(.dot, &[_]f32{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, 1.0, &row, sub_scale), 1e-55);

    const Row = struct {
        values: []const f32,
        pub fn component(self: @This(), i: usize) f32 {
            return self.values[i];
        }
    };
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(a);
    try appendRow(&encoded, a, .float32, 4, Row{ .values = &.{ 1, -2, 0.5, 0 } });
    try validateRow(encoded.items, 4);
    encoded.items[8] = 128;
    try std.testing.expectError(error.CorruptFile, validateRow(encoded.items, 4));
}
