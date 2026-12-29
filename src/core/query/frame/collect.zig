//! One bounded typed collector for prepared query and retained candidate sources.
const std = @import("std");
const model = @import("model.zig");
const owner = @import("owner.zig");
const values = model.values;
const reader_mod = @import("../../index/read/reader.zig");
const execution = @import("../../runtime/execution.zig");
const selection = @import("../collect/selection.zig");
const sort = @import("../../values/selection.zig");
const aggregate = @import("aggregate.zig");
const hll = @import("hll.zig");
const A = std.mem.Allocator;
const Scalar = model.Scalar;
const Hit = @import("../collect/field_order.zig").Hit;
pub const Entry = struct {
    source: usize = 0,
    hit: Hit,
    values: []const ?Scalar,
    key: []const u8,
    projection: []const ?Scalar = &.{},
    collapse_key: ?Scalar = null,
};
pub const Result = struct {
    allocator: A,
    storage: *std.heap.ArenaAllocator,
    entries: []const Entry,
    namespace: []const u8,
    total_hits: ?u64,
    aggregates: []const aggregate.Result,
    matched_addresses: []const model.Address = &.{},
    pub fn deinit(self: *Result) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};
/// Complete per-input evidence, borrowed only during receiver.accept.
pub const Partial = struct {
    source: usize,
    count: u64,
    matched_addresses: []const model.Address,
    states: []const aggregate.State,
    pub fn aggregates(self: Partial, arena: *std.heap.ArenaAllocator) ![]const aggregate.Result {
        const a = arena.allocator();
        const out = try a.alloc(aggregate.Result, self.states.len);
        for (self.states, out) |*state, *value| value.* = try state.finish(a);
        return out;
    }
};
pub const RankedRows = struct {
    entries: []const Entry,
    namespace: []const u8,
    total_hits: ?u64,
    pub fn deinit(self: *RankedRows, a: A) void {
        for (self.entries) |entry| freeEntry(a, entry);
        a.free(self.entries);
        a.free(self.namespace);
        self.* = undefined;
    }
};

const CollapseHash = struct {
    pub fn hash(_: CollapseHash, value: Scalar) u64 {
        return hll.hashScalar(value);
    }
    pub fn eql(_: CollapseHash, left: Scalar, right: Scalar) bool {
        return values.compare(left, right) == .eq;
    }
};

const CollapseGroup = struct {
    entries: std.ArrayList(Entry) = .empty,
};

/// One bounded heap across disjoint prepared inputs. Reader/frame borrows end
/// at append; only copied order metadata and retained row bytes remain owned.
pub const RankedCollector = struct {
    scratch: A,
    request: model.CollectRequest,
    metadata: std.heap.ArenaAllocator,
    heap: std.ArrayList(Entry) = .empty,
    collapse_groups: std.HashMapUnmanaged(Scalar, CollapseGroup, CollapseHash, 80) = .empty,
    collapse_nulls: std.ArrayList(Entry) = .empty,
    collapse_cutoff: ?Entry = null,
    phase: enum { open, running, failed, finished } = .open,
    sources: usize = 0,
    count: u64 = 0,
    namespace: ?[]const u8 = null,
    score_context: [32]u8 = undefined,
    order: []owner.Order = &.{},
    order_types: []model.Type = &.{},
    projection_types: ?[]model.Type = null,
    aggregate_types: []model.Type = &.{},
    collapse_type: ?model.Type = null,
    pub fn init(scratch: A, request: model.CollectRequest) RankedCollector {
        return .{ .scratch = scratch, .request = request, .metadata = .init(scratch) };
    }
    pub fn setDocVisitor(self: *RankedCollector, visitor: ?model.DocVisitor) void {
        self.request.doc_visitor = visitor;
    }
    pub fn deinit(self: *RankedCollector) void {
        for (self.heap.items) |entry| freeEntry(self.scratch, entry);
        self.heap.deinit(self.scratch);
        var git = self.collapse_groups.iterator();
        while (git.next()) |kv| {
            freeScalar(self.scratch, kv.key_ptr.*);
            for (kv.value_ptr.entries.items) |entry| freeEntry(self.scratch, entry);
            kv.value_ptr.entries.deinit(self.scratch);
        }
        self.collapse_groups.deinit(self.scratch);
        for (self.collapse_nulls.items) |entry| freeEntry(self.scratch, entry);
        self.collapse_nulls.deinit(self.scratch);
        if (self.collapse_cutoff) |c| freeEntry(self.scratch, c);
        self.metadata.deinit();
        self.* = undefined;
    }
    fn bind(self: *RankedCollector, frame: *const owner.ExecutionFrame) !void {
        const d = frame.borrow();
        if (self.namespace == null) {
            const a = self.metadata.allocator();
            self.namespace = try a.dupe(u8, d.tie.namespace());
            self.score_context = d.score_context;
            self.order = try a.alloc(owner.Order, d.order.len);
            self.order_types = try a.alloc(model.Type, d.order.len);
            for (d.order, self.order, self.order_types) |raw, *out, *kind| {
                out.* = .{ .binding = null, .desc = raw.desc, .missing_first = raw.missing_first };
                kind.* = if (raw.binding) |binding| try binding.type.clone(a) else .{ .kind = .real };
            }
        } else {
            if (!std.mem.eql(u8, self.namespace.?, d.tie.namespace()) or !std.meta.eql(self.score_context, d.score_context) or self.order.len != d.order.len) return error.IncompatibleFrameReduction;
            for (d.order, self.order, self.order_types) |raw, kept, kind| {
                const current: model.Type = if (raw.binding) |binding| binding.type else .{ .kind = .real };
                if (raw.desc != kept.desc or raw.missing_first != kept.missing_first or !kind.eql(current)) return error.IncompatibleFrameReduction;
            }
        }
    }
    fn bindTypes(self: *RankedCollector, projections: []const values.Bound, aggregates: []const values.Bound, collapse_bound: ?values.Bound) !void {
        if (self.projection_types == null) {
            const a = self.metadata.allocator();
            self.projection_types = try a.alloc(model.Type, projections.len);
            self.aggregate_types = try a.alloc(model.Type, aggregates.len);
            for (projections, self.projection_types.?) |bound, *kind| kind.* = try bound.type.clone(a);
            for (aggregates, self.aggregate_types) |bound, *kind| kind.* = try bound.type.clone(a);
            self.collapse_type = if (collapse_bound) |b| try b.type.clone(a) else null;
        } else {
            if (projections.len != self.projection_types.?.len or aggregates.len != self.aggregate_types.len) return error.IncompatibleFrameReduction;
            for (projections, self.projection_types.?) |bound, kind| if (!kind.eql(bound.type)) return error.IncompatibleFrameReduction;
            for (aggregates, self.aggregate_types) |bound, kind| if (!kind.eql(bound.type)) return error.IncompatibleFrameReduction;
            if ((collapse_bound == null) != (self.collapse_type == null)) return error.IncompatibleFrameReduction;
            if (collapse_bound) |b| if (!self.collapse_type.?.eql(b.type)) return error.IncompatibleFrameReduction;
        }
    }
    fn pruneCollapsed(self: *RankedCollector, keep_target: usize, update_cutoff: bool) !void {
        const total_groups = self.collapse_groups.count() + self.collapse_nulls.items.len;
        if (total_groups <= keep_target) return;
        const GroupRef = struct {
            head: Entry,
            kind: union(enum) { keyed: Scalar, null_entry: usize },
        };
        const refs = try self.scratch.alloc(GroupRef, total_groups);
        defer self.scratch.free(refs);
        var idx: usize = 0;
        var git = self.collapse_groups.iterator();
        while (git.next()) |kv| : (idx += 1) {
            refs[idx] = .{ .head = kv.value_ptr.entries.items[0], .kind = .{ .keyed = kv.key_ptr.* } };
        }
        for (self.collapse_nulls.items, 0..) |entry, nidx| {
            refs[idx] = .{ .head = entry, .kind = .{ .null_entry = nidx } };
            idx += 1;
        }
        try sort.sortBy(GroupRef, refs, self.order, struct {
            fn less(order: []const owner.Order, left: GroupRef, right: GroupRef) !bool {
                try execution.charge(1);
                return compare(order, left.head, right.head) == .lt;
            }
        }.less);

        // Rebuild collapse_nulls keeping only winners; remove losers from collapse_groups.
        const keep_null = try self.scratch.alloc(bool, self.collapse_nulls.items.len);
        defer self.scratch.free(keep_null);
        @memset(keep_null, false);
        for (refs[0..keep_target]) |ref| {
            if (ref.kind == .null_entry) keep_null[ref.kind.null_entry] = true;
        }
        if (update_cutoff and keep_target > 0) {
            const new_cutoff = try cloneEntry(self.scratch, refs[keep_target - 1].head);
            if (self.collapse_cutoff) |old| freeEntry(self.scratch, old);
            self.collapse_cutoff = new_cutoff;
        }
        for (refs[keep_target..]) |ref| {
            switch (ref.kind) {
                .keyed => |k| {
                    if (self.collapse_groups.fetchRemove(k)) |removed| {
                        freeScalar(self.scratch, removed.key);
                        var g = removed.value;
                        for (g.entries.items) |e| freeEntry(self.scratch, e);
                        g.entries.deinit(self.scratch);
                    }
                },
                .null_entry => {},
            }
        }
        var write_idx: usize = 0;
        for (self.collapse_nulls.items, keep_null) |entry, keep| {
            if (keep) {
                self.collapse_nulls.items[write_idx] = entry;
                write_idx += 1;
            } else {
                freeEntry(self.scratch, entry);
            }
        }
        self.collapse_nulls.items.len = write_idx;
    }
    pub fn append(self: *RankedCollector, reader: *const reader_mod.IndexReader, frame: *const owner.ExecutionFrame, after: ?*const owner.PreparedAfterKey, scratch: A, scope: *execution.Scope, receiver: anytype) !u64 {
        if (self.phase != .open) return error.InvalidCollectionState;
        self.phase = .running;
        errdefer self.phase = .failed;
        const d = frame.borrow();
        if (!std.mem.eql(u8, &reader.snapshot_hash, &d.snapshot)) return error.StaleFrame;
        if (after) |boundary| if (!std.mem.eql(u8, &boundary.borrow().identity, &d.identity)) return error.InvalidAfterKey;
        scope.enter();
        defer scope.leave();
        try execution.charge(0);
        try self.bind(frame);
        const matched = try evaluate(reader, frame, self.request, after, scratch, self, receiver);
        self.count = try std.math.add(u64, self.count, matched);
        self.sources = try std.math.add(usize, self.sources, 1);
        self.phase = .open;
        return matched;
    }
    /// Output allocator owns all returned bytes. No input/frame is consulted.
    pub fn finishInto(self: *RankedCollector, a: A, scope: *execution.Scope) !RankedRows {
        if (self.phase != .open) return error.InvalidCollectionState;
        self.phase = .running;
        errdefer self.phase = .failed;
        scope.enter();
        defer scope.leave();
        try execution.charge(0);
        if (self.request.collapse != null) {
            const total_groups = self.collapse_groups.count() + self.collapse_nulls.items.len;
            const GroupSlice = struct {
                entries: []const Entry,
            };
            const groups = try self.scratch.alloc(GroupSlice, total_groups);
            defer self.scratch.free(groups);
            var idx: usize = 0;
            var git = self.collapse_groups.iterator();
            while (git.next()) |kv| : (idx += 1) {
                groups[idx] = .{ .entries = kv.value_ptr.entries.items };
            }
            for (self.collapse_nulls.items) |*entry| {
                groups[idx] = .{ .entries = entry[0..1] };
                idx += 1;
            }
            try sort.sortBy(GroupSlice, groups, self.order, struct {
                fn less(order: []const owner.Order, left: GroupSlice, right: GroupSlice) !bool {
                    try execution.charge(1);
                    return compare(order, left.entries[0], right.entries[0]) == .lt;
                }
            }.less);
            const keep_groups = @min(groups.len, self.request.limit);
            var out_len: usize = 0;
            for (groups[0..keep_groups]) |g| out_len += g.entries.len;
            const entries = try a.alloc(Entry, out_len);
            errdefer a.free(entries);
            var copied: usize = 0;
            errdefer for (entries[0..copied]) |entry| freeEntry(a, entry);
            for (groups[0..keep_groups]) |g| {
                for (g.entries) |entry| {
                    entries[copied] = try cloneEntry(a, entry);
                    copied += 1;
                }
            }
            const namespace = try a.dupe(u8, self.namespace orelse "");
            self.phase = .finished;
            return .{ .entries = entries, .namespace = namespace, .total_hits = if (self.request.exact_count) self.count else null };
        }
        try sort.sortBy(Entry, self.heap.items, self.order, struct {
            fn less(order: []const owner.Order, left: Entry, right: Entry) !bool {
                try execution.charge(1);
                return compare(order, left, right) == .lt;
            }
        }.less);
        const entries = try a.alloc(Entry, self.heap.items.len);
        errdefer a.free(entries);
        var copied: usize = 0;
        errdefer for (entries[0..copied]) |entry| freeEntry(a, entry);
        for (self.heap.items, entries) |entry, *out| {
            out.* = try cloneEntry(a, entry);
            copied += 1;
        }
        const namespace = try a.dupe(u8, self.namespace orelse "");
        self.phase = .finished;
        return .{ .entries = entries, .namespace = namespace, .total_hits = if (self.request.exact_count) self.count else null };
    }
};

