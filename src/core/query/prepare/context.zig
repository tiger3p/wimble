//! Snapshot-borrowed query rewrite and statistics preparation. No IndexReader dependency.

const term_dict_codec = @import("../../storage/terms.zig");
const execution_mod = @import("../../runtime/execution.zig");
const search_mod = @import("../model.zig");
const query_stats = @import("../statistics.zig");
const schema_mod = @import("../../model/schema.zig");
const segment_reader_mod = @import("../../index/read/segment_reader.zig");
const posting_codec = @import("../../storage/postings.zig");
const spans = @import("../spans.zig");
const term_selection_mod = @import("term_selection.zig");
const similarity_mod = @import("../score/similarity.zig");
const multiterm_mod = @import("../multiterm.zig");
const text_mod = @import("../../json/text.zig");
const geo_mod = @import("../../spatial/geo.zig");
const fields_mod = @import("../../json/fields.zig");
const nested_mod = @import("../../json/nested.zig");
const shape_mod = @import("../../spatial/shape.zig");

const budget_mod = @import("budget.zig");
const positional = @import("positional.zig");
const corpus_mod = @import("../corpus.zig");

const std = @import("std");
const membership_mod = @import("../membership.zig");

const Allocator = std.mem.Allocator;

const Schema = schema_mod.Schema;
const SegmentReader = segment_reader_mod.SegmentReader;

pub const Prepared = struct {
    root: search_mod.Node,
    statistics: *const query_stats.Statistics,
    demand: StatisticsDemand = .full,
    identity_similarity: similarity_mod.BM25 = .{},
    local_constant_terms: usize = 0,
    pub fn satisfies(self: Prepared, minimum: StatisticsDemand) bool {
        return switch (minimum) {
            .membership => true,
            .collection => self.demand != .membership,
            .full => self.demand == .full,
        };
    }
};

pub const CompileError = error{ ExternalAnalyzerFailure, OutOfMemory, CorruptFile, MalformedVarint, WriteFailed, InvalidQuery, InvalidCorpus, InvalidGeo, TooManyTerms, QueryTooComplex, SearchCancelled, StaleMembership, TooManyReaders };
const QueryBudget = budget_mod.Budget;
pub const StatisticsDemand = enum { full, collection, membership };

pub fn scoreCanBeDeferred(node: search_mod.Node) bool {
    return switch (node) {
        .constant_terms, .term, .match_all, .match_none, .exists, .range, .ip_range, .point_range, .i64_point_range, .u64_point_range, .geo_box, .geo_distance, .geo_polygons, .json_path, .json_nested, .geo_shape, .prepared_membership => true,
        .boolean => |b| blk: {
            for (b.musts) |child| if (!scoreCanBeDeferred(child)) break :blk false;
            for (b.shoulds) |child| if (!scoreCanBeDeferred(child)) break :blk false;
            for (b.must_nots) |child| if (!scoreCanBeDeferred(child)) break :blk false;
            break :blk true;
        },
        .disjunction_max => |d| blk: {
            for (d.queries) |child| if (!scoreCanBeDeferred(child)) break :blk false;
            break :blk true;
        },
        .constant_score => |child| scoreCanBeDeferred(child.*),
        else => false,
    };
}

pub fn fixedPageScore(node: search_mod.Node) ?f32 {
    return switch (node) {
        .match_all, .range, .exists, .constant_score, .constant_terms, .json_nested, .geo_shape => 1,
        else => null,
    };
}

pub fn termInfo(seg: *SegmentReader, fid: u16, term: []const u8) CompileError!?term_dict_codec.TermInfo {
    return termInfoAt(seg, try seg.term_dict.lookup(fid, term));
}
fn termInfoAt(seg: *SegmentReader, found: ?u64) CompileError!?term_dict_codec.TermInfo {
    const offset = found orelse return null;
    return .{ .postings_offset = offset, .doc_freq = try posting_codec.postingsDocFreqSource(seg.idx_reader.byteSource(), offset) };
}

pub const FieldScope = struct {
    schema: *const Schema,
    selected: ?u16,
    cursor: u16 = 0,
    pub fn init(schema: *const Schema, want: ?u16) !FieldScope {
        if (want) |fid| if (fid >= schema.numFields()) return error.InvalidQuery;
        return .{ .schema = schema, .selected = want };
    }

    pub fn next(self: *FieldScope) ?u16 {
        if (self.selected) |fid| {
            if (self.cursor != 0) return null;
            self.cursor = 1;
            return fid;
        }
        while (self.cursor < self.schema.numFields()) {
            const fid = self.cursor;
            self.cursor += 1;
            const def = self.schema.field(fid);
            if (def.indexed and (def.type == .text or def.type == .string)) return fid;
        }
        return null;
    }
};

