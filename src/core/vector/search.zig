//! Shared vector candidate contract. Implementations do not own filters or final top-K.
const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const execution_mod = @import("../runtime/execution.zig");
const formats_mod = @import("../storage/formats.zig");
const field_order_mod = @import("../query/collect/field_order.zig");
const presence_mod = @import("../values/presence.zig");
const DelBitmap = @import("../storage/deletions.zig").DelBitmap;
const lib_mod = @import("../root.zig");

const reader_mod = @import("../index/read/reader.zig");

// Test-only module dependencies.
const search_mod = @import("../query/model.zig");
const query_memory_mod = @import("../runtime/memory.zig");

const std = @import("std");
const TestIndex = index_mod.Index;
pub const Mode = enum { exact, automatic, ann };
pub const Sparse = struct { indices: []const u32, values: []const f32 };
pub const MultiDense = struct { values: []const f32, rows: u32 };
pub const Input = union(enum) { dense: []const f32, sparse: Sparse, multi_dense: MultiDense };

pub const Recommendation = struct {
    positives: []const Input,
    negatives: []const Input,
};

pub const ContextPair = struct {
    positive: Input,
    negative: Input,
};

pub const Context = struct { pairs: []const ContextPair };

pub const Discovery = struct {
    target: Input,
    pairs: []const ContextPair,
};

pub const FeedbackItem = struct {
    vector: Input,
    score: f32,
};

pub const FeedbackCoefficients = struct {
    a: f32,
    b: f32,
    c: f32,
};

pub const Feedback = struct {
    target: Input,
    items: []const FeedbackItem,
    coefficients: FeedbackCoefficients,
};

/// Public scoring expression. Inputs are borrowed for the synchronous request.
/// Every reference must have the searched field's kind, dimensions and metric
/// validity; the IndexReader entry point establishes that before collection.
pub const ScoringQuery = union(enum) {
    nearest: Input,
    recommend_best_score: Recommendation,
    recommend_sum_scores: Recommendation,
    context: Context,
    discover: Discovery,
    feedback: Feedback,

    pub fn referenceCount(self: ScoringQuery) usize {
        return switch (self) {
            .nearest => 1,
            .recommend_best_score, .recommend_sum_scores => |query| std.math.add(usize, query.positives.len, query.negatives.len) catch std.math.maxInt(usize),
            .context => |query| std.math.mul(usize, query.pairs.len, 2) catch std.math.maxInt(usize),
            .discover => |query| std.math.add(usize, std.math.mul(usize, query.pairs.len, 2) catch std.math.maxInt(usize), 1) catch std.math.maxInt(usize),
            .feedback => |query| std.math.add(usize, query.items.len, 1) catch std.math.maxInt(usize),
        };
    }

    pub fn referenceAt(self: ScoringQuery, index: usize) Input {
        return switch (self) {
            .nearest => |input| if (index == 0) input else unreachable,
            .recommend_best_score, .recommend_sum_scores => |query| if (index < query.positives.len)
                query.positives[index]
            else
                query.negatives[index - query.positives.len],
            .context => |query| if (index % 2 == 0)
                query.pairs[index / 2].positive
            else
                query.pairs[index / 2].negative,
            .discover => |query| if (index == 0)
                query.target
            else if ((index - 1) % 2 == 0)
                query.pairs[(index - 1) / 2].positive
            else
                query.pairs[(index - 1) / 2].negative,
            .feedback => |query| if (index == 0) query.target else query.items[index - 1].vector,
        };
    }

    /// Rebuild only the shallow expression shape around caller-owned replacement
    /// vectors. Used by field modifiers such as corpus IDF without cloning the
    /// original query or changing reference order.
    pub fn replaceReferences(self: ScoringQuery, allocator: std.mem.Allocator, replacements: []const Input) !ScoringQuery {
        if (replacements.len != self.referenceCount()) return error.InvalidQuery;
        return switch (self) {
            .nearest => .{ .nearest = replacements[0] },
            .recommend_best_score => |query| result: {
                const positives = replacements[0..query.positives.len];
                const negatives = replacements[query.positives.len..];
                break :result .{ .recommend_best_score = .{ .positives = positives, .negatives = negatives } };
            },
            .recommend_sum_scores => |query| result: {
                const positives = replacements[0..query.positives.len];
                const negatives = replacements[query.positives.len..];
                break :result .{ .recommend_sum_scores = .{ .positives = positives, .negatives = negatives } };
            },
            .context => |query| result: {
                const pairs = try allocator.alloc(ContextPair, query.pairs.len);
                for (pairs, 0..) |*pair, index| pair.* = .{ .positive = replacements[index * 2], .negative = replacements[index * 2 + 1] };
                break :result .{ .context = .{ .pairs = pairs } };
            },
            .discover => |query| result: {
                const pairs = try allocator.alloc(ContextPair, query.pairs.len);
                for (pairs, 0..) |*pair, index| pair.* = .{ .positive = replacements[1 + index * 2], .negative = replacements[1 + index * 2 + 1] };
                break :result .{ .discover = .{ .target = replacements[0], .pairs = pairs } };
            },
            .feedback => |query| result: {
                const items = try allocator.alloc(FeedbackItem, query.items.len);
                for (items, query.items, 1..) |*item, source_item, reference| item.* = .{ .vector = replacements[reference], .score = source_item.score };
                break :result .{ .feedback = .{ .target = replacements[0], .items = items, .coefficients = query.coefficients } };
            },
        };
    }
};

pub const FeedbackPair = struct {
    positive: usize,
    negative: usize,
    weight: f32,
};

/// Prepared form computes feedback pairs once. It continues to borrow every
/// vector from ScoringQuery and owns no storage beyond the caller's scratch.
pub const PreparedScoringQuery = struct {
    source: ScoringQuery,
    feedback_pairs: []const FeedbackPair = &.{},
    sparse_support: ?Sparse = null,

    pub fn prepare(allocator: std.mem.Allocator, source: ScoringQuery, execution: *Execution) !PreparedScoringQuery {
        if (source.referenceCount() == 0) return error.InvalidQuery;
        var prepared = PreparedScoringQuery{ .source = source };
        if (source == .feedback) {
            const query = source.feedback;
            const coefficients = query.coefficients;
            if (!std.math.isFinite(coefficients.a) or !std.math.isFinite(coefficients.b) or !std.math.isFinite(coefficients.c)) return error.InvalidQuery;
            var count: usize = 0;
            for (query.items, 0..) |positive, i| for (query.items, 0..) |negative, j| {
                try execution.check();
                if (i != j and positive.score > negative.score) count = std.math.add(usize, count, 1) catch return error.QueryTooComplex;
            };
            const pairs = try allocator.alloc(FeedbackPair, count);
            errdefer allocator.free(pairs);
            var at: usize = 0;
            for (query.items, 0..) |positive, i| for (query.items, 0..) |negative, j| {
                try execution.check();
                if (i == j or positive.score <= negative.score) continue;
                const confidence = positive.score - negative.score;
                const weight = std.math.pow(f32, confidence, coefficients.b) * coefficients.c;
                if (!std.math.isFinite(weight)) return error.InvalidQuery;
                pairs[at] = .{ .positive = i + 1, .negative = j + 1, .weight = weight };
                at += 1;
            };
            prepared.feedback_pairs = pairs;
        }
        errdefer if (prepared.feedback_pairs.len != 0) allocator.free(prepared.feedback_pairs);
        if (source != .nearest and source.referenceAt(0) == .sparse) {
            var total: usize = 0;
            for (0..source.referenceCount()) |index| total = std.math.add(usize, total, source.referenceAt(index).sparse.indices.len) catch return error.QueryTooComplex;
            const indices = try allocator.alloc(u32, total);
            errdefer allocator.free(indices);
            var count: usize = 0;
            for (0..source.referenceCount()) |index| for (source.referenceAt(index).sparse.indices) |dimension| {
                try execution.check();
                indices[count] = dimension;
                count += 1;
            };
            std.mem.sort(u32, indices, {}, std.sort.asc(u32));
            var unique: usize = 0;
            for (indices) |dimension| {
                if (unique == 0 or indices[unique - 1] != dimension) {
                    indices[unique] = dimension;
                    unique += 1;
                }
            }
            const values = try allocator.alloc(f32, unique);
            @memset(values, 1);
            prepared.sparse_support = .{ .indices = indices[0..unique], .values = values };
        }
        return prepared;
    }

    /// Scorer supplies `similarityAt(reference_index) !f32` for one document.
    /// The operation order intentionally follows Qdrant's query implementations.
    pub fn score(self: PreparedScoringQuery, scorer: anytype) !f32 {
        const result: f32 = switch (self.source) {
            .nearest => try scorer.similarityAt(0),
            .recommend_best_score => |query| blk: {
                var max_positive = -std.math.inf(f32);
                for (0..query.positives.len) |index| {
                    const value = try scorer.similarityAt(index);
                    if (totalGreater(value, max_positive)) max_positive = value;
                }
                var max_negative = -std.math.inf(f32);
                for (0..query.negatives.len) |offset| {
                    const value = try scorer.similarityAt(query.positives.len + offset);
                    if (totalGreater(value, max_negative)) max_negative = value;
                }
                break :blk if (max_positive > max_negative) scaledFastSigmoid(max_positive) else -scaledFastSigmoid(max_negative);
            },
            .recommend_sum_scores => |query| blk: {
                var positive: f32 = 0;
                for (0..query.positives.len) |index| positive += try scorer.similarityAt(index);
                var negative: f32 = 0;
                for (0..query.negatives.len) |offset| negative += try scorer.similarityAt(query.positives.len + offset);
                break :blk positive - negative;
            },
            .context => |query| blk: {
                var sum: f32 = 0;
                for (query.pairs, 0..) |_, index| {
                    const difference: f64 = @as(f64, try scorer.similarityAt(index * 2)) - @as(f64, try scorer.similarityAt(index * 2 + 1)) - @as(f64, std.math.floatEps(f32));
                    const clamped: f32 = @floatCast(std.math.clamp(difference, -@as(f64, std.math.floatMax(f32)), 0.0));
                    sum += fastSigmoid(clamped);
                }
                break :blk sum;
            },
            .discover => |query| blk: {
                var rank: i32 = 0;
                for (query.pairs, 0..) |_, index| {
                    const positive = try scorer.similarityAt(1 + index * 2);
                    const negative = try scorer.similarityAt(1 + index * 2 + 1);
                    rank += if (totalGreater(positive, negative)) 1 else if (totalGreater(negative, positive)) -1 else 0;
                }
                break :blk @as(f32, @floatFromInt(rank)) + scaledFastSigmoid(try scorer.similarityAt(0));
            },
            .feedback => |query| blk: {
                var sum = query.coefficients.a * try scorer.similarityAt(0);
                for (self.feedback_pairs) |pair| sum += pair.weight * ((try scorer.similarityAt(pair.positive)) - (try scorer.similarityAt(pair.negative)));
                break :blk sum;
            },
        };
        if (!std.math.isFinite(result)) return error.InvalidQuery;
        return result;
    }
};

