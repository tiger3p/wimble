//! Single current-format posting writer, cursor and block framing.
//! Dependency direction: byte IO/norms/codecs -> postings -> index orchestration.
//! The doc/frequency image holds term headers and optional 20-byte skips.
//! Multi-block positioned terms add a cold-directory locator after their flags. Position
//! payloads use a separate image, followed by (block-count + 1) u64 boundaries.
//! Full blocks use
//! vertical SIMD packing; incomplete blocks use varints. No historical reader.
const allocation_test_mod = @import("../testing/allocations.zig");
const varint = @import("varint.zig");
const storage_io = @import("io.zig");
const norm_codec = @import("norms.zig");
const positions_stream_mod = @import("positions_stream.zig");
const execution_mod = @import("../runtime/execution.zig");
const similarity_mod = @import("../query/score/similarity.zig");
const block_search_mod = @import("block_search.zig");
const posting_values = @import("posting_values.zig");
const packed_u32 = @import("packed_u32.zig");

// Test-only module dependencies.
const query_memory_mod = @import("../runtime/memory.zig");
const test_postings = @import("../testing/postings.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

const Error = storage_io.Error;
const Sink = storage_io.Sink;
const ListSink = storage_io.ListSink;
const getU32 = storage_io.getU32;
const getU64 = storage_io.getU64;
const putU32 = storage_io.putU32;
const putU64 = storage_io.putU64;
const quantizeLen = norm_codec.quantizeLen;
const dequantizeLen = norm_codec.dequantizeLen;
const checkedGap = posting_values.checkedDocumentGap;

pub const postings_block_len: usize = posting_values.block_len;

/// 블록 최대점수 재료(문서 norm 열) 공급 컨텍스트.
pub const BlockScoreCtx = struct {
    norm_column: []const u8 = &.{}, // 양자화된 norm 바이트 (fieldnorm)
};

pub const PostingsWriteResult = struct {
    offset: u64,
    total_term_freq: u64,
};

/// Reuses only encoder storage; the input slices remain borrowed and immutable
/// until this call returns. Invalid input is rejected before the sink is touched.
pub fn writePostingsWithWorkspace(
    sink: *Sink,
    positions_sink: *Sink,
    workspace: *PostingsWorkspace,
    doc_ids: []const u32,
    freqs: []const u32,
    positions: []const u32,
    has_positions: bool,
    score_ctx: ?BlockScoreCtx,
) Error!PostingsWriteResult {
    if (doc_ids.len > 0 and doc_ids.len < postings_block_len) {
        return writeCompactSlices(sink, workspace, doc_ids, freqs, positions, has_positions, score_ctx);
    }
    const total_term_freq = try validatePostingSlices(doc_ids, freqs, positions, has_positions);
    var stream = try PostingsStreamWriter.initWithWorkspace(sink, positions_sink, workspace, @intCast(doc_ids.len), has_positions, score_ctx);
    defer stream.deinit();
    var position: usize = 0;
    for (doc_ids, freqs) |doc, frequency| {
        const row = if (has_positions) positions[position .. position + frequency] else &.{};
        // The complete immutable input was checked before init wrote its header.
        try stream.appendValidated(doc, frequency, row);
        if (has_positions) position += frequency;
    }
    try stream.finish();
    return .{ .offset = stream.offset, .total_term_freq = total_term_freq };
}

// Compact blocks have no skip table. Their doc/frequency payload fits on the
// stack: one 33-bit tagged document gap and at most one u32 frequency per row.
const CompactDocuments = struct {
    bytes: [(postings_block_len - 1) * 2 * varint.max_len_u32]u8 = undefined,
    used: usize = 0,
    min_norm: u32 = std.math.maxInt(u32),

    fn add(self: *@This(), gap: u32, frequency: u32, norm: u32) void {
        self.min_norm = @min(self.min_norm, norm);
        self.used += varint.writeU64(self.bytes[self.used..], (@as(u64, gap) << 1) | @intFromBool(frequency == 1));
        if (frequency != 1) self.used += varint.writeU32(self.bytes[self.used..], frequency);
    }

    fn write(self: *const @This(), sink: *Sink) Error!void {
        try sink.var32(self.min_norm);
        try sink.bytes(self.bytes[0..self.used]);
    }
};

fn documentNorm(ctx: ?BlockScoreCtx, doc: u32) u32 {
    const score = ctx orelse return 0;
    return if (doc < score.norm_column.len) dequantizeLen(score.norm_column[doc]) else 1;
}

const CompactBlock = struct {
    documents: CompactDocuments = .{},
    count: u32 = 0,
    previous_doc: u32 = 0,
    total: u64 = 0,

    fn append(self: *CompactBlock, workspace: *PostingsWorkspace, doc: u32, frequency: u32, positions: []const u32, score_ctx: ?BlockScoreCtx) Error!void {
        if (frequency == 0 or doc == std.math.maxInt(u32) or (self.count != 0 and doc <= self.previous_doc)) return error.CorruptFile;
        self.documents.add(if (self.count == 0) doc else doc - self.previous_doc - 1, frequency, documentNorm(score_ctx, doc));
        self.previous_doc = doc;
        self.count += 1;
        self.total += frequency;
        const gaps = &workspace.buffers.position_gaps;
        try gaps.ensureUnusedCapacity(workspace.gpa, positions.len);
        var previous: u32 = 0;
        for (positions, 0..) |pos, j| {
            if (j != 0 and pos <= previous) return error.CorruptFile;
            gaps.appendAssumeCapacity(if (j == 0) pos else pos - previous - 1);
            previous = pos;
        }
    }

    fn write(self: *const CompactBlock, sink: *Sink, workspace: *PostingsWorkspace, has_positions: bool) Error!PostingsWriteResult {
        const offset = sink.pos;
        try writePostingHeader(sink, self.count, 1 | compact_postings_flag | (if (has_positions) has_positions_flag else 0));
        try self.documents.write(sink);
        if (has_positions) try positions_stream_mod.write(sink, workspace.buffers.position_gaps.items);
        return .{ .offset = offset, .total_term_freq = self.total };
    }
};

// This call validates the complete input before exposing a header to the sink.
fn writeCompactSlices(sink: *Sink, workspace: *PostingsWorkspace, docs: []const u32, freqs: []const u32, positions: []const u32, has_positions: bool, score_ctx: ?BlockScoreCtx) Error!PostingsWriteResult {
    if (workspace.in_use or freqs.len != docs.len) return error.CorruptFile;
    workspace.in_use = true;
    defer workspace.in_use = false;
    workspace.buffers.position_gaps.clearRetainingCapacity();
    defer workspace.buffers.position_gaps.clearRetainingCapacity();
    var block: CompactBlock = .{};
    var remaining = positions;
    for (docs, freqs) |doc, freq| {
        const count: usize = if (has_positions) freq else 0;
        if (count > remaining.len) return error.CorruptFile;
        try block.append(workspace, doc, freq, remaining[0..count], score_ctx);
        remaining = remaining[count..];
    }
    if (has_positions and remaining.len != 0) return error.CorruptFile;
    return block.write(sink, workspace, has_positions);
}

/// Consume document-local rows in order with bounded block scratch. A late
/// invalid row or I/O failure requires the caller to abort the segment sink.
pub fn writePostingRows(sink: *Sink, positions_sink: *Sink, workspace: *PostingsWorkspace, df: u32, source: anytype, has_positions: bool, score_ctx: ?BlockScoreCtx) Error!PostingsWriteResult {
    var rows = source;
    if (df > 0 and df < postings_block_len) {
        if (workspace.in_use) return error.CorruptFile;
        workspace.in_use = true;
        defer workspace.in_use = false;
        workspace.buffers.position_gaps.clearRetainingCapacity();
        defer workspace.buffers.position_gaps.clearRetainingCapacity();
        var block: CompactBlock = .{};
        while (try rows.next()) |row| {
            if (block.count == df or row.positions.len != (if (has_positions) row.frequency else @as(u32, 0))) return error.CorruptFile;
            try block.append(workspace, row.doc, row.frequency, row.positions, score_ctx);
        }
        if (block.count != df) return error.CorruptFile;
        return block.write(sink, workspace, has_positions);
    }
    var stream = try PostingsStreamWriter.initWithWorkspace(sink, positions_sink, workspace, df, has_positions, score_ctx);
    defer stream.deinit();
    var total: u64 = 0;
    while (try rows.next()) |row| {
        if (!has_positions and row.positions.len != 0) return error.CorruptFile;
        try stream.append(row.doc, row.frequency, row.positions);
        total += row.frequency;
    }
    try stream.finish();
    return .{ .offset = stream.offset, .total_term_freq = total };
}

fn writePostingHeader(sink: *Sink, df: u32, flags_and_blocks: u32) Error!void {
    var header: [8]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], df, .little);
    std.mem.writeInt(u32, header[4..8], flags_and_blocks, .little);
    try sink.bytes(&header);
}

fn validatePostingSlices(doc_ids: []const u32, freqs: []const u32, positions: []const u32, has_positions: bool) Error!u64 {
    if (doc_ids.len > std.math.maxInt(u32) or freqs.len != doc_ids.len) return error.CorruptFile;
    var required_positions: usize = 0;
    for (doc_ids, freqs, 0..) |doc_id, frequency, i| {
        if (doc_id == std.math.maxInt(u32) or frequency == 0 or (i > 0 and doc_id <= doc_ids[i - 1])) return error.CorruptFile;
        required_positions = std.math.add(usize, required_positions, frequency) catch return error.CorruptFile;
    }
    if (has_positions and positions.len != required_positions) return error.CorruptFile;
    if (has_positions) {
        var cursor: usize = 0;
        for (freqs) |frequency| {
            for (positions[cursor .. cursor + frequency], 0..) |position, i| {
                if (i > 0 and position <= positions[cursor + i - 1]) return error.CorruptFile;
            }
            cursor += frequency;
        }
    }
    return @intCast(required_positions);
}

const PostingsBuffers = struct {
    entries: std.ArrayList(u8) = .empty,
    position_gaps: std.ArrayList(u32) = .empty,
    scratch: std.ArrayList(u8) = .empty,

    fn clear(self: *PostingsBuffers) void {
        self.entries.clearRetainingCapacity();
        self.position_gaps.clearRetainingCapacity();
        self.scratch.clearRetainingCapacity();
    }

    fn deinit(self: *PostingsBuffers, gpa: Allocator) void {
        self.entries.deinit(gpa);
        self.position_gaps.deinit(gpa);
        self.scratch.deinit(gpa);
        self.* = .{};
    }
};

/// One flush owns this workspace. A stream exclusively borrows its buffers until
/// deinit, including after a failed append/finish; no output borrows them.
pub const PostingsWorkspace = struct {
    gpa: Allocator,
    buffers: PostingsBuffers = .{},
    in_use: bool = false,

    pub fn init(gpa: Allocator) PostingsWorkspace {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *PostingsWorkspace) void {
        std.debug.assert(!self.in_use);
        self.buffers.deinit(self.gpa);
    }
};

/// Streaming postings encoder: buffers one block, not the full merged term.
const compact_postings_flag: u32 = 0x40000000;
const has_positions_flag: u32 = 0x20000000;

/// One posting block contains at most 128 u32 frequencies. Its sum is below
/// 2^39, including hostile values, so the local u64 reduction cannot overflow.
/// Check the host-sized result once rather than writing a cursor field or
/// performing checked pointer-sized arithmetic for each skipped document.
fn sumPostingFrequencies(frequencies: []const u32) Error!usize {
    if (frequencies.len > postings_block_len) return error.CorruptFile;
    return std.math.cast(usize, sumBoundedFrequencies(frequencies)) orelse error.CorruptFile;
}

/// The loaded posting block bounds this immutable range to 128 values. A
/// pointer walk consumes that range once; it need not reconstruct checked
/// vector slices or a checked index for each pair. The initial total still
/// goes through sumPostingFrequencies's host-size validation.
fn sumBoundedFrequencies(frequencies: []const u32) u64 {
    const lanes = std.simd.suggestVectorLength(u64) orelse 1;
    var total: u64 = 0;
    var cursor = frequencies.ptr;
    var remaining = frequencies.len;
    // Widen before accumulation: even hostile u32 values must not wrap as
    // u32 lanes. The bounded block also makes the final lane reduction safe.
    if (lanes > 1 and remaining >= lanes) {
        var sums: @Vector(lanes, u64) = @splat(0);
        while (remaining >= lanes) {
            const values: @Vector(lanes, u32) = @as(*const [lanes]u32, @ptrCast(cursor)).*;
            sums +%= @as(@Vector(lanes, u64), @intCast(values));
            cursor += lanes;
            remaining -= lanes;
        }
        total = @reduce(.Add, sums);
    }
    while (remaining != 0) : (remaining -= 1) {
        total +%= cursor[0];
        cursor += 1;
    }
    return total;
}

pub const PostingsStreamWriter = struct {
    sink: *Sink,
    positions_sink: *Sink,
    gpa: Allocator,
    df: u32,
    has_positions: bool,
    separate_positions: bool,
    score_ctx: ?BlockScoreCtx,
    offset: u64,
    blocks_start: u64,
    /// Inline skip footer written sequentially after blocks (zero FileSink.patch);
    /// cold position boundaries are appended directly to `.pos`.
    index_entries_len: usize,
    buffers: PostingsBuffers = .{},
    workspace: ?*PostingsWorkspace = null,
    docs: [postings_block_len]u32 = undefined,
    freqs: [postings_block_len]u32 = undefined,
    previous: ?u32 = null,
    count: usize = 0,
    written: u32 = 0,
    block: usize = 0,
    failed: bool = false,
    finished: bool = false,

    pub fn initWithWorkspace(sink: *Sink, positions_sink: *Sink, workspace: *PostingsWorkspace, df: u32, has_positions: bool, score_ctx: ?BlockScoreCtx) Error!PostingsStreamWriter {
        if (workspace.in_use) return error.CorruptFile;
        workspace.in_use = true;
        const buffers = workspace.buffers;
        workspace.buffers = .{};
        var self = PostingsStreamWriter{
            .sink = sink,
            .positions_sink = positions_sink,
            .gpa = workspace.gpa,
            .df = df,
            .has_positions = has_positions,
            .separate_positions = has_positions and df > postings_block_len,
            .score_ctx = score_ctx,
            .offset = sink.pos,
            .blocks_start = sink.pos,
            .index_entries_len = 0,
            .buffers = buffers,
            .workspace = workspace,
        };
        errdefer self.deinit();
        self.buffers.clear();
        const num_blocks = (@as(usize, df) + postings_block_len - 1) / postings_block_len;
        const compact = df > 0 and df < postings_block_len;
        self.index_entries_len = (if (self.separate_positions) @as(usize, 8) else 0) + (if (compact) 0 else num_blocks * 20);
        try self.buffers.entries.resize(workspace.gpa, self.index_entries_len + (if (self.separate_positions) (num_blocks + 1) * 8 else 0));
        @memset(self.buffers.entries.items, 0);
        // Compact (<128 docs) and empty (df == 0) lists have no skip table and
        // emit their header up front. Multi-block lists stream blocks first and
        // append [header][blocks_start][optional pos_dir][skip_table] in finish(),
        // eliminating all FileSink.patch heap copies and finish-time seeks.
        if (compact or df == 0) {
            try writePostingHeader(sink, df, @as(u32, @intCast(num_blocks)) | (if (has_positions) has_positions_flag else 0) | (if (compact) compact_postings_flag else 0));
        }
        return self;
    }

    pub fn deinit(self: *PostingsStreamWriter) void {
        if (self.workspace) |workspace| {
            std.debug.assert(workspace.in_use);
            self.buffers.clear();
            workspace.buffers = self.buffers;
            workspace.in_use = false;
            self.buffers = .{};
            self.workspace = null;
        }
        self.failed = true;
    }
    pub fn append(self: *PostingsStreamWriter, doc: u32, frequency: u32, positions: []const u32) Error!void {
        try self.checkRow(doc, frequency);
        if (self.has_positions) {
            if (positions.len != frequency) return error.CorruptFile;
            for (positions, 0..) |p, i| if (i > 0 and p <= positions[i - 1]) return error.CorruptFile;
        }
        return self.appendValidated(doc, frequency, positions);
    }

    fn checkRow(self: *const PostingsStreamWriter, doc: u32, frequency: u32) Error!void {
        if (self.failed or self.finished or self.written >= self.df or doc == std.math.maxInt(u32) or frequency == 0) return error.CorruptFile;
        if (self.previous) |previous| if (doc <= previous) return error.CorruptFile;
    }

    /// Renumber a posting without rebuilding its document-local positions.
    pub fn appendFrom(self: *PostingsStreamWriter, doc: u32, source: *PostingsIterator) (Error || execution_mod.Error)!void {
        const frequency = source.freq();
        try self.checkRow(doc, frequency);
        if (source.failed or source.exhausted or source.block_loaded < 0 or !source.needs_frequencies or source.has_positions != self.has_positions) return error.CorruptFile;
        errdefer self.failed = true;
        if (self.has_positions) try source.appendPositionGaps(&self.buffers.position_gaps, self.gpa);
        try self.finishRow(doc, frequency);
    }

    fn appendValidated(self: *PostingsStreamWriter, doc: u32, frequency: u32, positions: []const u32) Error!void {
        errdefer self.failed = true;
        if (self.has_positions) {
            try self.buffers.position_gaps.ensureUnusedCapacity(self.gpa, positions.len);
            var previous: u32 = 0;
            for (positions, 0..) |p, i| {
                self.buffers.position_gaps.appendAssumeCapacity(if (i == 0) p else p - previous - 1);
                previous = p;
            }
        }
        try self.finishRow(doc, frequency);
    }

    fn finishRow(self: *PostingsStreamWriter, doc: u32, frequency: u32) Error!void {
        self.docs[self.count] = doc;
        self.freqs[self.count] = frequency;
        self.count += 1;
        self.written += 1;
        self.previous = doc;
        if (self.count == postings_block_len or self.written == self.df) try self.flushBlock();
    }
    fn flushBlock(self: *PostingsStreamWriter) Error!void {
        const block_offset = self.sink.pos - self.blocks_start;
        const compact = self.df > 0 and self.df < postings_block_len;
        var max_freq: u32 = 0;
        var min_norm: u32 = std.math.maxInt(u32);
        if (compact) {
            var encoded: CompactDocuments = .{};
            var previous: u32 = 0;
            for (self.docs[0..self.count], self.freqs[0..self.count], 0..) |doc, frequency, i| {
                encoded.add(if (i == 0) doc else doc - previous - 1, frequency, documentNorm(self.score_ctx, doc));
                previous = doc;
            }
            try encoded.write(self.sink);
        } else {
            for (self.docs[0..self.count], self.freqs[0..self.count]) |doc, frequency| {
                max_freq = @max(max_freq, frequency);
                min_norm = @min(min_norm, documentNorm(self.score_ctx, doc));
            }
            try self.sink.bytes(&.{@intCast(self.count)});
            var gaps: [postings_block_len]u32 = undefined;
            // The previous block's last doc is already stored in the skip
            // table. Reuse that base instead of forcing a large absolute ID
            // into the bit width of every value in this block.
            var previous: ?u32 = if (self.block != 0)
                getU32(self.buffers.entries.items, (if (self.separate_positions) @as(usize, 8) else 0) + (self.block - 1) * 20)
            else
                null;
            for (self.docs[0..self.count], 0..) |doc, i| {
                gaps[i] = if (previous) |base| doc - base - 1 else doc;
                previous = doc;
            }
            try sinkPackVals(self.sink, self.gpa, &self.buffers.scratch, gaps[0..self.count]);
            // Frequency width zero represents the proven all-one block.
            // Membership readers can validate this without decoding a payload.
            if (max_freq == 1) try self.sink.bytes(&.{0}) else try sinkPackVals(self.sink, self.gpa, &self.buffers.scratch, self.freqs[0..self.count]);
        }
        if (self.separate_positions) {
            const boundary = self.buffers.entries.items[self.index_entries_len + self.block * 8 ..][0..8];
            std.mem.writeInt(u64, boundary, self.positions_sink.pos, .little);
            try positions_stream_mod.write(self.positions_sink, self.buffers.position_gaps.items);
        } else if (self.has_positions) try positions_stream_mod.write(self.sink, self.buffers.position_gaps.items);

        if (!compact) {
            const entry = self.buffers.entries.items[(if (self.separate_positions) @as(usize, 8) else 0) + self.block * 20 ..][0..20];
            std.mem.writeInt(u32, entry[0..4], self.docs[self.count - 1], .little);
            std.mem.writeInt(u32, entry[4..8], max_freq, .little);
            std.mem.writeInt(u32, entry[8..12], min_norm, .little);
            std.mem.writeInt(u64, entry[12..20], block_offset, .little);
        }
        self.block += 1;
        self.count = 0;
        self.buffers.position_gaps.clearRetainingCapacity();
    }
    pub fn finish(self: *PostingsStreamWriter) Error!void {
        if (self.failed or self.finished or self.written != self.df or self.count != 0) return error.CorruptFile;
        errdefer self.failed = true;
        if (self.separate_positions) {
            const directory = self.positions_sink.pos;
            std.mem.writeInt(u64, self.buffers.entries.items[0..8], directory, .little);
            std.mem.writeInt(u64, self.buffers.entries.items[self.index_entries_len + self.block * 8 ..][0..8], directory, .little);
            try self.positions_sink.bytes(self.buffers.entries.items[self.index_entries_len..]);
        }
        const compact = self.df > 0 and self.df < postings_block_len;
        if (!compact and self.df != 0) {
            const num_blocks = (@as(usize, self.df) + postings_block_len - 1) / postings_block_len;
            self.offset = self.sink.pos;
            try writePostingHeader(self.sink, self.df, @as(u32, @intCast(num_blocks)) | (if (self.has_positions) has_positions_flag else 0));
            var start_buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &start_buf, self.blocks_start, .little);
            try self.sink.bytes(&start_buf);
            try self.sink.bytes(self.buffers.entries.items[0..self.index_entries_len]);
        }
        self.finished = true;
    }
};

