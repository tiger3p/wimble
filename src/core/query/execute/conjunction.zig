//! Required-child alignment. Concrete term kernels retain their existing direct calls.
const scorer_api = @import("scorer.zig");
const term_mod = @import("term.zig");
const union_plan_mod = @import("union_plan.zig");
const stream_mod = @import("stream.zig");
const block_union_mod = @import("block_union.zig");
const execution_mod = @import("../../runtime/execution.zig");
const intersection_mod = @import("intersection.zig");

// Test-only module dependencies.
const test_postings_mod = @import("../../storage/postings.zig");
const test_deletions_mod = @import("../../storage/deletions.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

const TermScorer = term_mod.Scorer;
const UnionTermFunctions = union_plan_mod.UnionTermFunctions;
const score_window_width = @bitSizeOf(@FieldType(scorer_api.ScoreWindow, "bits"));

pub const Scorer = struct {
    allocator: Allocator = undefined,
    block_terms: ?[]const *TermScorer = null,
    lead: scorer_api.Scorer,
    others: []scorer_api.Scorer,
    window_score: ?*scorer_api.Scorer = null,
    current_doc: u32 = std.math.maxInt(u32),
    window_cache: ?scorer_api.ScoreWindow = null,
    filter_const_sum: f64 = 0,
    filter_const_count: u32 = 0,
    filter_has_nonzero: bool = false,

    pub fn create(arena: Allocator, scorers: []scorer_api.Scorer) !scorer_api.Scorer {
        return createOwned(arena, try arena.dupe(scorer_api.Scorer, scorers));
    }

    /// Consume request-owned handles; callers must not reuse their order/state.
    /// Borrowed inputs use create(), but compiler-owned arrays need no copy.
    pub fn createOwned(arena: Allocator, sorted: []scorer_api.Scorer) !scorer_api.Scorer {
        return createImpl(arena, sorted, .caller_handles);
    }

    /// Compiler proof: every native term leaf owns a distinct mutable iterator
    /// and decoding allocation, all from this segment's deletion snapshot.
    /// Array ownership alone (createOwned) does not
    /// prove this: public handles may alias contexts or caller decode buffers.
    pub fn createIndependentOwned(arena: Allocator, sorted: []scorer_api.Scorer) !scorer_api.Scorer {
        return createImpl(arena, sorted, .independent_cursors);
    }

    // Array ownership transfers handles, not proof of distinct mutable cursors.
    const CursorOwnership = enum { caller_handles, independent_cursors };

    fn createImpl(arena: Allocator, sorted: []scorer_api.Scorer, comptime ownership: CursorOwnership) !scorer_api.Scorer {
        const independent = ownership == .independent_cursors;
        std.debug.assert(sorted.len >= 1);
        // 리드 = 근사 df가 가장 작은 스코어러 (Lucene 교집합 표준) —
        // 순회 비용이 최희소어의 매치 수에 비례하게 된다.
        const Order = struct {
            fn lt(_: void, a: scorer_api.Scorer, b: scorer_api.Scorer) bool {
                return a.approx_df < b.approx_df;
            }
        };
        // Preserve equal-cost input order: it also determines floating-point
        // score accumulation. Small conjunctions need no block-sort scratch.
        if (sorted.len <= 16) {
            std.sort.insertion(scorer_api.Scorer, sorted, {}, Order.lt);
        } else {
            std.mem.sort(scorer_api.Scorer, sorted, {}, Order.lt);
        }
        // Cost-aware lead promotion: an unmaterialized lazy predicate (e.g. a
        // RangeScorer whose BKD tree has not been materialized into a bitmap)
        // is far more expensive to lead with than a native block_stream posting
        // list unless the predicate is ultra-selective (< 25% of the posting DF).
        if (independent and sorted.len >= 2 and !sorted[0].block_stream and (sorted[0].retainDocsFn != null or sorted[0].probeFn != null) and sorted[0].fixedScore() != null) {
            var best_stream: ?usize = null;
            for (sorted[1..], 1..) |child, idx| {
                if (child.specialization() != .generic and child.specialization() != .provider_term and child.block_stream and child.pure_score) {
                    best_stream = idx;
                    break;
                }
            }
            if (best_stream) |k| {
                const lazy_df: u64 = sorted[0].approx_df;
                const stream_df: u64 = sorted[k].approx_df;
                var rest_filterable = lazy_df * 4 >= stream_df;
                if (rest_filterable) {
                    for (sorted, 0..) |child, idx| {
                        if (idx == k) continue;
                        if ((child.retainDocsFn == null and child.probeFn == null) or child.fixedScore() == null) {
                            rest_filterable = false;
                            break;
                        }
                    }
                }
                if (rest_filterable) {
                    const promoted = sorted[k];
                    var j = k;
                    while (j > 0) : (j -= 1) sorted[j] = sorted[j - 1];
                    sorted[0] = promoted;
                }
            }
        }
        const cs = try arena.create(Scorer);
        cs.* = .{ .allocator = arena, .lead = sorted[0], .others = sorted[1..] };
        var direct = true;
        for (sorted) |child| direct = direct and child.specialization() == .term and child.native(TermScorer) != null;
        if (direct) {
            const terms = try arena.alloc(*TermScorer, sorted.len);
            for (sorted, terms) |child, *term| term.* = child.native(TermScorer).?;
            cs.block_terms = terms;
        }
        var pure_score = true;
        for (sorted) |sc| pure_score = pure_score and sc.pure_score;
        var membership = independent;
        for (sorted) |child| membership = membership and child.specialization() == .membership_term and child.native(TermScorer) != null;
        // Compiler-native nonnegative producers only: generic/public scores
        // may include -0, whose original +0 addition changes its bit pattern.
        var filtered = independent and cs.lead.specialization() != .generic and cs.lead.specialization() != .provider_term and cs.lead.block_stream and cs.lead.pure_score;
        var const_sum: f64 = 0;
        var const_count: u32 = 0;
        var has_nonzero_const = false;
        if (filtered) {
            for (cs.others) |child| {
                const fixed = child.fixedScore() orelse {
                    filtered = false;
                    break;
                };
                if ((child.retainDocsFn == null and child.probeFn == null) or !std.math.isFinite(fixed) or fixed < 0) {
                    filtered = false;
                    break;
                }
                if (fixed != 0) {
                    has_nonzero_const = true;
                    const_sum += @as(f64, fixed);
                    const_count += 1;
                }
            }
        }
        if (filtered) {
            cs.filter_const_sum = const_sum;
            cs.filter_const_count = const_count;
            cs.filter_has_nonzero = has_nonzero_const;
        }
        var filtered_window = independent;
        for (sorted, 0..) |child, index| {
            if (child.scoreFn != scorer_api.zeroScore) {
                if (!child.pure_score or child.windowFn == null or cs.window_score != null) {
                    filtered_window = false;
                    break;
                }
                cs.window_score = if (index == 0) &cs.lead else &cs.others[index - 1];
            } else if (!child.pure_score or (child.retainFn == null and child.windowFn == null and child.probeFn == null)) {
                filtered_window = false;
                break;
            }
        }
        // A bounded window adds fixed dispatch and merge work. One estimated
        // window did not amortize that setup; require two complete masks before
        // replacing the established scalar traversal.
        filtered_window = filtered_window and cs.window_score != null and cs.window_score.?.approx_df > 2 * score_window_width;
        if (!filtered_window) cs.window_score = null;
        return scorer_api.Scorer.initNative(cs, .conjunction, .{
            .approx_df = sorted[0].approx_df,
            .nextFn = Scorer.next,
            .advanceFn = Scorer.advance,
            .docFn = Scorer.doc,
            .scoreFn = Scorer.score,
            .boundFn = Scorer.bound,
            .streamFn = if (membership) Scorer.membershipStream else if (independent and direct and pure_score) Scorer.independentStream else if (filtered) Scorer.filteredStream else if (filtered_window) null else if (pure_score) Scorer.stream else null,
            .block_stream = pure_score and (cs.block_terms != null or filtered),
            .pure_score = pure_score,
            .windowFn = if (filtered_window) Scorer.filteredWindow else null,
        });
    }

    /// Align followers against the positioned lead. A probe answers membership
    /// through its child's contract; ordinary children seek through the same adapter.
    pub fn alignDocs(self: *Scorer, start_doc: u32) anyerror!bool {
        std.debug.assert(start_doc == self.lead.doc());
        var sources = AlignmentSources{ .owner = self };
        const matched = try intersection_mod.alignDocuments(&sources);
        self.current_doc = if (matched) self.lead.doc() else std.math.maxInt(u32);
        return matched;
    }

    fn advanceFromCache(self: *Scorer, cached: scorer_api.ScoreWindow, target: u32) anyerror!bool {
        if (target <= cached.end_doc) {
            const offset: u6 = @intCast(target - cached.first);
            const remaining = cached.bits & (@as(u64, std.math.maxInt(u64)) << offset);
            if (remaining != 0) {
                self.current_doc = cached.first + @as(u32, @intCast(@ctz(remaining)));
                return true;
            }
        }
        self.window_cache = null;
        const resume_target = if (target > cached.end_doc)
            target
        else
            std.math.add(u32, cached.end_doc, 1) catch {
                self.current_doc = std.math.maxInt(u32);
                return false;
            };
        if (!try self.lead.advance(resume_target)) {
            self.current_doc = std.math.maxInt(u32);
            return false;
        }
        return self.alignDocs(self.lead.doc());
    }

    pub fn next(ctx: *anyopaque) anyerror!bool {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        if (self.window_cache) |cached| {
            const next_target = std.math.add(u32, self.current_doc, 1) catch {
                self.window_cache = null;
                self.current_doc = std.math.maxInt(u32);
                return false;
            };
            return self.advanceFromCache(cached, next_target);
        }
        if (!try self.lead.next()) {
            self.current_doc = std.math.maxInt(u32);
            return false;
        }
        return self.alignDocs(self.lead.doc());
    }

    pub fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        if (self.current_doc != std.math.maxInt(u32) and target <= self.current_doc) return true;
        if (self.window_cache) |cached| return self.advanceFromCache(cached, target);
        if (!try self.lead.advance(target)) {
            self.current_doc = std.math.maxInt(u32);
            return false;
        }
        return self.alignDocs(self.lead.doc());
    }

    pub fn doc(ctx: *anyopaque) u32 {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        return self.current_doc;
    }

    pub fn score(ctx: *anyopaque) f32 {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        if (self.window_cache) |cached| return cached.scores[self.current_doc - cached.first];
        var s: f32 = self.lead.score();
        for (self.others) |*o| s += o.score();
        return s;
    }
    /// Parent has successfully positioned this conjunction. Children are
    /// borrowed synchronously; the visitor must not move the producer.
    pub fn visitCurrent(self: *Scorer, visitor: anytype) !void {
        try visitor.child(&self.lead);
        for (self.others) |*child| try visitor.child(child);
    }

    pub fn bound(ctx: *anyopaque) anyerror!?scorer_api.ScoreBound {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        if (self.window_cache) |cached| return .{ .score = cached.upper, .end_doc = cached.end_doc };
        var result = (try self.lead.bound()) orelse return null;
        for (self.others) |*child| {
            const window = (try child.bound()) orelse return null;
            result.score = scorer_api.ScoreBound.add(result.score, window.score);
            result.end_doc = @min(result.end_doc, window.end_doc);
            result.refresh_after = @min(result.refresh_after, window.refresh_after);
        }
        return result;
    }

    pub fn stream(context: *anyopaque, consumer: *stream_mod.Consumer) anyerror!void {
        const self: *Scorer = @ptrCast(@alignCast(context));
        if (self.block_terms) |terms| return block_union_mod.run(TermScorer, UnionTermFunctions, self.allocator, terms, @intCast(terms.len), consumer);
        var cursor = scorer_api.Scorer{ .ctx = context, .nextFn = next, .advanceFn = advance, .docFn = doc, .scoreFn = score, .boundFn = bound, .pure_score = true };
        return stream_mod.scalar(&cursor, consumer);
    }
    /// Selected only by the compiler-owned independent native-term constructor.
    fn independentStream(context: *anyopaque, consumer: *stream_mod.Consumer) anyerror!void {
        const self: *Scorer = @ptrCast(@alignCast(context));
        return block_union_mod.runIndependent(TermScorer, UnionTermFunctions, self.allocator, self.block_terms.?, consumer);
    }
    /// Compiler-owned constant-score predicates (0.0 filters or fixed-score
    /// ranges) may move their own state, but neither the lead's borrow nor its
    /// score payload. Public aliased handles stay scalar.
    fn filteredStream(context: *anyopaque, output: *stream_mod.Consumer) anyerror!void {
        const self: *Scorer = @ptrCast(@alignCast(context));
        var filter = FilterSink{ .owner = self, .output = output };
        const lead_threshold = if (output.complete)
            -std.math.inf(f32)
        else
            scorer_api.ScoreBound.subtractConstantSum(output.threshold, self.filter_const_sum, self.filter_const_count);
        var input = stream_mod.Consumer{ .context = &filter, .complete = output.complete, .threshold = lead_threshold, .consume_fn = FilterSink.consume, .score_demand = .selected };
        try self.lead.stream(&input);
    }

    fn filteredWindow(context: *anyopaque) anyerror!?scorer_api.ScoreWindow {
        const self: *Scorer = @ptrCast(@alignCast(context));
        if (self.current_doc == std.math.maxInt(u32)) return null;
        if (self.window_cache) |cached| return cached.suffix(self.current_doc);
        const score_source = self.window_score.?;
        var result = (try score_source.windowFn.?(score_source.ctx)) orelse return null;
        if (&self.lead != score_source)
            result.bits = try retainWindowMatches(&self.lead, result.first, result.end_doc, result.bits);
        if (result.bits != 0) {
            for (self.others) |*child| {
                if (child == score_source) continue;
                result.bits = try retainWindowMatches(child, result.first, result.end_doc, result.bits);
                if (result.bits == 0) break;
            }
        }
        result.upper = scorer_api.ScoreWindow.maximum(result.scores, result.bits);
        self.window_cache = result;
        return result;
    }

    /// Intersect one producer-owned address window with a monotonic +0 child.
    /// Window-capable predicates retain their own batching; scalar predicates
    /// use the same exact probe contract as ordinary conjunction alignment.
    fn retainWindowMatches(child: *scorer_api.Scorer, first: u32, end_doc: u32, source: u64) !u64 {
        if (child.retainFn) |retain| {
            try execution_mod.charge(@popCount(source));
            return retain(child.ctx, first, source);
        }
        var pending = source;
        var retained: u64 = 0;
        while (pending != 0) {
            const first_slot: u6 = @intCast(@ctz(pending));
            const target = first + @as(u32, first_slot);
            if (child.windowFn) |get_window| {
                if (!child.positioned or child.doc() < target) {
                    if (!try child.advance(target)) break;
                }
                const current = child.doc();
                if (current > end_doc) break;
                const borrowed = (try get_window(child.ctx)) orelse {
                    if (current == target) retained |= @as(u64, 1) << first_slot;
                    pending &= ~(@as(u64, 1) << first_slot);
                    continue;
                };
                if (borrowed.first > current or borrowed.end_doc < current) return error.CorruptFile;
                const through = @min(end_doc, borrowed.end_doc);
                const through_slot: u6 = @intCast(through - first);
                const through_mask: u64 = if (through_slot == 63) std.math.maxInt(u64) else (@as(u64, 1) << (through_slot + 1)) - 1;
                const processed = pending & through_mask;
                const matches = if (borrowed.first >= first)
                    borrowed.bits << @as(u6, @intCast(borrowed.first - first))
                else
                    borrowed.bits >> @as(u6, @intCast(first - borrowed.first));
                retained |= processed & matches;
                pending &= ~processed;
                continue;
            }
            try execution_mod.charge(1);
            if (try child.probeFn.?(child.ctx, target)) retained |= @as(u64, 1) << first_slot;
            pending &= ~(@as(u64, 1) << first_slot);
        }
        return retained;
    }
    /// Complete COUNT owns a borrowed lead block until every follower and the
    /// synchronous callback finish. Slots stay in the lead array; no doc copy,
    /// corpus bitmap, score buffer, or independently positioned row is needed.
    fn membershipStream(context: *anyopaque, consumer: *stream_mod.Consumer) anyerror!void {
        if (!consumer.complete or consumer.prepare_fn != null) return stream(context, consumer);
        const self: *Scorer = @ptrCast(@alignCast(context));
        const lead: *TermScorer = self.lead.native(TermScorer).?;
        errdefer {
            lead.it.failed = true;
            for (self.others) |child| {
                // createImpl checked every native type before selecting this
                // private callback. Its owned handles do not change afterward.
                const term: *TermScorer = @ptrCast(@alignCast(child.ctx));
                term.it.failed = true;
            }
        }
        // Match scalar stream's next() entry even for an already positioned
        // conjunction. Deletions of this shared snapshot are applied once below.
        var alive = try lead.it.nextDoc();
        while (alive) {
            const batch = try lead.it.borrowCurrentBlock();
            try execution_mod.charge(batch.docs.len);
            var live = stream_mod.fullMask(batch.docs.len);
            if (lead.del != null) for (batch.docs, 0..) |doc_id, slot| {
                if (lead.deleted(doc_id)) live &= ~(@as(stream_mod.Mask, 1) << @as(u7, @intCast(slot)));
            };
            var exhausted = false;
            for (self.others) |child| {
                if (live == 0) break;
                try execution_mod.charge(1);
                // Same constructor proof; do not repeat it per posting block.
                const term: *TermScorer = @ptrCast(@alignCast(child.ctx));
                if (!try intersection_mod.retainBlockCandidates(&term.it, batch.docs, &live)) exhausted = true;
            }
            // live contains slot bits, never document-address bits. Visits and
            // deletion filtering are complete, so consume must not repeat them.
            try consumer.consume(.{ .docs = batch.docs, .live = live, .score_context = lead, .score_fn = TermScorer.membershipBatchScore });
            if (exhausted) {
                lead.it.markExhausted();
                return;
            }
            alive = try lead.it.finishCurrentBlock();
        }
    }

    /// Borrow adapters own no cursor state. Alignment moves the existing
    /// children; filtering keeps the lead block fixed through output consumption.
    const AlignmentSources = struct {
        owner: *Scorer,
        fn cursor(self_: *@This(), ordinal: usize) *scorer_api.Scorer {
            return if (ordinal == 0) &self_.owner.lead else &self_.owner.others[ordinal - 1];
        }
        pub fn count(self_: *@This()) usize {
            return 1 + self_.owner.others.len;
        }
        pub fn document(self_: *@This(), ordinal: usize) u32 {
            return self_.cursor(ordinal).doc();
        }
        pub fn seek(self_: *@This(), ordinal: usize, target: u32) !bool {
            return self_.cursor(ordinal).advance(target);
        }
        pub fn nextLead(self_: *@This()) !bool {
            return self_.owner.lead.next();
        }
        pub fn probe(self_: *@This(), ordinal: usize, target: u32) !?bool {
            const child = self_.cursor(ordinal);
            if (child.probeFn) |check| {
                try execution_mod.charge(1);
                return try check(child.ctx, target);
            }
            return null;
        }
    };

    const FilterSink = struct {
        owner: *Scorer,
        output: *stream_mod.Consumer,
        fn consume(ctx: *anyopaque, source: stream_mod.Block) anyerror!stream_mod.Outcome {
            const filter: *@This() = @ptrCast(@alignCast(ctx));
            var block = source;
            for (filter.owner.others) |*child| {
                try child.retainDocs(source.docs, &block.live);
                if (block.live == 0) break;
            }
            if (block.live != 0) {
                if (!filter.owner.filter_has_nonzero) {
                    // Predicates contribute +0: forward the borrowed block with zero copy.
                    try filter.output.consume(block);
                } else {
                    const Added = struct {
                        source: stream_mod.Block,
                        others: []const scorer_api.Scorer,
                        fn score(c: *anyopaque, slot: usize) anyerror!f32 {
                            const self: *@This() = @ptrCast(@alignCast(c));
                            var s = try self.source.score(slot);
                            for (self.others) |child| s += child.fixedScore().?;
                            return s;
                        }
                        fn scoreBatch(c: *anyopaque, mask: stream_mod.Mask, out: []f32) anyerror!void {
                            const self: *@This() = @ptrCast(@alignCast(c));
                            if (self.source.values) |vals| {
                                var live = mask;
                                while (live != 0) {
                                    const slot: usize = @ctz(live);
                                    live &= live - 1;
                                    var s = vals[slot];
                                    for (self.others) |child| s += child.fixedScore().?;
                                    out[slot] = s;
                                }
                            } else if (self.source.score_batch_fn) |batch_fn| {
                                try batch_fn(self.source.score_context, mask, out);
                                var live = mask;
                                while (live != 0) {
                                    const slot: usize = @ctz(live);
                                    live &= live - 1;
                                    var s = out[slot];
                                    for (self.others) |child| s += child.fixedScore().?;
                                    out[slot] = s;
                                }
                            } else {
                                var live = mask;
                                while (live != 0) {
                                    const slot: usize = @ctz(live);
                                    live &= live - 1;
                                    var s = try self.source.score(slot);
                                    for (self.others) |child| s += child.fixedScore().?;
                                    out[slot] = s;
                                }
                            }
                        }
                    };
                    var added = Added{ .source = block, .others = filter.owner.others };
                    try filter.output.consume(.{
                        .docs = block.docs,
                        .live = block.live,
                        .values = null,
                        .score_context = &added,
                        .score_fn = Added.score,
                        .score_batch_fn = Added.scoreBatch,
                    });
                }
            }
            return .{
                .threshold = scorer_api.ScoreBound.subtractConstantSum(filter.output.threshold, filter.owner.filter_const_sum, filter.owner.filter_const_count),
            };
        }
    };
};