test "Qdrant composite vector formulas preserve f32 scoring order" {
    const Similarity = struct {
        values: []const f32,
        fn similarityAt(self: @This(), index: usize) !f32 {
            return self.values[index];
        }
    };
    var execution = Execution{ .options = .{} };
    const input: Input = .{ .dense = &.{1} };
    const positive = [_]Input{ input, input };
    const negative = [_]Input{input};
    const pairs = [_]ContextPair{ .{ .positive = input, .negative = input }, .{ .positive = input, .negative = input } };

    var best = try PreparedScoringQuery.prepare(std.testing.allocator, .{ .recommend_best_score = .{ .positives = &positive, .negatives = &negative } }, &execution);
    defer if (best.feedback_pairs.len > 0) std.testing.allocator.free(best.feedback_pairs);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 * (0.8 / 1.8 + 1)), try best.score(Similarity{ .values = &.{ 0.2, 0.8, 0.5 } }), 0.000001);

    const sum = try PreparedScoringQuery.prepare(std.testing.allocator, .{ .recommend_sum_scores = .{ .positives = &positive, .negatives = &negative } }, &execution);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), try sum.score(Similarity{ .values = &.{ 0.2, 0.8, 0.5 } }), 0.000001);

    const context = try PreparedScoringQuery.prepare(std.testing.allocator, .{ .context = .{ .pairs = &pairs } }, &execution);
    const difference: f32 = 0.1 - 0.5 - std.math.floatEps(f32);
    try std.testing.expectApproxEqAbs(difference / (1 + @abs(difference)), try context.score(Similarity{ .values = &.{ 0.8, 0.2, 0.1, 0.5 } }), 0.000001);

    const discover = try PreparedScoringQuery.prepare(std.testing.allocator, .{ .discover = .{ .target = input, .pairs = &pairs } }, &execution);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 * (0.3 / 1.3 + 1)), try discover.score(Similarity{ .values = &.{ 0.3, 0.8, 0.2, 0.1, 0.5 } }), 0.000001);

    const feedback_items = [_]FeedbackItem{ .{ .vector = input, .score = 0.9 }, .{ .vector = input, .score = 0.4 } };
    var feedback = try PreparedScoringQuery.prepare(std.testing.allocator, .{ .feedback = .{ .target = input, .items = &feedback_items, .coefficients = .{ .a = 0.5, .b = 1, .c = 2 } } }, &execution);
    defer std.testing.allocator.free(feedback.feedback_pairs);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), try feedback.score(Similarity{ .values = &.{ 0.3, 0.8, 0.2 } }), 0.000001);
}

inline fn fastSigmoid(value: f32) f32 {
    if (std.math.isInf(value)) return std.math.copysign(@as(f32, 1.0), value);
    return value / (1 + @abs(value));
}

inline fn scaledFastSigmoid(value: f32) f32 {
    return 0.5 * (fastSigmoid(value) + 1);
}

inline fn totalGreater(left: f32, right: f32) bool {
    return totalKey(left) > totalKey(right);
}

inline fn totalKey(value: f32) i32 {
    const bits: i32 = @bitCast(value);
    const sign: u32 = @bitCast(bits >> 31);
    return bits ^ @as(i32, @bitCast(sign >> 1));
}

test "branchless score key preserves IEEE total order" {
    const patterns = [_]u32{ 0xffc0_0001, 0xff80_0000, 0xbf80_0000, 0x8000_0000, 0x0000_0000, 0x3f80_0000, 0x7f80_0000, 0x7fc0_0001 };
    for (patterns, 0..) |left_bits, left_index| for (patterns, 0..) |right_bits, right_index| {
        const left: f32 = @bitCast(left_bits);
        const right: f32 = @bitCast(right_bits);
        try std.testing.expectEqual(left_index > right_index, totalGreater(left, right));
    };
}
pub const OwnedValues = struct {
    storage: std.heap.ArenaAllocator,
    value: ?Input,
    pub fn deinit(self: *OwnedValues) void {
        self.storage.deinit();
        self.* = undefined;
    }
};

/// Snapshot-owned presence/deletion bytes stay borrowed through synchronous search.
/// A filter contains only matching document ids, independently of graph navigation.
pub const Eligibility = struct {
    docs: u32,
    /// Provenance of a simple range materialized from this snapshot's indexed
    /// numeric field. Other filters keep the original graph navigation.
    payload_field: ?u16 = null,
    /// The materializer's exact count for this snapshot's selected documents.
    known_count: ?u32 = null,
    present: ?[]const u8 = null,
    deleted: ?[]const u8 = null,
    deletion_view: ?*const DelBitmap = null,
    /// Sorted packed u32 doc ids shadowed by the latest field delta.
    excluded: ?[]const u8 = null,
    /// Mapping restricts eligibility through the parent; local masks still apply to row IDs.
    mapped: ?struct { parent: *const Eligibility, docs: []const u8 } = null,
    filter: union(enum) { all: void, sparse: []const u32, dense: []const u8 } = .all,

    pub fn validate(self: Eligibility) !void {
        if (self.mapped) |m| if (m.docs.len != @as(usize, self.docs) * 4) return error.InvalidQuery;
        const bytes = maskBytes(self.docs);
        if (self.excluded) |ids| if (ids.len % 4 != 0) return error.InvalidQuery;
        if (self.present) |bits| if (bits.len != bytes) return error.InvalidQuery;
        if (self.deleted) |bits| if (bits.len != bytes) return error.InvalidQuery;
        if (self.deletion_view) |view| if (view.num_docs != self.docs) return error.InvalidQuery;
        switch (self.filter) {
            .all => {},
            .dense => |bits| if (bits.len != bytes) return error.InvalidQuery,
            .sparse => |ids| {
                for (ids, 0..) |doc, i| {
                    try execution_mod.charge(1);
                    if (doc >= self.docs or (i > 0 and ids[i - 1] >= doc)) return error.InvalidQuery;
                }
            },
        }
    }
    pub fn contains(self: Eligibility, doc: u32) bool {
        if (!self.acceptsDocument(doc)) return false;
        return switch (self.filter) {
            .all => true,
            .dense => |bits| bit(bits, doc),
            .sparse => |ids| presence_mod.containsSorted(ids, doc),
        };
    }
    fn acceptsAncestors(self: *const Eligibility, doc: u32) bool {
        if (self.mapped) |m| if (!m.parent.contains(formats_mod.getU32(m.docs, @as(usize, doc) * 4))) return false;
        if (self.excluded) |ids| {
            var low: usize = 0;
            var high = ids.len / 4;
            while (low < high) {
                const mid = low + (high - low) / 2;
                if (formats_mod.getU32(ids, mid * 4) < doc) low = mid + 1 else high = mid;
            }
            if (low < ids.len / 4 and formats_mod.getU32(ids, low * 4) == doc) return false;
        }
        return true;
    }
    /// The iterator already selected a member of its own sparse/dense filter.
    /// Only independent snapshot constraints remain to be applied.
    fn acceptsDocument(self: *const Eligibility, doc: u32) bool {
        if (doc >= self.docs or !self.acceptsAncestors(doc)) return false;
        if (self.present) |bits| if (!bit(bits, doc)) return false;
        if (self.deleted) |bits| if (bit(bits, doc)) return false;
        if (self.deletion_view) |view| if (view.isDeleted(doc)) return false;
        return true;
    }
    /// Intersect native ordered membership with this snapshot before storage.
    /// Validate all incoming addresses, including bits rejected by local masks.
    pub fn mask(self: *const Eligibility, first: u32, bits: u128) !u128 {
        try validateWord(self.docs, first, bits);
        if (bits == 0) return 0;
        var live = bits;
        if (self.present) |present| live &= presence_mod.word(u128, present, first);
        if (self.deleted) |deleted| live &= ~presence_mod.word(u128, deleted, first);
        if (self.deletion_view) |view| live &= ~view.word(u128, first);
        if (self.filter == .dense) live &= presence_mod.word(u128, self.filter.dense, first);
        return self.maskAncestors(u128, first, live);
    }
    /// Local presence/deletion/filter bits are already selected. Only parent,
    /// overlay and sparse-ID constraints remain; this core cannot call out.
    fn maskAncestors(self: *const Eligibility, comptime Word: type, first: u32, bits: Word) Word {
        var live = bits;
        if (self.mapped != null or self.excluded != null or self.filter == .sparse) {
            var remaining = live;
            while (remaining != 0) {
                const shift: std.math.Log2Int(Word) = @intCast(@ctz(remaining));
                remaining &= remaining - 1;
                const doc = first + @as(u32, shift);
                if (!self.acceptsAncestors(doc) or (self.filter == .sparse and !presence_mod.containsSorted(self.filter.sparse, doc))) live &= ~(@as(Word, 1) << shift);
            }
        }
        return live;
    }
    pub fn iterator(self: Eligibility) Iterator {
        return .{ .eligibility = self };
    }
    pub const Iterator = struct {
        eligibility: Eligibility,
        index: usize = 0,
        pending: u64 = 0,

        pub const Word = struct { first: u32, bits: u64 };

        /// Internal synchronous native snapshot consumer. Its owner must keep
        /// membership bytes and ancestors alive and immutable through result
        /// allocations. A bitmap word borrows the cursor without consuming
        /// its document prefix; consumeThrough records each returned document.
        /// Sparse IDs retain scalar next checks/charges/consumption and publish
        /// one document, so repeated calls keep their existing scalar progress.
        pub fn snapshotWord(self: *Iterator, execution: *Execution) !?Word {
            const eligible = &self.eligibility;
            if (eligible.filter == .sparse) {
                const doc = try self.next(execution) orelse return null;
                return .{ .first = doc, .bits = 1 };
            }
            while (true) {
                if (self.pending == 0 and !try self.refill(execution)) return null;
                const first: u32 = @intCast((self.index - 8) * 8);
                const count = @min(64, eligible.docs - first);
                const valid = if (count == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(count))) - 1;
                const live = eligible.maskAncestors(u64, first, self.pending & valid);
                if (live != 0) return .{ .first = first, .bits = live };
                // No result or allocator callback can intervene in a rejected
                // word. Advance its raw prefix before attempting another refill.
                self.pending = 0;
            }
        }

        /// Keep index/pending as the only cursor progress. Clear rejected bits
        /// preceding this selected doc too, matching scalar next on failure.
        pub fn consumeThrough(self: *Iterator, shift: u6) void {
            const selected = @as(u64, 1) << shift;
            self.pending &= ~((selected - 1) | selected);
        }

        /// The consumer has handled every selected doc. Remaining raw bits
        /// are snapshot-rejected or tail padding, and cannot yield a result.
        pub fn finishWord(self: *Iterator) void {
            self.pending = 0;
        }

        pub fn next(self: *Iterator, execution: *Execution) !?u32 {
            const eligible = &self.eligibility;
            if (eligible.filter == .sparse) {
                const ids = eligible.filter.sparse;
                while (self.index < ids.len) {
                    try execution.check();
                    const doc = ids[self.index];
                    self.index += 1;
                    if (eligible.acceptsDocument(doc)) return doc;
                }
                return null;
            }
            while (true) {
                if (self.pending != 0) {
                    const shift: u6 = @intCast(@ctz(self.pending));
                    self.pending &= self.pending - 1;
                    const doc = (self.index - 8) * 8 + shift;
                    if (doc < eligible.docs) {
                        if (!eligible.acceptsAncestors(@intCast(doc))) continue;
                        return @intCast(doc);
                    }
                    return null;
                }
                if (!try self.refill(execution)) return null;
            }
        }

        fn refill(self: *Iterator, execution: *Execution) !bool {
            const eligible = &self.eligibility;
            const bytes = maskBytes(eligible.docs);
            if (self.index >= bytes) return false;
            // Preserve one unit per bitmap byte, batched before borrowing at
            // most eight bytes. Failed charging publishes no state or word.
            try execution.checkMany(@min(8, bytes - self.index));
            const first: u32 = @intCast(self.index * 8);
            var word: u64 = if (eligible.filter == .dense) presence_mod.word(u64, eligible.filter.dense, first) else std.math.maxInt(u64);
            if (eligible.present) |bits| word &= presence_mod.word(u64, bits, first);
            if (eligible.deleted) |bits| word &= ~presence_mod.word(u64, bits, first);
            if (eligible.deletion_view) |view| word &= ~view.word(u64, first);
            self.pending = word;
            self.index += 8;
            return true;
        }
    };
};

