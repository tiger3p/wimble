//! HNSW query-time distance adapters (FP32/FP16/INT8/Binary/PQ/Rotated4).
const std = @import("std");
const vectors = @import("column.zig");
const formats = @import("../storage/formats.zig");
const rotated = @import("rotated.zig");
const product = @import("product.zig");
const scalar8 = @import("scalar8.zig");
const binary = @import("binary.zig");
const kernel = @import("kernel.zig");

const A = std.mem.Allocator;

pub inline fn prefetchSlice(bytes: []const u8, comptime max_bytes: usize) void {
    @prefetch(bytes.ptr, .{ .rw = .read, .locality = 1, .cache = .data });
    comptime var off: usize = 128;
    inline while (off <= max_bytes) : (off += 128) {
        if (bytes.len > off) @prefetch(bytes.ptr + off, .{ .rw = .read, .locality = 1, .cache = .data });
    }
}

/// Score one already-resolved original row for ANN navigation. Compound
/// scorers select metric/layout once per document and reuse this arithmetic
/// for every reference vector; single-reference distance uses the same core.
pub fn scoreOriginalNavigationRow(
    comptime metric: vectors.Metric,
    comptime datatype: vectors.Datatype,
    comptime checked: bool,
    row: []const u8,
    query: []const f32,
    query_norm: f64,
    persisted_norm: f64,
) error{CorruptFile}!f64 {
    if (datatype == .float32) {
        const sums = kernel.navigation(metric, checked, row, query);
        if (!sums.finite) return error.CorruptFile;
        const normal_primary = std.math.isFinite(sums.primary) and @abs(sums.primary) >= std.math.floatMin(f32);
        const normal_norm = std.math.isFinite(sums.squared_norm) and (metric != .cosine or !checked or sums.squared_norm >= std.math.floatMin(f32));
        if (normal_primary and normal_norm) {
            return switch (metric) {
                .dot => sums.primary,
                .l2, .manhattan => -sums.primary,
                .cosine => kernel.cosineScore(sums.primary, query_norm, if (checked) sums.squared_norm else persisted_norm),
            };
        }
    }
    const sums = switch (datatype) {
        .float32 => kernel.raw(metric, checked, row, query),
        .float16 => kernel.raw16(metric, checked, row, query),
        .uint8 => kernel.raw8(metric, row, query),
    };
    if (!sums.finite) return error.CorruptFile;
    return switch (metric) {
        .dot => sums.dot,
        .l2 => -sums.squared_distance,
        .manhattan => -sums.absolute_distance,
        .cosine => kernel.cosineScore(sums.dot, query_norm, if (checked) sums.squared_norm else persisted_norm),
    };
}


pub fn QueryDistance(comptime Source: type, comptime datatype: vectors.Datatype, comptime metric: vectors.Metric) type {
    return struct {
        const Self = @This();
        pub const Score = f64;
        reader: Source,
        field: vectors.Reader.Field,
        query: []const f32,
        query_norm: f64,

        pub inline fn prefetch(self: Self, doc: u32) void {
            prefetchSlice(self.reader.rowBytes(self.field, doc), 384);
        }

        pub inline fn scoreQuery(self: Self, doc: u32) error{CorruptFile}!f64 {
            const row = self.reader.rowBytes(self.field, doc);
            return scoreOriginalNavigationRow(metric, datatype, Source != vectors.ImmutableReader, row, self.query, self.query_norm, if (Source == vectors.ImmutableReader and metric == .cosine) self.reader.squaredNorm(self.field, doc) else 0);
        }
    };
}

