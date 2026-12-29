//! Query score explanations over borrowed snapshot inputs and real retrieval scorers.
//! The caller owns the result arena, node budget, input validation and snapshot binding.
const lowering_mod = @import("../prepare/lowering.zig");
const segment_reader_mod = @import("../../index/read/segment_reader.zig");
const search_mod = @import("../model.zig");
const query_stats = @import("../statistics.zig");
const phrase_mod = @import("../execute/phrase.zig");
const explanation = @import("explanation.zig");
const term_mod = @import("../execute/term.zig");
const norm_table_mod = @import("../score/norm_table.zig");
const similarity_mod = @import("../score/similarity.zig");
const text_mod = @import("../../json/text.zig");

const std = @import("std");

const SegmentReader = segment_reader_mod.SegmentReader;

const PhraseScorer = phrase_mod.Scorer;
const SpanScorer = lowering_mod.SpanScorer;

const TermScorer = term_mod.Scorer;

const normLen = norm_table_mod.documentLength;

fn explainScoring(context: *explanation.Context, scratch: std.mem.Allocator, frequency: f32, length: u32, stats: query_stats.Scoring, value: f32, explicit: bool) ![]const explanation.Node {
    if (stats.similarity.provider) |provider| {
        var inputs: std.ArrayList(explanation.Node) = .empty;
        try inputs.appendSlice(scratch, &.{
            try context.factor(frequency, "frequency"),
            try context.factor(@floatFromInt(length), "decoded field length"),
            try context.factor(stats.avgdl, "average field length"),
            try context.factor(stats.idf, "effective IDF sum (may be blended)"),
            try context.factor(@floatFromInt(stats.documents), "field document count"),
            try context.factor(@floatFromInt(stats.total_tokens), "field token count"),
        });
        try inputs.append(scratch, try context.factor(@floatFromInt(stats.max_doc), if (explicit) "corpus live document count" else "maximum physical document count"));
        if (stats.sum_doc_freq) |sum| try inputs.append(scratch, try context.factor(@floatFromInt(sum), "sum of document frequencies"));
        for (stats.terms, 0..) |term, term_index| {
            var factors: std.ArrayList(explanation.Node) = .empty;
            try factors.append(scratch, try context.factor(@floatFromInt(term.doc_freq), "effective document frequency"));
            if (term.total_term_freq) |ttf| try factors.append(scratch, try context.factor(@floatFromInt(ttf), "effective total term frequency"));
            if (stats.physical_terms) |physical| {
                try factors.append(scratch, try context.factor(@floatFromInt(physical[term_index].doc_freq), if (explicit) "unblended corpus document frequency" else "physical document frequency"));
                if (physical[term_index].total_term_freq) |ttf| try factors.append(scratch, try context.factor(@floatFromInt(ttf), if (explicit) "unblended corpus total term frequency" else "physical total term frequency"));
            }
            try inputs.append(scratch, try context.node(true, 0, term.text, factors.items));
        }
        const description = try std.fmt.allocPrint(scratch, "custom similarity {s} v{d}; kind={s}; pruning disabled", .{ provider.name, provider.version, @tagName(stats.kind) });
        if (!std.math.isFinite(value)) return error.InvalidScore;
        if (provider.explain) |callback| {
            var sink = similarity_mod.ExplanationSink{ .context = context, .list_allocator = scratch };
            try callback(provider.context, stats.inputs(frequency, length), &sink);
            try inputs.append(scratch, try context.node(frequency > 0, value, "provider explanation factors", sink.factors.items));
        }
        return try scratch.dupe(explanation.Node, &.{try context.node(frequency > 0, value, description, inputs.items)});
    }
    const tf = try context.node(true, stats.similarity.tf(frequency, length, stats.avgdl), "BM25 tf normalization", &.{
        try context.factor(frequency, "frequency (phrase/span may be fractional)"),
        try context.factor(@floatFromInt(length), "decoded field length"),
        try context.factor(stats.avgdl, "average field length"),
        try context.factor(stats.similarity.k1, "k1"),
        try context.factor(stats.similarity.b, "b"),
        try context.factor(stats.similarity.k1 + 1, "tf numerator scale"),
    });
    return try scratch.dupe(explanation.Node, &.{ try context.factor(stats.idf, "IDF (sum for phrase/span)"), tf });
}

