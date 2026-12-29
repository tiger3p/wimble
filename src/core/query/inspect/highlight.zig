//! Successful retrieval cursors project matching tokens without lowering again.
//! Inspect bindings contain source identity and typed owner borrows, not progress.
const lowering_mod = @import("../prepare/lowering.zig");
const segment_reader_mod = @import("../../index/read/segment_reader.zig");
const search_mod = @import("../model.zig");
const query_stats = @import("../statistics.zig");
const phrase_mod = @import("../execute/phrase.zig");
const term_mod = @import("../execute/term.zig");
const conjunction_mod = @import("../execute/conjunction.zig");
const composite_mod = @import("../execute/composite.zig");
const union_plan_mod = @import("../execute/union_plan.zig");
const spans_mod = @import("../spans.zig");
const highlight_mod = @import("../../text/snippet.zig");
const offsets_mod = @import("../../storage/token_offsets.zig");
const std = @import("std");
const SegmentReader = segment_reader_mod.SegmentReader;
const PhraseScorer = phrase_mod.Scorer;
const SpanScorer = lowering_mod.SpanScorer;

pub const Document = struct {
    lowering: *const lowering_mod.Context,
    output: *highlight_mod.Context,
    scratch: std.mem.Allocator,
    segment: *SegmentReader,
    doc: u32,
    field: u16,
    tokens: []const offsets_mod.Entry,
    statistics: *const query_stats.Statistics,

    const Binding = union(enum) {
        term: []const u8,
        phrase: *PhraseScorer,
        positions: struct { owner: *SpanScorer, source: spans_mod.Source },
    };
    const Bindings = std.AutoHashMapUnmanaged(*anyopaque, Binding);
    const Link = struct {
        pub const enabled = true;
        pub const diagnostic = false;
        owner: *const Document,
        bindings: *Bindings,
        pub fn child(link: Link, lowering: *const lowering_mod.Context, a: std.mem.Allocator, seg: *SegmentReader, node: search_mod.Node, statistics: *const query_stats.Statistics, comptime _: anytype, role: lowering_mod.ChildRole) anyerror!?search_mod.Scorer {
            // Negative clauses control eligibility but never contribute tokens.
            if (role == .must_not) return lowering.compileNodeMode(a, seg, node, statistics, .retained_membership);
            return link.compile(node);
        }
        fn compile(link: Link, node: search_mod.Node) anyerror!?search_mod.Scorer {
            const owner = link.owner;
            const result = try owner.lowering.compileLinked(owner.scratch, owner.segment, node, owner.statistics, .retained_scored, link);
            if (result) |scorer| switch (node) {
                .term => |t| if (t.field != null and t.field.? == owner.field) {
                    try link.bindings.put(owner.scratch, scorer.ctx, .{ .term = t.term });
                },
                .phrase => |p| if (p.field != null and p.field.? == owner.field and p.terms.len > 1) {
                    try link.bindings.put(owner.scratch, scorer.ctx, .{ .phrase = scorer.native(PhraseScorer).? });
                },
                .span, .interval => {
                    const field = if (node == .span) node.span.field else node.interval.field;
                    if (field == owner.field) try link.bindings.put(owner.scratch, scorer.ctx, .{ .positions = .{ .owner = scorer.native(SpanScorer).?, .source = if (node == .span) node.span.source else node.interval.source } });
                },
                else => {},
            };
            return result;
        }
        pub fn blended(link: Link, group: search_mod.BlendedTermsNode, weighted: search_mod.WeightedTerm, child_scorer: *?search_mod.Scorer, _: query_stats.Scoring) anyerror!void {
            if (group.field == link.owner.field) if (child_scorer.*) |scorer| {
                try link.bindings.put(link.owner.scratch, scorer.ctx, .{ .term = weighted.term });
            };
        }
    };
    const Projection = struct {
        owner: *const Document,
        bindings: *const Bindings,
        pub fn child(self: *const Projection, scorer: *search_mod.Scorer) anyerror!void {
            const owner = self.owner;
            try owner.output.charge(0);
            // Only a successful parent invokes this read-only traversal. Each
            // operator owns which children are currently matching. No AST-side
            // doc equality or copied Scorer state is used as a match proof.
            if (scorer.native(conjunction_mod.Scorer)) |current| return current.visitCurrent(self);
            if (scorer.native(union_plan_mod.DisjunctionScorer)) |current| return current.visitCurrent(self);
            if (scorer.native(union_plan_mod.TermDisjunctionScorer)) |current| return current.visitCurrent(self);
            if (scorer.native(union_plan_mod.MembershipDisjunctionScorer)) |current| return current.visitCurrent(self);
            if (scorer.native(composite_mod.RequiredOptionalScorer)) |current| return current.visitCurrent(self);
            if (scorer.native(composite_mod.BoostScorer)) |current| return current.visitCurrent(self);
            if (scorer.native(composite_mod.ExclusionScorer)) |current| return current.visitCurrent(self);
            if (self.bindings.get(scorer.ctx)) |binding| try owner.project(binding);
        }
        pub fn term(self: *const Projection, current: *term_mod.Scorer) anyerror!void {
            try self.owner.output.charge(0);
            if (self.bindings.get(current)) |binding| try self.owner.project(binding);
        }
    };

    pub fn collect(self: *const Document, node: search_mod.Node, depth: usize) anyerror!bool {
        if (depth > 64) return error.QueryTooComplex;
        try self.output.charge(1);
        var bindings: Bindings = .empty;
        defer bindings.deinit(self.scratch);
        const link = Link{ .owner = self, .bindings = &bindings };
        var scorer = (try link.compile(node)) orelse return false;
        if (!try scorer.advance(self.doc) or scorer.doc() != self.doc) return false;
        const projection = Projection{ .owner = self, .bindings = &bindings };
        try projection.child(&scorer);
        return true;
    }
    fn project(self: *const Document, binding: Binding) !void {
        const context = self.output;
        const tokens = self.tokens;
        switch (binding) {
            .term => |text| for (tokens) |token| {
                try context.charge(1);
                if (std.mem.eql(u8, token.term, text)) {
                    if (!context.individual_token_ranges) try context.add(token.start, token.end);
                    try context.scoreToken(token);
                }
            },
            .phrase => |current| {
                const previous = current.capture;
                const previous_tokens = current.capture_tokens;
                current.capture = context;
                current.capture_tokens = tokens;
                defer {
                    current.capture = previous;
                    current.capture_tokens = previous_tokens;
                }
                // The successful cursor already owns aligned target terms.
                // Capture positions are needed; document movement is not.
                _ = try current.verifyPositions();
            },
            .positions => |current| for (current.owner.root.results.items) |interval| {
                const first = interval.offset_start orelse interval.start;
                const last = (interval.offset_end orelse interval.end) - 1;
                if (!context.individual_token_ranges) try context.positions(tokens, first, last);
                try context.scoreSource(tokens, first, last, current.source, 0);
            },
        }
    }
};