const SurvivorBatchTest = struct {
    fn term(a: Allocator, docs: []const u32, del: ?*const test_deletions_mod.DelBitmap) !*TermScorer {
        const frequencies = try a.alloc(u32, docs.len);
        @memset(frequencies, 1);
        var bytes: std.ArrayList(u8) = .empty;
        var positions: std.ArrayList(u8) = .empty;
        const offset = try @import("../../testing/postings.zig").appendPostings(&bytes, &positions, a, docs, frequencies, &.{}, false);
        const result = try a.create(TermScorer);
        result.* = .{
            .it = try test_postings_mod.PostingsIterator.initMembership(a, bytes.items, positions.items, offset, false),
            .scoring = .{ .idf = 1, .avgdl = 1 },
            .norms = &.{},
            .del = del,
        };
        return result;
    }

    /// Same immutable posting list, freshly initialized mutable cursor and buffer.
    fn duplicate(a: Allocator, source: *const TermScorer) !*TermScorer {
        const result = try a.create(TermScorer);
        result.* = .{
            .it = try test_postings_mod.PostingsIterator.initMembership(a, source.it.image, source.it.positions_image, source.it.base, false),
            .scoring = .{ .idf = 1, .avgdl = 1 },
            .norms = &.{},
            .del = source.del,
        };
        return result;
    }

    /// Deliberately independent of posting navigation and intersection helpers.
    fn oracle(a: Allocator, sets: []const []const u32, del: ?*const test_deletions_mod.DelBitmap) ![]const u32 {
        var expected: std.ArrayList(u32) = .empty;
        for (sets[0]) |doc_id| {
            if (del) |deleted| if (deleted.isDeleted(doc_id)) continue;
            var present = true;
            for (sets[1..]) |set| present = present and std.mem.indexOfScalar(u32, set, doc_id) != null;
            if (present) try expected.append(a, doc_id);
        }
        return expected.items;
    }

    const Sink = struct {
        lead: *TermScorer,
        expected: []const u32,
        borrowed: bool = true,
        fail: bool = false,
        cancel: ?*std.atomic.Value(bool) = null,
        calls: usize = 0,
        seen: usize = 0,

        fn consume(context: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
            const self: *@This() = @ptrCast(@alignCast(context));
            const before_doc = self.lead.it.doc();
            const before_block = self.lead.it.block_loaded;
            const before_slot = self.lead.it.block_i;
            if (self.borrowed) {
                try std.testing.expectEqual(@intFromPtr(self.lead.it.docs_buf[before_slot..].ptr), @intFromPtr(block.docs.ptr));
                try std.testing.expectEqual(self.lead.it.block_n - before_slot, block.docs.len);
                try std.testing.expect(block.values == null);
                try std.testing.expect(block.visit_fn == null);
            } else {
                try std.testing.expectEqual(@as(usize, 1), block.docs.len);
            }
            var expected_mask: stream_mod.Mask = 0;
            for (block.docs, 0..) |doc_id, slot| {
                if (std.mem.indexOfScalar(u32, self.expected, doc_id) != null)
                    expected_mask |= @as(stream_mod.Mask, 1) << @as(u7, @intCast(slot));
                try std.testing.expectEqual(@as(f32, 0), try block.score(slot));
            }
            try std.testing.expectEqual(expected_mask, block.live);
            try std.testing.expectEqual(block.live, try block.visit(0, block.docs.len));
            var live = block.live;
            while (live != 0) {
                const slot: usize = @ctz(live);
                try std.testing.expect(self.seen < self.expected.len);
                try std.testing.expectEqual(self.expected[self.seen], block.docs[slot]);
                self.seen += 1;
                live &= live - 1;
            }
            try std.testing.expectEqual(before_doc, self.lead.it.doc());
            try std.testing.expectEqual(before_block, self.lead.it.block_loaded);
            try std.testing.expectEqual(before_slot, self.lead.it.block_i);
            self.calls += 1;
            if (self.fail) return error.TestConsumerFailure;
            if (self.cancel) |flag| flag.store(true, .release);
            return .{};
        }
    };

    fn expectPoisoned(terms: []const *TermScorer) !void {
        for (terms) |source| {
            try std.testing.expect(source.it.failed);
            try std.testing.expectError(error.CorruptFile, source.it.nextDoc());
            try std.testing.expectError(error.CorruptFile, source.it.advance(0));
            try std.testing.expectError(error.CorruptFile, source.it.borrowCurrentBlock());
        }
    }
};

