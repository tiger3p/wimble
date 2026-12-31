//! Bounded exact sparse accumulation. Windows preserve query-dimension addition order.
const index_mod = @import("../testing/index.zig");
const contract = @import("search.zig");
const formats = @import("../storage/formats.zig");
const io_codec = @import("../storage/io.zig");
const extra = @import("extra.zig");
const search = @import("../query/model.zig");
const execution_mod = @import("../runtime/execution.zig");
const payload_index_mod = @import("../index/read/payload_index.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");
const allocation_test_mod = @import("../testing/allocations.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const A = std.mem.Allocator;
// A 1024-document window keeps the complete accumulator below 16 KiB for the
// established bounded-workspace path while amortizing cursor scans over four
// times as many documents. Posting progress and score order remain unchanged.
const window_docs = 1024;
const sparse_window_docs = 256;
// A wide pass amortizes query-cursor scans for distributed posting unions.
// Keep it bounded so one request cannot turn the accumulator into a full-index
// score cache; the ordinary window remains the low-workspace fallback.
const wide_window_docs = 4096;
// Both passes share the same cursors and Window. The overlap-only pass must
// not change score storage or the scoring-posting counter.
pub const WindowContents = enum { scores_and_marks, query_overlaps, overlaps_only };
const Cursor = struct {
    // `.slice` mode borrows `base`, `remaining`, `blocks` directly with 0 overhead.
    // `.file` mode tracks `pos`..`total` over `file_bytes`/`file_blocks` and caches
    // the current posting head (`current_doc`) in registers without heap allocation.
    base: []const u8 = &.{},
    remaining: []const u8 = &.{},
    blocks: []const u8 = &.{},
    file_bytes: ?io_codec.PagedFile = null,
    file_blocks: ?io_codec.PagedFile = null,
    pos: usize = 0,
    total: usize = 0,
    current_doc: u32 = 0,
    max_pos: f32,
    weight: f32,
    params: extra.SparseU8Params,

    fn fromList(list: extra.Reader.Field.PostingList, weight: f32) !Cursor {
        if (list.bytes.sliceOrNull()) |bytes| {
            return .{
                .base = bytes,
                .remaining = bytes,
                .blocks = list.blocks.sliceOrNull() orelse &.{},
                .total = list.count,
                .max_pos = list.max_pos,
                .weight = weight,
                .params = list.params,
            };
        }
        const pf = list.bytes.file;
        const pblocks: ?io_codec.PagedFile = switch (list.blocks) {
            .file => |fb| if (fb.size != 0) fb else null,
            .slice => null,
        };
        var doc_b: [4]u8 = undefined;
        try pf.readExact(0, &doc_b);
        return .{
            .file_bytes = pf,
            .file_blocks = pblocks,
            .pos = 0,
            .total = list.count,
            .current_doc = formats.getU32(&doc_b, 0),
            .max_pos = list.max_pos,
            .weight = weight,
            .params = list.params,
        };
    }

    inline fn isDone(self: Cursor) bool {
        return if (self.file_bytes != null) self.pos >= self.total else self.remaining.len == 0;
    }

    inline fn remainingCount(self: Cursor, comptime datatype: extra.Datatype) usize {
        return if (self.file_bytes != null) self.total -| self.pos else self.remaining.len / extra.sparsePostingStride(datatype);
    }

    inline fn doc(self: Cursor) u32 {
        return if (self.file_bytes != null) self.current_doc else formats.getU32(self.remaining, 0);
    }

    fn lastDoc(self: Cursor, datatype: extra.Datatype) !u32 {
        const stride = extra.sparsePostingStride(datatype);
        if (self.file_bytes) |pf| {
            var b: [4]u8 = undefined;
            try pf.readExact(@as(u64, self.total - 1) * stride, &b);
            return formats.getU32(&b, 0);
        }
        return formats.getU32(self.remaining, self.remaining.len - stride);
    }

    fn advance(self: *Cursor, comptime datatype: extra.Datatype) void {
        self.remaining = self.remaining[extra.sparsePostingStride(datatype)..];
    }

    fn position(self: Cursor, comptime datatype: extra.Datatype) usize {
        return if (self.file_bytes != null) self.pos else (self.base.len - self.remaining.len) / extra.sparsePostingStride(datatype);
    }

    const BlockMax = struct { value: f32, steps: usize };
    fn blockMaxBefore(self: Cursor, comptime datatype: extra.Datatype, end_exclusive: u64) !BlockMax {
        if (self.file_bytes != null) {
            const fb = self.file_blocks orelse return .{ .value = self.max_pos, .steps = 1 };
            const num_blocks: usize = @intCast(fb.size / 8);
            var bi = self.pos / extra.sparse_block_len;
            var max_v: f32 = 0;
            var steps: usize = 0;
            var b_buf: [32 * 8]u8 = undefined;
            while (bi < num_blocks) {
                const batch: usize = @min(@as(usize, 32), num_blocks - bi);
                try fb.readExact(@as(u64, bi) * 8, b_buf[0 .. batch * 8]);
                for (0..batch) |i| {
                    steps += 1;
                    const b_last = formats.getU32(&b_buf, i * 8);
                    const b_max: f32 = @bitCast(formats.getU32(&b_buf, i * 8 + 4));
                    if (b_max > max_v) max_v = b_max;
                    if (@as(u64, b_last) + 1 >= end_exclusive) return .{ .value = max_v, .steps = @max(steps, 1) };
                }
                bi += batch;
            }
            return .{ .value = max_v, .steps = @max(steps, 1) };
        }
        if (self.blocks.len == 0) return .{ .value = self.max_pos, .steps = 1 };
        const num_blocks = self.blocks.len / 8;
        var bi = self.position(datatype) / extra.sparse_block_len;
        var max_v: f32 = 0;
        var steps: usize = 0;
        while (bi < num_blocks) : (bi += 1) {
            steps += 1;
            const b_last = formats.getU32(self.blocks, bi * 8);
            const b_max: f32 = @bitCast(formats.getU32(self.blocks, bi * 8 + 4));
            if (b_max > max_v) max_v = b_max;
            if (@as(u64, b_last) + 1 >= end_exclusive) break;
        }
        return .{ .value = max_v, .steps = @max(steps, 1) };
    }
    /// Skip directly to the first posting with doc >= target without scanning
    /// intervening postings (O(blocks + log(256))). Returns work steps spent.
    fn skipTo(self: *Cursor, comptime datatype: extra.Datatype, target: u64) !usize {
        const stride = extra.sparsePostingStride(datatype);
        if (self.file_bytes) |pf| {
            const total = self.total;
            var pos = self.pos;
            var steps: usize = 0;
            var lo: usize = pos;
            var hi: usize = total;
            if (self.file_blocks) |fb| {
                const num_blocks: usize = @intCast(fb.size / 8);
                var bi = pos / extra.sparse_block_len;
                var b_buf: [32 * 8]u8 = undefined;
                var found_block = false;
                while (bi < num_blocks and !found_block) {
                    const batch: usize = @min(@as(usize, 32), num_blocks - bi);
                    try fb.readExact(@as(u64, bi) * 8, b_buf[0 .. batch * 8]);
                    for (0..batch) |i| {
                        if (@as(u64, formats.getU32(&b_buf, i * 8)) < target) {
                            steps += 1;
                        } else {
                            bi += i;
                            found_block = true;
                            break;
                        }
                    }
                    if (!found_block) bi += batch;
                }
                if (!found_block or bi >= num_blocks) {
                    self.pos = total;
                    return @max(steps, 1);
                }
                const block_start = bi * extra.sparse_block_len;
                if (block_start > pos) pos = block_start;
                lo = pos;
                hi = @min(total, (bi + 1) * extra.sparse_block_len);
            }
            const span = hi - lo;
            var page: [extra.sparse_block_len * 8]u8 = undefined;
            if (span != 0) {
                try pf.readExact(@as(u64, lo) * stride, page[0 .. span * stride]);
                const base_idx = lo;
                var rel_lo: usize = 0;
                var rel_hi: usize = span;
                while (rel_lo < rel_hi) {
                    steps += 1;
                    const mid = rel_lo + (rel_hi - rel_lo) / 2;
                    if (@as(u64, formats.getU32(&page, mid * stride)) < target) rel_lo = mid + 1 else rel_hi = mid;
                }
                lo = base_idx + rel_lo;
                self.pos = lo;
                if (rel_lo < span) {
                    self.current_doc = formats.getU32(&page, rel_lo * stride);
                    return @max(steps, 1);
                }
            } else {
                self.pos = lo;
            }
            if (lo < total) {
                var doc_b: [4]u8 = undefined;
                try pf.readExact(@as(u64, lo) * stride, &doc_b);
                self.current_doc = formats.getU32(&doc_b, 0);
            }
            return @max(steps, 1);
        }
        const total = self.base.len / stride;
        var pos = self.position(datatype);
        var steps: usize = 0;
        if (self.blocks.len != 0) {
            const num_blocks = self.blocks.len / 8;
            var bi = pos / extra.sparse_block_len;
            while (bi < num_blocks and @as(u64, formats.getU32(self.blocks, bi * 8)) < target) : (bi += 1) {
                steps += 1;
            }
            if (bi >= num_blocks) {
                self.remaining = self.base[self.base.len..];
                return @max(steps, 1);
            }
            const block_start = bi * extra.sparse_block_len;
            if (block_start > pos) pos = block_start;
            var lo = pos;
            var hi = @min(total, (bi + 1) * extra.sparse_block_len);
            while (lo < hi) {
                steps += 1;
                const mid = lo + (hi - lo) / 2;
                if (@as(u64, formats.getU32(self.base, mid * stride)) < target) lo = mid + 1 else hi = mid;
            }
            self.remaining = self.base[lo * stride ..];
            return @max(steps, 1);
        }
        var lo = pos;
        var hi = total;
        while (lo < hi) {
            steps += 1;
            const mid = lo + (hi - lo) / 2;
            if (@as(u64, formats.getU32(self.base, mid * stride)) < target) lo = mid + 1 else hi = mid;
        }
        self.remaining = self.base[lo * stride ..];
        return @max(steps, 1);
    }
};

inline fn chargeWork(comptime local_work: bool, comptime uncancelled: bool, work: if (local_work) *execution_mod.LocalWork else ?*execution_mod.Scope, execution: *contract.Execution, amount: usize) !void {
    if (!local_work) {
        return execution.checkManyInScope(work, amount);
    }
    if (!uncancelled) {
        return execution.checkManyLocalWork(work, amount);
    }
    if (amount > work.limit -| work.used) return error.QueryTooComplex;
    work.used += amount;
}

const Window = struct {
    start: u32 = 0,
    end: u64 = 0,
    scores: []f64,
    score_marks: []u8,
    fn contains(self: *const Window, doc: u32) bool {
        const span: usize = @intCast(self.end - self.start);
        return doc >= self.start and doc < self.end and contract.bit(self.score_marks[0 .. span / 8], doc - self.start);
    }
};

fn wideWindowSavesWork(posting_count: u64, docs: u32, covered_docs: u64) bool {
    const narrow: u64 = if (posting_count >= docs) window_docs else sparse_window_docs;
    const wide: u64 = wide_window_docs;

    // Posting consumption is identical. Widen only when it does not increase
    // initialized/scanned documents and removes complete cursor passes.
    const narrow_windows = @min(posting_count, std.math.divCeil(u64, covered_docs, narrow) catch unreachable);
    const wide_windows = @min(posting_count, std.math.divCeil(u64, covered_docs, wide) catch unreachable);
    return wide_windows *| wide <= narrow_windows *| narrow and wide_windows < narrow_windows;
}

fn chooseWideWindow(posting_count: u64, cursors: []const Cursor, datatype: extra.Datatype, docs: u32) !bool {
    if (!wideWindowSavesWork(posting_count, docs, docs)) return false;
    var first: u32 = std.math.maxInt(u32);
    var last: u32 = 0;
    for (cursors) |cursor| {
        first = @min(first, cursor.doc());
        last = @max(last, try cursor.lastDoc(datatype));
    }
    return first != std.math.maxInt(u32) and wideWindowSavesWork(posting_count, docs, @as(u64, last) - first + 1);
}

fn loadCursors(cursors: *std.ArrayList(Cursor), a: A, field: extra.Reader.Field, query: contract.Sparse, execution: *contract.Execution) !struct { postings: u64, non_negative_weights: bool, has_blocks: bool } {
    var posting_count: u64 = 0;
    var non_negative_weights = true;
    var has_blocks = false;
    for (query.indices, query.values) |dimension, weight| {
        try execution.check();
        if (weight < 0) non_negative_weights = false;
        const list = field.postingList(dimension);
        posting_count +|= list.count;
        if (list.blocks.len() != 0) has_blocks = true;
        if (list.count != 0) try cursors.append(a, try Cursor.fromList(list, weight));
    }
    return .{ .postings = posting_count, .non_negative_weights = non_negative_weights, .has_blocks = has_blocks };
}

pub const Accumulator = struct {
    allocator: A,
    cursors: std.ArrayList(Cursor),
    window: Window,
    postings: u64 = 0,
    datatype: extra.Datatype,
    window_span: u32,
    non_negative_weights: bool = false,
    has_blocks: bool = false,

    pub fn init(a: A, field: extra.Reader.Field, query: contract.Sparse, execution: *contract.Execution) !Accumulator {
        var cursors: std.ArrayList(Cursor) = .empty;
        errdefer cursors.deinit(a);
        try cursors.ensureTotalCapacityPrecise(a, query.indices.len);
        const loaded = try loadCursors(&cursors, a, field, query, execution);
        const use_block_window = loaded.non_negative_weights and loaded.has_blocks;
        const fallback_span: u32 = if (use_block_window)
            @intCast(extra.sparse_block_len)
        else if (loaded.postings >= field.docs)
            window_docs
        else
            sparse_window_docs;
        const try_wide = !use_block_window and try chooseWideWindow(loaded.postings, cursors.items, field.datatype, field.docs);
        const target_span: u32 = if (try_wide) wide_window_docs else fallback_span;
        const window_alloc = allocWindow(a, target_span) catch |err| blk: {
            if (try_wide and err == error.OutOfMemory) break :blk try allocWindow(a, fallback_span);
            return err;
        };
        return .{
            .allocator = a,
            .cursors = cursors,
            .window = window_alloc.window,
            .datatype = field.datatype,
            .window_span = window_alloc.span,
            .non_negative_weights = loaded.non_negative_weights,
            .has_blocks = loaded.has_blocks,
        };
    }

    fn allocWindow(a: A, span: u32) !struct { window: Window, span: u32 } {
        const scores = try a.alloc(f64, span);
        errdefer a.free(scores);
        const marks = try a.alloc(u8, span);
        return .{ .window = .{ .scores = scores, .score_marks = marks }, .span = span };
    }

    pub fn reset(self: *Accumulator, field: extra.Reader.Field, query: contract.Sparse, execution: *contract.Execution) !void {
        self.cursors.clearRetainingCapacity();
        const loaded = try loadCursors(&self.cursors, self.allocator, field, query, execution);
        self.non_negative_weights = loaded.non_negative_weights;
        self.has_blocks = loaded.has_blocks;
        const desired: u32 = if (loaded.non_negative_weights and loaded.has_blocks)
            @intCast(extra.sparse_block_len)
        else if (loaded.postings >= field.docs)
            window_docs
        else
            sparse_window_docs;
        const cap: u32 = @intCast(self.window.scores.len);
        self.window_span = if (cap == wide_window_docs and !loaded.has_blocks) wide_window_docs else @min(cap, desired);
    }

    pub fn deinit(self: *Accumulator) void {
        self.cursors.deinit(self.allocator);
        self.allocator.free(self.window.scores);
        self.allocator.free(self.window.score_marks);
    }

    pub fn next(self: *Accumulator, comptime contents: WindowContents, execution: *contract.Execution) !?*const Window {
        return self.nextWithThreshold(contents, execution, null);
    }

    /// Block-max WAND window skip: when threshold > 0 and all query weights
    /// are non-negative, skip any window whose exact sum of per-cursor
    /// block upper bounds is strictly below threshold without decoding a single posting.
    pub fn nextWithThreshold(self: *Accumulator, comptime contents: WindowContents, execution: *contract.Execution, threshold: ?f32) !?*const Window {
        // Cursor traversal and Window updates cannot allocate or call out.
        // Borrow only here, after init/reset has completed its allocations.
        const scope = execution_mod.borrowCurrent();
        if (execution_mod.borrowLocalWork(scope)) |borrowed| {
            var work = borrowed;
            defer work.finish();
            const uncancelled = work.cancelled == null and execution.options.cancelled == null;
            return switch (self.datatype) {
                inline else => |datatype| if (uncancelled and self.canBatchWindowWork(datatype, &work))
                    self.nextWithWork(contents, datatype, true, true, true, &work, execution, threshold)
                else if (uncancelled)
                    self.nextWithWork(contents, datatype, true, true, false, &work, execution, threshold)
                else
                    self.nextWithWork(contents, datatype, true, false, false, &work, execution, threshold),
            };
        }
        return switch (self.datatype) {
            inline else => |datatype| self.nextWithWork(contents, datatype, false, false, false, scope, execution, threshold),
        };
    }

    fn canBatchWindowWork(self: *const Accumulator, comptime datatype: extra.Datatype, work: *const execution_mod.LocalWork) bool {
        var required = @as(usize, self.window_span) +| self.cursors.items.len *| 2;
        for (self.cursors.items) |cursor| required +|= cursor.remainingCount(datatype);
        return required <= work.limit -| work.used;
    }

    fn nextWithWork(self: *Accumulator, comptime contents: WindowContents, comptime datatype: extra.Datatype, comptime local_work: bool, comptime uncancelled: bool, comptime batch_work: bool, work: if (local_work) *execution_mod.LocalWork else ?*execution_mod.Scope, execution: *contract.Execution, threshold: ?f32) !?*const Window {
        comptime std.debug.assert(!batch_work or (local_work and uncancelled));
        const scores = contents == .scores_and_marks;
        const prune_threshold: ?f32 = if (scores and self.non_negative_weights) blk: {
            if (threshold) |t| if (std.math.isFinite(t) and t > 0) break :blk t;
            break :blk null;
        } else null;
        const span: u32 = if (scores and self.non_negative_weights and self.has_blocks)
            @min(self.window_span, @as(u32, @intCast(extra.sparse_block_len)))
        else
            self.window_span;
        var start: u32 = undefined;
        while (true) {
            var first: ?u32 = null;
            if (prune_threshold != null) {
                if (self.cursors.items.len != 0) {
                    try chargeWork(local_work, uncancelled, work, execution, self.cursors.items.len);
                }
                for (self.cursors.items) |cursor| {
                    first = if (first) |previous| @min(previous, cursor.doc()) else cursor.doc();
                }
            } else {
                for (self.cursors.items) |cursor| {
                    if (batch_work) work.used += 1 else try chargeWork(local_work, uncancelled, work, execution, 1);
                    first = if (first) |previous| @min(previous, cursor.doc()) else cursor.doc();
                }
            }
            start = first orelse return null;
            const end = @as(u64, start) + span;
            if (prune_threshold) |min_score| {
                var window_upper: f64 = 0;
                var block_steps: usize = 0;
                for (self.cursors.items) |cursor| {
                    if (cursor.doc() < end) {
                        const bm = try cursor.blockMaxBefore(datatype, end);
                        window_upper += @as(f64, cursor.weight) * @as(f64, bm.value);
                        block_steps += bm.steps;
                    }
                }
                if (block_steps != 0) try chargeWork(local_work, uncancelled, work, execution, block_steps);
                if (@as(f32, @floatCast(window_upper)) < min_score) {
                    var keep: usize = 0;
                    var skip_steps: usize = 0;
                    for (self.cursors.items) |before| {
                        var cursor = before;
                        if (cursor.doc() < end) skip_steps += try cursor.skipTo(datatype, end);
                        if (!cursor.isDone()) {
                            self.cursors.items[keep] = cursor;
                            keep += 1;
                        }
                    }
                    self.cursors.items.len = keep;
                    if (skip_steps != 0) try chargeWork(local_work, uncancelled, work, execution, skip_steps);
                    continue;
                }
            }
            break;
        }
        if (batch_work and prune_threshold != null and !self.canBatchWindowWork(datatype, work)) {
            return self.scanWindow(contents, datatype, local_work, uncancelled, false, work, execution, start, span);
        }
        return self.scanWindow(contents, datatype, local_work, uncancelled, batch_work, work, execution, start, span);
    }

    inline fn scanWindow(self: *Accumulator, comptime contents: WindowContents, comptime datatype: extra.Datatype, comptime local_work: bool, comptime uncancelled: bool, comptime batch_work: bool, work: if (local_work) *execution_mod.LocalWork else ?*execution_mod.Scope, execution: *contract.Execution, start: u32, span: u32) !*const Window {
        const scores = contents == .scores_and_marks;
        const overlaps = contents != .scores_and_marks;
        const count_postings = contents != .overlaps_only;
        const window = &self.window;
        window.start = start;
        window.end = @as(u64, start) + span;
        if (scores) {
            @memset(window.scores[0..span], 0);
            @memset(window.score_marks[0..span], 0);
        }
        if (overlaps) @memset(window.score_marks[0 .. span / 8], 0);
        const initialized = if (scores) span else span / 8;
        if (batch_work) work.used += initialized else try chargeWork(local_work, uncancelled, work, execution, initialized);
        // Cursors retain the query's sorted dimension order, including negative
        // and zero weights. No positive-only bounds or reordering are used.
        var page_buf: [extra.sparse_block_len * 8]u8 = undefined;
        const stride = extra.sparsePostingStride(datatype);
        var remaining: usize = 0;
        for (self.cursors.items) |before| {
            var cursor = before;
            const unit_weight = cursor.weight == 1;
            if (batch_work) work.used += 1 else try chargeWork(local_work, uncancelled, work, execution, 1);
            var consumed: usize = 0;
            if (cursor.file_bytes) |pf| {
                while (cursor.pos < cursor.total and cursor.current_doc < window.end) {
                    const batch: usize = @min(extra.sparse_block_len, cursor.total - cursor.pos);
                    try pf.readExact(@as(u64, cursor.pos) * stride, page_buf[0 .. batch * stride]);
                    var i: usize = 0;
                    while (i < batch) : (i += 1) {
                        const d = formats.getU32(&page_buf, i * stride);
                        if (d >= window.end) {
                            cursor.current_doc = d;
                            break;
                        }
                        if (!batch_work) try chargeWork(local_work, uncancelled, work, execution, 1);
                        const offset = d - start;
                        if (scores) {
                            const value: f32 = switch (datatype) {
                                .float32 => @bitCast(formats.getU32(&page_buf, i * stride + 4)),
                                .float16 => @as(f16, @bitCast(formats.getU16(&page_buf, i * stride + 4))),
                                .uint8 => extra.sparseU8Decode(page_buf[i * stride + 4], cursor.params),
                            };
                            const contribution = if (unit_weight) @as(f64, value) else @as(f64, cursor.weight) * value;
                            window.scores[offset] += contribution;
                            window.score_marks[offset] = 1;
                        }
                        if (overlaps) {
                            const overlap = &window.score_marks[offset / 8];
                            const overlap_bit = @as(u8, 1) << @as(u3, @intCast(offset % 8));
                            if (overlap.* & overlap_bit == 0) overlap.* |= overlap_bit;
                        }
                    }
                    cursor.pos += i;
                    consumed += i;
                    if (i < batch) break;
                    if (cursor.pos < cursor.total) {
                        var doc_b: [4]u8 = undefined;
                        try pf.readExact(@as(u64, cursor.pos) * stride, &doc_b);
                        cursor.current_doc = formats.getU32(&doc_b, 0);
                    }
                }
            } else {
                const bytes_before = cursor.remaining.len;
                while (cursor.remaining.len != 0 and cursor.doc() < window.end) : (cursor.advance(datatype)) {
                    if (!batch_work) try chargeWork(local_work, uncancelled, work, execution, 1);
                    // Reread after the execution checkpoint. Frames bind byte
                    // boundaries only; raw values may still have mutable aliases.
                    const offset = cursor.doc() - start;
                    if (scores) {
                        const value: f32 = switch (datatype) {
                            .float32 => @bitCast(formats.getU32(cursor.remaining, 4)),
                            .float16 => @as(f16, @bitCast(formats.getU16(cursor.remaining, 4))),
                            .uint8 => extra.sparseU8Decode(cursor.remaining[4], cursor.params),
                        };
                        // Unit weights are common in sparse queries. Keep this
                        // decision outside the posting data: LLVM can version the
                        // cursor loop without changing f64 addition order.
                        const contribution = if (unit_weight) @as(f64, value) else @as(f64, cursor.weight) * value;
                        window.scores[offset] += contribution;
                        window.score_marks[offset] = 1;
                    }
                    if (overlaps) {
                        const overlap = &window.score_marks[offset / 8];
                        const overlap_bit = @as(u8, 1) << @as(u3, @intCast(offset % 8));
                        if (overlap.* & overlap_bit == 0) overlap.* |= overlap_bit;
                    }
                }
                consumed = (bytes_before - cursor.remaining.len) / stride;
            }
            if (batch_work) work.used += consumed;
            if (count_postings) self.postings += consumed;
            if (!cursor.isDone()) {
                self.cursors.items[remaining] = cursor;
                remaining += 1;
            }
        }
        // Retain query dimension order while dropping exhausted posting lists.
        self.cursors.items.len = remaining;
        return window;
    }
};

/// Count the inverted entries an exact posting pass would consume. Planning
/// uses the same per-dimension dictionary lookup as Accumulator.reset, without
/// allocating its window or publishing cursor state.
pub fn postingCount(field: extra.Reader.Field, query: contract.Sparse, execution: *contract.Execution) !u64 {
    var count: u64 = 0;
    for (query.indices) |dimension| {
        try execution.check();
        count +|= field.postingList(dimension).count;
    }
    return count;
}

inline fn windowWordCount(window: anytype) usize {
    return @intCast((window.end - window.start) / 128);
}

/// A sparse eligibility list is the producer's exact compact representation.
/// For float32 rows, forward row values and inverted values are identical, so
/// compare the complete merge work against the complete posting traversal.
/// Quantized postings deliberately retain the inverted path because original
/// rows do not carry their compressed values.
pub fn preferSelectedRows(field: extra.Reader.Field, query: contract.Sparse, eligible: contract.Eligibility, postings: u64, execution: *contract.Execution) !bool {
    if (field.datatype != .float32 or eligible.filter != .sparse) return false;
    var row_work: u64 = 0;
    for (eligible.filter.sparse) |doc| {
        try execution.check();
        row_work +|= query.indices.len + field.rowCount(doc) + 1;
        if (row_work >= postings) return false;
    }
    return true;
}

/// Sparse IDs minimize storage. A posting pass instead prefers one bitmap
/// construction when its bounded byte/id work is smaller than the number of
/// candidates that would each require a sorted-ID membership search.
pub fn preferDenseFilter(eligible: contract.Eligibility, postings: u64) bool {
    if (eligible.filter != .sparse or eligible.filter.sparse.len == 0) return false;
    const build_work = contract.maskBytes(eligible.docs) + eligible.filter.sparse.len;
    return build_work < postings;
}

/// Exact forward scoring for a completed sparse selection. Eligibility owns
/// ascending publication order; Field owns immutable sorted rows. This path
/// evaluates every selected row, including zero and negative scores, so TopK
/// ties and the distance budget match the inverted exact contract.
pub fn collectSelectedRowsSnapshot(field: extra.Reader.Field, query: contract.Sparse, eligible: contract.Eligibility, segment_ord: u32, execution: *contract.Execution, stats: *contract.Stats, collector: *search.TopKCollector) !void {
    std.debug.assert(field.datatype == .float32 and eligible.filter == .sparse);
    var iterator = eligible.iterator();
    while (try iterator.next(execution)) |doc| {
        const before = execution.evaluations;
        const score = try scoreSelectedFloat32(field, doc, query, execution);
        stats.distance_evaluations += execution.evaluations - before;
        try collector.push(.{ .segment_ord = segment_ord, .doc_id = doc, .score = score });
    }
}

fn scoreSelectedFloat32(field: extra.Reader.Field, doc: u32, query: contract.Sparse, execution: *contract.Execution) !f32 {
    const scope = execution_mod.borrowCurrent();
    if (execution_mod.borrowLocalWork(scope)) |borrowed| {
        var work = borrowed;
        defer work.finish();
        const uncancelled = work.cancelled == null and execution.options.cancelled == null;
        return if (uncancelled)
            scoreSelectedFloat32WithWork(true, true, field, doc, query, &work, execution)
        else
            scoreSelectedFloat32WithWork(true, false, field, doc, query, &work, execution);
    }
    return scoreSelectedFloat32WithWork(false, false, field, doc, query, scope, execution);
}

fn scoreSelectedFloat32WithWork(comptime local_work: bool, comptime uncancelled: bool, field: extra.Reader.Field, doc: u32, query: contract.Sparse, work: if (local_work) *execution_mod.LocalWork else ?*execution_mod.Scope, execution: *contract.Execution) !f32 {
    if (uncancelled) {
        try execution.evaluateUncancelledLocalWork(work);
    } else if (local_work) {
        try execution.evaluateLocalWork(work);
    } else try execution.evaluateInScope(work);
    const row_src = try field.rowSource(doc);
    if (row_src.len() == 0) return error.InvalidVector;
    const count: usize = try row_src.readU32(0);
    var query_index: usize = 0;
    var row_index: usize = 0;
    var sum: f64 = 0;
    var chunk: [256 * 8]u8 = undefined;
    var chunk_base: usize = 0;
    var chunk_len: usize = 0;
    while (query_index < query.indices.len and row_index < count) {
        try chargeWork(local_work, uncancelled, work, execution, 1);
        var dimension: u32 = 0;
        var val_bits: u32 = 0;
        if (row_src.sliceOrNull()) |row| {
            dimension = formats.getU32(row, 4 + row_index * 8);
            val_bits = formats.getU32(row, 8 + row_index * 8);
        } else {
            if (row_index < chunk_base or row_index >= chunk_base + chunk_len) {
                chunk_base = row_index;
                chunk_len = @min(@as(usize, 256), count - row_index);
                try row_src.readExact(4 + @as(u64, chunk_base) * 8, chunk[0 .. chunk_len * 8]);
            }
            const rel = (row_index - chunk_base) * 8;
            dimension = formats.getU32(&chunk, rel);
            val_bits = formats.getU32(&chunk, rel + 4);
        }
        if (query.indices[query_index] < dimension) {
            query_index += 1;
        } else if (query.indices[query_index] > dimension) {
            row_index += 1;
        } else {
            const value: f32 = @bitCast(val_bits);
            sum += @as(f64, query.values[query_index]) * value;
            query_index += 1;
            row_index += 1;
        }
    }
    const score: f32 = @floatCast(sum);
    if (!std.math.isFinite(score)) return error.InvalidVector;
    return score;
}

/// Internal synchronous consumer for query.execute.vector.collectExtra.
/// SegmentReader open binds field/presence/deletion/delta IDs to one document
/// domain. IndexReader keeps that snapshot alive through search; collectExtra
/// retains its completed filter selection until this call returns. All those
/// borrows must remain immutable, including across collector allocations.
pub fn collectSnapshot(a: A, field: extra.Reader.Field, query: contract.Sparse, eligible: contract.Eligibility, segment_ord: u32, execution: *contract.Execution, stats: *contract.Stats, collector: *search.TopKCollector) !void {
    return collectCore(false, a, field, query, eligible, {}, segment_ord, execution, stats, collector);
}

/// Consumes the caller's single initialized accumulator synchronously. The
/// caller retains its snapshot, filter allocation and accumulator until return.
pub fn consumeSnapshot(accumulated: *Accumulator, field: extra.Reader.Field, query: contract.Sparse, eligible: contract.Eligibility, predicate: ?payload_index_mod.DocumentRange, segment_ord: u32, execution: *contract.Execution, stats: *contract.Stats, collector: *search.TopKCollector) !void {
    if (predicate) |range| return consumeCore(true, accumulated, field, query, eligible, range, segment_ord, execution, stats, collector);
    return consumeCore(false, accumulated, field, query, eligible, {}, segment_ord, execution, stats, collector);
}

/// Composite sparse expressions share one posting-union pass, then preserve
/// their original f32 formula while rescoring each distinct overlapping row.
/// Non-overlapping rows all have zero similarity for every reference; inspect
/// only the lowest addresses that can enter top-K under the same tie contract.
pub fn collectScoringQuerySnapshot(a: A, field: extra.Reader.Field, support: contract.Sparse, eligible: contract.Eligibility, segment_ord: u32, execution: *contract.Execution, stats: *contract.Stats, collector: *search.TopKCollector, scorer: anytype) !void {
    if (collector.cap == 0) return;
    var accumulated = try Accumulator.init(a, field, support, execution);
    defer accumulated.deinit();
    return collectScoringQueryWithAccumulator(&accumulated, field, support, eligible, segment_ord, execution, stats, collector, scorer);
}

fn collectScoringQueryWithAccumulator(accumulated: anytype, field: extra.Reader.Field, support: contract.Sparse, eligible: contract.Eligibility, segment_ord: u32, execution: *contract.Execution, stats: *contract.Stats, collector: *search.TopKCollector, scorer: anytype) !void {
    if (collector.cap == 0) return;
    while (try accumulated.next(.query_overlaps, execution)) |window| {
        for (0..windowWordCount(window)) |word_index| {
            const bits = std.mem.readInt(u128, window.score_marks[word_index * 16 ..][0..16], .little);
            if (bits == 0) continue;
            const first = window.start + @as(u32, @intCast(word_index * 128));
            var pending = try eligible.mask(first, bits);
            while (pending != 0) {
                const shift: u7 = @intCast(@ctz(pending));
                pending &= pending - 1;
                const doc = first + @as(u32, shift);
                const before = execution.evaluations;
                const score_value = try scorer.scoreDocument(doc);
                stats.distance_evaluations += execution.evaluations - before;
                try collector.push(.{ .segment_ord = segment_ord, .doc_id = doc, .score = score_value });
            }
        }
    }
    stats.sparse_postings += accumulated.postings;

    try accumulated.reset(field, support, execution);
    var window = try accumulated.next(.overlaps_only, execution);
    var zeros: usize = 0;
    var iterator = eligible.iterator();
    while (try iterator.next(execution)) |doc| {
        while (window) |current| {
            if (doc < current.end) break;
            window = try accumulated.next(.overlaps_only, execution);
        }
        if (window) |current| if (current.contains(doc)) continue;
        const before = execution.evaluations;
        const score_value = try scorer.scoreDocument(doc);
        stats.distance_evaluations += execution.evaluations - before;
        try collector.push(.{ .segment_ord = segment_ord, .doc_id = doc, .score = score_value });
        zeros += 1;
        const can_prune_by_heap = if (collector.key_order) |keys| keys.complete_for_snapshot else true;
        const prune_floor = if (can_prune_by_heap) collector.minScore() else (collector.min_score orelse -std.math.inf(f32));
        if ((collector.key_order == null and zeros == collector.cap) or prune_floor > score_value) break;
    }
}

fn collectCore(comptime has_predicate: bool, a: A, field: extra.Reader.Field, query: contract.Sparse, eligible: contract.Eligibility, predicate: if (has_predicate) payload_index_mod.DocumentRange else void, segment_ord: u32, execution: *contract.Execution, stats: *contract.Stats, collector: *search.TopKCollector) !void {
    if (collector.cap == 0) return;
    var accumulated = try Accumulator.init(a, field, query, execution);
    defer accumulated.deinit();
    return consumeCore(has_predicate, &accumulated, field, query, eligible, predicate, segment_ord, execution, stats, collector);
}

fn consumeCore(
    comptime has_predicate: bool,
    accumulated: anytype,
    field: extra.Reader.Field,
    query: contract.Sparse,
    eligible: contract.Eligibility,
    predicate: if (has_predicate) payload_index_mod.DocumentRange else void,
    segment_ord: u32,
    execution: *contract.Execution,
    stats: *contract.Stats,
    collector: *search.TopKCollector,
) !void {
    if (collector.cap == 0) return;
    try consumeScoredMarks(has_predicate, accumulated, &eligible, predicate, segment_ord, execution, stats, collector);
    // Publish only after the entire scoring pass succeeds. The second pass
    // reads ids for zero membership and charges work, not scoring postings.
    stats.sparse_postings += accumulated.postings;
    const can_prune_by_heap = if (collector.key_order) |keys| keys.complete_for_snapshot else true;
    const zero_prune_floor = if (can_prune_by_heap) collector.minScore() else (collector.min_score orelse -std.math.inf(f32));
    if (collector.cap == 0 or zero_prune_floor > 0) return;
    try completeZeroScores(has_predicate, accumulated, field, query, &eligible, predicate, segment_ord, execution, stats, collector);
}

inline fn consumeScoredMarks(
    comptime has_predicate: bool,
    accumulated: anytype,
    eligible: *const contract.Eligibility,
    predicate: if (has_predicate) payload_index_mod.DocumentRange else void,
    segment_ord: u32,
    execution: *contract.Execution,
    stats: *contract.Stats,
    collector: *search.TopKCollector,
) !void {
    const can_prune_by_heap = if (collector.key_order) |keys| keys.complete_for_snapshot else true;
    while (try accumulated.nextWithThreshold(.scores_and_marks, execution, if (collector.cap != 0 and ((can_prune_by_heap and collector.isFull()) or collector.min_score != null)) (if (can_prune_by_heap) collector.minScore() else collector.min_score) else null)) |window| {
        for (0..windowWordCount(window)) |word_index| {
            const bits = packScoreMarks(window.score_marks[word_index * 128 ..][0..128]);
            // A final Window may start near maxInt(u32). Do not form the
            // second word's address when that word has no documents.
            if (bits == 0) continue;
            const first = window.start + @as(u32, @intCast(word_index * 128));
            const pending = try eligible.mask(first, bits);
            if (collector.borrowFull()) |heap| {
                try collectFullOverlapWord(has_predicate, window, word_index, first, pending, predicate, heap, segment_ord, execution, stats, collector);
                continue;
            }
            try consumeWord(has_predicate, false, false, false, false, window, word_index, first, pending, predicate, {}, {}, segment_ord, execution, stats, collector);
        }
    }
}

inline fn packScoreMarks(marks: *const [128]u8) u128 {
    // Each byte is exactly 0 or 1. Multiplication moves the low bit of eight
    // adjacent bytes into one byte without branches or per-document shifts.
    const gather: u64 = 0x0102040810204080;
    var bits: u128 = 0;
    inline for (0..16) |chunk| {
        const bytes = std.mem.readInt(u64, marks[chunk * 8 ..][0..8], .little);
        const packed_bits: u8 = @truncate((bytes *% gather) >> 56);
        bits |= @as(u128, packed_bits) << @intCast(chunk * 8);
    }
    return bits;
}

inline fn completeZeroScores(
    comptime has_predicate: bool,
    accumulated: anytype,
    field: extra.Reader.Field,
    query: contract.Sparse,
    eligible: *const contract.Eligibility,
    predicate: if (has_predicate) payload_index_mod.DocumentRange else void,
    segment_ord: u32,
    execution: *contract.Execution,
    stats: *contract.Stats,
    collector: *search.TopKCollector,
) !void {
    // Non-overlapping present vectors score zero. Discover them only after all
    // overlap scores: unnecessary zeros must not consume the distance budget.
    // Reuse the cursor/window allocation and stop after K lowest-address zeros.
    try accumulated.reset(field, query, execution);
    var window = try accumulated.next(.overlaps_only, execution);
    var zeros: usize = 0;
    var zero_iterator = eligible.iterator();
    while (try zero_iterator.next(execution)) |doc| {
        if (has_predicate) {
            try execution.check();
            stats.predicate_docs_tested += 1;
            if (!try predicate.matches(doc)) continue;
        }
        while (window) |current| {
            if (doc < current.end) break;
            window = try accumulated.next(.overlaps_only, execution);
        }
        if (window) |current| if (current.contains(doc)) continue;
        try execution.evaluate();
        stats.distance_evaluations += 1;
        try collector.push(.{ .segment_ord = segment_ord, .doc_id = doc, .score = 0 });
        zeros += 1;
        const can_prune_by_heap = if (collector.key_order) |keys| keys.complete_for_snapshot else true;
        const prune_floor = if (can_prune_by_heap) collector.minScore() else (collector.min_score orelse -std.math.inf(f32));
        if ((collector.key_order == null and zeros == collector.cap) or prune_floor > 0) break;
    }
}

// Consume an already borrowed full heap, ending work before the next producer.
// Nonfull pushes may allocate and change Scope; they stay in consumeWord's
// per-document Scope-reacquisition path instead of borrowing work here.
inline fn collectFullOverlapWord(
    comptime has_predicate: bool,
    window: anytype,
    word_index: usize,
    first: u32,
    bits: u128,
    predicate: if (has_predicate) payload_index_mod.DocumentRange else void,
    heap: search.TopKCollector.FullHeap,
    segment_ord: u32,
    execution: *contract.Execution,
    stats: *contract.Stats,
    collector: *search.TopKCollector,
) !void {
    if (execution_mod.borrowLocalWork(execution_mod.borrowCurrent())) |borrowed| {
        var work = borrowed;
        defer work.finish();
        if (work.cancelled == null and execution.options.cancelled == null) {
            const count = @popCount(bits);
            const prechecked = !has_predicate and heap.key_order == null and count <= work.limit -| work.used and count <= execution.options.max_distance_evaluations -| execution.evaluations;
            if (prechecked) {
                try consumeWord(has_predicate, true, true, true, true, window, word_index, first, bits, predicate, &work, heap, segment_ord, execution, stats, collector);
            } else try consumeWord(has_predicate, true, true, true, false, window, word_index, first, bits, predicate, &work, heap, segment_ord, execution, stats, collector);
        } else {
            try consumeWord(has_predicate, true, true, false, false, window, word_index, first, bits, predicate, &work, heap, segment_ord, execution, stats, collector);
        }
    } else try consumeWord(has_predicate, false, true, false, false, window, word_index, first, bits, predicate, {}, heap, segment_ord, execution, stats, collector);
}

fn consumeWord(
    comptime has_predicate: bool,
    comptime local_work: bool,
    comptime full_heap: bool,
    comptime uncancelled: bool,
    comptime prechecked: bool,
    window: anytype,
    word_index: usize,
    first: u32,
    bits: u128,
    predicate: if (has_predicate) payload_index_mod.DocumentRange else void,
    work: if (local_work) *execution_mod.LocalWork else void,
    heap: if (full_heap) search.TopKCollector.FullHeap else void,
    segment_ord: u32,
    execution: *contract.Execution,
    stats: *contract.Stats,
    collector: *search.TopKCollector,
) !void {
    comptime std.debug.assert(!uncancelled or local_work);
    comptime std.debug.assert(!prechecked or (local_work and uncancelled and !has_predicate));
    var scope = execution_mod.borrowCurrent();
    var pending = bits;
    while (pending != 0) {
        const bit_index: u7 = @intCast(@ctz(pending));
        pending &= pending - 1;
        const offset = word_index * 128 + bit_index;
        const doc = first + @as(u32, bit_index);
        if (has_predicate) {
            if (local_work) try execution.checkLocalWork(work) else try execution.checkInScope(scope);
            stats.predicate_docs_tested += 1;
            if (!try predicate.matches(doc)) continue;
        }
        if (prechecked) {
            work.used += 1;
            execution.evaluations += 1;
        } else if (uncancelled) {
            try execution.evaluateUncancelledLocalWork(work);
        } else if (local_work) {
            try execution.evaluateLocalWork(work);
        } else try execution.evaluateInScope(scope);
        stats.distance_evaluations += 1;
        const may_allocate = if (full_heap) false else collector.key_order != null or !collector.isFull();
        const hit: search.Hit = .{ .segment_ord = segment_ord, .doc_id = doc, .score = @floatCast(window.scores[offset]) };
        if (full_heap) try heap.pushWithWork(hit, if (local_work) work else null) else try collector.push(hit);
        if (may_allocate) scope = execution_mod.borrowCurrent();
    }
}

test "sparse overlap consumption reborrows after top k allocator scope changes" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = lib_mod.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..129) |doc| try writer.addEncodedDocument(.{ .sparse_vectors = &.{.{ .field_id = 0, .indices = &.{1}, .values = &.{@floatFromInt(doc + 1)} }} });
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const field = reader.segments[0].vector_extra.?.field(0).?;
    const SwitchingAllocator = struct {
        backing: A,
        children: [4]execution_mod.Scope = @splat(.{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true }),
        entered: usize = 0,
        fn allocator(self: *@This()) A {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = A.noResize, .remap = A.noRemap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const bytes = self.backing.rawAlloc(len, alignment, ra) orelse return null;
            self.children[self.entered].enter();
            self.entered += 1;
            return bytes;
        }
        fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(bytes, alignment, ra);
        }
        fn leave(self: *@This()) void {
            while (self.entered != 0) {
                self.entered -= 1;
                self.children[self.entered].leave();
            }
        }
    };
    for (0..3) |mode| {
        var memory = std.heap.ArenaAllocator.init(a);
        defer memory.deinit();
        var cancelled = std.atomic.Value(bool).init(true);
        var parent = execution_mod.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true };
        parent.enter();
        defer parent.leave();
        var switching = SwitchingAllocator{ .backing = memory.allocator() };
        if (mode == 1) switching.children[0].cancelled = &cancelled;
        if (mode == 2) switching.children[0].max_work = 0;
        defer switching.leave();
        var collector = search.TopKCollector.init(switching.allocator(), 12);
        defer collector.deinit();
        var execution = contract.Execution{ .options = .{} };
        var stats = contract.Stats{};
        const result = collectSnapshot(a, field, .{ .indices = &.{1}, .values = &.{1} }, .{ .docs = 129 }, 0, &execution, &stats, &collector);
        if (mode == 0) {
            try result;
            try std.testing.expect(switching.entered > 0);
            try std.testing.expect(execution_mod.borrowCurrent() == &switching.children[switching.entered - 1]);
            try std.testing.expect(switching.children[switching.entered - 1].work.load(.monotonic) > 0);
            try std.testing.expectEqual(@as(u64, 129), stats.sparse_postings);
            try std.testing.expectEqual(@as(u64, 129), stats.distance_evaluations);
            try std.testing.expectEqual(@as(usize, window_docs + 261), parent.work.load(.monotonic));
            try std.testing.expectEqual(@as(f32, 118), collector.minScore());
        } else {
            try std.testing.expectError(if (mode == 1) error.SearchCancelled else error.QueryTooComplex, result);
            try std.testing.expectEqual(@as(usize, 1), switching.entered);
            try std.testing.expectEqual(@as(u64, 1), stats.distance_evaluations);
            try std.testing.expectEqual(@as(usize, 0), switching.children[0].work.load(.monotonic));
            try std.testing.expectEqual(@as(usize, window_docs + 133), parent.work.load(.monotonic));
        }
    }
}

