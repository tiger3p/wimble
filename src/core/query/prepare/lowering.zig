//! Compile prepared queries into segment scorers. Borrows schema and the snapshot
//! segment table only; owns no reader, directory, manifest, or request lifetime.

const deletion_codec = @import("../../storage/deletions.zig");
const term_dict_codec = @import("../../storage/terms.zig");
const binary_mod = @import("../../values/binary.zig");
const execution_mod = @import("../../runtime/execution.zig");
const presence = @import("../../values/presence.zig");
const formats = @import("../../storage/formats.zig");
const posting_codec = @import("../../storage/postings.zig");
const schema_mod = @import("../../model/schema.zig");
const search_mod = @import("../model.zig");
const segment_reader_mod = @import("../../index/read/segment_reader.zig");
const payload_index_mod = @import("../../index/read/payload_index.zig");
const intervals_mod = @import("../intervals.zig");
const spans = @import("../spans.zig");
const query_memory = @import("../../runtime/memory.zig");
const query_stats = @import("../statistics.zig");
const norm_table_mod = @import("../score/norm_table.zig");
const prepare_mod = @import("context.zig");
const view_mod = @import("../../values/view.zig");
const geo_mod = @import("../../spatial/geo.zig");
const shape_mod = @import("../../spatial/shape.zig");
const compile_mode_mod = @import("compile_mode.zig");
const float_mod = @import("../../values/float.zig");
const scorer_mod = @import("../execute/scorer.zig");
const similarity_mod = @import("../score/similarity.zig");
const term_mod = @import("../execute/term.zig");
const phrase_mod = @import("../execute/phrase.zig");
const conjunction_mod = @import("../execute/conjunction.zig");
const composite = @import("../execute/composite.zig");
const union_plan = @import("../execute/union_plan.zig");
const bitmap_cursor_mod = @import("../execute/bitmap_cursor.zig");
const fields_mod = @import("../../json/fields.zig");
const nested_mod = @import("../../json/nested.zig");
const typed_mod = @import("../../values/typed.zig");

// Test-only module dependencies.
const delta_mod = @import("../../values/delta.zig");
const test_stream = @import("../execute/stream.zig");
const test_index_mod = @import("../../testing/index.zig");
const test_lib_mod = @import("../../root.zig");
const test_columns = @import("../../storage/columns.zig");
const test_directory = @import("../../index/catalog/directory.zig");
const test_segment = @import("../../index/catalog/segment.zig");

const std = @import("std");

const Allocator = std.mem.Allocator;

const SegmentReader = segment_reader_mod.SegmentReader;

const NormTable = norm_table_mod.NormTable;