pub const ScalarQueryDistance = struct {
    pub const Score = f64;
    storage: @FieldType(vectors.Reader.Navigation, "scalar8"),
    dimensions: u16,
    metric: vectors.Metric,
    query: []const f32,
    query_norm: f64,
    q_i8: []const i8 = &.{},
    q_scale: f64 = 0,
    q_norm_i64: i64 = 0,

    pub fn init(a: A, field: vectors.Reader.Field, query: []const f32, norm: f64) !ScalarQueryDistance {
        const navigation = field.quantized orelse return error.CorruptFile;
        const storage = switch (navigation) {
            .scalar8 => |value| value,
            else => return error.CorruptFile,
        };
        if (field.metric == .cosine or field.metric == .dot) {
            const q_i8 = try a.alloc(i8, query.len);
            errdefer a.free(q_i8);
            if (scalar8.quantizeSlice(q_i8, query)) |q| {
                return .{
                    .storage = storage,
                    .dimensions = field.dimensions,
                    .metric = field.metric,
                    .query = query,
                    .query_norm = norm,
                    .q_i8 = q_i8,
                    .q_scale = q.scale,
                    .q_norm_i64 = q.norm_i64,
                };
            }
            a.free(q_i8);
        }
        return .{ .storage = storage, .dimensions = field.dimensions, .metric = field.metric, .query = query, .query_norm = norm };
    }
    pub fn deinit(self: ScalarQueryDistance, a: A) void {
        if (self.q_i8.len != 0) a.free(self.q_i8);
    }
    pub inline fn prefetch(self: ScalarQueryDistance, doc: u32) void {
        const navigation: vectors.Reader.Navigation = .{ .scalar8 = self.storage };
        prefetchSlice(navigation.row(doc, self.dimensions), 512);
    }
    pub fn scoreQuery(self: ScalarQueryDistance, doc: u32) error{CorruptFile}!f64 {
        const navigation: vectors.Reader.Navigation = .{ .scalar8 = self.storage };
        const row = navigation.row(doc, self.dimensions);
        const doc_scale: f64 = @bitCast(formats.getU64(row, 0));
        if (self.q_i8.len != 0) {
            if (self.metric == .cosine) {
                if (scalar8.scoreInt8Simd(.cosine, self.q_i8, self.q_scale, self.q_norm_i64, row[8..], doc_scale)) |s| return s;
            } else if (self.metric == .dot) {
                if (scalar8.scoreInt8Simd(.dot, self.q_i8, self.q_scale, self.q_norm_i64, row[8..], doc_scale)) |s| return s;
            }
        }
        return switch (self.metric) {
            inline else => |metric| scalar8.scoreFloat(metric, self.query, self.query_norm, row[8..], doc_scale),
        };
    }
};

pub const BinaryQueryDistance = struct {
    pub const Score = i16;
    storage: @FieldType(vectors.Reader.Navigation, "binary"),
    dimensions: u16,
    metric: vectors.Metric,
    query: []const u8,

    pub fn init(a: A, field: vectors.Reader.Field, query: []const f32, _: f64) !BinaryQueryDistance {
        const navigation = field.quantized orelse return error.CorruptFile;
        const storage = switch (navigation) {
            .binary => |value| value,
            else => return error.CorruptFile,
        };
        return .{
            .storage = storage,
            .dimensions = field.dimensions,
            .metric = field.metric,
            .query = try binary.prepareQuery(a, field.dimensions, field.datatype, query),
        };
    }
    pub fn deinit(self: BinaryQueryDistance, a: A) void {
        a.free(self.query);
    }
    pub inline fn prefetch(self: BinaryQueryDistance, doc: u32) void {
        const navigation: vectors.Reader.Navigation = .{ .binary = self.storage };
        prefetchSlice(navigation.row(doc, self.dimensions), 128);
    }
    pub inline fn scoreQuery(self: BinaryQueryDistance, doc: u32) error{CorruptFile}!i16 {
        const navigation: vectors.Reader.Navigation = .{ .binary = self.storage };
        return binary.similarity(self.dimensions, navigation.row(doc, self.dimensions), self.query);
    }
};