test "zero filter conjunction streams only independent native borrows and propagates callback failures" {
    const Predicate = struct {
        current: u32 = 0,
        fn next(_: *anyopaque) anyerror!bool {
            return false;
        }
        fn advance(_: *anyopaque, _: u32) anyerror!bool {
            return false;
        }
        fn doc(ctx: *anyopaque) u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.current;
        }
        fn probe(ctx: *anyopaque, target: u32) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.current = target;
            return target % 7 == 2;
        }
    };
    const Mode = enum { public, independent, threshold, complete, membership, fail, cancel, budget };
    for ([_]Mode{ .public, .independent, .threshold, .complete, .membership, .fail, .cancel, .budget }) |mode| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var docs: [259]u32 = undefined;
        for (&docs, 0..) |*d, i| d.* = @intCast(i);
        var freqs: [259]u32 = undefined;
        for (&freqs, 0..) |*f, i| f.* = @intCast(i % 5 + 1);
        var bytes: std.ArrayList(u8) = .empty;
        var positions: std.ArrayList(u8) = .empty;
        const off = try @import("../../testing/postings.zig").appendPostings(&bytes, &positions, a, &docs, &freqs, &.{}, false);
        const lead = try a.create(TermScorer);
        lead.* = .{
            .it = try test_postings_mod.PostingsIterator.init(a, bytes.items, positions.items, off, false),
            .scoring = .{ .idf = 1, .avgdl = 1, .similarity = .{ .k1 = 1, .b = 0 } },
            .norms = &.{},
            .del = null,
        };
        lead.it.doc_limit = docs.len;
        lead.bm25 = @TypeOf(lead.bm25).init(&lead.scoring).?;
        var predicate = Predicate{};
        const children = try a.dupe(scorer_api.Scorer, &.{ (if (mode == .membership) lead.handle(259, false) else lead.handle(259, true)), .{ .ctx = &predicate, .approx_df = 1000, .nextFn = Predicate.next, .advanceFn = Predicate.advance, .docFn = Predicate.doc, .scoreFn = scorer_api.zeroScore, .probeFn = Predicate.probe, .pure_score = true } });
        var scorer = if (mode == .public) try Scorer.createOwned(a, children) else try Scorer.createIndependentOwned(a, children);
        try std.testing.expectEqual(mode != .public, scorer.block_stream);
        const Sink = struct {
            lead: *TermScorer,
            independent: bool,
            scoring: bool,
            seen: u32 = 0,
            fail: bool,
            threshold: bool,
            cancel: ?*std.atomic.Value(bool),
            fn consume(ctx: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const before = self.lead.it.block_i;
                if (self.independent) try std.testing.expectEqual(@intFromPtr(self.lead.it.docs_buf.ptr), @intFromPtr(block.docs.ptr));
                try std.testing.expect(block.visit_fn == null);
                var live = block.live;
                while (live != 0) {
                    const slot: usize = @ctz(live);
                    try std.testing.expectEqual(2 + self.seen * 7, block.docs[slot]);
                    const frequency: f32 = @floatFromInt(block.docs[slot] % 5 + 1);
                    const expected = if (self.scoring) (frequency * 2) / (frequency + 1) else 0;
                    try std.testing.expectEqual(expected, try block.score(slot));
                    self.seen += 1;
                    live &= live - 1;
                }
                try std.testing.expectEqual(before, self.lead.it.block_i);
                if (self.fail) return error.TestConsumerFailure;
                if (self.cancel) |flag| flag.store(true, .release);
                return .{ .threshold = if (self.threshold) 3 else -std.math.inf(f32) };
            }
        };
        var flag = std.atomic.Value(bool).init(false);
        var scope = execution_mod.Scope{ .cancelled = &flag, .max_work = if (mode == .budget) 0 else std.math.maxInt(usize) };
        scope.enter();
        defer scope.leave();
        var sink = Sink{ .lead = lead, .independent = mode != .public, .scoring = mode != .membership, .fail = mode == .fail, .threshold = mode == .threshold or mode == .complete, .cancel = if (mode == .cancel) &flag else null };
        var consumer = stream_mod.Consumer{ .context = &sink, .complete = mode == .complete or mode == .membership, .consume_fn = Sink.consume };
        switch (mode) {
            .budget => try std.testing.expectError(error.QueryTooComplex, scorer.stream(&consumer)),
            .fail => try std.testing.expectError(error.TestConsumerFailure, scorer.stream(&consumer)),
            .cancel => try std.testing.expectError(error.SearchCancelled, scorer.stream(&consumer)),
            else => {
                try scorer.stream(&consumer);
                try std.testing.expectEqual(if (mode == .threshold) @as(u32, 18) else 37, sink.seen);
            },
        }
    }
}