/// 포스팅 이터레이터 — D계층의 핵심 계약.
/// nextDoc/advance는 문서 id 오름차순으로만 이동하며, advance는 스킵 테이블로 블록을 건너뛴다.
/// 현재 문서의 위치는 positions()로 (블록 로드 시 디코드, 버퍼는 iterator 소유).
/// Borrows the image; decoding storage belongs to the supplied cursor arena.
/// Copies after navigation share mutable decoding buffers and are not independent cursors.
pub const PostingsIterator = struct {
    image: []const u8,
    positions_image: []const u8,
    paged_idx: ?storage_io.PagedFile = null,
    paged_pos: ?storage_io.PagedFile = null,
    idx_len: usize = 0,
    pos_len: usize = 0,
    base: usize,
    blocks_start: usize,
    header_len: usize,
    df: u32,
    num_blocks: u32,
    position_stream: ?*positions_stream_mod.Reader = null,
    compact: bool = false,
    compact_max_freq: u32 = 0,
    compact_min_norm: u32 = 0,
    has_positions: bool,
    separate_positions: bool,
    position_directory: u64 = 0,
    /// Populated only when the cold directory is first consumed. The immutable
    /// image proof remains valid for this cursor's lifetime.
    positions_start: usize = 0,
    positions_end: usize = 0,
    needs_frequencies: bool = true,
    arena: Allocator,

    docs_buf: []u32 = &.{},
    freqs_buf: []u32 = &.{},
    block_raw_buf: []u8 = &.{},
    block_raw_len: usize = 0,
    pos_raw_buf: []u8 = &.{},
    pos_buf: std.ArrayList(u32) = .empty,
    pos_section_off: usize = 0,
    block_end: usize = 0,
    block_limit: usize = 0,
    doc_limit: u32 = std.math.maxInt(u32),
    pos_loaded_block: i32 = -1,
    /// First unconsumed document and position after the last materialized slice.
    /// The preceding document remains cached until navigation changes it.
    position_next_doc: usize = 0,
    position_next_offset: usize = 0,
    block_loaded: i32 = -1,
    block_n: usize = 0,
    block_i: usize = 0,
    cur_doc: u32 = std.math.maxInt(u32),
    cur_freq: u32 = 0,
    exhausted: bool = false,
    failed: bool = false,
    shallow_block: ?usize = null,
    shallow_first: u32 = 0,
    shallow_bounds: BlockBounds = undefined,
    loaded_bounds: BlockBounds = undefined,

    pub fn init(arena: Allocator, image: []const u8, positions_image: []const u8, offset: u64, has_positions: bool) Error!PostingsIterator {
        const base = std.math.cast(usize, offset) orelse return error.CorruptFile;
        if (base > image.len or image.len - base < 8) return error.CorruptFile;
        const df = getU32(image, base);
        const tagged_nb = getU32(image, base + 4);
        const compact = tagged_nb & compact_postings_flag != 0;
        const nb = tagged_nb & ~(compact_postings_flag | has_positions_flag);
        if ((tagged_nb & has_positions_flag != 0) != has_positions) return error.CorruptFile;
        if (nb != (@as(u64, df) + postings_block_len - 1) / postings_block_len) return error.CorruptFile;
        const separate_positions = has_positions and nb > 1;
        const header_len: usize = if (compact or df == 0) 8 else if (separate_positions) 24 else 16;
        if (image.len - base < header_len) return error.CorruptFile;
        var blocks_start: usize = base;
        if (compact) {
            if (df == 0 or df >= postings_block_len or image.len - base - 8 < @as(usize, df) + 1) return error.CorruptFile;
        } else if (nb > 0) {
            if (nb > (image.len - base - header_len) / 20) return error.CorruptFile;
            blocks_start = std.math.cast(usize, getU64(image, base + 8)) orelse return error.CorruptFile;
            if (blocks_start > base) return error.CorruptFile;
        }
        return .{
            .image = image,
            .positions_image = positions_image,
            .idx_len = image.len,
            .pos_len = positions_image.len,
            .base = base,
            .blocks_start = blocks_start,
            .header_len = header_len,
            .df = df,
            .num_blocks = nb,
            .compact = compact,
            .has_positions = has_positions,
            .separate_positions = separate_positions,
            .position_directory = if (separate_positions) getU64(image, base + 16) else 0,
            .arena = arena,
        };
    }

    pub fn initSource(arena: Allocator, idx_src: storage_io.ByteSource, pos_src: storage_io.ByteSource, offset: u64, has_positions: bool) Error!PostingsIterator {
        if (idx_src == .slice and pos_src == .slice) {
            return init(arena, idx_src.slice, pos_src.slice, offset, has_positions);
        }
        const idx_len = std.math.cast(usize, idx_src.len()) orelse return error.CorruptFile;
        const pos_len = std.math.cast(usize, pos_src.len()) orelse return error.CorruptFile;
        const base = std.math.cast(usize, offset) orelse return error.CorruptFile;
        if (base > idx_len or idx_len - base < 8) return error.CorruptFile;
        var hdr: [24]u8 = undefined;
        try idx_src.readExact(offset, hdr[0..8]);
        const df = getU32(&hdr, 0);
        const tagged_nb = getU32(&hdr, 4);
        const compact = tagged_nb & compact_postings_flag != 0;
        const nb = tagged_nb & ~(compact_postings_flag | has_positions_flag);
        if ((tagged_nb & has_positions_flag != 0) != has_positions) return error.CorruptFile;
        if (nb != (@as(u64, df) + postings_block_len - 1) / postings_block_len) return error.CorruptFile;
        const separate_positions = has_positions and nb > 1;
        const header_len: usize = if (compact or df == 0) 8 else if (separate_positions) 24 else 16;
        if (idx_len - base < header_len) return error.CorruptFile;
        var blocks_start: usize = base;
        var pos_dir: u64 = 0;
        if (compact) {
            if (df == 0 or df >= postings_block_len or idx_len - base - 8 < @as(usize, df) + 1) return error.CorruptFile;
        } else if (nb > 0) {
            if (nb > (idx_len - base - header_len) / 20) return error.CorruptFile;
            try idx_src.readExact(offset + 8, hdr[8..header_len]);
            blocks_start = std.math.cast(usize, getU64(&hdr, 8)) orelse return error.CorruptFile;
            if (blocks_start > base) return error.CorruptFile;
            if (separate_positions) pos_dir = getU64(&hdr, 16);
        }
        return .{
            .image = idx_src.sliceOrNull() orelse &.{},
            .positions_image = pos_src.sliceOrNull() orelse &.{},
            .paged_idx = if (idx_src == .file) idx_src.file else null,
            .paged_pos = if (pos_src == .file) pos_src.file else null,
            .idx_len = idx_len,
            .pos_len = pos_len,
            .base = base,
            .blocks_start = blocks_start,
            .header_len = header_len,
            .df = df,
            .num_blocks = nb,
            .compact = compact,
            .has_positions = has_positions,
            .separate_positions = separate_positions,
            .position_directory = pos_dir,
            .arena = arena,
        };
    }

    pub fn initMembership(arena: Allocator, image: []const u8, positions_image: []const u8, offset: u64, has_positions: bool) Error!PostingsIterator {
        var it = try init(arena, image, positions_image, offset, has_positions);
        it.needs_frequencies = false;
        return it;
    }
    pub fn initMembershipSource(arena: Allocator, idx_src: storage_io.ByteSource, pos_src: storage_io.ByteSource, offset: u64, has_positions: bool) Error!PostingsIterator {
        var it = try initSource(arena, idx_src, pos_src, offset, has_positions);
        it.needs_frequencies = false;
        return it;
    }
    pub fn initMembershipWithDecodeBuffer(arena: Allocator, image: []const u8, positions_image: []const u8, offset: u64, has_positions: bool, values: []u32) Error!PostingsIterator {
        var it = try initMembership(arena, image, positions_image, offset, has_positions);
        const capacity: usize = @min(postings_block_len, it.df);
        if (values.len < capacity) return error.OutOfMemory;
        it.docs_buf = values[0..capacity];
        return it;
    }
    pub fn initMembershipSourceWithDecodeBuffer(arena: Allocator, idx_src: storage_io.ByteSource, pos_src: storage_io.ByteSource, offset: u64, has_positions: bool, values: []u32) Error!PostingsIterator {
        var it = try initMembershipSource(arena, idx_src, pos_src, offset, has_positions);
        const capacity: usize = @min(postings_block_len, it.df);
        if (values.len < capacity) return error.OutOfMemory;
        it.docs_buf = values[0..capacity];
        return it;
    }
    /// Borrow one caller-owned document/frequency block. The buffer must remain
    /// exclusive to this cursor until it and all returned row slices are dead.
    /// Positions, if requested, still allocate from arena. An undersized buffer
    /// fails here, before either compact or packed decoding can slice it.
    pub fn initWithDecodeBuffer(arena: Allocator, image: []const u8, positions_image: []const u8, offset: u64, has_positions: bool, values: []u32) Error!PostingsIterator {
        var it = try init(arena, image, positions_image, offset, has_positions);
        const capacity: usize = @min(postings_block_len, it.df);
        if (values.len < capacity * 2) return error.OutOfMemory;
        it.docs_buf = values[0..capacity];
        it.freqs_buf = values[capacity..][0..capacity];
        return it;
    }
    pub fn initSourceWithDecodeBuffer(arena: Allocator, idx_src: storage_io.ByteSource, pos_src: storage_io.ByteSource, offset: u64, has_positions: bool, values: []u32) Error!PostingsIterator {
        var it = try initSource(arena, idx_src, pos_src, offset, has_positions);
        const capacity: usize = @min(postings_block_len, it.df);
        if (values.len < capacity * 2) return error.OutOfMemory;
        it.docs_buf = values[0..capacity];
        it.freqs_buf = values[capacity..][0..capacity];
        return it;
    }

    pub fn docFreq(self: *const PostingsIterator) u32 {
        return self.df;
    }
    pub fn doc(self: *const PostingsIterator) u32 {
        return self.cur_doc;
    }
    pub fn freq(self: *const PostingsIterator) u32 {
        return self.cur_freq;
    }
    /// 현재 문서의 위치 슬라이스 (다음 nextDoc/advance까지 유효). 지연 디코드.
    pub fn positions(self: *PostingsIterator) (Error || execution_mod.Error)![]const u32 {
        var scope = execution_mod.borrowCurrent();
        return self.positionsInScope(&scope);
    }

    /// Borrow the caller's synchronous scope through position preparation and
    /// decoding. Allocations refresh the same owner before further charges;
    /// neither the iterator nor the decoder retains the scope after return.
    pub fn positionsInScope(self: *PostingsIterator, scope: *?*execution_mod.Scope) (Error || execution_mod.Error)![]const u32 {
        try execution_mod.chargeScope(scope.*, 1);
        if (self.failed) return error.CorruptFile;
        errdefer self.failed = true;
        if (!self.has_positions) return &.{};
        if (!self.needs_frequencies) return error.CorruptFile;
        try self.ensurePositions(scope);
        return self.pos_buf.items;
    }

    pub const BlockBounds = struct { last_doc: u32, max_freq: u32, min_norm: u32 };

    pub const ShallowBlock = union(enum) {
        /// No block can contain a document at or after the requested target.
        exhausted,
        /// Compact lists have no independent skip table before their first decode.
        unknown,
        block: struct { index: u32, bounds: BlockBounds },
    };

    /// Inspect validated skip metadata without moving doc()/freq()/positions(),
    /// loading a posting block, or allocating decoding storage. The metadata
    /// position is independent of the actual posting position. Backward metadata
    /// queries are permitted; posting movement itself remains monotonic.
    pub fn shallowBlock(self: *PostingsIterator, target: u32) (Error || execution_mod.Error)!ShallowBlock {
        try execution_mod.charge(1);
        if (self.failed) return error.CorruptFile;
        errdefer self.failed = true;
        if (self.df == 0 or target >= self.doc_limit) return .exhausted;
        if (self.compact) {
            if (self.block_loaded < 0) return .unknown;
            const entry = try self.skipEntry(0, .entry);
            if (entry.last_doc < target) return .exhausted;
            return .{ .block = .{ .index = 0, .bounds = .{ .last_doc = entry.last_doc, .max_freq = entry.max_freq, .min_norm = entry.min_norm } } };
        }
        var lo: usize = 0;
        var hi: usize = self.num_blocks;
        if (self.shallow_block) |index| {
            // The borrowed segment image is immutable. Validate metadata when
            // entering an interval, then reuse its proof for subsequent targets.
            if (target >= self.shallow_first and target <= self.shallow_bounds.last_doc)
                return .{ .block = .{ .index = @intCast(index), .bounds = self.shallow_bounds } };
            if (self.shallow_bounds.last_doc < target) lo = index + 1 else hi = index;
        }
        const entry = selected: {
            // A forward metadata cursor usually enters the next interval.
            // Validate that destination once, just as advance probes its next
            // physical block. Backward and unpositioned queries keep the full
            // directory search. A missed probe is excluded from the fallback.
            if (lo != 0 and lo < hi) {
                try execution_mod.charge(1);
                const next = try self.checkedSkipEntry(lo, .entry);
                if (next.last_doc >= target) break :selected next;
                lo += 1;
            }
            while (lo < hi) {
                try execution_mod.charge(1);
                const mid = lo + (hi - lo) / 2;
                const candidate = try self.checkedSkipEntry(mid, .entry);
                if (candidate.last_doc < target) lo = mid + 1 else hi = mid;
            }
            if (lo == self.num_blocks) return .exhausted;
            break :selected try self.checkedSkipEntry(lo, .entry);
        };
        self.shallow_block = lo;
        self.shallow_first = if (lo == 0) 0 else (try self.skipEntry(lo - 1, .entry)).last_doc + 1;
        self.shallow_bounds = .{ .last_doc = entry.last_doc, .max_freq = entry.max_freq, .min_norm = entry.min_norm };
        return .{ .block = .{ .index = @intCast(lo), .bounds = self.shallow_bounds } };
    }

    /// Bounds are available only after document/frequency decoding succeeded.
    /// Integrity validation uses the same accessor for compact and full blocks.
    pub fn blockBounds(self: *const PostingsIterator) ?BlockBounds {
        if (self.failed or self.block_loaded < 0 or self.exhausted) return null;
        return self.loaded_bounds;
    }

    const SkipEntry = struct { last_doc: u32, max_freq: u32, min_norm: u32, off: u64 };
    const RawSkipDemand = enum { document, entry };
    const SkipDemand = enum { entry, load };
    const CheckedBlockContext = struct { entry: SkipEntry, end: usize, base_doc: ?u32 };

    // One metadata validation owner. Only synchronous block loading consumes
    // neighboring fields after validation; shallow probes retain the small entry.
    fn checkedSkipEntry(self: *const PostingsIterator, bi: usize, comptime demand: SkipDemand) Error!(if (demand == .load) CheckedBlockContext else SkipEntry) {
        if (self.compact or bi >= self.num_blocks) return error.CorruptFile;
        const entry = try self.skipEntry(bi, .entry);
        const available = self.base - self.blocks_start;
        if (entry.off >= available or entry.last_doc >= self.doc_limit or entry.max_freq == 0) return error.CorruptFile;
        var base_doc: ?u32 = null;
        var end = self.base;
        if (bi > 0) {
            const previous = try self.skipEntry(bi - 1, .entry);
            if (previous.last_doc >= entry.last_doc or previous.off >= entry.off) return error.CorruptFile;
            if (demand == .load) base_doc = previous.last_doc;
        }
        if (bi + 1 < self.num_blocks) {
            const next = try self.skipEntry(bi + 1, .entry);
            if (next.last_doc <= entry.last_doc or next.off <= entry.off or next.off >= available) return error.CorruptFile;
            if (demand == .load) end = self.blocks_start + @as(usize, @intCast(next.off));
        }
        if (demand == .load) return .{ .entry = entry, .end = end, .base_doc = base_doc };
        return entry;
    }

    // Directory document probes are noncompact and index-bounded by advance;
    // init owns the table extent. Only entry consumers need the other fields.
    // The selected destination still passes checkedSkipEntry before decoding.
    fn skipEntry(self: *const PostingsIterator, bi: usize, comptime demand: RawSkipDemand) Error!(if (demand == .document) u32 else SkipEntry) {
        if (demand == .entry and self.compact) {
            std.debug.assert(bi == 0 and self.block_loaded == 0 and self.block_n != 0);
            return .{ .last_doc = self.docs_buf[self.block_n - 1], .max_freq = self.compact_max_freq, .min_norm = self.compact_min_norm, .off = 8 };
        }
        const e = self.base + self.header_len + bi * 20;
        if (self.paged_idx) |pf| {
            if (demand == .document) {
                var b4: [4]u8 = undefined;
                try pf.readExact(e, &b4);
                return getU32(&b4, 0);
            }
            var b20: [20]u8 = undefined;
            try pf.readExact(e, &b20);
            return .{
                .last_doc = getU32(&b20, 0),
                .max_freq = getU32(&b20, 4),
                .min_norm = getU32(&b20, 8),
                .off = getU64(&b20, 12),
            };
        }
        const last_doc = getU32(self.image, e);
        if (demand == .document) return last_doc;
        return .{
            .last_doc = last_doc,
            .max_freq = getU32(self.image, e + 4),
            .min_norm = getU32(self.image, e + 8),
            .off = getU64(self.image, e + 12),
        };
    }

    /// Mark the iterator exhausted without reading further posting blocks.
    pub fn markExhausted(self: *PostingsIterator) void {
        self.exhausted = true;
        self.cur_doc = std.math.maxInt(u32);
    }

    /// The loaded block is validated before exposing its inclusive document end.
    pub fn blockLastDoc(self: *const PostingsIterator) ?u32 {
        return if (self.blockBounds()) |bounds| bounds.last_doc else null;
    }

    /// Monotone BM25 bound using the exact same parameters as the scorer.
    pub fn blockMaxScoreWith(self: *const PostingsIterator, idf: f32, avgdl: f32, similarity: similarity_mod.BM25) f32 {
        const entry = self.blockBounds() orelse return std.math.inf(f32);
        return idf * similarity.tf(@floatFromInt(entry.max_freq), entry.min_norm, avgdl) * 1.000001;
    }

    fn loadBlock(self: *PostingsIterator, bi: usize, scope: *?*execution_mod.Scope) (Error || execution_mod.Error)!void {
        try execution_mod.chargeScope(scope.*, 1);
        if (bi >= self.num_blocks) return;
        if (self.compact) {
            const allocates = self.docs_buf.len == 0;
            try self.loadCompactBlock();
            if (allocates) scope.* = execution_mod.borrowCurrent();
            return;
        }
        const block = try self.checkedSkipEntry(bi, .load);
        const entry = block.entry;
        self.block_limit = block.end;
        const start_off: usize = self.blocks_start + @as(usize, @intCast(entry.off));
        if (start_off >= self.block_limit) return error.CorruptFile;
        var src_slice: []const u8 = undefined;
        var off: usize = undefined;
        if (self.paged_idx) |pf| {
            const span = self.block_limit - start_off;
            if (self.block_raw_buf.len < span) {
                self.block_raw_buf = try self.arena.alloc(u8, span);
                scope.* = execution_mod.borrowCurrent();
            }
            try pf.readExact(start_off, self.block_raw_buf[0..span]);
            self.block_raw_len = span;
            src_slice = self.block_raw_buf[0..span];
            off = 0;
        } else {
            src_slice = self.image[0..self.block_limit];
            off = start_off;
        }
        const n = src_slice[off];
        if (n == 0 or n != @min(postings_block_len, self.df - @as(usize, bi) * postings_block_len)) return error.CorruptFile;
        off += 1;
        if (self.docs_buf.len == 0) {
            // The cursor arena owns one reusable decoding allocation. Rare terms
            // need only their actual posting count, not a full block per cursor.
            const capacity: usize = @min(postings_block_len, self.df);
            const values = try self.arena.alloc(u32, capacity * (if (self.needs_frequencies) @as(usize, 2) else 1));
            scope.* = execution_mod.borrowCurrent();
            self.docs_buf = values[0..capacity];
            self.freqs_buf = values[capacity..];
        }
        // These fields are tentative until decoding and endpoint checks finish.
        // Public navigation poisons the iterator on failure before any borrow.
        self.block_n = n;
        self.block_loaded = @intCast(bi);
        // 문서 갭 → 절대 문서 id
        off = try posting_values.readDocuments(src_slice, off, n, self.docs_buf[0..n], block.base_doc);
        // 빈도
        if (self.needs_frequencies) {
            off = try posting_values.readFrequencies(src_slice, off, n, self.freqs_buf[0..n], entry.max_freq);
        } else off = try posting_values.validateFrequencies(src_slice, off, n, entry.max_freq);
        if (self.docs_buf[n - 1] != entry.last_doc) return error.CorruptFile;
        if (block.base_doc) |previous| if (self.docs_buf[0] <= previous) return error.CorruptFile;

        self.loaded_bounds = .{ .last_doc = entry.last_doc, .max_freq = entry.max_freq, .min_norm = entry.min_norm };
        if (self.paged_idx != null) {
            self.block_end = start_off + off;
            if ((!self.has_positions or self.separate_positions) and bi + 1 < self.num_blocks and self.block_end != self.block_limit) return error.CorruptFile;
            self.pos_section_off = off;
        } else {
            self.block_end = off;
            if ((!self.has_positions or self.separate_positions) and bi + 1 < self.num_blocks and off != self.block_limit) return error.CorruptFile;
            // 위치 섹션의 시작만 기록 — 디코드는 positions() 호출 시 지연 수행.
            // Position-free consumers do not decode the bounded position stream.
            self.pos_section_off = off;
        }
        self.pos_loaded_block = -1;
    }

    fn loadCompactBlock(self: *PostingsIterator) Error!void {
        const n: usize = self.df;
        const compact_slice: []const u8 = if (self.paged_idx) |pf| blk_cp: {
            // Compact list holds at most 127 docs: max 5B norm + 127 * (10B + 5B) = 1910B.
            const avail = self.idx_len - (self.base + 8);
            const want: usize = @min(avail, 2048);
            if (self.block_raw_buf.len < want) {
                self.block_raw_buf = try self.arena.alloc(u8, want);
            }
            try pf.readExact(self.base + 8, self.block_raw_buf[0..want]);
            self.block_raw_len = want;
            break :blk_cp self.block_raw_buf[0..want];
        } else self.image[self.base + 8 ..];
        var cursor = varint.Cursor.init(compact_slice);
        const min_norm = cursor.readU32() catch return error.CorruptFile;
        if (self.docs_buf.len == 0) {
            const values = try self.arena.alloc(u32, n * (if (self.needs_frequencies) @as(usize, 2) else 1));
            self.docs_buf = values[0..n];
            self.freqs_buf = values[n..];
        }
        if (self.docs_buf.len < n or (self.needs_frequencies and self.freqs_buf.len < n)) return error.CorruptFile;
        var previous: u32 = 0;
        var max_freq: u32 = 0;
        // At most 127 rows, like the bounded packed decoder. loadBlock charged
        // once for decoding; nextDoc/nextDocs charge every consumed document.
        for (0..n) |i| {
            const combined = cursor.readU64() catch return error.CorruptFile;
            if (combined >> 1 > std.math.maxInt(u32)) return error.CorruptFile;
            const gap: u32 = @intCast(combined >> 1);
            const doc_id = if (i == 0) gap else try checkedGap(previous, gap);
            if (doc_id >= self.doc_limit) return error.CorruptFile;
            const frequency = if (combined & 1 != 0) 1 else cursor.readU32() catch return error.CorruptFile;
            if (frequency == 0 or (combined & 1 == 0 and frequency == 1)) return error.CorruptFile;
            self.docs_buf[i] = doc_id;
            if (self.needs_frequencies) self.freqs_buf[i] = frequency;
            previous = doc_id;
            max_freq = @max(max_freq, frequency);
        }
        self.compact_min_norm = min_norm;
        self.compact_max_freq = max_freq;
        self.loaded_bounds = .{ .last_doc = self.docs_buf[n - 1], .max_freq = max_freq, .min_norm = min_norm };
        self.block_n = n;
        self.block_end = self.base + 8 + cursor.pos;
        self.block_limit = self.idx_len;
        self.pos_section_off = self.block_end;
        self.pos_loaded_block = -1;
        self.block_loaded = 0;
    }

    /// Cold framing is consumed only by positions(). The directory extent and
    /// endpoints are checked once for the immutable term; each block span is
    /// checked once when its existing decoder is reset. No payload is copied.
    fn positionBytes(self: *PostingsIterator, scope: *?*execution_mod.Scope, total_positions: usize) (Error || execution_mod.Error)![]const u8 {
        if (!self.separate_positions) {
            if (self.paged_idx) |pf| {
                if (!self.compact) {
                    if (self.pos_section_off > self.block_raw_len) return error.CorruptFile;
                    return self.block_raw_buf[self.pos_section_off..self.block_raw_len];
                }
                if (self.pos_section_off > self.idx_len) return error.CorruptFile;
                const avail = self.idx_len - self.pos_section_off;
                // Position stream encodes at most 5B/pos + 64B framing overhead.
                const max_pos_bytes = std.math.add(usize, 64, std.math.mul(usize, total_positions, 5) catch avail) catch avail;
                const want: usize = @min(avail, max_pos_bytes);
                if (self.pos_raw_buf.len < want) {
                    self.pos_raw_buf = try self.arena.alloc(u8, want);
                    scope.* = execution_mod.borrowCurrent();
                }
                try pf.readExact(self.pos_section_off, self.pos_raw_buf[0..want]);
                return self.pos_raw_buf[0..want];
            }
            if (self.pos_section_off > self.block_limit) return error.CorruptFile;
            return self.image[self.pos_section_off..self.block_limit];
        }
        const directory = std.math.cast(usize, self.position_directory) orelse return error.CorruptFile;
        if (self.paged_pos) |pf| {
            if (self.positions_end == 0) {
                try execution_mod.chargeScope(scope.*, 1);
                if (directory > self.pos_len or @as(u64, self.num_blocks) + 1 > (self.pos_len - directory) / 8) return error.CorruptFile;
                var b8: [8]u8 = undefined;
                try pf.readExact(directory, &b8);
                const first = getU64(&b8, 0);
                try pf.readExact(directory + @as(u64, self.num_blocks) * 8, &b8);
                const sentinel = getU64(&b8, 0);
                if (first >= directory or sentinel != directory) return error.CorruptFile;
                self.positions_start = @intCast(first);
                self.positions_end = directory + (@as(usize, self.num_blocks) + 1) * 8;
            }
            try execution_mod.chargeScope(scope.*, 1);
            const at = directory + @as(usize, @intCast(self.block_loaded)) * 8;
            var b16: [16]u8 = undefined;
            try pf.readExact(at, &b16);
            const begin = getU64(&b16, 0);
            const end = getU64(&b16, 8);
            if (begin < self.positions_start or begin >= end or end > directory) return error.CorruptFile;
            const span: usize = @intCast(end - begin);
            if (self.pos_raw_buf.len < span) {
                self.pos_raw_buf = try self.arena.alloc(u8, span);
                scope.* = execution_mod.borrowCurrent();
            }
            try pf.readExact(begin, self.pos_raw_buf[0..span]);
            return self.pos_raw_buf[0..span];
        }
        if (self.positions_end == 0) {
            try execution_mod.chargeScope(scope.*, 1);
            if (directory > self.positions_image.len or @as(u64, self.num_blocks) + 1 > (self.positions_image.len - directory) / 8) return error.CorruptFile;
            const first = getU64(self.positions_image, directory);
            if (first >= directory or getU64(self.positions_image, directory + @as(usize, self.num_blocks) * 8) != directory) return error.CorruptFile;
            self.positions_start = @intCast(first);
            self.positions_end = directory + (@as(usize, self.num_blocks) + 1) * 8;
        }
        try execution_mod.chargeScope(scope.*, 1);
        const at = directory + @as(usize, @intCast(self.block_loaded)) * 8;
        const begin = getU64(self.positions_image, at);
        const end = getU64(self.positions_image, at + 8);
        if (begin < self.positions_start or begin >= end or end > directory) return error.CorruptFile;
        return self.positions_image[@intCast(begin)..@intCast(end)];
    }

    const PositionCharge = struct {
        scope: *?*execution_mod.Scope,
        pub fn charge(self: @This(), amount: usize) execution_mod.Error!void {
            return execution_mod.chargeScope(self.scope.*, amount);
        }
    };

    /// Materialize only the current document. Public entry checks and failure
    /// poisoning belong to positionsInScope; this owner controls all transitions.
    /// Keep this private document-read chain in the public entry's frame.
    /// Block preparation and physical decoding retain their shared cold paths.
    inline fn ensurePositions(self: *PostingsIterator, scope: *?*execution_mod.Scope) (Error || execution_mod.Error)!void {
        if (self.block_loaded < 0 or self.exhausted) return error.CorruptFile;
        if (self.pos_loaded_block != self.block_loaded) try self.preparePositionBlock(scope);
        if (self.position_next_doc == self.block_i + 1 and self.pos_buf.items.len != 0) return;
        try self.readCurrentPositions(scope);
    }

    /// Establish framing and positive-frequency bounds once per posting block.
    /// Document movement within that block keeps this proof; load/reset replaces it.
    fn preparePositionBlock(self: *PostingsIterator, scope: *?*execution_mod.Scope) (Error || execution_mod.Error)!void {
        const execution = execution_mod;
        const Reader = positions_stream_mod.Reader;
        // Visit each frequency once: the prefix is also the first requested
        // document offset, rather than summing it again after reset.
        const prefix = try sumPostingFrequencies(self.freqs_buf[0..self.block_i]);
        const suffix = try sumPostingFrequencies(self.freqs_buf[self.block_i..self.block_n]);
        const total = std.math.add(usize, prefix, suffix) catch return error.CorruptFile;
        try execution.chargeScope(scope.*, self.block_n + total / 128 + (if (total < 128) total else 0));
        const bytes = try self.positionBytes(scope, total);
        if (self.position_stream == null) {
            self.position_stream = try self.arena.create(Reader);
            scope.* = execution.borrowCurrent();
        }
        const state = self.position_stream.?;
        try state.reset(bytes, total);
        if (self.separate_positions) {
            if (state.encoded_len != bytes.len) return error.CorruptFile;
        } else {
            if (self.paged_idx != null and !self.compact) {
                self.block_end = self.block_end + state.encoded_len;
            } else {
                self.block_end = self.pos_section_off + state.encoded_len;
            }
            if (@as(u32, @intCast(self.block_loaded)) + 1 < self.num_blocks and self.block_end != self.block_limit) return error.CorruptFile;
        }
        self.pos_loaded_block = self.block_loaded;
        self.pos_buf.clearRetainingCapacity();
        self.position_next_doc = self.block_i;
        self.position_next_offset = prefix;
    }

    fn currentPositionOffset(self: *PostingsIterator, scope: ?*execution_mod.Scope) execution_mod.Error!usize {
        if (self.block_i < self.position_next_doc) {
            self.position_next_doc = 0;
            self.position_next_offset = 0;
        }
        try execution_mod.chargeScope(scope, self.block_i - self.position_next_doc);
        // Initial preparation checked the full positive frequency sum against
        // host size. This cursor only consumes a subset of that same immutable
        // block; offset + current frequency is therefore within reader.total.
        // Loading another posting block invalidates pos_loaded_block above.
        const skipped = if (self.position_next_doc == self.block_i) @as(usize, 0) else @as(usize, @intCast(sumBoundedFrequencies(self.freqs_buf[self.position_next_doc..self.block_i])));
        return self.position_next_offset +% skipped;
    }

    fn appendPositionGaps(self: *PostingsIterator, output: *std.ArrayList(u32), allocator: Allocator) (Error || execution_mod.Error)!void {
        errdefer self.failed = true;
        var scope = execution_mod.borrowCurrent();
        try execution_mod.chargeScope(scope, 1);
        if (self.pos_loaded_block != self.block_loaded) try self.preparePositionBlock(&scope);
        const offset = try self.currentPositionOffset(scope);
        const count = self.freq();
        const grows = count > output.capacity - output.items.len;
        const gaps = try output.addManyAsSlice(allocator, count);
        if (grows) scope = execution_mod.borrowCurrent();
        try self.position_stream.?.read(offset, gaps, PositionCharge{ .scope = &scope });
        try execution_mod.chargeScope(scope, gaps.len);
        // First gap is absolute; each later gap adds at least one. Nonnegative
        // increments make the final u32 bound sufficient for every position.
        // Both the count and each gap fit u32, so their sum plus count-1 fits u64.
        var last: u64 = gaps.len - 1;
        for (gaps) |gap| last += gap;
        if (last > std.math.maxInt(u32)) return error.CorruptFile;
        self.pos_buf.clearRetainingCapacity();
        self.position_next_doc = self.block_i + 1;
        self.position_next_offset = offset +% gaps.len;
    }

    inline fn readCurrentPositions(self: *PostingsIterator, scope: *?*execution_mod.Scope) (Error || execution_mod.Error)!void {
        const execution = execution_mod;
        const reader = self.position_stream.?;
        const offset = try self.currentPositionOffset(scope.*);
        const count = self.freqs_buf[self.block_i];
        const grows = count > self.pos_buf.capacity;
        try self.pos_buf.resize(self.arena, count);
        if (grows) scope.* = execution.borrowCurrent();
        // Consume this logical document directly in the cursor's frame. Keep
        // Reader's public function ABI while avoiding an extra forwarding frame.
        try @call(.always_inline, positions_stream_mod.Reader.readPositions, .{ reader, offset, self.pos_buf.items, PositionCharge{ .scope = scope } });
        // Same-block frequency preparation owns the range proof; decoding still
        // validates tail contents and every position overflow before publication.
        self.position_next_doc = self.block_i + 1;
        self.position_next_offset = offset +% count;
    }

    const SlotOrigin = enum { navigation, borrower };

    /// The decoded block owner established both buffer capacities before
    /// navigation. Internal callers select a slot below block_n; moving within
    /// that block or allocating position scratch does not replace its buffers.
    /// Public borrow publication retains checked access: its slot comes from
    /// the caller's token, rather than this owner's navigation decision.
    fn setCurrentDocument(self: *PostingsIterator, i: usize, comptime origin: SlotOrigin) void {
        self.block_i = i;
        self.cur_doc = if (origin == .borrower) self.docs_buf[i] else self.docs_buf.ptr[i];
        self.cur_freq = if (self.needs_frequencies)
            (if (origin == .borrower) self.freqs_buf[i] else self.freqs_buf.ptr[i])
        else
            0;
    }

    /// 다음 문서로. 더 없으면 false.
    pub fn nextDoc(self: *PostingsIterator) (Error || execution_mod.Error)!bool {
        var scope = execution_mod.borrowCurrent();
        return self.nextDocInScope(&scope);
    }

    /// Same-thread navigation shares the caller's scope with position reads.
    /// No scope is retained; decoding allocations refresh the caller's borrow.
    pub fn nextDocInScope(self: *PostingsIterator, scope: *?*execution_mod.Scope) (Error || execution_mod.Error)!bool {
        try execution_mod.chargeScope(scope.*, 1);
        if (self.failed) return error.CorruptFile;
        errdefer self.failed = true;
        if (self.exhausted) return false;
        if (self.block_loaded >= 0 and self.block_i + 1 < self.block_n) {
            self.setCurrentDocument(self.block_i + 1, .navigation);
            return true;
        }
        // 다음 블록
        const next_block: usize = @intCast(self.block_loaded + 1);
        if (next_block >= self.num_blocks) {
            self.exhausted = true;
            self.cur_doc = std.math.maxInt(u32);
            return false;
        }
        try self.loadBlock(next_block, scope);
        self.setCurrentDocument(0, .navigation);
        return true;
    }

    /// Consume the remaining documents in the next decoded block (at most 128).
    /// The borrowed slice lasts until the next cursor movement. Position/frequency
    /// access afterwards refers to its last document. All document steps are charged.
    pub fn nextDocs(self: *PostingsIterator) (Error || execution_mod.Error)!?[]const u32 {
        if (!try self.nextDoc()) return null;
        errdefer self.failed = true;
        const first = self.block_i;
        try execution_mod.charge(self.block_n - first - 1);
        const docs = self.docs_buf[first..self.block_n];
        self.setCurrentDocument(self.block_n - 1, .navigation);
        return docs;
    }

    pub const DocFreqBatch = struct {
        docs: []const u32,
        freqs: []const u32,
    };

    fn currentBlockEndBefore(self: *const PostingsIterator, end_exclusive: u64) usize {
        if (self.docs_buf[self.block_n - 1] < end_exclusive) return self.block_n;
        return self.block_i + block_search_mod.lowerBound(self.docs_buf[self.block_i..self.block_n], @intCast(end_exclusive));
    }

    /// Borrow the current document and the rest of its decoded block below end.
    /// No block is loaded and no storage is allocated. A nonempty result leaves
    /// doc()/freq()/positions() on its last row; nextDoc() then advances past it.
    /// The slices last until the next cursor movement, like nextDocs(). An
    /// exhausted cursor or an end at/before doc() returns empty without moving.
    /// Calling before positioning is CorruptFile and poisons the cursor. Only
    /// newly consumed rows (len - 1) are charged; the current row was charged by
    /// the movement that positioned it. Cancellation/work failure also poisons.
    pub fn currentBlockBefore(self: *PostingsIterator, end_exclusive: u64) (Error || execution_mod.Error)!DocFreqBatch {
        const batch = try self.borrowCurrentBlock();
        errdefer self.failed = true;
        if (batch.docs.len == 0) return batch;
        const first = self.block_i;
        const end = self.currentBlockEndBefore(end_exclusive);
        try execution_mod.charge(if (end > first) end - first - 1 else 0);
        const count = end - first;
        const result = DocFreqBatch{ .docs = batch.docs[0..count], .freqs = if (self.needs_frequencies) batch.freqs[0..count] else &.{} };
        if (count != 0) self.setCurrentDocument(end - 1, .navigation);
        return result;
    }

    /// Borrow without advancing or prepaying an unconsumed tail. The synchronous
    /// consumer accounts visits before work; movement invalidates both slices.
    pub inline fn borrowCurrentBlock(self: *PostingsIterator) (Error || execution_mod.Error)!DocFreqBatch {
        if (self.failed) return error.CorruptFile;
        errdefer self.failed = true;
        if (self.exhausted) {
            try execution_mod.charge(0);
            return .{ .docs = &.{}, .freqs = &.{} };
        }
        if (self.block_loaded < 0 or self.block_n == 0 or self.block_i >= self.block_n or
            self.block_n > self.docs_buf.len or (self.needs_frequencies and self.block_n > self.freqs_buf.len)) return error.CorruptFile;
        const first = self.block_i;
        return .{ .docs = self.docs_buf[first..self.block_n], .freqs = if (self.needs_frequencies) self.freqs_buf[first..self.block_n] else &.{} };
    }

    pub const BorrowedPosition = struct {
        owner: *PostingsIterator,
        docs: []const u32,
        at: usize,

        /// Publish the first unconsumed absolute slot from a valid nonempty
        /// borrow. The caller keeps at between its initial value and docs.len,
        /// accounts visits before publication, and performs no other cursor movement
        /// during the borrow. After commit (including failure), neither this
        /// token nor its old slices may be used again. At docs.len, the last row
        /// stays current so advance/nextDoc can move beyond the decoded block.
        // Keep this small publication boundary transparent to its owning loop.
        pub inline fn commit(self: *const BorrowedPosition) execution_mod.Error!void {
            errdefer self.owner.failed = true;
            try execution_mod.charge(1);
            self.owner.setCurrentDocument(if (self.at < self.docs.len) self.at else self.docs.len - 1, .borrower);
        }
    };

    /// Retain the existing borrow validation, EOF result and loadBlock's row
    /// proof. A nonempty token's position is absolute within the full decoded
    /// block; publishing it never loads a block or allocates storage.
    pub fn borrowPosition(self: *PostingsIterator) (Error || execution_mod.Error)!BorrowedPosition {
        const batch = try self.borrowCurrentBlock();
        if (batch.docs.len == 0) return .{ .owner = self, .docs = &.{}, .at = 0 };
        return .{ .owner = self, .docs = self.docs_buf[0..self.block_n], .at = self.block_i };
    }

    /// Commit a fully visited borrow, then move sequentially. A partial consumer
    /// must instead release its borrow and advance to its proven skip target.
    pub fn finishCurrentBlock(self: *PostingsIterator) (Error || execution_mod.Error)!bool {
        std.debug.assert(!self.failed and !self.exhausted and self.block_loaded >= 0 and self.block_n != 0);
        self.setCurrentDocument(self.block_n - 1, .navigation);
        return self.nextDoc();
    }

    /// target 이상의 다음 문서로 (스킵 테이블 점프). 더 없으면 false.
    pub fn advance(self: *PostingsIterator, target: u32) (Error || execution_mod.Error)!bool {
        var scope = execution_mod.borrowCurrent();
        return self.advanceInScope(target, &scope);
    }

    /// Shares the same checked movement core as the public raw entry.
    pub fn advanceInScope(self: *PostingsIterator, target: u32, scope: *?*execution_mod.Scope) (Error || execution_mod.Error)!bool {
        try execution_mod.chargeScope(scope.*, 1);
        if (self.failed) return error.CorruptFile;
        errdefer self.failed = true;
        if (self.exhausted) return false;
        if (self.cur_doc >= target and self.block_loaded >= 0) return true;
        if (self.compact and self.block_loaded < 0) {
            // There is no on-disk skip entry. Decode before consulting the
            // document buffer, including a first seek beyond the term's end.
            try self.loadBlock(0, scope);
            self.setCurrentDocument(0, .navigation);
            if (self.cur_doc >= target) return true;
        }
        // 현재 블록 내 탐색
        if (self.block_loaded >= 0 and target <= self.docs_buf.ptr[self.block_n - 1]) {
            // The decoded block is strictly increasing and target > cur_doc.
            // Reuse the cursor's successor before searching the whole block.
            const next = self.block_i + 1;
            // A successful load proved a nonempty bounded block. Strictly
            // increasing rows plus cur_doc < target <= last prove next < n.
            if (self.docs_buf.ptr[next] >= target) {
                self.setCurrentDocument(next, .navigation);
                return true;
            }
            // Full blocks use the fixed schedule on their validated 128 rows.
            // Since target > cur_doc, searching the full block cannot move back.
            const found = if (self.block_n == postings_block_len)
                // loadBlock proved 128 initialized rows. The last-row check
                // above proves a successor; no total-search framing is needed.
                block_search_mod.lowerBoundFull(self.docs_buf.ptr[0..postings_block_len], target)
            else
                self.block_i + 1 + block_search_mod.lowerBound(self.docs_buf[self.block_i + 1 .. self.block_n], target);
            if (found < self.block_n) {
                self.setCurrentDocument(found, .navigation);
                return true;
            }
        }
        // 스킵 테이블에서 target을 포함하는 첫 블록 찾기 (last_doc 오름차순)
        var lo: usize = if (self.block_loaded >= 0) @as(usize, @intCast(self.block_loaded + 1)) else 0;
        var hi: usize = self.num_blocks;
        // A shallow seek already selected this immutable metadata interval.
        // Reuse its destination, but still validate/decode through loadBlock.
        if (self.shallow_block) |selected| {
            if (selected >= lo and target >= self.shallow_first and target <= self.shallow_bounds.last_doc) {
                lo = selected;
                hi = selected;
            }
        }
        // Probe the next physical block before searching the directory. The
        // selected destination still goes through loadBlock's checks below.
        if (lo < hi and (try self.skipEntry(lo, .document)) >= target) hi = lo;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if ((try self.skipEntry(mid, .document)) < target) lo = mid + 1 else hi = mid;
        }
        if (lo >= self.num_blocks) {
            self.exhausted = true;
            self.cur_doc = std.math.maxInt(u32);
            return false;
        }
        try self.loadBlock(lo, scope);
        const found = block_search_mod.lowerBound(self.docs_buf[0..self.block_n], target);
        // The selected skip entry and decoded final document were validated.
        // A missing successor here contradicts that proof; do not silently move on.
        if (found == self.block_n) return error.CorruptFile;
        self.setCurrentDocument(found, .navigation);
        return true;
    }
};