pub const CountSetOp = enum { either, both, exclude };
pub const ChildRole = enum { child, must, should, must_not, field };
const Retrieval = struct {
    pub const enabled = false;
    pub const diagnostic = false;
    pub fn child(_: Retrieval, owner: *const Context, arena: Allocator, seg: *SegmentReader, node: search_mod.Node, statistics: *const query_stats.Statistics, comptime mode: compile_mode_mod.Mode, _: ChildRole) prepare_mod.CompileError!?search_mod.Scorer {
        return owner.compileNodeMode(arena, seg, node, statistics, mode);
    }
};
pub const Context = struct {
    schema: *const schema_mod.Schema,
    segments: []const SegmentReader,

    // Planner estimate includes the separately allocated document/frequency block.
    // Moving scratch out of the scorer must not hide its cost from plan selection.
    pub const term_scorer_max_bytes = @sizeOf(TermScorer) + posting_codec.postings_block_len * 2 * @sizeOf(u32);

    // COUNT and constant-score unions share membership-only materialization.

    // Only accept a prepared tree whose membership is exactly the union of its
    // explicit-field term leaves. Never flatten a scoring query this way.
    const MembershipUnionPlan = struct { leaves: usize, has_postings: bool, decode_rows: usize };
    pub fn membershipUnionPlan(node: *const search_mod.Node, statistics: *const query_stats.Statistics) ?MembershipUnionPlan {
        return switch (node.*) {
            .constant_terms => |group| blk: {
                var plan = MembershipUnionPlan{ .leaves = group.terms.len, .has_postings = false, .decode_rows = 0 };
                for (group.terms) |term| {
                    plan.has_postings = plan.has_postings or term.doc_freq != 0;
                    plan.decode_rows = @max(plan.decode_rows, @as(usize, @intCast(@min(posting_codec.postings_block_len, term.doc_freq))));
                }
                break :blk plan;
            },
            .term => |t| if (t.field) |field| blk: {
                const term = statistics.terms.getPtr(.{ .field = field, .term = t.term });
                const df: ?u64 = if (term) |info| info.doc_freq else null;
                // Preparation obtained physical DF from this immutable
                // snapshot's posting headers. Zero proves absence everywhere;
                // positive DF is not an exact live-document count.
                break :blk .{
                    .leaves = 1,
                    .has_postings = if (df) |frequency| frequency != 0 else true,
                    .decode_rows = if (df) |frequency| @intCast(@min(posting_codec.postings_block_len, frequency)) else posting_codec.postings_block_len,
                };
            } else null,
            .boost => |b| membershipUnionPlan(b.query, statistics),
            .constant_score => |child| membershipUnionPlan(child, statistics),
            .boolean => |b| blk: {
                if (b.musts.len != 0 or b.must_nots.len != 0 or b.shoulds.len == 0 or (b.minimum_should_match orelse 1) > 1) break :blk null;
                var plan = MembershipUnionPlan{ .leaves = 0, .has_postings = false, .decode_rows = 0 };
                for (b.shoulds) |*child| {
                    const next = membershipUnionPlan(child, statistics) orelse break :blk null;
                    plan.leaves += next.leaves;
                    plan.has_postings = plan.has_postings or next.has_postings;
                    plan.decode_rows = @max(plan.decode_rows, next.decode_rows);
                }
                break :blk plan;
            },
            else => null,
        };
    }

    /// Shared COUNT/constant-score union materialization. One caller-owned
    /// document block is reused across every term; no frequency output or
    /// per-term decoding allocation survives in the request arena.
    pub fn fillMembershipUnion(self: *const Context, arena: Allocator, seg: *SegmentReader, statistics: *const query_stats.Statistics, node: *const search_mod.Node, bits: []u8, decode: []u32) CompileError!u64 {
        try execution_mod.charge(1);
        return switch (node.*) {
            .term => |t| blk: {
                const fid = t.field.?;
                const info = (try self.preparedTermInfo(seg, statistics, fid, t.term)) orelse break :blk 0;
                break :blk try self.mergeTermMembership(arena, seg, fid, info, bits, decode, .either);
            },
            .constant_terms => |group| try self.mergeExpandedMembership(arena, seg, group, bits, decode, .either),
            .boost => |b| try self.fillMembershipUnion(arena, seg, statistics, b.query, bits, decode),
            .constant_score => |child| try self.fillMembershipUnion(arena, seg, statistics, child, bits, decode),
            .boolean => |b| blk: {
                var df_sum: u64 = 0;
                for (b.shoulds) |*child| df_sum += try self.fillMembershipUnion(arena, seg, statistics, child, bits, decode);
                break :blk df_sum;
            },
            else => unreachable,
        };
    }

    pub fn mergeTermMembership(self: *const Context, arena: Allocator, seg: *SegmentReader, field: u16, info: term_dict_codec.TermInfo, bits: []u8, decode: []u32, comptime op: CountSetOp) CompileError!u64 {
        comptime std.debug.assert(op != .both);
        var postings = posting_codec.PostingsIterator.initMembershipSourceWithDecodeBuffer(arena, seg.idx_reader.byteSource(), seg.pos_reader.byteSource(), info.postings_offset, self.schema.field(field).positions, decode) catch |err|
            return if (err == error.OutOfMemory) error.CorruptFile else err;
        if (postings.df != info.doc_freq or postings.df > seg.meta.num_docs) return error.CorruptFile;
        postings.doc_limit = seg.meta.num_docs;
        while (try postings.nextDocs()) |docs| for (docs) |doc| {
            const mask = @as(u8, 1) << @as(u3, @intCast(doc % 8));
            if (op == .either) bits[doc / 8] |= mask else bits[doc / 8] &= ~mask;
        };
        return postings.df;
    }
    pub fn mergeExpandedMembership(self: *const Context, arena: Allocator, seg: *SegmentReader, group: search_mod.ConstantTermsNode, bits: []u8, decode: []u32, comptime op: CountSetOp) CompileError!u64 {
        const ordinal = try self.segmentOrdinal(seg);
        var df: u64 = 0;
        for (group.terms) |term| {
            try execution_mod.charge(1);
            const source = term.source(ordinal) orelse continue;
            df += try self.mergeTermMembership(arena, seg, group.field, .{ .postings_offset = source.offset, .doc_freq = source.doc_freq }, bits, decode, op);
        }
        return df;
    }

    fn geoBoxMask(tree: view_mod.SpatialView, box: geo_mod.Box, bits: []u8) CompileError!void {
        const bounds = geo_mod.boxes(box) catch return error.InvalidQuery;
        for (0..bounds.len) |i| try tree.intersect(&bounds.low[i], &bounds.high[i], bits);
    }
    fn compileGeo(_: *const Context, arena: Allocator, seg: *SegmentReader, node: search_mod.Node) CompileError!?search_mod.Scorer {
        const geo = geo_mod;
        const field = switch (node) {
            .geo_box => |q| q.field,
            .geo_distance => |q| q.field,
            .geo_polygons => |q| q.field,
            else => unreachable,
        };
        const col = (try (seg.binary_reader orelse return error.CorruptFile).field(field)) orelse return error.CorruptFile;
        const size = presence.maskBytes(seg.meta.num_docs);
        try execution_mod.charge(size);
        const bits = try arena.alloc(u8, size);
        @memset(bits, 0);
        const tree = seg.columns.spatial(field, col.tree, seg.meta.num_docs);
        switch (node) {
            .geo_box => |q| try geoBoxMask(tree, q, bits),
            .geo_distance => |q| try geoBoxMask(tree, geo.distanceBounds(q) catch return error.InvalidQuery, bits),
            .geo_polygons => |q| for (q.polygons) |polygon| {
                try execution_mod.charge(polygon.shell.len);
                try geoBoxMask(tree, geo.polygonBounds(field, polygon), bits);
            },
            else => unreachable,
        }
        const deleted = if (seg.del) |*del| del else null;
        {
            var candidates = BitmapScorer{ .bits = bits, .docs = seg.meta.num_docs, .del = deleted };
            const boxes = if (node == .geo_box) geo.boxes(node.geo_box) catch return error.InvalidQuery else geo.Boxes{};
            while (try BitmapScorer.next(&candidates)) {
                const doc = candidates.cur;
                const row = seg.binaryRow(field, doc) catch return error.CorruptFile;
                var matched = false;
                var geo_buf: [8]u8 = undefined;
                for (0..row.len()) |i| {
                    try execution_mod.charge(1);
                    if ((row.byteLen(i) catch return error.CorruptFile) != 8) return error.CorruptFile;
                    const value = row.readInto(i, &geo_buf) catch return error.CorruptFile;
                    if (node == .geo_box) {
                        for (0..boxes.len) |b| {
                            matched = std.mem.order(u8, value[0..4], boxes.low[b][0..4]) != .lt and std.mem.order(u8, value[0..4], boxes.high[b][0..4]) != .gt and std.mem.order(u8, value[4..8], boxes.low[b][4..8]) != .lt and std.mem.order(u8, value[4..8], boxes.high[b][4..8]) != .gt;
                            if (matched) break;
                        }
                    } else if (node == .geo_distance) {
                        try execution_mod.charge(32);
                        matched = geo.within(node.geo_distance, geo.decode(value));
                    } else matched = try geo.contains(node.geo_polygons, geo.decode(value));
                    if (matched) break;
                }
                if (!matched) bits[doc / 8] &= ~(@as(u8, 1) << @as(u3, @intCast(doc % 8)));
            }
        }
        const scorer = try arena.create(BitmapScorer);
        scorer.* = .{ .bits = bits, .docs = seg.meta.num_docs, .del = deleted };
        return bitmapHandle(scorer, std.math.maxInt(u32));
    }
    const CompileError = prepare_mod.CompileError;

    /// null = 이 세그먼트에서 매치 없음 (용어 부재 등)
    // Constant-score term unions need only membership. Keep the bitset no larger
    // than the estimated maximum term-scorer storage; sparse large segments use the old path.
    fn compileConstantTermUnion(self: *const Context, arena: Allocator, seg: *SegmentReader, node: *const search_mod.Node, statistics: *const query_stats.Statistics) CompileError!?search_mod.Scorer {
        const plan = membershipUnionPlan(node, statistics) orelse return null;
        if (plan.leaves < 2) return null;
        const bytes = presence.maskBytes(seg.meta.num_docs);
        if (bytes > plan.leaves * term_scorer_max_bytes) return null;
        try execution_mod.charge(bytes);
        const bitmap_words = bytes / @sizeOf(u32) + @intFromBool(bytes % @sizeOf(u32) != 0);
        const storage = try arena.alloc(u32, bitmap_words + plan.decode_rows);
        errdefer arena.free(storage);
        const bits = std.mem.sliceAsBytes(storage[0..bitmap_words])[0..bytes];
        const decode = storage[bitmap_words..];
        @memset(bits, 0);
        const df_sum = try self.fillMembershipUnion(arena, seg, statistics, node, bits, decode);
        const scorer = try arena.create(BitmapScorer);
        scorer.* = .{ .bits = bits, .docs = seg.meta.num_docs, .del = if (seg.del) |*del| del else null };
        return bitmapHandle(scorer, @intCast(@min(df_sum, std.math.maxInt(u32))));
    }

    const CompileMode = compile_mode_mod.Mode;

    pub fn compileNode(
        self: *const Context,
        arena: Allocator,
        seg: *SegmentReader,
        node: search_mod.Node,
        statistics: *const query_stats.Statistics,
    ) CompileError!?search_mod.Scorer {
        return self.compileNodeMode(arena, seg, node, statistics, .scored);
    }

    pub fn compileNodeMode(
        self: *const Context,
        arena: Allocator,
        seg: *SegmentReader,
        node: search_mod.Node,
        statistics: *const query_stats.Statistics,
        comptime mode: CompileMode,
    ) CompileError!?search_mod.Scorer {
        return self.compileLinked(arena, seg, node, statistics, mode, Retrieval{});
    }

    /// One lowering core. Inspect links own output facts, never cursor copies.
    /// Retrieval compiles this core with no link storage or observation work.
    pub fn compileLinked(
        self: *const Context,
        arena: Allocator,
        seg: *SegmentReader,
        node: search_mod.Node,
        statistics: *const query_stats.Statistics,
        comptime mode: CompileMode,
        link: anytype,
    ) (if (@TypeOf(link).enabled) anyerror else CompileError)!?search_mod.Scorer {
        switch (node) {
            .prepared_membership => |membership| {
                const view = membership.segment(try self.segmentOrdinal(seg));
                if (view.selected == 0) return null;
                const state = try arena.create(@import("../execute/membership.zig").Scorer);
                state.* = .{ .view = view, .segment = seg };
                return state.handle();
            },
            .span => |span| return try self.compileSpan(arena, seg, span, statistics, null),
            .interval => |interval| return try self.compileSpan(arena, seg, .{ .field = interval.field, .source = interval.source, .max_work = interval.max_work, .max_intervals = interval.max_intervals, .max_bytes = interval.max_bytes }, statistics, interval),
            .match_none => return null,
            .multi_term => return error.InvalidQuery,
            .term => |t| return try self.compileTermMode(arena, seg, t, statistics, mode, link),
            .constant_terms => |group| return self.compileConstantTerms(arena, seg, group, statistics, mode, link),
            .blended_terms => |group| return self.compileBlendedTerms(arena, seg, group, statistics, mode, link),
            .phrase => |ph| return try self.compilePhraseMode(arena, seg, ph, statistics, mode, link),
            .geo_box, .geo_distance, .geo_polygons => return self.compileGeo(arena, seg, node),
            .geo_shape => |q| return self.compileShape(arena, seg, q),
            .ip_range, .point_range, .i64_point_range, .u64_point_range, .json_path, .json_nested => return self.compileBinaryPredicate(arena, seg, node),
            .range => |rg| return try self.compileRange(arena, seg, rg, mode.buffersScores() or mode == .field_membership),
            .exists => |fid| {
                if (fid >= self.schema.numFields()) return error.InvalidQuery;
                const rs = try arena.create(RangeScorer);
                rs.* = .{ .seg = seg, .field = fid };
                return rs.handle(std.math.maxInt(u32), mode.buffersScores() or mode == .field_membership);
            },
            .match_all => {
                const rs = try arena.create(RangeScorer);
                rs.* = .{ .seg = seg };
                return rs.handle(std.math.maxInt(u32), mode.buffersScores() or mode == .field_membership);
            },
            .boolean => |b| return try self.compileBoolean(arena, seg, b, statistics, mode, link),
            .disjunction_max => |d| return self.compileDisjunctionMax(arena, seg, d, statistics, mode, link),
            .boost => |b| return self.compileBoost(arena, seg, b, statistics, mode, null, link),
            .constant_score => |child_node| return self.compileConstantScore(arena, seg, child_node, statistics, mode, link),
        }
    }

    /// Expanded terms choose membership materialization before constructing children.
    /// Inspect links retain child facts; source lookup and work charges keep their order.
    fn compileConstantTerms(self: *const Context, arena: Allocator, seg: *SegmentReader, group: search_mod.ConstantTermsNode, statistics: *const query_stats.Statistics, comptime mode: CompileMode, link: anytype) (if (@TypeOf(link).enabled) anyerror else CompileError)!?search_mod.Scorer {
        const node = search_mod.Node{ .constant_terms = group };
        if (!@TypeOf(link).enabled and !mode.isRetained()) {
            if (try self.compileConstantTermUnion(arena, seg, &node, statistics)) |membership| return membership;
        }
        const ordinal = try self.segmentOrdinal(seg);
        var children: std.ArrayList(search_mod.Scorer) = .empty;
        for (group.terms) |term| {
            try execution_mod.charge(1);
            const source = term.source(ordinal);
            const child: ?search_mod.Scorer = if (@TypeOf(link).enabled)
                try link.child(self, arena, seg, .{ .term = .{ .field = group.field, .term = term.term } }, statistics, mode.forMembership(), .child)
            else blk: {
                const found = source orelse continue;
                break :blk try self.compileFieldTermInfo(arena, seg, group.field, term.term, .{ .postings_offset = found.offset, .doc_freq = found.doc_freq }, statistics, mode.forMembership());
            };
            if (child) |sc| try children.append(arena, sc);
        }
        if (children.items.len == 0) return null;
        const child = if (children.items.len == 1) children.items[0] else try union_plan.lowerUnion(arena, children.items, 1, null, mode.forMembership());
        if (!mode.needsScores()) return child;
        return try BoostScorer.createConstant(arena, child);
    }

    /// Blend statistics once, then construct and boost children in prepared term order.
    /// Provider scoring retains the scored path; scored inspection observes each child.
    fn compileBlendedTerms(self: *const Context, arena: Allocator, seg: *SegmentReader, group: search_mod.BlendedTermsNode, statistics: *const query_stats.Statistics, comptime mode: CompileMode, link: anytype) (if (@TypeOf(link).enabled) anyerror else CompileError)!?search_mod.Scorer {
        _ = group.prepared orelse return error.InvalidQuery;
        if (!mode.needsScores() and statistics.similarity.provider == null) {
            var members: std.ArrayList(search_mod.Scorer) = .empty;
            defer members.deinit(arena);
            for (group.terms) |weighted| if (try self.compileFieldTerm(arena, seg, group.field, weighted.term, statistics, mode)) |child| {
                try members.append(arena, child);
            };
            if (members.items.len == 0) return null;
            return try union_plan.lowerUnion(arena, members.items, 1, null, mode);
        }
        const blended = try statistics.blended(arena, group.field, group.terms);
        var scorers: std.ArrayList(search_mod.Scorer) = .empty;
        for (group.terms, blended) |weighted, scoring| {
            const info = try self.preparedTermInfo(seg, statistics, group.field, weighted.term);
            var child: ?search_mod.Scorer = if (info) |found| try self.makeTermScorer(arena, seg, group.field, found, scoring, statistics.normTable(group.field)) else null;
            if (@TypeOf(link).enabled) try link.blended(group, weighted, &child, scoring);
            if (child) |sc| try scorers.append(arena, try BoostScorer.create(arena, sc, weighted.boost));
        }
        if (scorers.items.len == 0) return null;
        if (scorers.items.len == 1) return scorers.items[0];
        return try createUnion(arena, scorers.items, 1, null);
    }

    /// Disjunction children retain input order, including inspection and score accumulation.
    fn compileDisjunctionMax(self: *const Context, arena: Allocator, seg: *SegmentReader, group: search_mod.DisjunctionMaxNode, statistics: *const query_stats.Statistics, comptime mode: CompileMode, link: anytype) (if (@TypeOf(link).enabled) anyerror else CompileError)!?search_mod.Scorer {
        var children: std.ArrayList(search_mod.Scorer) = .empty;
        defer children.deinit(arena);
        for (group.queries) |query| if (try link.child(self, arena, seg, query, statistics, mode, .child)) |child| {
            try children.append(arena, child);
        };
        if (children.items.len == 0) return null;
        return try union_plan.lowerUnion(arena, children.items, 1, group.tie_breaker, mode);
    }

    /// A constant wrapper asks its child for membership without duplicating its executor.
    fn compileConstantScore(self: *const Context, arena: Allocator, seg: *SegmentReader, child_node: *const search_mod.Node, statistics: *const query_stats.Statistics, comptime mode: CompileMode, link: anytype) (if (@TypeOf(link).enabled) anyerror else CompileError)!?search_mod.Scorer {
        if (!@TypeOf(link).enabled and !mode.isRetained()) {
            if (try self.compileConstantTermUnion(arena, seg, child_node, statistics)) |membership| return membership;
        }
        const child = (try link.child(self, arena, seg, child_node.*, statistics, mode.forMembership(), .child)) orelse return null;
        if (!mode.needsScores()) return child;
        return try BoostScorer.createConstant(arena, child);
    }

    /// Shape bounds only select candidates. Refine with current geometry before
    /// exposing the bitmap to lexical/vector collectors. Disjoint includes
    /// nonintersecting boxes but excludes missing documents.
    fn compileShape(self: *const Context, arena: Allocator, seg: *SegmentReader, q: shape_mod.Query) CompileError!?search_mod.Scorer {
        _ = self;
        if (q.input != .encoded) return error.InvalidQuery;
        const query = shape_mod.View.read(q.input.encoded) catch return error.InvalidQuery;
        const column = (try (seg.binary_reader orelse return error.CorruptFile).field(q.field)) orelse return error.CorruptFile;
        const bits = try arena.alloc(u8, presence.maskBytes(column.docs));
        try execution_mod.charge(bits.len);
        @memset(bits, if (q.relation == .disjoint) 255 else 0);
        if (column.docs % 8 != 0) bits[bits.len - 1] &= (@as(u8, 1) << @as(u3, @intCast(column.docs % 8))) - 1;
        if (q.relation != .disjoint) {
            var low: [16]u8 = undefined;
            var high: [16]u8 = undefined;
            shape_mod.intersectionBounds(q.input.encoded, &low, &high) catch return error.InvalidQuery;
            try seg.columns.spatial(q.field, column.tree, column.docs).intersect(&low, &high, bits);
        }
        var candidates = BitmapScorer{ .bits = bits, .docs = column.docs, .del = if (seg.del) |*del| del else null };
        var scratch = shape_mod.Scratch{ .allocator = arena };
        defer scratch.deinit();
        var shape_buf: std.ArrayList(u8) = .empty;
        defer shape_buf.deinit(arena);
        while (try BitmapScorer.next(&candidates)) {
            const doc_id = candidates.cur;
            const row = seg.binaryRow(q.field, doc_id) catch return error.CorruptFile;
            var any_match = false;
            for (0..row.len()) |i| {
                const is_paged = switch (row) {
                    .stored => |v| v.paged != null,
                    .overlay => |v| v.paged != null,
                    else => false,
                };
                const encoded: []const u8 = if (is_paged) blk_sh: {
                    const vlen = row.byteLen(i) catch return error.CorruptFile;
                    shape_buf.clearRetainingCapacity();
                    try shape_buf.resize(arena, vlen);
                    break :blk_sh row.readInto(i, shape_buf.items) catch return error.CorruptFile;
                } else try row.at(arena, i);
                const value = shape_mod.View.read(encoded) catch return error.CorruptFile;
                const accepted = switch (q.relation) {
                    .intersects, .disjoint => try value.intersects(query, q.limits),
                    .covers => try value.covers(query, &scratch, q.limits),
                    .covered_by => try query.covers(value, &scratch, q.limits),
                };
                if (accepted) {
                    any_match = true;
                    break;
                }
            }
            const matched = row.len() != 0 and (if (q.relation == .disjoint) !any_match else any_match);
            if (!matched) bits[doc_id / 8] &= ~(@as(u8, 1) << @as(u3, @intCast(doc_id % 8)));
        }
        const bitmap = try arena.create(BitmapScorer);
        bitmap.* = .{ .bits = bits, .docs = column.docs, .del = if (seg.del) |*del| del else null };
        return bitmapHandle(bitmap, std.math.maxInt(u32));
    }

    /// Resolve the binary field once. Spatial candidates are refined before
    /// publication; JSON traversal retains its prepared evaluator or payload source.
    fn compileBinaryPredicate(self: *const Context, arena: Allocator, seg: *SegmentReader, node: search_mod.Node) CompileError!?search_mod.Scorer {
        const fid = switch (node) {
            .ip_range => node.ip_range.field,
            .point_range => node.point_range.field,
            .i64_point_range => node.i64_point_range.field,
            .u64_point_range => node.u64_point_range.field,
            .json_path => node.json_path.field,
            .json_nested => node.json_nested.field,
            else => unreachable,
        };
        const column = (try (seg.binary_reader orelse return error.CorruptFile).field(fid)) orelse return error.CorruptFile;
        return switch (node) {
            .json_path, .json_nested => self.compileJsonPredicate(arena, seg, node, fid),
            else => self.compileSpatialRange(arena, seg, node, fid, column),
        };
    }

    /// Tree intersection supplies candidates, not exact row membership. Refine
    /// every live candidate before publishing the bitmap; preserve failure mapping.
    fn compileSpatialRange(self: *const Context, arena: Allocator, seg: *SegmentReader, node: search_mod.Node, fid: u16, column: binary_mod.Field) CompileError!?search_mod.Scorer {
        var low: [128]u8 = undefined;
        var high: [128]u8 = undefined;
        if (node == .ip_range) {
            @memcpy(low[0..16], &node.ip_range.min);
            @memcpy(high[0..16], &node.ip_range.max);
        } else if (node == .u64_point_range) {
            for (node.u64_point_range.min, node.u64_point_range.max, 0..) |l, h, axis| {
                std.mem.writeInt(u64, low[axis * 8 ..][0..8], l, .big);
                std.mem.writeInt(u64, high[axis * 8 ..][0..8], h, .big);
            }
        } else if (node == .i64_point_range) {
            for (node.i64_point_range.min, node.i64_point_range.max, 0..) |l, h, axis| {
                std.mem.writeInt(u64, low[axis * 8 ..][0..8], @as(u64, @bitCast(l)) ^ (@as(u64, 1) << 63), .big);
                std.mem.writeInt(u64, high[axis * 8 ..][0..8], @as(u64, @bitCast(h)) ^ (@as(u64, 1) << 63), .big);
            }
        } else {
            for (node.point_range.min, node.point_range.max, 0..) |l, h, axis| {
                std.mem.writeInt(u64, low[axis * 8 ..][0..8], float_mod.encode(l), .big);
                std.mem.writeInt(u64, high[axis * 8 ..][0..8], float_mod.encode(h), .big);
            }
        }
        const bit_bytes = presence.maskBytes(column.docs);
        try execution_mod.charge(bit_bytes);
        const bits = try arena.alloc(u8, bit_bytes);
        @memset(bits, 0);
        const spec = binary_mod.spatialSpec(self.schema.field(fid)) orelse return error.CorruptFile;
        const width = @as(usize, spec.dimensions) * spec.bytes_per_axis;
        try seg.columns.spatial(fid, column.tree, column.docs).intersect(low[0..width], high[0..width], bits);
        var candidates = BitmapScorer{ .bits = bits, .docs = column.docs, .del = if (seg.del) |*del| del else null };
        var refine = TypedRangeScorer{ .seg = seg, .field = fid, .def = self.schema.field(fid), .node = node };
        while (try BitmapScorer.next(&candidates)) {
            const doc_id = candidates.cur;
            const matched = refine.matches(doc_id) catch |err| return switch (err) {
                error.SearchCancelled, error.QueryTooComplex => |known| known,
                else => error.CorruptFile,
            };
            if (!matched) bits[doc_id / 8] &= ~(@as(u8, 1) << @as(u3, @intCast(doc_id % 8)));
        }
        const bitmap = try arena.create(BitmapScorer);
        bitmap.* = .{ .bits = bits, .docs = column.docs, .del = if (seg.del) |*del| del else null };
        return bitmapHandle(bitmap, std.math.maxInt(u32));
    }

    /// The binary field was resolved before this call. A prepared nested evaluator
    /// and indexed JSON candidates belong to this scorer's existing traversal.
    fn compileJsonPredicate(self: *const Context, arena: Allocator, seg: *SegmentReader, node: search_mod.Node, fid: u16) CompileError!?search_mod.Scorer {
        const indexed = if (node == .json_path) try seg.payload.json(arena, node.json_path) else null;
        if (indexed) |ids| if (ids.len == 0) return null;
        const rs = try arena.create(TypedRangeScorer);
        rs.* = .{ .seg = seg, .field = fid, .def = self.schema.field(fid), .node = node, .arena = arena };
        if (node == .json_nested) rs.traversal = .{ .nested = nested_mod.Evaluator.init(arena, node.json_nested.prepared orelse return error.InvalidQuery, .{ .schema = self.schema, .id = fid }) catch |err| return switch (err) {
            error.OutOfMemory, error.InvalidQuery => |known| known,
            else => error.InvalidQuery,
        } };
        if (indexed) |ids| rs.traversal = .{ .candidates = .{ .ids = .{ .values = ids } } };
        return scorer_mod.Scorer.initNative(rs, .generic, .{ .approx_df = if (indexed) |ids| @intCast(ids.len) else seg.meta.num_docs, .nextFn = TypedRangeScorer.next, .advanceFn = TypedRangeScorer.advance, .docFn = TypedRangeScorer.doc, .scoreFn = TypedRangeScorer.score, .boundFn = constantScoreBound });
    }

    /// The optional proof belongs to this synchronous lowering call. Keep the
    /// ordinary scorer return ABI rather than wrapping/copying a larger handle.
    fn compileBoost(
        self: *const Context,
        arena: Allocator,
        seg: *SegmentReader,
        boost: search_mod.BoostNode,
        statistics: *const query_stats.Statistics,
        comptime mode: CompileMode,
        zero_all: ?*bool,
        link: anytype,
    ) (if (@TypeOf(link).enabled) anyerror else CompileError)!?search_mod.Scorer {
        if (zero_all) |proof| proof.* = false;
        if (!std.math.isFinite(boost.factor) or boost.factor < 0) return error.InvalidQuery;
        const compiled = if (boost.factor == 0)
            try link.child(self, arena, seg, boost.query.*, statistics, mode.forMembership(), .child)
        else
            try link.child(self, arena, seg, boost.query.*, statistics, mode, .child);
        const child = compiled orelse return null;
        if (!mode.needsScores()) return child;
        const scorer = try BoostScorer.create(arena, child, boost.factor);
        // The child owner proves this snapshot's live universe. Boost(0)
        // independently proves +0 without evaluating the child's score.
        if (zero_all) |proof| proof.* = boost.factor == 0 and child.specialization() == .all_documents;
        return scorer;
    }

    const SpanTerms = std.HashMapUnmanaged(query_stats.Key, void, query_stats.Context, 80);
    /// Per-span construction state; field/polarity remain explicit at recursion.
    const SpanBuilder = struct {
        lowering: *const Context,
        arena: Allocator,
        seg: *SegmentReader,
        statistics: *const query_stats.Statistics,
        leaves: *std.ArrayList(SpanScorer.Leaf),
        scoring_terms: *SpanTerms,
        interval_mode: bool,

        fn build(self: *const SpanBuilder, field: u16, source: spans.Source, positive: bool) CompileError!*spans.Node {
            try execution_mod.charge(1);
            if (source == .field_mask) return self.build(source.field_mask.field, source.field_mask.source.*, positive);
            const node = try self.arena.create(spans.Node);
            node.* = .{ .operation = .none, .interval_mode = self.interval_mode };
            switch (source) {
                .field_mask => unreachable,
                .extend => |v| node.operation = .{ .extend = .{ .child = try self.build(field, v.source.*, positive), .before = v.before, .after = v.after } },
                .positioned => |p| {
                    const children = try self.arena.alloc(*spans.Node, p.terms.len);
                    for (children, p.terms) |*child, term| child.* = try self.build(field, .{ .term = term }, positive);
                    node.operation = .{ .positioned = .{ .children = children, .positions = p.positions } };
                },
                .relation => |relation| node.operation = .{ .relation = .{ .source = try self.build(field, relation.source.*, positive), .reference = try self.build(field, relation.reference.*, false), .kind = relation.kind } },
                .none => {},
                .term => |term| {
                    if (positive) try self.scoring_terms.put(self.arena, .{ .field = field, .term = term }, {});
                    var iterator: ?posting_codec.PostingsIterator = null;
                    if (try self.lowering.preparedTermInfo(self.seg, self.statistics, field, term)) |info| {
                        iterator = try posting_codec.PostingsIterator.initSource(self.arena, self.seg.idx_reader.byteSource(), self.seg.pos_reader.byteSource(), info.postings_offset, true);
                        if (iterator.?.df > self.seg.meta.num_docs) return error.CorruptFile;
                        iterator.?.doc_limit = self.seg.meta.num_docs;
                    }
                    node.operation = .{ .leaf = self.leaves.items.len };
                    try self.leaves.append(self.arena, .{ .iterator = iterator });
                },
                .or_sources, .near, .phrase => {
                    const sources = switch (source) {
                        .near => |near| near.sources,
                        .phrase => |phrase| phrase,
                        else => source.or_sources,
                    };
                    const children = try self.arena.alloc(*spans.Node, sources.len);
                    for (sources, children) |child, *out| out.* = try self.build(field, child, positive);
                    node.operation = if (source == .phrase) .{ .near = .{ .children = children, .slop = 0, .ordered = true } } else if (source == .near) .{ .near = .{ .children = children, .slop = source.near.slop, .ordered = source.near.ordered } } else .{ .or_nodes = children };
                },
                .repeating => |repeat| node.operation = .{ .repeating = .{ .child = try self.build(field, repeat.source.*, positive), .count = repeat.count } },
                .filter => |filter| node.operation = .{ .filter = .{ .child = try self.build(field, filter.source.*, positive), .max_gaps = filter.max_gaps, .max_width = filter.max_width } },
                .position_range => |range| node.operation = .{ .position_range = .{ .child = try self.build(field, range.source.*, positive), .start = range.start, .end = range.end } },
                .excluding => |exclude| node.operation = .{ .excluding = .{ .include = try self.build(field, exclude.include.*, positive), .exclude = try self.build(field, exclude.exclude.*, false), .pre = exclude.pre, .post = exclude.post } },
                .containing, .within => |pair| {
                    const result = spans.Node.RuntimePair{ .big = try self.build(field, pair.big.*, positive), .little = try self.build(field, pair.little.*, positive) };
                    node.operation = if (source == .containing) .{ .containing = result } else .{ .within = result };
                },
            }
            return node;
        }
    };
    fn compileSpan(self: *const Context, arena: Allocator, seg: *SegmentReader, query: spans.Query, statistics: *const query_stats.Statistics, interval: ?intervals_mod.Query) CompileError!search_mod.Scorer {
        const scorer = try arena.create(SpanScorer);
        scorer.* = .{ .root = undefined, .leaves = &.{}, .memory = .{ .backing = arena, .max_bytes = query.max_bytes }, .limits = .{ .max_work = query.max_work, .max_intervals = query.max_intervals, .max_bytes = query.max_bytes }, .norms = if (self.schema.hasNorms(query.field)) seg.norm_columns[self.schema.normColumnOf(query.field).?] else &.{}, .del = if (seg.del) |*del| del else null, .avgdl = statistics.fields[query.field].avgdl, .similarity = statistics.similarity };
        scorer.interval_scoring = interval;
        scorer.min_extent = if (interval != null) intervals_mod.minExtent(query.source) else 0;
        const bounded = scorer.memory.allocator();
        var leaves: std.ArrayList(SpanScorer.Leaf) = .empty;
        var scoring_terms: SpanTerms = .empty;
        const builder = SpanBuilder{ .lowering = self, .arena = bounded, .seg = seg, .statistics = statistics, .leaves = &leaves, .scoring_terms = &scoring_terms, .interval_mode = interval != null };
        scorer.root = builder.build(query.field, query.source, true) catch |err| {
            if (err == error.OutOfMemory and scorer.memory.limited) return error.QueryTooComplex;
            return err;
        };
        scorer.leaves = leaves.toOwnedSlice(bounded) catch |err| {
            if (scorer.memory.limited) return error.QueryTooComplex;
            return err;
        };
        var names: std.ArrayList(query_stats.Key) = .empty;
        var terms = scoring_terms.keyIterator();
        while (terms.next()) |term| {
            const term_stats = statistics.terms.get(term.*) orelse return error.CorruptFile;
            const effective_df = if (term_stats.scoring.terms.len != 0) term_stats.scoring.terms[0].doc_freq else term_stats.doc_freq;
            if (effective_df != 0) try names.append(arena, term.*);
        }
        scorer.score_stats = try statistics.groupFields(arena, query.field, names.items);
        scorer.idf_sum = scorer.score_stats.idf;
        return scorer_mod.Scorer.initNative(scorer, .generic, .{ .approx_df = scorer.approx(scorer.root), .nextFn = SpanScorer.next, .advanceFn = SpanScorer.advance, .docFn = SpanScorer.doc, .scoreFn = SpanScorer.score });
    }

    fn compileRange(
        self: *const Context,
        arena: Allocator,
        seg: *SegmentReader,
        rg: search_mod.RangeClause,
        comptime scored: bool,
    ) CompileError!?search_mod.Scorer {
        if (rg.field >= self.schema.numFields() or !self.schema.field(rg.field).type.isNumeric()) return error.InvalidQuery;
        const numeric = try seg.numericCursor(rg.field);
        const kind = self.schema.field(rg.field).type;
        // Only O(1) immutable owner facts belong on every lowering path.
        // COUNT may separately choose its bounded legacy proof for other views.
        const summary = try numeric.summarizedRange(rg.min, rg.max, kind);
        if (summary) |known| if (known.empty) return null;
        // Even a scoreless child can supply approx_df to a scored
        // constant_score parent. Preserve the existing candidate/DF policy
        // in every mode, including floating-point sum order.
        const coverage = if (summary) |known| known.coverage else .unknown;
        const plan = try seg.payload.numericPlan(rg.field, rg.min, rg.max, coverage);
        // A fixed DF needs neither exact boundaries nor a candidate buffer.
        // Keep those followers on their existing lazy probe path.
        const document_range = if (plan != null and plan.?.approximate == null) seg.payload.documentRange(rg.field, rg.min, rg.max) else null;
        const document_interval = if (document_range) |range| try range.interval() else null;
        var indexed: ?payload_index_mod.NumericCandidates = null;
        var approximate = seg.meta.num_docs;
        if (plan) |source| {
            if (source.approximate) |known| {
                // The existing docs estimate needs no candidate count. An AND
                // follower can stay a column probe without producing a mask.
                if (known == 0) return null;
                approximate = known;
            } else if (document_range) |range| {
                // This owner proved one base value per document and no
                // shadows. Tree counts supply the same exact physical DF
                // without allocating candidates merely to choose a lead.
                approximate = if (document_interval) |span| span.end - span.first else try range.count();
                if (approximate == 0) return null;
            } else {
                // Exact candidate DF is an existing planning demand for these
                // ranges, including scoreless children of scored wrappers.
                indexed = try source.materialize(arena);
                if (indexed.?.count == 0) return null;
                approximate = indexed.?.approximate;
            }
        }
        const rs = try arena.create(RangeScorer);
        rs.* = switch (coverage) {
            .all => .{ .seg = seg },
            // Preserve the cursor's already resolved immutable presence;
            // generic EXISTS must still resolve replacement/delta views.
            .present => .{ .seg = seg, .field = rg.field, .numeric = numeric },
            .unknown => .{ .seg = seg, .field = rg.field, .numeric = numeric, .numeric_kind = kind, .min = rg.min, .max = rg.max },
        };
        if (document_interval) |span| {
            rs.candidates = .{ .interval = span };
        } else if (indexed) |candidates| {
            rs.candidates = PayloadCandidates.init(candidates, seg.meta.num_docs);
        }
        if (plan) |source| {
            rs.candidate_source = .{ .plan = source, .allocator = arena };
        }
        return rs.handle(approximate, scored);
    }

    pub fn segmentOrdinal(self: *const Context, seg: *const SegmentReader) CompileError!usize {
        const begin = @intFromPtr(self.segments.ptr);
        const address = @intFromPtr(seg);
        if (address < begin) return error.CorruptFile;
        const delta = address - begin;
        if (delta % @sizeOf(SegmentReader) != 0 or delta / @sizeOf(SegmentReader) >= self.segments.len) return error.CorruptFile;
        return delta / @sizeOf(SegmentReader);
    }
    const termInfo = prepare_mod.termInfo;

    /// Reuse a location already resolved against this prepared snapshot.
    /// Queries that deliberately omitted statistics retain ordinary lookup.
    pub fn preparedTermInfo(self: *const Context, seg: *SegmentReader, statistics: *const query_stats.Statistics, fid: u16, term: []const u8) CompileError!?term_dict_codec.TermInfo {
        if (statistics.terms.sourceView(.{ .field = fid, .term = term })) |sources| {
            const location = sources.find(try self.segmentOrdinal(seg)) orelse return null;
            return .{ .postings_offset = location.offset, .doc_freq = location.doc_freq };
        }
        return termInfo(seg, fid, term);
    }

    fn compileFieldTerm(
        self: *const Context,
        arena: Allocator,
        seg: *SegmentReader,
        fid: u16,
        term: []const u8,
        statistics: *const query_stats.Statistics,
        comptime mode: CompileMode,
    ) CompileError!?search_mod.Scorer {
        if (fid >= self.schema.numFields()) return error.InvalidQuery;
        const info = (try self.preparedTermInfo(seg, statistics, fid, term)) orelse return null;
        return try self.compileFieldTermInfo(arena, seg, fid, term, info, statistics, mode);
    }
    fn compileFieldTermInfo(self: *const Context, arena: Allocator, seg: *SegmentReader, fid: u16, term: []const u8, info: term_dict_codec.TermInfo, statistics: *const query_stats.Statistics, comptime mode: CompileMode) CompileError!search_mod.Scorer {
        if (!mode.needsScores() and statistics.similarity.provider == null) return try self.makeMembershipTerm(arena, seg, fid, info.postings_offset, info.doc_freq);
        return try self.makeTermScorer(arena, seg, fid, info, try statistics.get(fid, term), statistics.normTable(fid));
    }

    fn compileTermMode(self: *const Context, arena: Allocator, seg: *SegmentReader, t: search_mod.TermClause, statistics: *const query_stats.Statistics, comptime mode: CompileMode, link: anytype) (if (@TypeOf(link).enabled) anyerror else CompileError)!?search_mod.Scorer {
        // Explicit fields need neither a field list nor a singleton scorer list.
        if (t.field) |fid| return self.compileFieldTerm(arena, seg, fid, t.term, statistics, mode);
        var fields = try prepare_mod.FieldScope.init(self.schema, null);
        var scorers: std.ArrayList(search_mod.Scorer) = .empty;
        errdefer scorers.deinit(arena);
        while (fields.next()) |fid| {
            const child = if (@TypeOf(link).enabled)
                try link.child(self, arena, seg, .{ .term = .{ .field = fid, .term = t.term } }, statistics, mode, .field)
            else
                try self.compileFieldTerm(arena, seg, fid, t.term, statistics, mode);
            if (child) |scorer| try scorers.append(arena, scorer);
        }
        if (scorers.items.len == 0) return null;
        if (scorers.items.len == 1) return scorers.items[0];
        return try union_plan.lowerUnion(arena, scorers.items, 1, null, mode);
    }

    fn makeMembershipTerm(self: *const Context, arena: Allocator, seg: *SegmentReader, fid: u16, offset: u64, df: u32) CompileError!search_mod.Scorer {
        const term = try arena.create(TermScorer);
        term.* = .{ .it = try posting_codec.PostingsIterator.initMembershipSource(arena, seg.idx_reader.byteSource(), seg.pos_reader.byteSource(), offset, self.schema.field(fid).positions), .scoring = .{ .idf = 0, .avgdl = 1 }, .norms = &.{}, .del = if (seg.del) |*d| d else null };
        if (df > seg.meta.num_docs) return error.CorruptFile;
        term.it.doc_limit = seg.meta.num_docs;
        return term.handle(df, false);
    }
    const ScoreStats = query_stats.Scoring;

    pub fn makeTermScorer(
        self: *const Context,
        arena: Allocator,
        seg: *SegmentReader,
        fid: u16,
        info: term_dict_codec.TermInfo,
        stats: ScoreStats,
        norm_table: ?*const NormTable,
    ) CompileError!search_mod.Scorer {
        const def = self.schema.field(fid);
        var it = try posting_codec.PostingsIterator.initSource(arena, seg.idx_reader.byteSource(), seg.pos_reader.byteSource(), info.postings_offset, def.positions);
        if (it.df > seg.meta.num_docs) return error.CorruptFile;
        it.doc_limit = seg.meta.num_docs;
        const ts = try arena.create(TermScorer);
        ts.* = .{
            .it = it,
            .scoring = stats,
            .bm25 = query_stats.BM25Kernel.init(&stats) orelse undefined,
            .norms = if (self.schema.hasNorms(fid)) seg.norm_columns[self.schema.normColumnOf(fid).?] else &[_]u8{},
            .del = if (seg.del) |*d| d else null,
        };
        if (stats.similarity.provider == null) ts.bm25.bindNormTable(norm_table);
        return ts.handle(info.doc_freq, true);
    }

    fn compilePhraseMode(
        self: *const Context,
        arena: Allocator,
        seg: *SegmentReader,
        ph: search_mod.PhraseClause,
        statistics: *const query_stats.Statistics,
        comptime mode: CompileMode,
        link: anytype,
    ) (if (@TypeOf(link).enabled) anyerror else CompileError)!?search_mod.Scorer {
        if (ph.terms.len == 0) return null;
        if (ph.terms.len > 64) return error.InvalidQuery;
        if (ph.positions.len != 0) {
            if (ph.positions.len != ph.terms.len) return error.InvalidQuery;
            for (ph.positions[1..], 1..) |pos, i| if (pos <= ph.positions[i - 1]) return error.InvalidQuery;
        }
        if (ph.terms.len == 1 and ph.field != null) return if (@TypeOf(link).enabled)
            try link.child(self, arena, seg, .{ .term = .{ .field = ph.field, .term = ph.terms[0] } }, statistics, mode, .child)
        else
            try self.compileTermMode(arena, seg, .{ .field = ph.field, .term = ph.terms[0] }, statistics, mode, link);
        if (ph.field) |fid| return self.compileFieldPhrase(arena, seg, fid, ph, statistics, mode);
        var fields = try prepare_mod.FieldScope.init(self.schema, null);
        var scorers: std.ArrayList(search_mod.Scorer) = .empty;
        errdefer scorers.deinit(arena);
        while (fields.next()) |fid| {
            const child = if (@TypeOf(link).enabled) blk: {
                const def = self.schema.field(fid);
                if (!def.isAnalyzed() or (ph.terms.len > 1 and !def.positions)) continue;
                var scoped = ph;
                scoped.field = fid;
                break :blk try link.child(self, arena, seg, .{ .phrase = scoped }, statistics, mode, .field);
            } else try self.compileFieldPhrase(arena, seg, fid, ph, statistics, mode);
            if (child) |scorer| try scorers.append(arena, scorer);
        }
        if (scorers.items.len == 0) return null;
        if (scorers.items.len == 1) return scorers.items[0];
        return try createUnion(arena, scorers.items, 1, null);
    }

    fn compileFieldPhrase(
        self: *const Context,
        arena: Allocator,
        seg: *SegmentReader,
        fid: u16,
        ph: search_mod.PhraseClause,
        statistics: *const query_stats.Statistics,
        comptime mode: CompileMode,
    ) CompileError!?search_mod.Scorer {
        if (fid >= self.schema.numFields()) return error.InvalidQuery;
        const def = self.schema.field(fid);
        if (!def.isAnalyzed()) return null;
        if (ph.terms.len == 1) return self.compileTermMode(arena, seg, .{ .field = fid, .term = ph.terms[0] }, statistics, mode, Retrieval{});
        if (!def.positions) return null;
        // 모든 용어의 이터레이터 확보
        var terms: []PhraseScorer.Term = &.{};
        errdefer arena.free(terms);
        var all_found = true;
        for (ph.terms, 0..) |term, ti| {
            const info = (try self.preparedTermInfo(seg, statistics, fid, term)) orelse {
                all_found = false;
                break;
            };
            // The term count is known. Allocate once, only after the first
            // term exists, and initialize cursors directly in their final slots.
            if (terms.len == 0) terms = try arena.alloc(PhraseScorer.Term, ph.terms.len);
            terms[ti] = .{
                .postings = try posting_codec.PostingsIterator.initSource(arena, seg.idx_reader.byteSource(), seg.pos_reader.byteSource(), info.postings_offset, true),
                .text = term,
                .position = if (ph.positions.len == 0) @intCast(ti) else ph.positions[ti],
            };
            const postings = &terms[ti].postings;
            if (postings.df > seg.meta.num_docs) return error.CorruptFile;
            postings.doc_limit = seg.meta.num_docs;
        }
        if (!all_found) {
            arena.free(terms);
            return null;
        }
        var lead: usize = 0;
        for (terms, 0..) |term, ti| if (term.postings.docFreq() < terms[lead].postings.docFreq()) {
            lead = ti;
        };
        const ps = try arena.create(PhraseScorer);
        ps.* = .{
            .terms = terms,
            .lead = lead,
            .slop = ph.slop,
            .arena = arena,
            .score_stats = if (mode.needsScores()) try statistics.group(arena, fid, ph.terms, .phrase) else .{ .idf = 0, .avgdl = 1 },
            .needs_frequency = mode.needsScores(),
            .norms = if (self.schema.hasNorms(fid)) seg.norm_columns[self.schema.normColumnOf(fid).?] else &[_]u8{},
            .del = if (seg.del) |*d| d else null,
        };
        if (ph.slop == 0) ps.preparePositionOrder();
        return ps.handle(mode.needsScores(), statistics.similarity.provider == null);
    }

    fn compileBoolean(
        self: *const Context,
        arena: Allocator,
        seg: *SegmentReader,
        b: search_mod.BooleanNode,
        statistics: *const query_stats.Statistics,
        comptime mode: CompileMode,
        link: anytype,
    ) (if (@TypeOf(link).enabled) anyerror else CompileError)!?search_mod.Scorer {
        // Terminal OR keeps the terminal union lowering. Under a Boolean
        // parent, field unions retain their own composable cursor behavior.
        const nested_mode = comptime mode.forChild();
        const minimum = b.minimum_should_match orelse (if (b.musts.len == 0) @as(u32, 1) else 0);
        var musts: std.ArrayList(search_mod.Scorer) = .empty;
        errdefer musts.deinit(arena);
        var all_required: ?search_mod.Scorer = null;
        var missing_required = false;
        for (b.musts) |m| {
            var zero_all = false;
            const compiled = if (m == .boost and !@TypeOf(link).enabled)
                try self.compileBoost(arena, seg, m.boost, statistics, nested_mode, &zero_all, link)
            else
                try link.child(self, arena, seg, m, statistics, nested_mode, .must);
            if (compiled == null) {
                if (!@TypeOf(link).diagnostic) return null;
                missing_required = true;
                continue;
            }
            // Built-in scores are nonnegative. A provider may return -0,
            // whose bit pattern is changed by the original +0 contribution;
            // retain that provider's scored conjunction and demand contract.
            const identity = (!mode.needsScores() and compiled.?.specialization() == .all_documents) or
                (zero_all and statistics.similarity.provider == null);
            if (identity) {
                if (all_required == null or compiled.?.approx_df < all_required.?.approx_df) all_required = compiled;
                continue;
            }
            try musts.append(arena, compiled.?);
        }
        // Original MUST presence determines the default MSM and positive
        // universe even if every required membership identity was removed.
        if (musts.items.len == 0 and minimum == 0) if (all_required) |all| try musts.append(arena, all);
        var shoulds: std.ArrayList(search_mod.Scorer) = .empty;
        errdefer shoulds.deinit(arena);
        // With a required clause and MSM=0 these children affect only score.
        // Keep required SHOULD/standalone OR and every exclusion unchanged.
        const need_shoulds = mode.needsScores() or b.musts.len == 0 or minimum != 0;
        for (if (need_shoulds) b.shoulds else &.{}) |sh| {
            const terminal = mode == .scored and b.musts.len == 0 and b.must_nots.len == 0;
            const compiled = if (terminal) try link.child(self, arena, seg, sh, statistics, .scored, .should) else try link.child(self, arena, seg, sh, statistics, nested_mode, .should);
            if (compiled) |child| try shoulds.append(arena, child);
        }
        var nots: std.ArrayList(search_mod.Scorer) = .empty;
        errdefer nots.deinit(arena);
        for (b.must_nots) |mn| {
            if (try link.child(self, arena, seg, mn, statistics, mode.forMembership(), .must_not)) |s| try nots.append(arena, s);
        }
        if (@TypeOf(link).enabled and missing_required) return null;
        if (minimum > shoulds.items.len) return null;
        var optional: ?search_mod.Scorer = null;
        if (shoulds.items.len > 0) {
            // This union is a child of a required/exclusion operator even when
            // the Boolean node itself is terminal. Preserve child ownership of
            // its buffered traversal, just as for an explicitly nested OR.
            optional = if (musts.items.len != 0 or nots.items.len != 0)
                try union_plan.lowerUnion(arena, shoulds.items, @max(minimum, 1), null, nested_mode)
            else
                try union_plan.lowerUnion(arena, shoulds.items, @max(minimum, 1), null, mode);
        }
        var main: ?search_mod.Scorer = null;
        if (musts.items.len > 0) {
            // Each term compilation allocates its own mutable iterator/buffer
            // and borrows this same segment's deletion snapshot;
            // this proof does not follow merely from owning a handle array.
            const required = if (musts.items.len == 1) musts.items[0] else try ConjunctionScorer.createIndependentOwned(arena, musts.items);
            if (optional) |o| {
                if (minimum > 0) {
                    main = try ConjunctionScorer.createOwned(arena, try arena.dupe(search_mod.Scorer, &.{ required, o }));
                } else {
                    main = try RequiredOptionalScorer.create(arena, required, o);
                }
            } else main = required;
        } else main = optional;
        if (main == null) return null;
        // A later constant_score/boost wrapper can expose this membership
        // handle to scored AND. Removing an identity must not change its DF
        // ordering contribution, including an all-only MUST plus positive MSM.
        if (all_required) |all| main.?.approx_df = @min(main.?.approx_df, all.approx_df);
        if (nots.items.len == 0) return main;
        const ex = try arena.create(ExclusionScorer);
        ex.* = .{ .main = main.?, .nots = try nots.toOwnedSlice(arena) };
        return ex.handle();
    }
};