test "sparse snapshot words preserve unaligned membership tails and raw eligibility aliases" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = lib_mod.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    const docs = 517;
    for (0..docs) |doc| try writer.addEncodedDocument(.{ .sparse_vectors = &.{.{ .field_id = 0, .indices = if (doc < 5) &.{2} else &.{1}, .values = &.{1} }} });
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const field = reader.segments[0].vector_extra.?.field(0).?;
    var present: [contract.maskBytes(docs)]u8 = @splat(255);
    var deleted: [contract.maskBytes(docs)]u8 = @splat(0);
    var dense: [contract.maskBytes(docs)]u8 = @splat(0);
    const selected = [_]u32{ 5, 132, 133, 260, 261, 388, 389, 516 };
    for (selected) |doc| contract.setBit(&dense, doc);
    present[133 / 8] &= ~(@as(u8, 1) << (133 % 8));
    contract.setBit(&deleted, 260);
    const excluded = [_]u8{ 133, 1, 0, 0 }; // doc389
    var parent_deleted: [contract.maskBytes(docs)]u8 = @splat(0);
    contract.setBit(&parent_deleted, 128); // local388 maps to doc128
    const parent = contract.Eligibility{ .docs = docs, .deleted = &parent_deleted };
    var map: [docs * 4]u8 = undefined;
    for (0..docs) |doc| std.mem.writeInt(u32, map[doc * 4 ..][0..4], @intCast(docs - 1 - doc), .little);
    for (0..2) |filter_kind| {
        const eligible = contract.Eligibility{
            .docs = docs,
            .present = &present,
            .deleted = &deleted,
            .excluded = &excluded,
            .mapped = .{ .parent = &parent, .docs = &map },
            .filter = if (filter_kind == 0) .{ .dense = &dense } else .{ .sparse = &selected },
        };
        try eligible.validate();
        var execution = contract.Execution{ .options = .{ .max_distance_evaluations = 4 } };
        var stats = contract.Stats{};
        var collector = search.TopKCollector.init(a, 4);
        defer collector.deinit();
        try collectSnapshot(a, field, .{ .indices = &.{1}, .values = &.{1} }, eligible, 0, &execution, &stats, &collector);
        const hits = try collector.results();
        defer a.free(hits);
        try std.testing.expectEqual(@as(usize, 4), hits.len);
        for (hits, [_]u32{ 5, 132, 261, 516 }) |hit, doc| {
            try std.testing.expectEqual(doc, hit.doc_id);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }
        try std.testing.expectEqual(@as(u64, 4), stats.distance_evaluations);
        try std.testing.expectEqual(@as(u64, 512), stats.sparse_postings);
    }

    // Verify zero-capacity collector safely short-circuits without OOB minScore panic (`ZS-389`).
    {
        var zero_col = search.TopKCollector.init(a, 0);
        defer zero_col.deinit();
        var execution = contract.Execution{ .options = .{} };
        var stats = contract.Stats{};
        try std.testing.expectEqual(std.math.inf(f32), zero_col.minScore());
        try collectSnapshot(a, field, .{ .indices = &.{1}, .values = &.{1} }, .{ .docs = 133 }, 0, &execution, &stats, &zero_col);
        try std.testing.expectEqual(@as(u64, 0), stats.distance_evaluations);
    }
}

