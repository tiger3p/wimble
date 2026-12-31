//! Product quantization: four components per byte code, 256 centroids.
//! The image owns the codebook; each request owns its distance lookup table.
const allocation_test_mod = @import("../testing/allocations.zig");
const std = @import("std");
const formats = @import("../storage/formats.zig");
const io_codec = @import("../storage/io.zig");
const vectors = @import("column.zig");
const execution = @import("../runtime/execution.zig");
const A = std.mem.Allocator;
pub const centroids: usize = 256;
pub const sub_dimensions: usize = 4;
const sample_limit = 10_000;

pub fn groups(dimensions: usize) usize {
    return (dimensions + sub_dimensions - 1) / sub_dimensions;
}
pub fn rowBytes(dimensions: usize) usize {
    return 8 + groups(dimensions);
}
pub fn bookBytes(dimensions: usize) usize {
    return centroids * dimensions * 4;
}

/// Bounded row-uniform reservoir. Multi-vector documents contribute one sample
/// opportunity per row. Components are the persisted datatype, not input floats.
pub const Trainer = struct {
    allocator: A,
    dimensions: u16,
    metric: vectors.Metric,
    samples: std.ArrayList(f32) = .empty,
    seen: usize = 0,
    random: std.Random.DefaultPrng = .init(0xc984a21d371695ef),

    pub fn deinit(self: *Trainer) void {
        self.samples.deinit(self.allocator);
    }
    pub fn add(self: *Trainer, row: anytype, offset: usize, datatype: vectors.Datatype) !void {
        try execution.charge(self.dimensions);
        var values: [4096]f32 = undefined;
        try storedRow(values[0..self.dimensions], row, offset, datatype, self.metric);
        self.seen = try std.math.add(usize, self.seen, 1);
        if (self.seen <= sample_limit) {
            try self.samples.appendSlice(self.allocator, values[0..self.dimensions]);
        } else {
            const chosen = self.random.random().uintLessThan(usize, self.seen);
            if (chosen < sample_limit) @memcpy(self.samples.items[chosen * self.dimensions ..][0..self.dimensions], values[0..self.dimensions]);
        }
    }
    /// Consumes the sample buffer; the caller owns the returned codebook.
    pub fn train(self: *Trainer) ![]f32 {
        defer self.samples.clearAndFree(self.allocator);
        const d: usize = self.dimensions;
        const count = self.samples.items.len / d;
        const book = try self.allocator.alloc(f32, centroids * d);
        errdefer self.allocator.free(book);
        if (count == 0) {
            try execution.charge(book.len);
            @memset(book, 0);
            return book;
        }
        for (0..centroids) |c| {
            try execution.charge(d);
            const sample = if (count <= centroids) c % count else self.random.random().uintLessThan(usize, count);
            @memcpy(book[c * d ..][0..d], self.samples.items[sample * d ..][0..d]);
        }
        if (count <= centroids) return book;
        const assignments = try self.allocator.alloc(u16, count);
        defer self.allocator.free(assignments);
        for (0..groups(d)) |group| {
            const start = group * sub_dimensions;
            const width = @min(sub_dimensions, d - start);
            @memset(assignments, centroids);
            for (0..100) |_| {
                var sums: [centroids][sub_dimensions]f64 = @splat(@splat(0));
                var counts: [centroids]u32 = @splat(0);
                var changed = false;
                for (0..count) |sample| {
                    try execution.charge(centroids * width);
                    const values = self.samples.items[sample * d + start ..][0..width];
                    const best = nearest(book, d, start, values);
                    changed = changed or assignments[sample] != best;
                    assignments[sample] = best;
                    counts[best] += 1;
                    for (values, 0..) |v, i| sums[best][i] += v;
                }
                if (!changed) break;
                for (0..centroids) |c| if (counts[c] != 0) {
                    for (0..width) |i| book[c * d + start + i] = @floatCast(sums[c][i] / @as(f64, @floatFromInt(counts[c])));
                };
            }
        }
        return book;
    }
};

fn storedRow(out: []f32, row: anytype, offset: usize, datatype: vectors.Datatype, metric: vectors.Metric) !void {
    var norm: f64 = 0;
    for (out, 0..) |*v, i| {
        v.* = try vectors.storedValue(datatype, row.component(offset + i));
        if (!std.math.isFinite(v.*)) return error.InvalidVector;
        norm += @as(f64, v.*) * v.*;
    }
    if (metric == .cosine) {
        if (norm == 0) return error.InvalidVector;
        const scale = @sqrt(norm);
        for (out) |*v| v.* = @floatCast(@as(f64, v.*) / scale);
    }
}
fn nearest(book: []const f32, dimensions: usize, start: usize, values: []const f32) u8 {
    var best: u8 = 0;
    var distance = std.math.inf(f64);
    for (0..centroids) |c| {
        var squared: f64 = 0;
        for (values, 0..) |v, i| {
            const delta = @as(f64, v) - book[c * dimensions + start + i];
            squared += delta * delta;
        }
        if (squared < distance) {
            best = @intCast(c);
            distance = squared;
        }
    }
    return best;
}

