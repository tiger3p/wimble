//! A term cursor owns posting position and score bounds; snapshot columns are borrowed.

const deletion_codec = @import("../../storage/deletions.zig");
const scorer_api = @import("scorer.zig");
const formats = @import("../../storage/formats.zig");
const posting_codec = @import("../../storage/postings.zig");
const query_stats = @import("../statistics.zig");
const execution_mod = @import("../../runtime/execution.zig");
const stream_mod = @import("stream.zig");
const norm_table_mod = @import("../score/norm_table.zig");
const composite_mod = @import("composite.zig");
const union_plan_mod = @import("union_plan.zig");
const intersection_mod = @import("intersection.zig");

const std = @import("std");

pub const Scorer = struct {
    const ScoreMode = enum { scored, membership, constant };
    /// Production capability registration; callers do not rebuild partial handles.
    pub fn handle(self: *Scorer, approximate: u32, comptime scoring: bool) scorer_api.Scorer {
        return self.handleMode(approximate, if (scoring) .scored else .membership);
    }
    pub fn constantHandle(self: *Scorer, approximate: u32) scorer_api.Scorer {
        return self.handleMode(approximate, .constant);
    }
    fn handleMode(self: *Scorer, approximate: u32, comptime mode: ScoreMode) scorer_api.Scorer {
        const scoring = mode == .scored;
        const fixed = FixedTransport(mode == .constant);
        const pure = if (scoring) self.scoring.similarity.provider == null else true;
        const callbacks: scorer_api.Scorer.Callbacks = .{
            .approx_df = approximate,
            // membership_term is also a proof of score zero for direct unions.
            // Constant one has its own identity, never the zero-score proof.
            .nextFn = next,
            .advanceFn = advance,
            .docFn = doc,
            .scoreFn = if (scoring) score else if (mode == .constant) fixed.score else membershipScore,
            .fixed_score = if (mode == .constant) 1 else if (!scoring) 0 else std.math.nan(f32),
            .retainDocsFn = if (!scoring) retainDocs else null,
            .boundFn = if (mode == .constant) scorer_api.unitScoreBound else if (scoring and pure) bound else null,
            .pure_score = pure,
            .streamFn = if (!scoring) fixed.stream else if (pure) stream else null,
            .block_stream = pure,
            .range_stream = !scoring,
            .windowFn = if (scoring) null else fixed.window,
        };
        if (mode == .constant) return scorer_api.Scorer.initNative(self, .constant_term, callbacks);
        if (!scoring) return scorer_api.Scorer.initNative(self, .membership_term, callbacks);
        if (pure) return scorer_api.Scorer.initNative(self, .term, callbacks);
        return scorer_api.Scorer.initNative(self, .provider_term, callbacks);
    }

    const no_scores: [stream_mod.capacity]f32 = @splat(0);
    pub const membershipScore = scorer_api.zeroScore;
    pub fn membershipBatchScore(_: *anyopaque, _: usize) anyerror!f32 {
        return 0;
    }

    /// Fixed-score modes share producer movement, deletion and visit ownership.
    fn FixedTransport(comptime unit: bool) type {
        return struct {
            fn score(_: *anyopaque) f32 {
                return if (unit) 1 else 0;
            }
            fn one(_: *anyopaque, _: usize) anyerror!f32 {
                return if (unit) 1 else 0;
            }
            /// A terminal membership consumer can borrow a whole decoded posting block.
            /// Keep document-address windows for parents that combine Boolean sets.
            fn stream(context: *anyopaque, consumer: *stream_mod.Consumer) anyerror!void {
                const self: *Scorer = @ptrCast(@alignCast(context));
                errdefer self.it.failed = true;
                // Like the previous advance(0) entry, retain an already positioned row.
                // Only an unpositioned source takes its first sequential step here.
                var alive = if (self.it.block_loaded >= 0) !self.it.exhausted else try next(self);
                while (alive) {
                    if (consumer.prepare_fn) |prepare| {
                        while (try prepare(consumer.context, self.it.doc())) |target| {
                            std.debug.assert(target > self.it.doc());
                            if (!try advance(self, target)) return;
                        }
                    }
                    const batch = try self.it.borrowCurrentBlock();
                    try consumer.consume(.{ .docs = batch.docs, .live = stream_mod.fullMask(batch.docs.len), .values = if (unit) stream_mod.unit_scores[0..batch.docs.len] else no_scores[0..batch.docs.len], .score_context = self, .score_fn = one, .visit_fn = visitMembership });
                    // No descriptor or score reference survives this callback boundary.
                    switch (consumer.action) {
                        .exhausted => {
                            alive = try self.it.finishCurrentBlock();
                            while (alive and self.deleted(self.it.doc())) alive = try self.it.nextDoc();
                        },
                        .seek => |target| {
                            std.debug.assert(target > self.it.doc());
                            alive = try advance(self, target);
                        },
                        .stop => return,
                    }
                }
            }

            fn window(context: *anyopaque) anyerror!?scorer_api.ScoreWindow {
                const self: *Scorer = @ptrCast(@alignCast(context));
                if (self.it.exhausted or self.it.block_loaded < 0) return null;
                const first = self.it.doc();
                const end = @min(@as(u64, first) + 63, self.it.docs_buf[self.it.block_n - 1]);
                const remaining = self.it.docs_buf[self.it.block_i..self.it.block_n];
                var bits: u64 = 0;
                var n: usize = 0;
                // The window must visit these rows to build its bits anyway. Discover
                // its boundary in that same bounded pass instead of searching twice.
                for (remaining) |doc_id| {
                    if (doc_id > end) break;
                    n += 1;
                    if (!self.deleted(doc_id)) bits |= @as(u64, 1) << @as(u6, @intCast(doc_id - first));
                }
                // No view escapes on cancellation/budget failure; the scan is bounded
                // by one decoded posting block and charges the same rows as before.
                try execution_mod.charge(n);
                return .{ .first = first, .end_doc = @intCast(end), .bits = bits, .scores = if (unit) stream_mod.unit_scores[0..64] else no_scores[0..64], .upper = if (unit) 1 else 0 };
            }
        };
    }

    fn retainDocs(context: *anyopaque, docs: []const u32, live: *stream_mod.Mask) anyerror!void {
        const self: *Scorer = @ptrCast(@alignCast(context));
        if (live.* == 0) return;
        var mask = live.*;
        _ = try intersection_mod.retainBlockCandidates(&self.it, docs, &mask);
        if (self.del != null) {
            var remaining = mask;
            while (remaining != 0) {
                const slot: usize = @ctz(remaining);
                remaining &= remaining - 1;
                if (self.deleted(docs[slot])) mask &= ~(@as(stream_mod.Mask, 1) << @as(u7, @intCast(slot)));
            }
        }
        live.* = mask;
    }

    fn visitMembership(context: *anyopaque, docs: []const u32, mask: stream_mod.Mask) anyerror!stream_mod.Mask {
        const self: *Scorer = @ptrCast(@alignCast(context));
        try execution_mod.charge(docs.len);
        var live = mask;
        if (self.del != null) for (docs, 0..) |doc_id, slot| {
            if (self.deleted(doc_id)) live &= ~(@as(stream_mod.Mask, 1) << @as(u7, @intCast(slot)));
        };
        return live;
    }
    pub fn stream(context: *anyopaque, consumer: *stream_mod.Consumer) anyerror!void {
        const self: *Scorer = @ptrCast(@alignCast(context));
        const transport = stream_mod;
        const Source = struct {
            term: *Scorer,
            docs: []const u32,
            frequencies: []const u32,
            fn score(ctx: *anyopaque, slot: usize) anyerror!f32 {
                const source: *@This() = @ptrCast(@alignCast(ctx));
                return source.term.scoreFrequency(source.docs[slot], source.frequencies[slot]);
            }
            fn scoreBatch(ctx: *anyopaque, mask: transport.Mask, out: []f32) anyerror!void {
                const source: *@This() = @ptrCast(@alignCast(ctx));
                if (mask == transport.fullMask(source.docs.len) and
                    source.term.bm25.scoreNormBatch(source.docs, source.frequencies, source.term.norms, out)) return;
                var live = mask;
                while (live != 0) {
                    const slot: usize = @ctz(live);
                    out[slot] = source.term.scoreFrequency(source.docs[slot], source.frequencies[slot]);
                    live &= live - 1;
                }
            }
        };
        if (self.it.exhausted) return;
        var target: u32 = if (self.it.block_loaded >= 0) self.it.doc() else 0;
        while (true) {
            // Without a competitive score threshold there is no skip proof
            // to prepare. advance still validates and charges the loaded block.
            if (consumer.threshold != -std.math.inf(f32)) {
                const upper = try self.shallowBound(target);
                if (upper.score < consumer.threshold) {
                    if (upper.end_doc == std.math.maxInt(u32)) {
                        self.it.markExhausted();
                        return;
                    }
                    target = upper.end_doc + 1;
                    continue;
                }
            }
            if (!try advance(self, target)) return;
            const last = self.it.blockLastDoc() orelse return error.CorruptFile;
            const batch = try self.it.currentBlockBefore(@as(u64, last) + 1);
            try execution_mod.charge(batch.docs.len);
            var live = transport.fullMask(batch.docs.len);
            if (self.del != null) for (batch.docs, 0..) |doc_id, slot| {
                if (self.deleted(doc_id)) live &= ~(@as(transport.Mask, 1) << @as(u7, @intCast(slot)));
            };
            var source = Source{ .term = self, .docs = batch.docs, .frequencies = batch.freqs };
            try consumer.consume(.{ .docs = batch.docs, .live = live, .score_context = &source, .score_fn = Source.score, .score_batch_fn = Source.scoreBatch });
            if (last == std.math.maxInt(u32)) {
                self.it.markExhausted();
                return;
            }
            target = last + 1;
        }
    }
    it: posting_codec.PostingsIterator,
    scoring: query_stats.Scoring,
    // Read only by term-only unions whose construction excludes providers.
    bm25: query_stats.BM25Kernel = undefined,
    norms: []const u8,
    del: ?*const deletion_codec.DelBitmap,
    bound_block: i32 = -1,
    block_bound: scorer_api.ScoreBound = .{ .score = 0, .end_doc = 0 },
    maximum_cache: ?f32 = null,
    shallow_index: u32 = std.math.maxInt(u32),
    shallow_score: f32 = 0,

    pub fn maximum(self: *Scorer) f32 {
        if (self.maximum_cache) |cached| return cached;
        const upper = @as(f64, self.scoring.idf) * (@as(f64, self.scoring.similarity.k1) + 1);
        const computed = scorer_api.ScoreBound.unorderedSum(upper, 1);
        const value = if (std.math.isFinite(computed) and computed >= 0) computed else std.math.inf(f32);
        self.maximum_cache = value;
        return value;
    }

    /// Metadata inspection must not position or decode the posting cursor.
    /// A compact list without a skip table falls back to its global bound.
    pub fn shallowBound(self: *Scorer, target: u32) !scorer_api.ScoreBound {
        return switch (try self.it.shallowBlock(target)) {
            .exhausted => .{ .score = 0, .end_doc = std.math.maxInt(u32) },
            .unknown => .{ .score = self.maximum(), .end_doc = self.it.doc_limit - 1 },
            .block => |block| result: {
                if (self.shallow_index != block.index) {
                    const computed = self.scoring.idf * self.scoring.similarity.tf(@floatFromInt(block.bounds.max_freq), block.bounds.min_norm, self.scoring.avgdl) * 1.000001;
                    self.shallow_score = if (std.math.isFinite(computed) and computed >= 0) computed else std.math.inf(f32);
                    self.shallow_index = block.index;
                }
                break :result .{ .score = self.shallow_score, .end_doc = block.bounds.last_doc };
            },
        };
    }

    pub fn deleted(self: *Scorer, d: u32) bool {
        if (self.del) |del| return del.isDeleted(d);
        return false;
    }

    pub fn bound(ctx: *anyopaque) anyerror!?scorer_api.ScoreBound {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        if (self.it.failed) return error.CorruptFile;
        if (self.it.exhausted or self.it.block_loaded < 0) return null;
        // Scoring inputs and the segment image are immutable for this cursor.
        // Recompute only after navigation loads a different validated block.
        if (self.bound_block != self.it.block_loaded) {
            self.block_bound = .{ .score = self.it.blockMaxScoreWith(self.scoring.idf, self.scoring.avgdl, self.scoring.similarity), .end_doc = self.it.blockLastDoc() orelse return null };
            self.bound_block = self.it.block_loaded;
        }
        return self.block_bound;
    }

    pub fn next(ctx: *anyopaque) anyerror!bool {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        while (try self.it.nextDoc()) {
            if (self.deleted(self.it.doc())) continue;
            return true;
        }
        return false;
    }

    pub fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        var t = target;
        while (try self.it.advance(t)) {
            if (self.deleted(self.it.doc())) {
                t = self.it.doc() + 1;
                continue;
            }
            return true;
        }
        return false;
    }

    pub fn doc(ctx: *anyopaque) u32 {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        return self.it.doc();
    }

    pub fn score(ctx: *anyopaque) f32 {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        if (self.scoring.similarity.provider == null) return self.scoreFrequency(self.it.doc(), self.it.freq());
        const flen = norm_table_mod.documentLength(self.norms, self.it.doc());
        return self.scoring.score(@floatFromInt(self.it.freq()), flen);
    }

    pub inline fn scoreFrequency(self: *const Scorer, doc_id: u32, frequency: u32) f32 {
        const norm: u8 = if (doc_id < self.norms.len) self.norms[doc_id] else formats.quantizeLen(1);
        return self.bm25.scoreNorm(frequency, norm);
    }
};

