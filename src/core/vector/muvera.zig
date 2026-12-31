//! MUVERA (NeurIPS 2024) Fixed Dimensional Encoding (FDE) for multi-vector retrieval.
//!
//! Asymmetrically maps variable-length token point clouds (Documents `D` and Queries `Q`)
//! into fixed-length single vectors in R^{FDE} whose inner product approximates exact
//! Chamfer / MaxSim similarity:
//!
//!   <encodeQuery(Q), encodeDocument(D)> ≈ sum_{q in Q} max_{d in D} <q, d>
//!
//! Training-free, language-agnostic, and deterministic from `Muvera.seed`:
//!   1. Isotropic Gaussian SimHash hyperplanes partition R^d into `2^k_sim` cones per repetition.
//!   2. Documents compute per-bucket token centroids, project via AMS Rademacher sketches
//!      (or identity when `proj_dims == dimensions`), fill empty buckets from nearest
//!      non-empty buckets in Hamming distance (averaging ties for permutation invariance),
//!      and scale by `1 / num_repetitions`.
//!   3. Queries sum tokens per bucket without centroid division or empty-bucket fill.

const std = @import("std");
const config_mod = @import("config.zig");
const vectors = @import("column.zig");
const contract = @import("search.zig");
const execution_mod = @import("../runtime/execution.zig");

const A = std.mem.Allocator;

const SplitMix64 = struct {
    state: u64,

    inline fn next(self: *SplitMix64) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    /// Uniform in open `(0, 1)` with 53-bit mantissa precision; never `0.0`, `0.5`, or `1.0`.
    inline fn uniformOpen(self: *SplitMix64) f64 {
        const bits53 = self.next() >> 11;
        return (@as(f64, @floatFromInt(bits53)) + 0.5) * (1.0 / 9007199254740992.0);
    }

    fn nextNormalPair(self: *SplitMix64) [2]f32 {
        while (true) {
            const x1: f64 = self.uniformOpen() * 2.0 - 1.0;
            const x2: f64 = self.uniformOpen() * 2.0 - 1.0;
            const s: f64 = x1 * x1 + x2 * x2;
            if (s > 0.0 and s < 1.0) {
                const scale: f64 = @sqrt(-2.0 * @log(s) / s);
                return .{ @floatCast(x1 * scale), @floatCast(x2 * scale) };
            }
        }
    }
};