pub fn collect(reader: *const reader_mod.IndexReader, frame: *const owner.ExecutionFrame, request: model.CollectRequest, after: ?*const owner.PreparedAfterKey, a: A, scratch: A, scope: *execution.Scope) !Result {
    const Receiver = struct {
        allocator: A,
        storage: ?*std.heap.ArenaAllocator = null,
        aggregates: []const aggregate.Result = &.{},
        matched: []const model.Address = &.{},
        fn accept(self: *@This(), partial: Partial) !void {
            const storage = try self.allocator.create(std.heap.ArenaAllocator);
            storage.* = .init(self.allocator);
            self.storage = storage;
            self.aggregates = try partial.aggregates(storage);
            try execution.charge(partial.matched_addresses.len);
            self.matched = try storage.allocator().dupe(model.Address, partial.matched_addresses);
        }
        fn destroy(self: *@This()) void {
            if (self.storage) |storage| {
                storage.deinit();
                self.allocator.destroy(storage);
            }
        }
    };
    var receiver = Receiver{ .allocator = a };
    errdefer receiver.destroy();
    var ranking = RankedCollector.init(scratch, request);
    defer ranking.deinit();
    _ = try ranking.append(reader, frame, after, scratch, scope, &receiver);
    const storage = receiver.storage.?;
    const found = try ranking.finishInto(storage.allocator(), scope);
    return .{ .allocator = a, .storage = storage, .entries = found.entries, .namespace = found.namespace, .total_hits = found.total_hits, .aggregates = receiver.aggregates, .matched_addresses = receiver.matched };
}