const ExpandedPostings = struct {
    doc_ids: []u32,
    freqs: []u32,
    positions: []u32,

    fn deinit(self: ExpandedPostings, gpa: Allocator) void {
        gpa.free(self.doc_ids);
        gpa.free(self.freqs);
        gpa.free(self.positions);
    }
};

fn expandPostings(
    gpa: Allocator,
    image: []const u8,
    positions_image: []const u8,
    offset: u64,
    has_positions: bool,
) (Error || execution_mod.Error)!ExpandedPostings {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var it = try PostingsIterator.init(scratch.allocator(), image, positions_image, offset, has_positions);
    const docs = try gpa.alloc(u32, it.df);
    errdefer gpa.free(docs);
    const freqs = try gpa.alloc(u32, it.df);
    errdefer gpa.free(freqs);
    var pos_list: std.ArrayList(u32) = .empty;
    errdefer pos_list.deinit(gpa);
    var done: usize = 0;
    while (try it.nextDoc()) {
        if (done >= docs.len) return error.CorruptFile;
        docs[done] = it.doc();
        freqs[done] = it.freq();
        if (has_positions) try pos_list.appendSlice(gpa, try it.positions());
        done += 1;
    }
    if (done != docs.len) return error.CorruptFile;
    return .{ .doc_ids = docs, .freqs = freqs, .positions = try pos_list.toOwnedSlice(gpa) };
}