const normLen = norm_table_mod.documentLength;

const constantScoreBound = scorer_mod.unitScoreBound;

/// Ordered payload candidates remain an approximation. Predicate scorers check
/// deletions and the authoritative column view before emitting a document.
const PayloadCandidates = union(enum) {
    interval: payload_index_mod.DocumentRange.Interval,
    ids: struct { values: []const u32, index: usize = 0 },
    bitmap: bitmap_cursor_mod.Cursor,

    fn init(candidates: payload_index_mod.NumericCandidates, docs: u32) PayloadCandidates {
        return switch (candidates.values) {
            .ids => |ids| .{ .ids = .{ .values = ids } },
            .bitmap => |bits| .{ .bitmap = .{ .bits = bits, .docs = docs, .del = null } },
        };
    }

    fn advance(self: *PayloadCandidates, target: u32) !?u32 {
        if (self.* == .interval) {
            try execution_mod.charge(1);
            const found = @max(target, self.interval.first);
            if (found >= self.interval.end) return null;
            self.interval.first = found + 1;
            return found;
        }
        if (self.* == .bitmap) {
            const cursor = &self.bitmap;
            // Rejected candidates are consumed even when the predicate retries
            // the same target. BitmapScorer itself permits repeated current IDs.
            const next_target = if (cursor.cur == std.math.maxInt(u32)) target else @max(target, cursor.cur + 1);
            return if (try bitmap_cursor_mod.Cursor.advance(cursor, next_target)) cursor.cur else null;
        }
        const ids = &self.ids;
        try execution_mod.charge(1);
        var low = ids.index;
        if (low < ids.values.len and ids.values[low] < target) {
            var high = ids.values.len;
            while (low < high) {
                try execution_mod.charge(1);
                const mid = low + (high - low) / 2;
                if (ids.values[mid] < target) low = mid + 1 else high = mid;
            }
        }
        ids.index = low;
        if (low == ids.values.len) return null;
        ids.index += 1;
        return ids.values[low];
    }
};