pub const Encoder = struct {
    config: config_mod.Muvera,
    dimensions: u16,
    proj_dims: u16,
    fde_dims: u16,
    num_buckets: u16,
    stride: usize,
    sign_stride_bytes: usize,
    metric: vectors.Metric,
    datatype: config_mod.Datatype,
    simhash_normals: []align(32) f32,
    ams_signs: []u8,

    pub fn init(
        a: A,
        config: config_mod.Muvera,
        dimensions: u16,
        metric: vectors.Metric,
        datatype: config_mod.Datatype,
    ) !Encoder {
        try config.validate();
        if (dimensions == 0 or dimensions > 4096) return error.InvalidDimensions;
        if (metric != .dot and metric != .cosine) return error.InvalidVector;

        const proj_dims = config.effectiveProjectionDimensions(dimensions);
        const fde_dims_usize = config.fdeDimensionsFor(dimensions);
        if (fde_dims_usize == 0 or fde_dims_usize > 4096) return error.InvalidAnnOptions;
        const fde_dims: u16 = @intCast(fde_dims_usize);
        const num_buckets: u16 = @as(u16, 1) << @intCast(config.simhash_projections);
        const stride = std.mem.alignForward(usize, dimensions, 8);
        const sign_stride_bytes = stride / 8;

        const total_planes = @as(usize, config.num_repetitions) * @as(usize, config.simhash_projections);
        try execution_mod.charge(total_planes * stride);
        const normals = try a.alignedAlloc(f32, .@"32", total_planes * stride);
        errdefer a.free(normals);

        var prng = SplitMix64{ .state = config.seed };
        for (0..total_planes) |plane| {
            const dst = normals[plane * stride ..][0..stride];
            var d: usize = 0;
            while (d + 1 < dimensions) : (d += 2) {
                const pair = prng.nextNormalPair();
                dst[d] = pair[0];
                dst[d + 1] = pair[1];
            }
            if (d < dimensions) {
                const pair = prng.nextNormalPair();
                dst[d] = pair[0];
            }
            if (dimensions < stride) @memset(dst[dimensions..stride], 0);
        }

        var ams_signs: []u8 = &.{};
        if (proj_dims < dimensions) {
            const total_sign_rows = @as(usize, config.num_repetitions) * @as(usize, proj_dims);
            const sign_bytes = total_sign_rows * sign_stride_bytes;
            try execution_mod.charge(sign_bytes);
            ams_signs = try a.alloc(u8, sign_bytes);
            for (0..total_sign_rows) |row_idx| {
                const row_dst = ams_signs[row_idx * sign_stride_bytes ..][0..sign_stride_bytes];
                var off: usize = 0;
                while (off + 8 <= sign_stride_bytes) : (off += 8) {
                    std.mem.writeInt(u64, row_dst[off..][0..8], prng.next(), .little);
                }
                if (off < sign_stride_bytes) {
                    var tail: [8]u8 = undefined;
                    std.mem.writeInt(u64, &tail, prng.next(), .little);
                    @memcpy(row_dst[off..], tail[0 .. sign_stride_bytes - off]);
                }
            }
        }

        return .{
            .config = config,
            .dimensions = dimensions,
            .proj_dims = proj_dims,
            .fde_dims = fde_dims,
            .num_buckets = num_buckets,
            .stride = stride,
            .sign_stride_bytes = sign_stride_bytes,
            .metric = metric,
            .datatype = datatype,
            .simhash_normals = normals,
            .ams_signs = ams_signs,
        };
    }

    pub fn deinit(self: *Encoder, a: A) void {
        if (self.simhash_normals.len != 0) a.free(self.simhash_normals);
        if (self.ams_signs.len != 0) a.free(self.ams_signs);
        self.* = undefined;
    }

    pub fn encodeDocument(self: *const Encoder, a: A, input: contract.MultiDense, out_fde: []f32) !void {
        try self.encodeCore(true, a, input, out_fde);
    }

    pub fn encodeQuery(self: *const Encoder, a: A, input: contract.MultiDense, out_fde: []f32) !void {
        try self.encodeCore(false, a, input, out_fde);
    }

    fn encodeCore(
        self: *const Encoder,
        comptime is_document: bool,
        a: A,
        input: contract.MultiDense,
        out_fde: []f32,
    ) !void {
        if (input.rows == 0 or input.values.len != @as(usize, input.rows) * self.dimensions) return error.InvalidVector;
        if (out_fde.len != self.fde_dims) return error.InvalidVector;

        const stride = self.stride;
        const rows_usize: usize = input.rows;
        const total_token_floats = try std.math.mul(usize, rows_usize, stride);

        var stack_tokens: [4096]f32 align(32) = undefined;
        const heap_tokens: ?[]align(32) f32 = if (total_token_floats <= stack_tokens.len)
            null
        else
            try a.alignedAlloc(f32, .@"32", total_token_floats);
        defer if (heap_tokens) |buf| a.free(buf);
        const tokens: []align(32) f32 = if (heap_tokens) |buf| buf else stack_tokens[0..total_token_floats];

        try self.prepareTokens(input, tokens);

        const bucket_floats = @as(usize, self.num_buckets) * stride;
        var stack_buckets: [4096]f32 align(32) = undefined;
        const heap_buckets: ?[]align(32) f32 = if (bucket_floats <= stack_buckets.len)
            null
        else
            try a.alignedAlloc(f32, .@"32", bucket_floats);
        defer if (heap_buckets) |buf| a.free(buf);
        const bucket_sums: []align(32) f32 = if (heap_buckets) |buf| buf else stack_buckets[0..bucket_floats];

        const reps: usize = self.config.num_repetitions;
        const buckets: usize = self.num_buckets;
        const proj_dims: usize = self.proj_dims;
        const rep_fde_stride = buckets * proj_dims;
        const inv_reps: f32 = 1.0 / @as(f32, @floatFromInt(reps));
        const inv_sqrt_proj: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(proj_dims)));

        var bucket_counts: [256]u32 = undefined;

        for (0..reps) |r| {
            try execution_mod.charge(rows_usize * @as(usize, self.config.simhash_projections) * self.dimensions + rep_fde_stride);
            @memset(bucket_sums, 0);
            @memset(bucket_counts[0..buckets], 0);

            for (0..rows_usize) |t| {
                const tok: []align(32) const f32 = @alignCast(tokens[t * stride ..][0..stride]);
                const b = self.simhashBucket(r, tok);
                bucket_counts[b] += 1;
                const dst: []align(32) f32 = @alignCast(bucket_sums[b * stride ..][0..stride]);
                addAlignedSimd(dst, tok);
            }

            const rep_out = out_fde[r * rep_fde_stride ..][0..rep_fde_stride];

            for (0..buckets) |b| {
                const count = bucket_counts[b];
                const out_bucket = rep_out[b * proj_dims ..][0..proj_dims];
                if (count == 0) {
                    if (!is_document) @memset(out_bucket, 0);
                    continue;
                }
                const sum_row: []align(32) f32 = @alignCast(bucket_sums[b * stride ..][0..stride]);
                if (is_document) {
                    const scale = inv_reps / @as(f32, @floatFromInt(count));
                    scaleAlignedSimd(sum_row, scale);
                }
                self.projectRow(r, sum_row, inv_sqrt_proj, out_bucket);
            }

            if (is_document) {
                for (0..buckets) |b| {
                    if (bucket_counts[b] != 0) continue;
                    var min_dist: u8 = 9;
                    for (0..buckets) |other| {
                        if (bucket_counts[other] == 0) continue;
                        const dist: u8 = @popCount(@as(u8, @intCast(b ^ other)));
                        if (dist < min_dist) min_dist = dist;
                    }
                    const dst = rep_out[b * proj_dims ..][0..proj_dims];
                    @memset(dst, 0);
                    var tied: u32 = 0;
                    for (0..buckets) |other| {
                        if (bucket_counts[other] == 0) continue;
                        if (@popCount(@as(u8, @intCast(b ^ other))) != min_dist) continue;
                        const src = rep_out[other * proj_dims ..][0..proj_dims];
                        for (dst, src) |*d_val, s_val| d_val.* += s_val;
                        tied += 1;
                    }
                    std.debug.assert(tied > 0);
                    if (tied > 1) {
                        const inv_tied: f32 = 1.0 / @as(f32, @floatFromInt(tied));
                        for (dst) |*d_val| {
                            const v = d_val.* * inv_tied;
                            d_val.* = if (v == 0) 0 else v;
                        }
                    } else {
                        for (dst) |*d_val| if (d_val.* == 0) {
                            d_val.* = 0;
                        };
                    }
                }
            }
        }
    }

    fn prepareTokens(self: *const Encoder, input: contract.MultiDense, out_tokens: []align(32) f32) !void {
        const dims: usize = self.dimensions;
        const stride = self.stride;
        for (0..input.rows) |r| {
            try execution_mod.charge(dims);
            const src = input.values[r * dims ..][0..dims];
            const dst: []align(32) f32 = @alignCast(out_tokens[r * stride ..][0..stride]);
            var norm_sq: f64 = 0;
            for (src, dst[0..dims]) |v, *out_v| {
                const stored = try vectors.storedValue(self.datatype, v);
                out_v.* = stored;
                if (self.metric == .cosine) norm_sq += @as(f64, stored) * stored;
            }
            if (self.metric == .cosine) {
                if (norm_sq == 0 or !std.math.isFinite(norm_sq)) return error.InvalidVector;
                const inv_norm: f64 = 1.0 / @sqrt(norm_sq);
                for (dst[0..dims]) |*out_v| {
                    const scaled: f32 = @floatCast(@as(f64, out_v.*) * inv_norm);
                    out_v.* = if (scaled == 0) 0 else scaled;
                }
            }
            if (dims < stride) @memset(dst[dims..stride], 0);
        }
    }

    inline fn simhashBucket(self: *const Encoder, rep: usize, token: []align(32) const f32) usize {
        const k_sim: usize = self.config.simhash_projections;
        const base_plane = rep * k_sim;
        const stride = self.stride;
        var mask: usize = 0;
        for (0..k_sim) |bit| {
            const normal: []align(32) const f32 = @alignCast(self.simhash_normals[(base_plane + bit) * stride ..][0..stride]);
            if (dotAlignedSimd(normal, token) > 0) {
                mask |= (@as(usize, 1) << @intCast(bit));
            }
        }
        return mask;
    }

    inline fn projectRow(
        self: *const Encoder,
        rep: usize,
        row: []align(32) const f32,
        inv_sqrt_proj: f32,
        out: []f32,
    ) void {
        if (self.proj_dims == self.dimensions) {
            for (out, row[0..self.proj_dims]) |*dst, val| {
                dst.* = if (val == 0) 0 else val;
            }
            return;
        }
        const rep_sign_base = rep * @as(usize, self.proj_dims) * self.sign_stride_bytes;
        for (out, 0..) |*dst, j| {
            const signs = self.ams_signs[rep_sign_base + j * self.sign_stride_bytes ..][0..self.sign_stride_bytes];
            dst.* = projectSignedSimd(row, signs, inv_sqrt_proj);
        }
    }
};