/// A PQ request owns this table; the mapped navigation rows remain borrowed.
/// It uses the same HNSW engine without enlarging the original distance state.
pub const ProductQueryDistance = struct {
    pub const Score = f64;
    storage: @FieldType(vectors.Reader.Navigation, "product8"),
    dimensions: u16,
    metric: vectors.Metric,
    table: []const f64,

    pub fn init(a: A, field: vectors.Reader.Field, query: []const f32, squared_norm: f64) !ProductQueryDistance {
        const navigation = field.quantized orelse return error.CorruptFile;
        const storage = switch (navigation) {
            .product8 => |value| value,
            else => return error.CorruptFile,
        };
        if (storage.book.len != product.bookBytes(field.dimensions)) return error.CorruptFile;
        return .{ .storage = storage, .dimensions = field.dimensions, .metric = field.metric, .table = try product.lookup(a, storage.book, query, field.metric, squared_norm) };
    }
    pub fn deinit(self: ProductQueryDistance, a: A) void {
        a.free(self.table);
    }
    pub inline fn prefetch(self: ProductQueryDistance, doc: u32) void {
        const navigation: vectors.Reader.Navigation = .{ .product8 = self.storage };
        prefetchSlice(navigation.row(doc, self.dimensions), 256);
    }
    pub fn scoreQuery(self: ProductQueryDistance, doc: u32) error{CorruptFile}!f64 {
        const navigation: vectors.Reader.Navigation = .{ .product8 = self.storage };
        return product.score(self.table, navigation.row(doc, self.dimensions), self.metric);
    }
};

/// The orthogonal query transform belongs to this request, not the base reader.
pub const RotatedQueryDistance = struct {
    pub const Score = f64;
    storage: @FieldType(vectors.Reader.Navigation, "rotated4"),
    dimensions: u16,
    metric: vectors.Metric,
    query: []const f64,
    query_f32: []const f32,
    squared_norm: f64,
    query_norm_sqrt: f64,
    pub fn init(a: A, field: vectors.Reader.Field, query: []const f32, squared_norm: f64) !RotatedQueryDistance {
        const navigation = field.quantized orelse return error.CorruptFile;
        const storage = switch (navigation) {
            .rotated4 => |value| value,
            else => return error.CorruptFile,
        };
        if (field.metric == .manhattan) return error.CorruptFile;
        const q64 = try rotated.prepare(a, query);
        errdefer a.free(q64);
        var q32_usable = true;
        for (q64) |v| {
            const f: f32 = @floatCast(v);
            if (!std.math.isFinite(f) or (@abs(v) > 0 and @abs(f) == 0)) {
                q32_usable = false;
                break;
            }
        }
        const q32: []f32 = if (q32_usable) blk: {
            const buf = try a.alloc(f32, q64.len);
            for (q64, buf) |v, *dst| dst.* = @floatCast(v);
            break :blk buf;
        } else &.{};
        return .{
            .storage = storage,
            .dimensions = field.dimensions,
            .metric = field.metric,
            .query = q64,
            .query_f32 = q32,
            .squared_norm = squared_norm,
            .query_norm_sqrt = @sqrt(squared_norm),
        };
    }
    pub fn deinit(self: RotatedQueryDistance, a: A) void {
        if (self.query_f32.len != 0) a.free(self.query_f32);
        a.free(self.query);
    }
    pub inline fn prefetch(self: RotatedQueryDistance, doc: u32) void {
        const navigation: vectors.Reader.Navigation = .{ .rotated4 = self.storage };
        prefetchSlice(navigation.row(doc, self.dimensions), 512);
    }
    pub inline fn scoreQuery(self: RotatedQueryDistance, doc: u32) !f64 {
        const navigation: vectors.Reader.Navigation = .{ .rotated4 = self.storage };
        return rotated.scoreFast(self.query_f32, self.query, self.squared_norm, self.query_norm_sqrt, navigation.row(doc, self.dimensions), self.metric);
    }
};