fn validateWord(docs: u32, first: u32, bits: u128) !void {
    if (bits == 0) return;
    const last: u32 = 127 - @as(u32, @clz(bits));
    if (first >= docs or last >= docs - first) return error.CorruptFile;
}

/// Ordered scorer output starts sparse and becomes dense only when cheaper.
/// Allocations use the caller's shared workspace budget, including conversion.
pub const EligibilityBuilder = struct {
    allocator: std.mem.Allocator,
    docs: u32,
    ids: std.ArrayList(u32) = .empty,
    dense: ?[]u8 = null,
    count: u32 = 0,
    previous: ?u32 = null,
    pub fn deinit(self: *EligibilityBuilder) void {
        self.ids.deinit(self.allocator);
        if (self.dense) |bits| self.allocator.free(bits);
    }
    pub fn add(self: *EligibilityBuilder, doc: u32, execution: *Execution) !void {
        try execution.check();
        if (doc >= self.docs or (self.previous != null and self.previous.? >= doc)) return error.CorruptFile;
        const bytes = maskBytes(self.docs);
        if (self.dense == null and (bytes <= 32 or self.ids.items.len + 1 > bytes / 8)) try self.promoteDense(execution);
        if (self.dense) |bits| setBit(bits, doc) else try self.ids.append(self.allocator, doc);
        self.previous = doc;
        self.count += 1;
    }
    pub fn promoteDense(self: *EligibilityBuilder, execution: *Execution) !void {
        if (self.dense != null) return;
        const bytes = maskBytes(self.docs);
        const bits = try self.allocator.alloc(u8, bytes);
        errdefer self.allocator.free(bits);
        try execution_mod.charge(bytes);
        @memset(bits, 0);
        for (self.ids.items) |id| {
            try execution.check();
            setBit(bits, id);
        }
        self.ids.deinit(self.allocator);
        self.ids = .empty;
        self.dense = bits;
    }
    /// Same sparse/dense crossover and allocations as ordered scalar adds.
    /// Only an already-dense suffix stays a word instead of round-tripping IDs.
    pub fn addMask(self: *EligibilityBuilder, first: u32, bits: u128, execution: *Execution) !void {
        try validateWord(self.docs, first, bits);
        if (bits == 0) return;
        const low = first + @as(u32, @intCast(@ctz(bits)));
        if (self.previous) |previous| if (previous >= low) return error.CorruptFile;
        var remaining = bits;
        while (self.dense == null and remaining != 0) {
            const doc = first + @as(u32, @intCast(@ctz(remaining)));
            try self.add(doc, execution);
            remaining &= remaining - 1;
        }
        if (remaining == 0) return;
        const count: u32 = @popCount(remaining);
        try execution.checkMany(count);
        presence_mod.mergeWord(u128, self.dense.?, first, remaining);
        self.count += count;
        self.previous = first + (127 - @as(u32, @clz(remaining)));
    }
    pub fn view(self: *const EligibilityBuilder) Eligibility {
        return .{ .docs = self.docs, .filter = if (self.dense) |bits| .{ .dense = bits } else .{ .sparse = self.ids.items } };
    }
};
pub const OwnedResult = struct {
    storage: std.heap.ArenaAllocator,
    hits: []const field_order_mod.Hit,
    vector_stats: Stats,
    requested_bytes: usize,
    pub fn deinit(self: *OwnedResult) void {
        self.storage.deinit();
        self.* = undefined;
    }
};
pub const Options = struct {
    /// Opt-in wall-clock phase observations; excluded from query semantics.
    measure_phases: bool = false,
    mode: Mode = .automatic,
    ef_search: u32 = 64,
    visit_limit: u32 = 10_000,
    exact_threshold: u32 = 256,
    /// Prefer exact search when the eligible original vectors fit this many bytes.
    /// Zero disables the byte-based rule; the document-count rule remains active.
    full_scan_threshold_bytes: usize = 10 * 1024 * 1024,
    max_workspace_bytes: usize = 64 * 1024 * 1024,
    /// Across all segments, navigation, final rescoring and exact fallback.
    max_distance_evaluations: u64 = std.math.maxInt(u64),
    /// Shared preparation/filter/scorer/graph checkpoints, independent of distances.
    max_work: usize = 100_000_000,
    cancelled: ?*const std.atomic.Value(bool) = null,
    /// Optional minimum vector similarity threshold (rejects hits with `score < min_score`).
    min_score: ?f32 = null,
    /// Optional per-query override for MUVERA multi-vector candidate rescore multiplier
    /// (`null` uses the field schema's `vector_index.muvera.rescore_multiplier`).
    rescore_multiplier: ?u16 = null,
    pub fn validate(self: Options) !void {
        if (self.ef_search == 0 or self.ef_search > 1_000_000 or self.visit_limit == 0 or self.max_workspace_bytes == 0) return error.InvalidQuery;
        if (self.min_score) |ms| if (!std.math.isFinite(ms)) return error.InvalidQuery;
        if (self.rescore_multiplier) |rm| if (rm == 0 or rm > 1000) return error.InvalidQuery;
    }
};
pub const Execution = struct {
    options: Options,
    evaluations: u64 = 0,
    pub fn check(self: *const Execution) !void {
        try self.checkMany(1);
    }
    /// Bounded membership/bitmap batches preserve successful work totals and
    /// reject the entire next batch before mutation if its budget cannot fit.
    pub fn checkMany(self: *const Execution, amount: usize) !void {
        try self.checkManyInScope(execution_mod.borrowCurrent(), amount);
    }
    /// Same-thread, callback-free consumption only. The caller must reborrow
    /// after a possible allocation; cancellation and parent budgets stay live.
    pub inline fn checkInScope(self: *const Execution, scope: ?*execution_mod.Scope) !void {
        try self.checkManyInScope(scope, 1);
    }
    pub inline fn checkManyInScope(self: *const Execution, scope: ?*execution_mod.Scope, amount: usize) !void {
        try execution_mod.chargeScope(scope, amount);
        try self.checkCancellation();
    }
    pub inline fn checkLocalWork(self: *const Execution, work: *execution_mod.LocalWork) !void {
        try self.checkManyLocalWork(work, 1);
    }
    pub inline fn checkManyLocalWork(self: *const Execution, work: *execution_mod.LocalWork, amount: usize) !void {
        try work.charge(amount);
        try self.checkCancellation();
    }
    inline fn checkCancellation(self: *const Execution) !void {
        if (self.options.cancelled) |flag| if (flag.load(.acquire)) return error.SearchCancelled;
    }
    pub fn evaluate(self: *Execution) !void {
        try self.evaluateInScope(execution_mod.borrowCurrent());
    }
    /// Uses the same live checks and evaluation order as the ordinary entry.
    /// This does not own the scope or extend its callback-free borrowing span.
    pub inline fn evaluateInScope(self: *Execution, scope: ?*execution_mod.Scope) !void {
        try self.checkInScope(scope);
        try self.accountEvaluation();
    }
    pub inline fn evaluateLocalWork(self: *Execution, work: *execution_mod.LocalWork) !void {
        try self.checkLocalWork(work);
        try self.accountEvaluation();
    }
    /// Same contract as evaluateLocalWork after the caller has established
    /// that neither cancellation source exists for its callback-free span.
    pub inline fn evaluateUncancelledLocalWork(self: *Execution, work: *execution_mod.LocalWork) !void {
        std.debug.assert(work.cancelled == null and self.options.cancelled == null);
        if (work.used >= work.limit) return error.QueryTooComplex;
        work.used += 1;
        try self.accountEvaluation();
    }
    /// Preserve the two-stage failure prefix of evaluateLocalWork followed by
    /// a caller work charge, while eliminating repeated cancellation probes
    /// after the callback-free span established that neither source exists.
    pub inline fn evaluateAndChargeUncancelledLocalWork(self: *Execution, work: *execution_mod.LocalWork, additional_work: usize) !void {
        std.debug.assert(work.cancelled == null and self.options.cancelled == null);
        if (work.used >= work.limit) return error.QueryTooComplex;
        work.used += 1;
        try self.accountEvaluation();
        if (additional_work > work.limit -| work.used) return error.QueryTooComplex;
        work.used += additional_work;
    }
    inline fn accountEvaluation(self: *Execution) !void {
        if (self.evaluations == self.options.max_distance_evaluations) return error.QueryTooComplex;
        self.evaluations += 1;
    }
};
test "vector local work preserves separate option cancellation after scope charging" {
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution_mod.Scope{ .cancelled = null, .max_work = 10, .local_only = true };
    var work = execution_mod.borrowLocalWork(&scope).?;
    const execution = Execution{ .options = .{ .cancelled = &cancelled } };
    try std.testing.expectError(error.SearchCancelled, execution.checkLocalWork(&work));
    work.finish();
    try std.testing.expectEqual(@as(usize, 1), scope.work.load(.monotonic));
    var ordinary = execution_mod.Scope{ .cancelled = null, .max_work = 10, .local_only = true };
    try std.testing.expectError(error.SearchCancelled, execution.checkInScope(&ordinary));
    try std.testing.expectEqual(ordinary.work.load(.monotonic), scope.work.load(.monotonic));
}

