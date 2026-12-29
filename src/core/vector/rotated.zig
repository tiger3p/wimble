//! Fixed Gaussian 4-bit quantization after an orthogonal signed Hadamard map.
//! Originals remain authoritative. This codec does not implement Qdrant's format.
const std = @import("std");
const formats = @import("../storage/formats.zig");
const vectors = @import("column.zig");
const execution = @import("../runtime/execution.zig");
const A = std.mem.Allocator;

// Persisted coordinate system: changing seeds, rounds, levels or padding requires
// a new format and reindex. Each round is D(seed) followed by normalized H.
const seeds = [_]u64{ 0x68071d9e54a2bc39, 0x93a68b1e57d20fc4, 0x24d91ef76ac380b5 };
// Lloyd-Max solution for N(0,1), fixed independently of indexed data.
const levels = [_]f64{ -2.732589570995342, -2.069017226531592, -1.618046386022095, -1.256231197347378, -0.9423404564871352, -0.6567591185325966, -0.3880482994903746, -0.1283950298511756, 0.1283950298511754, 0.3880482994903744, 0.6567591185325965, 0.942340456487132, 1.256231197347377, 1.618046386022096, 2.069017226531589, 2.732589570995338 };
const levels_f32 = [_]f32{ -2.7325896, -2.0690172, -1.6180464, -1.2562312, -0.94234043, -0.65675914, -0.3880483, -0.12839504, 0.12839504, 0.3880483, 0.65675914, 0.94234043, 1.2562312, 1.6180464, 2.0690172, 2.7325896 };