test "sparse last address avoids constructing an empty word past u32" {
    const a = std.testing.allocator;
    // Isolate the posting/address boundary without a four-billion-row index.
    // Layout: [terms:u32][dim:u32][off:u64][count:u32][max_pos:f32][doc:u32][val:f32] = 32 bytes.
    var postings: [32]u8 = @splat(0);
    std.mem.writeInt(u32, postings[0..4], 1, .little);
    std.mem.writeInt(u32, postings[4..8], 1, .little);
    std.mem.writeInt(u32, postings[16..20], 1, .little);
    std.mem.writeInt(u32, postings[20..24], @bitCast(@as(f32, 1)), .little);
    std.mem.writeInt(u32, postings[24..28], std.math.maxInt(u32) - 1, .little);
    std.mem.writeInt(u32, postings[28..32], @bitCast(@as(f32, 1)), .little);
    const field = extra.Reader.Field{ .id = 0, .kind = .sparse, .dimensions = 0, .metric = .dot, .quantization = .none, .datatype = .float32, .docs = std.math.maxInt(u32), .offsets = .fromSlice(&.{}), .data = .fromSlice(&.{}), .extra = .fromSlice(&postings) };
    var execution = contract.Execution{ .options = .{ .max_distance_evaluations = 1 } };
    var stats = contract.Stats{};
    var collector = search.TopKCollector.init(a, 1);
    defer collector.deinit();
    try collectSnapshot(a, field, .{ .indices = &.{1}, .values = &.{1} }, .{ .docs = field.docs }, 0, &execution, &stats, &collector);
    const hits = try collector.results();
    defer a.free(hits);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32) - 1), hits[0].doc_id);
    try std.testing.expectEqual(@as(u64, 1), stats.distance_evaluations);
}