pub const RangeScorer = struct {
    seg: *const SegmentReader,
    field: ?u16 = null,
    candidates: ?PayloadCandidates = null,
    // The snapshot owns the plan's field, and the request owns its allocator.
    // Keep the source after materialization: column probing is a capability,
    // not a side effect of whether enumeration has allocated its buffer yet.
    candidate_source: ?struct { plan: payload_index_mod.NumericPlan, allocator: Allocator } = null,
    numeric: ?view_mod.NumericCursor = null,
    numeric_kind: ?schema_mod.FieldType = null,
    min: u64 = 0,
    max: u64 = 0,
    exhausted: bool = false,
    cur: u32 = std.math.maxInt(u32),
    membership_only: bool = false,

    /// Only the lowering constructor installs a predicate-free range. This
    /// proof is consumed before movement and still excludes deleted documents.
    pub fn allDocuments(self: *const RangeScorer) bool {
        return self.field == null and self.candidates == null and self.candidate_source == null and
            !self.exhausted and self.cur == std.math.maxInt(u32);
    }

    fn handle(self: *RangeScorer, approximate: u32, comptime scored: bool) search_mod.Scorer {
        self.membership_only = !scored;
        // The compiler owns score demand. Keep scalar, borrowed window and
        // bound consistent without adding cursor state or per-document work.
        const Callbacks = struct {
            fn window(ctx: *anyopaque) anyerror!?scorer_mod.ScoreWindow {
                return RangeScorer.window(ctx, if (scored) 1 else 0);
            }
            fn bound(_: *anyopaque) anyerror!?scorer_mod.ScoreBound {
                return .{ .score = 0, .end_doc = std.math.maxInt(u32) - 1 };
            }
        };
        const scalar_candidates = self.candidates == null or (self.candidate_source != null and self.candidate_source.?.plan.approximate != null);
        const callbacks: scorer_mod.Scorer.Callbacks = .{
            .approx_df = approximate,
            // The constructor owns immutable predicate kind. Resolve numeric
            // seeking once here; ordinary ALL/EXISTS movement must not prepare
            // or test the numeric seek route for every visited document.
            .nextFn = if (self.field != null and self.numeric_kind != null and self.numeric != null) Movement(true).next else Movement(false).next,
            .advanceFn = if (self.field != null and self.numeric_kind != null and self.numeric != null) Movement(true).advance else Movement(false).advance,
            .docFn = doc,
            .scoreFn = if (scored) score else scorer_mod.zeroScore,
            .fixed_score = if (scored) 1 else 0,
            .retainFn = if (self.numeric_kind != null and self.numeric != null) candidateMask else null,
            .probeFn = if (scalar_candidates) probe else null,
            .retainDocsFn = if (scalar_candidates and self.numeric_kind != null and self.numeric != null) retainDocs else null,
            .boundFn = if (scored) constantScoreBound else Callbacks.bound,
            .pure_score = true,
            .windowFn = Callbacks.window,
        };
        if (self.field == null and self.candidates == null and self.candidate_source == null)
            return scorer_mod.Scorer.initNative(self, .all_documents, callbacks);
        return scorer_mod.Scorer.initNative(self, .generic, callbacks);
    }

    const MaskSummary = struct { count: u32, previous: ?u32 };
    pub const OwnedMask = struct {
        bits: []u8,
        allocator: Allocator,
        summary: ?MaskSummary = null,
    };

    fn writeNumericMask(self: *RangeScorer, bits: []u8, scope: ?*execution_mod.Scope) !MaskSummary {
        const Gate = struct {
            scorer: *RangeScorer,
            scope: ?*execution_mod.Scope,

            pub fn eligible(gate: *@This(), doc_id: u32) !bool {
                return doc_id < gate.scorer.limit() and !gate.scorer.seg.isDeleted(doc_id);
            }
            pub fn eligibleInBlock(gate: *@This(), doc_id: u32) !bool {
                return !gate.scorer.seg.isDeleted(doc_id);
            }
            pub fn checkBoolean(gate: *@This()) !void {
                try execution_mod.chargeScope(gate.scope, 1);
            }
        };
        var gate = Gate{ .scorer = self, .scope = scope };
        var count: u32 = 0;
        var previous: ?u32 = null;
        var first: u32 = 0;
        while (first < self.limit()) : (first += 64) {
            const length = @min(@as(u32, 64), self.limit() - first);
            // No mask byte is published until this bounded batch fits. This
            // preserves the former per-document work total while avoiding an
            // atomic scope update for every scalar row.
            try execution_mod.chargeScope(scope, length);
            const valid = if (length == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(length))) - 1;
            const matched = try self.numeric.?.refineRangeMask(first, valid, self.min, self.max, self.numeric_kind.?, &gate);
            count += @popCount(matched);
            if (matched != 0) previous = first + (63 - @as(u32, @clz(matched)));
            const offset: usize = first / 8;
            const bytes = @min(@as(usize, 8), bits.len - offset);
            for (bits[offset..][0..bytes], 0..) |*byte, i| byte.* = @truncate(matched >> @intCast(i * 8));
        }
        return .{ .count = count, .previous = previous };
    }

    /// Consume an unopened, membership-only numeric producer. The snapshot
    /// proves exact values and base/delta precedence; the consumer still owns
    /// deletion, vector presence and exact live counts. The existing candidate
    /// allocation is transferred, never copied or shared with a live cursor.
    /// An unindexed scalar range writes its final mask directly instead of
    /// publishing 64-document scorer windows into a growing selection.
    pub fn takeExactNumericMask(self: *RangeScorer, allocator: Allocator) !?OwnedMask {
        if (!self.membership_only or self.exhausted or self.cur != std.math.maxInt(u32)) return null;
        if (self.candidate_source) |source| {
            if (!source.plan.exact() or source.plan.bitmap_bytes == null or self.numeric_kind == null) return null;
            const candidates = if (self.candidates) |existing| switch (existing) {
                .bitmap => |cursor| payload_index_mod.NumericCandidates{ .values = .{ .bitmap = @constCast(cursor.bits) }, .count = 0, .approximate = 0 },
                .ids, .interval => return null,
            } else try source.plan.materialize(source.allocator);
            const bits = switch (candidates.values) {
                .bitmap => |bitmap| bitmap,
                .ids => unreachable,
            };
            self.candidates = null;
            self.candidate_source = null;
            self.exhausted = true;
            return .{ .bits = bits, .allocator = source.allocator };
        }
        if (self.candidates != null or self.field == null or self.numeric_kind == null or self.numeric == null) return null;
        const bits = try allocator.alloc(u8, presence.maskBytes(self.limit()));
        errdefer allocator.free(bits);
        const summary = try self.writeNumericMask(bits, execution_mod.borrowCurrent());
        self.exhausted = true;
        return .{ .bits = bits, .allocator = allocator, .summary = summary };
    }

    fn candidateMatches(self: *RangeScorer, d: u32) !bool {
        if (self.candidate_source) |source| if (source.plan.exact()) {
            try execution_mod.charge(1);
            return d < self.limit() and !self.seg.isDeleted(d);
        };
        return self.inRange(d);
    }

    fn inRange(self: *RangeScorer, d: u32) !bool {
        try execution_mod.charge(1);
        if (d >= self.limit() or self.seg.isDeleted(d)) return false;
        const field = self.field orelse return true;
        if (self.numeric_kind == null) {
            // A proven original scalar range already resolved its owner.
            // Ordinary EXISTS has no cursor and retains full overlay lookup.
            if (self.numeric) |*numeric| return presence.contains(numeric.presence, d);
            return try self.seg.present(field, d);
        }
        // NumericCursor already applies replacement/delta precedence and base
        // presence. Its empty row cannot match, so do not resolve them twice.
        return self.numeric.?.containsRange(d, self.min, self.max, self.numeric_kind.?);
    }

    /// Candidate work and deletion remain the scorer's policy. The numeric
    /// owner refines values using its existing cache and overlay precedence.
    /// This bounded call has no allocator/provider callback: Scope is borrowed
    /// only here, after candidate materialization, and is never retained.
    fn refineNumericMask(self: *RangeScorer, first: u32, bits: u64, comptime candidate_charge: bool) !u64 {
        if (bits == 0) return 0;
        const Gate = struct {
            scorer: *RangeScorer,
            scope: ?*execution_mod.Scope,

            pub fn eligible(gate: *@This(), d: u32) !bool {
                if (candidate_charge) try execution_mod.chargeScope(gate.scope, 1);
                try execution_mod.chargeScope(gate.scope, 1);
                return d < gate.scorer.limit() and !gate.scorer.seg.isDeleted(d);
            }

            pub fn eligibleInBlock(gate: *@This(), d: u32) !bool {
                // window already clipped this logical mask to the segment.
                // The mapped owner narrows it again to one physical block;
                // deletion and both dynamic work checkpoints remain here.
                if (candidate_charge) try execution_mod.chargeScope(gate.scope, 1);
                try execution_mod.chargeScope(gate.scope, 1);
                return !gate.scorer.seg.isDeleted(d);
            }

            pub fn checkBoolean(gate: *@This()) !void {
                try execution_mod.chargeScope(gate.scope, 1);
            }
        };
        var gate = Gate{ .scorer = self, .scope = execution_mod.borrowCurrent() };
        return self.numeric.?.refineRangeMask(first, bits, self.min, self.max, self.numeric_kind.?, &gate);
    }

    /// A bounded borrowed view, not another cursor or persistent mask cache.
    /// Keep the current document and payload position unchanged until the
    /// consumer advances. Sparse payload IDs remain only an approximation.
    fn window(ctx: *anyopaque, comptime score_value: f32) anyerror!?scorer_mod.ScoreWindow {
        const Scores = struct {
            const values: [64]f32 = @splat(score_value);
        };
        const self: *RangeScorer = @ptrCast(@alignCast(ctx));
        if (self.exhausted or self.cur == std.math.maxInt(u32)) return null;
        try execution_mod.charge(1);
        const first = self.cur;
        const end: u32 = @intCast(@min(@as(u64, first) + 63, @as(u64, self.limit()) - 1));
        // next/advance/probe already checked the current document exactly.
        var bits: u64 = 1;
        if (self.candidates) |*candidates| {
            switch (candidates.*) {
                .interval => |span| {
                    const count: u32 = @min(end + 1, span.end) - first;
                    bits = if (count == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(count))) - 1;
                    if (self.seg.del) |*del| {
                        var pending = bits;
                        while (pending != 0) {
                            try execution_mod.charge(1);
                            const slot: u6 = @intCast(@ctz(pending));
                            if (del.isDeleted(first + slot)) bits &= ~(@as(u64, 1) << slot);
                            pending &= pending - 1;
                        }
                    }
                },
                .ids => |*ids| {
                    var index = ids.index;
                    while (index < ids.values.len) : (index += 1) {
                        const candidate = ids.values[index];
                        if (candidate > end) break;
                        try execution_mod.charge(1);
                        if (try self.candidateMatches(candidate)) bits |= @as(u64, 1) << @as(u6, @intCast(candidate - first));
                    }
                },
                .bitmap => |*cursor| {
                    try execution_mod.charge(1);
                    const length = end - first + 1;
                    const valid = if (length == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(length))) - 1;
                    var remaining = presence.word(u64, cursor.bits, first);
                    if (remaining & ~valid != 0) return error.CorruptFile;
                    // Current was already refined by next/advance. Borrow the
                    // remaining source bits without moving its shared cursor.
                    remaining &= ~@as(u64, 1);
                    if (self.candidate_source != null and self.candidate_source.?.plan.exact()) {
                        // Values were proven by the owner, but dynamic work
                        // checkpoints retain candidate -> predicate order.
                        const scope = execution_mod.borrowCurrent();
                        var pending = remaining;
                        while (pending != 0) {
                            try execution_mod.chargeScope(scope, 1);
                            try execution_mod.chargeScope(scope, 1);
                            pending &= pending - 1;
                        }
                        if (self.seg.del) |del| remaining &= ~del.word(u64, first);
                        bits |= remaining;
                    } else if (self.field != null and self.numeric_kind != null and self.numeric != null) {
                        bits |= try self.refineNumericMask(first, remaining, true);
                    } else {
                        while (remaining != 0) {
                            try execution_mod.charge(1);
                            const shift: u6 = @intCast(@ctz(remaining));
                            remaining &= remaining - 1;
                            if (try self.inRange(first + @as(u32, shift))) bits |= @as(u64, 1) << shift;
                        }
                    }
                },
            }
        } else if (self.field == null or (self.numeric_kind == null and self.numeric != null and self.numeric.?.overlay == null and self.numeric.?.list == null)) {
            // Only owner-proven all/presence predicates may borrow masks.
            // Keep the successful per-address charge of inRange; a failed
            // bounded charge publishes no window and leaves the cursor intact.
            try execution_mod.charge(end - first);
            const length = end - first + 1;
            bits = if (length == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(length))) - 1;
            if (self.field != null) bits &= presence.word(u64, self.numeric.?.presence, first);
            if (self.seg.del) |del| bits &= ~del.word(u64, first);
        } else {
            if (self.field != null and self.numeric_kind != null and self.numeric != null) {
                const length = end - first + 1;
                const valid = if (length == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(length))) - 1;
                bits |= try self.refineNumericMask(first, valid & ~@as(u64, 1), false);
            } else {
                var candidate = first + 1;
                while (candidate <= end) : (candidate += 1) {
                    if (try self.inRange(candidate)) bits |= @as(u64, 1) << @as(u6, @intCast(candidate - first));
                }
            }
        }
        return .{ .first = first, .end_doc = end, .bits = bits, .scores = &Scores.values, .upper = score_value };
    }

    fn candidateMask(ctx: *anyopaque, first: u32, source: u64) anyerror!u64 {
        const self: *RangeScorer = @ptrCast(@alignCast(ctx));
        if (self.exhausted) return 0;
        return self.refineNumericMask(first, source, false);
    }

    fn retainDocs(ctx: *anyopaque, docs: []const u32, live: *u128) anyerror!void {
        const self: *RangeScorer = @ptrCast(@alignCast(ctx));
        if (self.exhausted or live.* == 0) {
            live.* = 0;
            return;
        }
        const scope = execution_mod.borrowCurrent();
        // Only borrow LocalWork on the callback-free native scalar path; fallback
        // overlay/list rows call execution_mod.charge directly inside containsRange.
        var local_work = if (self.numeric.?.isNativeScalar()) execution_mod.borrowLocalWork(scope) else null;
        defer if (local_work) |*w| w.finish();
        const has_del = self.seg.hasDeletions();
        const Gate = struct {
            scorer: *RangeScorer,
            scope: ?*execution_mod.Scope,
            work: ?*execution_mod.LocalWork,
            has_del: bool,

            inline fn chargeOne(gate: *@This()) !void {
                if (gate.work) |w| {
                    try w.charge(1);
                } else if (gate.scope) |sc| {
                    try execution_mod.chargeScope(sc, 1);
                }
            }

            pub inline fn eligible(gate: *@This(), d: u32) !bool {
                try gate.chargeOne();
                return d < gate.scorer.limit() and (!gate.has_del or !gate.scorer.seg.isDeleted(d));
            }

            pub inline fn eligibleInBlock(gate: *@This(), d: u32) !bool {
                try gate.chargeOne();
                return !gate.has_del or !gate.scorer.seg.isDeleted(d);
            }

            pub inline fn checkBoolean(gate: *@This()) !void {
                try gate.chargeOne();
            }
        };
        var gate = Gate{
            .scorer = self,
            .scope = scope,
            .work = if (local_work != null) &local_work.? else null,
            .has_del = has_del,
        };
        const matched = try self.numeric.?.refineRangeDocs(docs, live.*, self.min, self.max, self.numeric_kind.?, &gate);
        live.* = matched;
    }

    fn probe(ctx: *anyopaque, target: u32) anyerror!bool {
        const self: *RangeScorer = @ptrCast(@alignCast(ctx));
        if (self.exhausted or !try self.inRange(target)) return false;
        self.cur = target;
        return true;
    }

    fn limit(self: *RangeScorer) u32 {
        return self.seg.meta.num_docs;
    }

    // One movement owner and error/publication core, instantiated only for
    // the immutable predicate selected by handle. No second cursor state.
    fn Movement(comptime numeric_seek: bool) type {
        return struct {
            fn next(ctx: *anyopaque) anyerror!bool {
                const self: *RangeScorer = @ptrCast(@alignCast(ctx));
                return advance(ctx, if (self.cur == std.math.maxInt(u32)) 0 else self.cur + 1);
            }

            fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
                const self: *RangeScorer = @ptrCast(@alignCast(ctx));
                if (self.exhausted) return false;
                if (self.cur != std.math.maxInt(u32) and self.cur >= target) return true;
                if (self.candidates == null) if (self.candidate_source) |source| {
                    // Build privately. On failure no candidate cursor, position or
                    // exhausted state is published; callers may propagate or retry.
                    const materialized = try source.plan.materialize(source.allocator);
                    self.candidates = PayloadCandidates.init(materialized, self.limit());
                };
                if (self.candidates) |*candidates| {
                    while (try candidates.advance(target)) |d| {
                        if (d >= self.limit()) return error.CorruptFile;
                        if (try self.candidateMatches(d)) {
                            self.cur = d;
                            return true;
                        }
                    }
                    self.exhausted = true;
                    self.cur = std.math.maxInt(u32);
                    return false;
                }
                if (numeric_seek) {
                    const Gate = struct {
                        scorer: *RangeScorer,
                        scope: ?*execution_mod.Scope,

                        pub fn eligible(gate: *@This(), d: u32) !bool {
                            try execution_mod.chargeScope(gate.scope, 1);
                            return d < gate.scorer.limit() and !gate.scorer.seg.isDeleted(d);
                        }

                        pub fn eligibleInBlock(gate: *@This(), d: u32) !bool {
                            try execution_mod.chargeScope(gate.scope, 1);
                            return !gate.scorer.seg.isDeleted(d);
                        }

                        pub fn checkBoolean(gate: *@This()) !void {
                            try execution_mod.chargeScope(gate.scope, 1);
                        }
                    };
                    // Candidate materialization (and its allocation callbacks) is over.
                    // The numeric owner stops at the first match without pre-visiting
                    // any suffix. Only this scorer publishes logical cursor movement.
                    var gate = Gate{ .scorer = self, .scope = execution_mod.borrowCurrent() };
                    if (try self.numeric.?.findFirstRange(target, self.limit(), self.min, self.max, self.numeric_kind.?, &gate)) |d| {
                        self.cur = d;
                        return true;
                    }
                    self.exhausted = true;
                    self.cur = std.math.maxInt(u32);
                    return false;
                }
                var d = target;
                while (d < self.limit()) : (d += 1) {
                    if (try self.inRange(d)) {
                        self.cur = d;
                        return true;
                    }
                }
                self.exhausted = true;
                self.cur = std.math.maxInt(u32);
                return false;
            }
        };
    }

    fn doc(ctx: *anyopaque) u32 {
        const self: *RangeScorer = @ptrCast(@alignCast(ctx));
        return self.cur;
    }

    fn score(ctx: *anyopaque) f32 {
        _ = ctx;
        return 1;
    }
};