pub fn paddedDimensions(dimensions: usize) usize {
    var n: usize = 1;
    while (n < dimensions) n *= 2;
    return n;
}
pub fn rowBytes(dimensions: usize) usize {
    return 16 + (paddedDimensions(dimensions) + 1) / 2;
}
fn positive(seed: u64, i: usize) bool {
    var x = seed +% (@as(u64, @intCast(i)) *% 0x9e3779b97f4a7c15);
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    return ((x ^ (x >> 31)) & 1) == 0;
}
fn rotate(values: []f64) !void {
    const scale = 1 / @sqrt(@as(f64, @floatFromInt(values.len)));
    const V = @Vector(4, f64);
    const scale_vec: V = @splat(scale);
    for (seeds) |seed| {
        try execution.charge(values.len);
        for (values, 0..) |*v, i| if (!positive(seed, i)) {
            v.* = -v.*;
        };
        var half: usize = 1;
        while (half < values.len) : (half *= 2) {
            try execution.charge(values.len);
            var start: usize = 0;
            if (half >= 4) {
                while (start < values.len) : (start += half * 2) {
                    var i: usize = 0;
                    while (i < half) : (i += 4) {
                        const a: V = values[start + i ..][0..4].*;
                        const b: V = values[start + half + i ..][0..4].*;
                        values[start + i ..][0..4].* = a + b;
                        values[start + half + i ..][0..4].* = a - b;
                    }
                }
            } else {
                while (start < values.len) : (start += half * 2) {
                    for (0..half) |i| {
                        const a = values[start + i];
                        const b = values[start + half + i];
                        values[start + i] = a + b;
                        values[start + half + i] = a - b;
                    }
                }
            }
        }
        var j: usize = 0;
        while (values.len - j >= 4) : (j += 4) {
            values[j..][0..4].* = @as(V, values[j..][0..4].*) * scale_vec;
        }
        while (j < values.len) : (j += 1) values[j] *= scale;
    }
}
fn nearest(value: f64) u4 {
    var begin: usize = 0;
    var end: usize = levels.len - 1;
    while (begin < end) {
        const mid = (begin + end) / 2;
        if (value > (levels[mid] + levels[mid + 1]) / 2) begin = mid + 1 else end = mid;
    }
    return @intCast(begin);
}
fn codeAt(row: []const u8, dimension: usize) u4 {
    return @truncate(row[16 + dimension / 2] >> @as(u3, @intCast((dimension % 2) * 4)));
}
pub fn encode(sink: *formats.Sink, dimensions: u16, metric: vectors.Metric, datatype: vectors.Datatype, row: anytype, offset: usize) !void {
    const n = paddedDimensions(dimensions);
    var storage: [4096]f64 = undefined;
    const values = storage[0..n];
    @memset(values, 0);
    var squared: f64 = 0;
    try execution.charge(dimensions);
    for (values[0..dimensions], 0..) |*v, i| {
        v.* = try vectors.storedValue(datatype, row.component(offset + i));
        if (!std.math.isFinite(v.*)) return error.InvalidVector;
        squared += v.* * v.*;
    }
    if (metric == .manhattan or (metric == .cosine and squared == 0)) return error.InvalidVector;
    const scale = @sqrt(squared / @as(f64, @floatFromInt(n)));
    var codes: [2048]u8 = @splat(0);
    var centroid_norm: f64 = 0;
    if (scale != 0) {
        for (values) |*v| v.* /= scale;
        try rotate(values);
        try execution.charge(n);
        for (values, 0..) |v, i| {
            const code = nearest(v);
            codes[i / 2] |= @as(u8, code) << @as(u3, @intCast((i % 2) * 4));
            centroid_norm += levels[code] * levels[code];
        }
    }
    try sink.u64v(@bitCast(scale));
    try sink.u64v(@bitCast(scale * @sqrt(centroid_norm)));
    try sink.bytes(codes[0 .. (n + 1) / 2]);
}
pub fn validateRow(row: []const u8, dimensions: u16, metric: vectors.Metric) !void {
    if (row.len != rowBytes(dimensions) or metric == .manhattan) return error.CorruptFile;
    const scale: f64 = @bitCast(formats.getU64(row, 0));
    const norm: f64 = @bitCast(formats.getU64(row, 8));
    if (!std.math.isFinite(scale) or !std.math.isFinite(norm) or scale < 0 or norm < 0) return error.CorruptFile;
    if (scale == 0) {
        if (norm != 0 or metric == .cosine) return error.CorruptFile;
        for (row[16..]) |byte| if (byte != 0) return error.CorruptFile;
    } else {
        // Stored components are f32 and padding is at most 4096. These loose
        // bounds include rounding while preventing corrupt headers from making
        // score products overflow or cosine denominators underflow.
        const max_scale = 2 * @as(f64, std.math.floatMax(f32));
        const max_norm = max_scale * @sqrt(@as(f64, @floatFromInt(paddedDimensions(dimensions)))) * 3;
        if (scale < 0x1p-156 or scale > max_scale or norm < 0x1p-160 or norm > max_norm) return error.CorruptFile;
    }
    if (dimensions == 1 and row[16] >> 4 != 0) return error.CorruptFile;
}
/// PreparedQuery already validated the original query and computed its norm.
/// The caller owns the returned rotated query in request scratch.
pub fn prepare(a: A, query: []const f32) ![]f64 {
    const out = try a.alloc(f64, paddedDimensions(query.len));
    errdefer a.free(out);
    @memset(out, 0);
    for (query, 0..) |v, i| out[i] = v;
    try rotate(out);
    return out;
}
pub fn scoreFast(query_f32: []const f32, query_f64: []const f64, squared_norm: f64, query_norm_sqrt: f64, row: []const u8, metric: vectors.Metric) error{InvalidVector}!f64 {
    const scale: f64 = @bitCast(formats.getU64(row, 0));
    const norm: f64 = @bitCast(formats.getU64(row, 8));
    if (query_f32.len != 0) {
        const codes = row[16..];
        const V = @Vector(4, f32);
        var acc0: V = @splat(0);
        var acc1: V = @splat(0);
        var acc2: V = @splat(0);
        var acc3: V = @splat(0);
        var i: usize = 0;
        // 16-dim (8-byte) f32 SIMD loop (`ZS-431`): 2x wider than f64 NEON,
        // single 64B cache-line LUT (`levels_f32`), 4 independent accumulators.
        while (query_f32.len - i >= 16) : (i += 16) {
            const ci = i >> 1;
            const b0 = codes[ci];
            const b1 = codes[ci + 1];
            const b2 = codes[ci + 2];
            const b3 = codes[ci + 3];
            const b4 = codes[ci + 4];
            const b5 = codes[ci + 5];
            const b6 = codes[ci + 6];
            const b7 = codes[ci + 7];
            const q0: V = query_f32[i..][0..4].*;
            const q1: V = query_f32[i + 4 ..][0..4].*;
            const q2: V = query_f32[i + 8 ..][0..4].*;
            const q3: V = query_f32[i + 12 ..][0..4].*;
            const c0: V = .{ levels_f32[b0 & 0x0f], levels_f32[b0 >> 4], levels_f32[b1 & 0x0f], levels_f32[b1 >> 4] };
            const c1: V = .{ levels_f32[b2 & 0x0f], levels_f32[b2 >> 4], levels_f32[b3 & 0x0f], levels_f32[b3 >> 4] };
            const c2: V = .{ levels_f32[b4 & 0x0f], levels_f32[b4 >> 4], levels_f32[b5 & 0x0f], levels_f32[b5 >> 4] };
            const c3: V = .{ levels_f32[b6 & 0x0f], levels_f32[b6 >> 4], levels_f32[b7 & 0x0f], levels_f32[b7 >> 4] };
            acc0 = @mulAdd(V, q0, c0, acc0);
            acc1 = @mulAdd(V, q1, c1, acc1);
            acc2 = @mulAdd(V, q2, c2, acc2);
            acc3 = @mulAdd(V, q3, c3, acc3);
        }
        var dot32: f32 = @reduce(.Add, (acc0 + acc1) + (acc2 + acc3));
        while (i < query_f32.len) : (i += 1) dot32 += query_f32[i] * levels_f32[codeAt(row, i)];
        if (std.math.isFinite(dot32)) {
            const dot = @as(f64, dot32) * scale;
            if (std.math.isFinite(dot)) {
                return switch (metric) {
                    .dot => dot,
                    .cosine => if (norm == 0) 0 else std.math.clamp(dot / (query_norm_sqrt * norm), -1, 1),
                    .l2 => -@max(0, squared_norm + norm * norm - 2 * dot),
                    .manhattan => return error.InvalidVector,
                };
            }
        }
    }
    return score(query_f64, squared_norm, row, metric);
}
pub fn score(query: []const f64, squared_norm: f64, row: []const u8, metric: vectors.Metric) error{InvalidVector}!f64 {
    const scale: f64 = @bitCast(formats.getU64(row, 0));
    const norm: f64 = @bitCast(formats.getU64(row, 8));
    const codes = row[16..];
    const V = @Vector(4, f64);
    var acc0: V = @splat(0);
    var acc1: V = @splat(0);
    var i: usize = 0;
    // Unrolled 8-dim (4-byte) FastScan loop: breaks FP add dependency chains
    // across two independent 4-wide SIMD accumulators without variable shifts.
    while (query.len - i >= 8) : (i += 8) {
        const b0 = codes[i / 2];
        const b1 = codes[i / 2 + 1];
        const b2 = codes[i / 2 + 2];
        const b3 = codes[i / 2 + 3];
        const q0: V = query[i..][0..4].*;
        const q1: V = query[i + 4 ..][0..4].*;
        const c0: V = .{ levels[b0 & 0x0f], levels[b0 >> 4], levels[b1 & 0x0f], levels[b1 >> 4] };
        const c1: V = .{ levels[b2 & 0x0f], levels[b2 >> 4], levels[b3 & 0x0f], levels[b3 >> 4] };
        acc0 += q0 * c0;
        acc1 += q1 * c1;
    }
    var dot: f64 = @reduce(.Add, acc0 + acc1);
    while (i < query.len) : (i += 1) dot += query[i] * levels[codeAt(row, i)];
    dot *= scale;
    return switch (metric) {
        .dot => dot,
        .cosine => if (norm == 0) 0 else std.math.clamp(dot / (@sqrt(squared_norm) * norm), -1, 1),
        .l2 => -@max(0, squared_norm + norm * norm - 2 * dot),
        .manhattan => return error.InvalidVector,
    };
}