test "bounded successor preserves all lengths exact stops overshoots and unread positions" {
    // Even source IDs give an independent arithmetic membership and position
    // oracle. Every physical length exercises both halves and truncated tails.
    for (1..129) |length| {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const a = memory.allocator();
        const docs = try a.alloc(u32, length);
        for (docs, 0..) |*doc, slot| doc.* = @intCast(slot * 2);
        for (0..length * 2 - 1) |wanted| {
            const term = try SurvivorBatchTest.term(a, docs, null);
            try std.testing.expect(try term.it.nextDoc());
            var live: u128 = 1;
            const candidate = [_]u32{@intCast(wanted)};
            const matches = wanted % 2 == 0;
            const stopping_slot = (wanted + 1) / 2;
            const consumed = stopping_slot + @intFromBool(matches);
            var scope = execution_mod.Scope{ .cancelled = null, .max_work = consumed + 2 };
            scope.enter();
            defer scope.leave();
            try std.testing.expect(try intersection_mod.retainBlockCandidates(&term.it, &candidate, &live));
            try std.testing.expectEqual(@as(u128, @intFromBool(matches)), live);
            try std.testing.expectEqual(consumed + 2, scope.work.load(.monotonic));
            // A probed upper half remains unconsumed beyond the exact stop.
            const retained = @min(consumed, length - 1);
            try std.testing.expectEqual(retained, term.it.block_i);
            try std.testing.expectEqual(@as(u32, @intCast(retained * 2)), term.it.doc());
            try std.testing.expectEqual(@as(i32, 0), term.it.block_loaded);
            try std.testing.expect(!term.it.exhausted);
        }
    }
}