inline fn dotAlignedSimd(a: []align(32) const f32, b: []align(32) const f32) f32 {
    const V8 = @Vector(8, f32);
    var acc: V8 = @splat(0);
    var i: usize = 0;
    while (i < a.len) : (i += 8) {
        const va: V8 = a[i..][0..8].*;
        const vb: V8 = b[i..][0..8].*;
        acc += va * vb;
    }
    return @reduce(.Add, acc);
}

inline fn addAlignedSimd(dst: []align(32) f32, src: []align(32) const f32) void {
    const V8 = @Vector(8, f32);
    var i: usize = 0;
    while (i < dst.len) : (i += 8) {
        const vd: V8 = dst[i..][0..8].*;
        const vs: V8 = src[i..][0..8].*;
        dst[i..][0..8].* = vd + vs;
    }
}

inline fn scaleAlignedSimd(dst: []align(32) f32, factor: f32) void {
    const V8 = @Vector(8, f32);
    const vf: V8 = @splat(factor);
    var i: usize = 0;
    while (i < dst.len) : (i += 8) {
        const vd: V8 = dst[i..][0..8].*;
        dst[i..][0..8].* = vd * vf;
    }
}

inline fn projectSignedSimd(vec: []align(32) const f32, signs: []const u8, inv_sqrt_proj: f32) f32 {
    const V8F = @Vector(8, f32);
    const V8U = @Vector(8, u32);
    const V8S = @Vector(8, u5);
    const shifts: V8S = .{ 31, 30, 29, 28, 27, 26, 25, 24 };
    const sign_mask: V8U = @splat(0x8000_0000);
    var acc: V8F = @splat(0);
    for (signs, 0..) |mask_byte, block| {
        const v: V8F = vec[block * 8 ..][0..8].*;
        const bits: V8U = @bitCast(v);
        const mvec: V8U = @splat(@as(u32, mask_byte));
        const signed: V8F = @bitCast(bits ^ ((mvec << shifts) & sign_mask));
        acc += signed;
    }
    const raw = @reduce(.Add, acc) * inv_sqrt_proj;
    return if (raw == 0) 0 else raw;
}