test "sparse exact window bounds large overlap workspace and preserves independent top k" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const docs = 8192;
    for (0..docs) |doc| {
        const value: f32 = @floatFromInt(@as(i32, @intCast(doc % 19)) - 9);
        const edge = doc == 0 or doc == docs - 1;
        try writer.addEncodedDocument(.{ .sparse_vectors = &.{.{
            .field_id = 0,
            .indices = if (edge) &.{ 3, 7, 11 } else &.{ 3, 7 },
            .values = if (edge) &.{ value, 1, if (doc == 0) -1 else 1 } else &.{ value, 1 },
        }} });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const query: contract.Input = .{ .sparse = .{ .indices = &.{ 3, 7 }, .values = &.{ 2, -1 } } };
    const result = try reader.vectorSearch(arena.allocator(), 0, query, 10, null, .{ .mode = .exact, .max_workspace_bytes = 16 * 1024, .max_distance_evaluations = docs });
    try std.testing.expectEqual(@as(usize, 10), result.hits.len);
    for (result.hits, 0..) |hit, i| {
        try std.testing.expectEqual(@as(f32, 17), hit.score);
        try std.testing.expectEqual(@as(u32, @intCast(18 + 19 * i)), hit.doc_id);
    }
    try std.testing.expectEqual(@as(u64, docs * 2), result.stats.sparse_postings);
    // Two distant postings skip the intervening windows; the first negative
    // cannot trigger premature zero scoring before the final positive arrives.
    const distant = try reader.vectorSearch(arena.allocator(), 0, .{ .sparse = .{ .indices = &.{11}, .values = &.{1} } }, 1, null, .{ .max_distance_evaluations = 2, .max_work = 1024 });
    try std.testing.expectEqual(@as(usize, 1), distant.hits.len);
    try std.testing.expectEqual(@as(u32, docs - 1), distant.hits[0].doc_id);
    try std.testing.expectEqual(@as(f32, 1), distant.hits[0].score);
    try std.testing.expectEqual(@as(u64, 2), distant.stats.distance_evaluations);
    try std.testing.expectError(error.QueryTooComplex, reader.vectorSearch(arena.allocator(), 0, query, 1, null, .{ .max_workspace_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.vectorSearch(arena.allocator(), 0, query, 1, null, .{ .max_work = 1000 }));
}

test "sparse window keeps signed cancellation zero missing filter deletion and address ties" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "gate", .type = .u64, .fast = true });
    _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const inputs = [_]?contract.Sparse{
        .{ .indices = &.{ 1, 2 }, .values = &.{ -2, 0 } },
        .{ .indices = &.{ 1, 2 }, .values = &.{ 3, 3 } },
        .{ .indices = &.{9}, .values = &.{-4} },
        .{ .indices = &.{}, .values = &.{} },
        null,
        .{ .indices = &.{ 1, 2 }, .values = &.{ 1, -1 } },
        .{ .indices = &.{1}, .values = &.{-1} },
        .{ .indices = &.{1}, .values = &.{8} },
        .{ .indices = &.{1}, .values = &.{9} },
    };
    for (inputs, 0..) |input, doc| try writer.addEncodedDocument(.{
        .fields = &.{ .{ .field_id = 0, .value = if (doc == 8) "delete" else "keep" }, .{ .field_id = 1, .value = if (doc == 7) "0" else "1" } },
        .sparse_vectors = if (input) |row| &.{.{ .field_id = 2, .indices = row.indices, .values = row.values }} else &.{},
    });
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    _ = try writer.deleteQuery(.{ .root = .{ .term = .{ .field = 0, .term = "delete" } } });
    try writer.commit();
    var latest = try writer.reader();
    defer latest.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const filter: search.Query = .{ .root = .{ .range = .{ .field = 1, .min = 1, .max = 1 } } };
    const query: contract.Input = .{ .sparse = .{ .indices = &.{ 1, 2 }, .values = &.{ 1, -1 } } };
    const result = try latest.vectorSearch(arena.allocator(), 2, query, 10, filter, .{ .max_workspace_bytes = 16 * 1024 });
    try std.testing.expectEqual(@as(usize, 6), result.hits.len);
    for (result.hits, [_]u32{ 5, 1, 2, 3, 6, 0 }, [_]f32{ 2, 0, 0, 0, -1, -2 }) |hit, doc, score| {
        try std.testing.expectEqual(doc, hit.doc_id);
        try std.testing.expectEqual(score, hit.score);
    }
    const negative = try latest.vectorSearch(arena.allocator(), 2, .{ .sparse = .{ .indices = &.{1}, .values = &.{-1} } }, 10, filter, .{});
    try std.testing.expectEqual(@as(usize, 6), negative.hits.len);
    for (negative.hits, [_]u32{ 0, 6, 2, 3, 5, 1 }, [_]f32{ 2, 1, 0, 0, -1, -3 }) |hit, doc, score| {
        try std.testing.expectEqual(doc, hit.doc_id);
        try std.testing.expectEqual(score, hit.score);
    }
    const empty = try latest.vectorSearch(arena.allocator(), 2, .{ .sparse = .{ .indices = &.{}, .values = &.{} } }, 3, filter, .{});
    try std.testing.expectEqual(@as(usize, 3), empty.hits.len);
    for (empty.hits, 0..) |hit, doc| {
        try std.testing.expectEqual(@as(u32, @intCast(doc)), hit.doc_id);
        try std.testing.expectEqual(@as(f32, 0), hit.score);
    }
    const zero_weight = try latest.vectorSearch(arena.allocator(), 2, .{ .sparse = .{ .indices = &.{9}, .values = &.{0} } }, 3, filter, .{});
    try std.testing.expectEqualSlices(search.Hit, empty.hits, zero_weight.hits);
    const original = try pinned.vectorSearch(arena.allocator(), 2, query, 1, filter, .{});
    try std.testing.expectEqual(@as(u32, 8), original.hits[0].doc_id);
    try std.testing.expectEqual(@as(f32, 9), original.hits[0].score);
}