pub fn postingsDocFreq(image: []const u8, offset: u64) Error!u32 {
    const base: usize = @intCast(offset);
    if (base > image.len or image.len - base < 8) return error.CorruptFile;
    const it = try PostingsIterator.init(std.heap.page_allocator, image, &.{}, offset, getU32(image, base + 4) & has_positions_flag != 0);
    return it.docFreq();
}

pub fn postingsDocFreqSource(idx_src: storage_io.ByteSource, offset: u64) Error!u32 {
    if (idx_src == .slice) return postingsDocFreq(idx_src.slice, offset);
    var hdr: [8]u8 = undefined;
    try idx_src.readExact(offset, &hdr);
    const it = try PostingsIterator.initSource(std.heap.page_allocator, idx_src, .{ .slice = &.{} }, offset, getU32(&hdr, 4) & has_positions_flag != 0);
    return it.docFreq();
}

/// Optional model providers are the only normal consumer of total term
/// frequency. Decode that requested posting list instead of retaining one
/// duplicate record for every term in every opened segment.
pub fn postingsTotalTermFreq(image: []const u8, positions_image: []const u8, offset: u64, has_positions: bool) (Error || execution_mod.Error)!u64 {
    return postingsTotalTermFreqSource(.{ .slice = image }, .{ .slice = positions_image }, offset, has_positions);
}

pub fn postingsTotalTermFreqSource(idx_src: storage_io.ByteSource, pos_src: storage_io.ByteSource, offset: u64, has_positions: bool) (Error || execution_mod.Error)!u64 {
    var storage: [postings_block_len * 2 * @sizeOf(u32) + @alignOf(u32)]u8 align(@alignOf(u32)) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var arena = std.heap.ArenaAllocator.init(if (idx_src == .slice) fixed.allocator() else std.heap.page_allocator);
    defer if (idx_src != .slice) arena.deinit();
    var postings = try PostingsIterator.initSource(if (idx_src == .slice) fixed.allocator() else arena.allocator(), idx_src, pos_src, offset, has_positions);
    var total: u64 = 0;
    while (try postings.nextDoc()) total = std.math.add(u64, total, postings.freq()) catch return error.CorruptFile;
    return total;
}

// Keep the public codec API as aliases to the one current-format implementation.
pub const packVals = posting_values.pack;

/// Sink용 packVals — 호출자가 제공한 스크래치 리스트 재사용 (블록당 할당 회피).
fn sinkPackVals(sink: *Sink, gpa: Allocator, scratch: *std.ArrayList(u8), vals: []const u32) Error!void {
    scratch.clearRetainingCapacity();
    try packVals(scratch, gpa, vals);
    try sink.bytes(scratch.items);
}

const writePostings = test_postings.writePostings;
const appendPostings = test_postings.appendPostings;

test "packed postings reject truncation invalid framing and noncanonical tails" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const values = [_]u32{ 1, 2, 15, 4294967295, 3, 77 };
    try packVals(&out, gpa, &values);
    var decoded: [6]u32 = undefined;
    const max_f = std.math.maxInt(u32);
    _ = try posting_values.readFrequencies(out.items, 0, values.len, &decoded, max_f);
    try std.testing.expectEqualSlices(u32, &values, &decoded);
    for (0..out.items.len) |len| try std.testing.expectError(error.CorruptFile, posting_values.readFrequencies(out.items[0..len], 0, values.len, &decoded, max_f));
    out.items[0] = 33;
    try std.testing.expectError(error.CorruptFile, posting_values.readFrequencies(out.items, 0, values.len, &decoded, max_f));
    try std.testing.expectError(error.CorruptFile, posting_values.readFrequencies(&.{ 0xff, 0x80, 0 }, 0, 1, &decoded, max_f));
    try std.testing.expectError(error.CorruptFile, posting_values.readFrequencies(&.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0x10 }, 0, 1, &decoded, max_f));
    try std.testing.expectError(error.CorruptFile, posting_values.readFrequencies(out.items, std.math.maxInt(usize), 1, &decoded, max_f));
}

test "postings roundtrip with positions" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var positions_out: std.ArrayList(u8) = .empty;
    defer positions_out.deinit(gpa);
    const docs = [_]u32{ 0, 3, 10, 11 };
    const freqs = [_]u32{ 2, 1, 5, 1 };
    const pos = [_]u32{ 0, 5, 2, 7, 8, 9, 10, 11, 3 };
    const off = try appendPostings(&out, &positions_out, gpa, &docs, &freqs, &pos, true);
    var ep = try expandPostings(gpa, out.items, positions_out.items, off, true);
    defer ep.deinit(gpa);
    try std.testing.expectEqualSlices(u32, &docs, ep.doc_ids);
    try std.testing.expectEqualSlices(u32, &freqs, ep.freqs);
    try std.testing.expectEqualSlices(u32, &pos, ep.positions);
}

test "single positionless posting preserves document frequency and empty positions" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var positions_out: std.ArrayList(u8) = .empty;
    defer positions_out.deinit(gpa);
    const docs = [_]u32{7};
    const freqs = [_]u32{1};
    const off = try appendPostings(&out, &positions_out, gpa, &docs, &freqs, &.{}, false);
    var ep = try expandPostings(gpa, out.items, positions_out.items, off, false);
    defer ep.deinit(gpa);
    try std.testing.expectEqualSlices(u32, &docs, ep.doc_ids);
    try std.testing.expectEqualSlices(u32, &freqs, ep.freqs);
    try std.testing.expectEqual(@as(usize, 0), ep.positions.len);
}

test "postings iterator: nextDoc/advance/positions" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var positions_out: std.ArrayList(u8) = .empty;
    defer positions_out.deinit(gpa);
    // 300 포스팅 (블록 경계 128 넘김), 희소 간격
    var docs: [300]u32 = undefined;
    var freqs: [300]u32 = undefined;
    var pos: [900]u32 = undefined;
    for (0..300) |i| {
        docs[i] = @intCast(i * 7 + (i % 3)); // 비규칙 간격
        freqs[i] = 1 + @as(u32, @intCast(i % 3));
    }
    var pi: usize = 0;
    for (0..300) |i| {
        var j: u32 = 0;
        while (j < freqs[i]) : (j += 1) {
            pos[pi] = j * 5 + @as(u32, @intCast(i));
            pi += 1;
        }
    }
    const off = try appendPostings(&out, &positions_out, gpa, &docs, &freqs, pos[0..pi], true);
    // Document navigation must not allocate position storage, even across blocks.
    var decode_storage: [postings_block_len * 2]u32 = undefined;
    var no_memory = std.heap.FixedBufferAllocator.init(std.mem.asBytes(&decode_storage));
    var docs_only = try PostingsIterator.init(no_memory.allocator(), out.items, positions_out.items, off, true);
    try std.testing.expect(try docs_only.nextDoc());
    try std.testing.expect(try docs_only.advance(docs[200]));
    try std.testing.expectEqual(docs[200], docs_only.doc());
    try std.testing.expectError(error.OutOfMemory, docs_only.positions());
    try std.testing.expectError(error.CorruptFile, docs_only.nextDoc());

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var it = try PostingsIterator.init(arena, out.items, positions_out.items, off, true);
    try std.testing.expectEqual(@as(u32, 300), it.docFreq());
    // nextDoc 순차
    try std.testing.expect(try it.nextDoc());
    try std.testing.expectEqual(docs[0], it.doc());
    try std.testing.expectEqual(freqs[0], it.freq());
    const p0 = try it.positions();
    try std.testing.expectEqual(freqs[0], @as(u32, @intCast(p0.len)));
    try std.testing.expectEqual(pos[0], p0[0]);

    // advance 점프 (블록 건너뛰기)
    const target: u32 = 200 * 7; // 대략 200번째 근처
    try std.testing.expect(try it.advance(target));
    try std.testing.expect(it.doc() >= target);
    // 순차 계속
    var expect_i: usize = 0;
    while (expect_i < 300 and docs[expect_i] < target) expect_i += 1;
    try std.testing.expectEqual(docs[expect_i], it.doc());
    try std.testing.expect(try it.nextDoc());
    try std.testing.expectEqual(docs[expect_i + 1], it.doc());
    // 끝까지 소진
    while (try it.nextDoc()) {}
    try std.testing.expectEqual(std.math.maxInt(u32), it.doc());
    // Exhaustion is terminal: backward advance must not revive the last hit.
    try std.testing.expect(!(try it.advance(0)));
    try std.testing.expect(!(try it.nextDoc()));
    // 끝 넘어 advance
    try std.testing.expect(!(try it.advance(std.math.maxInt(u32))));
}

test "postings monotonic seeks preserve adjacent block positions membership and work" {
    const a = std.testing.allocator;
    var docs: [385]u32 = undefined;
    var frequencies: [385]u32 = @splat(1);
    var positions: [385]u32 = undefined;
    for (&docs, &positions, 0..) |*doc, *position, i| {
        doc.* = @intCast(i * 3 + 10);
        position.* = @intCast(i + 7);
    }
    for ([_]usize{ 1, 127, 128, 129, 385 }) |length| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        var positions_bytes: std.ArrayList(u8) = .empty;
        defer positions_bytes.deinit(a);
        const offset = try appendPostings(&bytes, &positions_bytes, a, docs[0..length], frequencies[0..length], positions[0..length], true);
        var memory = std.heap.ArenaAllocator.init(a);
        defer memory.deinit();
        for ([_]bool{ false, true }) |membership| {
            var it = if (membership)
                try PostingsIterator.initMembership(memory.allocator(), bytes.items, positions_bytes.items, offset, true)
            else
                try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, true);
            for ([_]usize{ 0, 1, 2, 63, 126, 127, 128, 129, 255, 256, 384 }) |index| {
                if (index >= length) continue;
                try std.testing.expect(try it.advance(docs[index] - 1));
                try std.testing.expectEqual(docs[index], it.doc());
                try std.testing.expectEqual(@as(u32, if (membership) 0 else 1), it.freq());
                if (!membership) try std.testing.expectEqualSlices(u32, positions[index..][0..1], try it.positions());
                try std.testing.expect(try it.advance(0));
                try std.testing.expectEqual(docs[index], it.doc());
            }
            try std.testing.expect(!try it.advance(docs[length - 1] + 1));
            try std.testing.expect(!try it.advance(0));
        }
        if (length < 3) continue;
        var it = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, true);
        try std.testing.expect(try it.advance(docs[0]));
        {
            var scope = execution_mod.Scope{ .cancelled = null, .max_work = 1, .local_only = true };
            scope.enter();
            defer scope.leave();
            try std.testing.expect(try it.advance(docs[1]));
            try std.testing.expectEqual(@as(usize, 1), scope.work.load(.monotonic));
            try std.testing.expectError(error.QueryTooComplex, it.advance(docs[2]));
            try std.testing.expectEqual(docs[1], it.doc());
        }
        {
            var cancelled = std.atomic.Value(bool).init(true);
            var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 100, .local_only = true };
            scope.enter();
            defer scope.leave();
            try std.testing.expectError(error.SearchCancelled, it.advance(docs[2]));
            try std.testing.expectEqual(docs[1], it.doc());
            try std.testing.expectEqual(@as(usize, 0), scope.work.load(.monotonic));
        }
        try std.testing.expectEqualSlices(u32, positions[1..2], try it.positions());
    }
}

test "postings iterator: advance 뒤로 요청은 현재 유지" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var positions_out: std.ArrayList(u8) = .empty;
    defer positions_out.deinit(gpa);
    const docs = [_]u32{ 5, 10, 15 };
    const freqs = [_]u32{ 1, 1, 1 };
    const off = try appendPostings(&out, &positions_out, gpa, &docs, &freqs, &.{}, false);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var it = try PostingsIterator.init(arena_state.allocator(), out.items, positions_out.items, off, false);
    _ = try it.nextDoc();
    try std.testing.expectEqual(@as(u32, 5), it.doc());
    try std.testing.expect(try it.advance(1)); // 이미 5 ≥ 1
    try std.testing.expectEqual(@as(u32, 5), it.doc());
}

test "compressed positionless postings expand even when document count exceeds bytes" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var positions_out: std.ArrayList(u8) = .empty;
    defer positions_out.deinit(gpa);
    var docs: [128]u32 = undefined;
    var freqs: [128]u32 = undefined;
    for (&docs, &freqs, 0..) |*doc, *freq, i| {
        doc.* = @intCast(i);
        freq.* = 1;
    }
    const off = try appendPostings(&out, &positions_out, gpa, &docs, &freqs, &.{}, false);
    try std.testing.expect(out.items.len < docs.len);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const expanded = try expandPostings(arena.allocator(), out.items, positions_out.items, off, false);
    try std.testing.expectEqualSlices(u32, &docs, expanded.doc_ids);
    try std.testing.expectEqualSlices(u32, &freqs, expanded.freqs);
    try std.testing.expectError(error.CorruptFile, appendPostings(&out, &positions_out, gpa, &.{0}, &.{2}, &.{0}, true));
    try std.testing.expectError(error.CorruptFile, appendPostings(&out, &positions_out, gpa, &.{ 0, 0 }, &.{ 1, 1 }, &.{}, false));
}

test "posting writer and expansion clean up every allocation failure" {
    try allocation_test_mod.checkAllFailures(std.testing.allocator, postingsAllocationTrial, .{});
}