test "rotated quantization preserves rotation geometry and bounds reconstructed scores" {
    const a = std.testing.allocator;
    const Row = struct {
        values: []const f32,
        pub fn component(self: @This(), i: usize) f32 {
            return self.values[i];
        }
    };
    const q = [_]f32{ 1, -2, 3, 0.5, 0 };
    const v = [_]f32{ -1, 2, 0, 4, 1 };
    var qr: [8]f64 = @splat(0);
    var vr: [8]f64 = @splat(0);
    for (q, v, 0..) |x, y, i| {
        qr[i] = x;
        vr[i] = y;
    }
    try rotate(&qr);
    try rotate(&vr);
    const table = try prepare(a, &q);
    defer a.free(table);
    var dot: f64 = 0;
    var norm: f64 = 0;
    for (qr, vr) |x, y| {
        dot += x * y;
        norm += x * x;
    }
    try std.testing.expectApproxEqAbs(@as(f64, -3), dot, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 14.25), norm, 1e-12);
    inline for (.{ .dot, .cosine, .l2 }) |metric| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        var output = formats.ListSink{ .list = &bytes, .gpa = a };
        var sink = output.sink();
        try encode(&sink, 5, metric, .float32, Row{ .values = &v }, 0);
        try validateRow(bytes.items, 5, metric);
        const actual = try score(table, 14.25, bytes.items, metric);
        const scale: f64 = @bitCast(formats.getU64(bytes.items, 0));
        var reconstructed_dot: f64 = 0;
        var reconstructed_norm: f64 = 0;
        var distance: f64 = 0;
        for (qr, 0..) |x, i| {
            const y = levels[codeAt(bytes.items, i)] * scale;
            reconstructed_dot += x * y;
            reconstructed_norm += y * y;
            distance += (x - y) * (x - y);
        }
        const expected = switch (@as(vectors.Metric, metric)) {
            .dot => reconstructed_dot,
            .cosine => reconstructed_dot / @sqrt(14.25 * reconstructed_norm),
            .l2 => -distance,
            .manhattan => unreachable,
        };
        try std.testing.expectApproxEqAbs(expected, actual, 1e-10);
        try std.testing.expect(std.math.isFinite(actual));
        if (metric == .cosine) try std.testing.expect(actual >= -1 and actual <= 1);
        if (metric == .l2) try std.testing.expect(actual <= 0);
        @memset(bytes.items[0..8], 0xff);
        try std.testing.expectError(error.CorruptFile, validateRow(bytes.items, 5, metric));
    }
}