test "vector local evaluation preserves full heap distance work and cancel prefixes" {
    for ([_]usize{ 64, 65, 70, 200 }) |limit| for ([_]u64{ 64, 65, 70, 200 }) |distances| for ([_]?usize{ null, 2 }) |cancel_at| {
        const Record = struct { failure: ?anyerror, work: usize, evaluations: u64 };
        var records: [2]Record = undefined;
        for (0..2) |mode| {
            var cancelled = std.atomic.Value(bool).init(false);
            var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = limit, .work = .init(64), .local_only = true };
            var execution = Execution{ .options = .{ .cancelled = &cancelled, .max_distance_evaluations = distances }, .evaluations = 64 };
            var work = if (mode == 1) execution_mod.borrowLocalWork(&scope) else null;
            var failure: ?anyerror = null;
            for (0..20) |step| {
                if (cancel_at == step) cancelled.store(true, .release);
                const result = if (mode == 0) execution.evaluateInScope(&scope) else execution.evaluateLocalWork(&work.?);
                result catch |err| {
                    failure = err;
                    break;
                };
            }
            if (work) |*owned| owned.finish();
            records[mode] = .{ .failure = failure, .work = scope.work.load(.monotonic), .evaluations = execution.evaluations };
        }
        try std.testing.expectEqual(records[0].failure, records[1].failure);
        try std.testing.expectEqual(records[0].work, records[1].work);
        try std.testing.expectEqual(records[0].evaluations, records[1].evaluations);
    };
}

test "vector fused uncancelled pair work preserves failure prefixes" {
    for (0..3) |initial| for (0..9) |work_limit| for (0..4) |evaluation_limit| for (0..5) |additional| {
        const Record = struct { failure: ?anyerror, work: usize, evaluations: u64 };
        var records: [2]Record = undefined;
        for (0..2) |mode| {
            var scope = execution_mod.Scope{ .cancelled = null, .max_work = work_limit, .work = .init(initial), .local_only = true };
            var work = execution_mod.borrowLocalWork(&scope).?;
            var execution = Execution{ .options = .{ .max_distance_evaluations = evaluation_limit } };
            const failure: ?anyerror = if (mode == 0) ordinary: {
                execution.evaluateLocalWork(&work) catch |err| break :ordinary err;
                work.charge(additional) catch |err| break :ordinary err;
                break :ordinary null;
            } else fused: {
                execution.evaluateAndChargeUncancelledLocalWork(&work, additional) catch |err| break :fused err;
                break :fused null;
            };
            work.finish();
            records[mode] = .{ .failure = failure, .work = scope.work.load(.monotonic), .evaluations = execution.evaluations };
        }
        try std.testing.expectEqual(records[0].failure, records[1].failure);
        try std.testing.expectEqual(records[0].work, records[1].work);
        try std.testing.expectEqual(records[0].evaluations, records[1].evaluations);
    };
}

pub const PhaseTimings = struct {
    filter_ns: u64 = 0,
    ann_ns: u64 = 0,
    rescore_ns: u64 = 0,
    exact_ns: u64 = 0,
    delta_ns: u64 = 0,
};
pub const Stats = struct {
    /// Null unless explicitly requested; times include each phase's bookkeeping.
    timings: ?PhaseTimings = null,
    eligible_docs: u64 = 0,
    /// Exact matching filter docs accounted before vector presence. This is
    /// not a value-read count; zero for unfiltered snapshot views.
    eligibility_docs_tested: u64 = 0,
    /// Exact count of live (non-deleted) docs matching the filter across
    /// searched segments, independent of whether the vector field is present.
    live_filter_matches: u64 = 0,
    borrowed_eligibility_segments: u32 = 0,
    sparse_filter_segments: u32 = 0,
    dense_filter_segments: u32 = 0,
    predicate_filter_segments: u32 = 0,
    identity_filter_segments: u32 = 0,
    /// Actual predicate lookups, including rechecks during zero completion.
    predicate_docs_tested: u64 = 0,
    visited_nodes: u64 = 0,
    sparse_postings: u64 = 0,
    delta_vectors: u64 = 0,
    rescored_documents: u64 = 0,
    distance_evaluations: u64 = 0,
    ann_segments: u32 = 0,
    flat_segments: u32 = 0,
    exact_segments: u32 = 0,
    fallback_segments: u32 = 0,
    small_filter_segments: u32 = 0,
    cost_based_segments: u32 = 0,
    missing_graph_segments: u32 = 0,
    visit_limit_segments: u32 = 0,
    underfilled_segments: u32 = 0,
};
pub const Candidate = struct { doc: u32, score: f64 };
pub const bit = presence_mod.bit;
pub const setBit = presence_mod.set;
pub const maskBytes = presence_mod.maskBytes;
pub const Outcome = struct { candidates: []Candidate, evaluations: u64, limit_reached: bool, visited_nodes: u32 = 0 };

test "vector borrowed execution retains live nested budgets cancellation and evaluation order" {
    var option_cancelled = std.atomic.Value(bool).init(false);
    var execution = Execution{ .options = .{ .cancelled = &option_cancelled, .max_distance_evaluations = 1 } };
    try execution.checkInScope(null);
    try execution.evaluateInScope(null);
    try std.testing.expectError(error.QueryTooComplex, execution.evaluateInScope(null));
    option_cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, execution.evaluateInScope(null));
    try std.testing.expectEqual(@as(u64, 1), execution.evaluations);
    option_cancelled.store(false, .release);
    execution.evaluations = 0;

    var parent_cancelled = std.atomic.Value(bool).init(false);
    var parent = execution_mod.Scope{ .cancelled = &parent_cancelled, .max_work = 4, .local_only = true };
    parent.enter();
    defer parent.leave();
    var child = execution_mod.Scope{ .cancelled = null, .max_work = 3, .local_only = true };
    child.enter();
    defer child.leave();
    const borrowed = execution_mod.borrowCurrent();
    try execution.evaluateInScope(borrowed);
    try std.testing.expectError(error.QueryTooComplex, execution.evaluateInScope(borrowed));
    option_cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, execution.checkInScope(borrowed));
    try std.testing.expectEqual(@as(usize, 3), child.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 3), parent.work.load(.monotonic));
    option_cancelled.store(false, .release);
    try std.testing.expectError(error.QueryTooComplex, execution.checkInScope(borrowed));

    child.max_work = 5;
    parent_cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, execution.checkInScope(borrowed));
    try std.testing.expectEqual(@as(usize, 4), child.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 3), parent.work.load(.monotonic));
    parent_cancelled.store(false, .release);
    try std.testing.expect(execution_mod.current() == borrowed);
    try std.testing.expect(!child.local_only and !parent.local_only);
    try execution.checkInScope(borrowed);
    try std.testing.expectEqual(@as(usize, 5), child.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 4), parent.work.load(.monotonic));
    try std.testing.expectError(error.QueryTooComplex, execution.check());
    try std.testing.expectEqual(@as(u64, 1), execution.evaluations);
}