/// Borrows one physical document and its prepared query statistics.
pub const Document = struct {
    lowering: *const lowering_mod.Context,
    output: *explanation.Context,
    scratch: std.mem.Allocator,
    segment: *SegmentReader,
    doc: u32,
    statistics: *const query_stats.Statistics,

    fn termDetail(self: *const Document, fid: u16, text: []const u8, stats: query_stats.Scoring, documents: u64, df: u64, boost: f32, scorer: ?search_mod.Scorer, matched: bool, unboosted: f32) !explanation.Node {
        const lowering = self.lowering;
        const context = self.output;
        const seg = self.segment;
        const doc = self.doc;
        const scratch = self.scratch;
        const frequency: f32 = if (matched) @floatFromInt(scorer.?.native(TermScorer).?.it.freq()) else 0;
        const value = unboosted * boost;
        if (!std.math.isFinite(value)) return error.InvalidScore;
        const norms = if (lowering.schema.hasNorms(fid)) seg.norm_columns[lowering.schema.normColumnOf(fid).?] else &.{};
        var details: std.ArrayList(explanation.Node) = .empty;
        try details.appendSlice(scratch, try explainScoring(context, scratch, frequency, normLen(norms, doc), stats, unboosted, self.statistics.corpus_fingerprint != null));
        try details.append(scratch, try context.factor(@floatFromInt(documents), if (self.statistics.corpus_fingerprint != null) "field document count (explicit corpus statistics)" else "field document count (physical snapshot statistics)"));
        try details.append(scratch, try context.factor(@floatFromInt(df), "document frequency (blended when applicable)"));
        try details.append(scratch, try context.factor(boost, "term boost"));
        if (lowering.schema.field(fid).type == .json) {
            if (text_mod.decode(scratch, text)) |decoded| {
                const path = try std.json.Stringify.valueAlloc(scratch, decoded.path, .{});
                return context.node(matched, value, try std.fmt.allocPrint(scratch, "{s} field={s} JSON path={s} term={s}; root string-token length", .{ if (stats.similarity.provider != null) "custom similarity" else "BM25", lowering.schema.field(fid).name, path, decoded.text }), details.items);
            } else |err| switch (err) {
                error.CorruptFile => {},
                else => return err,
            }
        }
        return context.node(matched, value, try std.fmt.allocPrint(scratch, "{s} field={s} term={s}", .{ if (stats.similarity.provider != null) "custom similarity" else "BM25", lowering.schema.field(fid).name, text }), details.items);
    }

    const Compiled = struct { scorer: ?search_mod.Scorer, result: explanation.Node };
    const Link = struct {
        pub const enabled = true;
        pub const diagnostic = true;
        owner: *const Document,
        depth: usize,
        details: *std.ArrayList(explanation.Node),
        pub fn child(link: Link, _: *const lowering_mod.Context, _: std.mem.Allocator, _: *SegmentReader, node: search_mod.Node, _: *const query_stats.Statistics, comptime _: anytype, role: lowering_mod.ChildRole) anyerror!?search_mod.Scorer {
            var compiled = try link.owner.build(node, link.depth + 1);
            compiled.result.relation = switch (role) {
                .child => .child,
                .must => .must,
                .should => .should,
                .must_not => .must_not,
                .field => .field,
            };
            try link.details.append(link.owner.scratch, compiled.result);
            return compiled.scorer;
        }
        pub fn blended(link: Link, group: search_mod.BlendedTermsNode, weighted: search_mod.WeightedTerm, child_scorer: *?search_mod.Scorer, scoring: query_stats.Scoring) anyerror!void {
            const owner = link.owner;
            const matched = if (child_scorer.*) |*sc| try sc.advance(owner.doc) and sc.doc() == owner.doc else false;
            const value = if (matched) child_scorer.*.?.score() else 0;
            const stats = group.prepared.?;
            try link.details.append(owner.scratch, try owner.termDetail(group.field, weighted.term, scoring, stats.documents, stats.doc_freq, weighted.boost, child_scorer.*, matched, value));
        }
    };

    pub fn explain(self: *const Document, node: search_mod.Node, depth: usize) anyerror!explanation.Node {
        return (try self.build(node, depth)).result;
    }
    fn build(self: *const Document, node: search_mod.Node, depth: usize) anyerror!Compiled {
        const lowering = self.lowering;
        const context = self.output;
        const seg = self.segment;
        const doc = self.doc;
        const statistics = self.statistics;
        if (depth > 64 or context.remaining == 0) return error.QueryTooComplex;
        if (seg.isDeleted(doc)) return .{ .scorer = null, .result = try context.node(false, 0, "document deleted in this snapshot", &.{}) };
        const scratch = self.scratch;
        var details: std.ArrayList(explanation.Node) = .empty;
        const link = Link{ .owner = self, .depth = depth, .details = &details };
        var scorer = try lowering.compileLinked(scratch, seg, node, statistics, .retained_scored, link);
        const matched = if (scorer) |*sc| try sc.advance(doc) and sc.doc() == doc else false;
        const value: f32 = if (matched) scorer.?.score() else 0;
        if (!std.math.isFinite(value)) return error.InvalidScore;
        var description: []const u8 = @tagName(node);
        switch (node) {
            .prepared_membership => description = "snapshot-bound document membership; zero score",
            .boolean => |boolean| {
                description = "Boolean: sum matching positive clauses; enforce required/prohibited/minimum_should_match";
                try details.append(scratch, try context.factor(@floatFromInt(boolean.minimum_should_match orelse (if (boolean.musts.len == 0) @as(u32, 1) else 0)), "minimum_should_match"));
            },
            .boost => |boost| {
                description = "product of matching child and boost";
                try details.append(scratch, try context.factor(boost.factor, "boost"));
            },
            .constant_score => {
                description = "constant score 1 when child matches";
            },
            .disjunction_max => |dismax| {
                description = "maximum matching child + tie_breaker * sum of other matching children";
                try details.append(scratch, try context.factor(dismax.tie_breaker, "tie_breaker"));
            },
            .constant_terms => {
                description = "constant score 1 when any expanded term matches";
            },
            .blended_terms => description = "sum of weighted terms sharing maximum DF and summed TTF",
            .term, .phrase => {
                const fid = if (node == .term) node.term.field else node.phrase.field;
                if (fid == null) {
                    description = "sum of matching fields";
                } else if (node == .term) {
                    const stats = statistics.terms.get(.{ .field = fid.?, .term = node.term.term }) orelse return error.CorruptFile;
                    const scoring = if (scorer) |sc| sc.native(TermScorer).?.scoring else stats.scoring;
                    const effective_df = if (scoring.terms.len != 0) scoring.terms[0].doc_freq else stats.doc_freq;
                    return .{ .scorer = scorer, .result = try self.termDetail(fid.?, node.term.term, scoring, statistics.fields[fid.?].documents, effective_df, 1, scorer, matched, value) };
                } else if (node.phrase.terms.len == 1) {
                    // The lowering link already owns the single term detail.
                } else if (matched) {
                    const phrase: *PhraseScorer = scorer.?.native(PhraseScorer).?;
                    description = if (phrase.score_stats.similarity.provider != null) "custom similarity over phrase frequency" else "BM25 phrase: IDF sum * normalized sloppy phrase frequency";
                    try details.appendSlice(scratch, try explainScoring(context, scratch, phrase.cur_freq, normLen(phrase.norms, doc), phrase.score_stats, value, self.statistics.corpus_fingerprint != null));
                    try details.append(scratch, try context.factor(@floatFromInt(node.phrase.slop), "allowed slop"));
                } else description = "phrase did not match its terms and positional constraints";
            },
            .span, .interval => if (matched) {
                const span: *SpanScorer = scorer.?.native(SpanScorer).?;
                if (node == .span) {
                    description = if (span.similarity.provider != null) "custom similarity over span frequency" else "BM25 span: positive unique-term IDF sum * normalized span frequency";
                    try details.appendSlice(scratch, try explainScoring(context, scratch, span.frequency, normLen(span.norms, doc), span.score_stats, value, self.statistics.corpus_fingerprint != null));
                    for (span.score_stats.terms) |term| if (term.field) |fid| {
                        if (fid != node.span.field) try details.append(scratch, try context.factor(@floatFromInt(term.doc_freq), try std.fmt.allocPrint(scratch, "source field={s} term={s}; source-field IDF, target-field length", .{ lowering.schema.field(fid).name, term.text })));
                    };
                } else {
                    description = "minimal interval saturation/sigmoid: frequency^exponent / (frequency^exponent + pivot^exponent)";
                    try details.append(scratch, try context.factor(span.frequency, "minimal interval frequency"));
                    try details.append(scratch, try context.factor(node.interval.pivot, "pivot"));
                    try details.append(scratch, try context.factor(node.interval.exponent, "exponent"));
                }
            },
            .ip_range => description = "inclusive canonical IP range; constant score 1",
            .point_range => description = "inclusive correlated point box; constant score 1",
            .i64_point_range => description = "inclusive exact signed 64-bit correlated point box; constant score 1",
            .u64_point_range => description = "inclusive exact unsigned 64-bit correlated point box; constant score 1",
            .geo_box => description = "quantized WGS84 box with dateline union; constant score 1",
            .geo_distance => description = "quantized spherical point distance; constant score 1",
            .geo_polygons => description = "quantized point polygon union excluding holes; constant score 1",
            .geo_shape => |q| description = switch (q.relation) {
                .intersects => "at least one current geometry intersects; boundary contact included; constant score 1",
                .disjoint => "present current geometries are all disjoint; constant score 1",
                .covers => "one current geometry covers the query including its boundary; constant score 1",
                .covered_by => "one current geometry is covered by the query including its boundary; constant score 1",
            },
            .json_path => description = "typed JSON path predicate over flattened values; constant score 1",
            .json_nested => description = "correlated typed JSON predicates within one object occurrence; constant score 1",
            .range => description = "inclusive numeric range with field presence; constant score 1",
            .exists => description = "field presence; constant score 1",
            .match_all => description = "live document; constant score 1",
            .match_none => description = "query matches no documents",
            .multi_term => return error.InvalidQuery, // Preparation must have rewritten it.
        }
        return .{ .scorer = scorer, .result = try context.node(matched, value, description, details.items) };
    }
};