test "survivor batch mask word crossing keeps one physical borrow and exact prefix work" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var docs: [128]u32 = undefined;
    for (&docs, 0..) |*doc, slot| doc.* = @intCast(slot);
    for ([_]usize{ 63, 64, 65, 96, 128 }) |length| {
        const low_slot = @min(length - 1, 63);
        const masks = [_]u128{
            0,
            @as(u128, 1) << @as(u7, @intCast(low_slot)),
            @as(u128, 1) << @as(u7, @intCast(length - 1)),
            stream_mod.fullMask(length),
        };
        for (masks) |mask| {
            const term = try SurvivorBatchTest.term(a, docs[0..length], null);
            try std.testing.expect(try term.it.nextDoc());
            var live = mask;
            const consumed: usize = if (mask == 0) 0 else 128 - @as(usize, @clz(mask));
            const work = if (mask == 0) 0 else consumed + 2;
            var scope = execution_mod.Scope{ .cancelled = null, .max_work = work };
            scope.enter();
            defer scope.leave();
            try std.testing.expect(try intersection_mod.retainBlockCandidates(&term.it, docs[0..length], &live));
            try std.testing.expectEqual(mask, live);
            try std.testing.expectEqual(work, scope.work.load(.monotonic));
            try std.testing.expectEqual(@min(consumed, length - 1), term.it.block_i);
            try std.testing.expectEqual(@as(i32, 0), term.it.block_loaded);
            try std.testing.expect(!term.it.exhausted);
        }
    }
    // EOF in the upper word must keep the lower word and its first upper hit.
    const term = try SurvivorBatchTest.term(a, docs[0..65], null);
    try std.testing.expect(try term.it.nextDoc());
    var live = stream_mod.fullMask(docs.len);
    try std.testing.expect(!try intersection_mod.retainBlockCandidates(&term.it, &docs, &live));
    try std.testing.expectEqual(stream_mod.fullMask(65), live);
    try std.testing.expect(term.it.exhausted);
}

test "fixed candidate scan retains overshoot across long gaps block ends and an unread tail" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const lead_docs = [_]u32{ 0, 127, 128, 255, 256, 300, 512 };
    var follower_docs: std.ArrayList(u32) = .empty;
    for (0..514) |doc_id| {
        if (doc_id != 255) try follower_docs.append(a, @intCast(doc_id));
    }
    const lead = try SurvivorBatchTest.term(a, &lead_docs, null);
    const follower = try SurvivorBatchTest.term(a, follower_docs.items, null);
    var handles = [_]scorer_api.Scorer{ lead.handle(lead_docs.len, false), follower.handle(@intCast(follower_docs.items.len), false) };
    var result = try Scorer.createIndependentOwned(a, &handles);
    const expected = try SurvivorBatchTest.oracle(a, &.{ &lead_docs, follower_docs.items }, null);
    try std.testing.expectEqualSlices(u32, &.{ 0, 127, 128, 256, 300, 512 }, expected);
    var sink = SurvivorBatchTest.Sink{ .lead = lead, .expected = expected };
    var consumer = stream_mod.Consumer{ .context = &sink, .complete = true, .consume_fn = SurvivorBatchTest.Sink.consume };
    try result.stream(&consumer);
    try std.testing.expectEqual(expected.len, sink.seen);
    try std.testing.expectEqual(@as(i32, 3), follower.it.block_loaded);
    try std.testing.expectEqual(@as(u32, 512), follower.it.doc());
    try std.testing.expect(!follower.it.exhausted);
    try std.testing.expect(!try result.next());
}

