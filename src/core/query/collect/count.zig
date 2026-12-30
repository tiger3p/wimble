//! Exact live-document counts over a prepared query and one borrowed segment.
//! Owns count planning/proofs/temporary bitmaps; caller owns snapshot and allocator lifetime.
const lowering_mod = @import("../prepare/lowering.zig");
const prepare_mod = @import("../prepare/context.zig");
const segment_reader_mod = @import("../../index/read/segment_reader.zig");
const search_mod = @import("../model.zig");
const query_stats = @import("../statistics.zig");
const execution_mod = @import("../../runtime/execution.zig");
const posting_codec = @import("../../storage/postings.zig");
const column_view_mod = @import("../../values/view.zig");
const DelBitmap = @import("../../storage/deletions.zig").DelBitmap;
const presence = @import("../../values/presence.zig");
const stream_mod = @import("../execute/stream.zig");
const term_dict_codec = @import("../../storage/terms.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

const Prepared = prepare_mod.Prepared;
const CompileError = prepare_mod.CompileError;
const SegmentReader = segment_reader_mod.SegmentReader;

const RangeScorer = lowering_mod.RangeScorer;

const term_scorer_max_bytes = lowering_mod.Context.term_scorer_max_bytes;
const membershipUnionPlan = lowering_mod.Context.membershipUnionPlan;

/// Preparation has already validated and rewritten the entire query. Count
/// can borrow the membership root without copying the AST or constructing
/// wrappers whose only contribution is a score.
fn countMembershipRoot(node: *const search_mod.Node) *const search_mod.Node {
    var root = node;
    while (true) root = switch (root.*) {
        .boost => |boost| boost.query,
        .constant_score => |child| child,
        .boolean => |b| if (b.musts.len == 1 and b.must_nots.len == 0 and (b.minimum_should_match orelse 0) == 0)
            &b.musts[0]
        else
            return root,
        else => return root,
    };
}

fn countLiveBits(bits: []const u8, deleted: ?[]const u8) execution_mod.Error!u64 {
    const execution = execution_mod;
    // Posting traversal and allocator callbacks have finished. This loop
    // cannot change scopes, so borrow TLS once while retaining every byte's
    // live cancellation check and exact work charge through all parents.
    var total: u64 = 0;
    if (execution.borrowCurrent()) |scope| {
        for (bits, 0..) |byte, index| {
            try execution.chargeScope(scope, 1);
            const live = if (deleted) |mask| byte & ~mask[index] else byte;
            total += @popCount(live);
        }
    } else {
        // With no execution scope there are no per-byte checkpoints to keep.
        // Count complete words; the tail stays bounded by the original slice.
        var index: usize = 0;
        while (bits.len - index >= @sizeOf(u64)) : (index += @sizeOf(u64)) {
            const word = std.mem.readInt(u64, bits[index..][0..8], .little);
            const live = if (deleted) |mask| word & ~std.mem.readInt(u64, mask[index..][0..8], .little) else word;
            total += @popCount(live);
        }
        for (bits[index..], index..) |byte, offset| {
            const live = if (deleted) |mask| byte & ~mask[offset] else byte;
            total += @popCount(live);
        }
    }
    return total;
}

fn countLiveSnapshot(bits: []const u8, deleted: ?*const DelBitmap) execution_mod.Error!u64 {
    const mask = deleted orelse return countLiveBits(bits, null);
    if (mask.projection == null) return countLiveBits(bits, mask.bits);
    const scope = execution_mod.borrowCurrent();
    var total: u64 = 0;
    var at: usize = 0;
    while (at < bits.len) {
        const width = @min(@as(usize, 8), bits.len - at);
        if (scope) |current| for (0..width) |_| try execution_mod.chargeScope(current, 1);
        const first: u32 = @intCast(at * 8);
        total += @popCount(presence.word(u64, bits, first) & ~mask.word(u64, first));
        at += width;
    }
    return total;
}

const CountSetOp = lowering_mod.CountSetOp;
const CountSetPlan = struct {
    leaves: usize = 0,
    slots: usize = 1,
    postings: u64 = 0,
    combinations: usize = 0,
    fills: usize = 0,
    candidates: u64 = 0,
    union_only: bool = false,
    decode_rows: usize = 0,
    ranges: usize = 0,
    proof_work: usize = 0,
    scorer_bytes: usize = 0,

    fn include(self: *CountSetPlan, child: CountSetPlan, reserve: usize) void {
        self.leaves += child.leaves;
        self.slots = @max(self.slots, child.slots + reserve);
        self.postings += child.postings;
        self.combinations += child.combinations;
        self.fills += child.fills;
        self.decode_rows = @max(self.decode_rows, child.decode_rows);
        self.ranges += child.ranges;
        self.proof_work += child.proof_work;
        self.scorer_bytes += child.scorer_bytes;
    }

    fn useBitmap(self: CountSetPlan, bytes: usize) bool {
        // Account every simultaneously live bitmap, not just the output.
        // Sparse leads retain cursor intersection even when memory fits:
        // a bitmap would otherwise read a dense sibling in its entirety.
        return self.leaves >= 2 and self.candidates >= posting_codec.postings_block_len and
            bytes * self.slots + self.ranges * @sizeOf(CountRangeProof) <= self.scorer_bytes and
            self.postings + self.proof_work + bytes * (self.combinations + self.fills + 1) <= self.candidates * self.leaves * 2;
    }
};

fn countSetGroupPlan(lowering: *const lowering_mod.Context, children: []const search_mod.Node, statistics: *const query_stats.Statistics, seg: *SegmentReader, comptime op: CountSetOp, candidate_floor: u64) CompileError!?CountSetPlan {
    const docs = seg.meta.num_docs;
    var result = CountSetPlan{ .candidates = if (op == .both) docs else 0, .union_only = op == .either };
    if (children.len == 0) result.fills = 1;
    for (children, 0..) |*child, i| {
        const next = (try countSetPlan(lowering, child, statistics, seg, 0)) orelse return null;
        const append_union = op == .either and i != 0 and next.union_only;
        result.include(next, if (i == 0 or append_union) 0 else 1);
        if (append_union) result.fills -= 1 else if (i != 0) result.combinations += 1;
        result.union_only = result.union_only and next.union_only;
        result.candidates = if (op == .both) @min(result.candidates, next.candidates) else @min(docs, result.candidates + next.candidates);
        // Only the top-level required group receives a floor. A sparse
        // required child already rules out this bitmap plan, so do not
        // inspect dense siblings/exclusions just to select cursor fallback.
        // Nested groups still need a complete slot plan for their caller.
        if (op == .both and candidate_floor != 0 and result.candidates < candidate_floor) return if (result.candidates == 0) result else null;
    }
    return result;
}

fn countSetPlan(lowering: *const lowering_mod.Context, node: *const search_mod.Node, statistics: *const query_stats.Statistics, seg: *SegmentReader, candidate_floor: u64) CompileError!?CountSetPlan {
    try execution_mod.charge(1);
    const docs = seg.meta.num_docs;
    const root = countMembershipRoot(node);
    return switch (root.*) {
        .constant_terms => |group| blk: {
            const ordinal = try lowering.segmentOrdinal(seg);
            var plan = CountSetPlan{ .fills = 1, .union_only = true };
            for (group.terms) |term| {
                const source = term.source(ordinal) orelse continue;
                if (source.doc_freq == 0 or source.doc_freq > docs) return error.CorruptFile;
                plan.leaves += 1;
                plan.postings += source.doc_freq;
                plan.candidates = @min(docs, plan.candidates + source.doc_freq);
                plan.decode_rows = @max(plan.decode_rows, @as(usize, @intCast(@min(posting_codec.postings_block_len, source.doc_freq))));
                plan.scorer_bytes += term_scorer_max_bytes;
            }
            break :blk plan;
        },
        .term => |term| if (term.field) |field| blk: {
            // Snapshot-wide DF is already local for a single-segment snapshot
            // when prepared with term statistics. Otherwise (multi-segment or
            // `.membership` preparation) consult this segment's physical header
            // so a term common elsewhere never turns a sparse lead dense and
            // `.membership` counts still use the bitmap fast-path.
            const df: u64 = if (lowering.segments.len == 1) single: {
                if (statistics.terms.getPtr(.{ .field = field, .term = term.term })) |info|
                    break :single @min(docs, info.doc_freq);
                if (try lowering.preparedTermInfo(seg, statistics, field, term.term)) |local_info| {
                    if (local_info.doc_freq == 0 or local_info.doc_freq > docs) return error.CorruptFile;
                    break :single local_info.doc_freq;
                }
                break :single 0;
            } else if (try lowering.preparedTermInfo(seg, statistics, field, term.term)) |local_info| local: {
                if (local_info.doc_freq == 0 or local_info.doc_freq > docs) return error.CorruptFile;
                break :local local_info.doc_freq;
            } else 0;
            break :blk .{ .leaves = 1, .postings = df, .candidates = df, .fills = 1, .union_only = true, .decode_rows = @intCast(@min(posting_codec.postings_block_len, df)), .scorer_bytes = term_scorer_max_bytes };
        } else null,
        .range => |range| blk: {
            var numeric = try seg.numericCursor(range.field);
            const proof_work = numeric.rangeCoverageThreshold(range.min, range.max);
            if (proof_work == 0) break :blk null;
            // Immutable scalar summaries cost one visit. Other supported
            // views retain the bounded legacy proof, only after the whole
            // Boolean selects bitmap execution. A sparse lead never pays a
            // whole-column proof because range came first.
            break :blk .{ .leaves = 1, .ranges = 1, .proof_work = proof_work, .candidates = docs, .fills = 1, .scorer_bytes = @sizeOf(RangeScorer) };
        },
        .match_all => .{ .candidates = docs, .fills = 1 },
        .match_none => .{ .fills = 1, .union_only = true },
        .disjunction_max => |disjunction| try countSetGroupPlan(lowering, disjunction.queries, statistics, seg, .either, 0),
        .boolean => |b| blk: {
            const minimum = b.minimum_should_match orelse (if (b.musts.len == 0) @as(u32, 1) else 0);
            if (minimum > 1) break :blk null;
            // A pure negative query has no positive universe in our API.
            if (b.musts.len == 0 and b.shoulds.len == 0) break :blk .{ .fills = 1, .union_only = true };
            var result = if (b.musts.len != 0)
                (try countSetGroupPlan(lowering, b.musts, statistics, seg, .both, candidate_floor)) orelse break :blk null
            else
                CountSetPlan{};
            if (candidate_floor != 0 and b.musts.len != 0 and result.candidates == 0) break :blk result;
            if (b.musts.len == 0 or minimum != 0) {
                const should = (try countSetGroupPlan(lowering, b.shoulds, statistics, seg, .either, 0)) orelse break :blk null;
                if (b.musts.len == 0) {
                    result = should;
                } else {
                    result.include(should, 1);
                    result.combinations += 1;
                    result.candidates = @min(result.candidates, should.candidates);
                }
            }
            if (candidate_floor != 0 and result.candidates < candidate_floor) break :blk if (result.candidates == 0) result else null;
            for (b.must_nots) |*excluded| {
                const next = (try countSetPlan(lowering, excluded, statistics, seg, 0)) orelse break :blk null;
                // A union can clear its posting bits directly. There is no
                // separately initialized exclusion set or bytewise join.
                result.include(next, if (next.union_only) 0 else 1);
                if (next.union_only) result.fills -= 1 else result.combinations += 1;
                result.union_only = false;
            }
            break :blk result;
        },
        else => null,
    };
}

const CountRangeProof = struct {
    node: *const search_mod.Node,
    coverage: column_view_mod.NumericCursor.RangeCoverage,
};
const CountRangeProofs = struct { items: []CountRangeProof, used: usize = 0 };

fn proveCountRanges(lowering: *const lowering_mod.Context, seg: *SegmentReader, node: *const search_mod.Node, proofs: *CountRangeProofs) CompileError!bool {
    const root = countMembershipRoot(node);
    if (countSetUnionOnly(root)) return true;
    switch (root.*) {
        .range => |range| {
            var numeric = try seg.numericCursor(range.field);
            const coverage = try numeric.rangeCoverage(range.min, range.max, lowering.schema.field(range.field).type);
            if (coverage == .unknown) return false;
            if (proofs.used >= proofs.items.len) return error.CorruptFile;
            proofs.items[proofs.used] = .{ .node = root, .coverage = coverage };
            proofs.used += 1;
        },
        .disjunction_max => |d| for (d.queries) |*child| {
            if (!try proveCountRanges(lowering, seg, child, proofs)) return false;
        },
        .boolean => |b| {
            if (b.musts.len == 0 and b.shoulds.len == 0) return true;
            for (b.musts) |*child| if (!try proveCountRanges(lowering, seg, child, proofs)) return false;
            const minimum = b.minimum_should_match orelse (if (b.musts.len == 0) @as(u32, 1) else 0);
            if (b.musts.len == 0 or minimum != 0) for (b.shoulds) |*child| {
                if (!try proveCountRanges(lowering, seg, child, proofs)) return false;
            };
            for (b.must_nots) |*child| if (!try proveCountRanges(lowering, seg, child, proofs)) return false;
        },
        .match_all => {},
        else => unreachable,
    }
    return true;
}

fn countSetUnionOnly(node: *const search_mod.Node) bool {
    const root = countMembershipRoot(node);
    return switch (root.*) {
        .term => |term| term.field != null,
        .match_none, .constant_terms => true,
        .disjunction_max => |d| blk: {
            for (d.queries) |*child| if (!countSetUnionOnly(child)) break :blk false;
            break :blk true;
        },
        .boolean => |b| blk: {
            if (b.musts.len == 0 and b.shoulds.len == 0) break :blk true;
            if (b.musts.len != 0 or b.must_nots.len != 0 or (b.minimum_should_match orelse 1) > 1) break :blk false;
            for (b.shoulds) |*child| if (!countSetUnionOnly(child)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

/// Borrows one segment's count workspace. Recursive calls only select their
/// output/scratch slices; the decoder and proof cursor keep one owner.
const CountSetBuilder = struct {
    lowering: *const lowering_mod.Context,
    allocator: Allocator,
    segment: *SegmentReader,
    statistics: *const query_stats.Statistics,
    decode: []u32,
    proofs: *CountRangeProofs,

    fn mergeUnion(self: *const CountSetBuilder, node: *const search_mod.Node, bits: []u8, comptime op: CountSetOp) CompileError!void {
        comptime std.debug.assert(op != .both);
        try execution_mod.charge(1);
        const root = countMembershipRoot(node);
        switch (root.*) {
            .term => |term| {
                const field = term.field.?;
                const info = (try self.lowering.preparedTermInfo(self.segment, self.statistics, field, term.term)) orelse return;
                _ = try self.lowering.mergeTermMembership(self.allocator, self.segment, field, info, bits, self.decode, op);
            },
            .constant_terms => |group| {
                _ = try self.lowering.mergeExpandedMembership(self.allocator, self.segment, group, bits, self.decode, op);
            },
            .match_none => {},
            .disjunction_max => |d| for (d.queries) |*child| try self.mergeUnion(child, bits, op),
            .boolean => |b| {
                if (b.musts.len == 0 and b.shoulds.len == 0) return;
                for (b.shoulds) |*child| try self.mergeUnion(child, bits, op);
            },
            else => unreachable,
        }
    }

    fn fillGroup(self: *const CountSetBuilder, children: []const search_mod.Node, bits: []u8, workspace: []u8, comptime op: CountSetOp) CompileError!void {
        if (children.len == 0) {
            try execution_mod.charge(bits.len);
            @memset(bits, if (op == .both) 255 else 0);
            return;
        }
        try self.fill(&children[0], bits, workspace);
        for (children[1..]) |*child| {
            if (op == .either and countSetUnionOnly(child)) {
                try self.mergeUnion(child, bits, .either);
                continue;
            }
            const temp = workspace[0..bits.len];
            try self.fill(child, temp, workspace[bits.len..]);
            try combineCountBits(bits, temp, op);
        }
    }

    fn fill(self: *const CountSetBuilder, node: *const search_mod.Node, bits: []u8, workspace: []u8) CompileError!void {
        try execution_mod.charge(1);
        const root = countMembershipRoot(node);
        if (countSetUnionOnly(root)) {
            try execution_mod.charge(bits.len);
            @memset(bits, 0);
            try self.mergeUnion(root, bits, .either);
            return;
        }
        switch (root.*) {
            .term, .match_none => unreachable, // Handled by the direct union above.
            .match_all => {
                try execution_mod.charge(bits.len);
                @memset(bits, 255);
                if (self.segment.meta.num_docs % 8 != 0) bits[bits.len - 1] &= (@as(u8, 1) << @as(u3, @intCast(self.segment.meta.num_docs % 8))) - 1;
            },
            .range => |range| {
                if (self.proofs.used >= self.proofs.items.len or self.proofs.items[self.proofs.used].node != root) return error.CorruptFile;
                const coverage = self.proofs.items[self.proofs.used].coverage;
                self.proofs.used += 1;
                try execution_mod.charge(bits.len);
                if (coverage == .all) {
                    @memset(bits, 255);
                } else {
                    const base = self.segment.presence_reader.column(range.field);
                    if (base.len != bits.len) return error.CorruptFile;
                    @memcpy(bits, base);
                    // Only this field's sorted delta may replace base presence.
                    // No segment-sized changed-doc bitmap or per-doc lookup.
                    if (self.segment.columns.fieldPtr(range.field)) |field| if (field.changes) |changes| {
                        for (0..changes.rows) |i| {
                            try execution_mod.charge(1);
                            const doc = try changes.doc(@intCast(i));
                            if ((try changes.rowAt(@intCast(i))).len() != 0)
                                bits[doc / 8] |= @as(u8, 1) << @as(u3, @intCast(doc % 8))
                            else
                                bits[doc / 8] &= ~(@as(u8, 1) << @as(u3, @intCast(doc % 8)));
                        }
                    };
                }
                if (self.segment.meta.num_docs % 8 != 0) bits[bits.len - 1] &= (@as(u8, 1) << @as(u3, @intCast(self.segment.meta.num_docs % 8))) - 1;
            },
            .disjunction_max => |d| try self.fillGroup(d.queries, bits, workspace, .either),
            .boolean => |b| {
                if (b.musts.len == 0 and b.shoulds.len == 0) {
                    try execution_mod.charge(bits.len);
                    @memset(bits, 0);
                    return;
                }
                if (b.musts.len != 0) try self.fillGroup(b.musts, bits, workspace, .both);
                const minimum = b.minimum_should_match orelse (if (b.musts.len == 0) @as(u32, 1) else 0);
                if (b.musts.len == 0) {
                    try self.fillGroup(b.shoulds, bits, workspace, .either);
                } else if (minimum != 0) {
                    const temp = workspace[0..bits.len];
                    try self.fillGroup(b.shoulds, temp, workspace[bits.len..], .either);
                    try combineCountBits(bits, temp, .both);
                }
                for (b.must_nots) |*excluded| {
                    if (countSetUnionOnly(excluded)) {
                        try self.mergeUnion(excluded, bits, .exclude);
                        continue;
                    }
                    const temp = workspace[0..bits.len];
                    try self.fill(excluded, temp, workspace[bits.len..]);
                    try combineCountBits(bits, temp, .exclude);
                }
            },
            else => unreachable,
        }
    }
};

fn combineCountBits(output: []u8, child: []const u8, comptime op: CountSetOp) execution_mod.Error!void {
    const execution = execution_mod;
    std.debug.assert(output.len == child.len);
    // No callbacks or allocations occur between borrowing and using scope.
    if (execution.borrowCurrent()) |scope| {
        for (output, child) |*dest, source| {
            try execution.chargeScope(scope, 1);
            dest.* = switch (op) {
                .either => dest.* | source,
                .both => dest.* & source,
                .exclude => dest.* & ~source,
            };
        }
    } else {
        for (output, child) |*dest, source| dest.* = switch (op) {
            .either => dest.* | source,
            .both => dest.* & source,
            .exclude => dest.* & ~source,
        };
    }
}

/// Synchronous snapshot traversal; no per-segment scratch reclamation is implied.
/// Controlled requests retain their separate scratch/budget ownership above this layer.
pub fn countSegments(lowering: *const lowering_mod.Context, arena: Allocator, segments: []SegmentReader, prepared: *const Prepared) !u64 {
    var total: u64 = 0;
    for (segments) |*seg| total += try countSegment(lowering, arena, seg, prepared);
    return total;
}

fn consumeCount(context: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
    try addLiveCount(context, block.live);
    return .{};
}

fn consumeMembershipCount(context: *anyopaque, _: u32, live: stream_mod.Mask) anyerror!void {
    try addLiveCount(context, live);
}

inline fn addLiveCount(context: *anyopaque, live: stream_mod.Mask) anyerror!void {
    const total: *u64 = @ptrCast(@alignCast(context));
    const matches = @popCount(live);
    try execution_mod.charge(matches);
    total.* += matches;
}

test "count native membership charges live bits before publishing a partial total" {
    var cancelled = std.atomic.Value(bool).init(false);
    var parent = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 6 };
    parent.enter();
    defer parent.leave();
    var child = execution_mod.Scope{ .cancelled = null, .max_work = 6 };
    child.enter();
    defer child.leave();
    var total: u64 = 0;
    var consumer = stream_mod.Consumer{ .context = &total, .complete = true, .consume_fn = consumeCount, .consume_membership_fn = consumeMembershipCount };
    const bits = @as(stream_mod.Mask, 3) | (@as(stream_mod.Mask, 1) << 127);
    try std.testing.expect(try consumer.consumeMembership(5, bits));
    const docs = [_]u32{ 5, 6, 132 };
    const scores = [_]f32{ 0, 0, 0 };
    try consumer.consume(stream_mod.Block.scored(&docs, &scores));
    try std.testing.expectEqual(@as(u64, 6), total);
    try std.testing.expectEqual(@as(usize, 6), child.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 6), parent.work.load(.monotonic));
    try std.testing.expectError(error.QueryTooComplex, consumer.consumeMembership(5, 1));
    try std.testing.expectEqual(@as(u64, 6), total);
    child.work.store(0, .monotonic);
    parent.work.store(0, .monotonic);
    parent.max_work = 2;
    try std.testing.expectError(error.QueryTooComplex, consumer.consumeMembership(5, bits));
    try std.testing.expectEqual(@as(usize, 3), child.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 6), total);
    child.work.store(0, .monotonic);
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, consumer.consumeMembership(5, 1));
    try std.testing.expectEqual(@as(u64, 6), total);
}

/// Score-free distinct-document count over a pure membership union. Returns
/// null when the shape or leaf count falls outside the merge's scope so the
/// caller keeps its existing compiled-union execution. Deletions follow the
/// segment's immutable bitmap, matching the bitmap path's live-bit contract.
const union_merge_max_leaves = 8;

const UnionMergeLeaf = struct {
    iterator: posting_codec.PostingsIterator,
    docs: []const u32 = &.{},
    index: usize = 0,
    done: bool = false,
};

fn unionMergeOpenLeaf(lowering: *const lowering_mod.Context, arena: Allocator, seg: *SegmentReader, field: u16, info: term_dict_codec.TermInfo, decode: []u32, leaves: *std.ArrayList(UnionMergeLeaf)) !void {
    if (leaves.items.len >= union_merge_max_leaves) return error.TooManyLeaves;
    var iterator = posting_codec.PostingsIterator.initMembershipSourceWithDecodeBuffer(arena, seg.idx_reader.byteSource(), seg.pos_reader.byteSource(), info.postings_offset, lowering.schema.field(field).positions, decode) catch |err|
        return if (err == error.OutOfMemory) error.CorruptFile else err;
    if (iterator.df != info.doc_freq or iterator.df > seg.meta.num_docs) return error.CorruptFile;
    iterator.doc_limit = seg.meta.num_docs;
    try leaves.append(arena, .{ .iterator = iterator });
}

fn unionMergeCollectLeaves(lowering: *const lowering_mod.Context, arena: Allocator, seg: *SegmentReader, statistics: *const query_stats.Statistics, node: *const search_mod.Node, decode_pool: []u32, leaves: *std.ArrayList(UnionMergeLeaf)) !void {
    switch (node.*) {
        .term => |t| {
            const info = (try lowering.preparedTermInfo(seg, statistics, t.field.?, t.term)) orelse return;
            try unionMergeOpenLeaf(lowering, arena, seg, t.field.?, info, decode_pool[leaves.items.len * posting_codec.postings_block_len ..], leaves);
        },
        .constant_terms => |group| {
            const ordinal = try lowering.segmentOrdinal(seg);
            for (group.terms) |term| {
                try execution_mod.charge(1);
                const source = term.source(ordinal) orelse continue;
                try unionMergeOpenLeaf(lowering, arena, seg, group.field, .{ .postings_offset = source.offset, .doc_freq = source.doc_freq }, decode_pool[leaves.items.len * posting_codec.postings_block_len ..], leaves);
            }
        },
        .boost => |b| try unionMergeCollectLeaves(lowering, arena, seg, statistics, b.query, decode_pool, leaves),
        .constant_score => |child| try unionMergeCollectLeaves(lowering, arena, seg, statistics, child, decode_pool, leaves),
        .boolean => |b| for (b.shoulds) |*child| {
            try unionMergeCollectLeaves(lowering, arena, seg, statistics, child, decode_pool, leaves);
        },
        else => return error.UnsupportedUnionShape,
    }
}

fn countUnionMerge(lowering: *const lowering_mod.Context, arena: Allocator, seg: *SegmentReader, prepared: *const Prepared, root: *const search_mod.Node) !?u64 {
    var leaves: std.ArrayList(UnionMergeLeaf) = .empty;
    defer leaves.deinit(arena);
    const decode_pool = try arena.alloc(u32, union_merge_max_leaves * posting_codec.postings_block_len);
    defer arena.free(decode_pool);
    unionMergeCollectLeaves(lowering, arena, seg, prepared.statistics, root, decode_pool, &leaves) catch |err| switch (err) {
        error.TooManyLeaves, error.UnsupportedUnionShape => return null,
        else => return err,
    };
    if (leaves.items.len == 0) return @as(u64, 0);
    if (leaves.items.len == 1) return null; // single leaf: leave to the compiled path
    try execution_mod.charge(1);
    for (leaves.items) |*leaf| {
        if (try leaf.iterator.nextDocs()) |docs| leaf.docs = docs else leaf.done = true;
    }
    const deleted = if (seg.del) |*del| del else null;
    var total: u64 = 0;
    while (true) {
        var minimum: u32 = std.math.maxInt(u32);
        var second: u32 = std.math.maxInt(u32);
        var winner: usize = 0;
        for (leaves.items, 0..) |leaf, index| {
            if (leaf.done) continue;
            const doc = leaf.docs[leaf.index];
            if (doc < minimum) {
                second = minimum;
                minimum = doc;
                winner = index;
            } else second = @min(second, doc);
        }
        if (minimum == std.math.maxInt(u32)) break;
        // Sorted posting blocks prove that every row before the next leaf's
        // head belongs only to this leaf. Count that run without rescanning all
        // heads for each document. Equal heads retain the shared-row path below.
        if (minimum < second) {
            const leaf = &leaves.items[winner];
            const first = leaf.index;
            while (leaf.index < leaf.docs.len and leaf.docs[leaf.index] < second) : (leaf.index += 1) {
                if (deleted) |mask| {
                    const doc = leaf.docs[leaf.index];
                    if (!mask.isDeleted(doc)) total += 1;
                }
            }
            if (deleted == null) total += leaf.index - first;
            if (leaf.index == leaf.docs.len) {
                leaf.index = 0;
                if (try leaf.iterator.nextDocs()) |docs| leaf.docs = docs else {
                    leaf.done = true;
                    leaf.docs = &.{};
                }
            }
            continue;
        }
        if (deleted == null or !deleted.?.isDeleted(minimum)) total += 1;
        for (leaves.items) |*leaf| {
            if (leaf.done or leaf.docs[leaf.index] != minimum) continue;
            leaf.index += 1;
            if (leaf.index != leaf.docs.len) continue;
            leaf.index = 0;
            if (try leaf.iterator.nextDocs()) |docs| leaf.docs = docs else {
                leaf.done = true;
                leaf.docs = &.{};
            }
        }
    }
    return total;
}

pub fn countSegment(lowering: *const lowering_mod.Context, arena: Allocator, seg: *SegmentReader, prepared: *const Prepared) anyerror!u64 {
    const root = countMembershipRoot(&prepared.root);
    var compound = false;
    if (prepared.statistics.similarity.provider == null) {
        if (membershipUnionPlan(root, prepared.statistics)) |plan| {
            if (!plan.has_postings) {
                try execution_mod.charge(1);
                return 0;
            }
            // A single leaf cannot need merging. Use the existing plan before
            // allocating merge scratch or opening a duplicate posting iterator.
            if (plan.leaves >= 2) {
                const bytes = presence.maskBytes(seg.meta.num_docs);
                if (bytes <= plan.leaves * term_scorer_max_bytes) {
                    try execution_mod.charge(bytes);
                    // Bitmap and sequential decoder have the same lifetime.
                    // Reserve them together so the arena need not grow between
                    // two simultaneously required blocks. Alignment padding is
                    // charged too; no per-leaf allocation remains in the arena.
                    const bitmap_words = bytes / @sizeOf(u32) + @intFromBool(bytes % @sizeOf(u32) != 0);
                    const storage = try arena.alloc(u32, bitmap_words + plan.decode_rows);
                    defer arena.free(storage);
                    const bits = std.mem.sliceAsBytes(storage[0..bitmap_words])[0..bytes];
                    const decode = storage[bitmap_words..];
                    @memset(bits, 0);
                    _ = try lowering.fillMembershipUnion(arena, seg, prepared.statistics, root, bits, decode);
                    return countLiveSnapshot(bits, if (seg.del) |*deleted| deleted else null);
                }
                // A score-free k-way merge counts the same distinct live documents
                // the compiled union would, without score carriers, buffered
                // blocks or per-row dispatch. Leaves decode their own posting
                // blocks and the iterator charges each decoded row once.
                if (try countUnionMerge(lowering, arena, seg, prepared, root)) |total| return total;
            }
        } else compound = root.* == .boolean or root.* == .disjunction_max;
    }
    if (compound) if (try countSetPlan(lowering, root, prepared.statistics, seg, posting_codec.postings_block_len)) |plan| {
        if (plan.candidates == 0) return 0;
        const bytes = presence.maskBytes(seg.meta.num_docs);
        if (plan.useBitmap(bytes)) range_plan: {
            const proof_items = try arena.alloc(CountRangeProof, plan.ranges);
            defer arena.free(proof_items);
            var proofs = CountRangeProofs{ .items = proof_items };
            if (plan.ranges != 0 and !try proveCountRanges(lowering, seg, root, &proofs)) break :range_plan;
            if (proofs.used != plan.ranges) return error.CorruptFile;
            proofs.used = 0;
            const storage_bytes = bytes * plan.slots;
            const bitmap_words = storage_bytes / @sizeOf(u32) + @intFromBool(storage_bytes % @sizeOf(u32) != 0);
            const storage = try arena.alloc(u32, bitmap_words + plan.decode_rows * 2);
            defer arena.free(storage);
            const bitmaps = std.mem.sliceAsBytes(storage[0..bitmap_words])[0..storage_bytes];
            const decode = storage[bitmap_words..];
            const bits = bitmaps[0..bytes];
            const builder = CountSetBuilder{ .lowering = lowering, .allocator = arena, .segment = seg, .statistics = prepared.statistics, .decode = decode, .proofs = &proofs };
            try builder.fill(root, bits, bitmaps[bytes..]);
            // All sets above describe physical documents. Apply the same
            // immutable snapshot's deletion view once, after composition.
            return countLiveSnapshot(bits, if (seg.del) |*deleted| deleted else null);
        }
    };
    var scorer = (try lowering.compileNodeMode(arena, seg, root.*, prepared.statistics, .membership)) orelse return 0;
    var total: u64 = 0;
    if (scorer.streamFn) |run| {
        var consumer = stream_mod.Consumer{ .complete = true, .context = &total, .consume_fn = consumeCount, .consume_membership_fn = consumeMembershipCount };
        try run(scorer.ctx, &consumer);
        return total;
    }
    var alive = try scorer.next();
    while (alive) {
        // Count uses the same exact membership windows as composition.
        // No scores, result buffers or query-shape recognizers are needed.
        if (scorer.windowFn) |get_window| if (try get_window(scorer.ctx)) |window| {
            const batch_matches = @popCount(window.bits);
            try execution_mod.charge(batch_matches);
            total += batch_matches;
            if (window.end_doc == std.math.maxInt(u32)) break;
            alive = try scorer.advance(window.end_doc + 1);
            continue;
        };
        total += 1;
        alive = try scorer.next();
    }
    return total;
}

test "count set composition preserves physical masks and nested failure recovery" {
    const execution = execution_mod;
    // Physical sets {0,2,7,8,10,16} and {1,2,8,9,16}, including a partial tail.
    const left = [_]u8{ 133, 5, 1 };
    const right = [_]u8{ 6, 3, 1 };
    var bits = left;
    try combineCountBits(&bits, &right, .either);
    try std.testing.expectEqualSlices(u8, &.{ 135, 7, 1 }, &bits);
    bits = left;
    try combineCountBits(&bits, &right, .both);
    try std.testing.expectEqualSlices(u8, &.{ 4, 1, 1 }, &bits);
    bits = left;
    try combineCountBits(&bits, &right, .exclude);
    try std.testing.expectEqualSlices(u8, &.{ 129, 4, 0 }, &bits);
    // Deletion of document 2 is applied to the composed physical union once.
    bits = left;
    try combineCountBits(&bits, &right, .either);
    try std.testing.expectEqual(@as(u64, 7), try countLiveBits(&bits, &.{ 4, 0, 0 }));
    var cancelled = std.atomic.Value(bool).init(false);
    var parent = execution.Scope{ .cancelled = &cancelled, .max_work = 2 };
    parent.enter();
    defer parent.leave();
    var child = execution.Scope{ .cancelled = null, .max_work = 3 };
    child.enter();
    defer child.leave();
    bits = left;
    try std.testing.expectError(error.QueryTooComplex, combineCountBits(&bits, &right, .exclude));
    try std.testing.expectEqualSlices(u8, &.{ 129, 4, 1 }, &bits);
    try std.testing.expectEqual(@as(usize, 2), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 3), child.work.load(.monotonic));
    parent.work.store(0, .monotonic);
    child.work.store(0, .monotonic);
    cancelled.store(true, .release);
    bits = left;
    try std.testing.expectError(error.SearchCancelled, combineCountBits(&bits, &right, .either));
    try std.testing.expectEqualSlices(u8, &left, &bits);
    cancelled.store(false, .release);
    parent.max_work = 10;
    child.max_work = 10;
    try combineCountBits(&bits, &right, .exclude);
    try std.testing.expectEqualSlices(u8, &.{ 129, 4, 0 }, &bits);
}