test "membership and constant native streams keep borrowed position and charge only consumed prefixes" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var docs: [256]u32 = undefined;
    const freqs: [256]u32 = @splat(1);
    for (&docs, 0..) |*value, i| value.* = @intCast(i);
    var bytes: std.ArrayList(u8) = .empty;
    var positions_bytes: std.ArrayList(u8) = .empty;
    const off = try @import("../../testing/postings.zig").appendPostings(&bytes, &positions_bytes, a, &docs, &freqs, &.{}, false);
    const Check = struct {
        const Mode = enum { seek, positioned, stop, budget, cancel };
        source: *Scorer,
        mode: Mode,
        constant: bool,
        calls: usize = 0,
        visited: usize = 0,
        fn prepare(context: *anyopaque, doc_id: u32) anyerror!?u32 {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqual(self.source.it.doc(), doc_id);
            return null;
        }
        fn consume(context: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
            const self: *@This() = @ptrCast(@alignCast(context));
            const first: u32 = if (self.calls == 0) (if (self.mode == .positioned) 37 else 0) else 200;
            try std.testing.expectEqual(first, self.source.it.doc());
            try std.testing.expectEqual(first, block.docs[0]);
            const count = if (self.calls == 0) 3 else block.docs.len;
            var cancelled = std.atomic.Value(bool).init(self.mode == .cancel);
            var budget = execution_mod.Scope{ .cancelled = &cancelled, .max_work = if (self.mode == .budget) 2 else count };
            budget.enter();
            defer budget.leave();
            const mask = try block.visit(0, count);
            try std.testing.expectEqual(stream_mod.fullMask(count), mask);
            try std.testing.expectEqual(count, budget.work.load(.monotonic));
            try std.testing.expectEqual(first, self.source.it.doc());
            for (block.docs[0..count], first..) |doc_id, want| try std.testing.expectEqual(@as(u32, @intCast(want)), doc_id);
            for (0..count) |slot| try std.testing.expectEqual(@as(f32, if (self.constant) 1 else 0), try block.score(slot));
            self.visited += count;
            self.calls += 1;
            if (self.mode == .stop) return .{ .action = .stop };
            return .{ .action = if (self.calls == 1) .{ .seek = 200 } else .exhausted };
        }
    };
    const Transport = enum { membership, native_constant, wrapped_constant };
    for ([_]Transport{ .membership, .native_constant, .wrapped_constant }) |transport| for ([_]Check.Mode{ .seek, .positioned, .stop, .budget, .cancel }) |mode| {
        const constant = transport != .membership;
        var source = Scorer{ .it = try posting_codec.PostingsIterator.init(a, bytes.items, positions_bytes.items, off, false), .scoring = .{ .idf = 1, .avgdl = 1 }, .norms = &.{}, .del = null };
        source.it.doc_limit = docs.len;
        var handle = source.handle(docs.len, false);
        if (mode == .positioned) try std.testing.expect(try handle.advance(37));
        if (constant) {
            // Retain the same pure producer while withholding its native type
            // proof. The generic adapter must transform actual zero scores.
            if (transport == .wrapped_constant) handle = handle.asGeneric();
            handle = try composite_mod.BoostScorer.createConstant(a, handle);
            const identity: @TypeOf(handle.specialization()) = if (transport == .native_constant) .constant_term else .constant_score;
            try std.testing.expectEqual(identity, handle.specialization());
            var children = [_]scorer_api.Scorer{handle};
            const single = try union_plan_mod.createUnion(a, &children, 1, null);
            try std.testing.expectEqual(handle.ctx, single.ctx);
            try std.testing.expectEqual(handle.specialization(), single.specialization());
            try std.testing.expectEqual(handle.positioned, single.positioned);
            // Nonidentity operators still own their matching/combining policy.
            const minimum = try union_plan_mod.createUnion(a, &children, 2, null);
            const dismax = try union_plan_mod.createUnion(a, &children, 1, 0);
            try std.testing.expect(minimum.ctx != handle.ctx);
            try std.testing.expect(dismax.ctx != handle.ctx);
            handle = single;
        }
        if (mode == .positioned) {
            const window = (try handle.windowFn.?(handle.ctx)).?;
            try std.testing.expectEqual(@as(u32, 37), window.first);
            try std.testing.expectEqual(@as(u32, 100), window.end_doc);
            try std.testing.expectEqual(std.math.maxInt(u64), window.bits);
            for (window.scores) |value| try std.testing.expectEqual(@as(f32, if (constant) 1 else 0), value);
            try std.testing.expectEqual(@as(f32, if (constant) 1 else 0), window.upper);
        }
        var check = Check{ .source = &source, .mode = mode, .constant = constant };
        var consumer = stream_mod.Consumer{ .context = &check, .prepare_fn = Check.prepare, .consume_fn = Check.consume };
        switch (mode) {
            .seek, .positioned => {
                try handle.stream(&consumer);
                try std.testing.expectEqual(@as(usize, 59), check.visited);
                try std.testing.expectEqual(@as(usize, 2), check.calls);
                try std.testing.expect(source.it.exhausted);
            },
            .stop => {
                try handle.stream(&consumer);
                try std.testing.expectEqual(@as(usize, 3), check.visited);
                try std.testing.expectEqual(@as(u32, 0), source.it.doc());
            },
            .budget, .cancel => {
                try std.testing.expectError(if (mode == .budget) error.QueryTooComplex else error.SearchCancelled, handle.stream(&consumer));
                try std.testing.expect(source.it.failed);
                try std.testing.expectEqual(@as(u32, 0), source.it.doc());
            },
        }
    };
}