test "postings workspace reuses all buffers across term shapes without changing bytes bounds or positions" {
    const a = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(a, .{});
    var workspace = PostingsWorkspace.init(failing.allocator());
    defer workspace.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(a);
    var positions_expected: std.ArrayList(u8) = .empty;
    defer positions_expected.deinit(a);
    var list = ListSink{ .list = &bytes, .gpa = a };
    var positions_list = ListSink{ .list = &positions_bytes, .gpa = a };
    var sink = list.sink();
    var positions_sink = positions_list.sink();
    var expected_list = ListSink{ .list = &expected, .gpa = a };
    var positions_expected_list = ListSink{ .list = &positions_expected, .gpa = a };
    var expected_sink = expected_list.sink();
    var positions_expected_sink = positions_expected_list.sink();
    var docs: [257]u32 = undefined;
    var freqs: [257]u32 = undefined;
    var positions: [771]u32 = undefined;
    var starts: [258]usize = undefined;
    var norms: [772]u8 = @splat(0);
    var position_count: usize = 0;
    for (&docs, &freqs, 0..) |*doc, *frequency, i| {
        doc.* = @intCast(i * 3 + 1);
        frequency.* = @intCast(i % 3 + 1);
        norms[doc.*] = quantizeLen(@intCast(i % 23 + 3));
        starts[i] = position_count;
        for (0..frequency.*) |j| {
            positions[position_count] = @intCast(i + j * 7);
            position_count += 1;
        }
    }
    starts[257] = position_count;
    const context = BlockScoreCtx{ .norm_column = &norms };
    const lengths = [_]usize{ 257, 0, 1, 16, 17, 127, 128, 129, 257 };
    var offsets: [lengths.len * 2]u64 = undefined;
    var ordinal: usize = 0;
    for (lengths) |n| for ([_]bool{ true, false }) |with_positions| {
        const rows = if (with_positions) positions[0..starts[n]] else &.{};
        const result = try writePostingsWithWorkspace(&sink, &positions_sink, &workspace, docs[0..n], freqs[0..n], rows, with_positions, context);
        offsets[ordinal] = result.offset;
        ordinal += 1;
        try std.testing.expectEqual(@as(u64, @intCast(starts[n])), result.total_term_freq);
        try std.testing.expect(!workspace.in_use);
        // A fresh public incremental encoder provides the same wire contract.
        var stream_ws = PostingsWorkspace.init(a);
        defer stream_ws.deinit();
        var stream = try PostingsStreamWriter.initWithWorkspace(&expected_sink, &positions_expected_sink, &stream_ws, @intCast(n), with_positions, context);
        defer stream.deinit();
        for (docs[0..n], freqs[0..n], 0..) |doc, frequency, i| {
            try stream.append(doc, frequency, if (with_positions) positions[starts[i]..starts[i + 1]] else &.{});
        }
        try stream.finish();
        // The first/largest term warmed every workspace buffer. Later terms
        // must need neither a new allocation nor a successful resize.
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
    };
    try std.testing.expectEqualSlices(u8, expected.items, bytes.items);
    try std.testing.expectEqualSlices(u8, positions_expected.items, positions_bytes.items);
    // Decode only after all reuse, so output cannot accidentally borrow scratch.
    ordinal = 0;
    for (lengths) |n| for ([_]bool{ true, false }) |with_positions| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var iterator = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offsets[ordinal], with_positions);
        ordinal += 1;
        var seen: usize = 0;
        while (try iterator.nextDoc()) : (seen += 1) {
            try std.testing.expectEqual(docs[seen], iterator.doc());
            try std.testing.expectEqual(freqs[seen], iterator.freq());
            const bounds = iterator.blockBounds().?;
            const last = @min(n, (seen / postings_block_len + 1) * postings_block_len) - 1;
            try std.testing.expectEqual(docs[last], bounds.last_doc);
            try std.testing.expect(bounds.max_freq >= freqs[seen]);
            try std.testing.expect(bounds.min_norm <= dequantizeLen(norms[docs[seen]]));
            const flen: u32 = if (docs[seen] < context.norm_column.len) dequantizeLen(context.norm_column[docs[seen]]) else 1;
            const default_bm25 = similarity_mod.BM25{};
            try std.testing.expect(iterator.blockMaxScoreWith(1.3, 17, default_bm25) >= 1.3 * default_bm25.tf(@floatFromInt(freqs[seen]), flen, 17));
            if (with_positions) try std.testing.expectEqualSlices(u32, positions[starts[seen]..starts[seen + 1]], try iterator.positions());
        }
        try std.testing.expectEqual(n, seen);
    };
}

test "postings workspace rejects invalid input before writes and refuses overlapping loans" {
    const a = std.testing.allocator;
    var workspace = PostingsWorkspace.init(a);
    defer workspace.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var list = ListSink{ .list = &bytes, .gpa = a };
    var positions_list = ListSink{ .list = &positions_bytes, .gpa = a };
    var sink = list.sink();
    var positions_sink = positions_list.sink();
    _ = try writePostingsWithWorkspace(&sink, &positions_sink, &workspace, &.{1}, &.{1}, &.{0}, true, null);
    const before = try a.dupe(u8, bytes.items);
    defer a.free(before);
    const pos = sink.pos;
    const positions_pos = positions_sink.pos;
    try std.testing.expectError(error.CorruptFile, writePostingsWithWorkspace(&sink, &positions_sink, &workspace, &.{ 1, 1 }, &.{ 1, 1 }, &.{}, false, null));
    try std.testing.expectError(error.CorruptFile, writePostingsWithWorkspace(&sink, &positions_sink, &workspace, &.{1}, &.{2}, &.{ 1, 1 }, true, null));
    try std.testing.expectError(error.CorruptFile, writePostings(&sink, &positions_sink, a, &.{1}, &.{2}, &.{1}, true, null));
    try std.testing.expectError(error.CorruptFile, writePostings(&sink, &positions_sink, a, &.{1}, &.{0}, &.{}, false, null));
    try std.testing.expectEqual(pos, sink.pos);
    try std.testing.expectEqual(positions_pos, positions_sink.pos);
    try std.testing.expectEqual(@as(usize, 0), positions_bytes.items.len);
    try std.testing.expectEqualSlices(u8, before, bytes.items);
    try std.testing.expect(!workspace.in_use);
    {
        var first = try PostingsStreamWriter.initWithWorkspace(&sink, &positions_sink, &workspace, 1, true, null);
        defer first.deinit();
        const leased_pos = sink.pos;
        try std.testing.expectError(error.CorruptFile, PostingsStreamWriter.initWithWorkspace(&sink, &positions_sink, &workspace, 1, false, null));
        try std.testing.expectEqual(leased_pos, sink.pos);
        try std.testing.expect(workspace.in_use);
        // Validation failure still permits correction before any row is changed.
        try std.testing.expectError(error.CorruptFile, first.append(1, 2, &.{ 1, 1 }));
        try first.append(3, 1, &.{2});
        try first.finish();
    }
    try std.testing.expect(!workspace.in_use);
    _ = try writePostingsWithWorkspace(&sink, &positions_sink, &workspace, &.{9}, &.{1}, &.{4}, true, null);
}

test "postings workspace returns buffers after header block and patch failures" {
    const a = std.testing.allocator;
    const FaultSink = struct {
        list: ListSink,
        writes: usize = 0,
        fail_at: ?usize = null,
        fail_patch: bool = false,

        fn write(ctx: *anyopaque, data: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const index = self.writes;
            self.writes += 1;
            if (self.fail_at == index) return error.WriteFailed;
            var inner = self.list.sink();
            try inner.bytes(data);
        }
        fn patch(ctx: *anyopaque, offset: u64, data: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail_patch) return error.WriteFailed;
            var inner = self.list.sink();
            try inner.patch(offset, data);
        }
    };
    var workspace = PostingsWorkspace.init(a);
    defer workspace.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var positions_list = ListSink{ .list = &positions_bytes, .gpa = a };
    var positions_sink = positions_list.sink();
    var docs: [128]u32 = undefined;
    for (&docs, 0..) |*doc, i| doc.* = @intCast(i * 2);
    const frequencies: [128]u32 = @splat(1);
    const positions: [128]u32 = @splat(0);
    var probe = FaultSink{ .list = .{ .list = &bytes, .gpa = a } };
    var probe_sink = Sink{ .ctx = &probe, .writeFn = FaultSink.write, .patchFn = FaultSink.patch };
    _ = try writePostingsWithWorkspace(&probe_sink, &positions_sink, &workspace, &docs, &frequencies, &positions, true, null);
    for (0..probe.writes) |failure| {
        bytes.clearRetainingCapacity();
        var fault = FaultSink{ .list = .{ .list = &bytes, .gpa = a }, .fail_at = failure, .fail_patch = false };
        var sink = Sink{ .ctx = &fault, .writeFn = FaultSink.write, .patchFn = FaultSink.patch };
        try std.testing.expectError(error.WriteFailed, writePostingsWithWorkspace(&sink, &positions_sink, &workspace, &docs, &frequencies, &positions, true, null));
        try std.testing.expect(!workspace.in_use);
        // A failed output is discarded; the next independent output may reuse
        // its encoder storage without stale position or skip-table bytes.
        bytes.clearRetainingCapacity();
        fault.fail_at = null;
        fault.fail_patch = false;
        sink.pos = 0;
        _ = try writePostingsWithWorkspace(&sink, &positions_sink, &workspace, &.{ 1, 5, 9 }, &.{ 1, 2, 1 }, &.{ 0, 1, 4, 2 }, true, null);
        try std.testing.expectEqual(@as(usize, 17), bytes.items.len);
        const actual = std.fmt.bytesToHex(bytes.items[0..17].*, .lower);
        try std.testing.expectEqualStrings("0300000001000060000306020700010202", &actual);
    }
}

test "postings workspace cleans every allocation failure and can retry after allocation rejection" {
    const Trial = struct {
        fn run(gpa: Allocator) !void {
            var workspace = PostingsWorkspace.init(gpa);
            defer workspace.deinit();
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(gpa);
            var positions_bytes: std.ArrayList(u8) = .empty;
            defer positions_bytes.deinit(gpa);
            var list = ListSink{ .list = &bytes, .gpa = gpa };
            var positions_list = ListSink{ .list = &positions_bytes, .gpa = gpa };
            var sink = list.sink();
            var positions_sink = positions_list.sink();
            var docs: [260]u32 = undefined;
            const frequencies: [260]u32 = @splat(3);
            var positions: [780]u32 = undefined;
            for (&docs, 0..) |*doc, i| {
                doc.* = @intCast(i * 3);
                @memcpy(positions[i * 3 ..][0..3], &[_]u32{ 0, 2, 4 });
            }
            for ([_]usize{ 1, 260, 17, 128 }) |n| {
                _ = try writePostingsWithWorkspace(&sink, &positions_sink, &workspace, docs[0..n], frequencies[0..n], positions[0 .. n * 3], true, null);
            }
        }
    };
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Trial.run, .{});
    const a = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var workspace = PostingsWorkspace.init(failing.allocator());
    defer workspace.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var list = ListSink{ .list = &bytes, .gpa = a };
    var positions_list = ListSink{ .list = &positions_bytes, .gpa = a };
    var sink = list.sink();
    var positions_sink = positions_list.sink();
    try std.testing.expectError(error.OutOfMemory, PostingsStreamWriter.initWithWorkspace(&sink, &positions_sink, &workspace, 128, true, null));
    try std.testing.expectEqual(@as(u64, 0), sink.pos);
    try std.testing.expectEqual(@as(usize, 0), bytes.items.len);
    try std.testing.expect(!workspace.in_use);
    failing.fail_index = std.math.maxInt(usize);
    {
        var stream = try PostingsStreamWriter.initWithWorkspace(&sink, &positions_sink, &workspace, 1, true, null);
        defer stream.deinit();
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, stream.append(1, 1, &.{0}));
        try std.testing.expectError(error.CorruptFile, stream.append(1, 1, &.{0}));
        try std.testing.expectError(error.CorruptFile, stream.finish());
    }
    try std.testing.expect(!workspace.in_use);
    failing.fail_index = std.math.maxInt(usize);
    bytes.clearRetainingCapacity();
    sink.pos = 0;
    const result = try writePostingsWithWorkspace(&sink, &positions_sink, &workspace, &.{4}, &.{2}, &.{ 1, 3 }, true, null);
    try std.testing.expectEqual(@as(u64, 2), result.total_term_freq);
    var expanded = try expandPostings(a, bytes.items, positions_bytes.items, result.offset, true);
    defer expanded.deinit(a);
    try std.testing.expectEqualSlices(u32, &.{4}, expanded.doc_ids);
    try std.testing.expectEqualSlices(u32, &.{2}, expanded.freqs);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, expanded.positions);
}

test "streaming postings match fixed wire fixture and bounded large-term positions" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var positions_out: std.ArrayList(u8) = .empty;
    defer positions_out.deinit(gpa);
    var list = ListSink{ .list = &out, .gpa = gpa };
    var positions_list = ListSink{ .list = &positions_out, .gpa = gpa };
    var sink = list.sink();
    var positions_sink = positions_list.sink();
    var ws = PostingsWorkspace.init(gpa);
    defer ws.deinit();
    var writer = try PostingsStreamWriter.initWithWorkspace(&sink, &positions_sink, &ws, 3, true, null);
    defer writer.deinit();
    try writer.append(1, 1, &.{0});
    try writer.append(5, 2, &.{ 1, 4 });
    try writer.append(9, 1, &.{2});
    try writer.finish();
    try std.testing.expectEqual(@as(usize, 17), out.items.len);
    const actual = std.fmt.bytesToHex(out.items[0..17].*, .lower);
    try std.testing.expectEqualStrings("0300000001000060000306020700010202", &actual);
    out.clearRetainingCapacity();
    sink = list.sink();
    var memory: [64 * 1024]u8 = undefined;
    var bounded = std.heap.FixedBufferAllocator.init(&memory);
    var large_ws = PostingsWorkspace.init(bounded.allocator());
    defer large_ws.deinit();
    var large = try PostingsStreamWriter.initWithWorkspace(&sink, &positions_sink, &large_ws, 10_000, true, null);
    defer large.deinit();
    for (0..10_000) |doc| try large.append(@intCast(doc * 2), 2, &.{ 0, 5 });
    try large.finish();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const expanded = try expandPostings(arena.allocator(), out.items, positions_out.items, large.offset, true);
    try std.testing.expectEqual(@as(usize, 10_000), expanded.doc_ids.len);
    for (expanded.doc_ids, expanded.freqs, 0..) |doc, frequency, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i * 2)), doc);
        try std.testing.expectEqual(@as(u32, 2), frequency);
        try std.testing.expectEqualSlices(u32, &.{ 0, 5 }, expanded.positions[i * 2 ..][0..2]);
    }
}

test "eager postings use the same block bounds as streaming decoding" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var docs: [128]u32 = undefined;
    const freqs: [128]u32 = @splat(1);
    const positions: [128]u32 = @splat(0);
    for (&docs, 0..) |*doc, i| doc.* = @intCast(i);
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &freqs, &positions, true);
    const base: usize = @intCast(offset);
    // A zero max-frequency bound was accepted by the separate eager decoder.
    std.mem.writeInt(u32, bytes.items[base + 16 + 4 ..][0..4], 0, .little);
    try std.testing.expectError(error.CorruptFile, expandPostings(a, bytes.items, positions_bytes.items, offset, true));
}

test "packed word groups match independent vertical bits for every width and truncation" {
    var encoded: [1 + postings_block_len * 4]u8 = undefined;
    var expected: [postings_block_len]u32 = undefined;
    var decoded: [postings_block_len + 1]u32 = undefined;
    inline for (0..33) |width| {
        const mask: u32 = @intCast((@as(u64, 1) << @intCast(width)) - 1);
        @memset(&encoded, 0);
        encoded[0] = @intCast(width);
        for (0..postings_block_len) |i| {
            const value = (@as(u32, @intCast(i)) *% 2654435761 ^ 0xa53c19e7) & mask;
            expected[i] = value;
            for (0..width) |bit| if ((value >> @as(u5, @intCast(bit))) & 1 != 0) {
                const at = (i / 4) * width + bit;
                const byte = ((at / 32) * 4 + i % 4) * 4 + (at % 32) / 8;
                encoded[1 + byte] |= @as(u8, 1) << @as(u3, @intCast(at % 8));
            };
        }
        const end = 1 + width * 16;
        @memset(&decoded, 0xdeadbeef);
        packed_u32.decodeValues(@intCast(width), @ptrCast(encoded[1..][0 .. width * 16]), decoded[0..postings_block_len]);
        try std.testing.expectEqualSlices(u32, &expected, decoded[0..postings_block_len]);
        try std.testing.expectEqual(@as(u32, 0xdeadbeef), decoded[postings_block_len]);
        for (0..end) |cut| try std.testing.expectError(error.CorruptFile, posting_values.readDocuments(encoded[0..cut], 0, postings_block_len, &decoded, null));
        var written: std.ArrayList(u8) = .empty;
        defer written.deinit(std.testing.allocator);
        try packVals(&written, std.testing.allocator, &expected);
        try std.testing.expectEqualSlices(u8, encoded[0..end], written.items);
    }
}

test "postings position streams seek under bounded work and reject damaged descriptors" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var docs: [128]u32 = undefined;
    const freqs: [128]u32 = @splat(4);
    var positions: [512]u32 = undefined;
    for (&docs, 0..) |*d, i| {
        d.* = @intCast(i * 3);
        for (0..4) |j| positions[i * 4 + j] = @intCast(i + j * 5);
    }
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &freqs, &positions, true);
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const arena = memory.allocator();
    var it = try PostingsIterator.init(arena, bytes.items, positions_bytes.items, offset, true);
    try std.testing.expect(try it.advance(docs[31]));
    const descriptor = it.pos_section_off;
    {
        // API call + 128 frequencies (including the 31-doc prefix once) +
        // 4 descriptors + 128 decoded gaps + 4 restored positions = 265.
        // Cached repetition only charges its public API call.
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 266 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectEqualSlices(u32, positions[124..128], try it.positions());
        try std.testing.expectEqual(@as(usize, 265), scope.work.load(.monotonic));
        try std.testing.expectEqualSlices(u32, positions[124..128], try it.positions());
        try std.testing.expectEqual(@as(usize, 266), scope.work.load(.monotonic));
    }
    var limited = try PostingsIterator.init(arena, bytes.items, positions_bytes.items, offset, true);
    try std.testing.expect(try limited.advance(docs[31]));
    {
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 264 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.QueryTooComplex, limited.positions());
    }
    try std.testing.expectError(error.CorruptFile, limited.nextDoc());
    for ([_]usize{ 32, 63, 64, 127 }) |doc| {
        try std.testing.expect(try it.advance(docs[doc]));
        try std.testing.expectEqualSlices(u32, positions[doc * 4 ..][0..4], try it.positions());
    }
    const valid = try a.dupe(u8, bytes.items);
    defer a.free(valid);
    for ([_]usize{ 0, 2 }) |at| {
        @memcpy(bytes.items, valid);
        if (at == 0) std.mem.writeInt(u16, bytes.items[descriptor..][0..2], 1, .little) else bytes.items[descriptor + at] = 33;
        it = try PostingsIterator.init(arena, bytes.items, positions_bytes.items, offset, true);
        try std.testing.expect(try it.nextDoc());
        try std.testing.expectError(error.CorruptFile, it.positions());
        try std.testing.expectError(error.CorruptFile, it.nextDoc());
    }
}

test "postings cursor lazy storage is sized to df and poisons on allocation failure" {
    const gpa = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(gpa);
    const offset = try appendPostings(&bytes, &positions_bytes, gpa, &.{ 2, 7, 15 }, &.{ 1, 2, 3 }, &.{}, false);
    var storage: [6]u32 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(std.mem.asBytes(&storage));
    var it = try PostingsIterator.init(fixed.allocator(), bytes.items, positions_bytes.items, offset, false);
    try std.testing.expectEqual(@as(usize, 0), fixed.end_index);
    try std.testing.expect(try it.nextDoc());
    try std.testing.expectEqual(@as(usize, @sizeOf(@TypeOf(storage))), fixed.end_index);
    try std.testing.expectEqual(@as(u32, 2), it.doc());
    try std.testing.expect(try it.advance(7));
    try std.testing.expectEqual(@as(u32, 2), it.freq());
    try std.testing.expect(try it.advance(0));
    try std.testing.expectEqual(@as(u32, 7), it.doc());
    try std.testing.expect(try it.nextDoc());
    try std.testing.expectEqual(@as(u32, 15), it.doc());
    try std.testing.expect(!(try it.nextDoc()));
    try std.testing.expectEqual(@as(usize, @sizeOf(@TypeOf(storage))), fixed.end_index);

    var none: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&none);
    var failed = try PostingsIterator.init(failing.allocator(), bytes.items, positions_bytes.items, offset, false);
    try std.testing.expectError(error.OutOfMemory, failed.advance(7));
    try std.testing.expectError(error.CorruptFile, failed.nextDoc());
    try std.testing.expectError(error.CorruptFile, failed.advance(0));
}

