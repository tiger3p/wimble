//! Persisted backend configuration, independent of implementations and query state.
pub const Kind = enum(u8) { dense, sparse, multi_dense };
pub const Quantization = enum(u8) {
    none,
    scalar8,
    binary,
    product8,
    rotated4,

    /// Maximum quantized ANN candidates to rerank with exact original vectors,
    /// or `null` when the full returned candidate frontier must be rescored.
    ///
    /// `scalar8` preserves ~0.999 rank correlation with `float32`, so rescoring
    /// the top `max(3 * k, 32)` quantized candidates matches Lucene/Qdrant
    /// oversampling without paying exact rescore across the entire `ef` beam.
    /// Coarser codes (`binary`, `product8`, `rotated4`) rescore the full beam
    /// to preserve recall.
    pub fn exactRescoreLimit(self: Quantization, k: usize) ?usize {
        return switch (self) {
            .none => @max(k *| 2, 16),
            .scalar8 => @max(k *| 3, 32),
            .rotated4 => @max(k *| 4, 48),
            .binary, .product8 => null,
        };
    }

    /// Whether HNSW graph construction may evaluate pairwise distances over
    /// 8-bit scalar-quantized vectors (`DenseBuildSource(true)`) on supported
    /// `float32` metrics. Full-precision (`.none`) always builds directly over
    /// `float32` rows; quantized indices build over symmetric `i8` rows (4x
    /// smaller in L2 cache, ARM64 `sdot`), matching or exceeding query-time
    /// quantized precision.
    pub fn usesQuantizedBuild(self: Quantization) bool {
        return self != .none;
    }
};
/// Persisted original-vector components. Queries remain float32.
pub const Datatype = enum(u8) { float32, float16, uint8 };
/// Sparse query weighting; stored document weights remain unchanged.
pub const SparseModifier = enum { none, idf };

pub const Algorithm = enum { flat, hnsw, muvera };
pub const Hnsw = struct {
    m: u8 = 16,
    ef_construction: u16 = 128,
    visit_limit: u32 = 1_000_000,
    seed: u64 = 0x6a09e667f3bcc909,
    pub fn validate(self: Hnsw) error{InvalidAnnOptions}!void {
        if (self.m < 2 or self.m > 64 or self.ef_construction < self.m or self.visit_limit == 0) return error.InvalidAnnOptions;
    }
};
pub const Muvera = struct {
    num_repetitions: u8 = 10,
    simhash_projections: u8 = 4,
    projection_dimensions: u16 = 16,
    rescore_multiplier: u8 = 4,
    seed: u64 = 0x517cc1b727220a95,

    pub fn effectiveProjectionDimensions(self: Muvera, input_dimensions: u16) u16 {
        return @min(self.projection_dimensions, input_dimensions);
    }

    pub fn fdeDimensionsFor(self: Muvera, input_dimensions: u16) usize {
        const buckets: usize = @as(usize, 1) << @intCast(self.simhash_projections);
        return @as(usize, self.num_repetitions) * buckets * @as(usize, self.effectiveProjectionDimensions(input_dimensions));
    }

    pub fn validate(self: Muvera) error{InvalidAnnOptions}!void {
        if (self.num_repetitions == 0 or self.num_repetitions > 64) return error.InvalidAnnOptions;
        if (self.simhash_projections == 0 or self.simhash_projections > 8) return error.InvalidAnnOptions;
        if (self.projection_dimensions == 0 or self.projection_dimensions > 4096) return error.InvalidAnnOptions;
        if (self.rescore_multiplier == 0) return error.InvalidAnnOptions;
        const buckets: usize = @as(usize, 1) << @intCast(self.simhash_projections);
        if (@as(usize, self.num_repetitions) * buckets * @as(usize, self.projection_dimensions) > 4096) return error.InvalidAnnOptions;
    }
};
pub const Config = struct {
    algorithm: Algorithm = .hnsw,
    quantization: Quantization = .none,
    /// When true on a disk directory, opens original vectors via zero-`mmap`
    /// positional reads (`BlockReader`) so quantized/FDE ANN keeps only compact
    /// codes and graphs mapped in RAM and reads top candidates on demand.
    on_disk: bool = false,
    hnsw: Hnsw = .{},
    muvera: Muvera = .{},
    pub fn validate(self: Config) !void {
        try self.hnsw.validate();
        if (self.algorithm == .muvera) try self.muvera.validate();
    }
};

test "Quantization.exactRescoreLimit enforces declarative oversample policy" {
    const std = @import("std");
    try std.testing.expectEqual(@as(?usize, 20), Quantization.none.exactRescoreLimit(10));
    try std.testing.expectEqual(@as(?usize, 32), Quantization.scalar8.exactRescoreLimit(10));
    try std.testing.expectEqual(@as(?usize, 60), Quantization.scalar8.exactRescoreLimit(20));
    try std.testing.expectEqual(@as(?usize, null), Quantization.binary.exactRescoreLimit(10));
    try std.testing.expectEqual(@as(?usize, null), Quantization.product8.exactRescoreLimit(10));
    try std.testing.expectEqual(@as(?usize, 48), Quantization.rotated4.exactRescoreLimit(10));
    try std.testing.expect(!Quantization.none.usesQuantizedBuild());
    try std.testing.expect(Quantization.scalar8.usesQuantizedBuild());
    try std.testing.expect(Quantization.binary.usesQuantizedBuild());
    try std.testing.expect(Quantization.product8.usesQuantizedBuild());
    try std.testing.expect(Quantization.rotated4.usesQuantizedBuild());
}