fn evaluate(reader: *const reader_mod.IndexReader, frame: *const owner.ExecutionFrame, request: model.CollectRequest, after: ?*const owner.PreparedAfterKey, scratch: A, ranking: *RankedCollector, receiver: anytype) !u64 {
    const d = frame.borrow();
    var preparation = std.heap.ArenaAllocator.init(scratch);
    defer preparation.deinit();
    const prep = preparation.allocator();
    const bindings = try prep.alloc(values.Bound, request.aggregates.len);
    const states = try prep.alloc(aggregate.State, request.aggregates.len);
    var state_count: usize = 0;
    defer for (states[0..state_count]) |*state| state.deinit();
    for (request.aggregates, bindings, states) |raw, *binding, *state| {
        if (raw.population == .all_values and raw.binding.selector != null) return error.UnexpectedSelector;
        binding.* = if (raw.population == .all_values) try @import("bindings.zig").bindRow(prep, reader, d.columns, d.types, raw.binding) else try @import("bindings.zig").bind(prep, reader, d.columns, d.types, raw.binding);
        if (!std.math.isFinite(raw.offset)) return error.InvalidQuery;
        switch (raw.kind) {
            .sum, .avg => if (!binding.type.numeric()) return error.NotNumericField,
            .histogram => {
                if (!binding.type.numeric()) return error.NotNumericField;
                const iv = raw.interval orelse return error.InvalidQuery;
                if (!std.math.isFinite(iv) or iv <= 0) return error.InvalidQuery;
            },
            .date_histogram => {
                switch (binding.type.kind) {
                    .date, .i64, .u64, .integer => {},
                    else => return error.NotNumericField,
                }
                const iv = raw.interval orelse return error.InvalidQuery;
                if (!std.math.isFinite(iv) or iv < 1 or @trunc(iv) != iv or iv > 1e18 or @trunc(raw.offset) != raw.offset or @abs(raw.offset) > 1e18) return error.InvalidQuery;
            },
            .cardinality => {
                _ = try hll.registerCount(raw.precision);
            },
            else => {},
        }
        state.* = .{
            .allocator = scratch,
            .kind = raw.kind,
            .type = binding.type,
            .interval = raw.interval,
            .offset = raw.offset,
            .precision = raw.precision,
        };
        state_count += 1;
    }
    const projections = try prep.alloc(values.Bound, request.projection.len);
    for (request.projection, projections) |raw, *binding| binding.* = try @import("bindings.zig").bind(prep, reader, d.columns, d.types, raw);
    const collapse_bound: ?values.Bound = if (request.collapse) |c| blk: {
        if (c.inner_hits == 0 or c.inner_hits > model.max_collapse_inner_hits) return error.InvalidQuery;
        if (after != null) return error.InvalidAfterKey;
        break :blk try @import("bindings.zig").bind(prep, reader, d.columns, d.types, c.binding);
    } else null;
    if (request.min_score) |ms| if (!std.math.isFinite(ms)) return error.InvalidQuery;
    try ranking.bindTypes(projections, bindings, collapse_bound);
    const sink_needs_score = blk_ns: {
        if (request.limit != 0) break :blk_ns true;
        if (d.score != null or request.min_score != null or request.doc_visitor != null or d.expressions.len != 0) break :blk_ns true;
        for (d.order) |ord| if (ord.binding == null) break :blk_ns true;
        break :blk_ns false;
    };
    const pure_top_k_base =
        request.aggregates.len == 0 and
        collapse_bound == null and
        !request.matched_addresses and
        request.doc_visitor == null and
        after == null and
        d.score == null and
        d.expressions.len == 0 and
        d.predicates.len == 0;
    const fast_score_desc =
        pure_top_k_base and
        request.limit != 0 and
        d.order.len != 0 and
        d.order[0].binding == null and
        d.order[0].desc;
    const primary_num_fid: ?u16 = blk_pn: {
        if (!pure_top_k_base or request.limit == 0 or request.min_score != null or d.order.len == 0) break :blk_pn null;
        const b = d.order[0].binding orelse break :blk_pn null;
        if (b.source != .native) break :blk_pn null;
        const plan = b.source.native;
        if (plan.isProjected()) break :blk_pn null;
        const fid = plan.field();
        const ft = reader.schema.field(fid).type;
        if (ft != .u64 and ft != .i64 and ft != .date and ft != .f64 and ft != .f32) break :blk_pn null;
        break :blk_pn fid;
    };
    const fast_hist_fid: ?u16 = blk_fh: {
        if (request.limit != 0 or request.aggregates.len != 1 or collapse_bound != null or
            request.matched_addresses or request.doc_visitor != null or after != null or
            d.score != null or d.expressions.len != 0 or d.predicates.len != 0 or request.min_score != null)
            break :blk_fh null;
        const agg = request.aggregates[0];
        if (agg.kind != .histogram or agg.offset != 0.0) break :blk_fh null;
        const iv = agg.interval orelse break :blk_fh null;
        if (iv < 1.0 or iv > 4503599627370496.0 or @trunc(iv) != iv) break :blk_fh null;
        const b = bindings[0];
        if (b.source != .native) break :blk_fh null;
        const plan = b.source.native;
        if (plan.isProjected()) break :blk_fh null;
        const fid = plan.field();
        if (reader.schema.field(fid).type != .i64) break :blk_fh null;
        break :blk_fh fid;
    };
    const competitive_score_only =
        !request.exact_count and
        pure_top_k_base and
        d.order.len != 0 and
        d.order[0].binding == null and
        d.order[0].desc;
    var sink = Sink{
        .reader = reader,
        .frame = frame,
        .request = request,
        .after = after,
        .scratch = scratch,
        .heap_allocator = ranking.scratch,
        .row = .init(scratch),
        .ranking = ranking,
        .heap = &ranking.heap,
        .source = ranking.sources,
        .aggregates = bindings,
        .states = states,
        .projections = projections,
        .collapse_bound = collapse_bound,
        .competitive_score_only = competitive_score_only,
        .needs_score = sink_needs_score,
        .fast_score_desc = fast_score_desc,
        .primary_num_fid = primary_num_fid,
        .fast_hist_fid = fast_hist_fid,
        .fast_hist_width = if (fast_hist_fid != null) @intFromFloat(request.aggregates[0].interval.?) else 1,
    };
    defer sink.deinit();
    switch (d.source) {
        .vector => |vector| {
            const vector_contract = @import("../../vector/search.zig");
            const vector_column = @import("../../vector/column.zig");
            const vector_sparse = @import("../../vector/sparse.zig");
            var control = vector_contract.Execution{ .options = .{} };
            const fid = vector.fieldId();
            const pre_predicates = d.predicates.len != 0 and !d.predicates_use_score;
            const dense_q = vector.denseNearest();
            const sparse_q = vector.sparseNearest();
            const pure_score_desc = blk: {
                if (d.order.len == 0) break :blk false;
                for (d.order) |ord| if (ord.binding != null or !ord.desc) break :blk false;
                break :blk true;
            };
            // Sparse `.nearest` without filter/predicates/aggs/custom-order uses
            // Core's inverted `sparse.Accumulator` instead of O(N) forward row scans (`ZS-432`).
            const use_sparse_acc = sparse_q != null and d.filter == null and d.predicates.len == 0 and d.membership == null and d.score == null and d.expressions.len == 0 and sink.aggregates.len == 0 and sink.projections.len == 0 and sink.collapse_bound == null and sink.after == null and !request.matched_addresses and request.doc_visitor == null and pure_score_desc;
            if (use_sparse_acc) {
                const sp_q = sparse_q.?;
                for (reader.segments, 0..) |*segment, ordinal| {
                    const supp = segment.vector_extra orelse continue;
                    const ef = supp.field(fid) orelse continue;
                    const live_count: u64 = blk: {
                        if (!segment.hasDeletions()) {
                            const pres = segment.vectorPresence(fid);
                            const full_bytes = @as(usize, segment.meta.num_docs) >> 3;
                            const rem_bits: u3 = @intCast(segment.meta.num_docs & 7);
                            if (pres.len >= full_bytes + @intFromBool(rem_bits != 0)) {
                                var c: u64 = 0;
                                for (pres[0..full_bytes]) |b| c += @popCount(b);
                                if (rem_bits != 0) c += @popCount(pres[full_bytes] & ((@as(u8, 1) << rem_bits) - 1));
                                break :blk c;
                            }
                        }
                        var c: u64 = 0;
                        var doc: u32 = 0;
                        while (doc < segment.meta.num_docs) : (doc += 1) {
                            if (!segment.isDeleted(doc) and ef.present(doc)) c += 1;
                        }
                        break :blk c;
                    };
                    if (live_count == 0) continue;
                    const before_count = sink.count;
                    var acc = try vector_sparse.Accumulator.init(scratch, ef, sp_q, &control);
                    defer acc.deinit();
                    var overlaps: u64 = 0;
                    while (try acc.next(.scores_and_marks, &control)) |window| {
                        if (window.start >= segment.meta.num_docs) break;
                        const span: usize = @intCast(@min(window.end, @as(u64, segment.meta.num_docs)) - window.start);
                        for (0..span) |rel| {
                            if (window.score_marks[rel] == 0) continue;
                            const doc = window.start + @as(u32, @intCast(rel));
                            if (segment.isDeleted(doc)) continue;
                            overlaps += 1;
                            const score_val: f32 = @floatCast(window.scores[rel]);
                            try sink.visitScored(ordinal, doc, if (score_val == 0) 0 else score_val);
                        }
                    }
                    // Complete zero-score non-overlapping live docs preserving exact canonical tie-order before K.
                    const allow_zero = if (request.min_score) |ms| 0 >= ms else true;
                    const need_zero = allow_zero and request.limit != 0 and overlaps < live_count and
                        (sink.heap.items.len < request.limit or sink.heap.items[0].hit.score <= 0);
                    if (need_zero) {
                        try acc.reset(ef, sp_q, &control);
                        var window = try acc.next(.overlaps_only, &control);
                        var doc: u32 = 0;
                        while (doc < segment.meta.num_docs) : (doc += 1) {
                            while (window != null and @as(u64, doc) >= window.?.end) {
                                window = try acc.next(.overlaps_only, &control);
                            }
                            if (segment.isDeleted(doc) or !ef.present(doc)) continue;
                            if (window) |w| {
                                if (doc >= w.start and @as(u64, doc) < w.end) {
                                    const rel = doc - w.start;
                                    const byte = w.score_marks[rel >> 3];
                                    if ((byte & (@as(u8, 1) << @intCast(rel & 7))) != 0) continue;
                                }
                            }
                            try sink.visitScored(ordinal, doc, 0);
                        }
                    }
                    sink.count = try std.math.add(u64, before_count, live_count);
                }
            } else if (d.filter) |filter| {
                const checked = try reader_mod.checkedPrepared(reader, filter);
                const VectorFilterVisitor = struct {
                    reader: *const reader_mod.IndexReader,
                    vector: *const model.PreparedVectorQuery,
                    fid: u16,
                    dense_q: ?vector_column.PreparedQuery,
                    pre_predicates: bool,
                    membership: ?*const model.PreparedMembership,
                    control: *vector_contract.Execution,
                    sink: *Sink,
                    cached_seg: usize = std.math.maxInt(usize),
                    cached_vr: ?vector_column.Reader = null,
                    cached_vf: ?vector_column.Reader.Field = null,
                    cached_scorer: ?vector_column.PreparedScorer = null,
                    pub fn visit(self: *@This(), ordinal: usize, doc: u32) !void {
                        try execution.charge(1);
                        const seg = &self.reader.segments[ordinal];
                        if (seg.isDeleted(doc)) return;
                        if (self.membership) |membership| if (!membership.segment(ordinal).contains(doc)) return;
                        if (self.dense_q) |dq| {
                            if (self.cached_seg != ordinal) {
                                self.cached_seg = ordinal;
                                self.cached_vr = null;
                                self.cached_vf = null;
                                self.cached_scorer = null;
                                if (seg.vector_reader) |vr| {
                                    if (vr.field(self.fid)) |vf| {
                                        const orig = try seg.vectorOriginals(self.fid);
                                        self.cached_vr = vr;
                                        self.cached_vf = vf;
                                        self.cached_scorer = try orig.prepare(self.fid, dq.values);
                                    }
                                }
                            }
                            const vr = self.cached_vr orelse return;
                            const vf = self.cached_vf.?;
                            if (!vr.present(vf, doc)) return;
                            if (self.pre_predicates) {
                                if (!try self.sink.preEvalPredicates(ordinal, doc)) return;
                                try self.control.evaluate();
                                try self.sink.visitScoredPostPredicates(ordinal, doc, try self.cached_scorer.?.score(doc));
                            } else {
                                try self.control.evaluate();
                                try self.sink.visitScored(ordinal, doc, try self.cached_scorer.?.score(doc));
                            }
                            return;
                        }
                        const row = try seg.vectorRow(self.fid, doc);
                        if (!row.present()) return;
                        if (self.pre_predicates) {
                            if (!try self.sink.preEvalPredicates(ordinal, doc)) return;
                            try self.sink.visitScoredPostPredicates(ordinal, doc, try self.vector.score(row, self.control));
                        } else {
                            try self.sink.visitScored(ordinal, doc, try self.vector.score(row, self.control));
                        }
                    }
                };
                var visitor = VectorFilterVisitor{
                    .reader = reader,
                    .vector = vector,
                    .fid = fid,
                    .dense_q = dense_q,
                    .pre_predicates = pre_predicates,
                    .membership = d.membership,
                    .control = &control,
                    .sink = &sink,
                };
                try checked.visitMatchingDocs(scratch, &visitor);
            } else {
                for (reader.segments, 0..) |*segment, ordinal| {
                    if (dense_q) |dq| {
                        const vr = segment.vector_reader orelse continue;
                        const vf = vr.field(fid) orelse continue;
                        const orig = try segment.vectorOriginals(fid);
                        const scorer = try orig.prepare(fid, dq.values);
                        var doc: u32 = 0;
                        while (doc < segment.meta.num_docs) : (doc += 1) {
                            try execution.charge(1);
                            if (segment.isDeleted(doc)) continue;
                            if (d.membership) |membership| if (!membership.segment(ordinal).contains(doc)) continue;
                            if (!vr.present(vf, doc)) continue;
                            if (pre_predicates) {
                                if (!try sink.preEvalPredicates(ordinal, doc)) continue;
                                try control.evaluate();
                                try sink.visitScoredPostPredicates(ordinal, doc, try scorer.score(doc));
                            } else {
                                try control.evaluate();
                                try sink.visitScored(ordinal, doc, try scorer.score(doc));
                            }
                        }
                        continue;
                    }
                    var doc: u32 = 0;
                    while (doc < segment.meta.num_docs) : (doc += 1) {
                        try execution.charge(1);
                        if (segment.isDeleted(doc)) continue;
                        if (d.membership) |membership| if (!membership.segment(ordinal).contains(doc)) continue;
                        const row = try segment.vectorRow(fid, doc);
                        if (!row.present()) continue;
                        if (pre_predicates) {
                            if (!try sink.preEvalPredicates(ordinal, doc)) continue;
                            try sink.visitScoredPostPredicates(ordinal, doc, try vector.score(row, &control));
                        } else {
                            try sink.visitScored(ordinal, doc, try vector.score(row, &control));
                        }
                    }
                }
            }
        },
        .query => |query| {
            const checked = try reader_mod.checkedPrepared(reader, query);
            if (competitive_score_only) {
                if (request.limit != 0 and !try sink.collectAllByKey(checked)) {
                    try checked.visitCompetitiveBlocks(scratch, &sink);
                }
            } else {
                if (!try sink.collectAllByKey(checked)) try checked.visitMatchingBlocks(scratch, &sink);
            }
        },
        .rows => |rows| for (rows.addresses(), 0..) |address, i| try sink.visitScored(address.segment, address.doc, if (rows.scores()) |scores| scores[i] else 0),
    }
    try sink.flushFastHist();
    try receiver.accept(Partial{ .source = ranking.sources, .count = sink.count, .matched_addresses = sink.matched.items, .states = states });
    return sink.count;
}
const ExprState = enum(u8) { uncomputed, computed };
const Sink = struct {
    reader: *const reader_mod.IndexReader,
    frame: *const owner.ExecutionFrame,
    request: model.CollectRequest,
    after: ?*const owner.PreparedAfterKey,
    scratch: A,
    heap_allocator: A,
    row: std.heap.ArenaAllocator,
    ranking: *RankedCollector,
    heap: *std.ArrayList(Entry),
    source: usize,
    matched: std.ArrayList(model.Address) = .empty,
    aggregates: []const values.Bound,
    states: []aggregate.State,
    projections: []const values.Bound,
    collapse_bound: ?values.Bound = null,
    competitive_score_only: bool = false,
    needs_score: bool = true,
    fast_score_desc: bool = false,
    primary_num_fid: ?u16 = null,
    primary_num_seg: usize = std.math.maxInt(usize),
    primary_num_cursor: ?@import("../../values/view.zig").NumericCursor = null,
    fast_hist_fid: ?u16 = null,
    fast_hist_width: i64 = 1,
    fast_hist_counts: std.AutoHashMapUnmanaged(i64, u64) = .empty,
    expr_values: []?Scalar = &.{},
    expr_state: []ExprState = &.{},
    count: u64 = 0,
    tie_segment: usize = std.math.maxInt(usize),
    tie_keys: ?@import("tie.zig").PreparedTieOrder.SegmentKeys = null,
    fn deinit(self: *Sink) void {
        self.fast_hist_counts.deinit(self.scratch);
        self.matched.deinit(self.scratch);
        self.row.deinit();
    }
    fn flushFastHist(self: *Sink) !void {
        if (self.fast_hist_counts.count() == 0) return;
        const state = &self.states[0];
        const iv = state.interval.?;
        var it = self.fast_hist_counts.iterator();
        while (it.next()) |kv| {
            const q = kv.key_ptr.*;
            const c = kv.value_ptr.*;
            const key_f64: f64 = @floatCast(@as(f128, q) * @as(f128, iv));
            if (!std.math.isFinite(key_f64)) return error.NumericOverflow;
            const key = Scalar{ .real = if (key_f64 == 0) 0 else key_f64 };
            const entry = try state.terms.getOrPut(state.allocator, key);
            if (!entry.found_existing) {
                if (state.terms.count() > aggregate.max_buckets) {
                    _ = state.terms.remove(key);
                    return error.QueryTooComplex;
                }
                entry.key_ptr.* = key;
                entry.value_ptr.* = 0;
            }
            entry.value_ptr.* = try std.math.add(u64, entry.value_ptr.*, c);
        }
        self.fast_hist_counts.clearRetainingCapacity();
    }
    pub fn scoreThreshold(self: *const Sink) f32 {
        if (!self.competitive_score_only or self.request.limit == 0) {
            return -std.math.inf(f32);
        }
        const floor = self.request.min_score orelse -std.math.inf(f32);
        if (self.heap.items.len < self.request.limit) {
            return floor;
        }
        return @max(self.heap.items[0].hit.score, floor);
    }
    pub fn needsScore(self: *const Sink) bool {
        return self.needs_score;
    }
    pub fn selectiveScore(self: *const Sink) bool {
        return self.primary_num_fid != null;
    }
    fn encodePrimaryScalar(kind: model.Type, s: Scalar) ?u64 {
        return switch (kind.kind) {
            .u64 => switch (s) {
                .unsigned => |v| v,
                else => null,
            },
            .i64, .date => switch (s) {
                .signed => |v| blk: {
                    const narrow = std.math.cast(i64, v) orelse break :blk null;
                    break :blk @as(u64, @bitCast(narrow)) ^ (@as(u64, 1) << 63);
                },
                else => null,
            },
            .f64, .f32 => switch (s) {
                .real => |v| @import("../../values/float.zig").encode(@floatCast(v)),
                else => null,
            },
            else => null,
        };
    }
    fn collectAllByKey(self: *Sink, query: reader_mod.CheckedPrepared) !bool {
        const score = query.allLiveScore() orelse return false;
        const d = self.frame.borrow();
        if (d.membership != null or d.score != null or d.expressions.len != 0 or d.predicates.len != 0 or
            self.after != null or self.request.matched_addresses or self.request.doc_visitor != null or self.aggregates.len != 0 or self.projections.len != 0 or self.collapse_bound != null) return false;
        for (d.order) |term| if (term.binding != null) return false;
        var keys = d.tie.nativeKeyCursor() orelse return false;
        try execution.charge(self.reader.segments.len);
        const total = self.reader.numDocs();
        if (self.request.min_score) |ms| if (score < ms) {
            self.count = total;
            return true;
        };
        if (self.competitive_score_only and self.request.limit != 0 and self.heap.items.len == self.request.limit and score < self.heap.items[0].hit.score) {
            self.count = total;
            return true;
        }
        // Each input contributes at most K live rows to the shared heap.
        // visitScored applies this snapshot's liveness before advancing count.
        while (self.count < @min(total, self.request.limit)) {
            const address = keys.next() orelse return error.CorruptFile;
            try self.visitScored(address.segment, address.doc, score);
        }
        self.count = total;
        return true;
    }
    pub fn visitScoredBlock(self: *Sink, segment: usize, block: @import("../execute/stream.zig").Block) !void {
        var live = block.live;
        if (live == 0) return;
        const d = self.frame.borrow();
        const seg = &self.reader.segments[segment];
        // Fast 128-doc block-level flat i64 histogram (`ZS-449`): avoids per-doc row arena
        // resets, `f128` division, and `Scalar` Wyhash for single-field complete-scalar histograms.
        if (self.fast_hist_fid) |fid| {
            if (self.primary_num_seg != segment) {
                self.primary_num_seg = segment;
                self.primary_num_cursor = try seg.numericCursor(fid);
            }
            if (self.primary_num_cursor) |*cur| if (try cur.completeScalar()) |scalar| {
                const has_del = seg.hasDeletions();
                const mem_seg = if (d.membership) |m| m.segment(segment) else null;
                const width = self.fast_hist_width;
                const state = &self.states[0];
                try execution.charge(@popCount(live) * 2);
                var matched_blk: u64 = 0;
                while (live != 0) {
                    const index: usize = @intCast(@ctz(live));
                    live &= live - 1;
                    const doc = block.docs[index];
                    if (has_del and seg.isDeleted(doc)) continue;
                    if (mem_seg) |ms| if (!ms.contains(doc)) continue;
                    const enc = try scalar.value(doc);
                    const signed: i64 = @bitCast(enc ^ (@as(u64, 1) << 63));
                    const q = @divFloor(signed, width);
                    const gop = try self.fast_hist_counts.getOrPut(self.scratch, q);
                    if (!gop.found_existing) {
                        if (self.fast_hist_counts.count() > aggregate.max_buckets) {
                            _ = self.fast_hist_counts.remove(q);
                            return error.QueryTooComplex;
                        }
                        gop.value_ptr.* = 1;
                    } else {
                        gop.value_ptr.* += 1;
                    }
                    matched_blk += 1;
                }
                self.count = try std.math.add(u64, self.count, matched_blk);
                state.documents = try std.math.add(u64, state.documents, matched_blk);
                state.count = try std.math.add(u64, state.count, matched_blk);
                return;
            };
        }
        // Fast block-level primary numeric Top-K rejection (`ZS-441`): skips BM25 scoring,
        // per-doc arena reset, secondary sort evaluation, and `tie_keys.key(doc)` for 99.9% of docs!
        if (self.primary_num_fid) |fid| {
            if (self.primary_num_seg != segment) {
                self.primary_num_seg = segment;
                self.primary_num_cursor = try seg.numericCursor(fid);
            }
            if (self.primary_num_cursor) |*cur| if (try cur.completeScalar()) |scalar| {
                const desc = d.order[0].desc;
                const btype = d.order[0].binding.?.type;
                const has_del = seg.hasDeletions();
                const mem_seg = if (d.membership) |m| m.segment(segment) else null;
                var top_enc: ?u64 = if (self.heap.items.len == self.request.limit) blk_te: {
                    const sv = self.heap.items[0].values[0] orelse break :blk_te null;
                    break :blk_te encodePrimaryScalar(btype, sv);
                } else null;
                try execution.charge(@popCount(live));
                while (live != 0) {
                    const index: usize = @intCast(@ctz(live));
                    live &= live - 1;
                    const doc = block.docs[index];
                    if (has_del and seg.isDeleted(doc)) continue;
                    if (mem_seg) |ms| if (!ms.contains(doc)) continue;
                    if (top_enc) |te| {
                        const enc = try scalar.value(doc);
                        if (if (desc) enc < te else enc > te) {
                            self.count = try std.math.add(u64, self.count, 1);
                            continue;
                        }
                    }
                    const s: f32 = try block.score(index);
                    try self.visitScored(segment, doc, s);
                    if (self.heap.items.len == self.request.limit) {
                        top_enc = if (self.heap.items[0].values[0]) |sv| encodePrimaryScalar(btype, sv) else null;
                    }
                }
                return;
            };
        }
        var storage: [@import("../execute/stream.zig").capacity]f32 = undefined;
        const scores = if (self.needs_score) (block.values orelse if (block.score_batch_fn) |batch| prepared: {
            try batch(block.score_context, live, storage[0..block.docs.len]);
            break :prepared storage[0..block.docs.len];
        } else null) else null;
        if (self.fast_score_desc and self.heap.items.len == self.request.limit) {
            const has_del = seg.hasDeletions();
            const mem_seg = if (d.membership) |m| m.segment(segment) else null;
            const fast_tie_prune = self.after == null and
                d.order.len == 1 and
                self.collapse_bound == null and
                d.predicates.len == 0 and
                d.expressions.len == 0 and
                d.score == null and
                self.request.aggregates.len == 0 and
                !self.request.matched_addresses and
                self.request.doc_visitor == null;
            if (fast_tie_prune and self.tie_segment != segment) {
                self.tie_keys = d.tie.segmentKeys(std.math.cast(u32, segment) orelse return error.UnpreparedTie);
                self.tie_segment = segment;
            }
            var cutoff = self.heap.items[0].hit.score;
            var cutoff_key = self.heap.items[0].key;
            var min_active = false;
            if (self.request.min_score) |ms| if (ms > cutoff) {
                cutoff = ms;
                min_active = true;
            };
            try execution.charge(@popCount(live));
            while (live != 0) {
                const index: usize = @intCast(@ctz(live));
                live &= live - 1;
                const doc = block.docs[index];
                const s = if (scores) |batch_scores| batch_scores[index] else try block.score(index);
                if (!std.math.isFinite(s)) return error.InvalidScore;
                if (s < cutoff) {
                    if (!self.competitive_score_only) {
                        if (has_del and seg.isDeleted(doc)) continue;
                        if (mem_seg) |ms| if (!ms.contains(doc)) continue;
                        self.count = try std.math.add(u64, self.count, 1);
                    }
                    continue;
                }
                if (fast_tie_prune and !min_active and s == cutoff) {
                    if (has_del and seg.isDeleted(doc)) continue;
                    if (mem_seg) |ms| if (!ms.contains(doc)) continue;
                    const k = try self.tie_keys.?.key(doc);
                    if (std.mem.order(u8, k, cutoff_key) != .lt) {
                        if (!self.competitive_score_only) {
                            self.count = try std.math.add(u64, self.count, 1);
                        }
                        continue;
                    }
                }
                try self.visitScored(segment, doc, s);
                cutoff = self.heap.items[0].hit.score;
                cutoff_key = self.heap.items[0].key;
                min_active = false;
                if (self.request.min_score) |ms| if (ms > cutoff) {
                    cutoff = ms;
                    min_active = true;
                };
            }
            return;
        }
        while (live != 0) {
            const index: usize = @intCast(@ctz(live));
            const s: f32 = if (!self.needs_score) 0 else if (scores) |batch_scores| batch_scores[index] else try block.score(index);
            try self.visitScored(segment, block.docs[index], s);
            live &= live - 1;
        }
    }
    pub fn visit(self: *Sink, segment: usize, doc: u32) !void {
        try self.visitScored(segment, doc, 0);
    }
    fn preEvalPredicates(self: *Sink, segment: usize, doc: u32) !bool {
        const d = self.frame.borrow();
        const address = model.Address{ .segment = @intCast(segment), .doc = doc };
        _ = self.row.reset(.retain_capacity);
        const a = self.row.allocator();
        self.expr_values = try a.alloc(?Scalar, d.expressions.len);
        self.expr_state = try a.alloc(ExprState, d.expressions.len);
        @memset(self.expr_state, .uncomputed);
        return self.evalPredicatesInRow(d, address, 0);
    }

    fn visitScoredPostPredicates(self: *Sink, segment: usize, doc: u32, score: f32) !void {
        try execution.charge(1);
        if (!std.math.isFinite(score)) return error.InvalidScore;
        if (self.competitive_score_only and self.request.limit != 0) {
            if (self.request.min_score) |ms| if (score < ms) return;
            if (self.heap.items.len == self.request.limit and score < self.heap.items[0].hit.score) return;
        }
        const d = self.frame.borrow();
        const address = model.Address{ .segment = @intCast(segment), .doc = doc };
        return self.finishScored(d, segment, doc, address, score);
    }

    fn evalPredicatesInRow(self: *Sink, d: owner.ExecutionFrame.View, address: model.Address, score: f32) !bool {
        const a = self.row.allocator();
        const pred_cache = try a.alloc(?bool, d.predicates.len);
        @memset(pred_cache, null);
        const stack = try a.alloc(usize, d.predicates.len);
        var top: usize = 1;
        stack[0] = d.predicates.len - 1;
        while (top > 0) {
            const idx = stack[top - 1];
            if (pred_cache[idx] != null) {
                top -= 1;
                continue;
            }
            switch (d.predicates[idx]) {
                .not => |child| {
                    if (pred_cache[child]) |v| {
                        pred_cache[idx] = !v;
                        top -= 1;
                    } else {
                        stack[top] = child;
                        top += 1;
                    }
                },
                .conjunction => |p| {
                    if (pred_cache[p.left]) |lv| {
                        if (!lv) {
                            pred_cache[idx] = false;
                            top -= 1;
                        } else if (pred_cache[p.right]) |rv| {
                            pred_cache[idx] = rv;
                            top -= 1;
                        } else {
                            stack[top] = p.right;
                            top += 1;
                        }
                    } else {
                        stack[top] = p.left;
                        top += 1;
                    }
                },
                .disjunction => |p| {
                    if (pred_cache[p.left]) |lv| {
                        if (lv) {
                            pred_cache[idx] = true;
                            top -= 1;
                        } else if (pred_cache[p.right]) |rv| {
                            pred_cache[idx] = rv;
                            top -= 1;
                        } else {
                            stack[top] = p.right;
                            top += 1;
                        }
                    } else {
                        stack[top] = p.left;
                        top += 1;
                    }
                },
                .exists => |bound| {
                    pred_cache[idx] = (try self.bindingRow(bound, address, score)).values.len != 0;
                    top -= 1;
                },
                .compare => |p| {
                    pred_cache[idx] = if (try self.select(p.left, address, score)) |left| matchCompare(values.compare(left, p.right), p.op) else false;
                    top -= 1;
                },
                .compare_bindings => |p| {
                    pred_cache[idx] = blk_cb: {
                        const lv = try self.select(p.left, address, score) orelse break :blk_cb false;
                        const rv = try self.select(p.right, address, score) orelse break :blk_cb false;
                        const ord: std.math.Order = switch (p.compare_mode) {
                            .float => std.math.order(try lv.number(), try rv.number()),
                            .integer => std.math.order(try integer(lv), try integer(rv)),
                            .exact => values.compare(lv, rv),
                        };
                        break :blk_cb matchCompare(ord, p.op);
                    };
                    top -= 1;
                },
            }
        }
        return pred_cache[d.predicates.len - 1].?;
    }

    pub fn visitScored(self: *Sink, segment: usize, doc: u32, score: f32) !void {
        try execution.charge(1);
        if (!std.math.isFinite(score)) return error.InvalidScore;
        if (self.competitive_score_only and self.request.limit != 0) {
            if (self.request.min_score) |ms| if (score < ms) return;
            if (self.heap.items.len == self.request.limit and score < self.heap.items[0].hit.score) return;
        }
        if (self.reader.segments[segment].isDeleted(doc)) return;
        const d = self.frame.borrow();
        if (d.membership) |membership| if (!membership.segment(segment).contains(doc)) return;
        const address = model.Address{ .segment = @intCast(segment), .doc = doc };
        _ = self.row.reset(.retain_capacity);
        const a = self.row.allocator();
        self.expr_values = try a.alloc(?Scalar, d.expressions.len);
        self.expr_state = try a.alloc(ExprState, d.expressions.len);
        @memset(self.expr_state, .uncomputed);
        if (d.predicates.len != 0) {
            if (!try self.evalPredicatesInRow(d, address, score)) return;
        }
        return self.finishScored(d, segment, doc, address, score);
    }

    fn finishScored(self: *Sink, d: owner.ExecutionFrame.View, segment: usize, doc: u32, address: model.Address, score: f32) !void {
        const a = self.row.allocator();
        for (d.eager_expr, 0..) |eager, idx| {
            if (eager) _ = try self.evalExpr(idx, address, score);
        }
        if (self.request.matched_addresses) try self.matched.append(self.scratch, address);
        self.count = try std.math.add(u64, self.count, 1);
        for (self.request.aggregates, self.aggregates, self.states) |raw, binding, *state| {
            const row = if (raw.population == .all_values) try self.bindingRow(binding, address, score) else values.Row{ .values = if (try self.select(binding, address, score)) |v| try a.dupe(Scalar, &.{v}) else &.{} };
            try state.document(row, a);
        }
        const final_score: f32 = if (d.score) |binding| blk: {
            const value = try self.select(binding, address, score) orelse return error.MissingScore;
            const number: f32 = @floatCast(try value.number());
            if (!std.math.isFinite(number)) return error.InvalidScore;
            break :blk if (number == 0) 0 else number;
        } else score;
        if (self.request.doc_visitor) |dv| try dv.visit(dv.ctx, segment, doc, final_score);
        if (self.request.min_score) |ms| if (final_score < ms) return;
        if (self.request.limit == 0) return;
        if (self.fast_score_desc and self.heap.items.len == self.request.limit and final_score < self.heap.items[0].hit.score) return;
        const keys = try a.alloc(?Scalar, d.order.len);
        for (d.order, keys) |order, *key| key.* = if (order.binding) |binding| try self.select(binding, address, score) else .{ .real = final_score };
        if (self.tie_segment != segment) {
            self.tie_keys = d.tie.segmentKeys(std.math.cast(u32, segment) orelse return error.UnpreparedTie);
            self.tie_segment = segment;
        }
        const key = try self.tie_keys.?.key(doc);
        var key_work: usize = key.len;
        for (keys) |value| if (value) |v| {
            if (v == .bytes) key_work = std.math.add(usize, key_work, v.bytes.len) catch return error.QueryTooComplex;
        };
        const current_len = if (self.collapse_bound != null) self.ranking.collapse_groups.count() + self.ranking.collapse_nulls.items.len else self.heap.items.len;
        const comparisons = 2 + std.math.log2_int(usize, current_len + 1);
        try execution.charge(std.math.mul(usize, key_work +| keys.len, comparisons) catch return error.QueryTooComplex);
        var entry = Entry{ .source = self.source, .hit = .{ .segment_ord = @intCast(segment), .doc_id = doc, .score = final_score }, .values = keys, .key = key };
        if (self.collapse_bound) |cbound| {
            try self.offerCollapsed(d.order, cbound, &entry, address, score);
            return;
        }
        if (self.after) |after| {
            const order = compareKeys(d.order, entry.values, after.borrow().values);
            if (order == .lt) return;
            if (order == .eq) {
                const namespace = std.mem.order(u8, d.tie.namespace(), after.borrow().namespace);
                if (namespace == .lt or (namespace == .eq and std.mem.order(u8, key, after.borrow().key) != .gt)) return;
            }
        }
        if (self.heap.items.len == self.request.limit and compare(d.order, entry, self.heap.items[0]) != .lt) return;
        const projection = try a.alloc(?Scalar, self.projections.len);
        for (self.projections, projection) |binding, *value| value.* = try self.select(binding, address, score);
        entry.projection = projection;
        const copy = try cloneEntry(self.heap_allocator, entry);
        if (self.heap.items.len == self.request.limit) {
            freeEntry(self.heap_allocator, self.heap.items[0]);
            self.heap.items[0] = copy;
            selection.siftDown(Entry, self.heap.items, d.order, better);
        } else {
            self.heap.append(self.heap_allocator, copy) catch |err| {
                freeEntry(self.heap_allocator, copy);
                return err;
            };
            selection.siftUp(Entry, self.heap.items, d.order, better);
        }
    }
    fn offerCollapsed(self: *Sink, d_order: []const owner.Order, cbound: values.Bound, entry: *Entry, address: model.Address, score: f32) !void {
        const a = self.row.allocator();
        const inner_hits: usize = self.request.collapse.?.inner_hits;
        const ck = try self.select(cbound, address, score);
        entry.collapse_key = ck;

        if (ck == null) {
            if (self.ranking.collapse_cutoff) |cutoff| {
                if (compare(d_order, entry.*, cutoff) != .lt) return;
            }
            const projection = try a.alloc(?Scalar, self.projections.len);
            for (self.projections, projection) |binding, *value| value.* = try self.select(binding, address, score);
            entry.projection = projection;
            {
                const copy = try cloneEntry(self.heap_allocator, entry.*);
                errdefer freeEntry(self.heap_allocator, copy);
                try self.ranking.collapse_nulls.append(self.heap_allocator, copy);
            }
            try self.maybePruneCollapsed(inner_hits);
            return;
        }

        const key_val = ck.?;
        if (self.ranking.collapse_groups.getPtr(key_val)) |group| {
            if (group.entries.items.len == inner_hits and compare(d_order, entry.*, group.entries.items[inner_hits - 1]) != .lt) {
                return;
            }
            const projection = try a.alloc(?Scalar, self.projections.len);
            for (self.projections, projection) |binding, *value| value.* = try self.select(binding, address, score);
            entry.projection = projection;
            const copy = try cloneEntry(self.heap_allocator, entry.*);
            var pos: usize = group.entries.items.len;
            while (pos > 0 and compare(d_order, copy, group.entries.items[pos - 1]) == .lt) : (pos -= 1) {}
            if (group.entries.items.len == inner_hits) {
                freeEntry(self.heap_allocator, group.entries.items[inner_hits - 1]);
                var shift = inner_hits - 1;
                while (shift > pos) : (shift -= 1) {
                    group.entries.items[shift] = group.entries.items[shift - 1];
                }
                group.entries.items[pos] = copy;
            } else {
                group.entries.insert(self.heap_allocator, pos, copy) catch |err| {
                    freeEntry(self.heap_allocator, copy);
                    return err;
                };
            }
            return;
        }

        if (self.ranking.collapse_cutoff) |cutoff| {
            if (compare(d_order, entry.*, cutoff) != .lt) return;
        }
        const projection = try a.alloc(?Scalar, self.projections.len);
        for (self.projections, projection) |binding, *value| value.* = try self.select(binding, address, score);
        entry.projection = projection;
        {
            const copy = try cloneEntry(self.heap_allocator, entry.*);
            errdefer freeEntry(self.heap_allocator, copy);
            const key_copy = try key_val.clone(self.heap_allocator);
            errdefer freeScalar(self.heap_allocator, key_copy);
            var new_group = CollapseGroup{};
            errdefer new_group.entries.deinit(self.heap_allocator);
            try new_group.entries.append(self.heap_allocator, copy);
            try self.ranking.collapse_groups.put(self.heap_allocator, key_copy, new_group);
        }
        try self.maybePruneCollapsed(inner_hits);
    }
    fn maybePruneCollapsed(self: *Sink, inner_hits: usize) !void {
        // Exact cutoff pruning is mathematically exact for `inner_hits == 1`.
        // For `inner_hits > 1`, speculative group eviction would drop lower-scored
        // inner hits visited before a group's head hit; work/memory stay bounded by
        // `execution.Scope` and exact 2-phase distributed collapse.
        if (inner_hits != 1) return;
        const total = self.ranking.collapse_groups.count() + self.ranking.collapse_nulls.items.len;
        const threshold = @max(self.request.limit *| 2, self.request.limit +| 64);
        if (total > threshold) {
            try self.ranking.pruneCollapsed(self.request.limit, true);
        }
    }
    fn bindingRow(self: *Sink, binding: values.Bound, address: model.Address, base_score: f32) anyerror!values.Row {
        if (binding.source == .computed) {
            _ = try self.evalExpr(binding.source.computed, address, base_score);
        }
        const a = self.row.allocator();
        return binding.row(a, self.reader, address, self.expr_values, model.Budget{});
    }
    fn select(self: *Sink, binding: values.Bound, address: model.Address, base_score: f32) anyerror!?Scalar {
        const a = self.row.allocator();
        return binding.select(a, try self.bindingRow(binding, address, base_score), model.Budget{});
    }
    fn evalExpr(self: *Sink, index: usize, address: model.Address, base_score: f32) anyerror!?Scalar {
        if (self.expr_state[index] == .computed) return self.expr_values[index];
        const d = self.frame.borrow();
        try execution.charge(1);
        const result: ?Scalar = switch (d.expressions[index]) {
            .score => .{ .real = base_score },
            .constant => |value| value,
            .value => |binding| try self.select(binding, address, base_score),
            .unary => |operation| blk: {
                const value = (try self.evalExpr(operation.input, address, base_score)) orelse break :blk null;
                if (operation.float_program) |program| {
                    const number = try program.run(&.{try value.number()}, model.Budget{});
                    break :blk if (number) |n| .{ .real = n } else null;
                }
                const n = try integer(value);
                break :blk .{ .signed = if (operation.op == .abs and n >= 0) n else std.math.sub(i128, 0, n) catch return error.NumericOverflow };
            },
            .arithmetic => |operation| blk: {
                const left = try self.evalExpr(operation.left, address, base_score);
                const right = try self.evalExpr(operation.right, address, base_score);
                if (operation.float_program) |program| {
                    const number = try program.run(&.{ if (left) |v| try v.number() else null, if (right) |v| try v.number() else null }, model.Budget{});
                    break :blk if (number) |n| .{ .real = n } else null;
                }
                if (operation.op == .coalesce) {
                    const value = left orelse right;
                    break :blk if (value) |v| .{ .signed = try integer(v) } else null;
                }
                if (left == null or right == null) break :blk null;
                const l = try integer(left.?);
                const r = try integer(right.?);
                const n = switch (operation.op) {
                    .add => std.math.add(i128, l, r) catch return error.NumericOverflow,
                    .sub => std.math.sub(i128, l, r) catch return error.NumericOverflow,
                    .mul => std.math.mul(i128, l, r) catch return error.NumericOverflow,
                    .div => if (r == 0) return error.ScriptDivisionByZero else if (l == std.math.minInt(i128) and r == -1) return error.NumericOverflow else @divTrunc(l, r),
                    .min => @min(l, r),
                    .max => @max(l, r),
                    .coalesce => unreachable,
                };
                break :blk .{ .signed = n };
            },
            .clamp => |c| blk: {
                const value = (try self.evalExpr(c.input, address, base_score)) orelse break :blk null;
                const v = try value.number();
                if (!std.math.isFinite(v)) return error.ScriptNumericOverflow;
                const clamped = @min(@max(v, @as(f128, c.min)), @as(f128, c.max));
                break :blk .{ .real = if (clamped == 0) 0 else clamped };
            },
            .decay => |dc| blk: {
                const value = (try self.evalExpr(dc.input, address, base_score)) orelse break :blk null;
                const x128 = try value.number();
                const out = try evalDecay(dc, x128);
                break :blk .{ .real = @as(f128, out) };
            },
            .conditional => |cond| blk: {
                const lv = try self.evalExpr(cond.left, address, base_score);
                const rv = try self.evalExpr(cond.right, address, base_score);
                const take_then = if (lv != null and rv != null) cmp: {
                    const ord: std.math.Order = switch (cond.compare_mode) {
                        .float => std.math.order(try lv.?.number(), try rv.?.number()),
                        .integer => std.math.order(try integer(lv.?), try integer(rv.?)),
                        .exact => values.compare(lv.?, rv.?),
                    };
                    break :cmp matchCompare(ord, cond.op);
                } else false;
                const chosen = try self.evalExpr(if (take_then) cond.then_expr else cond.else_expr, address, base_score);
                if (chosen == null) break :blk null;
                break :blk switch (cond.result_mode) {
                    .float => .{ .real = try chosen.?.number() },
                    .integer => .{ .signed = try integer(chosen.?) },
                    .exact => chosen.?,
                };
            },
        };
        self.expr_values[index] = result;
        self.expr_state[index] = .computed;
        return result;
    }
};
fn evalDecay(dc: model.Decay, x128: f128) !f64 {
    if (!std.math.isFinite(x128)) return error.ScriptNumericOverflow;
    const diff128 = @abs(x128 - @as(f128, dc.origin));
    const dist128 = @max(@as(f128, 0), diff128 - @as(f128, dc.offset));
    if (dist128 == 0) return 1.0;
    const r128 = dist128 / @as(f128, dc.scale);
    if (!std.math.isFinite(r128)) return 0.0;
    const r: f64 = @floatCast(r128);
    if (!std.math.isFinite(r)) return 0.0;
    const out: f64 = switch (dc.kind) {
        .exp => @exp(@log(dc.decay) * r),
        .gauss => blk: {
            const r2 = r * r;
            if (!std.math.isFinite(r2)) break :blk 0.0;
            break :blk @exp(@log(dc.decay) * r2);
        },
        .linear => @max(@as(f64, 0.0), 1.0 - (1.0 - dc.decay) * r),
    };
    if (!std.math.isFinite(out)) return error.ScriptNumericOverflow;
    return if (out == 0) 0.0 else out;
}
fn matchCompare(ord: std.math.Order, op: model.ConditionOp) bool {
    return switch (op) {
        .eq => ord == .eq,
        .ne => ord != .eq,
        .lt => ord == .lt,
        .le => ord != .gt,
        .gt => ord == .gt,
        .ge => ord != .lt,
    };
}
fn integer(value: Scalar) !i128 {
    return switch (value) {
        .signed => |n| n,
        .unsigned => |n| n,
        .boolean => |n| @intFromBool(n),
        else => error.NotNumericField,
    };
}
fn compareKeys(order: []const owner.Order, left: []const ?Scalar, right: []const ?Scalar) std.math.Order {
    for (order, left, right) |term, l, r| {
        if (l == null and r == null) continue;
        if ((l == null) != (r == null)) return if ((l == null) == term.missing_first) .lt else .gt;
        const compared = values.compare(l.?, r.?);
        if (compared != .eq) return if (term.desc) compared.invert() else compared;
    }
    return .eq;
}
fn compare(order: []const owner.Order, left: Entry, right: Entry) std.math.Order {
    const compared = compareKeys(order, left.values, right.values);
    return if (compared == .eq) std.mem.order(u8, left.key, right.key) else compared;
}
fn better(order: []const owner.Order, left: Entry, right: Entry) bool {
    return compare(order, left, right) == .lt;
}
fn freeScalar(a: A, value: Scalar) void {
    if (value == .bytes) a.free(value.bytes);
}
fn cloneValues(a: A, input: []const ?Scalar) ![]const ?Scalar {
    const output = try a.alloc(?Scalar, input.len);
    errdefer a.free(output);
    var copied: usize = 0;
    errdefer for (output[0..copied]) |value| if (value) |v| {
        if (v == .bytes) a.free(v.bytes);
    };
    for (input, output) |value, *out| {
        out.* = if (value) |v| try v.clone(a) else null;
        copied += 1;
    }
    return output;
}
fn freeValues(a: A, input: []const ?Scalar) void {
    for (input) |value| if (value) |v| {
        if (v == .bytes) a.free(v.bytes);
    };
    a.free(input);
}
fn cloneEntry(a: A, entry: Entry) !Entry {
    const keys = try cloneValues(a, entry.values);
    errdefer freeValues(a, keys);
    const projection = try cloneValues(a, entry.projection);
    errdefer freeValues(a, projection);
    const collapse_key: ?Scalar = if (entry.collapse_key) |ck| try ck.clone(a) else null;
    errdefer if (collapse_key) |ck| freeScalar(a, ck);
    return .{
        .source = entry.source,
        .hit = entry.hit,
        .values = keys,
        .key = try a.dupe(u8, entry.key),
        .projection = projection,
        .collapse_key = collapse_key,
    };
}
fn freeEntry(a: A, entry: Entry) void {
    freeValues(a, entry.values);
    freeValues(a, entry.projection);
    if (entry.collapse_key) |ck| freeScalar(a, ck);
    a.free(entry.key);
}