test "postings document batches preserve traversal work and mixed cursor positions" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var docs: [300]u32 = undefined;
    var freqs: [300]u32 = @splat(1);
    for (&docs, 0..) |*doc, i| doc.* = @intCast(i * 3);
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &freqs, &.{}, false);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var scalar = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offset, false);
    var batch = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offset, false);
    var reference = execution_mod.Scope{ .cancelled = null, .max_work = 10000 };
    {
        reference.enter();
        defer reference.leave();
        var i: usize = 0;
        while (try scalar.nextDoc()) : (i += 1) try std.testing.expectEqual(docs[i], scalar.doc());
        try std.testing.expectEqual(docs.len, i);
    }
    var measured = execution_mod.Scope{ .cancelled = null, .max_work = reference.work.load(.monotonic) };
    {
        measured.enter();
        defer measured.leave();
        var i: usize = 0;
        while (try batch.nextDocs()) |block| {
            try std.testing.expect(block.len <= postings_block_len);
            try std.testing.expectEqualSlices(u32, docs[i..][0..block.len], block);
            i += block.len;
            try std.testing.expectEqual(docs[i - 1], batch.doc());
        }
        try std.testing.expectEqual(docs.len, i);
        try std.testing.expectEqual(reference.work.load(.monotonic), measured.work.load(.monotonic));
    }
    var mixed = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offset, false);
    try std.testing.expect(try mixed.advance(docs[40]));
    try std.testing.expectEqualSlices(u32, docs[41..128], (try mixed.nextDocs()).?);
    try std.testing.expect(try mixed.nextDoc());
    try std.testing.expectEqual(docs[128], mixed.doc());
    var limit = execution_mod.Scope{ .cancelled = null, .max_work = 1 };
    limit.enter();
    defer limit.leave();
    try std.testing.expectError(error.QueryTooComplex, mixed.nextDocs());
    try std.testing.expect(mixed.failed);
}

test "postings borrowed decoder preserves compact packed partial and failed cursor boundaries" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var positions: std.ArrayList(u32) = .empty;
    defer positions.deinit(a);
    var docs: [300]u32 = undefined;
    var freqs: [300]u32 = undefined;
    for (&docs, &freqs, 0..) |*doc, *freq, i| {
        doc.* = @intCast(i * 3 + 2);
        freq.* = @intCast(i % 3 + 1);
        for (0..freq.*) |p| try positions.append(a, @intCast(i * 4 + p));
    }
    // The one charged allocation survives successive private cursors, while
    // their fallback allocator cannot supply any hidden document/frequency block.
    var memory = query_memory_mod.Budget{ .backing = a, .max_bytes = postings_block_len * 2 * @sizeOf(u32), .refund = true };
    const values = try memory.allocator().alloc(u32, postings_block_len * 2);
    defer memory.allocator().free(values);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    for ([_]usize{ 1, 127, 128, 129, 300, 17 }) |length| {
        for ([_]bool{ false, true }) |has_positions| {
            var position_count: usize = 0;
            for (freqs[0..length]) |frequency| position_count += frequency;
            const offset = try appendPostings(&bytes, &positions_bytes, a, docs[0..length], freqs[0..length], if (has_positions) positions.items[0..position_count] else &.{}, has_positions);
            const required = @as(usize, @min(length, postings_block_len)) * 2;
            try std.testing.expectError(error.OutOfMemory, PostingsIterator.initWithDecodeBuffer(failing.allocator(), bytes.items, positions_bytes.items, offset, has_positions, values[0 .. required - 1]));
            var scalar_arena = std.heap.ArenaAllocator.init(a);
            defer scalar_arena.deinit();
            var scalar = try PostingsIterator.init(scalar_arena.allocator(), bytes.items, positions_bytes.items, offset, has_positions);
            var reference = execution_mod.Scope{ .cancelled = null, .max_work = 10000 };
            {
                reference.enter();
                defer reference.leave();
                var index: usize = 0;
                while (try scalar.nextDoc()) : (index += 1) {
                    try std.testing.expectEqual(docs[index], scalar.doc());
                    try std.testing.expectEqual(freqs[index], scalar.freq());
                }
                try std.testing.expectEqual(length, index);
            }
            var borrowed = try PostingsIterator.initWithDecodeBuffer(failing.allocator(), bytes.items, positions_bytes.items, offset, has_positions, values);
            var measured = execution_mod.Scope{ .cancelled = null, .max_work = reference.work.load(.monotonic) };
            {
                measured.enter();
                defer measured.leave();
                var index: usize = 0;
                while (try borrowed.nextDocs()) |block| {
                    try std.testing.expectEqualSlices(u32, docs[index..][0..block.len], block);
                    try std.testing.expectEqualSlices(u32, freqs[index..][0..block.len], borrowed.freqs_buf[0..block.len]);
                    index += block.len;
                }
                try std.testing.expectEqual(length, index);
                try std.testing.expectEqual(reference.work.load(.monotonic), measured.work.load(.monotonic));
            }
            // Start inside a block, then cross its end with the same decoder.
            var partial = try PostingsIterator.initWithDecodeBuffer(failing.allocator(), bytes.items, positions_bytes.items, offset, has_positions, values);
            const start = @min(length - 1, 40);
            try std.testing.expect(try partial.advance(docs[start]));
            try std.testing.expectEqual(freqs[start], partial.freq());
            var index: usize = start + 1;
            while (try partial.nextDocs()) |block| {
                try std.testing.expectEqualSlices(u32, docs[index..][0..block.len], block);
                index += block.len;
            }
            try std.testing.expectEqual(length, index);
            if (length >= 127) {
                var blocked = try PostingsIterator.initWithDecodeBuffer(failing.allocator(), bytes.items, positions_bytes.items, offset, has_positions, values);
                try std.testing.expect(try blocked.nextDoc());
                var limit = execution_mod.Scope{ .cancelled = null, .max_work = 1 };
                limit.enter();
                defer limit.leave();
                try std.testing.expectError(error.QueryTooComplex, blocked.nextDocs());
                try std.testing.expect(blocked.failed);
            }
            // A failed private cursor cannot contaminate its successor's state.
            var broken = try PostingsIterator.initWithDecodeBuffer(failing.allocator(), bytes.items, positions_bytes.items, offset, has_positions, values);
            broken.doc_limit = docs[length - 1];
            try std.testing.expectError(error.CorruptFile, broken.advance(docs[length - 1]));
            try std.testing.expectError(error.CorruptFile, broken.nextDocs());
            var recovered = try PostingsIterator.initWithDecodeBuffer(failing.allocator(), bytes.items, positions_bytes.items, offset, has_positions, values);
            try std.testing.expect(try recovered.advance(docs[length - 1]));
            try std.testing.expectEqual(docs[length - 1], recovered.doc());
            var cancelled = std.atomic.Value(bool).init(true);
            var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 1 };
            {
                scope.enter();
                defer scope.leave();
                try std.testing.expectError(error.SearchCancelled, recovered.nextDocs());
                cancelled.store(false, .release);
                try std.testing.expect((try recovered.nextDocs()) == null);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, postings_block_len * 2 * @sizeOf(u32)), memory.peak_bytes);
}

test "postings borrowed position commits first unconsumed slot and preserves advance target" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var docs: [260]u32 = undefined;
    var freqs: [260]u32 = undefined;
    for (&docs, &freqs, 0..) |*doc, *frequency, i| {
        doc.* = @intCast(i * 5 + 2);
        frequency.* = @intCast(i % 4 + 1);
    }
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &freqs, &.{}, false);
    var values: [postings_block_len * 2]u32 = undefined;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var cursor = try PostingsIterator.initWithDecodeBuffer(failing.allocator(), bytes.items, positions_bytes.items, offset, false, &values);
    try std.testing.expect(try cursor.advance(docs[17]));
    var block = try cursor.borrowPosition();
    try std.testing.expectEqualSlices(u32, docs[0..128], block.docs);
    try std.testing.expectEqual(@as(usize, 17), block.at);
    const block_end = cursor.block_end;
    {
        var budget = execution_mod.Scope{ .cancelled = null, .max_work = 1 };
        budget.enter();
        defer budget.leave();
        // Six borrowed rows were consumed; 23 is absolute, not slice-relative.
        block.at = 23;
        try block.commit();
        try std.testing.expectEqual(@as(usize, 1), budget.work.load(.monotonic));
    }
    try std.testing.expectEqual(@as(usize, 23), cursor.block_i);
    try std.testing.expectEqual(docs[23], cursor.doc());
    try std.testing.expectEqual(freqs[23], cursor.freq());
    try std.testing.expectEqual(@as(i32, 0), cursor.block_loaded);
    try std.testing.expectEqual(block_end, cursor.block_end);
    // The first unconsumed target must remain visible to the next advance.
    try std.testing.expect(try cursor.advance(docs[23]));
    try std.testing.expectEqual(docs[23], cursor.doc());
    try std.testing.expect(try cursor.advance(docs[23] + 1));
    try std.testing.expectEqual(docs[24], cursor.doc());
    var tail = try cursor.borrowPosition();
    tail.at = tail.docs.len;
    try tail.commit();
    try std.testing.expectEqual(docs[127], cursor.doc());
    try std.testing.expectEqual(freqs[127], cursor.freq());
    try std.testing.expectEqual(@as(i32, 0), cursor.block_loaded);
    try std.testing.expect(try cursor.advance(docs[128]));
    try std.testing.expectEqual(docs[128], cursor.doc());
    try std.testing.expectEqual(@as(i32, 1), cursor.block_loaded);
}

test "postings borrowed position commits compact packed and partial tails at block end" {
    const a = std.testing.allocator;
    var docs: [260]u32 = undefined;
    var freqs: [260]u32 = undefined;
    for (&docs, &freqs, 0..) |*doc, *frequency, i| {
        doc.* = @intCast(i * 7 + 1);
        frequency.* = @intCast(i % 3 + 1);
    }
    for ([_]usize{ 1, 17, 127, 128, 129, 260 }) |length| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        var positions_bytes: std.ArrayList(u8) = .empty;
        defer positions_bytes.deinit(a);
        const offset = try appendPostings(&bytes, &positions_bytes, a, docs[0..length], freqs[0..length], &.{}, false);
        for ([_]bool{ false, true }) |membership| {
            var values: [postings_block_len * 2]u32 = undefined;
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
            var cursor = if (membership)
                try PostingsIterator.initMembershipWithDecodeBuffer(failing.allocator(), bytes.items, positions_bytes.items, offset, false, &values)
            else
                try PostingsIterator.initWithDecodeBuffer(failing.allocator(), bytes.items, positions_bytes.items, offset, false, &values);
            var start: usize = 0;
            while (try cursor.nextDoc()) {
                const end = @min(start + postings_block_len, length);
                const first = start + @min(@as(usize, 3), end - start - 1);
                try std.testing.expect(try cursor.advance(docs[first]));
                const rows = try cursor.borrowPosition();
                try std.testing.expectEqualSlices(u32, docs[start..end], rows.docs);
                try std.testing.expectEqual(first - start, rows.at);
                const loaded = cursor.block_loaded;
                // A no-op publish is legal and preserves the unconsumed row.
                try rows.commit();
                try std.testing.expectEqual(docs[first], cursor.doc());
                var tail = try cursor.borrowPosition();
                tail.at = tail.docs.len;
                try tail.commit();
                try std.testing.expectEqual(end - start - 1, cursor.block_i);
                try std.testing.expectEqual(docs[end - 1], cursor.doc());
                try std.testing.expectEqual(if (membership) @as(u32, 0) else freqs[end - 1], cursor.freq());
                try std.testing.expectEqual(loaded, cursor.block_loaded);
                try std.testing.expect(!cursor.exhausted);
                start = end;
            }
            try std.testing.expectEqual(length, start);
            const exhausted = try cursor.borrowPosition();
            try std.testing.expectEqual(@as(usize, 0), exhausted.docs.len);
            try std.testing.expectEqual(@as(usize, 0), exhausted.at);
        }
    }
}

test "postings borrowed position charges before mutation and poisons budget or cancellation failure" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    const offset = try appendPostings(&bytes, &positions_bytes, a, &.{ 3, 11, 28, 44 }, &.{ 1, 2, 3, 4 }, &.{}, false);
    for ([_]bool{ false, true }) |cancel| {
        for ([_]usize{ 1, 2, 4 }) |at| {
            var values: [8]u32 = undefined;
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
            var cursor = try PostingsIterator.initWithDecodeBuffer(failing.allocator(), bytes.items, positions_bytes.items, offset, false, &values);
            try std.testing.expect(try cursor.advance(11));
            var borrowed = try cursor.borrowPosition();
            borrowed.at = at;
            var flag = std.atomic.Value(bool).init(cancel);
            {
                var budget = execution_mod.Scope{ .cancelled = if (cancel) &flag else null, .max_work = if (cancel) 100 else 0 };
                budget.enter();
                defer budget.leave();
                try std.testing.expectError(if (cancel) error.SearchCancelled else error.QueryTooComplex, borrowed.commit());
                try std.testing.expectEqual(@as(usize, 0), budget.work.load(.monotonic));
                try std.testing.expectEqual(@as(usize, 1), cursor.block_i);
                try std.testing.expectEqual(@as(u32, 11), cursor.doc());
                try std.testing.expectEqual(@as(u32, 2), cursor.freq());
                try std.testing.expectEqual(@as(i32, 0), cursor.block_loaded);
                try std.testing.expect(cursor.failed);
            }
            flag.store(false, .release);
            try std.testing.expectError(error.CorruptFile, cursor.nextDoc());
        }
    }
}

test "postings current block batches preserve frequencies window ends positions and work" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var positions: std.ArrayList(u32) = .empty;
    defer positions.deinit(a);
    var docs: [300]u32 = undefined;
    var freqs: [300]u32 = undefined;
    for (&docs, &freqs, 0..) |*doc, *freq, i| {
        doc.* = @intCast(i * 2);
        freq.* = @intCast(i % 4 + 1);
        for (0..freq.*) |position| try positions.append(a, @intCast(i * 10 + position));
    }
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &freqs, positions.items, true);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var scalar = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offset, true);
    var reference = execution_mod.Scope{ .cancelled = null, .max_work = 100000 };
    {
        reference.enter();
        defer reference.leave();
        var index: usize = 0;
        while (try scalar.nextDoc()) : (index += 1) {
            try std.testing.expectEqual(docs[index], scalar.doc());
            try std.testing.expectEqual(freqs[index], scalar.freq());
        }
        try std.testing.expectEqual(docs.len, index);
    }
    var batch = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offset, true);
    var measured = execution_mod.Scope{ .cancelled = null, .max_work = reference.work.load(.monotonic) };
    {
        measured.enter();
        defer measured.leave();
        var index: usize = 0;
        while (try batch.nextDoc()) {
            const end = (@as(u64, batch.doc()) / 256 + 1) * 256;
            const rows = try batch.currentBlockBefore(end);
            try std.testing.expect(rows.docs.len > 0 and rows.docs.len <= postings_block_len);
            try std.testing.expectEqualSlices(u32, docs[index..][0..rows.docs.len], rows.docs);
            try std.testing.expectEqualSlices(u32, freqs[index..][0..rows.freqs.len], rows.freqs);
            index += rows.docs.len;
            try std.testing.expectEqual(docs[index - 1], batch.doc());
            try std.testing.expectEqual(freqs[index - 1], batch.freq());
            try std.testing.expect(@as(u64, batch.doc()) < end);
        }
        try std.testing.expectEqual(docs.len, index);
        const empty = try batch.currentBlockBefore(std.math.maxInt(u64));
        try std.testing.expectEqual(@as(usize, 0), empty.docs.len);
        try std.testing.expectEqual(@as(usize, 0), empty.freqs.len);
        try std.testing.expectEqual(reference.work.load(.monotonic), measured.work.load(.monotonic));
    }
    var partial = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offset, true);
    try std.testing.expect(try partial.advance(220));
    const tail = try partial.currentBlockBefore(256);
    try std.testing.expectEqualSlices(u32, docs[110..128], tail.docs);
    try std.testing.expectEqualSlices(u32, freqs[110..128], tail.freqs);
    try std.testing.expectEqual(@as(u32, 254), partial.doc());
    try std.testing.expectEqualSlices(u32, &.{ 1270, 1271, 1272, 1273 }, try partial.positions());
    try std.testing.expect(try partial.nextDoc());
    try std.testing.expectEqual(@as(u32, 256), partial.doc());
    const singleton = try partial.currentBlockBefore(257);
    try std.testing.expectEqualSlices(u32, &.{256}, singleton.docs);
    try std.testing.expectEqualSlices(u32, &.{1}, singleton.freqs);
    try std.testing.expectEqualSlices(u32, &.{1280}, try partial.positions());
    try std.testing.expect(try partial.nextDoc());
    try std.testing.expectEqual(@as(u32, 258), partial.doc());
    try std.testing.expectEqual(@as(usize, 0), (try partial.currentBlockBefore(258)).docs.len);
    try std.testing.expectEqual(@as(usize, 0), (try partial.currentBlockBefore(0)).freqs.len);
    try std.testing.expectEqual(@as(u32, 258), partial.doc());
}

test "postings current block batches allocate nothing and poison on budget cancellation or missing position" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    const offset = try appendPostings(&bytes, &positions_bytes, a, &.{ 1, 7, 255, 256 }, &.{ 1, 2, 3, 4 }, &.{}, false);
    var backing: [8]u32 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(std.mem.asBytes(&backing));
    var cursor = try PostingsIterator.init(fixed.allocator(), bytes.items, positions_bytes.items, offset, false);
    try std.testing.expect(try cursor.nextDoc());
    const used = fixed.end_index;
    {
        var budget = execution_mod.Scope{ .cancelled = null, .max_work = 0 };
        budget.enter();
        defer budget.leave();
        const borrowed = try cursor.borrowCurrentBlock();
        try std.testing.expectEqualSlices(u32, &.{ 1, 7, 255, 256 }, borrowed.docs);
        try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, borrowed.freqs);
        try std.testing.expectEqual(@as(u32, 1), cursor.doc());
        try std.testing.expectEqual(@as(usize, 0), budget.work.load(.monotonic));
    }
    const rows = try cursor.currentBlockBefore(256);
    try std.testing.expectEqualSlices(u32, &.{ 1, 7, 255 }, rows.docs);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, rows.freqs);
    try std.testing.expectEqual(used, fixed.end_index);
    try std.testing.expect(try cursor.nextDoc());
    try std.testing.expectEqual(@as(u32, 256), cursor.doc());

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var unpositioned = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offset, false);
    try std.testing.expectError(error.CorruptFile, unpositioned.currentBlockBefore(256));
    try std.testing.expect(unpositioned.failed);
    try std.testing.expectError(error.CorruptFile, unpositioned.nextDoc());
    var failed = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offset, false);
    try std.testing.expect(try failed.nextDoc());
    {
        var budget = execution_mod.Scope{ .cancelled = null, .max_work = 1 };
        budget.enter();
        defer budget.leave();
        try std.testing.expectError(error.QueryTooComplex, failed.currentBlockBefore(256));
        try std.testing.expectEqual(@as(u32, 1), failed.doc());
        try std.testing.expect(failed.failed);
    }
    try std.testing.expectError(error.CorruptFile, failed.currentBlockBefore(256));
    try std.testing.expectError(error.CorruptFile, failed.nextDoc());
    try std.testing.expectError(error.CorruptFile, failed.positions());
    var cancelled = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offset, false);
    try std.testing.expect(try cancelled.nextDoc());
    var flag = std.atomic.Value(bool).init(true);
    {
        var budget = execution_mod.Scope{ .cancelled = &flag, .max_work = 100 };
        budget.enter();
        defer budget.leave();
        // Even a singleton (zero newly consumed rows) observes cancellation.
        try std.testing.expectError(error.SearchCancelled, cancelled.currentBlockBefore(2));
        try std.testing.expect(cancelled.failed);
    }
    try std.testing.expectError(error.CorruptFile, cancelled.advance(7));
}