pub const SpanScorer = struct {
    const Leaf = struct { iterator: ?posting_codec.PostingsIterator };
    root: *spans.Node,
    leaves: []Leaf,
    memory: query_memory.Budget,
    limits: spans.Limits,
    norms: []const u8,
    del: ?*const deletion_codec.DelBitmap,
    avgdl: f32,
    similarity: similarity_mod.BM25,
    score_stats: query_stats.Scoring = undefined,
    idf_sum: f32 = 0,
    frequency: f32 = 0,
    interval_scoring: ?intervals_mod.Query = null,
    min_extent: u32 = 0,
    current: u32 = std.math.maxInt(u32),
    exhausted: bool = false,
    fn approx(self: *SpanScorer, node: *const spans.Node) u32 {
        return switch (node.operation) {
            .positioned => |p| blk: {
                var minimum: u32 = std.math.maxInt(u32);
                for (p.children) |child| minimum = @min(minimum, self.approx(child));
                break :blk minimum;
            },
            .relation => |relation| self.approx(relation.source),
            .none => 0,
            .leaf => |id| if (self.leaves[id].iterator) |iterator| iterator.df else 0,
            .or_nodes => |children| blk: {
                var total: u64 = 0;
                for (children) |child| total += self.approx(child);
                break :blk @intCast(@min(total, std.math.maxInt(u32)));
            },
            .near => |near| blk: {
                var minimum: u32 = std.math.maxInt(u32);
                for (near.children) |child| minimum = @min(minimum, self.approx(child));
                break :blk minimum;
            },
            .repeating => |repeat| self.approx(repeat.child),
            .extend => |v| self.approx(v.child),
            .filter => |filter| self.approx(filter.child),
            .position_range => |range| self.approx(range.child),
            .excluding => |exclude| self.approx(exclude.include),
            .containing, .within => |pair| @min(self.approx(pair.big), self.approx(pair.little)),
        };
    }
    fn intersection(self: *SpanScorer, children: []const *spans.Node, target: u32) anyerror!?u32 {
        if (children.len == 0) return null;
        var lead: usize = 0;
        for (children, 0..) |child, i| if (self.approx(child) < self.approx(children[lead])) {
            lead = i;
        };
        var candidate_doc = target;
        outer: while (true) {
            candidate_doc = (try self.candidate(children[lead], candidate_doc)) orelse return null;
            for (children, 0..) |child, i| {
                if (i == lead) continue;
                const found = (try self.candidate(child, candidate_doc)) orelse return null;
                if (found > candidate_doc) {
                    candidate_doc = found;
                    continue :outer;
                }
            }
            return candidate_doc;
        }
    }
    fn candidate(self: *SpanScorer, node: *spans.Node, target: u32) anyerror!?u32 {
        try execution_mod.charge(1);
        return switch (node.operation) {
            .positioned => |p| try self.intersection(p.children, target),
            .relation => |relation| try self.candidate(relation.source, target),
            .none => null,
            .leaf => |id| blk: {
                const iterator = if (self.leaves[id].iterator) |*value| value else break :blk null;
                if (!try iterator.advance(target)) break :blk null;
                break :blk iterator.doc();
            },
            .or_nodes => |children| blk: {
                var minimum: ?u32 = null;
                for (children) |child| if (try self.candidate(child, target)) |found| {
                    minimum = if (minimum) |old| @min(old, found) else found;
                };
                break :blk minimum;
            },
            .near => |near| try self.intersection(near.children, target),
            .repeating => |repeat| try self.candidate(repeat.child, target),
            .extend => |v| try self.candidate(v.child, target),
            .filter => |filter| try self.candidate(filter.child, target),
            .position_range => |range| try self.candidate(range.child, target),
            .excluding => |exclude| try self.candidate(exclude.include, target),
            .containing, .within => |pair| try self.intersection(&.{ pair.big, pair.little }, target),
        };
    }
    pub fn positions(self: *SpanScorer, id: usize) ![]const u32 {
        const iterator = if (self.leaves[id].iterator) |*value| value else return &.{};
        if (!try iterator.advance(self.current) or iterator.doc() != self.current) return &.{};
        return iterator.positions();
    }
    fn move(self: *SpanScorer, target: u32) anyerror!bool {
        if (self.exhausted) return false;
        if (self.current != std.math.maxInt(u32) and self.current >= target) return true;
        var requested = target;
        while (try self.candidate(self.root, requested)) |found| {
            self.current = found;
            if (self.del == null or !self.del.?.isDeleted(found)) {
                self.limits.work = 0;
                const intervals = try self.root.evaluate(self.memory.allocator(), &self.limits, self);
                if (intervals.len > 0) {
                    self.frequency = 0;
                    for (intervals) |match| {
                        const denominator: i64 = if (self.interval_scoring != null) @max(1, @as(i64, match.end) - match.start - self.min_extent + 1) else @as(i64, match.width) + 1;
                        self.frequency += 1 / @as(f32, @floatFromInt(denominator));
                    }
                    return true;
                }
            }
            if (found == std.math.maxInt(u32)) break;
            requested = found + 1;
        }
        self.exhausted = true;
        self.current = std.math.maxInt(u32);
        return false;
    }
    fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
        const self: *SpanScorer = @ptrCast(@alignCast(ctx));
        return self.move(target) catch |err| {
            if (err == error.OutOfMemory and self.memory.limited) return error.QueryTooComplex;
            return err;
        };
    }
    fn next(ctx: *anyopaque) anyerror!bool {
        const self: *SpanScorer = @ptrCast(@alignCast(ctx));
        const target = if (self.current == std.math.maxInt(u32)) 0 else self.current + 1;
        return advance(ctx, target);
    }
    fn doc(ctx: *anyopaque) u32 {
        const self: *SpanScorer = @ptrCast(@alignCast(ctx));
        return self.current;
    }
    fn score(ctx: *anyopaque) f32 {
        const self: *SpanScorer = @ptrCast(@alignCast(ctx));
        if (self.interval_scoring) |interval| return intervals_mod.score(self.frequency, interval.pivot, interval.exponent);
        return self.score_stats.score(self.frequency, normLen(self.norms, self.current));
    }
};