/// Caller owns the validated book from Trainer; no row or codebook is retained.
pub fn encode(sink: *formats.Sink, book: []const f32, dimensions: u16, metric: vectors.Metric, datatype: vectors.Datatype, row: anytype, offset: usize) !void {
    var values: [4096]f32 = undefined;
    try storedRow(values[0..dimensions], row, offset, datatype, metric);
    var codes: [1024]u8 = undefined;
    var squared: f64 = 0;
    for (codes[0..groups(dimensions)], 0..) |*code, group| {
        const start = group * sub_dimensions;
        const width = @min(sub_dimensions, dimensions - start);
        try execution.charge(centroids * width);
        code.* = nearest(book, dimensions, start, values[start..][0..width]);
        for (0..width) |i| {
            const v: f64 = book[@as(usize, code.*) * dimensions + start + i];
            squared += v * v;
        }
    }
    try sink.u64v(@bitCast(@sqrt(squared)));
    try sink.bytes(codes[0..groups(dimensions)]);
}
pub fn writeBook(sink: *formats.Sink, book: []const f32) !void {
    for (0..book.len / centroids) |dimension| {
        try execution.charge(centroids);
        for (book[dimension * centroids ..][0..centroids]) |v| try sink.u32v(@bitCast(v));
    }
}
pub fn validateBook(bytes: []const u8, dimensions: u16) !void {
    return validateBookSource(.fromSlice(bytes), dimensions);
}
pub fn validateBookSource(book: io_codec.ByteSource, dimensions: u16) !void {
    if (book.len() != bookBytes(dimensions)) return error.CorruptFile;
    switch (book) {
        .slice => |bytes| {
            for (0..centroids * @as(usize, dimensions)) |i| {
                if (i % centroids == 0) try execution.charge(centroids);
                const v: f32 = @bitCast(formats.getU32(bytes, i * 4));
                if (!std.math.isFinite(v)) return error.CorruptFile;
            }
        },
        .file => |pf| {
            const total_floats = centroids * @as(usize, dimensions);
            var buf: [4096]u8 = undefined;
            var done: usize = 0;
            while (done < total_floats) {
                const batch: usize = @min(buf.len / 4, total_floats - done);
                try pf.readExact(@as(u64, done) * 4, buf[0 .. batch * 4]);
                for (0..batch) |j| {
                    if ((done + j) % centroids == 0) try execution.charge(centroids);
                    const v: f32 = @bitCast(formats.getU32(&buf, j * 4));
                    if (!std.math.isFinite(v)) return error.CorruptFile;
                }
                done += batch;
            }
        },
    }
}
pub fn validateRow(row: []const u8, dimensions: u16) !void {
    if (row.len != rowBytes(dimensions)) return error.CorruptFile;
    const norm: f64 = @bitCast(formats.getU64(row, 0));
    if (!std.math.isFinite(norm) or norm < 0) return error.CorruptFile;
}
pub fn component(book: []const u8, dimensions: u16, code: u8, dimension: usize) f32 {
    return @bitCast(formats.getU32(book, (@as(usize, code) * dimensions + dimension) * 4));
}

/// Layout validation belongs to the image reader. Query validation belongs to
/// PreparedQuery. The lookup table is freed by its request owner.
pub fn lookup(a: A, book: []const u8, query: []const f32, metric: vectors.Metric, squared_norm: f64) ![]f64 {
    return lookupSource(a, .fromSlice(book), query, metric, squared_norm);
}
pub fn lookupSource(a: A, book: io_codec.ByteSource, query: []const f32, metric: vectors.Metric, squared_norm: f64) ![]f64 {
    if (book.len() != bookBytes(query.len)) return error.CorruptFile;
    const table = try a.alloc(f64, groups(query.len) * centroids);
    errdefer a.free(table);
    const norm = if (metric == .cosine) @sqrt(squared_norm) else 1;
    switch (book) {
        .slice => |bytes| {
            for (0..groups(query.len)) |group| {
                const start = group * sub_dimensions;
                const width: usize = @min(sub_dimensions, query.len - start);
                try execution.charge(centroids * width);
                for (0..centroids) |c| {
                    var sum: f64 = 0;
                    for (0..width) |i| {
                        const q = @as(f64, query[start + i]) / norm;
                        const v: f64 = component(bytes, @intCast(query.len), @intCast(c), start + i);
                        sum += switch (metric) {
                            .dot, .cosine => q * v,
                            .l2 => -(q - v) * (q - v),
                            .manhattan => -@abs(q - v),
                        };
                    }
                    table[group * centroids + c] = sum;
                }
            }
        },
        .file => |pf| {
            const num_groups = groups(query.len);
            for (0..num_groups) |group| {
                const start = group * sub_dimensions;
                const width: usize = @min(sub_dimensions, query.len - start);
                try execution.charge(centroids * width);
            }
            var centroid_buf: [4096 * 4]u8 = undefined;
            const row_len = query.len * 4;
            if (row_len > centroid_buf.len) return error.CorruptFile;
            for (0..centroids) |c| {
                try pf.readExact(@as(u64, c * row_len), centroid_buf[0..row_len]);
                for (0..num_groups) |group| {
                    const start = group * sub_dimensions;
                    const width: usize = @min(sub_dimensions, query.len - start);
                    var sum: f64 = 0;
                    for (0..width) |i| {
                        const q = @as(f64, query[start + i]) / norm;
                        const v: f64 = @as(f32, @bitCast(formats.getU32(&centroid_buf, (start + i) * 4)));
                        sum += switch (metric) {
                            .dot, .cosine => q * v,
                            .l2 => -(q - v) * (q - v),
                            .manhattan => -@abs(q - v),
                        };
                    }
                    table[group * centroids + c] = sum;
                }
            }
        },
    }
    return table;
}
pub fn score(table: []const f64, row: []const u8, metric: vectors.Metric) f64 {
    var sum: f64 = 0;
    for (row[8..], 0..) |code, group| sum += table[group * centroids + code];
    if (metric == .cosine) {
        const norm: f64 = @bitCast(formats.getU64(row, 0));
        return if (norm == 0) 0 else std.math.clamp(sum / norm, -1, 1);
    }
    return sum;
}