fn exactDotMaxSim(dims: usize, q: contract.MultiDense, d: contract.MultiDense) f64 {
    var sum: f64 = 0;
    for (0..q.rows) |qr| {
        const qrow = q.values[qr * dims ..][0..dims];
        var best: f64 = -std.math.inf(f64);
        for (0..d.rows) |dr| {
            const drow = d.values[dr * dims ..][0..dims];
            var dot: f64 = 0;
            for (qrow, drow) |qv, dv| dot += @as(f64, qv) * dv;
            best = @max(best, dot);
        }
        sum += best;
    }
    return sum;
}

fn fdeDot(a: []const f32, b: []const f32) f64 {
    var sum: f64 = 0;
    for (a, b) |av, bv| sum += @as(f64, av) * bv;
    return sum;
}

test "MUVERA FDE single-token document with identity projection equals exact MaxSim and preserves permutation invariance" {
    const a = std.testing.allocator;
    var enc = try Encoder.init(a, .{
        .num_repetitions = 8,
        .simhash_projections = 3,
        .projection_dimensions = 16,
    }, 12, .dot, .float32);
    defer enc.deinit(a);
    try std.testing.expectEqual(@as(u16, 12), enc.proj_dims);
    try std.testing.expectEqual(@as(u16, 8 * 8 * 12), enc.fde_dims);

    const doc_single = [_]f32{ 0.5, -1.25, 2.0, 0.75, -0.5, 1.5, -0.25, 0.125, 3.0, -2.0, 0.5, 1.0 };
    const q_tokens = [_]f32{
        1.0,  0.0,  -0.5, 2.0,  1.0, -1.0, 0.5,  0.25, -0.5, 1.0,  2.0, -0.5,
        -2.0, 1.5,  0.25, -1.0, 0.5, 2.0,  -1.5, 0.0,  1.0,  0.5,  -1.0, 0.75,
        0.25, -0.5, 1.0,  0.5,  -2.0, 0.5, 1.25, -1.0, 0.75, -0.25, 0.5, 1.5,
    };

    const q_fde = try a.alloc(f32, enc.fde_dims);
    defer a.free(q_fde);
    const d_fde = try a.alloc(f32, enc.fde_dims);
    defer a.free(d_fde);

    const q_in = contract.MultiDense{ .values = &q_tokens, .rows = 3 };
    const d_in = contract.MultiDense{ .values = &doc_single, .rows = 1 };
    try enc.encodeQuery(a, q_in, q_fde);
    try enc.encodeDocument(a, d_in, d_fde);

    const approx = fdeDot(q_fde, d_fde);
    const exact = exactDotMaxSim(12, q_in, d_in);
    try std.testing.expectApproxEqAbs(exact, approx, 1e-4);

    // Permutation invariance across both document token order and query token order.
    const multi_doc_a = [_]f32{
        1.0, 0.2, -0.4, 0.8, -0.1, 0.5, 0.3, -0.7, 0.9, 0.1, -0.2, 0.6,
        -0.5, 1.1, 0.7, -0.3, 0.4, -0.9, 0.2, 0.8, -0.6, 1.2, 0.3, -0.4,
        0.2, -0.8, 1.3, 0.4, 0.9, 0.1, -1.1, 0.5, 0.4, -0.3, 0.7, 1.0,
    };
    const multi_doc_b = [_]f32{
        0.2, -0.8, 1.3, 0.4, 0.9, 0.1, -1.1, 0.5, 0.4, -0.3, 0.7, 1.0,
        1.0, 0.2, -0.4, 0.8, -0.1, 0.5, 0.3, -0.7, 0.9, 0.1, -0.2, 0.6,
        -0.5, 1.1, 0.7, -0.3, 0.4, -0.9, 0.2, 0.8, -0.6, 1.2, 0.3, -0.4,
    };
    const d_fde_b = try a.alloc(f32, enc.fde_dims);
    defer a.free(d_fde_b);
    try enc.encodeDocument(a, .{ .values = &multi_doc_a, .rows = 3 }, d_fde);
    try enc.encodeDocument(a, .{ .values = &multi_doc_b, .rows = 3 }, d_fde_b);
    for (d_fde, d_fde_b) |va, vb| try std.testing.expectApproxEqAbs(va, vb, 1e-6);
}