pub const Context = struct {
    schema: *const Schema,
    segments: []SegmentReader,
    corpus: ?*const corpus_mod.PreparedCorpus = null,
    // Supplied only by the reader-bound exact-term seek of this root.
    exact_term_offsets: ?[]const ?u64 = null,
    /// When set by `IndexReader.prepareWith(..., .{ .allow_embedded_membership = true })`,
    /// `Node.prepared_membership` leaves inside Boolean/DisMax trees are validated
    /// against this snapshot hash and retained into `retained_memberships`.
    snapshot_hash: ?[32]u8 = null,
    retained_memberships: ?*std.ArrayList(*membership_mod.PreparedMembership) = null,
    retain_alloc: ?Allocator = null,

    /// Both local dictionary selection and explicit global selection use this builder.
    fn finishRewrite(self: Context, arena: Allocator, q: multiterm_mod.Query, selected: []const *const term_selection_mod.Candidate, documents: u64, total_tokens: u64) CompileError!search_mod.Node {
        if (q.rewrite == .top_terms_blended) {
            const terms = try arena.alloc(search_mod.WeightedTerm, selected.len);
            var df: u64 = 0;
            for (selected, terms) |candidate, *out| {
                out.* = .{ .term = try arena.dupe(u8, candidate.term), .boost = @max(@as(f32, 0), candidate.boost) };
                df = @max(df, if (self.corpus) |corpus| (corpus.term(q.field, candidate.term) orelse return error.InvalidCorpus).df else candidate.doc_freq);
            }
            if (df > documents) return error.CorruptFile;
            return .{ .blended_terms = .{ .field = q.field, .terms = terms, .prepared = .{ .doc_freq = df, .documents = documents, .total_tokens = total_tokens } } };
        }
        if (q.rewrite == .constant_score) {
            return .{ .constant_terms = .{ .field = q.field, .terms = selected } };
        }
        const terms = try arena.alloc(search_mod.Node, selected.len);
        for (selected, terms) |candidate, *out| {
            const child = try arena.create(search_mod.Node);
            child.* = .{ .term = .{ .field = q.field, .term = try arena.dupe(u8, candidate.term) } };
            if (q.rewrite == .top_terms_boost) {
                const constant = try arena.create(search_mod.Node);
                constant.* = .{ .constant_score = child };
                out.* = .{ .boost = .{ .query = constant, .factor = @max(@as(f32, 0), candidate.boost) } };
            } else out.* = .{ .boost = .{ .query = child, .factor = @max(@as(f32, 0), candidate.boost) } };
        }
        return .{ .boolean = .{ .shoulds = terms } };
    }
    fn resolveRegexNormalizer(self: Context, query: multiterm_mod.Query) CompileError!multiterm_mod.Query {
        var local = query;
        const norm = local.regex_options.normalization_provider orelse return local;
        const spec = norm.deferred_provider orelse return local;
        for (self.schema.providers.items) |provider| {
            if (std.mem.eql(u8, provider.spec.id, spec.id)) {
                if (provider.spec.version != spec.version) return error.ExternalAnalyzerFailure;
                var live = provider.normalizer orelse return error.ExternalAnalyzerFailure;
                live.context = norm.context;
                local.regex_options.normalization_provider = live;
                return local;
            }
        }
        return error.ExternalAnalyzerFailure;
    }
    fn prepareCorpusRewrite(self: Context, arena: Allocator, query: multiterm_mod.Query, budget: *QueryBudget, corpus: *const corpus_mod.PreparedCorpus) CompileError!search_mod.Node {
        const names = corpus.rewrite(corpus_mod.rewriteKey(query)) orelse return error.InvalidCorpus;
        if (names.len > query.max_expansions) return error.TooManyTerms;
        const cost: usize = switch (query.rewrite) {
            .constant_score => 1,
            .top_terms_boost => 3,
            else => 2,
        };
        if (names.len > (budget.remainingNodes() -| 2) / cost) return error.QueryTooComplex;
        var local = try self.resolveRegexNormalizer(query);
        local.max_work = @min(query.max_work, budget.remainingWork());
        var matcher = try multiterm_mod.Matcher.init(arena, local);
        defer matcher.deinit();
        const def = self.schema.field(query.field);
        const path_prefix = if (query.json_path) |path| text_mod.prefix(arena, path, def.json_options) catch |err| return switch (err) {
            error.OutOfMemory, error.SearchCancelled, error.QueryTooComplex => |known| known,
            else => error.InvalidQuery,
        } else "";
        var scoped = text_mod.ScopedMatcher{ .matcher = &matcher, .path_prefix = path_prefix };
        const selected = try arena.alloc(*term_selection_mod.Candidate, names.len);
        for (names, selected) |text, *out| {
            const global = corpus.term(query.field, text) orelse return error.InvalidCorpus;
            if (global.df == 0) return error.InvalidCorpus;
            scoped.resetPath();
            for (text) |byte| if (!try scoped.push(byte)) return error.InvalidCorpus;
            if (!scoped.accept()) return error.InvalidCorpus;
            const boost = matcher.boost();
            if (!std.math.isFinite(boost) or boost < 0) return error.InvalidCorpus;
            try budget.addTermBytes(text.len);
            const candidate = try arena.create(term_selection_mod.Candidate);
            candidate.* = .{ .term = try arena.dupe(u8, text), .boost = boost, .doc_freq = 0 };
            out.* = candidate;
        }
        // Constant-term lowering consumes physical source evidence directly.
        // Other rewrites resolve sources once during ordinary statistics preparation.
        if (query.rewrite == .constant_score and names.len != 0) {
            var names_sorted = query.kind == .prefix and names.len >= 32;
            if (names_sorted) {
                for (1..names.len) |i| {
                    if (!std.mem.lessThan(u8, names[i - 1], names[i])) {
                        names_sorted = false;
                        break;
                    }
                }
            }
            if (names_sorted) {
                const prefix_buf = try arena.alloc(u8, @import("../../storage/terms.zig").max_term_len);
                const literal = try matcher.literalPrefix(prefix_buf);
                var walk_scoped = text_mod.ScopedMatcher{ .matcher = &matcher, .path_prefix = path_prefix, .literal_prefix = literal };
                const last_name = names[names.len - 1];
                for (self.segments, 0..) |*segment, ordinal| {
                    walk_scoped.resetPath();
                    var it = segment.term_dict.iterateWithAllocator(query.field, arena);
                    defer it.deinit();
                    if (query.kind == .prefix or path_prefix.len != 0 or literal.len != 0) {
                        try it.seekPrefixPartsFiltered(&.{ path_prefix, literal }, &walk_scoped);
                    }
                    var ni: usize = 0;
                    while (try it.nextFiltered(&walk_scoped)) |entry| {
                        try budget.addWork(1 + entry.term.len);
                        if (std.mem.lessThan(u8, last_name, entry.term)) break;
                        while (ni < names.len and std.mem.lessThan(u8, names[ni], entry.term)) : (ni += 1) {}
                        if (ni >= names.len) break;
                        if (std.mem.eql(u8, names[ni], entry.term)) {
                            const df = try posting_codec.postingsDocFreqSource(segment.idx_reader.byteSource(), entry.postings_offset);
                            if (df == 0 or df > segment.meta.doc_counts[query.field]) return error.CorruptFile;
                            const source = term_selection_mod.Source{ .segment = ordinal, .offset = entry.postings_offset, .doc_freq = df };
                            const candidate = selected[ni];
                            candidate.doc_freq = std.math.add(u64, candidate.doc_freq, df) catch return error.CorruptFile;
                            if (candidate.first_source == null) candidate.first_source = source else try candidate.more_sources.append(arena, source);
                            ni += 1;
                            if (ni >= names.len) break;
                        }
                    }
                }
            } else {
                for (self.segments, 0..) |*segment, ordinal| {
                    for (names, selected) |text, candidate| {
                        try budget.addWork(1 + text.len);
                        if (try termInfo(segment, query.field, text)) |info| {
                            if (info.doc_freq == 0 or info.doc_freq > segment.meta.doc_counts[query.field]) return error.CorruptFile;
                            const source = term_selection_mod.Source{ .segment = ordinal, .offset = info.postings_offset, .doc_freq = info.doc_freq };
                            candidate.doc_freq = std.math.add(u64, candidate.doc_freq, info.doc_freq) catch return error.CorruptFile;
                            if (candidate.first_source == null) candidate.first_source = source else try candidate.more_sources.append(arena, source);
                        }
                    }
                }
            }
        }
        try budget.addWork(matcher.work);
        try budget.addNodes(names.len * cost + 2);
        if (names.len == 0) return .match_none;
        const field = corpus.fieldStats()[query.field];
        return self.finishRewrite(arena, query, selected, field.documents, field.tokens);
    }

    pub fn prepareQuery(self: Context, arena: Allocator, query: search_mod.Query) CompileError!Prepared {
        return self.prepareQueryDemand(arena, query, .full);
    }
    pub fn prepareQueryDemand(self: Context, arena: Allocator, query: search_mod.Query, demand: StatisticsDemand) CompileError!Prepared {
        try execution_mod.charge(1);
        try query.similarity.validate();
        var identity_similarity = query.similarity;
        if (identity_similarity.provider) |*provider| {
            provider.name = try arena.dupe(u8, provider.name);
            provider.context = try arena.dupe(u8, provider.context);
        }
        var owned_similarity = identity_similarity;
        // Membership demand never produces a score, so the similarity
        // specification's provider is dead weight there: keeping it would
        // compile scored unions for counting and unscored visiting.
        if (demand == .membership) owned_similarity.provider = null;
        var budget: QueryBudget = .{};
        const root = try self.prepareNode(arena, query.root, 0, &budget);
        // Score-free preparation has no term statistics: membership lowering
        // and count planning do not consume a field table on that path.
        // Primitive predicates also need none under full demand. Scored,
        // provider and span consumers retain their existing field table.
        const needs_stats = needsStatistics(root, demand, owned_similarity.provider != null);
        const collection_unused = !needs_stats or (owned_similarity.provider == null and collectionStatisticsUnused(root));
        const statistics = try arena.create(query_stats.Statistics);
        statistics.* = .{ .similarity = owned_similarity, .fields = if (collection_unused) &.{} else try arena.alloc(query_stats.Field, self.schema.numFields()) };
        if (self.corpus) |corpus| statistics.corpus_fingerprint = corpus.fingerprint();
        // Reusable/explain preparation retains full statistics. One-shot
        // collection may omit BM25 preparation when the score is constant and
        // the entire matching tree supports score-free execution.
        if (!needs_stats) {
            return .{ .root = root, .statistics = statistics, .demand = demand, .identity_similarity = identity_similarity, .local_constant_terms = budget.local_constant_terms };
        }
        // Reusable preparation promises the statistics its immutable rewritten
        // consumers need, not a corpus-wide scan for predicates with no term
        // scorer. Range rewriting has already turned lexical ranges into term
        // nodes. Keep validation, owned similarity and the normal statistics
        // checkpoint; custom providers retain their existing full preparation.
        if (collection_unused) {
            try self.collectStatistics(arena, statistics, root, &budget, demand);
            return .{ .root = root, .statistics = statistics, .demand = demand, .identity_similarity = identity_similarity, .local_constant_terms = budget.local_constant_terms };
        }
        if (self.corpus) |corpus| {
            @memcpy(statistics.fields, corpus.fieldStats());
        } else {
            @memset(statistics.fields, .{});
            for (self.segments) |seg| for (statistics.fields, 0..) |*field, fid| {
                if (seg.meta.doc_counts[fid] > seg.meta.num_docs) return error.CorruptFile;
                field.documents += seg.meta.doc_counts[fid];
                field.tokens += seg.meta.total_tokens[fid];
                field.max_doc += seg.meta.num_docs;
                if (field.sum_doc_freq) |*sum| sum.* = std.math.add(u64, sum.*, seg.term_stats.field(@intCast(fid)).?.sum_doc_freq) catch return error.CorruptFile;
            };
            for (statistics.fields) |*field| if (field.documents > 0) {
                field.avgdl = @as(f32, @floatFromInt(field.tokens)) / @as(f32, @floatFromInt(field.documents));
            };
        }
        try self.collectStatistics(arena, statistics, root, &budget, demand);
        return .{ .root = root, .statistics = statistics, .demand = demand, .identity_similarity = identity_similarity, .local_constant_terms = budget.local_constant_terms };
    }
    fn addStatistics(self: Context, arena: Allocator, statistics: *query_stats.Statistics, fid: u16, term: []const u8, budget: *QueryBudget) CompileError!void {
        return self.addStatisticsSource(arena, statistics, fid, term, budget, null);
    }
    fn addStatisticsSource(self: Context, arena: Allocator, statistics: *query_stats.Statistics, fid: u16, term: []const u8, budget: *QueryBudget, source: ?*const term_selection_mod.Candidate) CompileError!void {
        try execution_mod.charge(1);
        const key = query_stats.Key{ .field = fid, .term = term };
        if (statistics.terms.contains(key)) return;
        if (statistics.terms.count() >= 65536 or term.len > 16 * 1024 * 1024 - statistics.term_bytes) return error.QueryTooComplex;
        var df: u64 = 0;
        var first_source: ?query_stats.TermSources.Source = null;
        var more_sources: std.ArrayList(query_stats.TermSources.Source) = .empty;
        errdefer more_sources.deinit(arena);
        var ttf: ?u64 = if (self.corpus == null and statistics.similarity.provider != null and statistics.similarity.provider.?.requires_ttf) 0 else null;
        if (ttf == null and source != null) {
            df = source.?.doc_freq;
        } else for (self.segments, 0..) |*seg, ordinal| {
            const work = 1 + term.len;
            try budget.addWork(work);
            const info: ?term_dict_codec.TermInfo = if (source) |candidate|
                if (candidate.source(ordinal)) |location| .{ .postings_offset = location.offset, .doc_freq = location.doc_freq } else null
            else if (self.exact_term_offsets) |offsets|
                try termInfoAt(seg, offsets[ordinal])
            else
                try termInfo(seg, fid, term);
            if (info) |local_info| {
                const offset = local_info.postings_offset;
                const local_df = local_info.doc_freq;
                if (local_df == 0 or local_df > seg.meta.doc_counts[fid]) return error.CorruptFile;
                df += local_df;
                if (source == null) {
                    const location = query_stats.TermSources.Source{ .segment = ordinal, .offset = offset, .doc_freq = local_df };
                    if (first_source == null) first_source = location else try more_sources.append(arena, location);
                }
                if (ttf) |*total| {
                    const local_ttf = try posting_codec.postingsTotalTermFreqSource(
                        seg.idx_reader.byteSource(),
                        seg.pos_reader.byteSource(),
                        offset,
                        self.schema.field(fid).positions,
                    );
                    if (local_ttf < local_df) return error.CorruptFile;
                    total.* = std.math.add(u64, total.*, local_ttf) catch return error.CorruptFile;
                    statistics.ttf_cache_hits += 1;
                }
            }
        }
        const field = statistics.fields[fid];
        if (self.corpus == null and df > field.documents) return error.CorruptFile;
        const global = if (self.corpus) |corpus| corpus.term(fid, term) orelse return error.InvalidCorpus else null;
        try statistics.terms.putPhysical(arena, key, .{ .doc_freq = df, .scoring = .{ .idf = similarity_mod.bm25Idf(field.documents, if (global) |value| value.df else df), .avgdl = field.avgdl, .similarity = statistics.similarity, .field = fid, .documents = field.documents, .max_doc = field.max_doc, .sum_doc_freq = field.sum_doc_freq, .total_tokens = field.tokens } }, .{ .text = term, .doc_freq = df, .total_term_freq = ttf }, if (source) |candidate|
            .{ .first = candidate.first_source, .more = candidate.more_sources.items }
        else
            .{ .first = first_source, .more = more_sources.items });
        if (global) |value| {
            const scoring = &statistics.terms.getPtr(key).?.scoring;
            const effective = try arena.alloc(similarity_mod.Term, 1);
            effective[0] = .{ .text = term, .doc_freq = value.df, .total_term_freq = value.ttf };
            scoring.terms = effective;
        }
        statistics.term_bytes += term.len;
    }
    fn collectSpanStatistics(self: Context, arena: Allocator, statistics: *query_stats.Statistics, fid: u16, source: spans.Source, budget: *QueryBudget) CompileError!void {
        try execution_mod.charge(1);
        switch (source) {
            .field_mask => |masked| try self.collectSpanStatistics(arena, statistics, masked.field, masked.source.*, budget),
            .extend => |v| try self.collectSpanStatistics(arena, statistics, fid, v.source.*, budget),
            .positioned => |p| for (p.terms) |term| try self.addStatistics(arena, statistics, fid, term, budget),
            .relation => |relation| {
                try self.collectSpanStatistics(arena, statistics, fid, relation.source.*, budget);
                try self.collectSpanStatistics(arena, statistics, fid, relation.reference.*, budget);
            },
            .term => |term| try self.addStatistics(arena, statistics, fid, term, budget),
            .or_sources, .phrase => |children| for (children) |child| {
                try self.collectSpanStatistics(arena, statistics, fid, child, budget);
            },
            .near => |near| for (near.sources) |child| {
                try self.collectSpanStatistics(arena, statistics, fid, child, budget);
            },
            .repeating => |repeat| try self.collectSpanStatistics(arena, statistics, fid, repeat.source.*, budget),
            .filter => |filter| try self.collectSpanStatistics(arena, statistics, fid, filter.source.*, budget),
            .position_range => |range| try self.collectSpanStatistics(arena, statistics, fid, range.source.*, budget),
            .excluding => |exclude| {
                try self.collectSpanStatistics(arena, statistics, fid, exclude.include.*, budget);
                try self.collectSpanStatistics(arena, statistics, fid, exclude.exclude.*, budget);
            },
            .containing, .within => |pair| {
                try self.collectSpanStatistics(arena, statistics, fid, pair.big.*, budget);
                try self.collectSpanStatistics(arena, statistics, fid, pair.little.*, budget);
            },
            .none => {},
        }
    }
    fn needsStatistics(node: search_mod.Node, demand: StatisticsDemand, has_provider: bool) bool {
        if (demand == .full or has_provider) return true;
        return !(demand == .membership or fixedPageScore(node) != null) or !scoreCanBeDeferred(node);
    }
    fn collectionStatisticsUnused(node: search_mod.Node) bool {
        return switch (node) {
            .match_all, .match_none, .exists, .range, .ip_range, .point_range, .i64_point_range, .u64_point_range, .prepared_membership => true,
            else => false,
        };
    }
    fn collectStatistics(self: Context, arena: Allocator, statistics: *query_stats.Statistics, node: search_mod.Node, budget: *QueryBudget, demand: StatisticsDemand) CompileError!void {
        try execution_mod.charge(1);
        // Carry score demand through the tree, just as compilation does. A
        // constant child of a scored union still needs matching metadata, but
        // not BM25 tables. Enumeration metadata has a separate owner above.
        // Public reusable/explain preparation and custom providers retain the
        // full statistics contract; unsupported membership nodes retain it too.
        if (!needsStatistics(node, demand, statistics.similarity.provider != null)) return;
        switch (node) {
            .constant_terms => |group| for (group.terms) |term| {
                try self.addStatisticsSource(arena, statistics, group.field, term.term, budget, term);
            },
            .blended_terms => |group| for (group.terms) |term| {
                try self.addStatistics(arena, statistics, group.field, term.term, budget);
            },
            .span, .interval => {
                const fid = if (node == .span) node.span.field else node.interval.field;
                const source = if (node == .span) node.span.source else node.interval.source;
                try self.collectSpanStatistics(arena, statistics, fid, source, budget);
            },
            .term => |term| {
                if (term.field) |fid| {
                    if (fid >= self.schema.numFields()) return error.InvalidQuery;
                    try self.addStatistics(arena, statistics, fid, term.term, budget);
                } else {
                    var fields = try FieldScope.init(self.schema, null);
                    while (fields.next()) |fid| try self.addStatistics(arena, statistics, fid, term.term, budget);
                }
            },
            .phrase => |phrase| {
                if (phrase.terms.len == 0) return;
                var fields = try FieldScope.init(self.schema, phrase.field);
                while (fields.next()) |fid| {
                    const def = self.schema.field(fid);
                    if (!(phrase.terms.len == 1 and phrase.field != null) and (!def.isAnalyzed() or (phrase.terms.len > 1 and !def.positions))) continue;
                    for (phrase.terms) |term| try self.addStatistics(arena, statistics, fid, term, budget);
                }
            },
            .boolean => |boolean| inline for (.{ "musts", "shoulds", "must_nots" }) |name| {
                const negative = comptime std.mem.eql(u8, name, "must_nots");
                const child_demand: StatisticsDemand = if (demand != .full and negative) .membership else demand;
                for (@field(boolean, name)) |child| try self.collectStatistics(arena, statistics, child, budget, child_demand);
            },
            .disjunction_max => |d| for (d.queries) |child| {
                try self.collectStatistics(arena, statistics, child, budget, demand);
            },
            .boost => |boost| try self.collectStatistics(arena, statistics, boost.query.*, budget, demand),
            .constant_score => |child| try self.collectStatistics(arena, statistics, child.*, budget, if (demand != .full) .membership else demand),
            else => {},
        }
    }
    // Snapshot-wide rewrite: term selection and budgets do not depend on segment layout.
    fn prepareNode(self: Context, arena: Allocator, node: search_mod.Node, depth: usize, budget: *QueryBudget) CompileError!search_mod.Node {
        try budget.enter(depth);
        switch (node) {
            .interval => |interval| return .{ .interval = try (positional.Context{ .schema = self.schema }).prepareInterval(arena, interval, depth + 1, budget) },
            .span => |span| return .{ .span = try (positional.Context{ .schema = self.schema }).prepareSpan(arena, span, depth + 1, budget) },
            .multi_term => |q| {
                if (q.field >= self.schema.numFields() or !self.schema.field(q.field).isLexical()) return error.InvalidQuery;
                const def = self.schema.field(q.field);
                if (def.type == .json) {
                    if (!def.json_options.analyzed_strings or q.json_path == null or q.kind == .range) return error.InvalidQuery;
                } else if (q.json_path != null) return error.InvalidQuery;
                if (self.corpus) |corpus| {
                    if (corpus.rewrite(corpus_mod.rewriteKey(q)) != null or q.rewrite != .constant_score or !corpus.allowsLocalConstantScore()) {
                        return self.prepareCorpusRewrite(arena, q, budget, corpus);
                    }
                }
                if (budget.remainingWork() == 0) return error.QueryTooComplex;
                var local = try self.resolveRegexNormalizer(q);
                local.max_work = @min(q.max_work, budget.remainingWork());
                var matcher = try multiterm_mod.Matcher.init(arena, local);
                defer matcher.deinit();
                const path_prefix = if (q.json_path) |path| text_mod.prefix(arena, path, def.json_options) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.SearchCancelled => return error.SearchCancelled,
                    error.QueryTooComplex => return error.QueryTooComplex,
                    else => return error.InvalidQuery,
                } else "";
                if (path_prefix.len != 0) try matcher.charge(path_prefix.len + 1);
                var prefix_buffer: [256]u8 = undefined;
                const literal_prefix = try matcher.literalPrefix(&prefix_buffer);
                var scoped = text_mod.ScopedMatcher{ .matcher = &matcher, .path_prefix = path_prefix, .literal_prefix = literal_prefix };
                const top_terms = q.rewrite.selectsTopTerms();
                const cost: usize = switch (q.rewrite) {
                    .constant_score => 1,
                    .top_terms_boost => 3,
                    else => 2,
                };
                var selection = try term_selection_mod.Selection.init(arena, if (top_terms) @min(q.max_expansions, 1024) else q.max_expansions, top_terms, (budget.remainingNodes() -| 2) / cost, budget.remainingTermBytes());
                defer selection.deinit();
                var documents: u64 = 0;
                var total_tokens: u64 = 0;
                for (self.segments, 0..) |*seg, segment_ord| {
                    documents += seg.meta.doc_counts[q.field];
                    total_tokens += seg.meta.total_tokens[q.field];
                    scoped.resetPath();
                    var it = seg.term_dict.iterateWithAllocator(q.field, arena);
                    defer it.deinit();
                    if (q.kind == .prefix or path_prefix.len != 0 or literal_prefix.len != 0)
                        try it.seekPrefixPartsFiltered(&.{ path_prefix, literal_prefix }, &scoped);
                    while (try it.nextFiltered(&scoped)) |entry| {
                        const boost = matcher.boost();
                        if (q.rewrite == .scoring_boolean and (!std.math.isFinite(boost) or boost < 0)) return error.InvalidQuery;
                        const df = try posting_codec.postingsDocFreqSource(seg.idx_reader.byteSource(), entry.postings_offset);
                        if (df == 0 or df > seg.meta.doc_counts[q.field]) return error.CorruptFile;
                        try selection.offerSource(entry.term, boost, df, if (q.rewrite == .constant_score)
                            .{ .segment = segment_ord, .offset = entry.postings_offset, .doc_freq = df }
                        else
                            null);
                        try matcher.charge(selection.work());
                    }
                }
                if (selection.queue.count() == 0) {
                    try budget.addWork(matcher.work);
                    return .match_none;
                }
                const selected = try selection.sorted(arena);
                try matcher.charge(selection.work());
                try budget.addWork(matcher.work);
                try budget.addNodes(selected.len * cost + 2);
                try budget.addTermBytes(selection.term_bytes);
                if (self.corpus != null and q.rewrite == .constant_score) {
                    budget.local_constant_terms +|= selected.len;
                }
                const result = try self.finishRewrite(arena, q, selected, documents, total_tokens);
                if (q.rewrite == .constant_score) selection.releaseAll();
                return result;
            },
            .constant_terms => return error.InvalidQuery,
            .prepared_membership => |membership| {
                const expected_snapshot = self.snapshot_hash orelse return error.InvalidQuery;
                const retained_list = self.retained_memberships orelse return error.InvalidQuery;
                const retain_alloc = self.retain_alloc orelse return error.InvalidQuery;
                if (!std.mem.eql(u8, &expected_snapshot, &membership.snapshot())) return error.StaleMembership;
                const owned = try membership.retain();
                errdefer owned.release();
                try retained_list.append(retain_alloc, owned);
                return .{ .prepared_membership = owned };
            },
            .blended_terms => |group| {
                if (group.prepared != null or group.field >= self.schema.numFields() or !self.schema.field(group.field).isLexical()) return error.InvalidQuery;
                if (group.terms.len > (budget.remainingNodes() -| 2) / 2) return error.QueryTooComplex;
                var documents: u64 = 0;
                var total_tokens: u64 = 0;
                if (self.corpus) |corpus| {
                    documents = corpus.fieldStats()[group.field].documents;
                    total_tokens = corpus.fieldStats()[group.field].tokens;
                } else for (self.segments) |seg| {
                    documents += seg.meta.doc_counts[group.field];
                    total_tokens += seg.meta.total_tokens[group.field];
                }
                var df: u64 = 0;
                for (group.terms) |weighted| {
                    if (weighted.term.len > term_dict_codec.max_term_len or !std.unicode.utf8ValidateSlice(weighted.term) or !std.math.isFinite(weighted.boost) or weighted.boost < 0) return error.InvalidQuery;
                    try budget.addTermBytes(weighted.term.len);
                    var term_df: u64 = 0;
                    if (self.corpus) |corpus| {
                        term_df = (corpus.term(group.field, weighted.term) orelse return error.InvalidCorpus).df;
                    } else for (self.segments) |*seg| {
                        const work = 1 + weighted.term.len;
                        try budget.addWork(work);
                        if (try seg.term_dict.lookup(group.field, weighted.term)) |offset| {
                            const local_df = try posting_codec.postingsDocFreqSource(seg.idx_reader.byteSource(), offset);
                            if (local_df == 0 or local_df > seg.meta.num_docs) return error.CorruptFile;
                            term_df += local_df;
                        }
                    }
                    df = @max(df, term_df);
                }
                if (df > documents) return error.CorruptFile;
                try budget.addNodes(group.terms.len * 2);
                if (group.terms.len == 0) return .match_none;
                var prepared = group;
                const terms = try arena.alloc(search_mod.WeightedTerm, group.terms.len);
                for (group.terms, terms) |term, *out| out.* = .{ .term = try arena.dupe(u8, term.term), .boost = term.boost };
                prepared.terms = terms;
                prepared.prepared = .{ .doc_freq = df, .documents = documents, .total_tokens = total_tokens };
                return .{ .blended_terms = prepared };
            },
            .boolean => |b| {
                var result = b;
                inline for (.{ "musts", "shoulds", "must_nots" }) |name| {
                    const children = @field(b, name);
                    if (children.len > budget.remainingNodes()) return error.QueryTooComplex;
                    const prepared = try arena.alloc(search_mod.Node, children.len);
                    for (children, prepared) |child, *out| out.* = try self.prepareNode(arena, child, depth + 1, budget);
                    @field(result, name) = prepared;
                }
                return .{ .boolean = result };
            },
            .disjunction_max => |d| {
                if (!std.math.isFinite(d.tie_breaker) or d.tie_breaker < 0 or d.tie_breaker > 1) return error.InvalidQuery;
                if (d.queries.len > budget.remainingNodes()) return error.QueryTooComplex;
                const children = try arena.alloc(search_mod.Node, d.queries.len);
                for (d.queries, children) |child, *out| out.* = try self.prepareNode(arena, child, depth + 1, budget);
                return .{ .disjunction_max = .{ .queries = children, .tie_breaker = d.tie_breaker } };
            },
            .boost => |b| {
                if (!std.math.isFinite(b.factor) or b.factor < 0) return error.InvalidQuery;
                const child = try arena.create(search_mod.Node);
                child.* = try self.prepareNode(arena, b.query.*, depth + 1, budget);
                return .{ .boost = .{ .query = child, .factor = b.factor } };
            },
            .constant_score => |child| {
                const prepared = try arena.create(search_mod.Node);
                prepared.* = try self.prepareNode(arena, child.*, depth + 1, budget);
                return .{ .constant_score = prepared };
            },
            .term => |t| {
                if (t.field) |fid| if (fid >= self.schema.numFields()) return error.InvalidQuery;
                if (t.term.len > term_dict_codec.max_term_len or !std.unicode.utf8ValidateSlice(t.term)) return error.InvalidQuery;
                try budget.addTermBytes(t.term.len);
                return .{ .term = .{ .field = t.field, .term = try arena.dupe(u8, t.term) } };
            },
            .phrase => |ph| {
                if (ph.field) |fid| if (fid >= self.schema.numFields()) return error.InvalidQuery;
                if (ph.terms.len > 64) return error.InvalidQuery;
                if (ph.positions.len != 0) {
                    if (ph.positions.len != ph.terms.len) return error.InvalidQuery;
                    for (ph.positions[1..], 1..) |pos, i| if (pos <= ph.positions[i - 1]) return error.InvalidQuery;
                }
                for (ph.terms) |text| {
                    if (text.len > term_dict_codec.max_term_len or !std.unicode.utf8ValidateSlice(text)) return error.InvalidQuery;
                    try budget.addTermBytes(text.len);
                }
                var result = ph;
                const terms = try arena.alloc([]const u8, ph.terms.len);
                for (ph.terms, terms) |term, *out| out.* = try arena.dupe(u8, term);
                result.terms = terms;
                result.positions = try arena.dupe(u32, ph.positions);
                return .{ .phrase = result };
            },
            .exists => |fid| {
                if (fid >= self.schema.numFields()) return error.InvalidQuery;
                return node;
            },
            .ip_range => |rg| {
                if (rg.field >= self.schema.numFields() or self.schema.field(rg.field).type != .ip) return error.InvalidQuery;
                if (std.mem.order(u8, &rg.min, &rg.max) == .gt) return error.InvalidQuery;
                return node;
            },
            .point_range => |rg| {
                if (rg.field >= self.schema.numFields()) return error.InvalidQuery;
                const def = self.schema.field(rg.field);
                if (def.type != .point or rg.min.len != def.dimensions or rg.max.len != def.dimensions) return error.InvalidQuery;
                for (rg.min, rg.max) |low, high| if (!std.math.isFinite(low) or !std.math.isFinite(high) or low > high) return error.InvalidQuery;
                try budget.addTermBytes(rg.min.len * 16);
                return .{ .point_range = .{ .field = rg.field, .min = try arena.dupe(f64, rg.min), .max = try arena.dupe(f64, rg.max) } };
            },
            inline .i64_point_range, .u64_point_range => |rg, tag| {
                const T = if (tag == .u64_point_range) u64 else i64;
                const expected_type: schema_mod.FieldType = if (T == u64) .u64_point else .i64_point;
                if (rg.field >= self.schema.numFields()) return error.InvalidQuery;
                const def = self.schema.field(rg.field);
                if (def.type != expected_type or rg.min.len != def.dimensions or rg.max.len != def.dimensions) return error.InvalidQuery;
                for (rg.min, rg.max) |low, high| if (low > high) return error.InvalidQuery;
                try budget.addTermBytes(rg.min.len * 16);
                var owned = rg;
                owned.min = try arena.dupe(T, rg.min);
                owned.max = try arena.dupe(T, rg.max);
                return @unionInit(search_mod.Node, @tagName(tag), owned);
            },
            .geo_box => |q| {
                if (q.field >= self.schema.numFields() or self.schema.field(q.field).type != .geo_point) return error.InvalidQuery;
                _ = try geo_mod.boxes(q);
                return node;
            },
            .geo_distance => |q| {
                if (q.field >= self.schema.numFields() or self.schema.field(q.field).type != .geo_point) return error.InvalidQuery;
                _ = try geo_mod.distanceBounds(q);
                return node;
            },
            .geo_polygons => |q| {
                if (q.field >= self.schema.numFields() or self.schema.field(q.field).type != .geo_point) return error.InvalidQuery;
                const geo = geo_mod;
                try geo.validate(q);
                const descriptors = q.polygons.len * @sizeOf(geo.Polygon);
                try budget.addTermBytes(descriptors);
                const polygons = try arena.alloc(geo.Polygon, q.polygons.len);
                for (polygons, q.polygons) |*owned, polygon| {
                    const hole_bytes = polygon.holes.len * @sizeOf(geo.Ring);
                    try budget.addTermBytes(hole_bytes);
                    const holes = try arena.alloc(geo.Ring, polygon.holes.len);
                    try budget.addTermBytes(polygon.shell.len * @sizeOf(geo.Point));
                    owned.* = .{ .shell = try arena.dupe(geo.Point, polygon.shell), .holes = holes };
                    for (holes, polygon.holes) |*dst, hole| {
                        try budget.addTermBytes(hole.len * @sizeOf(geo.Point));
                        dst.* = try arena.dupe(geo.Point, hole);
                    }
                }
                return .{ .geo_polygons = .{ .field = q.field, .polygons = polygons } };
            },
            .json_nested => |q| {
                if (q.field >= self.schema.numFields() or self.schema.field(q.field).type != .json) return error.InvalidQuery;
                return .{ .json_nested = nested_mod.prepare(arena, q, self.schema.field(q.field).json_options, depth, budget) catch |err| return switch (err) {
                    error.OutOfMemory, error.InvalidQuery, error.QueryTooComplex, error.SearchCancelled => |known| known,
                    else => error.InvalidQuery,
                } };
            },
            .geo_shape => |q| {
                if (q.field >= self.schema.numFields() or self.schema.field(q.field).type != .geo_shape) return error.InvalidQuery;
                const prepared = shape_mod.prepare(arena, q) catch |err| return switch (err) {
                    error.OutOfMemory, error.QueryTooComplex, error.SearchCancelled => |known| known,
                    else => error.InvalidQuery,
                };
                try budget.addTermBytes(prepared.input.encoded.len);
                return .{ .geo_shape = prepared };
            },
            .json_path => |q| {
                if (q.field >= self.schema.numFields() or self.schema.field(q.field).type != .json) return error.InvalidQuery;
                var bytes: usize = 0;
                if (q.path.len > 128) return error.QueryTooComplex;
                for (q.path) |s| bytes = std.math.add(usize, bytes, s.len +| 12) catch return error.QueryTooComplex;
                switch (q.predicate) {
                    .equal => |v| {
                        if (v == .string) bytes = std.math.add(usize, bytes, v.string.len) catch return error.QueryTooComplex;
                    },
                    .range => |r| {
                        if (r.min) |v| if (v == .string) {
                            bytes = std.math.add(usize, bytes, v.string.len) catch return error.QueryTooComplex;
                        };
                        if (r.max) |v| if (v == .string) {
                            bytes = std.math.add(usize, bytes, v.string.len) catch return error.QueryTooComplex;
                        };
                    },
                    else => {},
                }
                try budget.addTermBytes(bytes);
                return .{ .json_path = try fields_mod.prepare(arena, q, self.schema.field(q.field).json_options) };
            },
            .range => |rg| {
                if (rg.field >= self.schema.numFields() or !self.schema.field(rg.field).type.isNumeric()) return error.InvalidQuery;
                return node;
            },
            else => return node,
        }
    }
};