test "vector eligibility borrows snapshots and selects sparse or dense matching ids" {
    var execution = Execution{ .options = .{} };
    const borrowed = Eligibility{ .docs = 10, .present = &.{ 0b10101011, 3 }, .deleted = &.{ 2, 2 } };
    try borrowed.validate();
    var it = borrowed.iterator();
    for ([_]u32{ 0, 3, 5, 7, 8 }) |expected| try std.testing.expectEqual(@as(?u32, expected), try it.next(&execution));
    try std.testing.expectEqual(@as(?u32, null), try it.next(&execution));
    var sparse = EligibilityBuilder{ .allocator = std.testing.allocator, .docs = 1_000_000 };
    defer sparse.deinit();
    try sparse.add(2, &execution);
    try sparse.add(999_999, &execution);
    try std.testing.expect(sparse.view().filter == .sparse);
    try std.testing.expect(!sparse.view().contains(3));
    try std.testing.expect(sparse.view().contains(999_999));
    var dense = EligibilityBuilder{ .allocator = std.testing.allocator, .docs = 300 };
    defer dense.deinit();
    for ([_]u32{ 0, 7, 10, 99, 299 }) |doc| try dense.add(doc, &execution);
    try std.testing.expect(dense.view().filter == .dense);
    try std.testing.expectEqual(@as(u32, 5), dense.count);

    // Independent scalar membership is also the reference for conversion work
    // and cumulative arena reservations, including buffers retained on free.
    for ([_]u32{ 0, 1, 63, 64, 65, 255, 256, 257, 300, 513, 4097 }) |docs| {
        for ([_]u32{ 0, 1, 7, 63 }) |offset| {
            for ([_]u32{ 1, 7, 211 }) |stride| {
                var scalar_storage = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer scalar_storage.deinit();
                var mask_storage = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer mask_storage.deinit();
                var scalar_budget = query_memory_mod.Budget{ .backing = scalar_storage.allocator(), .max_bytes = 1024 * 1024 };
                var mask_budget = query_memory_mod.Budget{ .backing = mask_storage.allocator(), .max_bytes = 1024 * 1024 };
                var scalar_builder = EligibilityBuilder{ .allocator = scalar_budget.allocator(), .docs = docs };
                defer scalar_builder.deinit();
                var mask_builder = EligibilityBuilder{ .allocator = mask_budget.allocator(), .docs = docs };
                defer mask_builder.deinit();
                var scope = execution_mod.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true };
                scope.enter();
                defer scope.leave();
                for (0..docs) |id| if (id >= offset and id % stride == 0) try scalar_builder.add(@intCast(id), &execution);
                const scalar_work = scope.work.load(.monotonic);
                scope.work.store(0, .monotonic);
                var first = offset;
                while (first < docs) : (first += 128) {
                    var bits: u128 = 0;
                    for (first..@min(docs, first + 128)) |id| if (id % stride == 0) {
                        bits |= @as(u128, 1) << @intCast(id - first);
                    };
                    try mask_builder.addMask(first, bits, &execution);
                }
                try std.testing.expectEqual(scalar_work, scope.work.load(.monotonic));
                try std.testing.expectEqual(scalar_budget.requested, mask_budget.requested);
                try std.testing.expectEqual(scalar_builder.count, mask_builder.count);
                try std.testing.expectEqual(scalar_builder.dense != null, mask_builder.dense != null);
                var selected = mask_builder.view().iterator();
                scope.work.store(0, .monotonic);
                for (0..docs) |id| {
                    const expected = id >= offset and id % stride == 0;
                    try std.testing.expectEqual(expected, mask_builder.view().contains(@intCast(id)));
                    if (expected) try std.testing.expectEqual(@as(?u32, @intCast(id)), try selected.next(&execution));
                }
                try std.testing.expectEqual(@as(?u32, null), try selected.next(&execution));
                const iteration_work = if (mask_builder.dense != null) maskBytes(docs) else mask_builder.count;
                try std.testing.expectEqual(@as(usize, iteration_work), scope.work.load(.monotonic));
            }
        }
    }
    const Trial = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var control = Execution{ .options = .{} };
            var selection = EligibilityBuilder{ .allocator = allocator, .docs = 4097 };
            defer selection.deinit();
            try selection.addMask(7, std.math.maxInt(u128), &control);
            try selection.addMask(4090, 0b1111111, &control);
            try std.testing.expectEqual(@as(u32, 135), selection.count);
        }
    };
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Trial.run, .{});
    {
        var measured_storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer measured_storage.deinit();
        var measured = query_memory_mod.Budget{ .backing = measured_storage.allocator(), .max_bytes = 1024 * 1024 };
        try Trial.run(measured.allocator());
        for ([_]usize{ measured.requested, measured.requested - 1 }) |limit| {
            var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer storage.deinit();
            var budget = query_memory_mod.Budget{ .backing = storage.allocator(), .max_bytes = limit };
            if (limit == measured.requested) {
                try Trial.run(budget.allocator());
                try std.testing.expectEqual(measured.requested, budget.requested);
            } else {
                try std.testing.expectError(error.OutOfMemory, Trial.run(budget.allocator()));
                try std.testing.expect(budget.limited);
            }
        }
    }
    {
        var control = Execution{ .options = .{} };
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 201, .local_only = true };
        scope.enter();
        defer scope.leave();
        var selection = EligibilityBuilder{ .allocator = std.testing.allocator, .docs = 513 };
        defer selection.deinit();
        try selection.addMask(7, std.math.maxInt(u128), &control);
        // 128 accepted IDs + 65 bitmap bytes + eight converted sparse IDs.
        try std.testing.expectEqual(@as(usize, 201), scope.work.load(.monotonic));
        try std.testing.expectEqual(@as(u32, 128), selection.count);
        try std.testing.expectError(error.CorruptFile, selection.addMask(134, 3, &control));
        try std.testing.expectError(error.CorruptFile, selection.addMask(512, 3, &control));
        try std.testing.expectEqual(@as(u32, 128), selection.count);
        scope.work.store(0, .monotonic);
        scope.max_work = 200;
        var limited = EligibilityBuilder{ .allocator = std.testing.allocator, .docs = 513 };
        defer limited.deinit();
        try std.testing.expectError(error.QueryTooComplex, limited.addMask(7, std.math.maxInt(u128), &control));
        try std.testing.expect(scope.work.load(.monotonic) <= scope.max_work);
        var cancellation = std.atomic.Value(bool).init(true);
        control.options.cancelled = &cancellation;
        scope.work.store(0, .monotonic);
        try std.testing.expectError(error.SearchCancelled, selection.addMask(135, 1, &control));
        try std.testing.expectEqual(@as(u32, 128), selection.count);
    }
    var cancelled = std.atomic.Value(bool).init(true);
    execution.options.cancelled = &cancelled;
    try std.testing.expectError(error.SearchCancelled, sparse.add(3, &execution));
}