const TermScorer = term_mod.Scorer;
const PhraseScorer = phrase_mod.Scorer;
const ConjunctionScorer = conjunction_mod.Scorer;

const RequiredOptionalScorer = composite.RequiredOptionalScorer;
const BoostScorer = composite.BoostScorer;
const ExclusionScorer = composite.ExclusionScorer;

const createUnion = union_plan.createUnion;

const BitmapScorer = bitmap_cursor_mod.Cursor;

const bitmapHandle = BitmapScorer.handle;

// Authoritative column predicates scan immutable docvalues. Boxes test a complete tuple, never independent
// per-axis existence, so multiple points do not produce cross-point matches.
const TypedRangeScorer = struct {
    seg: *const SegmentReader,
    field: u16,
    // Nested scans have no indexed candidate stream. Keep their evaluator in
    // the same mutually exclusive state slot instead of enlarging every scan.
    traversal: union(enum) { scan, candidates: PayloadCandidates, nested: nested_mod.Evaluator } = .scan,
    def: schema_mod.FieldDef,
    node: search_mod.Node,
    arena: Allocator = undefined,
    doc_scratch: ?std.heap.ArenaAllocator = null,
    cur: u32 = std.math.maxInt(u32),
    exhausted: bool = false,
    fn scratchAlloc(self: *@This()) !Allocator {
        if (self.doc_scratch == null) {
            self.doc_scratch = std.heap.ArenaAllocator.init(self.arena);
        } else if (!self.doc_scratch.?.reset(.retain_capacity)) {
            return error.OutOfMemory;
        }
        return self.doc_scratch.?.allocator();
    }
    fn matches(self: *@This(), d: u32) !bool {
        try execution_mod.charge(1);
        if (self.seg.isDeleted(d)) return false;
        if (self.node == .json_path or self.node == .json_nested) {
            const row = try self.seg.jsonRow(self.field, d, self.def.json_options);
            const is_paged = switch (row) {
                .base => |b| b.values.paged != null,
                .overlay => self.seg.sourceDirectory().paged_blocks and !self.seg.sourceDirectory().isRam(),
                else => false,
            };
            const row_alloc = if (is_paged) try self.scratchAlloc() else self.arena;
            if (self.node == .json_path) return fields_mod.matchesRow(row_alloc, row, self.node.json_path);
            for (0..row.len()) |i| {
                if (self.traversal == .nested) {
                    if (try self.traversal.nested.matches(try row.events(row_alloc, i))) return true;
                }
            }
            return false;
        }
        const row = try self.seg.binaryRow(self.field, d);
        var tuple_buf: [128]u8 = undefined;
        for (0..row.len()) |i| {
            try execution_mod.charge(1);
            const vlen = try row.byteLen(i);
            if (vlen > tuple_buf.len) return error.CorruptFile;
            const bytes = try row.readInto(i, tuple_buf[0..vlen]);
            try typed_mod.validate(self.def, bytes);
            if (self.node == .ip_range) {
                const r = self.node.ip_range;
                if (std.mem.order(u8, bytes, &r.min) != .lt and std.mem.order(u8, bytes, &r.max) != .gt) return true;
            } else if (self.node == .u64_point_range) {
                const r = self.node.u64_point_range;
                var all = true;
                for (r.min, r.max, 0..) |low, high, axis| {
                    try execution_mod.charge(1);
                    const v = typed_mod.unsignedCoordinate(bytes, axis);
                    if (v < low or v > high) {
                        all = false;
                        break;
                    }
                }
                if (all) return true;
            } else if (self.node == .i64_point_range) {
                const r = self.node.i64_point_range;
                var all = true;
                for (r.min, r.max, 0..) |low, high, axis| {
                    try execution_mod.charge(1);
                    const v = typed_mod.integerCoordinate(bytes, axis);
                    if (v < low or v > high) {
                        all = false;
                        break;
                    }
                }
                if (all) return true;
            } else {
                const r = self.node.point_range;
                var all = true;
                for (r.min, r.max, 0..) |low, high, axis| {
                    try execution_mod.charge(1);
                    const v = typed_mod.coordinate(bytes, axis);
                    if (v < low or v > high) {
                        all = false;
                        break;
                    }
                }
                if (all) return true;
            }
        }
        return false;
    }
    fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.exhausted) return false;
        if (self.cur != std.math.maxInt(u32) and self.cur >= target) return true;
        if (self.traversal == .candidates) {
            const candidates = &self.traversal.candidates;
            while (try candidates.advance(target)) |d| {
                if (d >= self.seg.meta.num_docs) return error.CorruptFile;
                if (try self.matches(d)) {
                    self.cur = d;
                    return true;
                }
            }
            self.exhausted = true;
            self.cur = std.math.maxInt(u32);
            return false;
        }
        var d = target;
        while (d < self.seg.meta.num_docs) : (d += 1) if (try self.matches(d)) {
            self.cur = d;
            return true;
        };
        self.exhausted = true;
        self.cur = std.math.maxInt(u32);
        return false;
    }
    fn next(ctx: *anyopaque) anyerror!bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return advance(ctx, if (self.cur == std.math.maxInt(u32)) 0 else self.cur + 1);
    }
    fn doc(ctx: *anyopaque) u32 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.cur;
    }
    fn score(_: *anyopaque) f32 {
        return 1;
    }
};