test "survivor batch conjunction public constructors keep aliased handles and decode buffers generic" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const docs = [_]u32{ 2, 9, 17, 40, 91, 140 };
    for ([_]bool{ false, true }) |owned| {
        for ([_]bool{ false, true }) |shared_buffer| {
            const first = try SurvivorBatchTest.term(a, &docs, null);
            var second = first;
            if (shared_buffer) {
                second = try SurvivorBatchTest.duplicate(a, first);
                const decode = try a.alloc(u32, docs.len);
                first.it = try test_postings_mod.PostingsIterator.initMembershipWithDecodeBuffer(a, first.it.image, &.{}, first.it.base, false, decode);
                second.it = try test_postings_mod.PostingsIterator.initMembershipWithDecodeBuffer(a, second.it.image, &.{}, second.it.base, false, decode);
            }
            var handles = [_]scorer_api.Scorer{ first.handle(docs.len, false), second.handle(docs.len, false) };
            const result = if (owned) try Scorer.createOwned(a, &handles) else try Scorer.create(a, &handles);
            try std.testing.expect(result.streamFn.? == &Scorer.stream);
            try std.testing.expect(result.streamFn.? != &Scorer.membershipStream);
        }
    }
    // Public array ownership does not establish a common deletion snapshot.
    var left_del = try test_deletions_mod.DelBitmap.init(a, 141);
    var right_del = try test_deletions_mod.DelBitmap.init(a, 141);
    const left = try SurvivorBatchTest.term(a, &docs, &left_del);
    const right = try SurvivorBatchTest.term(a, &docs, &right_del);
    var handles = [_]scorer_api.Scorer{ left.handle(docs.len, false), right.handle(docs.len, false) };
    const result = try Scorer.createOwned(a, &handles);
    try std.testing.expect(result.streamFn.? == &Scorer.stream);
}

test "survivor batch conjunction borrows source slots with equal DF arbitrary arity and independent duplicate terms" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const count = 259;
    var deleted = try test_deletions_mod.DelBitmap.init(a, count * 7 + 5);
    for ([_]u32{ 3, 127 * 7 + 3, 258 * 7 + 3 }) |doc_id| deleted.deleteDoc(doc_id);
    for ([_]usize{ 1, 2, 3, 5, 17 }) |arity| {
        const sets = try a.alloc([]const u32, arity);
        const terms = try a.alloc(*TermScorer, arity);
        const handles = try a.alloc(scorer_api.Scorer, arity);
        for (terms, handles, 0..) |*source, *handle, ordinal| {
            if (arity >= 3 and ordinal == arity - 1) {
                sets[ordinal] = sets[1];
                source.* = try SurvivorBatchTest.duplicate(a, terms[1]);
                try std.testing.expect(source.* != terms[1]);
                try std.testing.expectEqual(@intFromPtr(terms[1].it.image.ptr), @intFromPtr(source.*.it.image.ptr));
            } else {
                const docs = try a.alloc(u32, count);
                for (docs, 0..) |*doc_id, slot| doc_id.* = @intCast(slot * 7 + 3 + @intFromBool(ordinal != 0 and slot % (ordinal + 3) == ordinal));
                sets[ordinal] = docs;
                source.* = try SurvivorBatchTest.term(a, docs, &deleted);
            }
            handle.* = source.*.handle(count, false);
        }
        const expected = try SurvivorBatchTest.oracle(a, sets, &deleted);
        var result = try Scorer.createIndependentOwned(a, handles);
        try std.testing.expect(result.streamFn.? == &Scorer.membershipStream);
        const owner: *Scorer = result.native(Scorer).?;
        try std.testing.expectEqual(@intFromPtr(owner.lead.ctx), @intFromPtr(terms[0]));
        for (owner.others, terms[1..]) |child, source| try std.testing.expectEqual(@intFromPtr(child.ctx), @intFromPtr(source));
        var sink = SurvivorBatchTest.Sink{ .lead = terms[0], .expected = expected };
        var consumer = stream_mod.Consumer{ .context = &sink, .complete = true, .consume_fn = SurvivorBatchTest.Sink.consume };
        try result.stream(&consumer);
        try std.testing.expectEqual(expected.len, sink.seen);
        try std.testing.expect(sink.calls > 0);
        if (arity >= 3) try std.testing.expect(terms[1].it.docs_buf.ptr != terms[arity - 1].it.docs_buf.ptr);
        try std.testing.expect(!try result.next());
        try std.testing.expect(!try result.next());
        for (terms) |source| try std.testing.expect(!source.it.failed);
    }
}

test "survivor batch conjunction preserves early survivors when a follower reaches EOF before later followers" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const lead_docs = [_]u32{ 2, 5, 11, 19, 23, 31 };
    const short_docs = [_]u32{ 2, 11, 19 };
    const other_docs = [_]u32{ 2, 11, 23, 31, 44, 50 };
    for ([_]bool{ false, true }) |short_first| {
        const sets = [_][]const u32{ &lead_docs, if (short_first) &short_docs else &other_docs, if (short_first) &other_docs else &short_docs };
        var terms: [3]*TermScorer = undefined;
        var handles: [3]scorer_api.Scorer = undefined;
        for (sets, &terms, &handles) |docs, *source, *handle| {
            source.* = try SurvivorBatchTest.term(a, docs, null);
            // Equal planner estimates keep the intended lead despite local DF.
            handle.* = source.*.handle(100, false);
        }
        const expected = try SurvivorBatchTest.oracle(a, &sets, null);
        try std.testing.expectEqualSlices(u32, &.{ 2, 11 }, expected);
        var result = try Scorer.createIndependentOwned(a, &handles);
        var sink = SurvivorBatchTest.Sink{ .lead = terms[0], .expected = expected };
        var consumer = stream_mod.Consumer{ .context = &sink, .complete = true, .consume_fn = SurvivorBatchTest.Sink.consume };
        try result.stream(&consumer);
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
        try std.testing.expectEqual(expected.len, sink.seen);
        try std.testing.expect(terms[if (short_first) 1 else 2].it.exhausted);
        try std.testing.expect(!try result.next());
        try std.testing.expect(!try result.next());
    }
}

test "survivor batch conjunction partial consumer retains the generic scalar path" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const sets = [_][]const u32{ &.{ 3, 11, 40, 140 }, &.{ 3, 7, 40, 91, 140 } };
    var terms: [2]*TermScorer = undefined;
    var handles: [2]scorer_api.Scorer = undefined;
    for (sets, &terms, &handles) |docs, *source, *handle| {
        source.* = try SurvivorBatchTest.term(a, docs, null);
        handle.* = source.*.handle(@intCast(docs.len), false);
    }
    const expected = try SurvivorBatchTest.oracle(a, &sets, null);
    var result = try Scorer.createIndependentOwned(a, &handles);
    try std.testing.expect(result.streamFn.? == &Scorer.membershipStream);
    var sink = SurvivorBatchTest.Sink{ .lead = terms[0], .expected = expected, .borrowed = false };
    var consumer = stream_mod.Consumer{ .context = &sink, .complete = false, .consume_fn = SurvivorBatchTest.Sink.consume };
    try result.stream(&consumer);
    try std.testing.expectEqual(expected.len, sink.seen);
    try std.testing.expectEqual(expected.len, sink.calls);
    try std.testing.expect(!try result.next());
}