test "vector execution budget spans navigation fallback segments and hybrid" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "tag", .type = .string });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .l2 });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (0..12) |i| {
        const vector = [_]f32{ @floatFromInt(i), 0 };
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = if (i % 2 == 0) "keep" else "drop" }}, .vectors = &.{.{ .field_id = 1, .values = &vector }} });
        if (i == 5) try writer.flushSegment();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const filter: zs.search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "keep" } } };
    var owned = try reader.knnOwned(a, 1, &.{ 0, 0 }, 2, filter, .{ .mode = .exact }, 1024 * 1024);
    defer owned.deinit();
    try std.testing.expectEqual(@as(u32, 2), owned.hits[1].doc_id);
    try std.testing.expect(owned.requested_bytes > 0);
    const pattern_filter: zs.search.Query = .{ .root = .{ .multi_term = .{ .field = 0, .kind = .wildcard, .text = "ke*" } } };
    var pattern_owned = try reader.knnOwned(a, 1, &.{ 0, 0 }, 2, pattern_filter, .{ .mode = .exact }, 1024 * 1024);
    defer pattern_owned.deinit();
    try std.testing.expectEqualSlices(search_mod.Hit, owned.hits, pattern_owned.hits);
    try std.testing.expectError(error.QueryTooComplex, reader.knnOwned(a, 1, &.{ 0, 0 }, 2, pattern_filter, .{ .mode = .exact }, pattern_owned.requested_bytes - 1));
    try std.testing.expectError(error.QueryTooComplex, reader.knnOwned(a, 1, &.{ 0, 0 }, 2, null, .{}, 1));
    try std.testing.expectError(error.QueryTooComplex, reader.hybridOwned(a, filter, 1, &.{ 0, 0 }, 2, filter, .{}, 1));
    var owned_hybrid = try reader.hybridOwned(a, filter, 1, &.{ 0, 0 }, 2, filter, .{}, 1024 * 1024);
    defer owned_hybrid.deinit();
    try std.testing.expectEqual(owned.hits[0].doc_id, owned_hybrid.hits[0].doc_id);
    try std.testing.expectEqual(owned.hits[1].doc_id, owned_hybrid.hits[1].doc_id);
    var retained: OwnedResult = undefined;
    {
        var temporary = try zs.IndexReader.open(a, io, path);
        defer temporary.deinit();
        retained = try temporary.hybridOwned(a, filter, 1, &.{ 0, 0 }, 2, filter, .{}, 1024 * 1024);
    }
    defer retained.deinit();
    try std.testing.expectEqualSlices(search_mod.Hit, owned_hybrid.hits, retained.hits);
    const exact = try reader.knnSearch(alloc, 1, &.{ 0, 0 }, 2, filter, .{ .mode = .exact, .max_distance_evaluations = 6 });
    try std.testing.expectEqual(@as(u64, 6), exact.stats.eligibility_docs_tested);
    const unfiltered = try reader.knnSearch(alloc, 1, &.{ 0, 0 }, 2, null, .{ .mode = .exact });
    try std.testing.expectEqual(@as(u64, 0), unfiltered.stats.eligibility_docs_tested);
    try std.testing.expectEqual(@as(u32, 2), unfiltered.stats.borrowed_eligibility_segments);
    var values = try reader.vectorValuesOwned(a, .{ .segment_ord = 0, .doc_id = 2 }, 1);
    defer values.deinit();
    try std.testing.expectEqualSlices(f32, &.{ 2, 0 }, values.value.?.dense);
    try std.testing.expectEqual(@as(u64, 6), exact.stats.distance_evaluations);
    try std.testing.expectEqual(@as(u32, 0), exact.hits[0].doc_id);
    try std.testing.expectEqual(@as(u32, 2), exact.hits[1].doc_id);
    try std.testing.expectError(error.QueryTooComplex, reader.knnSearch(alloc, 1, &.{ 0, 0 }, 2, filter, .{ .mode = .exact, .max_distance_evaluations = 5 }));
    const fallback = try reader.knnSearch(alloc, 1, &.{ 0, 0 }, 2, filter, .{ .mode = .ann, .visit_limit = 1, .max_distance_evaluations = 8 });
    try std.testing.expectEqual(@as(u32, 2), fallback.stats.fallback_segments);
    try std.testing.expectEqual(@as(u64, 8), fallback.stats.distance_evaluations);
    try std.testing.expectEqualSlices(zs.search.Hit, exact.hits, fallback.hits);
    try std.testing.expectError(error.QueryTooComplex, reader.knnSearch(alloc, 1, &.{ 0, 0 }, 2, filter, .{ .mode = .ann, .visit_limit = 1, .max_distance_evaluations = 7 }));
    try std.testing.expectError(error.QueryTooComplex, reader.knnSearch(alloc, 1, &.{ 0, 0 }, 2, filter, .{ .mode = .ann, .max_distance_evaluations = 0 }));
    const ann_result = try reader.knnSearch(alloc, 1, &.{ 0, 0 }, 2, filter, .{ .mode = .ann });
    try std.testing.expect(ann_result.stats.distance_evaluations > 6);
    try std.testing.expectEqualSlices(zs.search.Hit, exact.hits, ann_result.hits);
    var prepared = try reader.prepare(a, filter);
    defer prepared.deinit();
    // Measure the real entry path through a shared caller scope, then replay
    // its exact work boundary. Each private entry must retain both budgets.
    const BoundedEntry = struct {
        const Kind = enum { knn, input, prepared_input, prepared_knn, hybrid, prepared_hybrid, owned };
        fn run(kind: Kind, r: *const reader_mod.IndexReader, allocator: std.mem.Allocator, raw: search_mod.Query, compiled: *const reader_mod.PreparedQuery, options: Options) !void {
            var storage = std.heap.ArenaAllocator.init(allocator);
            defer storage.deinit();
            const arena_allocator = storage.allocator();
            const hybrid_options = search_mod.HybridOptions{ .lexical_candidates = 2, .vector_candidates = 2, .vector_search = options };
            const count = switch (kind) {
                .knn => (try r.knnSearch(arena_allocator, 1, &.{ 0, 0 }, 2, raw, options)).hits.len,
                .input => (try r.vectorSearch(arena_allocator, 1, .{ .dense = &.{ 0, 0 } }, 2, raw, options)).hits.len,
                .prepared_input => (try r.vectorSearchPreparedWithScratch(arena_allocator, allocator, 1, .{ .dense = &.{ 0, 0 } }, 2, compiled, options)).hits.len,
                .prepared_knn => (try r.knnSearchPrepared(arena_allocator, 1, &.{ 0, 0 }, 2, compiled, options)).hits.len,
                .hybrid => (try r.hybridSearch(arena_allocator, raw, 1, &.{ 0, 0 }, 2, raw, hybrid_options)).hits.len,
                .prepared_hybrid => (try r.hybridSearchPrepared(arena_allocator, compiled, 1, &.{ 0, 0 }, 2, compiled, hybrid_options)).hits.len,
                .owned => owned_result: {
                    var result = try r.knnOwnedPrepared(allocator, 1, &.{ 0, 0 }, 2, compiled, options, 1024 * 1024);
                    defer result.deinit();
                    break :owned_result result.hits.len;
                },
            };
            try std.testing.expectEqual(@as(usize, 2), count);
        }
    };
    for ([_]search_mod.Query{ filter, .{ .root = .match_all }, .{ .root = .{ .exists = 0 } } }) |bounded_filter| {
        var bounded_prepared = try reader.prepare(a, bounded_filter);
        defer bounded_prepared.deinit();
        for (std.enums.values(BoundedEntry.Kind)) |entry| {
            for ([_]Mode{ .exact, .ann }) |mode| {
                var options = Options{ .mode = mode, .visit_limit = 1 };
                var manual = execution_mod.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize) };
                manual.enter();
                defer manual.leave();
                try BoundedEntry.run(entry, &reader, a, bounded_filter, &bounded_prepared, options);
                const work = manual.work.load(.monotonic);
                try std.testing.expect(work > 0);
                try std.testing.expect(execution_mod.borrowCurrent() == &manual);
                try std.testing.expect(!manual.local_only);
                manual.work.store(0, .monotonic);
                options.max_work = work;
                try BoundedEntry.run(entry, &reader, a, bounded_filter, &bounded_prepared, options);
                try std.testing.expectEqual(work, manual.work.load(.monotonic));
                manual.work.store(0, .monotonic);
                options.max_work = work - 1;
                try std.testing.expectError(error.QueryTooComplex, BoundedEntry.run(entry, &reader, a, bounded_filter, &bounded_prepared, options));
                try std.testing.expect(execution_mod.borrowCurrent() == &manual);
                manual.work.store(0, .monotonic);
                manual.max_work = work - 1;
                options.max_work = std.math.maxInt(usize);
                try std.testing.expectError(error.QueryTooComplex, BoundedEntry.run(entry, &reader, a, bounded_filter, &bounded_prepared, options));
                try std.testing.expect(execution_mod.borrowCurrent() == &manual);
                try std.testing.expect(manual.work.load(.monotonic) <= manual.max_work);
            }
        }
    }
    try std.testing.expectError(error.QueryTooComplex, reader.knnSearchPrepared(alloc, 1, &.{ 0, 0 }, 2, &prepared, .{ .mode = .exact, .max_distance_evaluations = 5 }));
    try std.testing.expectError(error.QueryTooComplex, reader.hybridSearch(alloc, filter, 1, &.{ 0, 0 }, 2, filter, .{ .vector_search = .{ .mode = .exact, .max_distance_evaluations = 5 } }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, reader.knnSearch(alloc, 1, &.{ 0, 0 }, 2, filter, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.SearchCancelled, reader.hybridSearch(alloc, filter, 1, &.{ 0, 0 }, 2, filter, .{ .vector_weight = 0, .vector_search = .{ .cancelled = &cancelled } }));
    {
        // The convenience exact APIs must obey the caller's request scope too,
        // including an unfiltered scan with no scorer checkpoints.
        var parent = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 1000 };
        parent.enter();
        defer parent.leave();
        try std.testing.expectError(error.SearchCancelled, reader.knn(alloc, 1, &.{ 0, 0 }, 2, null));
        try std.testing.expectError(error.SearchCancelled, reader.knnPrepared(alloc, 1, &.{ 0, 0 }, 2, null));
    }
    cancelled.store(false, .release);
    {
        var parent = execution_mod.Scope{ .cancelled = null, .max_work = 0 };
        parent.enter();
        defer parent.leave();
        try std.testing.expectError(error.QueryTooComplex, reader.knn(alloc, 1, &.{ 0, 0 }, 2, null));
        try std.testing.expectError(error.QueryTooComplex, reader.knnPrepared(alloc, 1, &.{ 0, 0 }, 2, null));
    }
    var control = Execution{ .options = .{ .cancelled = &cancelled } };
    try control.evaluate();
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, control.evaluate());
    try std.testing.expectEqual(@as(u64, 1), control.evaluations);
    _ = try writer.deleteExactTerm("tag", "drop");
    try writer.commit();
    try writer.optimize();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    const after = try merged.knnSearch(alloc, 1, &.{ 0, 0 }, 2, null, .{ .mode = .ann, .visit_limit = 1, .max_distance_evaluations = 7 });
    try std.testing.expectEqual(@as(u64, 7), after.stats.distance_evaluations);
    try std.testing.expectEqual(@as(u32, 1), after.stats.fallback_segments);
    const old = try reader.knnSearch(alloc, 1, &.{ 0, 0 }, 2, filter, .{ .mode = .ann, .visit_limit = 1, .max_distance_evaluations = 8 });
    try std.testing.expectEqualSlices(zs.search.Hit, exact.hits, old.hits);
}