test "product quantization lookup matches reconstructed components and validates its image" {
    const a = std.testing.allocator;
    const Row = struct {
        values: []const f32,
        pub fn component(self: @This(), i: usize) f32 {
            return self.values[i];
        }
    };
    inline for (.{ .dot, .cosine, .l2, .manhattan }) |metric| {
        var trainer = Trainer{ .allocator = a, .dimensions = 5, .metric = metric };
        defer trainer.deinit();
        // More than 256 rows exercises training rather than the small-set path.
        for (0..270) |i| {
            const x: f32 = @as(f32, @floatFromInt(i)) / 17;
            try trainer.add(Row{ .values = &.{ x, -x, 2, 0.01, 1 } }, 0, .float16);
        }
        const book = try trainer.train();
        defer a.free(book);
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        var output = formats.ListSink{ .list = &image, .gpa = a };
        var sink = output.sink();
        try encode(&sink, book, 5, metric, .float16, Row{ .values = &.{ 8, -8, 2, 0.01, 1 } }, 0);
        try writeBook(&sink, book);
        const row = image.items[0..rowBytes(5)];
        const bytes = image.items[rowBytes(5)..];
        try validateRow(row, 5);
        try validateBook(bytes, 5);
        const query = [_]f32{ 7, -7, 1, 0.5, 2 };
        const prepared = try vectors.PreparedQuery.init(&query, 5, metric);
        const table = try lookup(a, bytes, &query, metric, prepared.squared_norm);
        defer a.free(table);
        var expected: f64 = 0;
        var norm: f64 = 0;
        for (query, 0..) |q, i| {
            const v: f64 = component(bytes, 5, row[8 + i / sub_dimensions], i);
            norm += v * v;
            expected += switch (@as(vectors.Metric, metric)) {
                .dot, .cosine => @as(f64, q) * v,
                .l2 => -(@as(f64, q) - v) * (@as(f64, q) - v),
                .manhattan => -@abs(@as(f64, q) - v),
            };
        }
        if (metric == .cosine) expected = if (norm == 0) 0 else std.math.clamp(expected / @sqrt(norm * prepared.squared_norm), -1, 1);
        try std.testing.expectApproxEqAbs(expected, score(table, row, metric), 1e-10);
        try std.testing.expectError(error.CorruptFile, validateBook(bytes[1..], 5));
        try std.testing.expectError(error.CorruptFile, validateRow(row[1..], 5));
        @memset(image.items[rowBytes(5)..][0..4], 0xff);
        try std.testing.expectError(error.CorruptFile, validateBook(bytes, 5));
    }
}

test "product training releases failures and charges small codebooks" {
    const Probe = struct {
        const Row = struct {
            pub fn component(_: @This(), i: usize) f32 {
                return @floatFromInt(i + 1);
            }
        };
        fn run(a: A) !void {
            var trainer = Trainer{ .allocator = a, .dimensions = 4, .metric = .dot };
            defer trainer.deinit();
            for (0..257) |_| try trainer.add(Row{}, 0, .float32);
            const book = try trainer.train();
            defer a.free(book);
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(a);
            var output = formats.ListSink{ .list = &bytes, .gpa = a };
            var sink = output.sink();
            try writeBook(&sink, book);
            const table = try lookup(a, bytes.items, &.{ 1, 2, 3, 4 }, .dot, 30);
            defer a.free(table);
        }
    };
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Probe.run, .{});
    var trainer = Trainer{ .allocator = std.testing.allocator, .dimensions = 4, .metric = .dot };
    defer trainer.deinit();
    try trainer.add(Probe.Row{}, 0, .float32);
    var scope = execution.Scope{ .cancelled = null, .max_work = 4, .local_only = true };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.QueryTooComplex, trainer.train());
}