test "numeric range windows preserve candidate refinement overlay missing deletion and borrowed position" {
    const a = std.testing.allocator;
    var fixture = try test_index_mod.Index.init();
    defer fixture.deinit();
    var dir = try test_directory.Directory.create(a, std.testing.io, fixture.path());
    defer dir.close();
    try dir.ensureLayout();
    const docs = 193;
    var values: [docs]u64 = undefined;
    var present_bits = @as([(docs + 7) / 8]u8, @splat(255));
    var expected_present: [docs]bool = undefined;
    var expected_values: [docs]u64 = undefined;
    for (&values, 0..) |*value, i| {
        value.* = (i * 11) % 17;
        expected_values[i] = value.*;
        expected_present[i] = i % 7 != 0;
        if (!expected_present[i]) present_bits[i / 8] &= ~(@as(u8, 1) << @as(u3, @intCast(i % 8)));
    }
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try formats.writeColumns(&image, a, docs, &.{.{ .field_id = 0, .values = &values }});
    try dir.writeSegmentFile("range", test_directory.ext_column, image.items);
    var presence_image: std.ArrayList(u8) = .empty;
    defer presence_image.deinit(a);
    try presence.write(&presence_image, a, docs, &.{.{ .items = &present_bits, .capacity = present_bits.len, .pointer_stability = .{} }});
    const owner = try test_columns.MappedOwner.open(a, &dir, "range", try presence.Reader.init(presence_image.items, docs, 1));
    defer owner.deinit(a);
    var changes_image: std.ArrayList(u8) = .empty;
    defer changes_image.deinit(a);
    var target = formats.ListSink{ .list = &changes_image, .gpa = a };
    const changed_ids = [_]u32{ 3, 7, 66, 128, 190 };
    var changes_writer = try delta_mod.Writer.init(a, target.sink(), .numeric, 0, docs, &changed_ids);
    defer changes_writer.deinit();
    for (changed_ids, [_]?u64{ null, 5, 7, null, 3 }) |id, value| {
        expected_present[id] = value != null;
        const one = [_]u64{value orelse 0};
        if (value) |v| expected_values[id] = v;
        try changes_writer.numeric(view_mod.NumericRow{ .slice = if (value != null) &one else &.{} });
    }
    try changes_writer.finish();
    const overlay = view_mod.Field{ .ref = .{ .field = 0, .delta = 1 }, .changes = try delta_mod.Reader.init(changes_image.items) };
    var deleted = try deletion_codec.DelBitmap.init(a, docs);
    defer deleted.deinit(a);
    for ([_]u32{ 5, 64, 130 }) |id| deleted.deleteDoc(id);
    // Only these immutable segment members are used by this real RangeScorer.
    const meta = test_segment.SegmentMeta{ .id = @splat(0), .num_docs = docs, .total_tokens = &.{}, .doc_counts = &.{} };
    var segment: SegmentReader = undefined;
    segment.meta = &meta;
    segment.del = deleted;
    for ([_]bool{ false, true }) |proven_presence| {
        var range = RangeScorer{
            .seg = &segment,
            .field = if (proven_presence) @as(u16, 0) else null,
            .numeric = if (proven_presence) .{ .docs = docs, .overlay = null, .presence = &present_bits, .scalar = try owner.cursor(0) } else null,
        };
        var handle = range.handle(docs, true);
        var alive = try handle.next();
        var seen: usize = 0;
        while (alive) {
            const current = handle.doc();
            const window = (try handle.windowFn.?(handle.ctx)).?;
            try std.testing.expectEqual(current, handle.doc());
            for (window.first..@as(usize, window.end_doc) + 1) |id| {
                const expected = (!proven_presence or id % 7 != 0) and id != 5 and id != 64 and id != 130;
                const matched = window.bits & (@as(u64, 1) << @intCast(id - window.first)) != 0;
                try std.testing.expectEqual(expected, matched);
                if (matched) seen += 1;
            }
            alive = try handle.advance(window.end_doc + 1);
        }
        var expected_count: usize = 0;
        for (0..docs) |id| if ((!proven_presence or id % 7 != 0) and id != 5 and id != 64 and id != 130) {
            expected_count += 1;
        };
        try std.testing.expectEqual(expected_count, seen);
    }
    for ([_][2]u64{ .{ 3, 7 }, .{ 7, 7 }, .{ 0, 16 } }) |bounds| {
        var expected: [docs]bool = undefined;
        var candidate_ids: [docs]u32 = undefined;
        var candidate_bits: [(docs + 7) / 8]u8 = @splat(0);
        var candidate_count: usize = 0;
        for (&expected, 0..) |*matched, i| {
            matched.* = expected_present[i] and expected_values[i] >= bounds[0] and expected_values[i] <= bounds[1] and i != 5 and i != 64 and i != 130;
            // A sorted approximation includes false positives, never omits a match.
            if (matched.* or i % 11 == 0) {
                candidate_ids[candidate_count] = @intCast(i);
                presence.set(&candidate_bits, @intCast(i));
                candidate_count += 1;
            }
        }
        const Representation = enum { scan, ids, bitmap };
        for ([_]Representation{ .scan, .ids, .bitmap }) |representation| {
            var range = RangeScorer{
                .seg = &segment,
                .field = 0,
                .numeric_kind = .u64,
                .numeric = .{ .docs = docs, .overlay = &overlay, .presence = &present_bits, .scalar = try owner.cursor(0) },
                .min = bounds[0],
                .max = bounds[1],
                .candidates = switch (representation) {
                    .scan => null,
                    .ids => .{ .ids = .{ .values = candidate_ids[0..candidate_count] } },
                    .bitmap => .{ .bitmap = .{ .bits = &candidate_bits, .docs = docs, .del = null } },
                },
            };
            const initial = range;
            var handle = range.handle(docs, true);
            var seen = @as([docs]bool, @splat(false));
            var alive = try handle.next();
            while (alive) {
                const current = handle.doc();
                const candidate_position: usize = if (range.candidates) |c| switch (c) {
                    .ids => |ids| ids.index,
                    .bitmap => |bitmap| bitmap.cur,
                    .interval => |span| span.first,
                } else 0;
                const window = (try handle.windowFn.?(handle.ctx)).?;
                const repeated = (try handle.windowFn.?(handle.ctx)).?;
                try std.testing.expectEqual(current, handle.doc());
                const after_position: usize = if (range.candidates) |c| switch (c) {
                    .ids => |ids| ids.index,
                    .bitmap => |bitmap| bitmap.cur,
                    .interval => |span| span.first,
                } else 0;
                try std.testing.expectEqual(candidate_position, after_position);
                try std.testing.expectEqual(window.bits, repeated.bits);
                try std.testing.expectEqual(current, window.first);
                try std.testing.expect(window.end_doc - window.first < 64);
                if (window.end_doc - current > 17) {
                    var moved = range;
                    var moved_handle = moved.handle(docs, true);
                    var wanted: u32 = current + 17;
                    while (wanted < docs and !expected[wanted]) : (wanted += 1) {}
                    try std.testing.expectEqual(wanted < docs, try moved_handle.advance(current + 17));
                    if (wanted < docs) try std.testing.expectEqual(wanted, moved_handle.doc());
                }
                for (window.first..@as(usize, window.end_doc) + 1) |id| {
                    const bit = window.bits & (@as(u64, 1) << @as(u6, @intCast(id - window.first))) != 0;
                    try std.testing.expectEqual(expected[id], bit);
                    if (bit) {
                        try std.testing.expect(!seen[id]);
                        seen[id] = true;
                        try std.testing.expectEqual(@as(f32, 1), window.scores[id - window.first]);
                    }
                }
                alive = try handle.advance(window.end_doc + 1);
            }
            try std.testing.expectEqualSlices(bool, &expected, &seen);
            const Sink = struct {
                expected: *const [docs]bool,
                seen: [docs]bool = @splat(false),
                calls: usize = 0,
                matches: usize = 0,
                fn consume(ctx: *anyopaque, block: test_stream.Block) anyerror!test_stream.Outcome {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.calls += 1;
                    var live = block.live;
                    while (live != 0) {
                        const slot: usize = @ctz(live);
                        live &= live - 1;
                        const id = block.docs[slot];
                        try std.testing.expect(self.expected[id] and !self.seen[id]);
                        try std.testing.expectEqual(@as(f32, 1), try block.score(slot));
                        self.seen[id] = true;
                        self.matches += 1;
                    }
                    return .{};
                }
            };
            var streamed = initial;
            var stream_handle = streamed.handle(docs, true);
            var sink = Sink{ .expected = &expected };
            var consumer = test_stream.Consumer{ .context = &sink, .complete = true, .consume_fn = Sink.consume };
            try stream_handle.stream(&consumer);
            try std.testing.expectEqualSlices(bool, &expected, &sink.seen);
            try std.testing.expect(sink.calls < sink.matches);
        }
    }
}
test "numeric range windows keep boolean errors and fail before publishing on cancellation or budget" {
    const a = std.testing.allocator;
    var fixture = try test_index_mod.Index.init();
    defer fixture.deinit();
    var dir = try test_directory.Directory.create(a, std.testing.io, fixture.path());
    defer dir.close();
    try dir.ensureLayout();
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try formats.writeColumns(&image, a, 2, &.{.{ .field_id = 0, .values = &.{ 1, 2 } }});
    try dir.writeSegmentFile("boolean", test_directory.ext_column, image.items);
    var present_bits = [_]u8{3};
    var presence_image: std.ArrayList(u8) = .empty;
    defer presence_image.deinit(a);
    try presence.write(&presence_image, a, 2, &.{.{ .items = &present_bits, .capacity = present_bits.len, .pointer_stability = .{} }});
    const owner = try test_columns.MappedOwner.open(a, &dir, "boolean", try presence.Reader.init(presence_image.items, 2, 1));
    defer owner.deinit(a);
    var meta = test_segment.SegmentMeta{ .id = @splat(0), .num_docs = 2, .total_tokens = &.{}, .doc_counts = &.{} };
    var segment: SegmentReader = undefined;
    segment.meta = &meta;
    segment.del = null;
    var range = RangeScorer{ .seg = &segment, .field = 0, .numeric_kind = .boolean, .numeric = .{ .docs = 2, .overlay = null, .presence = &present_bits, .scalar = try owner.cursor(0) }, .min = 0, .max = 3 };
    var handle = range.handle(2, true);
    try std.testing.expect(try handle.next());
    try std.testing.expectError(error.CorruptFile, handle.windowFn.?(handle.ctx));
    try std.testing.expectEqual(@as(u32, 0), handle.doc());
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 100 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.SearchCancelled, handle.windowFn.?(handle.ctx));
    cancelled.store(false, .release);
    scope.max_work = 0;
    try std.testing.expectError(error.QueryTooComplex, handle.windowFn.?(handle.ctx));
    try std.testing.expectEqual(@as(u32, 0), handle.doc());
    meta.num_docs = 65;
    var all = RangeScorer{ .seg = &segment, .cur = 1 };
    var all_handle = all.handle(65, true);
    scope.max_work = 64;
    scope.work.store(0, .monotonic);
    const full = (try all_handle.windowFn.?(all_handle.ctx)).?;
    try std.testing.expectEqual(std.math.maxInt(u64), full.bits);
    try std.testing.expectEqual(@as(usize, 64), scope.work.load(.monotonic));
    scope.max_work = 63;
    scope.work.store(0, .monotonic);
    try std.testing.expectError(error.QueryTooComplex, all_handle.windowFn.?(all_handle.ctx));
    try std.testing.expect(scope.work.load(.monotonic) <= scope.max_work);
    try std.testing.expectEqual(@as(u32, 1), all_handle.doc());
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, all_handle.windowFn.?(all_handle.ctx));
}
test "numeric payload bitmap lowering keeps broad DF full coverage and public result order" {
    const a = std.testing.allocator;
    var fixture = try test_index_mod.Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "rank", .type = .u64, .filter_index = true });
    var writer = try test_lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    const docs = 257;
    for (0..docs) |id| {
        var buffer: [20]u8 = undefined;
        const value = try std.fmt.bufPrint(&buffer, "{d}", .{id % 17});
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = value }} });
    }
    try writer.commit();
    var reader = try test_lib_mod.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    const context = Context{ .schema = &reader.schema, .segments = reader.segments };
    for ([_]u64{ 0, 8, 16 }) |high| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const range = search_mod.RangeClause{ .field = 0, .min = 0, .max = high };
        var scorer = (try context.compileRange(arena.allocator(), &reader.segments[0], range, true)).?;
        const state: *RangeScorer = scorer.native(RangeScorer).?;
        if (high == 8) {
            try std.testing.expect(state.candidates == null);
            try std.testing.expect(state.candidate_source != null);
            try std.testing.expect(scorer.probeFn != null);
            try std.testing.expectEqual(@as(u32, docs), scorer.approx_df);
        } else if (high == 16) {
            try std.testing.expect(state.candidates == null);
            try std.testing.expect(state.candidate_source == null);
            try std.testing.expect(scorer.specialization() == .all_documents);
        } else {
            // The validated single-value base supplies the same exact DF
            // without enumerating candidates. A follower can probe directly.
            try std.testing.expect(state.candidates == null);
            try std.testing.expect(state.candidate_source != null);
            try std.testing.expect(state.candidate_source.?.plan.exact());
            try std.testing.expect(scorer.probeFn != null);
        }
        var expected: [docs]u32 = undefined;
        var count: usize = 0;
        for (0..docs) |id| if (id % 17 <= high) {
            expected[count] = @intCast(id);
            count += 1;
        };
        var at: usize = 0;
        while (try scorer.next()) : (at += 1) try std.testing.expectEqual(expected[at], scorer.doc());
        try std.testing.expectEqual(count, at);
        if (high == 8) try std.testing.expect(state.candidates.? == .bitmap);
        if (high == 0) try std.testing.expectEqual(@as(u32, @intCast(count)), scorer.approx_df);
        // Membership registration must preserve the actual predicate and DF,
        // while every exposed score representation agrees on canonical +0.
        var member = (try context.compileRange(arena.allocator(), &reader.segments[0], range, false)).?;
        try std.testing.expectEqual(scorer.approx_df, member.approx_df);
        try std.testing.expect(member.scoreFn == scorer_mod.zeroScore);
        try std.testing.expect(try member.next());
        const current = member.doc();
        const member_window = (try member.windowFn.?(member.ctx)).?;
        try std.testing.expectEqual(current, member.doc());
        try std.testing.expectEqual(@as(f32, 0), member.score());
        try std.testing.expectEqual(@as(f32, 0), member_window.upper);
        try std.testing.expectEqual(@as(f32, 0), (try member.bound()).?.score);
        for (member_window.first..@as(usize, member_window.end_doc) + 1) |id| {
            const bit: u6 = @intCast(id - member_window.first);
            try std.testing.expectEqual(id % 17 <= high, member_window.bits & (@as(u64, 1) << bit) != 0);
            try std.testing.expectEqual(@as(f32, 0), member_window.scores[bit]);
        }
        if (high == 8) {
            var limited = execution_mod.Scope{ .cancelled = null, .max_work = 3 };
            limited.enter();
            defer limited.leave();
            try std.testing.expectError(error.QueryTooComplex, member.windowFn.?(member.ctx));
            try std.testing.expectEqual(@as(usize, 3), limited.work.load(.monotonic));
            try std.testing.expectEqual(current, member.doc());
        }
        const query = search_mod.Query{ .root = .{ .range = range } };
        try std.testing.expectEqual(@as(u64, @intCast(count)), try reader.count(arena.allocator(), query));
        const constant = search_mod.Query{ .root = .{ .constant_score = &query.root } };
        const constant_hits = try reader.search(arena.allocator(), constant, docs);
        try std.testing.expectEqual(count, constant_hits.len);
        for (constant_hits, expected[0..count]) |hit, id| {
            try std.testing.expectEqual(id, hit.doc_id);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }

        const hits = try reader.search(arena.allocator(), query, docs);
        try std.testing.expectEqual(count, hits.len);
        for (hits, expected[0..count]) |hit, id| {
            try std.testing.expectEqual(id, hit.doc_id);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }
    }
}
test "numeric fixed DF defers candidates across probes borrowed windows and materialization failures" {
    const a = std.testing.allocator;
    var fixture = try test_index_mod.Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "rank", .type = .u64, .filter_index = true });
    var writer = try test_lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    const docs = 97;
    for (0..docs) |id| {
        var buffer: [20]u8 = undefined;
        const value = try std.fmt.bufPrint(&buffer, "{d}", .{id});
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = value }} });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const context = Context{ .schema = &reader.schema, .segments = reader.segments };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const range = search_mod.RangeClause{ .field = 0, .min = 10, .max = 90 };
    var scorer = (try context.compileRange(arena.allocator(), &reader.segments[0], range, true)).?;
    const state: *RangeScorer = scorer.native(RangeScorer).?;
    try std.testing.expectEqual(@as(u32, docs), scorer.approx_df);
    try std.testing.expect(state.candidates == null and state.candidate_source != null);
    const request_allocator = state.candidate_source.?.allocator;
    var memory = query_memory.Budget{ .backing = a, .max_bytes = 0, .refund = true };
    state.candidate_source.?.allocator = memory.allocator();
    try std.testing.expect(!try scorer.probeFn.?(scorer.ctx, 3));
    try std.testing.expect(try scorer.probeFn.?(scorer.ctx, 30));
    const window = (try scorer.windowFn.?(scorer.ctx)).?;
    const repeated = (try scorer.windowFn.?(scorer.ctx)).?;
    try std.testing.expectEqualDeep(window, repeated);
    for (window.first..@as(usize, window.end_doc) + 1) |id| {
        const matched = window.bits & (@as(u64, 1) << @intCast(id - window.first)) != 0;
        try std.testing.expectEqual(id >= 10 and id <= 90, matched);
    }
    try std.testing.expect(try scorer.advance(30));
    try std.testing.expectEqual(@as(u32, 30), scorer.doc());
    try std.testing.expect(state.candidates == null);
    try std.testing.expectEqual(@as(usize, 0), memory.requested);
    try std.testing.expectError(error.OutOfMemory, scorer.advance(40));
    try std.testing.expect(state.candidates == null and !state.exhausted);
    try std.testing.expectEqual(@as(u32, 30), scorer.doc());
    {
        memory.max_bytes = presence.maskBytes(docs);
        var cancelled = std.atomic.Value(bool).init(false);
        var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = memory.max_bytes + 8 };
        scope.enter();
        defer scope.leave();
        // Initialization and some tree work succeed, but the complete range
        // cannot fit. The private partial buffer must be freed, not published.
        try std.testing.expectError(error.QueryTooComplex, scorer.advance(40));
        try std.testing.expect(memory.peak_bytes > 0);
        try std.testing.expectEqual(@as(usize, 0), memory.requested);
        try std.testing.expect(state.candidates == null and !state.exhausted);
        try std.testing.expectEqual(@as(u32, 30), scorer.doc());
        cancelled.store(true, .release);
        try std.testing.expectError(error.SearchCancelled, scorer.advance(40));
        try std.testing.expect(state.candidates == null and !state.exhausted);
        try std.testing.expectEqual(@as(u32, 30), scorer.doc());
    }
    state.candidate_source.?.allocator = request_allocator;
    try std.testing.expect(try scorer.advance(40));
    try std.testing.expect(state.candidates.? == .bitmap);
    const bits = state.candidates.?.bitmap.bits;
    try std.testing.expectEqual(presence.maskBytes(docs), bits.len);
    for (0..docs) |id| try std.testing.expectEqual(id >= 10 and id <= 90, presence.contains(bits, @intCast(id)));
    // Probing remains a capability after the enumeration buffer exists. Its
    // borrowed window must not move the independently positioned bitmap.
    try std.testing.expect(try scorer.probeFn.?(scorer.ctx, 50));
    const candidate_position = state.candidates.?.bitmap.cur;
    const after_probe = (try scorer.windowFn.?(scorer.ctx)).?;
    try std.testing.expectEqual(candidate_position, state.candidates.?.bitmap.cur);
    for (after_probe.first..@as(usize, after_probe.end_doc) + 1) |id| {
        const matched = after_probe.bits & (@as(u64, 1) << @intCast(id - after_probe.first)) != 0;
        try std.testing.expectEqual(id <= 90, matched);
    }
    try std.testing.expect(try scorer.next());
    try std.testing.expectEqual(@as(u32, 51), scorer.doc());
    try std.testing.expectEqual(@intFromPtr(bits.ptr), @intFromPtr(state.candidates.?.bitmap.bits.ptr));
    try std.testing.expect(!try scorer.advance(91));
    try std.testing.expect(state.exhausted);
}
test "numeric ordered scalar range uses an interval with duplicates deletions and bounded windows" {
    const a = std.testing.allocator;
    var fixture = try test_index_mod.Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "rank", .type = .u64, .filter_index = true });
    var writer = try test_lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..513) |id| {
        var buffer: [20]u8 = undefined;
        const value = try std.fmt.bufPrint(&buffer, "{d}", .{id / 3});
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = value }} });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const segment = &reader.segments[0];
    var del = try deletion_codec.DelBitmap.init(a, 513);
    defer del.deinit(a);
    del.deleteDoc(64);
    segment.del = del;
    const context = Context{ .schema = &reader.schema, .segments = reader.segments };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const clause = search_mod.RangeClause{ .field = 0, .min = 10, .max = 29 };
    var scorer = (try context.compileRange(arena.allocator(), segment, clause, true)).?;
    const state = scorer.native(RangeScorer).?;
    try std.testing.expect(state.candidates.? == .interval);
    try std.testing.expectEqual(@as(u32, 30), state.candidates.?.interval.first);
    try std.testing.expectEqual(@as(u32, 90), state.candidates.?.interval.end);
    try std.testing.expect(try scorer.next());
    const window = (try scorer.windowFn.?(scorer.ctx)).?;
    for (window.first..@as(usize, window.end_doc) + 1) |id| {
        const present = window.bits & (@as(u64, 1) << @intCast(id - window.first)) != 0;
        try std.testing.expectEqual(id < 90 and id != 64, present);
    }
    const query = search_mod.Query{ .root = .{ .range = clause } };
    try std.testing.expectEqual(@as(u64, 59), try reader.count(arena.allocator(), query));
    const hits = try reader.search(arena.allocator(), query, 129);
    try std.testing.expectEqual(@as(usize, 59), hits.len);
    for (hits, 0..) |hit, i| {
        try std.testing.expectEqual(@as(u32, @intCast(30 + i + @intFromBool(i >= 34))), hit.doc_id);
        try std.testing.expectEqual(@as(f32, 1), hit.score);
    }
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 100 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.SearchCancelled, scorer.advance(65));
    cancelled.store(false, .release);
    scope.max_work = 0;
    try std.testing.expectError(error.QueryTooComplex, scorer.advance(65));
}