test "survivor batch conjunction callback failure poisons every owned iterator" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var docs: [257]u32 = undefined;
    for (&docs, 0..) |*doc_id, slot| doc_id.* = @intCast(slot * 3 + 2);
    var terms: [4]*TermScorer = undefined;
    var handles: [4]scorer_api.Scorer = undefined;
    for (&terms, &handles) |*source, *handle| {
        source.* = try SurvivorBatchTest.term(a, &docs, null);
        handle.* = source.*.handle(docs.len, false);
    }
    var result = try Scorer.createIndependentOwned(a, &handles);
    var sink = SurvivorBatchTest.Sink{ .lead = terms[0], .expected = &docs, .fail = true };
    var consumer = stream_mod.Consumer{ .context = &sink, .complete = true, .consume_fn = SurvivorBatchTest.Sink.consume };
    try std.testing.expectError(error.TestConsumerFailure, result.stream(&consumer));
    try std.testing.expectEqual(@as(usize, 1), sink.calls);
    try std.testing.expectEqual(stream_mod.capacity, sink.seen);
    try SurvivorBatchTest.expectPoisoned(&terms);
    try std.testing.expectError(error.CorruptFile, result.stream(&consumer));
    try std.testing.expectEqual(@as(usize, 1), sink.calls);
}

test "survivor batch conjunction finite work and cancellation failures are bounded and poison all terms" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var docs: [256]u32 = undefined;
    for (&docs, 0..) |*doc_id, slot| doc_id.* = @intCast(slot * 5 + 2);
    const Mode = enum { zero, cancelled, middle, callback_cancel, bounded_success };
    for ([_]Mode{ .zero, .cancelled, .middle, .callback_cancel, .bounded_success }) |mode| {
        var terms: [3]*TermScorer = undefined;
        var handles: [3]scorer_api.Scorer = undefined;
        for (&terms, &handles) |*source, *handle| {
            source.* = try SurvivorBatchTest.term(a, &docs, null);
            handle.* = source.*.handle(docs.len, false);
        }
        var result = try Scorer.createIndependentOwned(a, &handles);
        var flag = std.atomic.Value(bool).init(mode == .cancelled);
        var sink = SurvivorBatchTest.Sink{ .lead = terms[0], .expected = &docs, .cancel = if (mode == .callback_cancel) &flag else null };
        var consumer = stream_mod.Consumer{ .context = &sink, .complete = true, .consume_fn = SurvivorBatchTest.Sink.consume };
        const upper_bound = 4 * docs.len * terms.len + 32 * terms.len;
        const limit: usize = switch (mode) {
            .zero => 0,
            .middle => 160,
            else => upper_bound,
        };
        {
            var budget = execution_mod.Scope{ .cancelled = &flag, .max_work = limit };
            budget.enter();
            defer budget.leave();
            switch (mode) {
                .bounded_success => try result.stream(&consumer),
                .cancelled, .callback_cancel => try std.testing.expectError(error.SearchCancelled, result.stream(&consumer)),
                .zero, .middle => try std.testing.expectError(error.QueryTooComplex, result.stream(&consumer)),
            }
            try std.testing.expect(budget.work.load(.monotonic) <= limit);
            if (mode == .zero or mode == .cancelled) try std.testing.expectEqual(@as(usize, 0), budget.work.load(.monotonic));
            if (mode == .middle or mode == .bounded_success) try std.testing.expect(budget.work.load(.monotonic) > stream_mod.capacity);
        }
        flag.store(false, .release);
        switch (mode) {
            .bounded_success => {
                try std.testing.expectEqual(docs.len, sink.seen);
                try std.testing.expectEqual(@as(usize, 2), sink.calls);
                try std.testing.expect(!try result.next());
                for (terms) |source| try std.testing.expect(!source.it.failed);
            },
            else => {
                try std.testing.expectEqual(if (mode == .callback_cancel) @as(usize, 1) else 0, sink.calls);
                if (mode == .callback_cancel) try std.testing.expectEqual(stream_mod.capacity, sink.seen);
                if (mode == .middle) {
                    // The bounded pass finishes, but its consumed prefix cannot
                    // be charged or committed and no candidate is published.
                    try std.testing.expectEqual(@as(usize, 0), terms[1].it.block_i);
                }
                try SurvivorBatchTest.expectPoisoned(&terms);
            },
        }
    }
}

test "owned scored progress native constructor and stream preserve exact scores and fallback" {
    for ([_]bool{ false, true }) |independent| {
        for ([_]bool{ false, true }) |selected| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var docs: [259]u32 = undefined;
            var freqs: [259]u32 = undefined;
            for (&docs, &freqs, 0..) |*d, *f, i| {
                d.* = @intCast(i * 3 + 1);
                f.* = @intCast(i % 5 + 1);
            }
            var terms: [3]*TermScorer = undefined;
            var handles: [3]scorer_api.Scorer = undefined;
            for (&terms, &handles, 0..) |*source, *handle, i| {
                var bytes: std.ArrayList(u8) = .empty;
                var positions: std.ArrayList(u8) = .empty;
                const off = try @import("../../testing/postings.zig").appendPostings(&bytes, &positions, a, &docs, &freqs, &.{}, false);
                source.* = try a.create(TermScorer);
                source.*.* = .{
                    .it = try test_postings_mod.PostingsIterator.init(a, bytes.items, positions.items, off, false),
                    .scoring = .{ .idf = if (i == 0) 16777216 else 1, .avgdl = 1, .similarity = .{ .k1 = 1, .b = 0 } },
                    .norms = &.{},
                    .del = null,
                };
                source.*.it.doc_limit = 1000;
                source.*.bm25 = @TypeOf(source.*.bm25).init(&source.*.scoring).?;
                handle.* = source.*.handle(docs.len, true);
            }
            var result = if (independent) try Scorer.createIndependentOwned(a, &handles) else try Scorer.createOwned(a, &handles);
            try std.testing.expect(result.block_stream);
            try std.testing.expect(result.streamFn.? == if (independent) &Scorer.independentStream else &Scorer.stream);
            const Sink = struct {
                seen: usize = 0,
                calls: usize = 0,
                fn consume(context: *anyopaque, block: stream_mod.Block) !stream_mod.Outcome {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    for (block.docs, 0..) |d, slot| {
                        try std.testing.expectEqual(@as(u32, @intCast(self.seen * 3 + 1)), d);
                        const frequency: f32 = @floatFromInt(self.seen % 5 + 1);
                        // Independent BM25 arithmetic for k1=1,b=0,avgdl=1;
                        // equal DF retains constructor input order exactly.
                        const tf = (frequency * 2) / (frequency + 1);
                        var expected: f32 = 0;
                        expected += 16777216 * tf;
                        expected += tf;
                        expected += tf;
                        try std.testing.expectEqual(expected, try block.score(slot));
                        self.seen += 1;
                    }
                    self.calls += 1;
                    return .{};
                }
            };
            var sink = Sink{};
            var consumer = stream_mod.Consumer{ .context = &sink, .complete = true, .score_demand = if (selected) .selected else .all, .consume_fn = Sink.consume };
            try result.stream(&consumer);
            try std.testing.expectEqual(docs.len, sink.seen);
            try std.testing.expectEqual(@as(usize, 3), sink.calls);
            try std.testing.expect(!try result.next());
            // Aliased handles never acquire the construction proof.
            handles[1] = handles[0];
            const unproven = try Scorer.createOwned(a, &handles);
            try std.testing.expect(unproven.streamFn.? == &Scorer.stream);
            try std.testing.expect(unproven.block_stream);
            try std.testing.expect(unproven.streamFn.? != &Scorer.independentStream);
        }
    }
}