test "compact short postings preserve threshold boundaries positions seeks and safe score bounds" {
    const a = std.testing.allocator;
    var docs: [128]u32 = undefined;
    var freqs: [128]u32 = undefined;
    var positions: [384]u32 = undefined;
    var position_starts: [129]usize = undefined;
    var norms: [384]u8 = @splat(0);
    var position_count: usize = 0;
    for (&docs, &freqs, 0..) |*doc, *frequency, i| {
        doc.* = @intCast(i * 3 + 2);
        frequency.* = @intCast(i % 3 + 1);
        norms[doc.*] = quantizeLen(@intCast(20 + i % 17));
        position_starts[i] = position_count;
        for (0..frequency.*) |j| {
            positions[position_count] = @intCast(i + j * 5);
            position_count += 1;
        }
    }
    position_starts[128] = position_count;
    const similarity = similarity_mod.BM25{ .k1 = 0.8, .b = 0.7 };
    const score_context = BlockScoreCtx{ .norm_column = &norms };
    for ([_]usize{ 0, 1, 2, 16, 17, 127, 128 }) |n| for ([_]bool{ false, true }) |with_positions| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        var positions_bytes: std.ArrayList(u8) = .empty;
        defer positions_bytes.deinit(a);
        var list = ListSink{ .list = &bytes, .gpa = a };
        var positions_list = ListSink{ .list = &positions_bytes, .gpa = a };
        var sink = list.sink();
        var positions_sink = positions_list.sink();
        const offset = try writePostings(&sink, &positions_sink, a, docs[0..n], freqs[0..n], if (with_positions) positions[0..position_starts[n]] else &.{}, with_positions, score_context);
        try std.testing.expectEqual(@as(usize, 0), positions_bytes.items.len);
        try std.testing.expectEqual(n > 0 and n < 128, getU32(bytes.items, @intCast(offset + 4)) & compact_postings_flag != 0);
        try std.testing.expectEqual(@as(u32, @intCast(n)), try postingsDocFreq(bytes.items, offset));
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var it = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offset, with_positions);
        try std.testing.expect(it.blockBounds() == null);
        try std.testing.expect(std.math.isInf(it.blockMaxScoreWith(1.3, 25, similarity)));
        var seen: usize = 0;
        while (try it.nextDoc()) : (seen += 1) {
            try std.testing.expectEqual(docs[seen], it.doc());
            try std.testing.expectEqual(freqs[seen], it.freq());
            const bounds = it.blockBounds().?;
            try std.testing.expectEqual(docs[n - 1], bounds.last_doc);
            try std.testing.expect(bounds.max_freq >= freqs[seen]);
            try std.testing.expect(bounds.min_norm <= dequantizeLen(norms[docs[seen]]));
            const score = 1.3 * similarity.tf(@floatFromInt(freqs[seen]), dequantizeLen(norms[docs[seen]]), 25);
            try std.testing.expect(it.blockMaxScoreWith(1.3, 25, similarity) >= score);
            const flen: u32 = if (docs[seen] < score_context.norm_column.len) dequantizeLen(score_context.norm_column[docs[seen]]) else 1;
            const default_bm25 = similarity_mod.BM25{};
            try std.testing.expect(it.blockMaxScoreWith(1.3, 25, default_bm25) >= 1.3 * default_bm25.tf(@floatFromInt(freqs[seen]), flen, 25));
            if (with_positions) try std.testing.expectEqualSlices(u32, positions[position_starts[seen]..position_starts[seen + 1]], try it.positions());
        }
        try std.testing.expectEqual(n, seen);
        try std.testing.expect(it.blockLastDoc() == null);
        try std.testing.expect(!(try it.advance(0)));
        for ([_]u32{ 0, 5, 49, 200, std.math.maxInt(u32) }) |target| {
            var sought = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, offset, with_positions);
            var wanted: usize = 0;
            while (wanted < n and docs[wanted] < target) : (wanted += 1) {}
            // In particular, a first advance must not read undecoded short rows.
            try std.testing.expectEqual(wanted < n, try sought.advance(target));
            if (wanted < n) {
                try std.testing.expectEqual(docs[wanted], sought.doc());
                if (with_positions) try std.testing.expectEqualSlices(u32, positions[position_starts[wanted]..position_starts[wanted + 1]], try sought.positions());
                if (sought.blockLastDoc()) |last_doc| {
                    try std.testing.expect(!(try sought.advance(last_doc + 1)));
                }
            }
            try std.testing.expect(!(try sought.nextDoc()));
        }
    };
}

test "compact posting extremes and batching preserve bounded storage work and failure poison" {
    const a = std.testing.allocator;
    const largest = std.math.maxInt(u32) - 1;
    for ([_][]const u32{ &.{largest}, &.{ 0, largest } }) |docs| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        var positions_bytes: std.ArrayList(u8) = .empty;
        defer positions_bytes.deinit(a);
        const frequencies = [_]u32{ std.math.maxInt(u32), 1 };
        _ = try appendPostings(&bytes, &positions_bytes, a, docs, frequencies[0..docs.len], &.{}, false);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var it = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, 0, false);
        try std.testing.expect(try it.advance(largest));
        try std.testing.expectEqual(largest, it.doc());
        try std.testing.expectEqual(frequencies[docs.len - 1], it.freq());
        try std.testing.expectEqual(std.math.maxInt(u32), it.blockBounds().?.max_freq);
        try std.testing.expect(!(try it.advance(it.blockLastDoc().? + 1)));
        it = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, 0, false);
        it.doc_limit = largest;
        try std.testing.expectError(error.CorruptFile, it.advance(0));
        try std.testing.expect(it.blockBounds() == null);
        try std.testing.expectError(error.CorruptFile, it.nextDoc());
    }
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    _ = try appendPostings(&bytes, &positions_bytes, a, &.{ 2, 7, 15 }, &.{ 1, 2, 1 }, &.{ 0, 1, 4, 2 }, true);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var scalar_work: usize = 0;
    {
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 5 };
        scope.enter();
        defer scope.leave();
        var it = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, 0, true);
        while (try it.nextDoc()) {}
        scalar_work = scope.work.load(.monotonic);
        try std.testing.expectEqual(@as(usize, 5), scalar_work);
    }
    {
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 5 };
        scope.enter();
        defer scope.leave();
        var it = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, 0, true);
        try std.testing.expect(try it.nextDoc());
        const rows = try it.currentBlockBefore(std.math.maxInt(u32));
        try std.testing.expectEqualSlices(u32, &.{ 2, 7, 15 }, rows.docs);
        try std.testing.expectEqualSlices(u32, &.{ 1, 2, 1 }, rows.freqs);
        try std.testing.expect(!(try it.nextDoc()));
        try std.testing.expectEqual(scalar_work, scope.work.load(.monotonic));
    }
    var failed = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, 0, true);
    {
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 1 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.QueryTooComplex, failed.advance(7));
    }
    try std.testing.expect(failed.blockBounds() == null);
    try std.testing.expectError(error.CorruptFile, failed.nextDoc());
    try std.testing.expectError(error.CorruptFile, failed.advance(0));
}

test "merge transfers position gaps across skipped documents and rejects overflow" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var input: std.ArrayList(u8) = .empty;
    var cold: std.ArrayList(u8) = .empty;
    const max = std.math.maxInt(u32);
    _ = try appendPostings(&input, &cold, scratch, &.{ 3, 5, 9 }, &.{ 2, 1, 2 }, &.{ 8, 15, 91, max - 1, max }, true);
    for ([_]bool{ false, true }) |damage| {
        var cursor = try PostingsIterator.init(scratch, input.items, cold.items, 0, true);
        try std.testing.expect(try cursor.advance(9));
        if (damage) input.items[cursor.pos_section_off + 3] = 0xff; // first position max, followed by gap zero
        var output: std.ArrayList(u8) = .empty;
        var pos_output: std.ArrayList(u8) = .empty;
        var out_list = ListSink{ .list = &output, .gpa = scratch };
        var pos_list = ListSink{ .list = &pos_output, .gpa = scratch };
        var sink = out_list.sink();
        var pos_sink = pos_list.sink();
        var stream_ws = PostingsWorkspace.init(scratch);
        defer stream_ws.deinit();
        var stream = try PostingsStreamWriter.initWithWorkspace(&sink, &pos_sink, &stream_ws, 1, true, null);
        defer stream.deinit();
        if (damage) {
            try std.testing.expectError(error.CorruptFile, stream.appendFrom(0, &cursor));
            try std.testing.expect(stream.failed and cursor.failed);
        } else {
            try stream.appendFrom(0, &cursor);
            try stream.finish();
            const rows = try expandPostings(scratch, output.items, pos_output.items, 0, true);
            try std.testing.expectEqualSlices(u32, &.{0}, rows.doc_ids);
            try std.testing.expectEqualSlices(u32, &.{ max - 1, max }, rows.positions);
            try std.testing.expectEqualSlices(u32, rows.positions, try cursor.positions());
        }
    }
}

test "compact postings reject truncated rows illegal tags overflow and damaged position streams" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var docs: [17]u32 = undefined;
    const frequencies: [17]u32 = @splat(2);
    var positions: [34]u32 = undefined;
    for (&docs, 0..) |*doc, i| {
        doc.* = @intCast(i * 3);
        positions[i * 2] = @intCast(i);
        positions[i * 2 + 1] = @intCast(i + 4);
    }
    _ = try appendPostings(&bytes, &positions_bytes, a, &docs, &frequencies, &positions, true);
    for (0..bytes.items.len) |end| try std.testing.expectError(error.CorruptFile, expandPostings(a, bytes.items[0..end], positions_bytes.items, 0, true));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var it = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, 0, true);
    try std.testing.expect(try it.advance(docs[16]));
    const position_start = it.pos_section_off;
    {
        // One entry + 17 frequencies + 34 decoded gaps + 2 restored positions.
        // The 16-frequency prefix is already included in the block sum.
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 54 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectEqualSlices(u32, positions[32..34], try it.positions());
        try std.testing.expectEqual(@as(usize, 54), scope.work.load(.monotonic));
    }
    {
        var limited = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, 0, true);
        try std.testing.expect(try limited.advance(docs[16]));
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 53 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.QueryTooComplex, limited.positions());
    }
    @memset(bytes.items[position_start..][0..5], 0xff); // Invalid five-byte u32.
    it = try PostingsIterator.init(arena.allocator(), bytes.items, positions_bytes.items, 0, true);
    try std.testing.expect(try it.nextDoc());
    try std.testing.expectError(error.CorruptFile, it.positions());
    try std.testing.expectError(error.CorruptFile, it.nextDoc());

    bytes.clearRetainingCapacity();
    _ = try appendPostings(&bytes, &positions_bytes, a, &.{0}, &.{1}, &.{}, false);
    for ([_]u32{ 0, 2, 128 }) |bad_df| {
        std.mem.writeInt(u32, bytes.items[0..4], bad_df, .little);
        try std.testing.expectError(error.CorruptFile, PostingsIterator.init(a, bytes.items, positions_bytes.items, 0, false));
    }
    std.mem.writeInt(u32, bytes.items[0..4], 1, .little);
    for ([_]u32{ compact_postings_flag, compact_postings_flag | 2, compact_postings_flag | 0x80000000 | 1, compact_postings_flag | 0x20000000 | 1 }) |bad_tag| {
        std.mem.writeInt(u32, bytes.items[4..8], bad_tag, .little);
        try std.testing.expectError(error.CorruptFile, PostingsIterator.init(a, bytes.items, positions_bytes.items, 0, false));
    }
    for ([_]u64{ @as(u64, std.math.maxInt(u32)) << 1 | 1, (@as(u64, std.math.maxInt(u32)) + 1) << 1 | 1, std.math.maxInt(u64) }) |bad_doc| {
        bytes.clearRetainingCapacity();
        try putU32(&bytes, a, 1);
        try putU32(&bytes, a, compact_postings_flag | 1);
        try varint.appendU32(&bytes, a, 0);
        try varint.appendU64(&bytes, a, bad_doc);
        try std.testing.expectError(error.CorruptFile, expandPostings(a, bytes.items, positions_bytes.items, 0, false));
    }
    for ([_]u32{ 0, 1 }) |bad_frequency| {
        bytes.clearRetainingCapacity();
        try putU32(&bytes, a, 1);
        try putU32(&bytes, a, compact_postings_flag | 1);
        try varint.appendU32(&bytes, a, 0);
        try varint.appendU64(&bytes, a, 0);
        try varint.appendU32(&bytes, a, bad_frequency);
        try std.testing.expectError(error.CorruptFile, expandPostings(a, bytes.items, positions_bytes.items, 0, false));
    }
    bytes.clearRetainingCapacity();
    try putU32(&bytes, a, 2);
    try putU32(&bytes, a, compact_postings_flag | 1);
    try varint.appendU32(&bytes, a, 0);
    try varint.appendU64(&bytes, a, (@as(u64, std.math.maxInt(u32)) - 1) << 1 | 1);
    try varint.appendU64(&bytes, a, 3); // Strictly increasing reconstruction overflows.
    try std.testing.expectError(error.CorruptFile, expandPostings(a, bytes.items, positions_bytes.items, 0, false));
    bytes.clearRetainingCapacity();
    _ = try appendPostings(&bytes, &positions_bytes, a, &.{0}, &.{2}, &.{ std.math.maxInt(u32) - 1, std.math.maxInt(u32) }, true);
    bytes.items[bytes.items.len - 1] = 1;
    try std.testing.expectError(error.CorruptFile, expandPostings(a, bytes.items, positions_bytes.items, 0, true));
}

test "shallow posting metadata is independent of decode position and allocation" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var docs: [300]u32 = undefined;
    var freqs: [300]u32 = undefined;
    for (&docs, &freqs, 0..) |*doc, *freq, i| {
        doc.* = @intCast(i * 2);
        freq.* = @intCast(i % 3 + 1);
    }
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &freqs, &.{}, false);
    var rejecting = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var metadata_only = try PostingsIterator.init(rejecting.allocator(), bytes.items, positions_bytes.items, offset, false);
    metadata_only.doc_limit = 600;
    const middle = (try metadata_only.shallowBlock(300)).block;
    try std.testing.expectEqual(@as(u32, 1), middle.index);
    try std.testing.expectEqual(@as(u32, 510), middle.bounds.last_doc);
    try std.testing.expectEqual(@as(usize, 0), metadata_only.docs_buf.len);
    try std.testing.expectEqual(@as(i32, -1), metadata_only.block_loaded);
    try std.testing.expectEqual(std.math.maxInt(u32), metadata_only.doc());

    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    var it = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, false);
    it.doc_limit = 600;
    try std.testing.expect(try it.nextDoc());
    const pointer = it.docs_buf.ptr;
    const position_block = it.pos_loaded_block;
    const far = (try it.shallowBlock(550)).block;
    try std.testing.expectEqual(@as(u32, 2), far.index);
    try std.testing.expectEqual(@as(u32, 598), far.bounds.last_doc);
    try std.testing.expectEqual(@as(u32, 0), it.doc());
    try std.testing.expectEqual(@as(u32, 1), it.freq());
    try std.testing.expectEqual(@as(i32, 0), it.block_loaded);
    try std.testing.expectEqual(position_block, it.pos_loaded_block);
    try std.testing.expectEqual(pointer, it.docs_buf.ptr);
    try std.testing.expect(try it.advance(300));
    try std.testing.expectEqual(@as(u32, 300), it.doc());
    const backward = (try it.shallowBlock(20)).block;
    try std.testing.expectEqual(@as(u32, 0), backward.index);
    try std.testing.expectEqual(@as(u32, 300), it.doc());
    try std.testing.expectEqual(@as(i32, 1), it.block_loaded);
    try std.testing.expect((try it.shallowBlock(599)) == .exhausted);
    try std.testing.expect(!it.exhausted);
    try std.testing.expectEqual(@as(u32, 300), it.doc());

    var scope = execution_mod.Scope{ .cancelled = null, .max_work = 0 };
    scope.enter();
    const limited = it.shallowBlock(550);
    scope.leave();
    try std.testing.expectError(error.QueryTooComplex, limited);
    try std.testing.expectEqual(@as(u32, 300), it.doc());
    var cancelled = std.atomic.Value(bool).init(true);
    var cancellation = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 100 };
    cancellation.enter();
    const stopped = it.shallowBlock(550);
    cancellation.leave();
    try std.testing.expectError(error.SearchCancelled, stopped);
    try std.testing.expectEqual(@as(u32, 300), it.doc());

    var reuse = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, false);
    reuse.doc_limit = 600;
    _ = try reuse.shallowBlock(300);
    // The metadata cursor can be ahead of, equal to, or behind a real seek.
    try std.testing.expect(try reuse.advance(254));
    try std.testing.expectEqual(@as(u32, 254), reuse.doc());
    try std.testing.expect(try reuse.advance(255));
    try std.testing.expectEqual(@as(u32, 256), reuse.doc());
    try std.testing.expectEqual(freqs[128], reuse.freq());
    _ = try reuse.shallowBlock(20);
    try std.testing.expect(try reuse.advance(511));
    try std.testing.expectEqual(@as(u32, 512), reuse.doc());
    _ = try reuse.shallowBlock(598);
    try std.testing.expect(try reuse.advance(598));
    try std.testing.expectEqual(freqs[299], reuse.freq());
    try std.testing.expect(!try reuse.advance(599));
}

test "shallow compact metadata stays unknown until decoded and malformed skips fail" {
    const a = std.testing.allocator;
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    var short: std.ArrayList(u8) = .empty;
    defer short.deinit(a);
    var positions_short: std.ArrayList(u8) = .empty;
    defer positions_short.deinit(a);
    _ = try appendPostings(&short, &positions_short, a, &.{ 1, 5, 9 }, &.{ 1, 2, 4 }, &.{}, false);
    var compact = try PostingsIterator.init(memory.allocator(), short.items, positions_short.items, 0, false);
    compact.doc_limit = 10;
    try std.testing.expect(compact.compact);
    try std.testing.expect((try compact.shallowBlock(0)) == .unknown);
    try std.testing.expectEqual(@as(usize, 0), compact.docs_buf.len);
    try std.testing.expect(try compact.advance(5));
    try std.testing.expectEqual(@as(u32, 9), (try compact.shallowBlock(6)).block.bounds.last_doc);
    try std.testing.expectEqual(@as(u32, 5), compact.doc());
    try std.testing.expect((try compact.shallowBlock(10)) == .exhausted);
    try std.testing.expectEqual(@as(u32, 5), compact.doc());

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var docs: [300]u32 = undefined;
    var freqs: [300]u32 = @splat(1);
    for (&docs, 0..) |*doc, i| doc.* = @intCast(i * 2);
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &freqs, &.{}, false);
    const base: usize = @intCast(offset);
    // The second entry's zero frequency must fail before any decode or movement.
    std.mem.writeInt(u32, bytes.items[base + 16 + 20 + 4 ..][0..4], 0, .little);
    var bad = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, false);
    bad.doc_limit = 600;
    try std.testing.expectError(error.CorruptFile, bad.shallowBlock(300));
    try std.testing.expect(bad.failed);
    try std.testing.expectEqual(@as(usize, 0), bad.docs_buf.len);
    try std.testing.expectError(error.CorruptFile, bad.nextDoc());
    std.mem.writeInt(u32, bytes.items[base + 16 + 20 + 4 ..][0..4], 1, .little);
    std.mem.writeInt(u64, bytes.items[base + 16 + 20 + 12 ..][0..8], 0, .little);
    bad = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, false);
    bad.doc_limit = 600;
    try std.testing.expectError(error.CorruptFile, bad.shallowBlock(300));
    try std.testing.expectEqual(std.math.maxInt(u32), bad.doc());
}

test "membership frequency validation preserves zero maximum and truncation checks" {
    const a = std.testing.allocator;
    var values: [128]u32 = undefined;
    for (1..33) |bits| for ([_]usize{ 1, 7, 8, 127, 128 }) |n| {
        const maximum: u32 = @intCast((@as(u64, 1) << @intCast(bits)) - 1);
        @memset(values[0..n], maximum);
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        try packVals(&image, a, values[0..n]);
        try std.testing.expectEqual(image.items.len, try posting_values.validateFrequencies(image.items, 0, n, maximum));
        try std.testing.expectError(error.CorruptFile, posting_values.validateFrequencies(image.items, 0, n, maximum - 1));
        for (0..image.items.len) |cut| try std.testing.expectError(error.CorruptFile, posting_values.validateFrequencies(image.items[0..cut], 0, n, maximum));
        values[n / 2] = 0;
        // Keep a nonzero value so full blocks cannot use the all-one marker.
        values[0] = maximum;
        if (n == 1) values[0] = 0;
        image.clearRetainingCapacity();
        try packVals(&image, a, values[0..n]);
        try std.testing.expectError(error.CorruptFile, posting_values.validateFrequencies(image.items, 0, n, maximum));
    };
    for ([_]usize{ 1, 127, 128 }) |n| {
        try std.testing.expectEqual(@as(usize, 1), try posting_values.validateFrequencies(&.{0}, 0, n, 1));
        try std.testing.expectError(error.CorruptFile, posting_values.validateFrequencies(&.{0}, 0, n, 0));
    }
}