test "count bitmap scope borrowing preserves deletions nested work and failure order" {
    const execution = execution_mod;
    const bits = [_]u8{ 0xb3, 0xf0, 0x05 };
    const deleted = [_]u8{ 0x22, 0xa0, 0x01 };
    try std.testing.expectEqual(@as(u64, 11), try countLiveBits(&bits, null));
    try std.testing.expectEqual(@as(u64, 6), try countLiveBits(&bits, &deleted));
    var cancelled = std.atomic.Value(bool).init(false);
    var parent = execution.Scope{ .cancelled = &cancelled, .max_work = 6 };
    parent.enter();
    defer parent.leave();
    var child = execution.Scope{ .cancelled = null, .max_work = 6 };
    child.enter();
    defer child.leave();
    try std.testing.expectEqual(@as(u64, 6), try countLiveBits(&bits, &deleted));
    try std.testing.expectEqual(@as(u64, 11), try countLiveBits(&bits, null));
    try std.testing.expectEqual(@as(usize, 6), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 6), child.work.load(.monotonic));

    // Charge parents in the original order, including partial work on failure.
    parent.work.store(0, .monotonic);
    child.work.store(0, .monotonic);
    parent.max_work = 2;
    try std.testing.expectError(error.QueryTooComplex, countLiveBits(&bits, &deleted));
    try std.testing.expectEqual(@as(usize, 2), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 3), child.work.load(.monotonic));
    parent.work.store(0, .monotonic);
    child.work.store(0, .monotonic);
    parent.max_work = 6;
    child.max_work = 2;
    try std.testing.expectError(error.QueryTooComplex, countLiveBits(&bits, null));
    try std.testing.expectEqual(@as(usize, 2), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 2), child.work.load(.monotonic));

    parent.work.store(0, .monotonic);
    child.work.store(0, .monotonic);
    child.max_work = 6;
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, countLiveBits(&bits, &deleted));
    try std.testing.expectEqual(@as(usize, 0), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), child.work.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), try countLiveBits(&.{}, null));
    try std.testing.expectEqual(@as(usize, 1), child.work.load(.monotonic));
    cancelled.store(false, .release);
    try std.testing.expectEqual(@as(u64, 6), try countLiveBits(&bits, &deleted));
    try std.testing.expectEqual(@as(usize, 3), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 4), child.work.load(.monotonic));
    try std.testing.expect(execution.current() == &child);
}

test "count bitmap unscoped words retain unaligned tails and deleted bits" {
    const bits = [_]u8{ 0xff, 3, 5, 7, 9, 11, 13, 15, 17, 19, 21, 23, 25, 27, 29, 31, 33, 35, 37 };
    const deleted: [bits.len]u8 = @splat(0x55);
    for (0..bits.len) |start| {
        var expected: u64 = 0;
        var live: u64 = 0;
        for (bits[start..], deleted[start..]) |b, d| {
            expected += @popCount(b);
            live += @popCount(b & ~d);
        }
        try std.testing.expectEqual(expected, try countLiveBits(bits[start..], null));
        try std.testing.expectEqual(live, try countLiveBits(bits[start..], deleted[start..]));
    }
}