test "ZS-361 filteredWindow retainWindowMatches 128-doc boundary and window cache stability" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Score-bearing window child (constant-score posting list of 260 docs, > 2*64 threshold)
    //    whose block 0 spans [10..264] intersected with a zero-score window child whose
    //    block 0 ends at 254 and block 1 starts at 260 — forcing `first_slot > 0` and
    //    `through_slot < 63` inside a single `retainWindowMatches` call!
    var score_docs: [260]u32 = undefined;
    var score_freqs: [260]u32 = undefined;
    for (&score_docs, &score_freqs, 0..) |*d, *f, i| {
        d.* = @intCast(10 + i * 2); // block 0: 10..264, block 1: 266..520, block 2: 522..528
        f.* = 1;
    }
    var filter_docs: [200]u32 = undefined;
    var filter_freqs: [200]u32 = undefined;
    for (&filter_docs, &filter_freqs, 0..) |*d, *f, i| {
        // Block 0 (128 docs): 0, 2, 4, ..., 254 (ends at 254, inside score_docs block 0!)
        // Block 1 (72 docs): 260, 262, ..., 402 (starts at 260, still inside score_docs block 0 [10..264]!)
        d.* = if (i < 128) @intCast(i * 2) else @intCast(260 + (i - 128) * 2);
        f.* = 1;
    }
    var oracle: std.ArrayList(u32) = .empty;
    for (filter_docs) |d| if (d >= 10) try oracle.append(a, d);

    var s_bytes: std.ArrayList(u8) = .empty;
    var s_pos: std.ArrayList(u8) = .empty;
    const s_off = try @import("../../testing/postings.zig").appendPostings(&s_bytes, &s_pos, a, &score_docs, &score_freqs, &.{}, false);

    var f_bytes: std.ArrayList(u8) = .empty;
    var f_pos: std.ArrayList(u8) = .empty;
    const f_off = try @import("../../testing/postings.zig").appendPostings(&f_bytes, &f_pos, a, &filter_docs, &filter_freqs, &.{}, false);

    // Brute-force expected intersection: every doc in filter_docs is in score_docs (even <= 518).
    const makePair = struct {
        fn build(alloc: Allocator, sb: []const u8, sp: []const u8, so: u64, fb: []const u8, fp: []const u8, fo: u64) !scorer_api.Scorer {
            const s_term = try alloc.create(TermScorer);
            s_term.* = .{
                .it = try test_postings_mod.PostingsIterator.init(alloc, sb, sp, so, false),
                .scoring = .{ .idf = 1, .avgdl = 1 },
                .norms = &.{},
                .del = null,
            };
            s_term.it.doc_limit = 600;
            const s_zero = s_term.handle(260, false);
            const s_const = try @import("composite.zig").BoostScorer.createConstant(alloc, s_zero);

            const f_term = try alloc.create(TermScorer);
            f_term.* = .{
                .it = try test_postings_mod.PostingsIterator.init(alloc, fb, fp, fo, false),
                .scoring = .{ .idf = 1, .avgdl = 1 },
                .norms = &.{},
                .del = null,
            };
            f_term.it.doc_limit = 600;
            const f_zero = f_term.handle(200, false);

            const children = try alloc.alloc(scorer_api.Scorer, 2);
            children[0] = s_const;
            children[1] = f_zero;
            return try Scorer.createIndependentOwned(alloc, children);
        }
    }.build;

    // A. Full window sweep across every 64-doc window: must match brute-force oracle 100%.
    {
        var conj = try makePair(a, s_bytes.items, s_pos.items, s_off, f_bytes.items, f_pos.items, f_off);
        try std.testing.expect(conj.windowFn != null);
        var got: std.ArrayList(u32) = .empty;
        if (try conj.next()) {
            while (true) {
                const cur = conj.doc();
                const win = (try conj.windowFn.?(conj.ctx)).?;
                // Calling windowFn MUST NOT corrupt doc() or return different bits on repeat!
                try std.testing.expectEqual(cur, conj.doc());
                const win2 = (try conj.windowFn.?(conj.ctx)).?;
                try std.testing.expectEqual(win.first, win2.first);
                try std.testing.expectEqual(win.end_doc, win2.end_doc);
                try std.testing.expectEqual(win.bits, win2.bits);

                var bits = win.bits;
                while (bits != 0) {
                    const slot: u32 = @intCast(@ctz(bits));
                    try got.append(a, win.first + slot);
                    bits &= bits - 1;
                }
                if (win.end_doc == std.math.maxInt(u32)) break;
                if (!try conj.advance(win.end_doc + 1)) break;
            }
        }
        try std.testing.expectEqualSlices(u32, oracle.items, got.items);
        try std.testing.expectEqual(std.math.maxInt(u32), conj.doc());
        try std.testing.expect((try conj.windowFn.?(conj.ctx)) == null);
        try std.testing.expect(!try conj.advance(20));
        try std.testing.expectEqual(std.math.maxInt(u32), conj.doc());
    }

    // B. Partial window consumption: call windowFn, then consume doc-by-doc with next()/advance()
    //    across the window boundary without losing a single document.
    {
        var conj = try makePair(a, s_bytes.items, s_pos.items, s_off, f_bytes.items, f_pos.items, f_off);
        try std.testing.expect(try conj.advance(220));
        try std.testing.expectEqual(@as(u32, 220), conj.doc());
        // Fetch window at 220 (covers [220..283], crossing block 0 end=254 and gap [256..258] into block 1=260..282!).
        const win = (try conj.windowFn.?(conj.ctx)).?;
        try std.testing.expectEqual(@as(u32, 220), conj.doc());
        try std.testing.expectEqual(@as(f32, 1.0), conj.score());
        try std.testing.expect(win.end_doc >= 260);
        // Step via next() through cached window and seamlessly past end_doc!
        var got: std.ArrayList(u32) = .empty;
        try got.append(a, conj.doc());
        while (try conj.next()) {
            try got.append(a, conj.doc());
            try std.testing.expectEqual(@as(f32, 1.0), conj.score());
        }
        try std.testing.expectEqual(std.math.maxInt(u32), conj.doc());
        // Compare against filter_docs >= 220
        var exp: std.ArrayList(u32) = .empty;
        for (filter_docs) |d| if (d >= 220) try exp.append(a, d);
        try std.testing.expectEqualSlices(u32, exp.items, got.items);
    }
}