test "rotated headers reject unsafe magnitudes and retain f32 extremes" {
    const a = std.testing.allocator;
    const Row = struct {
        value: f32,
        pub fn component(self: @This(), _: usize) f32 {
            return self.value;
        }
    };
    for ([_]f32{ std.math.floatMax(f32), 0x1p-149 }) |value| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        var output = formats.ListSink{ .list = &bytes, .gpa = a };
        var sink = output.sink();
        try encode(&sink, 3, .cosine, .float32, Row{ .value = value }, 0);
        try validateRow(bytes.items, 3, .cosine);
        for ([_]usize{ 0, 8 }) |offset| {
            const original = formats.getU64(bytes.items, offset);
            for ([_]f64{ 1e308, 0x1p-1074 }) |invalid| {
                std.mem.writeInt(u64, bytes.items[offset..][0..8], @bitCast(invalid), .little);
                try std.testing.expectError(error.CorruptFile, validateRow(bytes.items, 3, .cosine));
            }
            std.mem.writeInt(u64, bytes.items[offset..][0..8], original, .little);
        }
    }
}

test "rotated zero rows padding and preparation cancellation" {
    const a = std.testing.allocator;
    const Zero = struct {
        pub fn component(_: @This(), _: usize) f32 {
            return 0;
        }
    };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var output = formats.ListSink{ .list = &bytes, .gpa = a };
    var sink = output.sink();
    try encode(&sink, 1, .dot, .float32, Zero{}, 0);
    try validateRow(bytes.items, 1, .dot);
    const table = try prepare(a, &.{1});
    defer a.free(table);
    try std.testing.expectEqual(@as(f64, 0), try score(table, 1, bytes.items, .dot));
    try std.testing.expectEqual(@as(f64, -1), try score(table, 1, bytes.items, .l2));
    try std.testing.expectError(error.CorruptFile, validateRow(bytes.items, 1, .cosine));
    bytes.items[16] = 0x80;
    try std.testing.expectError(error.CorruptFile, validateRow(bytes.items, 1, .dot));
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 10000, .local_only = true };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.SearchCancelled, prepare(a, &.{ 1, 2, 3 }));
}