test "MUVERA FDE AMS projection ranks relevant ColBERT-like token clouds above distractors" {
    const a = std.testing.allocator;
    const dims: u16 = 64;
    var enc = try Encoder.init(a, .{
        .num_repetitions = 10,
        .simhash_projections = 4,
        .projection_dimensions = 16,
        .seed = 0x517cc1b727220a95,
    }, dims, .cosine, .float32);
    defer enc.deinit(a);

    var prng = SplitMix64{ .state = 0x1234_5678_9abc_def0 };
    // Build a 6-token query and 24 documents (doc 0 embeds noisy perturbations of the 6 query tokens; docs 1..23 are random token clouds).
    var q_vals: [6 * dims]f32 = undefined;
    for (&q_vals) |*v| v.* = prng.nextNormalPair()[0];

    const q_fde = try a.alloc(f32, enc.fde_dims);
    defer a.free(q_fde);
    try enc.encodeQuery(a, .{ .values = &q_vals, .rows = 6 }, q_fde);

    var doc_vals: [24 * dims]f32 = undefined;
    const d_fde = try a.alloc(f32, enc.fde_dims);
    defer a.free(d_fde);

    // Doc 0: 18 random tokens + 6 tokens close to the query tokens
    for (0..18 * dims) |i| doc_vals[i] = prng.nextNormalPair()[0];
    for (0..6) |t| {
        for (0..dims) |d| {
            doc_vals[(18 + t) * dims + d] = q_vals[t * dims + d] + 0.15 * prng.nextNormalPair()[0];
        }
    }
    try enc.encodeDocument(a, .{ .values = &doc_vals, .rows = 24 }, d_fde);
    const hit_score = fdeDot(q_fde, d_fde);

    for (1..24) |_| {
        for (&doc_vals) |*v| v.* = prng.nextNormalPair()[0];
        try enc.encodeDocument(a, .{ .values = &doc_vals, .rows = 24 }, d_fde);
        const distractor_score = fdeDot(q_fde, d_fde);
        try std.testing.expect(hit_score > distractor_score);
    }
}