test "ZS-361 TermScorer.stream shallowBound early EOF exhausts cursor without re-emission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var docs: [256]u32 = undefined;
    const freqs: [256]u32 = @splat(1);
    for (&docs, 0..) |*d, i| d.* = @intCast(i);
    var bytes: std.ArrayList(u8) = .empty;
    var pos: std.ArrayList(u8) = .empty;
    const off = try @import("../../testing/postings.zig").appendPostings(&bytes, &pos, a, &docs, &freqs, &.{}, false);

    var term = Scorer{
        .it = try posting_codec.PostingsIterator.init(a, bytes.items, pos.items, off, false),
        .scoring = .{ .idf = 1, .avgdl = 1 },
        .norms = &.{},
        .del = null,
    };
    term.it.doc_limit = docs.len;
    term.bm25 = query_stats.BM25Kernel.init(&term.scoring).?;
    var handle = term.handle(docs.len, true);

    const Sink = struct {
        calls: usize = 0,
        fn consume(ctx: *anyopaque, _: stream_mod.Block) !stream_mod.Outcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return .{};
        }
    };
    var sink = Sink{};
    // Threshold higher than max possible BM25 score forces shallowBound skip all the way to EOF.
    var consumer = stream_mod.Consumer{ .context = &sink, .threshold = 1_000_000, .consume_fn = Sink.consume };
    try handle.stream(&consumer);
    try std.testing.expectEqual(@as(usize, 0), sink.calls);
    try std.testing.expect(term.it.exhausted);
    try std.testing.expectEqual(std.math.maxInt(u32), term.it.doc());
    try std.testing.expect(!try handle.next());
    // Subsequent stream with threshold=-inf MUST NOT re-emit exhausted docs.
    consumer.threshold = -std.math.inf(f32);
    try handle.stream(&consumer);
    try std.testing.expectEqual(@as(usize, 0), sink.calls);
}