test "numeric sparse predicate preserves independent signed zero ranks and snapshot fallbacks" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = lib_mod.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "indexed", .type = .u64, .multi_valued = true, .filter_index = true });
    _ = try schema.addField(.{ .name = "scanned", .type = .u64, .multi_valued = true });
    _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot });
    const rows = [_]contract.Sparse{
        .{ .indices = &.{}, .values = &.{} },
        .{ .indices = &.{1}, .values = &.{-2} },
        .{ .indices = &.{ 1, 2 }, .values = &.{ 3, 3 } },
        .{ .indices = &.{9}, .values = &.{-4} },
        .{ .indices = &.{ 1, 2 }, .values = &.{ 1, -1 } },
        .{ .indices = &.{1}, .values = &.{-1} },
        .{ .indices = &.{1}, .values = &.{0} },
    };
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..257) |id| {
        var id_buffer: [20]u8 = undefined;
        var value_buffer: [20]u8 = undefined;
        const name = try std.fmt.bufPrint(&id_buffer, "{d}", .{id});
        const value = try std.fmt.bufPrint(&value_buffer, "{d}", .{id % 17});
        const row = rows[id % rows.len];
        try writer.addEncodedDocument(.{
            .fields = &.{ .{ .field_id = 0, .value = name }, .{ .field_id = 1, .value = value }, .{ .field_id = 2, .value = value } },
            .sparse_vectors = &.{.{ .field_id = 3, .indices = row.indices, .values = row.values }},
        });
    }
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    const Check = struct {
        fn less(_: void, left: search.Hit, right: search.Hit) bool {
            return if (left.score == right.score) left.doc_id < right.doc_id else left.score > right.score;
        }
        fn run(allocator: A, reader: *lib_mod.IndexReader, input_rows: []const contract.Sparse, stage: u8) !void {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const queries = [_]contract.Sparse{
                .{ .indices = &.{ 1, 2 }, .values = &.{ 1, -1 } },
                .{ .indices = &.{1}, .values = &.{-1} },
                .{ .indices = &.{}, .values = &.{} },
                .{ .indices = &.{9}, .values = &.{0} },
            };
            for (queries, 0..) |query, query_index| for ([_]usize{ 1, 7, 300 }) |k| for ([_][2]u64{ .{ 3, 8 }, .{ 0, 16 }, .{ 18, 19 } }) |bounds| {
                var expected: [257]search.Hit = undefined;
                var count: usize = 0;
                var matching: u64 = 0;
                for (0..257) |id| {
                    if (stage >= 3 and id == 20) continue;
                    const rank = if (stage >= 1 and id == 13) 3 else id % 17;
                    if (rank < bounds[0] or rank > bounds[1]) continue;
                    matching += 1;
                    if (stage >= 2 and id == 21) continue;
                    const row = input_rows[id % input_rows.len];
                    var score: f64 = 0;
                    for (query.indices, query.values) |dimension, weight| for (row.indices, row.values) |stored, value| {
                        if (dimension == stored) score += @as(f64, weight) * value;
                    };
                    expected[count] = .{ .segment_ord = 0, .doc_id = @intCast(id), .score = @floatCast(score) };
                    count += 1;
                }
                std.mem.sort(search.Hit, expected[0..count], {}, less);
                for ([_]u16{ 1, 2 }) |field_id| {
                    const filter: search.Query = .{ .root = .{ .range = .{ .field = field_id, .min = bounds[0], .max = bounds[1] } } };
                    const result = try reader.vectorSearch(arena.allocator(), 3, .{ .sparse = query }, k, filter, .{});
                    try std.testing.expectEqualSlices(search.Hit, expected[0..@min(k, count)], result.hits);
                    try std.testing.expectEqual(@as(u64, @intCast(count)), result.stats.eligible_docs);
                    try std.testing.expectEqual(matching, result.stats.eligibility_docs_tested);
                    const scalar = field_id == 1 and stage == 0;
                    const lazy = scalar and bounds[0] == 3 and query_index >= 2;
                    try std.testing.expectEqual(@as(u32, @intFromBool(lazy)), result.stats.predicate_filter_segments);
                    try std.testing.expectEqual(@as(u32, @intFromBool(scalar and bounds[0] == 0)), result.stats.identity_filter_segments);
                    if (scalar and bounds[0] == 3 and query_index < 2) try std.testing.expectEqual(@as(u32, 1), result.stats.dense_filter_segments + result.stats.sparse_filter_segments);
                    if (lazy) {
                        try std.testing.expect(result.stats.predicate_docs_tested >= result.stats.distance_evaluations);
                        try std.testing.expect(result.stats.predicate_docs_tested <= 514);
                    } else try std.testing.expectEqual(@as(u64, 0), result.stats.predicate_docs_tested);
                }
            };
        }
    };
    try Check.run(a, &pinned, &rows, 0);
    try allocation_test_mod.checkAllFailures(a, Check.run, .{ &pinned, &rows, @as(u8, 0) });
    const select = struct {
        fn id(value: []const u8) search.Query {
            return .{ .root = .{ .term = .{ .field = 0, .term = value } } };
        }
    }.id;
    _ = try writer.deleteQuery(select("20"));
    var deleted = try writer.reader();
    defer deleted.deinit();
    try Check.run(a, &pinned, &rows, 0);
    const filter: search.Query = .{ .root = .{ .range = .{ .field = 1, .min = 3, .max = 8 } } };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var cancelled = std.atomic.Value(bool).init(true);
    const input: contract.Input = .{ .sparse = .{ .indices = &.{1}, .values = &.{1} } };
    try std.testing.expectError(error.SearchCancelled, pinned.vectorSearch(arena.allocator(), 3, input, 7, filter, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.QueryTooComplex, pinned.vectorSearch(arena.allocator(), 3, input, 7, filter, .{ .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, pinned.vectorSearch(arena.allocator(), 3, input, 7, filter, .{ .max_distance_evaluations = 0 }));
}

test "sparse block-max WAND skips non-competitive windows while preserving exact top k" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = lib_mod.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot });
    _ = try schema.addField(.{ .name = "k", .type = .string, .indexed = false, .fast = true });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    const docs = 12288;
    var kbuf: [16]u8 = undefined;
    for (0..docs) |doc| {
        const strong = doc < 10 or doc == 11000;
        const v1: f32 = if (strong) 50.0 + @as(f32, @floatFromInt(doc % 7)) else 0.5;
        const v2: f32 = if (strong) 40.0 else 0.25;
        const k = std.fmt.bufPrint(&kbuf, "d{d:0>5}", .{doc}) catch unreachable;
        try writer.addEncodedDocument(.{
            .fields = &.{.{ .field_id = 1, .value = k }},
            .sparse_vectors = &.{.{
                .field_id = 0,
                .indices = &.{ 1, 2 },
                .values = &.{ v1, v2 },
            }},
        });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const query: contract.Input = .{ .sparse = .{ .indices = &.{ 1, 2 }, .values = &.{ 1.0, 1.0 } } };
    const result = try reader.vectorSearch(arena.allocator(), 0, query, 5, null, .{});
    try std.testing.expectEqual(@as(usize, 5), result.hits.len);
    // Must find doc 11000 (50 + 11000%7 + 40 = 93.0) and early strong hits without scanning middle windows.
    try std.testing.expect(result.stats.sparse_postings < docs / 2);
    var found_late = false;
    for (result.hits) |hit| {
        try std.testing.expect(hit.score >= 90.0);
        if (hit.doc_id == 11000) found_late = true;
    }
    try std.testing.expect(found_late);

    // Also verify block-max WAND activates on `vectorWindow` (`key_order != null`,
    // used by all product distributed vector queries) AND on `min_score` before heap fills!
    const tie = try lib_mod.typed_query.PreparedTieOrder.prepareNativeKeys(a, &reader, 1, "sp");
    defer tie.release();
    const vec_q = try lib_mod.typed_query.PreparedVectorQuery.prepare(a, &reader, .{ .local = .{ .field = 0, .query = .{ .nearest = query } } }, .{});
    defer vec_q.release();
    const win_res = try lib_mod.typed_query.vectorWindow(&reader, vec_q, null, tie, 5, .{}, a, arena.allocator());
    defer a.free(win_res.hits);
    try std.testing.expectEqual(@as(usize, 5), win_res.hits.len);
    try std.testing.expect(win_res.stats.sparse_postings < docs / 2);

    const floor_res = try reader.vectorSearch(arena.allocator(), 0, query, 100, null, .{ .min_score = 92.0 });
    try std.testing.expect(floor_res.hits.len > 0 and floor_res.hits.len < 15);
    try std.testing.expect(floor_res.stats.sparse_postings < docs / 2);
}