fn matrixOracle(reader: *reader_mod.IndexReader, allocator: std.mem.Allocator, deletion_percent: usize, threshold: usize) !void {
    const zs = lib_mod;
    const search = zs.search;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const filter: search.Query = .{ .root = if (threshold == 0) .match_none else .{ .range = .{ .field = 1, .min = 0, .max = threshold - 1 } } };
    var expected: [128]search.Hit = undefined;
    var count: usize = 0;
    for (0..128) |id| {
        if (id % 11 == 0 or (id * 17) % 100 < deletion_percent or (id * 37) % 128 >= threshold) continue;
        const dx = @as(f64, @floatFromInt(id)) - 60.5;
        const dy = @as(f64, @floatFromInt(id % 5)) - 2;
        expected[count] = .{ .segment_ord = 0, .doc_id = @intCast(id), .score = @floatCast(1 / (1 + dx * dx + dy * dy)) };
        count += 1;
    }
    const Sort = struct {
        fn less(_: void, x: search.Hit, y: search.Hit) bool {
            return x.score > y.score or (x.score == y.score and x.doc_id < y.doc_id);
        }
    };
    std.mem.sort(search.Hit, expected[0..count], {}, Sort.less);
    var prepared = try reader.prepare(allocator, filter);
    defer prepared.deinit();
    for ([_]Options{
        .{ .mode = .exact },
        .{ .mode = .ann, .ef_search = 512, .visit_limit = 4096 },
        .{ .mode = .ann, .ef_search = 16, .visit_limit = 1 },
        .{ .mode = .automatic, .ef_search = 16, .exact_threshold = 8 },
    }, 0..) |option, mode| {
        const result = try reader.knnSearchPrepared(a, 3, &.{ 60.5, 2 }, 5, &prepared, option);
        try std.testing.expectEqual(@as(u64, @intCast(count)), result.stats.eligible_docs);
        try std.testing.expectEqual(@min(count, 5), result.hits.len);
        // Forced broad navigation and fallback must agree with independent distances.
        // automatic narrow ef is approximate: verify eligibility/order and measured recall.
        var recalled: usize = 0;
        var seen = @as([128]bool, @splat(false));
        var previous: ?search.Hit = null;
        for (result.hits, 0..) |hit, i| {
            const id: usize = @intCast(try reader.segments[hit.segment_ord].columnValue(0, hit.doc_id));
            try std.testing.expect(id < seen.len);
            try std.testing.expect(!seen[id]);
            seen[id] = true;
            try std.testing.expect(id % 11 != 0 and (id * 17) % 100 >= deletion_percent and (id * 37) % 128 < threshold);
            if (mode < 3 or result.stats.ann_segments == 0 or result.stats.fallback_segments == result.stats.ann_segments) {
                try std.testing.expectEqual(expected[i].doc_id, id);
                try std.testing.expectEqual(expected[i].score, hit.score);
            }
            for (expected[0..@min(count, 5)]) |oracle| if (oracle.doc_id == id) {
                recalled += 1;
            };
            if (previous) |p| try std.testing.expect(p.score >= hit.score);
            previous = hit;
        }
        // This deterministic small matrix is a regression fixture, not a large-scale claim.
        if (result.hits.len > 0) try std.testing.expect(recalled * 5 >= result.hits.len * 4);
    }
}

test "ANN selectivity deletion missing vectors merge and pinned snapshot independent matrix" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "id", .type = .u64 });
    _ = try schema.addField(.{ .name = "select", .type = .u64 });
    _ = try schema.addField(.{ .name = "dead", .type = .u64 });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .l2, .vector_index = .{ .hnsw = .{ .m = 4, .ef_construction = 32 } } });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (0..128) |id| {
        var id_bytes: [20]u8 = undefined;
        var select_bytes: [20]u8 = undefined;
        var dead_bytes: [20]u8 = undefined;
        const fields = [_]zs.schema.DocField{
            .{ .field_id = 0, .value = try std.fmt.bufPrint(&id_bytes, "{d}", .{id}) },
            .{ .field_id = 1, .value = try std.fmt.bufPrint(&select_bytes, "{d}", .{(id * 37) % 128}) },
            .{ .field_id = 2, .value = try std.fmt.bufPrint(&dead_bytes, "{d}", .{(id * 17) % 100}) },
        };
        const vector = [_]f32{ @floatFromInt(id), @floatFromInt(id % 5) };
        try writer.addEncodedDocument(.{ .fields = &fields, .vectors = if (id % 11 == 0) &.{} else &.{.{ .field_id = 3, .values = &vector }} });
        if (id == 63) try writer.flushSegment();
    }
    try writer.commit();
    var pinned = try zs.IndexReader.open(a, io, path);
    defer pinned.deinit();
    for ([_]usize{ 0, 1, 6, 32, 64, 128 }) |threshold| try matrixOracle(&pinned, a, 0, threshold);
    for ([_]usize{ 35, 75 }) |rate| {
        _ = try writer.deleteQuery(.{ .root = .{ .range = .{ .field = 2, .min = 0, .max = rate - 1 } } });
        try writer.commit();
        var current = try zs.IndexReader.open(a, io, path);
        defer current.deinit();
        for ([_]usize{ 0, 1, 6, 32, 64, 128 }) |threshold| try matrixOracle(&current, a, rate, threshold);
    }
    try writer.optimize();
    try writer.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    for ([_]usize{ 1, 6, 64, 128 }) |threshold| try matrixOracle(&merged, a, 75, threshold);
    try matrixOracle(&pinned, a, 0, 32);
    try zs.integrity.checkIndex(a, io, path);
}

test "owned prepared vector hybrid release segment scratch share filters and validate stale inputs" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "text", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .l2 });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (0..21) |id| {
        const vector = [_]f32{ @floatFromInt(id), 0 };
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = if (id % 4 == 0) "keep a" else "drop a a a" }}, .vectors = &.{.{ .field_id = 1, .values = &vector }} });
        if (id % 3 == 2) try writer.flushSegment();
    }
    try writer.commit();
    const filter: zs.search.Query = .{ .root = .{ .multi_term = .{ .field = 0, .kind = .wildcard, .text = "ke*" } } };
    const query: zs.search.Query = .{ .root = .{ .multi_term = .{ .field = 0, .kind = .fuzzy, .text = "a", .max_edits = 0, .rewrite = .top_terms_blended } } };
    var retained: OwnedResult = undefined;
    var held: OwnedResult = undefined;
    {
        var reader = try zs.IndexReader.open(a, io, path);
        defer reader.deinit();
        try std.testing.expectEqual(@as(usize, 7), reader.numSegments());
        var prepared_filter = try reader.prepare(a, filter);
        defer prepared_filter.deinit();
        var lexical = try reader.prepare(a, query);
        defer lexical.deinit();
        retained = try reader.knnOwnedPrepared(a, 1, &.{ 0, 0 }, 3, &prepared_filter, .{ .mode = .exact }, 1024 * 1024);
        errdefer retained.deinit();
        const options = zs.search.HybridOptions{ .lexical_candidates = 3, .vector_candidates = 3, .vector_search = .{ .mode = .exact } };
        held = try reader.hybridOwnedPrepared(a, &lexical, 1, &.{ 0, 0 }, 3, &prepared_filter, options, 1024 * 1024);
        errdefer held.deinit();
        var raw = try reader.hybridOwned(a, query, 1, &.{ 0, 0 }, 3, filter, options, 1024 * 1024);
        defer raw.deinit();
        try std.testing.expectEqualSlices(zs.search.Hit, raw.hits, held.hits);
        var active = std.atomic.Value(bool).init(false);
        for ([_]?*const std.atomic.Value(bool){ null, &active }) |cancelled_ptr| {
            var tracking = query_memory_mod.Budget{ .backing = a, .max_bytes = 1024 * 1024, .refund = true };
            var lexical_options = options;
            lexical_options.vector_weight = 0;
            lexical_options.vector_search.cancelled = cancelled_ptr;
            {
                var lexical_only = try reader.hybridOwned(tracking.allocator(), query, 1, &.{ 0, 0 }, 3, filter, lexical_options, 1024 * 1024);
                defer lexical_only.deinit();
                // Segment scorer/filter buffers are released while owned hits remain alive.
                try std.testing.expect(tracking.requested < tracking.peak_bytes);
                try std.testing.expectEqual(@as(usize, 3), lexical_only.hits.len);
                try std.testing.expectEqual(@as(u32, 0), lexical_only.hits[0].doc_id);
            }
            try std.testing.expectEqual(@as(usize, 0), tracking.requested);
        }
        try std.testing.expectEqual(@as(u32, 0), retained.hits[0].doc_id);
        try std.testing.expectEqual(@as(u32, 1), retained.hits[1].segment_ord);
        // Peak per-segment scratch fits the same global budget across seven segments.
        var tight = try reader.knnOwnedPrepared(a, 1, &.{ 0, 0 }, 3, &prepared_filter, .{ .mode = .exact }, retained.requested_bytes);
        defer tight.deinit();
        try std.testing.expectEqualSlices(zs.search.Hit, retained.hits, tight.hits);
        try std.testing.expectError(error.QueryTooComplex, reader.knnOwnedPrepared(a, 1, &.{ 0, 0 }, 3, &prepared_filter, .{ .mode = .exact }, retained.requested_bytes - 1));
        var cancelled = std.atomic.Value(bool).init(true);
        try std.testing.expectError(error.SearchCancelled, reader.hybridOwnedPrepared(a, &lexical, 1, &.{ 0, 0 }, 3, &prepared_filter, .{ .vector_search = .{ .cancelled = &cancelled } }, 1024 * 1024));
        const Failed = struct {
            fn run(allocator: std.mem.Allocator, r: *zs.IndexReader, lex: *const zs.reader.PreparedQuery, f: *const zs.reader.PreparedQuery) !void {
                var k = try r.knnOwnedPrepared(allocator, 1, &.{ 0, 0 }, 1, f, .{ .mode = .exact }, 1024 * 1024);
                defer k.deinit();
                var h = try r.hybridOwnedPrepared(allocator, lex, 1, &.{ 0, 0 }, 1, f, .{ .lexical_candidates = 1, .vector_candidates = 1, .vector_search = .{ .mode = .exact } }, 1024 * 1024);
                defer h.deinit();
            }
        };
        try allocation_test_mod.checkAllFailures(a, Failed.run, .{ &reader, &lexical, &prepared_filter });
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "new" }} });
        try writer.commit();
        try std.testing.expect(try reader.refresh());
        try std.testing.expectError(error.StalePreparedQuery, reader.knnOwnedPrepared(a, 1, &.{ 0, 0 }, 0, &prepared_filter, .{}, 1024 * 1024));
        try std.testing.expectError(error.StalePreparedQuery, reader.hybridOwnedPrepared(a, &lexical, 1, &.{ 0, 0 }, 0, &prepared_filter, .{}, 1024 * 1024));
    }
    defer retained.deinit();
    defer held.deinit();
    try std.testing.expectEqual(@as(usize, 3), retained.hits.len);
    try std.testing.expectEqual(@as(usize, 3), held.hits.len);
}