test "recovered membership postings validate frequencies without retaining their buffer" {
    const a = std.testing.allocator;
    for ([_]usize{ 1, 127, 128, 257 }) |n| {
        var docs: [257]u32 = undefined;
        var freqs: [257]u32 = undefined;
        for (docs[0..n], freqs[0..n], 0..) |*d, *f, i| {
            d.* = @intCast(i * 3);
            f.* = @intCast(i % 5 + 1);
        }
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        var positions_bytes: std.ArrayList(u8) = .empty;
        defer positions_bytes.deinit(a);
        const offset = try appendPostings(&bytes, &positions_bytes, a, docs[0..n], freqs[0..n], &.{}, false);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var member = try PostingsIterator.initMembership(arena.allocator(), bytes.items, positions_bytes.items, offset, false);
        var seen: usize = 0;
        while (try member.nextDoc()) : (seen += 1) {
            try std.testing.expectEqual(docs[seen], member.doc());
            try std.testing.expectEqual(@as(usize, 0), member.freqs_buf.len);
        }
        try std.testing.expectEqual(n, seen);
        var decode: [128]u32 = undefined;
        var borrowed = try PostingsIterator.initMembershipWithDecodeBuffer(a, bytes.items, positions_bytes.items, offset, false, &decode);
        try std.testing.expect(try borrowed.advance(docs[n - 1]));
        try std.testing.expectEqual(docs[n - 1], borrowed.doc());
        try std.testing.expectEqual(@as(usize, 0), borrowed.freqs_buf.len);
        if (n >= 128) {
            const base: usize = @intCast(offset);
            const blocks_start: usize = @intCast(getU64(bytes.items, base + 8));
            const block: usize = blocks_start + @as(usize, @intCast(getU64(bytes.items, base + 16 + 12)));
            var scratch: [128]u32 = undefined;
            const freq_at = try posting_values.readDocuments(bytes.items, block + 1, 128, &scratch, null);
            bytes.items[freq_at] = 33; // Invalid packed width, not the all-one marker.
            member = try PostingsIterator.initMembership(arena.allocator(), bytes.items, positions_bytes.items, offset, false);
            try std.testing.expectError(error.CorruptFile, member.nextDoc());
        }
    }
}

test "fused posting decode preserves all widths tails carry and overflow rejection" {
    const a = std.testing.allocator;
    for (0..33) |bits| for ([_]usize{ 0, 1, 7, 8, 9, 127, 128 }) |n| for ([_]?u32{ null, 0, 123, std.math.maxInt(u32) - 31 }) |base| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        var gaps: [128]u32 = undefined;
        var wanted: [128]u32 = undefined;
        var actual: [128]u32 = undefined;
        const mask: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
        var total: u64 = base orelse 0;
        var overflow = false;
        for (gaps[0..n], 0..) |*gap, i| {
            gap.* = @intCast((@as(u64, i) * 2654435761 ^ 0xa53c19e7) & mask);
            total += gap.*;
            if (i != 0 or base != null) total += 1;
            if (total > std.math.maxInt(u32)) overflow = true;
            wanted[i] = @truncate(total);
        }
        try packVals(&bytes, a, gaps[0..n]);
        if (overflow) {
            try std.testing.expectError(error.CorruptFile, posting_values.readDocuments(bytes.items, 0, n, actual[0..n], base));
        } else {
            try std.testing.expectEqual(bytes.items.len, try posting_values.readDocuments(bytes.items, 0, n, actual[0..n], base));
            try std.testing.expectEqualSlices(u32, wanted[0..n], actual[0..n]);
        }
    };
}

test "posting frequency reduction preserves all bounded sums and host overflow" {
    var frequencies: [129]u32 = undefined;
    for ([_]u32{ 0, 1, 17, std.math.maxInt(u32) }) |value| {
        @memset(&frequencies, value);
        for (0..129) |length| {
            const wanted = @as(u64, value) * length;
            if (wanted > std.math.maxInt(usize)) {
                try std.testing.expectError(error.CorruptFile, sumPostingFrequencies(frequencies[0..length]));
            } else {
                try std.testing.expectEqual(@as(usize, @intCast(wanted)), try sumPostingFrequencies(frequencies[0..length]));
            }
        }
    }
    try std.testing.expectError(error.CorruptFile, sumPostingFrequencies(&frequencies));
    // Unequal lanes and every starting offset catch dropped/repeated lanes
    // that uniform inputs cannot distinguish. Keep an independent wide sum.
    for (&frequencies, 0..) |*frequency, i| frequency.* = @truncate(@as(u64, i) * 2654435761);
    for (0..frequencies.len) |start| {
        var wanted: u64 = 0;
        for (0..@min(postings_block_len, frequencies.len - start) + 1) |length| {
            if (length != 0) wanted += frequencies[start + length - 1];
            if (wanted > std.math.maxInt(usize)) {
                try std.testing.expectError(error.CorruptFile, sumPostingFrequencies(frequencies[start..][0..length]));
            } else {
                try std.testing.expectEqual(@as(usize, @intCast(wanted)), try sumPostingFrequencies(frequencies[start..][0..length]));
            }
        }
    }
}

test "relative posting blocks preserve sparse seek positions and predecessor bounds" {
    const a = std.testing.allocator;
    var docs: [385]u32 = undefined;
    var frequencies: [385]u32 = undefined;
    var positions: [385 * 3]u32 = undefined;
    var used: usize = 0;
    for (&docs, &frequencies, 0..) |*doc, *frequency, i| {
        doc.* = @intCast(1_000_000 + i * 3);
        frequency.* = @intCast(i % 3 + 1);
        for (0..frequency.*) |j| positions[used + j] = @intCast(j * 3);
        used += frequency.*;
    }
    for ([_]bool{ false, true }) |has_positions| {
        {
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(a);
            var positions_bytes: std.ArrayList(u8) = .empty;
            defer positions_bytes.deinit(a);
            var list = ListSink{ .list = &bytes, .gpa = a };
            var positions_list = ListSink{ .list = &positions_bytes, .gpa = a };
            var sink = list.sink();
            var positions_sink = positions_list.sink();
            var workspace = PostingsWorkspace.init(a);
            defer workspace.deinit();
            const offset = (try writePostingsWithWorkspace(&sink, &positions_sink, &workspace, &docs, &frequencies, if (has_positions) positions[0..used] else &.{}, has_positions, null)).offset;
            const base: usize = @intCast(offset);
            var memory = std.heap.ArenaAllocator.init(a);
            defer memory.deinit();
            var iterator = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, has_positions);
            var at: usize = 0;
            for (docs, frequencies) |doc, frequency| {
                try std.testing.expect(try iterator.nextDoc());
                try std.testing.expectEqual(doc, iterator.doc());
                try std.testing.expectEqual(frequency, iterator.freq());
                if (has_positions) try std.testing.expectEqualSlices(u32, positions[at..][0..frequency], try iterator.positions());
                at += frequency;
            }
            try std.testing.expect(!try iterator.nextDoc());
            for ([_]usize{ 0, 1, 63, 126, 127, 128, 129, 255, 256, 383, 384 }) |target| {
                iterator = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, has_positions);
                try std.testing.expect(try iterator.advance(docs[target]));
                try std.testing.expectEqual(docs[target], iterator.doc());
                try std.testing.expectEqual(frequencies[target], iterator.freq());
                if (has_positions) {
                    const found = try iterator.positions();
                    try std.testing.expectEqual(frequencies[target], found.len);
                    for (found, 0..) |position, j| try std.testing.expectEqual(@as(u32, @intCast(j * 3)), position);
                    const block_start = target / postings_block_len * postings_block_len;
                    const expected_offset = try sumPostingFrequencies(frequencies[block_start .. target + 1]);
                    try std.testing.expectEqual(expected_offset, iterator.position_next_offset);
                    try std.testing.expectEqual(iterator.block_i + 1, iterator.position_next_doc);
                    try std.testing.expectEqualSlices(u32, found, try iterator.positions());
                }
            }
            {
                // A corrupt predecessor base must not silently shift a block.
                const header_len: usize = if (has_positions) 24 else 16;
                std.mem.writeInt(u32, bytes.items[base + header_len ..][0..4], docs[127] + 1, .little);
                iterator = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, has_positions);
                try std.testing.expectError(error.CorruptFile, iterator.advance(docs[128]));
            }
        }
    }
}

test "directory document probes preserve sparse destinations tails and checked load failures" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    try bytes.appendNTimes(a, 0xa5, 13);
    var docs: [769]u32 = undefined;
    var freqs: [769]u32 = undefined;
    for (&docs, &freqs, 0..) |*doc, *freq, i| {
        doc.* = @intCast(7 + i * i + i * 3);
        freq.* = @intCast(i % 5 + 1);
    }
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &freqs, &.{}, false);
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    for ([_]bool{ false, true }) |membership| {
        // Each first seek may enter through a directory midpoint, without
        // first decoding the intervening blocks. The oracle scans source IDs.
        for ([_]u32{ 0, docs[127], docs[127] + 1, docs[256] - 1, docs[511], docs[640], docs[767] + 1, docs[768], docs[768] + 1 }) |target| {
            var it = if (membership)
                try PostingsIterator.initMembership(memory.allocator(), bytes.items, positions_bytes.items, offset, false)
            else
                try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, false);
            var expected: usize = 0;
            while (expected < docs.len and docs[expected] < target) : (expected += 1) {}
            try std.testing.expectEqual(expected < docs.len, try it.advance(target));
            if (expected == docs.len) continue;
            try std.testing.expectEqual(docs[expected], it.doc());
            try std.testing.expectEqual(if (membership) @as(u32, 0) else freqs[expected], it.freq());
            try std.testing.expectEqual(@as(i32, @intCast(expected / 128)), it.block_loaded);
            // The same cursor then crosses a physical boundary and the tail.
            for ([_]usize{ 640, 768 }) |next| if (next > expected) {
                try std.testing.expect(try it.advance(docs[next]));
                try std.testing.expectEqual(docs[next], it.doc());
            };
            try std.testing.expect(!try it.advance(docs[768] + 1));
        }
    }
    const base: usize = @intCast(offset);
    const selected = base + 16 + 5 * 20;
    for ([_]bool{ false, true }) |bad_offset| {
        const broken = try a.dupe(u8, bytes.items);
        defer a.free(broken);
        if (bad_offset)
            std.mem.writeInt(u64, broken[selected + 12 ..][0..8], 0, .little)
        else
            std.mem.writeInt(u32, broken[selected + 4 ..][0..4], 0, .little);
        var it = try PostingsIterator.initMembership(memory.allocator(), broken, positions_bytes.items, offset, false);
        try std.testing.expectError(error.CorruptFile, it.advance(docs[640]));
        try std.testing.expect(it.failed);
        try std.testing.expectError(error.CorruptFile, it.nextDoc());
    }
    // The first input owner, not the projected probe, rejects a short table.
    try std.testing.expectError(error.CorruptFile, PostingsIterator.init(memory.allocator(), bytes.items[0 .. base + 16 + 7 * 20 - 1], positions_bytes.items, offset, false));
}

test "checked block context preserves first middle tail offsets bases and corruption rejection" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    // A nonzero posting origin distinguishes absolute block limits from offsets.
    try bytes.appendNTimes(a, 0xa5, 17);
    var docs: [257]u32 = undefined;
    var freqs: [257]u32 = undefined;
    for (&docs, &freqs, 0..) |*doc, *freq, i| {
        doc.* = @intCast(1_000_000 + i * 3);
        freq.* = @intCast(i % 3 + 1);
    }
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &freqs, &.{}, false);
    const base: usize = @intCast(offset);
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    for ([_]bool{ false, true }) |membership| {
        var it = if (membership)
            try PostingsIterator.initMembership(memory.allocator(), bytes.items, positions_bytes.items, offset, false)
        else
            try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, false);
        it.doc_limit = docs[256] + 1;
        for (0..3) |block| {
            const first = block * 128;
            const end = @min(first + 128, docs.len);
            try std.testing.expect(try it.advance(docs[first]));
            try std.testing.expectEqual(docs[first], it.doc());
            try std.testing.expectEqual(if (membership) @as(u32, 0) else freqs[first], it.freq());
            const blocks_start: usize = @intCast(std.mem.readInt(u64, bytes.items[base + 8 ..][0..8], .little));
            const expected_limit = if (block == 2) base else blocks_start + @as(usize, @intCast(std.mem.readInt(u64, bytes.items[base + 16 + (block + 1) * 20 + 12 ..][0..8], .little)));
            try std.testing.expectEqual(expected_limit, it.block_limit);
            const borrowed = try it.borrowPosition();
            try std.testing.expectEqualSlices(u32, docs[first..end], borrowed.docs);
            try std.testing.expectEqual(@as(usize, 0), borrowed.at);
        }
    }
    const middle = base + 16 + 20;
    const next = middle + 20;
    const middle_offset = std.mem.readInt(u64, bytes.items[middle + 12 ..][0..8], .little);
    const next_offset = std.mem.readInt(u64, bytes.items[next + 12 ..][0..8], .little);
    for (0..6) |damage| {
        const broken = try a.dupe(u8, bytes.items);
        defer a.free(broken);
        switch (damage) {
            0 => std.mem.writeInt(u32, broken[base + 16 ..][0..4], docs[127] + 1, .little),
            1 => std.mem.writeInt(u64, broken[next + 12 ..][0..8], middle_offset, .little),
            2 => std.mem.writeInt(u64, broken[next + 12 ..][0..8], next_offset + 1, .little),
            3 => std.mem.writeInt(u32, broken[middle..][0..4], docs[255] + 1, .little),
            4 => std.mem.writeInt(u32, broken[middle + 4 ..][0..4], 0, .little),
            else => {},
        }
        var it = try PostingsIterator.initMembership(memory.allocator(), broken, positions_bytes.items, offset, false);
        it.doc_limit = if (damage == 5) docs[255] else docs[256] + 1;
        try std.testing.expectError(error.CorruptFile, it.advance(docs[128]));
        try std.testing.expect(it.failed);
        try std.testing.expectError(error.CorruptFile, it.nextDoc());
    }
}

test "split positions defer truncated and out of range cold directories until positions access" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var docs: [129]u32 = undefined;
    const frequencies: [129]u32 = @splat(1);
    const positions: [129]u32 = @splat(5);
    for (&docs, 0..) |*doc, i| doc.* = @intCast(i * 3);
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &frequencies, &positions, true);
    const base: usize = @intCast(offset);
    const directory: usize = @intCast(getU64(bytes.items, base + 16));
    try std.testing.expectEqual(directory + 3 * @sizeOf(u64), positions_bytes.items.len);

    // COUNT can enumerate every hot block with no cold image or position state.
    var decode: [postings_block_len]u32 = undefined;
    var count = try PostingsIterator.initMembershipWithDecodeBuffer(a, bytes.items, &.{}, offset, true, &decode);
    var seen: usize = 0;
    while (try count.nextDocs()) |block| {
        try std.testing.expectEqualSlices(u32, docs[seen..][0..block.len], block);
        seen += block.len;
    }
    try std.testing.expectEqual(docs.len, seen);
    try std.testing.expectEqual(@as(usize, 0), count.freqs_buf.len);
    try std.testing.expect(count.position_stream == null);
    try std.testing.expectEqual(@as(usize, 0), count.positions_end);

    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    for ([_]usize{ 0, directory - 1, directory, positions_bytes.items.len - 1 }) |end| {
        var iterator = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items[0..end], offset, true);
        try std.testing.expect(try iterator.advance(docs[128]));
        try std.testing.expectEqual(docs[128], iterator.doc());
        try std.testing.expectError(error.CorruptFile, iterator.positions());
        try std.testing.expectError(error.CorruptFile, iterator.nextDoc());
    }
    for ([_]u64{ @as(u64, @intCast(positions_bytes.items.len)) + 1, std.math.maxInt(u64) }) |invalid| {
        std.mem.writeInt(u64, bytes.items[base + 16 ..][0..8], invalid, .little);
        var iterator = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, true);
        try std.testing.expect(try iterator.nextDoc());
        try std.testing.expectError(error.CorruptFile, iterator.positions());
        try std.testing.expectError(error.CorruptFile, iterator.nextDoc());
    }
}

test "split positions boundaries reject wrong endpoints empty and out of range spans" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    // A prefix makes absolute cold offsets observable independently of zero.
    try positions_bytes.appendSlice(a, &.{ 0xa5, 0x5a, 0xff });
    var docs: [129]u32 = undefined;
    const frequencies: [129]u32 = @splat(1);
    const positions: [129]u32 = @splat(5);
    for (&docs, 0..) |*doc, i| doc.* = @intCast(i * 3);
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &frequencies, &positions, true);
    const base: usize = @intCast(offset);
    const directory: usize = @intCast(getU64(bytes.items, base + 16));
    const first = getU64(positions_bytes.items, directory);
    try std.testing.expectEqual(@as(u64, 3), first);
    const valid = try a.dupe(u8, positions_bytes.items);
    defer a.free(valid);
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const Damage = struct { boundary: usize, value: u64 };
    for ([_]Damage{
        .{ .boundary = 0, .value = @intCast(directory) },
        .{ .boundary = 2, .value = @intCast(directory - 1) },
        .{ .boundary = 2, .value = @intCast(directory + 1) },
        .{ .boundary = 1, .value = first },
        .{ .boundary = 1, .value = first - 1 },
        .{ .boundary = 1, .value = @intCast(directory + 1) },
    }) |damage| {
        @memcpy(positions_bytes.items, valid);
        std.mem.writeInt(u64, positions_bytes.items[directory + damage.boundary * 8 ..][0..8], damage.value, .little);
        var iterator = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, true);
        try std.testing.expect(try iterator.nextDoc());
        try std.testing.expectError(error.CorruptFile, iterator.positions());
        try std.testing.expectError(error.CorruptFile, iterator.nextDoc());
    }
}

test "split positions decoder requires payload length to match its bounded span" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var positions_bytes: std.ArrayList(u8) = .empty;
    defer positions_bytes.deinit(a);
    var docs: [256]u32 = undefined;
    const frequencies: [256]u32 = @splat(1);
    const positions: [256]u32 = @splat(5);
    for (&docs, 0..) |*doc, i| doc.* = @intCast(i * 3);
    const offset = try appendPostings(&bytes, &positions_bytes, a, &docs, &frequencies, &positions, true);
    const base: usize = @intCast(offset);
    const directory: usize = @intCast(getU64(bytes.items, base + 16));
    const start: usize = @intCast(getU64(positions_bytes.items, directory));
    const next = getU64(positions_bytes.items, directory + 8);
    try std.testing.expectEqual(@as(u8, 3), positions_bytes.items[start + 2]);
    const valid = try a.dupe(u8, positions_bytes.items);
    defer a.free(valid);
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    var valid_iterator = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, true);
    try std.testing.expect(try valid_iterator.nextDoc());
    {
        // Entry + 128 frequencies + 1 descriptor + term/span framing +
        // 128 decoded gaps + 1 restored position. Cached repetition is entry-only.
        var budget = execution_mod.Scope{ .cancelled = null, .max_work = 262 };
        budget.enter();
        defer budget.leave();
        try std.testing.expectEqualSlices(u32, &.{5}, try valid_iterator.positions());
        try std.testing.expectEqual(@as(usize, 261), budget.work.load(.monotonic));
        try std.testing.expectEqualSlices(u32, &.{5}, try valid_iterator.positions());
        try std.testing.expectEqual(@as(usize, 262), budget.work.load(.monotonic));
    }
    try std.testing.expect(try valid_iterator.advance(docs[128]));
    {
        // The next block validates its span without repeating term framing.
        var budget = execution_mod.Scope{ .cancelled = null, .max_work = 260 };
        budget.enter();
        defer budget.leave();
        try std.testing.expectEqualSlices(u32, &.{5}, try valid_iterator.positions());
        try std.testing.expectEqual(@as(usize, 260), budget.work.load(.monotonic));
    }
    for ([_]u8{ 2, 4, 3 }) |width| {
        @memcpy(positions_bytes.items, valid);
        positions_bytes.items[start + 2] = width;
        // Short/long descriptors keep the original valid boundaries. With the
        // original descriptor, an extra byte inside an otherwise valid span
        // must also be rejected instead of consuming the next block's payload.
        if (width == 3) std.mem.writeInt(u64, positions_bytes.items[directory + 8 ..][0..8], next + 1, .little);
        var iterator = try PostingsIterator.init(memory.allocator(), bytes.items, positions_bytes.items, offset, true);
        try std.testing.expect(try iterator.nextDoc());
        try std.testing.expectError(error.CorruptFile, iterator.positions());
        try std.testing.expectError(error.CorruptFile, iterator.nextDoc());
    }
}

fn postingsAllocationTrial(gpa: Allocator) !void {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    var positions_output: std.ArrayList(u8) = .empty;
    defer positions_output.deinit(gpa);
    var docs: [260]u32 = undefined;
    var freqs: [260]u32 = undefined;
    var positions: [780]u32 = undefined;
    for (0..260) |i| {
        docs[i] = @intCast(i * 2);
        freqs[i] = 3;
        positions[i * 3] = 0;
        positions[i * 3 + 1] = 2;
        positions[i * 3 + 2] = 4;
    }
    const offset = try appendPostings(&output, &positions_output, gpa, &docs, &freqs, &positions, true);
    const expanded = try expandPostings(gpa, output.items, positions_output.items, offset, true);
    defer gpa.free(expanded.doc_ids);
    defer gpa.free(expanded.freqs);
    defer gpa.free(expanded.positions);
    try std.testing.expectEqualSlices(u32, &docs, expanded.doc_ids);
    try std.testing.expectEqualSlices(u32, &positions, expanded.positions);
}