test "ZS-362 WAND skip loop enforces work.limit strictly under batch_work" {
    const a = std.testing.allocator;
    // Build a sparse field with 320 postings spread across 100_000 docs (1 posting every 300 docs)
    // so each 256-doc window skips via WAND. canBatchWindowWork requires ~256 + 4 + 640 = 900 work,
    // so max_work = 1000 enters batch_work=true, then 320 WAND skips MUST fail with QueryTooComplex
    // without ever letting scope.work exceed max_work.
    const docs: u32 = 96_000;
    const rows = try a.alloc(?contract.Input, docs);
    defer a.free(rows);
    @memset(rows, null);
    const idxs = [_]u32{ 1, 2 };
    const vals = [_]f32{ 0.5, 0.25 };
    var d: u32 = 0;
    while (d < docs) : (d += 300) {
        rows[d] = .{ .sparse = .{ .indices = &idxs, .values = &vals } };
    }
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try extra.write(&image, a, docs, &.{.{
        .field = 0,
        .kind = .sparse,
        .dimensions = 0,
        .metric = .dot,
        .rows = .{ .inputs = rows },
    }});
    const reader = try extra.Reader.init(image.items);
    const field = reader.field(0).?;
    const query: contract.Sparse = .{ .indices = &.{ 1, 2 }, .values = &.{ 1.0, 1.0 } };

    var tight_scope = execution_mod.Scope{ .cancelled = null, .max_work = 1000, .local_only = true };
    tight_scope.enter();
    defer tight_scope.leave();
    var exec = contract.Execution{ .options = .{ .min_score = 50.0 } };
    var acc = try Accumulator.init(a, field, query, &exec);
    defer acc.deinit();
    try std.testing.expectEqual(@as(usize, extra.sparse_block_len), acc.window.scores.len);
    try std.testing.expectError(error.QueryTooComplex, acc.nextWithThreshold(.scores_and_marks, &exec, 50.0));
    try std.testing.expect(tight_scope.work.load(.monotonic) <= tight_scope.max_work);

    // First-window non-skip boundary: loadCursors charges 2, so max_work = 902
    // enters batch_work=true (remaining 900 == required) and block_steps must
    // force fallback to checked scanWindow without exceeding max_work.
    {
        var edge_scope = execution_mod.Scope{ .cancelled = null, .max_work = 902, .local_only = true };
        edge_scope.enter();
        defer edge_scope.leave();
        var exec2 = contract.Execution{ .options = .{ .min_score = 0.1 } };
        var acc2 = try Accumulator.init(a, field, query, &exec2);
        defer acc2.deinit();
        _ = acc2.nextWithThreshold(.scores_and_marks, &exec2, 0.1) catch |err| {
            try std.testing.expectEqual(error.QueryTooComplex, err);
        };
        try std.testing.expect(edge_scope.work.load(.monotonic) <= edge_scope.max_work);
    }

    // Execution-only cancellation flag must be observed during bulk WAND work charges (amount > 1).
    {
        var cancelled = std.atomic.Value(bool).init(false);
        var exec3 = contract.Execution{ .options = .{ .cancelled = &cancelled, .min_score = 50.0 } };
        var acc3 = try Accumulator.init(a, field, query, &exec3);
        defer acc3.deinit();
        cancelled.store(true, .release);
        try std.testing.expectError(error.SearchCancelled, acc3.nextWithThreshold(.scores_and_marks, &exec3, 50.0));
    }
}