test "mapped vector eligibility composes local masks for contains and iteration" {
    const parent = Eligibility{ .docs = 4, .deleted = &.{0b0100} };
    // Child rows map to parent docs [2, 0, 3, 1]. Parent deletion removes row0.
    const map = [_]u8{ 2, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 1, 0, 0, 0 };
    const excluded = [_]u8{ 2, 0, 0, 0 };
    const cases = [_]struct { value: Eligibility, expected: []const u32 }{
        .{ .value = .{ .docs = 4 }, .expected = &.{ 1, 2, 3 } },
        .{ .value = .{ .docs = 4, .present = &.{0b1000} }, .expected = &.{3} },
        .{ .value = .{ .docs = 4, .deleted = &.{0b0010} }, .expected = &.{ 2, 3 } },
        .{ .value = .{ .docs = 4, .excluded = &excluded }, .expected = &.{ 1, 3 } },
        .{ .value = .{ .docs = 4, .filter = .{ .dense = &.{0b1010} } }, .expected = &.{ 1, 3 } },
        .{ .value = .{ .docs = 4, .filter = .{ .sparse = &.{ 1, 3 } } }, .expected = &.{ 1, 3 } },
        .{ .value = .{ .docs = 4, .present = &.{0b1111}, .deleted = &.{0b0010}, .excluded = &excluded, .filter = .{ .dense = &.{0b1010} } }, .expected = &.{3} },
    };
    var execution = Execution{ .options = .{} };
    for (cases) |case| {
        var eligible = case.value;
        eligible.mapped = .{ .parent = &parent, .docs = &map };
        try eligible.validate();
        for (0..5) |doc| try std.testing.expectEqual(std.mem.indexOfScalar(u32, case.expected, @intCast(doc)) != null, eligible.contains(@intCast(doc)));
        var expected_mask: u128 = 0;
        for (case.expected) |doc| expected_mask |= @as(u128, 1) << @intCast(doc);
        try std.testing.expectEqual(expected_mask, try eligible.mask(0, 15));
        try std.testing.expectEqual(expected_mask >> 1, try eligible.mask(1, 7));
        try std.testing.expectError(error.CorruptFile, eligible.mask(3, 3));
        var iterator = eligible.iterator();
        // The iterator owns its snapshot value. Its synchronous helpers must
        // borrow that value, not retain the constructor caller's address.
        eligible = .{ .docs = 0 };
        for (case.expected) |doc| try std.testing.expectEqual(@as(?u32, doc), try iterator.next(&execution));
        try std.testing.expectEqual(@as(?u32, null), try iterator.next(&execution));

        var snapshot = case.value;
        snapshot.mapped = .{ .parent = &parent, .docs = &map };
        var words = snapshot.iterator();
        var at: usize = 0;
        while (try words.snapshotWord(&execution)) |word| {
            var pending = word.bits;
            while (pending != 0) {
                const shift: u6 = @intCast(@ctz(pending));
                pending &= pending - 1;
                words.consumeThrough(shift);
                try std.testing.expectEqual(case.expected[at], word.first + @as(u32, shift));
                at += 1;
            }
            words.finishWord();
        }
        try std.testing.expectEqual(case.expected.len, at);
    }
}

test "snapshot membership words preserve raw iterator work failure prefixes and tails" {
    const docs = 130;
    const bytes = comptime maskBytes(docs);
    const present: [bytes]u8 = @splat(255);
    var deleted: [bytes]u8 = @splat(0);
    setBit(&deleted, 7);
    setBit(&deleted, 65);
    var parent_deleted: [bytes]u8 = @splat(0);
    setBit(&parent_deleted, 9);
    const parent = Eligibility{ .docs = docs, .deleted = &parent_deleted };
    var map: [docs * 4]u8 = undefined;
    for (0..docs) |doc| std.mem.writeInt(u32, map[doc * 4 ..][0..4], @intCast(doc), .little);
    const excluded = [_]u8{ 17, 0, 0, 0 };
    const sparse_ids = [_]u32{ 0, 1, 2, 63, 64, 65, 66, 127, 128, 129 };
    const cases = [_]Eligibility{
        .{ .docs = docs },
        .{ .docs = docs, .present = &present, .deleted = &deleted },
        .{ .docs = docs, .present = &present, .deleted = &deleted, .excluded = &excluded, .mapped = .{ .parent = &parent, .docs = &map }, .filter = .{ .dense = &present } },
        .{ .docs = docs, .present = &present, .deleted = &deleted, .excluded = &excluded, .mapped = .{ .parent = &parent, .docs = &map }, .filter = .{ .sparse = &sparse_ids } },
    };
    const Harness = struct {
        const RunState = struct { index: usize, pending: u64, evaluations: u64, work: usize, failure: ?anyerror };
        fn state(iterator: *const Eligibility.Iterator, execution: *const Execution, scope: *const execution_mod.Scope, failure: ?anyerror) RunState {
            return .{ .index = iterator.index, .pending = iterator.pending, .evaluations = execution.evaluations, .work = scope.work.load(.monotonic), .failure = failure };
        }
        fn run(eligible: Eligibility, limit: usize, work: usize, snapshot: bool) RunState {
            var scope = execution_mod.Scope{ .cancelled = null, .max_work = work, .local_only = true };
            scope.enter();
            defer scope.leave();
            var execution = Execution{ .options = .{ .max_distance_evaluations = limit } };
            var iterator = eligible.iterator();
            if (snapshot) {
                while (iterator.snapshotWord(&execution) catch |err| return state(&iterator, &execution, &scope, err)) |word| {
                    var pending = word.bits;
                    while (pending != 0) {
                        const shift: u6 = @intCast(@ctz(pending));
                        pending &= pending - 1;
                        iterator.consumeThrough(shift);
                        execution.evaluate() catch |err| return state(&iterator, &execution, &scope, err);
                    }
                    iterator.finishWord();
                }
            } else {
                while (iterator.next(&execution) catch |err| return state(&iterator, &execution, &scope, err)) |_| {
                    execution.evaluate() catch |err| return state(&iterator, &execution, &scope, err);
                }
            }
            return state(&iterator, &execution, &scope, null);
        }
    };
    for (cases) |eligible| {
        try eligible.validate();
        for ([_]usize{ 0, 1, 62, 63, 64, 127, 128, 129, 130 }) |limit| {
            for ([_]usize{ 7, 8, 9, 72, 147, std.math.maxInt(usize) }) |work| {
                const raw = Harness.run(eligible, limit, work, false);
                const snapshot = Harness.run(eligible, limit, work, true);
                try std.testing.expectEqual(raw.failure, snapshot.failure);
                try std.testing.expectEqual(raw.evaluations, snapshot.evaluations);
                try std.testing.expectEqual(raw.work, snapshot.work);
                try std.testing.expectEqual(raw.index, snapshot.index);
                // Successful scalar exhaustion may leave irrelevant padding
                // bits. On failure the exact unconsumed prefix must agree.
                if (raw.failure != null) try std.testing.expectEqual(raw.pending, snapshot.pending);
            }
        }
    }

    var execution = Execution{ .options = .{} };
    var iterator = cases[0].iterator();
    const first = (try iterator.snapshotWord(&execution)).?;
    const repeated = (try iterator.snapshotWord(&execution)).?;
    try std.testing.expectEqual(first.first, repeated.first);
    try std.testing.expectEqual(first.bits, repeated.bits);
    try std.testing.expectEqual(std.math.maxInt(u64), iterator.pending);
    iterator.consumeThrough(5);
    try std.testing.expectEqual(std.math.maxInt(u64) & ~@as(u64, 63), iterator.pending);
    try std.testing.expectEqual(@as(u32, 0), (try iterator.snapshotWord(&execution)).?.first);
}

test "ZS-362 PreparedScoringQuery rejects empty references and handles extreme/infinite fastSigmoid" {
    var execution = Execution{ .options = .{} };
    try std.testing.expectError(error.InvalidQuery, PreparedScoringQuery.prepare(std.testing.allocator, .{ .recommend_best_score = .{ .positives = &.{}, .negatives = &.{} } }, &execution));
    try std.testing.expectError(error.InvalidQuery, PreparedScoringQuery.prepare(std.testing.allocator, .{ .context = .{ .pairs = &.{} } }, &execution));

    const input: Input = .{ .dense = &.{1} };
    const pairs = [_]ContextPair{.{ .positive = input, .negative = input }};
    const ctx_q = try PreparedScoringQuery.prepare(std.testing.allocator, .{ .context = .{ .pairs = &pairs } }, &execution);
    const Sim = struct {
        vals: []const f32,
        fn similarityAt(self: @This(), i: usize) !f32 {
            return self.vals[i];
        }
    };
    // Huge opposite finite values overflow f32 subtraction; f64 path + fastSigmoid stays finite (-1).
    const ctx_score = try ctx_q.score(Sim{ .vals = &.{ -std.math.floatMax(f32), std.math.floatMax(f32) } });
    try std.testing.expect(std.math.isFinite(ctx_score));
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), ctx_score, 1e-6);

    // Infinite navigation similarity saturates fastSigmoid to +-1 instead of NaN.
    try std.testing.expectEqual(@as(f32, -1.0), fastSigmoid(-std.math.inf(f32)));
    try std.testing.expectEqual(@as(f32, 1.0), fastSigmoid(std.math.inf(f32)));
}
