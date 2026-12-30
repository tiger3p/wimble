//! Recursive bucket/metric aggregation over live query matches, with one shared resource budget.
const model = @import("model.zig");
const index_mod = @import("../testing/index.zig");
const stats = @import("numeric.zig");
const ranges = @import("ranges.zig");
const histogram = @import("histogram.zig");
const schema = @import("../model/schema.zig");
const reader_mod = @import("../index/read/reader.zig");
const segment_reader_mod = @import("../index/read/segment_reader.zig");
const query_memory_mod = @import("../runtime/memory.zig");
pub const Percentiles = @import("percentiles.zig");
pub const TopHits = @import("top_hits.zig");
pub const Tuples = @import("tuple.zig");
pub const Cardinality = @import("cardinality.zig");
pub const Pipeline = @import("pipeline.zig");
const terms_mod = @import("terms.zig");
const facet_path_mod = @import("facet_path.zig");
const search_mod = @import("../query/model.zig");
const script_mod = @import("../script/bindings.zig");
const script_program = @import("../script/program.zig");
const script_metric = @import("../script/metric.zig");
const execution_mod = @import("../runtime/execution.zig");
const selection_mod = @import("../values/selection.zig");
const values_source_mod = @import("../values/source.zig");
const source_plan = @import("../values/source_plan.zig");
const json_fields_mod = @import("../json/fields.zig");
const json_nested_mod = @import("../json/nested.zig");
const json_path_mod = @import("../json/path.zig");
const json_source_mod = @import("../json/source.zig");
const prepare_budget_mod = @import("../query/prepare/budget.zig");
const presence_mod = @import("../values/presence.zig");
const float_mod = @import("../values/float.zig");
const typed_mod = @import("../values/typed.zig");
const column_view_mod = @import("../values/view.zig");
const strings_mod = @import("../values/strings.zig");
const spill_mod = @import("spill.zig");
const hll_mod = @import("../hll.zig");
pub const Partial = @import("partial.zig");

const paging_mod = @import("../query/paging.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const Reader = reader_mod.IndexReader;
const Segment = segment_reader_mod.SegmentReader;
const Budget = query_memory_mod.Budget;

pub const MetricOrder = model.MetricOrder;
pub const TermsOptions = model.TermsOptions;
pub const FacetOptions = model.FacetOptions;
pub const Filter = model.Filter;
pub const NestedOptions = model.NestedOptions;
pub const Request = model.Request;
pub const Options = model.Options;
pub const Key = model.Key;
pub const Bucket = model.Bucket;
pub const Output = model.Output;
pub const Result = model.Result;

/// Bounded min-heap keeping the best `buf.len` items according to `ctx.better(lhs, rhs)`
/// (the worst retained item sits at index 0 for O(1) threshold comparison).
fn BoundedTopKHeap(comptime T: type, comptime Ctx: type) type {
    return struct {
        buf: []T,
        len: usize = 0,
        ctx: Ctx,

        /// Inserts `cand` if room remains or if it beats the current worst item.
        /// Returns the dropped/evicted item when capacity is full, or `null` otherwise.
        inline fn offer(self: *@This(), cand: T) ?T {
            if (self.len < self.buf.len) {
                self.buf[self.len] = cand;
                var cur = self.len;
                self.len += 1;
                while (cur > 0) {
                    const parent = (cur - 1) >> 1;
                    if (self.ctx.better(self.buf[parent], self.buf[cur])) {
                        std.mem.swap(T, &self.buf[parent], &self.buf[cur]);
                        cur = parent;
                    } else break;
                }
                return null;
            }
            if (!self.ctx.better(cand, self.buf[0])) return cand;
            const evicted = self.buf[0];
            self.buf[0] = cand;
            var cur: usize = 0;
            while (true) {
                const l = (cur << 1) + 1;
                if (l >= self.len) break;
                const r = l + 1;
                var worst = l;
                if (r < self.len and self.ctx.better(self.buf[l], self.buf[r])) worst = r;
                if (self.ctx.better(self.buf[cur], self.buf[worst])) {
                    std.mem.swap(T, &self.buf[cur], &self.buf[worst]);
                    cur = worst;
                } else break;
            }
            return evicted;
        }

        inline fn slice(self: *@This()) []T {
            return self.buf[0..self.len];
        }
    };
}

/// K-way lexicographic merger over sorted `Partial.SortedTerms` runs, summing duplicate term counts.
const SortedRunsMerger = struct {
    runs: []const Partial.SortedTerms,
    pos: []usize,
    prev: []usize,

    const Entry = struct { key: []const u8, docs: u64 };

    inline fn next(self: *@This()) !?Entry {
        const k = self.runs.len;
        var min_key: ?[]const u8 = null;
        var eq_mask: u64 = 0;
        for (self.runs, 0..) |r, ri| {
            const pi = self.pos[ri];
            if (pi >= r.ends.len) continue;
            const end: usize = r.ends[pi];
            const cand = r.blob[self.prev[ri]..end];
            if (min_key == null) {
                min_key = cand;
                if (k <= 64) eq_mask = @as(u64, 1) << @intCast(ri);
            } else {
                const ord_cmp = std.mem.order(u8, cand, min_key.?);
                if (ord_cmp == .lt) {
                    min_key = cand;
                    if (k <= 64) eq_mask = @as(u64, 1) << @intCast(ri);
                } else if (ord_cmp == .eq and k <= 64) {
                    eq_mask |= @as(u64, 1) << @intCast(ri);
                }
            }
        }
        const winner = min_key orelse return null;
        var sum_docs: u64 = 0;
        if (k <= 64) {
            var m = eq_mask;
            while (m != 0) {
                const ri: usize = @intCast(@ctz(m));
                m &= m - 1;
                const pi = self.pos[ri];
                sum_docs = std.math.add(u64, sum_docs, self.runs[ri].docs[pi]) catch return error.NumericOverflow;
                self.prev[ri] = self.runs[ri].ends[pi];
                self.pos[ri] = pi + 1;
            }
        } else {
            for (self.runs, 0..) |r, ri| {
                const pi = self.pos[ri];
                if (pi >= r.ends.len) continue;
                const end: usize = r.ends[pi];
                if (std.mem.eql(u8, r.blob[self.prev[ri]..end], winner)) {
                    sum_docs = std.math.add(u64, sum_docs, r.docs[pi]) catch return error.NumericOverflow;
                    self.prev[ri] = end;
                    self.pos[ri] = pi + 1;
                }
            }
        }
        return .{ .key = winner, .docs = sum_docs };
    }
};

const BucketState = struct {
    key: Key,
    docs: u64 = 0,
    values: u64 = 0,
    last_doc: u64 = 0,
    children: []State,
    order_value: ?OrderValue = null,
};
const OrderValue = Partial.OrderValue;
const HistRangeEntry = struct {
    lo_enc: u64,
    hi_enc: u64,
    hidx: i128,
    count: u64,
};
const State = struct {
    request: *const Request,
    values: *const ValuePlan,
    depth: usize = 0,
    parent: ?[32]u8 = null,
    discovery: ?*CompositeDiscovery = null,
    matched: u64 = 0,
    missing: u64 = 0,
    metric: stats.Collector,
    scripted_metric: ?script_metric.Collector = null,
    terms: std.StringHashMapUnmanaged(*BucketState) = .empty,
    numbers: std.AutoHashMapUnmanaged(i128, *BucketState) = .empty,
    fixed: []*BucketState = &.{},
    histogram_work: usize = 0,
    histogram_limit: usize = 0,
    percentiles: ?Percentiles.Collector = null,
    percentile_result: ?[]const Percentiles.Value = null,
    top_hits: ?TopHits.Collector = null,
    cardinality: ?Cardinality.Collector = null,
    nested_evaluator: ?json_nested_mod.Evaluator = null,
    page_key_set: ?std.StringHashMapUnmanaged(void) = null,
    ord_seg: ?usize = null,
    ord_buckets: []?*BucketState = &.{},
    ord_counts_seg: ?usize = null,
    ord_counts: []u64 = &.{},
    sorted_term_runs: std.ArrayList(Partial.SortedTerms) = .empty,
    hist_counts: std.AutoHashMapUnmanaged(i128, u64) = .empty,
    hist_range_cache: [16]HistRangeEntry = undefined,
    hist_range_len: u8 = 0,
    card_ord_seg: ?usize = null,
    card_ord_bits: []u64 = &.{},
    comp_counts_seg: ?usize = null,
    comp_counts: []u64 = &.{},
    comp_c1_count: usize = 0,
    comp_worst_key: ?[]const u8 = null,

    fn chargeHistogram(self: *State) !void {
        if (self.histogram_work >= self.histogram_limit) return error.QueryTooComplex;
        self.histogram_work += 1;
    }
};
const NestedPlan = struct {
    options: json_fields_mod.Options,
    encoded_path: []const u8,
    prepared: ?*const json_nested_mod.Prepared = null,
};
const ValuePlan = struct {
    kind: schema.FieldType = .u64,
    source: ?*const source_plan.Prepared = null,
    tuples: ?*const Tuples.Prepared = null,
    inputs: ?*const source_plan.Fields = null,
    program: ?*const script_program.Prepared = null,
    scripted_metric: ?*const script_metric.Prepared = null,
    pipelines: ?*const Pipeline.Prepared = null,
    top_hits: ?*const TopHits.Prepared = null,
    histogram: ?*const histogram.Plan = null,
    range_plan: ?ranges.Plan = null,
    nested: ?*const NestedPlan = null,
};
/// Request-wide preparation is built on the coordinator before any collection.
/// Maps/bytes live in its work arena and are read-only for every joined worker
/// and discovery phase; mutable bucket, cursor-use and budget state stays local.
const RequestPlan = struct {
    query_hash: [32]u8 = @splat(0),
    filter_masks: std.AutoHashMapUnmanaged(*const Request, []const []const []const u8) = .empty,
    request_depth: std.AutoHashMapUnmanaged(*const Request, usize) = .empty,
    values: std.AutoHashMapUnmanaged(*const Request, ValuePlan) = .empty,
    composite_depths: [65]bool = @splat(false),
};
const SegmentFieldCache = struct {
    seg_ord: ?usize = null,
    disabled: bool = false,
    num_loaded: []bool = &.{},
    num_cursors: []column_view_mod.NumericCursor = &.{},
    num_scalars: []?column_view_mod.NumericCursor.CompleteScalar = &.{},
    str_loaded: []bool = &.{},
    str_fields: []?strings_mod.Field = &.{},

    fn ensureSegment(self: *SegmentFieldCache, a: std.mem.Allocator, seg_ord: usize, num_fields: usize) void {
        if (self.disabled or self.seg_ord == seg_ord) return;
        if (self.num_loaded.len == 0 and num_fields > 0) {
            const nl = a.alloc(bool, num_fields) catch {
                self.disabled = true;
                return;
            };
            const nc = a.alloc(column_view_mod.NumericCursor, num_fields) catch {
                self.disabled = true;
                return;
            };
            const ns = a.alloc(?column_view_mod.NumericCursor.CompleteScalar, num_fields) catch {
                self.disabled = true;
                return;
            };
            const sl = a.alloc(bool, num_fields) catch {
                self.disabled = true;
                return;
            };
            const sf = a.alloc(?strings_mod.Field, num_fields) catch {
                self.disabled = true;
                return;
            };
            self.num_loaded = nl;
            self.num_cursors = nc;
            self.num_scalars = ns;
            self.str_loaded = sl;
            self.str_fields = sf;
        }
        if (self.num_loaded.len == num_fields) {
            @memset(self.num_loaded, false);
            @memset(self.str_loaded, false);
            self.seg_ord = seg_ord;
        }
    }

    fn numeric(self: *SegmentFieldCache, segment: *const Segment, fid: u16) !?struct { cursor: *column_view_mod.NumericCursor, scalar: ?column_view_mod.NumericCursor.CompleteScalar } {
        if (fid >= self.num_loaded.len) return null;
        if (!self.num_loaded[fid]) {
            self.num_cursors[fid] = try segment.numericCursor(fid);
            self.num_scalars[fid] = try self.num_cursors[fid].completeScalar();
            self.num_loaded[fid] = true;
        }
        return .{ .cursor = &self.num_cursors[fid], .scalar = self.num_scalars[fid] };
    }

    fn stringField(self: *SegmentFieldCache, segment: *const Segment, fid: u16) !?strings_mod.Field {
        if (fid >= self.str_loaded.len) return try segment.unmodifiedStringColumn(fid);
        if (!self.str_loaded[fid]) {
            self.str_fields[fid] = try segment.unmodifiedStringColumn(fid);
            self.str_loaded[fid] = true;
        }
        return self.str_fields[fid];
    }
};

const Context = struct {
    plan: *const RequestPlan,
    reader: *const Reader,
    allocator: std.mem.Allocator,
    options: Options,
    states: []State = &.{},
    work: usize = 0,
    buckets: usize = 0,
    nodes: usize = 0,
    serial: u64 = 0,
    next_serial: u64 = 0,
    segment_ord: usize = 0,
    needs_score: bool = false,
    score: f32 = 0,
    parent: ?[32]u8 = null,
    active_json_scope: ?json_source_mod.Scope = null,
    cursor_usage: std.AutoHashMapUnmanaged([32]u8, bool) = .empty,
    page_keys: std.AutoHashMapUnmanaged([32]u8, []const []const u8) = .empty,
    discover_depth: ?usize = null,
    transient_allocator: ?std.mem.Allocator = null,
    doc_scratch: ?*std.heap.ArenaAllocator = null,
    discoveries: std.AutoHashMapUnmanaged([32]u8, *CompositeDiscovery) = .empty,
    ignore_cursor_snapshot: bool = false,
    allow_embedded_membership: bool = false,
    bounded_leaf_composite: bool = false,
    require_mergeable_script: bool = false,
    needs_doc_scratch: bool = false,
    local_work: ?*execution_mod.LocalWork = null,
    seg_cache: SegmentFieldCache = .{},

    inline fn docAllocator(self: *Context) std.mem.Allocator {
        if (self.doc_scratch) |ds| return ds.allocator();
        return self.transient_allocator orelse self.allocator;
    }

    pub fn charge(self: *Context, count: usize) !void {
        if (self.local_work) |lw| {
            try lw.charge(count);
        } else {
            try execution_mod.charge(count);
        }
        try self.chargeLocal(count);
    }
    fn chargeLocal(self: *Context, count: usize) !void {
        if (self.options.cancelled) |c| if (c.load(.monotonic)) return error.SearchCancelled;
        if (count > self.options.max_work -| self.work) return error.QueryTooComplex;
        self.work += count;
    }
    fn validate(self: *Context, preparation: *RequestPlan, requests: []const Request, depth: usize) anyerror!void {
        if (depth > self.options.max_depth or depth > 64) return error.QueryTooComplex;
        for (requests, 0..) |*request, i| {
            try self.charge(1 + request.name.len);
            try preparation.request_depth.put(self.allocator, request, depth);
            if (request.kind == .composite) preparation.composite_depths[depth] = true;
            if (request.name.len == 0) return error.InvalidQuery;
            for (requests[0..i]) |prior| {
                try self.charge(1);
                if (std.mem.eql(u8, prior.name, request.name)) return error.DuplicateAggregationName;
            }
            const field = if ((request.kind == .stats and request.kind.stats.script != null) or request.kind == .scripted_metric or request.kind == .filters or request.kind == .nested or request.kind == .top_hits or request.kind == .multi_terms or request.kind == .composite) null else blk: {
                if (request.field >= self.reader.schema.numFields()) return error.UnknownField;
                break :blk try values_source_mod.field(&self.reader.schema, request.field, request.json, request.spatial);
            };
            if ((request.json != null or request.spatial != null) and field == null) return error.InvalidQuery;
            var values = ValuePlan{ .kind = if (field) |f| f.type else if (request.kind == .scripted_metric or (request.kind == .stats and request.kind.stats.script != null)) .f64 else .u64 };
            switch (request.kind) {
                .filters, .nested, .top_hits, .multi_terms, .composite => {},
                .cardinality => {}, // Its checked tuple source is prepared below.
                .terms, .facet => if (!field.?.fast or (field.?.type != .text and field.?.type != .string)) return error.NotStringFastField,
                else => if (field != null and !field.?.type.isNumeric()) return error.NotNumericField,
            }
            if (request.kind != .cardinality and (request.json != null or request.spatial != null)) values.source = try source_plan.prepare(self.allocator, &self.reader.schema, request.field, request.json, request.spatial, self);
            switch (request.kind) {
                .nested => |options| {
                    if (request.field >= self.reader.schema.numFields()) return error.UnknownField;
                    const def = self.reader.schema.field(request.field);
                    if (def.type != .json) return error.InvalidQuery;
                    var jopts = def.json_options;
                    jopts.indexed_paths = &.{};
                    var encoded_path: []const u8 = &.{};
                    var prepared: ?*const json_nested_mod.Prepared = null;
                    if (options.filter) |flt| {
                        var nbudget = prepare_budget_mod.Budget{};
                        const q = try json_nested_mod.prepare(self.allocator, .{
                            .field = request.field,
                            .path = options.path,
                            .filter = flt,
                        }, def.json_options, depth, &nbudget);
                        try self.charge(1 + nbudget.nodes + nbudget.term_bytes + nbudget.work);
                        prepared = q.prepared;
                    } else if (options.path.len != 0) {
                        for (options.path) |part| try self.charge(1 + part.len);
                        const canonical = try json_path_mod.Canonical.init(options.path, def.json_options.expand_dots);
                        encoded_path = try canonical.encode(self.allocator);
                    }
                    const nplan = try self.allocator.create(NestedPlan);
                    nplan.* = .{ .options = jopts, .encoded_path = encoded_path, .prepared = prepared };
                    values.nested = nplan;
                },
                .multi_terms, .composite => |options| {
                    try Tuples.validateOptions(options, request.kind == .composite);
                    values.tuples = try Tuples.prepare(self.allocator, &self.reader.schema, options.sources, self);
                    try Partial.validateCompositeCursors(
                        self.allocator,
                        &self.reader.schema,
                        request,
                        options,
                        depth,
                        self.plan.query_hash,
                        self.reader.snapshot_hash,
                        self.ignore_cursor_snapshot,
                        &self.cursor_usage,
                        self,
                    );
                },
                .filters => |filters| try self.prepareFilters(preparation, request, filters),
                .scripted_metric => |plan| {
                    if (request.children.len != 0) return error.InvalidQuery;
                    values.scripted_metric = try script_metric.prepare(self.allocator, &self.reader.schema, plan, self.options.segment_partials or self.options.parallel_workers > 1 or self.require_mergeable_script, self);
                },
                .stats => |options| {
                    if (request.children.len != 0) return error.InvalidQuery;
                    if (options.script) |script| {
                        values.program = try script_program.prepare(self.allocator, script.program, script.inputs.len, self);
                        values.inputs = try self.prepareInputs(script.inputs);
                    }
                },

                .cardinality => |options| {
                    if (request.children.len != 0 or options.max_values == 0 or options.precision < hll_mod.min_precision or options.precision > hll_mod.max_precision) return error.InvalidQuery;
                    // This source belongs to the request, never a stack temporary
                    // rebuilt for each matching document.
                    values.tuples = try Tuples.prepare(self.allocator, &self.reader.schema, &.{.{ .field = request.field, .json = request.json, .spatial = request.spatial, .missing_bucket = options.missing_bucket }}, self);
                },
                .top_hits => |options| {
                    if (request.children.len != 0) return error.InvalidQuery;
                    try self.charge(options.sorts.len + options.fields.len + options.projections.len);
                    values.top_hits = try TopHits.prepare(self.allocator, &self.reader.schema, options, self);
                    self.needs_score = self.needs_score or options.needsScore();
                },
                .percentiles => |options| {
                    if (request.children.len != 0) return error.InvalidQuery;
                    if (options.percents.len > 1024) return error.InvalidQuery;
                    try self.charge(options.percents.len * options.percents.len);
                    try options.validate();
                },
                .facet => |options| {
                    try self.charge(options.root.len);
                    try facet_path_mod.validate(options.root, options.encoding);
                    if (options.depth == 0 or options.depth > 64) return error.InvalidQuery;
                },
                .ranges => |definitions| {
                    values.range_plan = try ranges.Plan.prepare(self.allocator, field.?.type, definitions, .{ .max_buckets = self.options.max_buckets }, self);
                },
                .histogram => |options| {
                    var bounded = options;
                    bounded.max_buckets = @min(bounded.max_buckets, self.options.max_buckets);
                    const plan = try self.allocator.create(histogram.Plan);
                    plan.* = try histogram.Plan.init(field.?.type, bounded);
                    values.histogram = plan;
                },
                .terms => |options| {
                    if (options.shard_size) |ss| if (ss == 0) return error.InvalidQuery;
                },
            }
            try preparation.values.put(self.allocator, request, values);
            if (request.children.len > 0) try self.validate(preparation, request.children, depth + 1);
            if (request.pipelines.len > 0) {
                switch (request.kind) {
                    .histogram, .terms, .facet, .multi_terms, .filters, .ranges, .composite => {},
                    else => return error.InvalidQuery,
                }
                preparation.values.getPtr(request).?.pipelines = try Pipeline.prepare(self.allocator, request.pipelines, request.children, request.kind == .histogram or request.kind == .composite, self);
                try Partial.validatePipelineContinuations(
                    self.transient_allocator orelse self.allocator,
                    request,
                    depth,
                    self.reader.snapshot_hash,
                    self.ignore_cursor_snapshot,
                    self,
                );
            }
            const order = switch (request.kind) {
                .terms => |v| v.metric_order,
                .facet => |v| v.terms.metric_order,
                else => null,
            };
            if (order) |v| {
                try self.charge(request.children.len + v.child.len);
                _ = try Partial.findMetricChild(request, v);
            }
        }
    }
    fn prepareInputs(self: *Context, inputs: []const script_mod.Field) !*const source_plan.Fields {
        return source_plan.prepareFields(self.allocator, &self.reader.schema, inputs, self);
    }
    /// Pipeline child views reuse the type already established for this request;
    /// they never resolve raw field/script descriptors a second time.
    pub fn pipelineValueKind(self: *Context, request: *const Request) !schema.FieldType {
        return (self.plan.values.get(request) orelse return error.InvalidQuery).kind;
    }
    fn prepareFilters(self: *Context, preparation: *RequestPlan, request: *const Request, filters: []const Filter) !void {
        if (filters.len == 0) return error.InvalidQuery;
        if (filters.len > self.options.max_buckets) return error.QueryTooComplex;
        if (self.plan.filter_masks.contains(request)) return;
        const masks = try self.allocator.alloc([]const []const u8, filters.len);
        for (filters, masks, 0..) |filter, *mask, i| {
            if (filter.name.len == 0 or !std.unicode.utf8ValidateSlice(filter.name)) return error.InvalidQuery;
            try self.charge(filter.name.len);
            for (filters[0..i]) |prior| {
                try self.charge(1);
                if (std.mem.eql(u8, prior.name, filter.name)) return error.DuplicateAggregationName;
            }
            const segments = try self.allocator.alloc([]u8, self.reader.segments.len);
            for (segments, self.reader.segments) |*bits, segment| {
                bits.* = try self.allocator.alloc(u8, presence_mod.maskBytes(segment.meta.num_docs));
                try self.charge(bits.len);
                @memset(bits.*, 0);
            }
            var visitor = struct {
                context: *Context,
                segments: [][]u8,
                pub fn visit(v: *@This(), ord: usize, doc: u32) !void {
                    try v.context.charge(1);
                    presence_mod.set(v.segments[ord], doc);
                }
            }{ .context = self, .segments = segments };
            const scratch = self.transient_allocator orelse self.allocator;
            if (self.allow_embedded_membership) {
                var prepared_filter = try self.reader.prepareWith(scratch, filter.query, .{ .allow_embedded_membership = true });
                defer prepared_filter.deinit();
                const checked_filter = try reader_mod.checkedPrepared(self.reader, &prepared_filter);
                try checked_filter.visitMatchingDocs(scratch, &visitor);
            } else {
                try self.reader.visitMatchingDocs(scratch, filter.query, &visitor);
            }
            // Coerce each mutable byte slice to an immutable slice without reinterpreting descriptors.
            const immutable = try self.allocator.alloc([]const u8, segments.len);
            for (immutable, segments) |*dst, src| dst.* = src;
            mask.* = immutable;
        }
        try preparation.filter_masks.put(self.allocator, request, masks);
    }
    fn initStates(self: *Context, requests: []const Request) anyerror![]State {
        if (requests.len > self.options.max_nodes -| self.nodes) return error.QueryTooComplex;
        self.nodes += requests.len;
        const any_paged = self.reader.dir.paged_blocks or blk_pg: {
            for (self.reader.segments) |*seg| {
                if (seg.sourceDirectory().paged_blocks) break :blk_pg true;
            }
            break :blk_pg false;
        };
        const states = try self.allocator.alloc(State, requests.len);
        for (states, requests) |*state, *request| {
            try self.charge(1);
            if (request.pipelines.len > self.options.max_nodes -| self.nodes) return error.QueryTooComplex;
            self.nodes += request.pipelines.len;
            const values = self.plan.values.getPtr(request) orelse return error.InvalidQuery;
            const kind = values.kind;
            const depth = self.plan.request_depth.get(request) orelse 0;
            if (request.kind == .scripted_metric or request.kind == .top_hits or request.kind == .nested or request.kind == .multi_terms or request.kind == .composite or request.kind == .cardinality or values.program != null or values.source != null or (any_paged and (request.kind == .terms or request.kind == .facet))) {
                self.needs_doc_scratch = true;
            }
            state.* = .{ .request = request, .values = values, .depth = depth, .parent = self.parent, .metric = .{ .kind = kind, .max_work = self.options.max_work, .extended = if (request.kind == .stats) request.kind.stats.extended else false } };
            switch (request.kind) {
                .scripted_metric => state.scripted_metric = script_metric.Collector.init(values.scripted_metric.?),
                .cardinality => |options| state.cardinality = .{ .options = options },
                .percentiles => |options| state.percentiles = .{ .kind = kind, .options = options },
                .top_hits => state.top_hits = TopHits.Collector.initPrepared(values.top_hits.?),
                .filters => |filters| {
                    state.fixed = try self.allocator.alloc(*BucketState, filters.len);
                    for (state.fixed, filters) |*bucket, filter| bucket.* = try self.newBucket(request, .{ .filter = try self.allocator.dupe(u8, filter.name) });
                },
                .nested => {
                    state.fixed = try self.allocator.alloc(*BucketState, 1);
                    state.fixed[0] = try self.newBucket(request, .{ .filter = try self.allocator.dupe(u8, request.name) });
                    if (values.nested.?.prepared) |prepared| {
                        state.nested_evaluator = try json_nested_mod.Evaluator.init(self.allocator, prepared, .{ .schema = &self.reader.schema, .id = request.field });
                    }
                },
                .ranges => |definitions| {
                    state.fixed = try self.allocator.alloc(*BucketState, definitions.len);
                    for (state.fixed, 0..) |*bucket, i| bucket.* = try self.newBucket(request, .{ .range = i });
                },
                .histogram => |options| {
                    state.histogram_limit = @min(options.max_work, self.options.max_work);
                },
                .multi_terms, .composite => |options| {
                    if (self.page_keys.count() != 0) {
                        const scope = Tuples.parentScope(request.name, options.sources, self.plan.query_hash, state.parent);
                        if (self.page_keys.get(scope)) |keys| {
                            var set: std.StringHashMapUnmanaged(void) = .empty;
                            const cap = std.math.cast(u32, keys.len) orelse return error.QueryTooComplex;
                            try set.ensureTotalCapacity(self.allocator, cap);
                            for (keys) |k| set.putAssumeCapacity(k, {});
                            state.page_key_set = set;
                        }
                    }
                },
                else => {},
            }
        }
        return states;
    }
    pub fn planChildren(self: *Context, h: *std.crypto.hash.sha2.Sha256, requests: []const Request) anyerror!void {
        return Partial.planChildrenInto(
            self.transient_allocator orelse self.allocator,
            h,
            requests,
            if (!self.ignore_cursor_snapshot) &self.plan.filter_masks else null,
            self,
        );
    }
    fn bucketScope(self: *Context, request: *const Request, key: Key) ![32]u8 {
        const masks = if (request.kind == .filters and !self.ignore_cursor_snapshot) self.plan.filter_masks.get(request) else null;
        return Partial.hashBucketScope(self.transient_allocator orelse self.allocator, self.parent, request, key, masks, self);
    }
    fn newBucket(self: *Context, request: *const Request, key: Key) anyerror!*BucketState {
        try self.charge(1);
        if (self.buckets >= self.options.max_buckets) return error.QueryTooComplex;
        self.buckets += 1;
        const bucket = try self.allocator.create(BucketState);
        const prior = self.parent;
        if (request.children.len != 0) self.parent = try self.bucketScope(request, key);
        defer self.parent = prior;
        bucket.* = .{ .key = key, .children = try self.initStates(request.children) };
        return bucket;
    }
    fn bucketDocument(self: *Context, bucket: *BucketState, segment: *Segment, doc: u32) anyerror!void {
        try self.charge(1);
        bucket.values = std.math.add(u64, bucket.values, 1) catch return error.NumericOverflow;
        if (bucket.last_doc == self.serial) return;
        bucket.last_doc = self.serial;
        bucket.docs += 1;
        try self.collect(bucket.children, segment, doc);
    }
    pub fn visit(self: *Context, segment: usize, doc: u32) !void {
        self.score = 0;
        try self.visitDocument(segment, doc);
    }
    pub fn needsScore(self: *const Context) bool {
        return self.needs_score and self.discover_depth == null;
    }
    pub fn visitScored(self: *Context, segment: usize, doc: u32, score: f32) !void {
        if (!std.math.isFinite(score)) return error.InvalidScore;
        self.score = score;
        try self.visitDocument(segment, doc);
    }
    fn flushOrdCounts(self: *Context, state: *State) anyerror!void {
        const seg_ord = state.ord_counts_seg orelse return;
        state.ord_counts_seg = null;
        if (state.ord_counts.len == 0) return;
        const segment = &self.reader.segments[seg_ord];
        const col = (try segment.unmodifiedStringColumn(state.request.field)) orelse return;
        const limit = @min(state.ord_counts.len, col.count);
        var stack_buf: [512]u8 = undefined;
        for (0..limit) |ord| {
            const c = state.ord_counts[ord];
            if (c == 0) continue;
            state.ord_counts[ord] = 0;
            const term: []const u8 = if (col.paged != null) blk_p: {
                const tlen = try col.termLen(@intCast(ord));
                if (tlen <= stack_buf.len) break :blk_p try col.readTermInto(@intCast(ord), &stack_buf);
                break :blk_p try col.term(self.docAllocator(), @intCast(ord));
            } else try col.term(self.docAllocator(), @intCast(ord));
            try self.charge(1 + term.len);
            const bucket = state.terms.get(term) orelse blk: {
                const owned = try self.allocator.dupe(u8, term);
                const created = try self.newBucket(state.request, .{ .term = owned });
                try state.terms.put(self.allocator, owned, created);
                break :blk created;
            };
            bucket.docs = std.math.add(u64, bucket.docs, c) catch return error.NumericOverflow;
            bucket.values = std.math.add(u64, bucket.values, c) catch return error.NumericOverflow;
        }
    }

    fn flushOrdCountsToSortedRun(self: *Context, state: *State) anyerror!bool {
        const seg_ord = state.ord_counts_seg orelse return true;
        if (state.ord_counts.len == 0) {
            state.ord_counts_seg = null;
            return true;
        }
        const segment = &self.reader.segments[seg_ord];
        const col = (try segment.unmodifiedStringColumn(state.request.field)) orelse return false;
        const limit = @min(state.ord_counts.len, col.count);
        var non_zero: usize = 0;
        for (state.ord_counts[0..limit]) |c| {
            if (c != 0) non_zero += 1;
        }
        if (non_zero == 0) {
            state.ord_counts_seg = null;
            return true;
        }
        if (non_zero > self.options.max_buckets) return error.QueryTooComplex;
        const ends = try self.allocator.alloc(u32, non_zero);
        const docs = try self.allocator.alloc(u64, non_zero);
        var blob_list: std.ArrayList(u8) = .empty;
        try blob_list.ensureTotalCapacity(self.allocator, @min(non_zero *| 16, 4 * 1024 * 1024));
        var out_i: usize = 0;
        for (0..limit) |ord| {
            const c = state.ord_counts[ord];
            if (c == 0) continue;
            const tlen = try col.termLen(@intCast(ord));
            const next_end = std.math.add(usize, blob_list.items.len, tlen) catch return false;
            if (next_end > std.math.maxInt(u32)) return false;
            const prev_len = blob_list.items.len;
            try blob_list.resize(self.allocator, next_end);
            _ = try col.readTermInto(@intCast(ord), blob_list.items[prev_len..next_end]);
            ends[out_i] = @intCast(next_end);
            docs[out_i] = c;
            out_i += 1;
        }
        @memset(state.ord_counts[0..limit], 0);
        state.ord_counts_seg = null;
        try self.charge(non_zero + blob_list.items.len);
        try state.sorted_term_runs.append(self.allocator, .{
            .blob = blob_list.items,
            .ends = ends,
            .docs = docs,
        });
        return true;
    }

    fn flushSortedTermRunsToMap(self: *Context, state: *State) anyerror!void {
        if (state.sorted_term_runs.items.len == 0) return;
        for (state.sorted_term_runs.items) |run| {
            var prev_end: usize = 0;
            for (run.ends, run.docs) |end_u32, c| {
                const end: usize = end_u32;
                const term = run.blob[prev_end..end];
                prev_end = end;
                try self.charge(1 + term.len);
                const bucket = state.terms.get(term) orelse blk: {
                    const owned = try self.allocator.dupe(u8, term);
                    const created = try self.newBucket(state.request, .{ .term = owned });
                    try state.terms.put(self.allocator, owned, created);
                    break :blk created;
                };
                bucket.docs = std.math.add(u64, bucket.docs, c) catch return error.NumericOverflow;
                bucket.values = std.math.add(u64, bucket.values, c) catch return error.NumericOverflow;
            }
        }
        state.sorted_term_runs.items.len = 0;
    }

    fn flushHistCounts(self: *Context, state: *State) anyerror!void {
        const hist = state.values.histogram orelse return;
        const cached_len = state.hist_range_len;
        state.hist_range_len = 0;
        for (state.hist_range_cache[0..cached_len]) |entry| {
            if (entry.count == 0) continue;
            const bucket = state.numbers.get(entry.hidx) orelse blk: {
                if (state.numbers.count() >= hist.options.max_buckets) return error.QueryTooComplex;
                const key = try hist.key(entry.hidx);
                const created = try self.newBucket(state.request, .{ .histogram = key });
                try state.numbers.put(self.allocator, entry.hidx, created);
                break :blk created;
            };
            bucket.docs = std.math.add(u64, bucket.docs, entry.count) catch return error.NumericOverflow;
            bucket.values = std.math.add(u64, bucket.values, entry.count) catch return error.NumericOverflow;
        }
        if (state.hist_counts.count() == 0) return;
        var it = state.hist_counts.iterator();
        while (it.next()) |entry| {
            const idx = entry.key_ptr.*;
            const c = entry.value_ptr.*;
            if (c == 0) continue;
            const bucket = state.numbers.get(idx) orelse blk: {
                if (state.numbers.count() >= hist.options.max_buckets) return error.QueryTooComplex;
                const key = try hist.key(idx);
                const created = try self.newBucket(state.request, .{ .histogram = key });
                try state.numbers.put(self.allocator, idx, created);
                break :blk created;
            };
            bucket.docs = std.math.add(u64, bucket.docs, c) catch return error.NumericOverflow;
            bucket.values = std.math.add(u64, bucket.values, c) catch return error.NumericOverflow;
        }
        state.hist_counts.clearRetainingCapacity();
    }

    fn flushCardOrdBits(self: *Context, state: *State) anyerror!void {
        const seg_ord = state.card_ord_seg orelse return;
        state.card_ord_seg = null;
        if (state.card_ord_bits.len == 0) return;
        const segment = &self.reader.segments[seg_ord];
        const col = (try segment.unmodifiedStringColumn(state.request.field)) orelse return;
        const words = (col.count + 63) >> 6;
        const limit = @min(state.card_ord_bits.len, words);
        var stack_buf: [512]u8 = undefined;
        var term_buf: [512]u8 = undefined;
        for (0..limit) |wi| {
            var w = state.card_ord_bits[wi];
            if (w == 0) continue;
            state.card_ord_bits[wi] = 0;
            while (w != 0) {
                const bit: usize = @intCast(@ctz(w));
                w &= w - 1;
                const ord = (wi << 6) + bit;
                if (ord >= col.count) break;
                const term: []const u8 = if (col.paged != null) blk_cp: {
                    const tlen = try col.termLen(@intCast(ord));
                    if (tlen <= term_buf.len) break :blk_cp try col.readTermInto(@intCast(ord), &term_buf);
                    break :blk_cp try col.term(self.docAllocator(), @intCast(ord));
                } else try col.term(self.docAllocator(), @intCast(ord));
                var pos: usize = 0;
                if (Tuples.appendTextKey(&stack_buf, &pos, false, term)) {
                    try state.cardinality.?.add(self.allocator, stack_buf[0..pos], self);
                } else {
                    const heap_buf = try self.docAllocator().alloc(u8, term.len * 2 + 4);
                    pos = 0;
                    std.debug.assert(Tuples.appendTextKey(heap_buf, &pos, false, term));
                    try state.cardinality.?.add(self.allocator, heap_buf[0..pos], self);
                }
            }
        }
    }

    inline fn isBoundedLeafComposite(self: *const Context, state: *const State) bool {
        if (!self.bounded_leaf_composite or state.request.kind != .composite or state.request.children.len != 0 or state.page_key_set != null) return false;
        const copts = state.request.kind.composite;
        return copts.after == null and copts.after_by_parent.len == 0;
    }

    fn deinitBoundedKeys(self: *Context) void {
        const ta = self.transient_allocator orelse return;
        if (!self.bounded_leaf_composite) return;
        for (self.states) |*state| {
            if (!self.isBoundedLeafComposite(state)) continue;
            var it = state.terms.keyIterator();
            while (it.next()) |kp| ta.free(kp.*);
            state.terms.clearRetainingCapacity();
            state.comp_worst_key = null;
        }
    }

    fn flushCompCounts(self: *Context, state: *State) anyerror!void {
        const seg_ord = state.comp_counts_seg orelse return;
        state.comp_counts_seg = null;
        const c1_count = state.comp_c1_count;
        if (state.comp_counts.len == 0 or c1_count == 0) return;
        const options = state.request.kind.composite;
        const s0 = options.sources[0];
        const s1 = options.sources[1];
        const segment = &self.reader.segments[seg_ord];
        const c0 = (try segment.unmodifiedStringColumn(s0.field)) orelse return;
        const c1 = (try segment.unmodifiedStringColumn(s1.field)) orelse return;
        const prod = c0.count * c1.count;
        if (prod == 0 or prod > state.comp_counts.len) return;
        defer @memset(state.comp_counts[0..prod], 0);
        const bounded = self.isBoundedLeafComposite(state);
        const cap_emit: ?usize = if (bounded) (options.size +| 1) else null;
        const key_alloc = if (bounded) (self.transient_allocator orelse self.allocator) else self.allocator;
        var emitted: usize = 0;
        var stack_buf: [512]u8 = undefined;
        var t0_buf: [256]u8 = undefined;
        var t1_buf: [256]u8 = undefined;
        for (0..c0.count) |idx0| {
            const o0: usize = if (s0.desc) (c0.count - 1 - idx0) else idx0;
            const row_off = o0 * c1.count;
            var t0_opt: ?[]const u8 = null;
            for (0..c1.count) |idx1| {
                const o1: usize = if (s1.desc) (c1.count - 1 - idx1) else idx1;
                const cnt = state.comp_counts[row_off + o1];
                if (cnt == 0) continue;
                const t0 = t0_opt orelse blk_t0: {
                    const t: []const u8 = if (c0.paged != null) blk_p0: {
                        const l0 = try c0.termLen(@intCast(o0));
                        if (l0 <= t0_buf.len) break :blk_p0 try c0.readTermInto(@intCast(o0), &t0_buf);
                        break :blk_p0 try c0.term(self.docAllocator(), @intCast(o0));
                    } else try c0.term(self.docAllocator(), @intCast(o0));
                    t0_opt = t;
                    break :blk_t0 t;
                };
                const t1: []const u8 = if (c1.paged != null) blk_p1: {
                    const l1 = try c1.termLen(@intCast(o1));
                    if (l1 <= t1_buf.len) break :blk_p1 try c1.readTermInto(@intCast(o1), &t1_buf);
                    break :blk_p1 try c1.term(self.docAllocator(), @intCast(o1));
                } else try c1.term(self.docAllocator(), @intCast(o1));
                var pos: usize = 0;
                const key_slice: []const u8 = if (Tuples.appendTextKey(&stack_buf, &pos, s0.desc, t0) and Tuples.appendTextKey(&stack_buf, &pos, s1.desc, t1))
                    stack_buf[0..pos]
                else blk_hb: {
                    const heap_buf = try self.docAllocator().alloc(u8, (t0.len + t1.len) * 2 + 8);
                    pos = 0;
                    std.debug.assert(Tuples.appendTextKey(heap_buf, &pos, s0.desc, t0) and Tuples.appendTextKey(heap_buf, &pos, s1.desc, t1));
                    break :blk_hb heap_buf[0..pos];
                };
                try self.charge(1 + key_slice.len);
                const bucket = state.terms.get(key_slice) orelse blk_nb: {
                    const owned = try key_alloc.dupe(u8, key_slice);
                    errdefer if (bounded and self.transient_allocator != null) key_alloc.free(owned);
                    const created = try self.newBucket(state.request, .{ .tuple = owned });
                    try state.terms.put(self.allocator, owned, created);
                    state.comp_worst_key = null;
                    break :blk_nb created;
                };
                bucket.docs = std.math.add(u64, bucket.docs, cnt) catch return error.NumericOverflow;
                bucket.values = std.math.add(u64, bucket.values, cnt) catch return error.NumericOverflow;
                emitted += 1;
                if (cap_emit) |lim| if (emitted >= lim) return;
            }
        }
    }

    fn flushFastStates(self: *Context, states: []State, keep_sorted_terms: bool) anyerror!void {
        for (states) |*state| {
            const can_keep = keep_sorted_terms and state.request.kind == .terms and state.request.children.len == 0 and state.terms.count() == 0;
            if (state.sorted_term_runs.items.len != 0 and !can_keep) {
                try self.flushSortedTermRunsToMap(state);
            }
            if (state.ord_counts_seg != null and !can_keep) {
                try self.flushOrdCounts(state);
            }
            if (state.hist_range_len != 0 or state.hist_counts.count() != 0) try self.flushHistCounts(state);
            if (state.card_ord_seg != null) try self.flushCardOrdBits(state);
            if (state.comp_counts_seg != null) try self.flushCompCounts(state);
        }
    }

    pub fn visitScoredBlock(self: *Context, segment: usize, block: @import("../query/execute/stream.zig").Block) !void {
        var live = block.live;
        if (live == 0) return;
        const seg = &self.reader.segments[segment];
        const want_score = self.needsScore();
        var storage: [@import("../query/execute/stream.zig").capacity]f32 = undefined;
        const scores = if (want_score) (block.values orelse if (block.score_batch_fn) |batch| prepared: {
            try batch(block.score_context, live, storage[0..block.docs.len]);
            break :prepared storage[0..block.docs.len];
        } else null) else null;

        var borrowed_lw = execution_mod.borrowLocalWork(execution_mod.borrowCurrent());
        const prev_lw = self.local_work;
        if (borrowed_lw) |*lw| self.local_work = lw;
        defer {
            if (borrowed_lw) |*lw| lw.finish();
            self.local_work = prev_lw;
        }

        // Fast 128-doc block-streaming loops for single-root leaf aggregations (`ZS-449`):
        // eliminates per-doc dispatch, arena resets, per-doc TLS charges, and `*BucketState` HashMap churn.
        if (self.discover_depth == null and !want_score and self.states.len == 1) {
            const state = &self.states[0];
            if (state.request.children.len == 0 and state.values.source == null and state.values.program == null) {
                self.segment_ord = segment;
                self.seg_cache.ensureSegment(self.allocator, segment, self.reader.schema.numFields());
                const fid = state.request.field;
                const live_count: usize = @popCount(live);
                switch (state.request.kind) {
                    .histogram => {
                        if (try self.seg_cache.numeric(seg, fid)) |cached| {
                            if (cached.scalar) |scalar| {
                                const hist = state.values.histogram.?;
                                try self.charge(live_count * 2);
                                if (live_count * 2 > state.histogram_limit -| state.histogram_work) return error.QueryTooComplex;
                                state.histogram_work += live_count * 2;
                                state.matched += live_count;
                                const cal_fast = hist.options.interval == .calendar and hist.options.interval.calendar.zone == null;
                                const sign_bit: u64 = @as(u64, 1) << 63;
                                var mask = live;
                                while (mask != 0) {
                                    const bi: usize = @intCast(@ctz(mask));
                                    mask &= mask - 1;
                                    const doc = block.docs[bi];
                                    const val = try scalar.value(doc);
                                    if (!typed_mod.validNumericEncoding(state.metric.kind, val)) return error.CorruptFile;
                                    if (hist.options.hard_bounds) |bounds| if (val < bounds.min or val > bounds.max) continue;
                                    if (cal_fast) {
                                        var hit = false;
                                        for (state.hist_range_cache[0..state.hist_range_len]) |*entry| {
                                            if (val >= entry.lo_enc and val <= entry.hi_enc) {
                                                entry.count += 1;
                                                hit = true;
                                                break;
                                            }
                                        }
                                        if (hit) continue;
                                        const hidx = try hist.bucketIndex(val);
                                        if (state.numbers.count() == 0 and state.hist_counts.count() == 0 and state.hist_range_len < state.hist_range_cache.len) {
                                            if (state.hist_range_len >= hist.options.max_buckets) return error.QueryTooComplex;
                                            const cal = hist.options.interval.calendar;
                                            const lo_us = try cal.key(hidx);
                                            const hi_us = try cal.key(hidx + 1);
                                            const lo_i64: i64 = @intCast(@max(lo_us, @as(i128, std.math.minInt(i64))));
                                            const hi_i64: i64 = @intCast(@min(hi_us - 1, @as(i128, std.math.maxInt(i64))));
                                            state.hist_range_cache[state.hist_range_len] = .{
                                                .lo_enc = @as(u64, @bitCast(lo_i64)) ^ sign_bit,
                                                .hi_enc = @as(u64, @bitCast(hi_i64)) ^ sign_bit,
                                                .hidx = hidx,
                                                .count = 1,
                                            };
                                            state.hist_range_len += 1;
                                            continue;
                                        }
                                        if (state.numbers.count() != 0) {
                                            if (state.numbers.get(hidx)) |existing| {
                                                existing.docs = std.math.add(u64, existing.docs, 1) catch return error.NumericOverflow;
                                                existing.values = std.math.add(u64, existing.values, 1) catch return error.NumericOverflow;
                                                continue;
                                            }
                                        }
                                        const gop = try state.hist_counts.getOrPut(self.allocator, hidx);
                                        if (!gop.found_existing) {
                                            if (state.hist_range_len + state.hist_counts.count() + state.numbers.count() > hist.options.max_buckets) {
                                                _ = state.hist_counts.remove(hidx);
                                                return error.QueryTooComplex;
                                            }
                                            gop.value_ptr.* = 1;
                                        } else {
                                            gop.value_ptr.* += 1;
                                        }
                                        continue;
                                    }
                                    const hidx = try hist.bucketIndex(val);
                                    if (state.numbers.count() != 0) {
                                        if (state.numbers.get(hidx)) |existing| {
                                            existing.docs = std.math.add(u64, existing.docs, 1) catch return error.NumericOverflow;
                                            existing.values = std.math.add(u64, existing.values, 1) catch return error.NumericOverflow;
                                            continue;
                                        }
                                    }
                                    const gop = try state.hist_counts.getOrPut(self.allocator, hidx);
                                    if (!gop.found_existing) {
                                        if (state.hist_counts.count() + state.numbers.count() > hist.options.max_buckets) {
                                            _ = state.hist_counts.remove(hidx);
                                            return error.QueryTooComplex;
                                        }
                                        gop.value_ptr.* = 1;
                                    } else {
                                        gop.value_ptr.* += 1;
                                    }
                                }
                                return;
                            }
                        }
                    },
                    .stats => {
                        if (try self.seg_cache.numeric(seg, fid)) |cached| {
                            if (cached.scalar) |scalar| {
                                try self.charge(live_count * 2);
                                state.matched += live_count;
                                var mask = live;
                                while (mask != 0) {
                                    const bi: usize = @intCast(@ctz(mask));
                                    mask &= mask - 1;
                                    const val = try scalar.value(block.docs[bi]);
                                    if (!typed_mod.validNumericEncoding(state.metric.kind, val)) return error.CorruptFile;
                                    try state.metric.document(true);
                                    try state.metric.value(val);
                                }
                                return;
                            }
                        }
                    },
                    .percentiles => {
                        if (try self.seg_cache.numeric(seg, fid)) |cached| {
                            if (cached.scalar) |scalar| {
                                try self.charge(live_count * 2);
                                state.matched += live_count;
                                var mask = live;
                                while (mask != 0) {
                                    const bi: usize = @intCast(@ctz(mask));
                                    mask &= mask - 1;
                                    const val = try scalar.value(block.docs[bi]);
                                    if (!typed_mod.validNumericEncoding(state.metric.kind, val)) return error.CorruptFile;
                                    try state.percentiles.?.addValidatedEncoding(self.allocator, val, self);
                                }
                                return;
                            }
                        }
                    },
                    .terms => {
                        if (try self.seg_cache.stringField(seg, fid)) |column| {
                            const ord_limit: usize = 65_536;
                            if (state.ord_counts_seg != segment) {
                                if (state.ord_counts_seg != null) {
                                    const keep_sorted = state.request.children.len == 0 and state.terms.count() == 0;
                                    if (!keep_sorted or !(try self.flushOrdCountsToSortedRun(state))) {
                                        try self.flushSortedTermRunsToMap(state);
                                        try self.flushOrdCounts(state);
                                    }
                                }
                                if (column.count != 0 and column.count <= ord_limit and column.count * @sizeOf(u64) <= self.options.max_bytes / 8) {
                                    if (state.ord_counts.len < column.count) {
                                        if (self.allocator.alloc(u64, column.count)) |buf| {
                                            @memset(buf, 0);
                                            state.ord_counts = buf;
                                        } else |_| {
                                            state.ord_counts = &.{};
                                        }
                                    } else {
                                        @memset(state.ord_counts[0..column.count], 0);
                                    }
                                    if (state.ord_counts.len >= column.count) state.ord_counts_seg = segment;
                                }
                            }
                            if (state.ord_counts_seg == segment) {
                                try self.charge(live_count * 2);
                                var mask = live;
                                while (mask != 0) {
                                    const bi: usize = @intCast(@ctz(mask));
                                    mask &= mask - 1;
                                    const doc = block.docs[bi];
                                    const ords = try column.ordinalsFor(doc);
                                    const n = ords.len();
                                    if (n == 1) {
                                        state.matched += 1;
                                        const ord = try ords.at(0);
                                        if (ord >= column.count) return error.CorruptFile;
                                        state.ord_counts[ord] += 1;
                                    } else if (n == 0) {
                                        state.matched += 1;
                                        state.missing += 1;
                                    } else {
                                        try self.flushSortedTermRunsToMap(state);
                                        try self.flushOrdCounts(state);
                                        try self.visitDocument(segment, doc);
                                        state.ord_counts_seg = segment;
                                    }
                                }
                                return;
                            }
                        }
                    },
                    .cardinality => |copt| {
                        if (copt.mode == .hll and !copt.missing_bucket) {
                            if (try self.seg_cache.stringField(seg, fid)) |column| {
                                const ord_limit: usize = 65_536;
                                const words = (column.count + 63) >> 6;
                                if (state.card_ord_seg != segment) {
                                    if (state.card_ord_seg != null) try self.flushCardOrdBits(state);
                                    if (column.count != 0 and column.count <= ord_limit and words * @sizeOf(u64) <= self.options.max_bytes / 8) {
                                        if (state.card_ord_bits.len < words) {
                                            if (self.allocator.alloc(u64, words)) |buf| {
                                                @memset(buf, 0);
                                                state.card_ord_bits = buf;
                                            } else |_| {
                                                state.card_ord_bits = &.{};
                                            }
                                        } else {
                                            @memset(state.card_ord_bits[0..words], 0);
                                        }
                                        if (state.card_ord_bits.len >= words) state.card_ord_seg = segment;
                                    }
                                }
                                if (state.card_ord_seg == segment) {
                                    try self.charge(live_count * 2);
                                    var mask = live;
                                    while (mask != 0) {
                                        const bi: usize = @intCast(@ctz(mask));
                                        mask &= mask - 1;
                                        const doc = block.docs[bi];
                                        const ords = try column.ordinalsFor(doc);
                                        const n = ords.len();
                                        state.matched += 1;
                                        if (n == 0) {
                                            state.missing += 1;
                                        } else {
                                            for (0..n) |i| {
                                                const ord = try ords.at(i);
                                                if (ord >= column.count) return error.CorruptFile;
                                                state.card_ord_bits[ord >> 6] |= (@as(u64, 1) << @intCast(ord & 63));
                                            }
                                        }
                                    }
                                    return;
                                }
                            }
                        }
                    },
                    .composite => |copts| {
                        if (state.page_key_set == null and copts.after == null and copts.after_by_parent.len == 0 and copts.sources.len == 2) {
                            const s0 = copts.sources[0];
                            const s1 = copts.sources[1];
                            if (s0.json == null and s0.spatial == null and s0.transform == .terms and !s0.missing_bucket and
                                s1.json == null and s1.spatial == null and s1.transform == .terms and !s1.missing_bucket)
                            {
                                if (try self.seg_cache.stringField(seg, s0.field)) |c0| {
                                    if (try self.seg_cache.stringField(seg, s1.field)) |c1| {
                                        const prod = std.math.mul(usize, c0.count, c1.count) catch 0;
                                        if (prod != 0 and prod <= 65_536 and prod * @sizeOf(u64) <= self.options.max_bytes / 8) {
                                            if (state.comp_counts_seg != segment) {
                                                if (state.comp_counts_seg != null) try self.flushCompCounts(state);
                                                if (state.comp_counts.len < prod) {
                                                    if (self.allocator.alloc(u64, prod)) |buf| {
                                                        @memset(buf, 0);
                                                        state.comp_counts = buf;
                                                    } else |_| {
                                                        state.comp_counts = &.{};
                                                    }
                                                } else {
                                                    @memset(state.comp_counts[0..prod], 0);
                                                }
                                                if (state.comp_counts.len >= prod) {
                                                    state.comp_counts_seg = segment;
                                                    state.comp_c1_count = c1.count;
                                                }
                                            }
                                            if (state.comp_counts_seg == segment) {
                                                try self.charge(live_count * 2);
                                                var mask = live;
                                                while (mask != 0) {
                                                    const bi: usize = @intCast(@ctz(mask));
                                                    mask &= mask - 1;
                                                    const doc = block.docs[bi];
                                                    const r0 = try c0.ordinalsFor(doc);
                                                    const r1 = try c1.ordinalsFor(doc);
                                                    const n0 = r0.len();
                                                    const n1 = r1.len();
                                                    if (n0 == 1 and n1 == 1) {
                                                        state.matched += 1;
                                                        const o0 = try r0.at(0);
                                                        const o1 = try r1.at(0);
                                                        if (o0 >= c0.count or o1 >= c1.count) return error.CorruptFile;
                                                        state.comp_counts[@as(usize, o0) * c1.count + @as(usize, o1)] += 1;
                                                    } else if (n0 == 0 or n1 == 0) {
                                                        state.matched += 1;
                                                        state.missing += 1;
                                                    } else {
                                                        try self.flushCompCounts(state);
                                                        try self.visitDocument(segment, doc);
                                                        state.comp_counts_seg = segment;
                                                        state.comp_c1_count = c1.count;
                                                    }
                                                }
                                                return;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    },
                    else => {},
                }
            }
        }

        // Flush any buffered single-root fast state before entering per-doc fallback
        // so `max_buckets` counts across segments never double-count overlapping keys (`ZS-452`).
        if (self.states.len == 1) {
            const st0 = &self.states[0];
            if (st0.hist_range_len != 0 or st0.hist_counts.count() != 0 or st0.ord_counts_seg != null or st0.sorted_term_runs.items.len != 0 or st0.card_ord_seg != null or st0.comp_counts_seg != null) {
                try self.flushFastStates(self.states, false);
            }
        }

        while (live != 0) {
            const bi: usize = @intCast(@ctz(live));
            live &= live - 1;
            const doc = block.docs[bi];
            if (want_score) {
                const s = if (scores) |batch_scores| batch_scores[bi] else try block.score(bi);
                try self.visitScored(segment, doc, s);
            } else {
                try self.visit(segment, doc);
            }
        }
    }

    fn visitDocument(self: *Context, segment: usize, doc: u32) !void {
        if (self.needs_doc_scratch) {
            if (self.doc_scratch) |ds| _ = ds.reset(.retain_capacity);
        }
        self.segment_ord = segment;
        self.seg_cache.ensureSegment(self.allocator, segment, self.reader.schema.numFields());
        self.next_serial = std.math.add(u64, self.next_serial, 1) catch return error.NumericOverflow;
        self.serial = self.next_serial;
        try self.collect(self.states, &self.reader.segments[segment], doc);
    }
    fn collect(self: *Context, states: []State, segment: *Segment, doc: u32) anyerror!void {
        for (states) |*state| {
            if (self.discover_depth) |depth| {
                const current = state.depth;
                if (current > depth) continue;
                if (current == depth and state.request.kind == .composite) {
                    const discovery = state.discovery orelse blk_d: {
                        const options = state.request.kind.composite;
                        const scope = Tuples.parentScope(state.request.name, options.sources, self.plan.query_hash, state.parent);
                        const d = self.discoveries.get(scope) orelse blk: {
                            const created = try self.allocator.create(CompositeDiscovery);
                            created.* = .{ .context = self, .request = state.request, .sources = state.values.tuples.?, .allocator = self.transient_allocator.? };
                            errdefer created.deinit();
                            var cursor = options.after;
                            for (options.after_by_parent) |candidate| {
                                try self.charge(1);
                                if (state.parent != null and std.mem.eql(u8, &candidate.parent.?, &state.parent.?)) {
                                    cursor = candidate;
                                    break;
                                }
                            }
                            if (cursor) |value| {
                                created.after = try created.allocator.alloc(u8, value.key_hex.len / 2);
                                _ = std.fmt.hexToBytes(created.after.?, value.key_hex) catch return error.InvalidCursor;
                            }
                            try self.discoveries.put(self.allocator, scope, created);
                            break :blk created;
                        };
                        state.discovery = d;
                        break :blk_d d;
                    };
                    try discovery.visit(self.segment_ord, doc);
                    continue;
                }
                if (state.request.kind == .stats or state.request.kind == .scripted_metric or state.request.kind == .cardinality or state.request.kind == .percentiles or state.request.kind == .top_hits) continue;
            }
            const prior_parent = self.parent;
            self.parent = state.parent;
            defer self.parent = prior_parent;
            try self.charge(1);
            state.matched += 1;
            if (state.scripted_metric) |*collector| {
                if (try collector.collect(self.docAllocator(), segment, doc, self)) state.missing += 1;
                continue;
            }
            if (state.top_hits) |*collector| {
                try self.charge(collector.options().sorts.len + std.math.log2_int_ceil(usize, @max(try collector.options().capacity(), 1)));
                try collector.collectSegment(self.allocator, self.docAllocator(), &self.reader.schema, segment, self.segment_ord, doc, self.score, self);
                continue;
            }
            if (state.request.kind == .filters) {
                const masks = self.plan.filter_masks.get(state.request) orelse return error.InvalidQuery;
                for (state.fixed, masks) |bucket, bits| {
                    try self.charge(1);
                    if (presence_mod.bit(bits[self.segment_ord], doc)) try self.bucketDocument(bucket, segment, doc);
                }
                continue;
            }
            if (state.request.kind == .nested) {
                const nplan = state.values.nested.?;
                const sa = self.docAllocator();
                const nfid = state.request.field;
                const saved_scope = self.active_json_scope;
                const saved_serial = self.serial;
                defer {
                    self.active_json_scope = saved_scope;
                    self.serial = saved_serial;
                }
                var any_matched = false;
                if (saved_scope != null and saved_scope.?.field == nfid) {
                    const parent_scope = saved_scope.?;
                    var matches: std.ArrayList(json_nested_mod.MatchedScope) = .empty;
                    if (state.nested_evaluator) |*eval| {
                        try eval.collectMatchesInSlice(sa, parent_scope.bytes, parent_scope.start, parent_scope.end, parent_scope.row_index, &matches);
                    } else {
                        try json_nested_mod.collectAllScopesInSlice(sa, parent_scope.bytes, parent_scope.start, parent_scope.end, nplan.encoded_path, parent_scope.row_index, &matches);
                    }
                    for (matches.items) |m| {
                        any_matched = true;
                        self.next_serial = std.math.add(u64, self.next_serial, 1) catch return error.NumericOverflow;
                        self.serial = self.next_serial;
                        self.active_json_scope = .{ .field = nfid, .row_index = parent_scope.row_index, .bytes = parent_scope.bytes, .start = m.event_start, .end = m.event_end };
                        try self.bucketDocument(state.fixed[0], segment, doc);
                    }
                } else {
                    const row = try segment.jsonRow(nfid, doc, nplan.options);
                    for (0..row.len()) |ri| {
                        const ev = try row.events(sa, ri);
                        const row_bytes = ev.bytesSlice();
                        try self.charge(1 + row_bytes.len);
                        var matches: std.ArrayList(json_nested_mod.MatchedScope) = .empty;
                        if (state.nested_evaluator) |*eval| {
                            try eval.collectMatches(sa, ev, @intCast(ri), &matches);
                        } else {
                            try json_nested_mod.collectAllScopes(sa, ev, nplan.encoded_path, @intCast(ri), &matches);
                        }
                        for (matches.items) |m| {
                            any_matched = true;
                            self.next_serial = std.math.add(u64, self.next_serial, 1) catch return error.NumericOverflow;
                            self.serial = self.next_serial;
                            self.active_json_scope = .{ .field = nfid, .row_index = @intCast(ri), .bytes = row_bytes, .start = m.event_start, .end = m.event_end };
                            try self.bucketDocument(state.fixed[0], segment, doc);
                        }
                    }
                }
                if (!any_matched) state.missing += 1;
                continue;
            }
            const fid = state.request.field;
            if (state.cardinality) |*collector| {
                var stack_buf: [512]u8 = undefined;
                var stack_keys: [1][]const u8 = undefined;
                const rows = try state.values.tuples.?.documentFast(self.docAllocator(), &stack_buf, &stack_keys, segment, doc, self);
                if (rows.missing) state.missing += 1;
                for (rows.keys) |key| try collector.add(self.allocator, key, self);
                continue;
            }
            if (state.request.kind == .multi_terms or state.request.kind == .composite) {
                var stack_buf: [512]u8 = undefined;
                var stack_keys: [1][]const u8 = undefined;
                const rows = try state.values.tuples.?.documentFast(self.docAllocator(), &stack_buf, &stack_keys, segment, doc, self);
                if (rows.missing) state.missing += 1;
                for (rows.keys) |key| {
                    if (state.page_key_set) |*pks| {
                        try self.charge(1 + key.len);
                        if (!pks.contains(key)) continue;
                    }
                    if (self.isBoundedLeafComposite(state)) {
                        const cap_lim = std.math.add(usize, state.request.kind.composite.size, 1) catch return error.QueryTooComplex;
                        const key_alloc = self.transient_allocator orelse self.allocator;
                        const bucket = state.terms.get(key) orelse blk_bc: {
                            if (state.terms.count() >= cap_lim) {
                                const worst_k = state.comp_worst_key orelse blk_wk: {
                                    var wk: ?[]const u8 = null;
                                    var kit = state.terms.keyIterator();
                                    while (kit.next()) |kp| {
                                        if (wk == null or std.mem.lessThan(u8, wk.?, kp.*)) wk = kp.*;
                                    }
                                    state.comp_worst_key = wk;
                                    break :blk_wk wk.?;
                                };
                                try self.charge(1 + @min(key.len, worst_k.len));
                                if (!std.mem.lessThan(u8, key, worst_k)) continue;
                                const removed = state.terms.fetchRemove(worst_k).?;
                                if (self.transient_allocator != null) key_alloc.free(removed.key);
                                const reused = removed.value;
                                const owned = try key_alloc.dupe(u8, key);
                                errdefer if (self.transient_allocator != null) key_alloc.free(owned);
                                reused.* = .{ .key = .{ .tuple = owned }, .children = &.{} };
                                try state.terms.put(self.allocator, owned, reused);
                                state.comp_worst_key = null;
                                break :blk_bc reused;
                            }
                            const owned = try key_alloc.dupe(u8, key);
                            errdefer if (self.transient_allocator != null) key_alloc.free(owned);
                            const created = try self.newBucket(state.request, .{ .tuple = owned });
                            try state.terms.put(self.allocator, owned, created);
                            state.comp_worst_key = null;
                            break :blk_bc created;
                        };
                        try self.bucketDocument(bucket, segment, doc);
                        continue;
                    }
                    const bucket = state.terms.get(key) orelse blk: {
                        const owned = try self.allocator.dupe(u8, key);
                        const created = try self.newBucket(state.request, .{ .tuple = owned });
                        try state.terms.put(self.allocator, owned, created);
                        break :blk created;
                    };
                    try self.bucketDocument(bucket, segment, doc);
                }
                continue;
            }
            if (state.request.json != null or state.request.spatial != null) {
                var it = try state.values.source.?.iterator(self.docAllocator(), segment, doc, self);
                var present = false;
                while (try it.next(self)) |value| {
                    if (value == .text) {
                        present = true;
                        try self.textValue(state, segment, doc, value.text);
                    } else {
                        const n = value.numeric;
                        if (!present) {
                            if (state.request.kind == .stats) try state.metric.document(true);
                            if (state.request.kind == .histogram) try state.chargeHistogram();
                            present = true;
                        }
                        try self.numericValue(state, segment, doc, n);
                    }
                }
                if (!present) {
                    state.missing += 1;
                    if (state.request.kind == .stats) try state.metric.document(false);
                    if (state.request.kind == .histogram) try state.chargeHistogram();
                }
                continue;
            }
            if (state.request.kind == .terms or state.request.kind == .facet) {
                if (state.request.kind == .terms and self.parent == null) {
                    if (try self.seg_cache.stringField(segment, fid)) |column| {
                        const ord_limit: usize = 65_536;
                        if (state.ord_seg != self.segment_ord) {
                            state.ord_seg = self.segment_ord;
                            if (column.count <= ord_limit and column.count * @sizeOf(?*BucketState) <= self.options.max_bytes / 8) {
                                if (state.ord_buckets.len >= column.count) {
                                    @memset(state.ord_buckets[0..column.count], null);
                                } else if (self.allocator.alloc(?*BucketState, column.count)) |buf| {
                                    @memset(buf, null);
                                    state.ord_buckets = buf;
                                } else |_| {
                                    state.ord_buckets = &.{};
                                }
                            } else {
                                state.ord_buckets = &.{};
                            }
                        }
                        if (state.ord_buckets.len >= column.count and column.count != 0) {
                            const ords = try column.ordinalsFor(doc);
                            if (ords.len() == 0) state.missing += 1;
                            for (0..ords.len()) |i| {
                                const ord = try ords.at(i);
                                if (ord >= column.count) return error.CorruptFile;
                                if (state.ord_buckets[ord]) |bucket| {
                                    try self.charge(1 + bucket.key.term.len);
                                    try self.bucketDocument(bucket, segment, doc);
                                } else {
                                    var term_buf: [512]u8 = undefined;
                                    const term: []const u8 = if (column.paged != null) blk_ob: {
                                        const tlen = try column.termLen(ord);
                                        if (tlen <= term_buf.len) break :blk_ob try column.readTermInto(ord, &term_buf);
                                        break :blk_ob try column.term(self.docAllocator(), ord);
                                    } else try column.term(self.docAllocator(), ord);
                                    try self.charge(1 + term.len);
                                    const bucket = state.terms.get(term) orelse blk: {
                                        const owned = try self.allocator.dupe(u8, term);
                                        const created = try self.newBucket(state.request, .{ .term = owned });
                                        try state.terms.put(self.allocator, owned, created);
                                        break :blk created;
                                    };
                                    state.ord_buckets[ord] = bucket;
                                    try self.bucketDocument(bucket, segment, doc);
                                }
                            }
                            continue;
                        }
                    }
                }
                const ords = try segment.stringRow(fid, doc);
                if (ords.len() == 0) state.missing += 1;
                const is_paged = switch (ords) {
                    .strings => |v| v.field.paged != null,
                    .overlay => |v| v.paged != null,
                    else => false,
                };
                var row_term_buf: [512]u8 = undefined;
                for (0..ords.len()) |i| {
                    const txt: []const u8 = if (is_paged) blk_rt: {
                        const tlen = try ords.byteLen(i);
                        if (tlen <= row_term_buf.len) break :blk_rt try ords.readInto(i, &row_term_buf);
                        break :blk_rt try ords.at(self.docAllocator(), i);
                    } else try ords.at(self.docAllocator(), i);
                    try self.textValue(state, segment, doc, txt);
                }
                continue;
            }
            if (state.values.program) |program| {
                var inputs: [64]?f128 = undefined;
                _ = try script_metric.readInputs(self.docAllocator(), segment, doc, state.values.inputs.?, inputs[0..program.inputCount()], self);
                const value = try program.run(inputs[0..program.inputCount()], self);
                try state.metric.document(value != null);
                if (value) |number| {
                    const narrowed: f64 = @floatCast(number);
                    if (!std.math.isFinite(narrowed)) return error.ScriptNumericOverflow;
                    try state.metric.value(float_mod.encode(narrowed));
                } else state.missing += 1;
                continue;
            }
            if (try self.seg_cache.numeric(segment, fid)) |cached| {
                if (cached.scalar) |scalar| {
                    if (state.request.kind == .stats) try state.metric.document(true);
                    if (state.request.kind == .histogram) try state.chargeHistogram();
                    try self.numericValue(state, segment, doc, try scalar.value(doc));
                    continue;
                }
                const row = try cached.cursor.row(doc);
                const present = row.len() != 0;
                if (!present) state.missing += 1;
                if (state.request.kind == .stats) try state.metric.document(present);
                if (state.request.kind == .histogram) try state.chargeHistogram();
                if (!present) continue;
                for (0..row.len()) |i| try self.numericValue(state, segment, doc, try row.at(i));
                continue;
            }
            const present = try segment.present(fid, doc);
            if (!present) state.missing += 1;
            if (state.request.kind == .stats) try state.metric.document(present);
            if (state.request.kind == .histogram) try state.chargeHistogram();
            if (!present) continue;
            const row = try segment.numericRow(fid, doc);
            if (row.len() == 0) return error.CorruptFile;
            for (0..row.len()) |i| try self.numericValue(state, segment, doc, try row.at(i));
        }
    }
    fn textValue(self: *Context, state: *State, segment: *Segment, doc: u32, term: []const u8) anyerror!void {
        try self.charge(1 + term.len);
        const key = if (state.request.kind == .facet) (try facetKey(term, state.request.kind.facet)) orelse return else term;
        const bucket = state.terms.get(key) orelse blk: {
            const owned = try self.allocator.dupe(u8, key);
            const created = try self.newBucket(state.request, .{ .term = owned });
            try state.terms.put(self.allocator, owned, created);
            break :blk created;
        };
        try self.bucketDocument(bucket, segment, doc);
    }
    fn numericValue(self: *Context, state: *State, segment: *Segment, doc: u32, value: u64) anyerror!void {
        try self.charge(1);
        if (!typed_mod.validNumericEncoding(state.metric.kind, value)) return error.CorruptFile;
        switch (state.request.kind) {
            .stats => try state.metric.value(value),
            .percentiles => try state.percentiles.?.addValidatedEncoding(self.allocator, value, self),
            .ranges => {
                const Visitor = struct {
                    context: *Context,
                    state: *State,
                    segment: *Segment,
                    doc: u32,
                    pub fn chargeRange(visitor: *const @This()) !void {
                        try visitor.context.charge(1);
                    }
                    pub fn acceptRange(visitor: *const @This(), index: usize) anyerror!void {
                        try visitor.context.bucketDocument(visitor.state.fixed[index], visitor.segment, visitor.doc);
                    }
                };
                const visitor = Visitor{ .context = self, .state = state, .segment = segment, .doc = doc };
                try state.values.range_plan.?.visit(value, &visitor);
            },
            .histogram => {
                const hist = state.values.histogram.?;
                try state.chargeHistogram();
                if (hist.options.hard_bounds) |bounds| if (value < bounds.min or value > bounds.max) return;
                const index = try hist.bucketIndex(value);
                const bucket = state.numbers.get(index) orelse blk: {
                    if (state.numbers.count() >= hist.options.max_buckets) return error.QueryTooComplex;
                    const key = try hist.key(index);
                    const created = try self.newBucket(state.request, .{ .histogram = key });
                    try state.numbers.put(self.allocator, index, created);
                    break :blk created;
                };
                try self.bucketDocument(bucket, segment, doc);
            },
            else => unreachable,
        }
    }
    // Only internal states from disjoint segments, with identical request pointers, enter here.
    fn reduce(self: *Context, target: []State, source: []State) anyerror!void {
        if (target.len != source.len) return error.InvalidQuery;
        for (target, source) |*left, *right| {
            const prior_parent = self.parent;
            self.parent = left.parent;
            defer self.parent = prior_parent;
            try self.charge(1);
            if (left.request != right.request) return error.InvalidQuery;
            const left_matched_before = left.matched;
            left.matched = std.math.add(u64, left.matched, right.matched) catch return error.NumericOverflow;
            left.missing = std.math.add(u64, left.missing, right.missing) catch return error.NumericOverflow;
            switch (left.request.kind) {
                .scripted_metric => {
                    if (right.matched == 0) {} else if (left_matched_before == 0) {
                        left.scripted_metric.?.values = right.scripted_metric.?.values;
                    } else {
                        try left.scripted_metric.?.merge(&right.scripted_metric.?, self);
                    }
                },
                .cardinality => try left.cardinality.?.merge(self.allocator, &right.cardinality.?, self),
                .stats => try left.metric.merge(&right.metric),
                .percentiles => try left.percentiles.?.mergeWithBudget(self.allocator, &right.percentiles.?, self),
                .top_hits => {
                    try self.charge(right.top_hits.?.heap.count() * (left.request.kind.top_hits.sorts.len + 14));
                    // The source is scratch state and is consumed exactly once.
                    try left.top_hits.?.merge(self.allocator, &right.top_hits.?, self);
                },
                .ranges, .filters, .nested => for (left.fixed, right.fixed) |dst, src| try self.reduceBucket(dst, src),
                .terms, .facet, .multi_terms, .composite => {
                    var it = right.terms.iterator();
                    while (it.next()) |entry| {
                        try self.charge(entry.key_ptr.*.len);
                        const dst = left.terms.get(entry.key_ptr.*) orelse blk: {
                            const key = try self.allocator.dupe(u8, entry.key_ptr.*);
                            const bucket = try self.newBucket(left.request, if (entry.value_ptr.*.key == .tuple) .{ .tuple = key } else .{ .term = key });
                            try left.terms.put(self.allocator, key, bucket);
                            break :blk bucket;
                        };
                        try self.reduceBucket(dst, entry.value_ptr.*);
                    }
                },
                .histogram => {
                    var numbers = right.numbers.iterator();
                    while (numbers.next()) |entry| {
                        const dst = left.numbers.get(entry.key_ptr.*) orelse blk: {
                            if (left.numbers.count() >= left.values.histogram.?.options.max_buckets) return error.QueryTooComplex;
                            const bucket = try self.newBucket(left.request, entry.value_ptr.*.key);
                            try left.numbers.put(self.allocator, entry.key_ptr.*, bucket);
                            break :blk bucket;
                        };
                        try self.reduceBucket(dst, entry.value_ptr.*);
                    }
                },
            }
        }
    }
    /// Consume one isolated collector after its segment or joined worker has
    /// stopped. Its arena stays alive for the reduction; no mutable state from
    /// the partial remains addressable after a successful transfer.
    fn mergePartial(self: *Context, partial: *Context) anyerror!void {
        try partial.flushFastStates(partial.states, false);
        try self.chargeLocal(partial.work);
        self.nodes += partial.nodes;
        self.buckets += partial.buckets;
        try self.reduce(self.states, partial.states);
        partial.work = 0;
        partial.nodes = 0;
        partial.buckets = 0;
        partial.states = &.{};
    }
    fn reduceBucket(self: *Context, target: *BucketState, source: *const BucketState) anyerror!void {
        try self.charge(1);
        target.docs = std.math.add(u64, target.docs, source.docs) catch return error.NumericOverflow;
        target.values = std.math.add(u64, target.values, source.values) catch return error.NumericOverflow;
        try self.reduce(target.children, source.children);
    }
    fn finish(self: *Context, states: []State) anyerror![]const Output {
        try self.flushFastStates(states, false);
        const output = try self.allocator.alloc(Output, states.len);
        for (output, states) |*result, *state| {
            const prior_parent = self.parent;
            self.parent = state.parent;
            defer self.parent = prior_parent;
            try self.charge(1);
            result.* = .{ .name = try self.allocator.dupe(u8, state.request.name), .matched_docs = state.matched, .missing_docs = state.missing };
            switch (state.request.kind) {
                .scripted_metric => {
                    result.scripted_metric = try state.scripted_metric.?.finish(self.allocator, self);
                    continue;
                },
                .cardinality => {
                    try self.charge(state.cardinality.?.registers.len);
                    result.cardinality = try state.cardinality.?.count();
                    result.cardinality_approximate = state.request.kind.cardinality.mode == .hll;
                    continue;
                },
                .stats => {
                    result.stats = try state.metric.finish();
                    continue;
                },
                .percentiles => {
                    result.percentiles = try Partial.finishStatePercentiles(self.allocator, state, self);
                    result.value_count = state.percentiles.?.count();
                    result.percentiles_approximate = state.request.kind.percentiles.mode == .tdigest;
                    continue;
                },
                .top_hits => {
                    try self.charge(state.top_hits.?.heap.count() * (state.request.kind.top_hits.fields.len + state.request.kind.top_hits.projections.len + 1));
                    result.top_hits = try state.top_hits.?.finish(self.allocator, self.transient_allocator orelse self.allocator, self.reader, self);
                    result.snapshot = self.reader.snapshot_hash;
                    continue;
                },
                else => {},
            }
            var selected: []*BucketState = undefined;
            switch (state.request.kind) {
                .multi_terms, .composite => |options| {
                    if (self.options.streaming_composite and state.request.kind == .composite) result.other_docs_exact = false;
                    selected = try self.allocator.alloc(*BucketState, state.terms.count());
                    var iterator = state.terms.valueIterator();
                    var count: usize = 0;
                    while (iterator.next()) |bucket| : (count += 1) selected[count] = bucket.*;
                    try selection_mod.sortBy(*BucketState, selected, .{ .budget = self, .order = options.order }, struct {
                        fn less(context: anytype, lhs: *BucketState, rhs: *BucketState) !bool {
                            try context.budget.charge(1);
                            if (context.order == .count_desc and lhs.docs != rhs.docs) return lhs.docs > rhs.docs;
                            try context.budget.charge(@min(lhs.key.tuple.len, rhs.key.tuple.len));
                            return std.mem.lessThan(u8, lhs.key.tuple, rhs.key.tuple);
                        }
                    }.less);
                    selected = try Partial.sliceComposite(
                        *BucketState,
                        self.allocator,
                        selected,
                        state.request,
                        options,
                        state.parent,
                        self.plan.query_hash,
                        self.reader.snapshot_hash,
                        result,
                        &self.cursor_usage,
                        self,
                    );
                },
                .terms, .facet => {
                    const options = if (state.request.kind == .terms) state.request.kind.terms else state.request.kind.facet.terms;
                    selected = try self.allocator.alloc(*BucketState, state.terms.count());
                    var iterator = state.terms.valueIterator();
                    var i: usize = 0;
                    while (iterator.next()) |bucket| : (i += 1) selected[i] = bucket.*;
                    if (options.metric_order) |order| {
                        const child = try Partial.findMetricChild(state.request, order);
                        for (selected) |bucket| {
                            try self.charge(1);
                            bucket.order_value = try Partial.orderValueFromState(self.allocator, &bucket.children[child], order, self);
                        }
                    }
                    try selection_mod.sortBy(*BucketState, selected, .{ .budget = self, .options = options }, struct {
                        fn less(context: anytype, lhs: *BucketState, rhs: *BucketState) !bool {
                            try context.budget.charge(1);
                            const order = context.options;
                            if (order.metric_order) |metric| {
                                if (lhs.order_value == null or rhs.order_value == null) {
                                    if ((lhs.order_value == null) != (rhs.order_value == null)) return lhs.order_value != null;
                                } else {
                                    const cmp = Partial.compareOrderValue(lhs.order_value.?, rhs.order_value.?);
                                    if (cmp != .eq) return if (metric.direction == .asc) cmp == .lt else cmp == .gt;
                                }
                            }
                            return termOrderLess(context.budget, if (order.metric_order != null) .key_asc else order.order, lhs.docs, lhs.key.term, rhs.docs, rhs.key.term);
                        }
                    }.less);
                    const count = @min(selected.len, options.limit);
                    for (selected[count..]) |bucket| result.other_docs = std.math.add(u64, result.other_docs, bucket.docs) catch return error.NumericOverflow;
                    selected = selected[0..count];
                },
                .ranges, .filters, .nested => selected = state.fixed,
                .histogram => {
                    const before = state.histogram_work;
                    state.histogram_limit = @min(state.histogram_limit, before +| (self.options.max_work -| self.work));
                    var enumeration = try state.values.histogram.?.enumerate(self.allocator, &state.numbers);
                    defer enumeration.deinit(self.allocator);
                    var ordered: std.ArrayList(*BucketState) = .empty;
                    while (try enumeration.next(&state.numbers, &state.histogram_work, state.histogram_limit)) |bucket| {
                        const target = state.numbers.get(bucket.index) orelse try self.newBucket(state.request, .{ .histogram = bucket.key });
                        try ordered.append(self.allocator, target);
                    }
                    try self.chargeLocal(state.histogram_work - before);
                    selected = try ordered.toOwnedSlice(self.allocator);
                },
                else => unreachable,
            }
            const buckets = try self.allocator.alloc(Bucket, selected.len);
            for (buckets, selected) |*bucket, selected_bucket| {
                try self.charge(1);
                bucket.* = .{ .key = selected_bucket.key, .doc_count = selected_bucket.docs, .value_count = selected_bucket.values, .children = try self.finish(selected_bucket.children) };
            }
            result.buckets = buckets;
            const pipelines: []const Pipeline.Output = if (state.values.pipelines) |prepared| blk: {
                const parent_scope = if (state.request.kind == .composite and state.parent != null)
                    Tuples.parentScope(state.request.name, state.request.kind.composite.sources, self.plan.query_hash, state.parent)
                else
                    null;
                break :blk try prepared.run(self.allocator, buckets, parent_scope, self);
            } else &.{};

            result.pipelines = pipelines;
            try Partial.finalizeCompositePipelines(
                self.allocator,
                self.transient_allocator orelse self.allocator,
                state.request,
                state.parent,
                self.plan.query_hash,
                self.reader.snapshot_hash,
                buckets,
                pipelines,
                self,
            );
        }
        return output;
    }
    fn ownBytes(self: *Context, a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
        try self.charge(1 + bytes.len);
        return a.dupe(u8, bytes);
    }
    fn ownTopHits(self: *Context, a: std.mem.Allocator, hits: []const TopHits.Hit) ![]const TopHits.Hit {
        return TopHits.cloneHits(a, hits, self);
    }
    fn exportOrdCountsDirect(
        self: *Context,
        a: std.mem.Allocator,
        state: *State,
        opt_shard_size: ?usize,
    ) anyerror!?Partial.SortedTerms {
        const seg_ord = state.ord_counts_seg orelse return null;
        const segment = &self.reader.segments[seg_ord];
        const col = (try segment.unmodifiedStringColumn(state.request.field)) orelse return null;
        const limit = @min(state.ord_counts.len, col.count);
        var non_zero: usize = 0;
        for (state.ord_counts[0..limit]) |c| {
            if (c != 0) non_zero += 1;
        }
        if (non_zero == 0) {
            state.ord_counts_seg = null;
            return .{ .blob = &.{}, .ends = &.{}, .docs = &.{} };
        }

        // Explicit opt-in approximate `shard_size` truncation (`ZS-457`):
        // Because `ord` is already strictly lexicographically ordered, keep Top-K ordinals
        // directly in integer space with ZERO `col.term(ord)` lookups for dropped terms!
        if (opt_shard_size) |ss| {
            const keep_lim = @max(ss, state.request.kind.terms.limit);
            if (non_zero > keep_lim) {
                if (keep_lim > self.options.max_buckets -| self.buckets) return error.QueryTooComplex;
                self.buckets += keep_lim;
                const OrdEntry = struct { ord: u32, count: u64 };
                const scratch = self.transient_allocator orelse self.allocator;
                const kept = try scratch.alloc(OrdEntry, keep_lim);
                defer if (self.transient_allocator != null) scratch.free(kept);
                var kept_len: usize = 0;
                var truncated_docs: u64 = 0;
                var max_dropped: u64 = 0;

                if (state.request.kind.terms.order == .key_asc) {
                    for (0..limit) |ord| {
                        const c = state.ord_counts[ord];
                        if (c == 0) continue;
                        state.ord_counts[ord] = 0;
                        if (kept_len < keep_lim) {
                            kept[kept_len] = .{ .ord = @intCast(ord), .count = c };
                            kept_len += 1;
                        } else {
                            truncated_docs = std.math.add(u64, truncated_docs, c) catch return error.NumericOverflow;
                            if (c > max_dropped) max_dropped = c;
                        }
                    }
                } else {
                    const OrdEntryCmp = struct {
                        inline fn better(_: @This(), lhs: OrdEntry, rhs: OrdEntry) bool {
                            if (lhs.count != rhs.count) return lhs.count > rhs.count;
                            return lhs.ord < rhs.ord;
                        }
                    };
                    var top_heap = BoundedTopKHeap(OrdEntry, OrdEntryCmp){ .buf = kept, .ctx = .{} };
                    for (0..limit) |ord| {
                        const c = state.ord_counts[ord];
                        if (c == 0) continue;
                        state.ord_counts[ord] = 0;
                        if (top_heap.offer(.{ .ord = @intCast(ord), .count = c })) |dropped| {
                            truncated_docs = std.math.add(u64, truncated_docs, dropped.count) catch return error.NumericOverflow;
                            if (dropped.count > max_dropped) max_dropped = dropped.count;
                        }
                    }
                    kept_len = top_heap.len;
                    std.sort.pdq(OrdEntry, top_heap.slice(), {}, struct {
                        fn less(_: void, lhs: OrdEntry, rhs: OrdEntry) bool {
                            return lhs.ord < rhs.ord;
                        }
                    }.less);
                }

                const ends = try a.alloc(u32, kept_len);
                const docs = try a.alloc(u64, kept_len);
                var blob_list: std.ArrayList(u8) = .empty;
                try blob_list.ensureTotalCapacity(a, @min(kept_len *| 16, 1024 * 1024));
                for (kept[0..kept_len], 0..) |e, idx| {
                    const tlen = try col.termLen(e.ord);
                    const next_end = std.math.add(usize, blob_list.items.len, tlen) catch return error.QueryTooComplex;
                    if (next_end > std.math.maxInt(u32)) return error.QueryTooComplex;
                    const prev_len = blob_list.items.len;
                    try blob_list.resize(a, next_end);
                    _ = try col.readTermInto(e.ord, blob_list.items[prev_len..next_end]);
                    ends[idx] = @intCast(next_end);
                    docs[idx] = e.count;
                }
                state.ord_counts_seg = null;
                try self.charge(non_zero + blob_list.items.len);
                return .{
                    .blob = blob_list.items,
                    .ends = ends,
                    .docs = docs,
                    .truncated_docs = truncated_docs,
                    .max_dropped_count = max_dropped,
                };
            }
        }

        // Exact 1-pass `SortedTerms` export (`col.term` called ONCE per non-zero ordinal).
        if (non_zero > self.options.max_buckets -| self.buckets) return error.QueryTooComplex;
        const ends = try a.alloc(u32, non_zero);
        const docs = try a.alloc(u64, non_zero);
        var blob_list: std.ArrayList(u8) = .empty;
        try blob_list.ensureTotalCapacity(a, @min(non_zero *| 16, 4 * 1024 * 1024));
        var out_i: usize = 0;
        for (0..limit) |ord| {
            const c = state.ord_counts[ord];
            if (c == 0) continue;
            const tlen = try col.termLen(@intCast(ord));
            const next_end = std.math.add(usize, blob_list.items.len, tlen) catch return null;
            if (next_end > std.math.maxInt(u32)) return null;
            const prev_len = blob_list.items.len;
            try blob_list.resize(a, next_end);
            _ = try col.readTermInto(@intCast(ord), blob_list.items[prev_len..next_end]);
            ends[out_i] = @intCast(next_end);
            docs[out_i] = c;
            out_i += 1;
        }
        @memset(state.ord_counts[0..limit], 0);
        state.ord_counts_seg = null;
        self.buckets += non_zero;
        try self.charge(non_zero + blob_list.items.len);
        return .{ .blob = blob_list.items, .ends = ends, .docs = docs };
    }

    fn exportSortedTermRunsMerged(
        self: *Context,
        a: std.mem.Allocator,
        state: *State,
        opt_shard_size: ?usize,
    ) anyerror!Partial.SortedTerms {
        const runs = state.sorted_term_runs.items;
        const k = runs.len;
        if (k == 0) return .{ .blob = &.{}, .ends = &.{}, .docs = &.{} };

        var stack_pos: [32]usize = undefined;
        var stack_prev: [32]usize = undefined;
        const pos = if (k <= stack_pos.len) stack_pos[0..k] else try self.allocator.alloc(usize, k);
        const prev = if (k <= stack_prev.len) stack_prev[0..k] else try self.allocator.alloc(usize, k);
        @memset(pos, 0);
        @memset(prev, 0);

        var merger = SortedRunsMerger{ .runs = runs, .pos = pos, .prev = prev };

        if (opt_shard_size) |ss| {
            const keep_lim = @max(ss, state.request.kind.terms.limit);
            const TermEntry = struct { term: []const u8, docs: u64 };
            const EntryCmp = struct {
                ord: @FieldType(TermsOptions, "order"),
                inline fn better(ctx: @This(), lhs: TermEntry, rhs: TermEntry) bool {
                    if (ctx.ord == .count_desc and lhs.docs != rhs.docs) return lhs.docs > rhs.docs;
                    return std.mem.lessThan(u8, lhs.term, rhs.term);
                }
            };
            const scratch = self.transient_allocator orelse self.allocator;
            const heap_buf = try scratch.alloc(TermEntry, keep_lim);
            defer if (self.transient_allocator != null) scratch.free(heap_buf);
            var top_heap = BoundedTopKHeap(TermEntry, EntryCmp){
                .buf = heap_buf,
                .ctx = .{ .ord = state.request.kind.terms.order },
            };
            var truncated_docs: u64 = 0;
            var max_dropped: u64 = 0;
            var distinct: usize = 0;

            while (try merger.next()) |merged| {
                distinct += 1;
                if ((distinct & 255) == 0) try self.charge(256);
                if (top_heap.offer(.{ .term = merged.key, .docs = merged.docs })) |dropped| {
                    truncated_docs = std.math.add(u64, truncated_docs, dropped.docs) catch return error.NumericOverflow;
                    if (dropped.docs > max_dropped) max_dropped = dropped.docs;
                }
            }
            const kept = top_heap.slice();
            if (kept.len > self.options.max_buckets -| self.buckets) return error.QueryTooComplex;
            self.buckets += kept.len;
            std.sort.pdq(TermEntry, kept, {}, struct {
                fn less(_: void, lhs: TermEntry, rhs: TermEntry) bool {
                    return std.mem.lessThan(u8, lhs.term, rhs.term);
                }
            }.less);
            const ends = try a.alloc(u32, kept.len);
            const docs = try a.alloc(u64, kept.len);
            var blob_out: std.ArrayList(u8) = .empty;
            try blob_out.ensureTotalCapacity(a, @min(kept.len *| 16, 1024 * 1024));
            for (kept, 0..) |e, idx| {
                const next_end = std.math.add(usize, blob_out.items.len, e.term.len) catch return error.QueryTooComplex;
                if (next_end > std.math.maxInt(u32)) return error.QueryTooComplex;
                try blob_out.appendSlice(a, e.term);
                ends[idx] = @intCast(next_end);
                docs[idx] = e.docs;
            }
            state.sorted_term_runs.items.len = 0;
            try self.charge(kept.len + blob_out.items.len);
            return .{
                .blob = blob_out.items,
                .ends = ends,
                .docs = docs,
                .truncated_docs = truncated_docs,
                .max_dropped_count = max_dropped,
            };
        }

        // Exact multi-segment k-way merge directly into one `SortedTerms` slab in `a`.
        var total_terms: usize = 0;
        var total_bytes: usize = 0;
        for (runs) |r| {
            total_terms +|= r.ends.len;
            total_bytes +|= r.blob.len;
        }
        var blob_out: std.ArrayList(u8) = .empty;
        var ends_out: std.ArrayList(u32) = .empty;
        var docs_out: std.ArrayList(u64) = .empty;
        try blob_out.ensureTotalCapacity(a, @min(total_bytes, 4 * 1024 * 1024));
        try ends_out.ensureTotalCapacity(a, @min(total_terms, self.options.max_buckets));
        try docs_out.ensureTotalCapacity(a, @min(total_terms, self.options.max_buckets));
        const rem_buckets = self.options.max_buckets -| self.buckets;
        while (try merger.next()) |merged| {
            if (ends_out.items.len >= rem_buckets) return error.QueryTooComplex;
            const next_end = std.math.add(usize, blob_out.items.len, merged.key.len) catch return error.QueryTooComplex;
            if (next_end > std.math.maxInt(u32)) return error.QueryTooComplex;
            try blob_out.appendSlice(a, merged.key);
            try ends_out.append(a, @intCast(next_end));
            try docs_out.append(a, merged.docs);
            if ((ends_out.items.len & 255) == 0) try self.charge(256);
        }
        self.buckets += ends_out.items.len;
        state.sorted_term_runs.items.len = 0;
        try self.charge(ends_out.items.len + blob_out.items.len);
        return .{ .blob = blob_out.items, .ends = ends_out.items, .docs = docs_out.items };
    }

    fn exportPartialStates(self: *Context, a: std.mem.Allocator, states: []State) anyerror![]const Partial.Node {
        const output = try a.alloc(Partial.Node, states.len);
        for (output, states) |*out, *state| {
            try self.charge(1);
            const name = try self.ownBytes(a, state.request.name);
            const payload: Partial.Payload = switch (state.request.kind) {
                .stats => .{ .stats = state.metric.exportPartial() },
                .scripted_metric => .{ .scripted_metric = try state.scripted_metric.?.exportPartial(a, self) },
                .cardinality => .{ .cardinality = try state.cardinality.?.exportPartial(a, self) },
                .percentiles => .{ .percentiles = try state.percentiles.?.exportPartial(a, self) },
                .top_hits => blk: {
                    try self.charge(state.top_hits.?.heap.count() * (state.request.kind.top_hits.fields.len + state.request.kind.top_hits.projections.len + 1));
                    // `finishPartial` already owns all hit/field/sort_value allocations in `a` (`storage`),
                    // avoiding a redundant `ownTopHits` clone and double Budget charge (`ZS-389`).
                    break :blk .{ .top_hits = try state.top_hits.?.finishPartial(a, self.transient_allocator orelse self.allocator, self.reader, self) };
                },
                .ranges, .filters, .nested => blk: {
                    const buckets = try a.alloc(Partial.Bucket, state.fixed.len);
                    for (buckets, state.fixed) |*dst, src| {
                        try self.charge(1);
                        const pk: Partial.Key = switch (src.key) {
                            .filter => |k| .{ .filter = try self.ownBytes(a, k) },
                            .range => |idx| .{ .range = idx },
                            else => unreachable,
                        };
                        dst.* = .{
                            .key = pk,
                            .doc_count = src.docs,
                            .value_count = src.values,
                            .children = try self.exportPartialStates(a, src.children),
                        };
                    }
                    break :blk .{ .buckets = buckets };
                },
                .terms, .facet, .multi_terms, .composite => blk: {
                    const opt_shard_size: ?usize = if (state.request.kind == .terms and state.request.children.len == 0 and state.request.kind.terms.metric_order == null)
                        state.request.kind.terms.shard_size
                    else
                        null;
                    if (state.request.kind == .terms and state.request.children.len == 0 and state.terms.count() == 0 and (state.ord_counts_seg != null or state.sorted_term_runs.items.len != 0)) {
                        if (state.sorted_term_runs.items.len == 0) {
                            if (try self.exportOrdCountsDirect(a, state, opt_shard_size)) |st_direct| {
                                break :blk .{ .sorted_terms = st_direct };
                            }
                        } else {
                            const flushed_last = try self.flushOrdCountsToSortedRun(state);
                            if (flushed_last) {
                                break :blk .{ .sorted_terms = try self.exportSortedTermRunsMerged(a, state, opt_shard_size) };
                            }
                        }
                        try self.flushSortedTermRunsToMap(state);
                        try self.flushOrdCounts(state);
                    }
                    if (opt_shard_size) |ss| {
                        const keep_lim = @max(ss, state.request.kind.terms.limit);
                        if (state.terms.count() > keep_lim) {
                            const scratch = self.transient_allocator orelse self.allocator;
                            const heap_buf = try scratch.alloc(*BucketState, keep_lim);
                            defer if (self.transient_allocator != null) scratch.free(heap_buf);
                            var truncated_docs: u64 = 0;
                            var max_dropped: u64 = 0;
                            const BucketCmp = struct {
                                ord: @FieldType(TermsOptions, "order"),
                                inline fn better(ctx: @This(), lhs: *BucketState, rhs: *BucketState) bool {
                                    if (ctx.ord == .count_desc and lhs.docs != rhs.docs) return lhs.docs > rhs.docs;
                                    return std.mem.lessThan(u8, lhs.key.term, rhs.key.term);
                                }
                            };
                            var top_heap = BoundedTopKHeap(*BucketState, BucketCmp){
                                .buf = heap_buf,
                                .ctx = .{ .ord = state.request.kind.terms.order },
                            };
                            var it = state.terms.valueIterator();
                            while (it.next()) |bptr| {
                                if (top_heap.offer(bptr.*)) |dropped| {
                                    truncated_docs = std.math.add(u64, truncated_docs, dropped.docs) catch return error.NumericOverflow;
                                    if (dropped.docs > max_dropped) max_dropped = dropped.docs;
                                }
                            }
                            const kept = top_heap.slice();
                            std.sort.pdq(*BucketState, kept, {}, struct {
                                fn less(_: void, lhs: *BucketState, rhs: *BucketState) bool {
                                    return std.mem.lessThan(u8, lhs.key.term, rhs.key.term);
                                }
                            }.less);
                            const ends = try a.alloc(u32, kept.len);
                            const docs = try a.alloc(u64, kept.len);
                            var blob_out: std.ArrayList(u8) = .empty;
                            try blob_out.ensureTotalCapacity(a, @min(kept.len *| 16, 1024 * 1024));
                            for (kept, 0..) |b, idx| {
                                const next_end = std.math.add(usize, blob_out.items.len, b.key.term.len) catch return error.QueryTooComplex;
                                if (next_end > std.math.maxInt(u32)) return error.QueryTooComplex;
                                try blob_out.appendSlice(a, b.key.term);
                                ends[idx] = @intCast(next_end);
                                docs[idx] = b.docs;
                            }
                            try self.charge(kept.len + blob_out.items.len);
                            break :blk .{ .sorted_terms = .{
                                .blob = blob_out.items,
                                .ends = ends,
                                .docs = docs,
                                .truncated_docs = truncated_docs,
                                .max_dropped_count = max_dropped,
                            } };
                        }
                    }
                    if (self.isBoundedLeafComposite(state)) {
                        const cap_lim = state.request.kind.composite.size +| 1;
                        if (state.terms.count() > cap_lim) {
                            const scratch = self.transient_allocator orelse self.allocator;
                            const all_ptrs = try scratch.alloc(*BucketState, state.terms.count());
                            defer if (self.transient_allocator != null) scratch.free(all_ptrs);
                            var it = state.terms.valueIterator();
                            var i: usize = 0;
                            while (it.next()) |bptr| : (i += 1) all_ptrs[i] = bptr.*;
                            try selection_mod.sortBy(*BucketState, all_ptrs, self, struct {
                                fn less(budget: *Context, lhs: *BucketState, rhs: *BucketState) !bool {
                                    try budget.charge(1 + @min(lhs.key.tuple.len, rhs.key.tuple.len));
                                    return std.mem.lessThan(u8, lhs.key.tuple, rhs.key.tuple);
                                }
                            }.less);
                            const take = @min(cap_lim, all_ptrs.len);
                            const buckets = try a.alloc(Partial.Bucket, take);
                            for (all_ptrs[0..take], buckets) |src, *dst| {
                                try self.charge(1);
                                dst.* = .{
                                    .key = .{ .tuple = try self.ownBytes(a, src.key.tuple) },
                                    .doc_count = src.docs,
                                    .value_count = src.values,
                                    .children = &.{},
                                };
                            }
                            break :blk .{ .buckets = buckets };
                        }
                    }
                    const buckets = try a.alloc(Partial.Bucket, state.terms.count());
                    var it = state.terms.valueIterator();
                    var idx: usize = 0;
                    while (it.next()) |bptr| : (idx += 1) {
                        const src = bptr.*;
                        try self.charge(1);
                        const pk: Partial.Key = switch (src.key) {
                            .term => |k| .{ .term = try self.ownBytes(a, k) },
                            .tuple => |k| .{ .tuple = try self.ownBytes(a, k) },
                            else => unreachable,
                        };
                        buckets[idx] = .{
                            .key = pk,
                            .doc_count = src.docs,
                            .value_count = src.values,
                            .children = try self.exportPartialStates(a, src.children),
                        };
                    }
                    break :blk .{ .buckets = buckets };
                },
                .histogram => blk: {
                    const buckets = try a.alloc(Partial.Bucket, state.numbers.count());
                    var it = state.numbers.iterator();
                    var idx: usize = 0;
                    while (it.next()) |entry| : (idx += 1) {
                        const src = entry.value_ptr.*;
                        try self.charge(1);
                        buckets[idx] = .{
                            .key = .{ .histogram = .{ .index = entry.key_ptr.*, .key = src.key.histogram } },
                            .doc_count = src.docs,
                            .value_count = src.values,
                            .children = try self.exportPartialStates(a, src.children),
                        };
                    }
                    break :blk .{ .buckets = buckets };
                },
            };
            out.* = .{
                .name = name,
                .matched_docs = state.matched,
                .missing_docs = state.missing,
                .payload = payload,
            };
        }
        return output;
    }
    // The collector can retain every discovered bucket and its working state.
    // Only emitted values cross from that scratch arena into the owned result.
    fn ownOutputs(self: *Context, a: std.mem.Allocator, source: []const Output) anyerror![]const Output {
        const owned = try a.alloc(Output, source.len);
        for (owned, source) |*out, input| {
            try self.charge(1);
            out.* = input;
            out.name = try self.ownBytes(a, input.name);
            if (input.scripted_metric) |metric| {
                try self.charge(metric.state.len);
                out.scripted_metric = .{ .value = metric.value, .state = try a.dupe(?f128, metric.state) };
            }
            if (input.percentiles) |values| {
                try self.charge(values.len);
                out.percentiles = try a.dupe(Percentiles.Value, values);
            }
            if (input.next) |cursor| out.next.?.key_hex = try self.ownBytes(a, cursor.key_hex);
            if (input.top_hits) |hits| {
                out.top_hits = try self.ownTopHits(a, hits);
            }
            const buckets = try a.dupe(Bucket, input.buckets);
            for (buckets) |*bucket| {
                try self.charge(1);
                bucket.key = switch (bucket.key) {
                    .filter => |key| .{ .filter = try self.ownBytes(a, key) },
                    .term => |key| .{ .term = try self.ownBytes(a, key) },
                    .tuple => |key| .{ .tuple = try self.ownBytes(a, key) },
                    .range, .histogram => bucket.key,
                };
                bucket.children = try self.ownOutputs(a, bucket.children);
            }
            out.buckets = buckets;
            const pipelines = try a.dupe(Pipeline.Output, input.pipelines);
            for (pipelines) |*pipeline| {
                try self.charge(1 + pipeline.values.len + pipeline.state.window.len);
                pipeline.name = try self.ownBytes(a, pipeline.name);
                pipeline.values = try a.dupe(?f128, pipeline.values);
                pipeline.state.after = try self.ownBytes(a, pipeline.state.after);
                pipeline.state.window = try a.dupe(f128, pipeline.state.window);
            }
            out.pipelines = pipelines;
        }
        return owned;
    }
};



pub fn aggregate(reader: *const Reader, allocator: std.mem.Allocator, query: search_mod.Query, requests: []const Request, options: Options) !Result {
    return aggregateOwned(reader, allocator, .{ .raw = query }, requests, options);
}
pub fn aggregatePrepared(reader: *const Reader, allocator: std.mem.Allocator, query: *const reader_mod.PreparedQuery, requests: []const Request, options: Options) !Result {
    return aggregateOwned(reader, allocator, .{ .prepared = query }, requests, options);
}

/// Collect pure-value partial aggregation state over a prepared query without
/// bucket truncation, histogram enumeration, or post-reduction pipelines.
pub fn collectPartialPrepared(
    reader: *const Reader,
    allocator: std.mem.Allocator,
    query: *const reader_mod.PreparedQuery,
    requests: []const Request,
    options: Partial.Options,
) !Partial.Result {
    try model.validateOptions(options.base);
    if (options.base.spill != null) return error.InvalidQuery;
    var scope = execution_mod.Scope{ .cancelled = options.base.cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    if (options.base.cancelled != null) scope.enter();
    defer if (options.base.cancelled != null) scope.leave();
    try execution_mod.charge(0);

    const storage = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(storage);
    storage.* = std.heap.ArenaAllocator.init(allocator);
    errdefer storage.deinit();

    var work_storage = std.heap.ArenaAllocator.init(allocator);
    defer work_storage.deinit();
    var memory = Budget{ .backing = work_storage.allocator(), .max_bytes = options.base.max_bytes };
    var plan = RequestPlan{};
    var context = Context{
        .plan = &plan,
        .reader = reader,
        .allocator = memory.allocator(),
        .options = options.base,
        .ignore_cursor_snapshot = options.ignore_cursor_snapshot,
        .allow_embedded_membership = options.allow_embedded_membership,
        .bounded_leaf_composite = options.bounded_leaf_composite,
        .require_mergeable_script = true,
    };
    return executePartial(&context, &plan, query, requests, options, allocator, storage, &memory) catch |err|
        return memory.mapOom(err);
}

fn executePartial(
    context: *Context,
    preparation: *RequestPlan,
    query: *const reader_mod.PreparedQuery,
    requests: []const Request,
    options: Partial.Options,
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    memory: *Budget,
) !Partial.Result {
    const compiled = try reader_mod.checkedPrepared(context.reader, query);
    var transient = Budget{ .backing = allocator, .max_bytes = memory.max_bytes, .refund = true, .external = &memory.requested };
    memory.external = &transient.requested;
    defer memory.external = null;
    context.transient_allocator = transient.allocator();
    var doc_scratch = std.heap.ArenaAllocator.init(transient.allocator());
    defer doc_scratch.deinit();
    context.doc_scratch = &doc_scratch;
    defer context.doc_scratch = null;

    preparation.query_hash = options.query_hash_override orelse compiled.fingerprint();
    context.validate(preparation, requests, 1) catch |err| return transient.mapOom(err);
    if (options.page_keys) |pks| {
        var it = pks.iterator();
        while (it.next()) |entry| {
            const keys = try context.allocator.alloc([]const u8, entry.value_ptr.*.len);
            for (keys, entry.value_ptr.*) |*dst, k| dst.* = try context.allocator.dupe(u8, k);
            try context.page_keys.put(context.allocator, entry.key_ptr.*, keys);
        }
    }
    context.states = context.initStates(requests) catch |err| return transient.mapOom(err);
    defer context.deinitBoundedKeys();
    compiled.visitMatchingBlocks(transient.allocator(), context) catch |err| return transient.mapOom(err);
    context.flushFastStates(context.states, true) catch |err| return transient.mapOom(err);

    memory.backing = storage.allocator();
    const nodes = context.exportPartialStates(context.allocator, context.states) catch |err| return transient.mapOom(err);
    return .{ .allocator = allocator, .storage = storage, .nodes = nodes };
}

/// Bounded composite key discovery pass for one tree depth across a prepared query.
/// Returns sorted smallest `<= size + 1` keys strictly greater than `after` per scope.
pub fn discoverCompositeKeysPrepared(
    reader: *const Reader,
    allocator: std.mem.Allocator,
    query: *const reader_mod.PreparedQuery,
    requests: []const Request,
    depth: usize,
    options: Partial.Options,
) !Partial.DiscoveryResult {
    try model.validateOptions(options.base);
    if (depth == 0 or depth > options.base.max_depth or depth > 64) return error.InvalidQuery;
    var scope = execution_mod.Scope{ .cancelled = options.base.cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    if (options.base.cancelled != null) scope.enter();
    defer if (options.base.cancelled != null) scope.leave();
    try execution_mod.charge(0);

    const storage = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(storage);
    storage.* = std.heap.ArenaAllocator.init(allocator);
    errdefer storage.deinit();

    var work_storage = std.heap.ArenaAllocator.init(allocator);
    defer work_storage.deinit();
    var memory = Budget{ .backing = work_storage.allocator(), .max_bytes = options.base.max_bytes };
    var plan = RequestPlan{};
    var context = Context{
        .plan = &plan,
        .reader = reader,
        .allocator = memory.allocator(),
        .options = options.base,
        .discover_depth = depth,
        .ignore_cursor_snapshot = options.ignore_cursor_snapshot,
        .allow_embedded_membership = options.allow_embedded_membership,
        .require_mergeable_script = true,
    };
    return executeDiscovery(&context, &plan, query, requests, depth, options, allocator, storage, &memory) catch |err|
        return memory.mapOom(err);
}

fn executeDiscovery(
    context: *Context,
    preparation: *RequestPlan,
    query: *const reader_mod.PreparedQuery,
    requests: []const Request,
    depth: usize,
    options: Partial.Options,
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    memory: *Budget,
) !Partial.DiscoveryResult {
    const compiled = try reader_mod.checkedPrepared(context.reader, query);
    var transient = Budget{ .backing = allocator, .max_bytes = memory.max_bytes, .refund = true, .external = &memory.requested };
    memory.external = &transient.requested;
    defer memory.external = null;
    context.transient_allocator = transient.allocator();
    var doc_scratch = std.heap.ArenaAllocator.init(transient.allocator());
    defer doc_scratch.deinit();
    context.doc_scratch = &doc_scratch;
    defer context.doc_scratch = null;

    preparation.query_hash = options.query_hash_override orelse compiled.fingerprint();
    context.validate(preparation, requests, 1) catch |err| return transient.mapOom(err);
    if (!preparation.composite_depths[depth]) {
        return .{ .allocator = allocator, .storage = storage, .entries = &.{} };
    }
    if (options.page_keys) |pks| {
        var it = pks.iterator();
        while (it.next()) |entry| {
            const keys = try context.allocator.alloc([]const u8, entry.value_ptr.*.len);
            for (keys, entry.value_ptr.*) |*dst, k| dst.* = try context.allocator.dupe(u8, k);
            try context.page_keys.put(context.allocator, entry.key_ptr.*, keys);
        }
    }
    defer {
        var values = context.discoveries.valueIterator();
        while (values.next()) |discovery| discovery.*.deinit();
    }
    context.states = context.initStates(requests) catch |err| return transient.mapOom(err);
    defer context.deinitBoundedKeys();
    compiled.visitMatchingBlocks(transient.allocator(), context) catch |err| return transient.mapOom(err);

    memory.backing = storage.allocator();
    const out = try context.allocator.alloc(Partial.DiscoveryEntry, context.discoveries.count());
    var it = context.discoveries.iterator();
    var idx: usize = 0;
    while (it.next()) |entry| : (idx += 1) {
        const items = entry.value_ptr.*.heap.items;
        try selection_mod.sort([]u8, items, context);
        const copied = try context.allocator.alloc([]const u8, items.len);
        for (copied, items) |*dst, k| dst.* = try context.ownBytes(context.allocator, k);
        out[idx] = .{
            .scope = entry.key_ptr.*,
            .size = std.math.cast(u32, entry.value_ptr.*.request.kind.composite.size) orelse std.math.maxInt(u32),
            .keys = copied,
        };
    }
    return .{ .allocator = allocator, .storage = storage, .entries = out };
}

/// Streaming single-reader partial or discovery aggregation-tree session driven by an
/// external `Frame.model.DocVisitor` (single-pass fusion with `Frame.collect`).
pub const PartialSession = struct {
    const FrameDocVisitor = @import("../query/frame/model.zig").DocVisitor;
    const Inner = struct {
        allocator: std.mem.Allocator,
        work_storage: std.heap.ArenaAllocator,
        doc_scratch: std.heap.ArenaAllocator,
        memory: Budget,
        transient: Budget,
        plan: RequestPlan,
        context: Context,
        active: bool = true,
    };

    inner: *Inner,

    pub fn init(
        reader: *const Reader,
        allocator: std.mem.Allocator,
        requests: []const Request,
        query_hash: [32]u8,
        options: Partial.Options,
    ) !PartialSession {
        return initInternal(reader, allocator, requests, query_hash, null, options);
    }

    pub fn initDiscovery(
        reader: *const Reader,
        allocator: std.mem.Allocator,
        requests: []const Request,
        query_hash: [32]u8,
        depth: usize,
        options: Partial.Options,
    ) !PartialSession {
        if (depth == 0 or depth > options.base.max_depth or depth > 64) return error.InvalidQuery;
        return initInternal(reader, allocator, requests, query_hash, depth, options);
    }

    fn initInternal(
        reader: *const Reader,
        allocator: std.mem.Allocator,
        requests: []const Request,
        query_hash: [32]u8,
        discover_depth: ?usize,
        options: Partial.Options,
    ) !PartialSession {
        try model.validateOptions(options.base);
        if (options.base.spill != null) return error.InvalidQuery;
        try execution_mod.charge(0);

        const inner = try allocator.create(Inner);
        errdefer allocator.destroy(inner);
        inner.* = .{
            .allocator = allocator,
            .work_storage = std.heap.ArenaAllocator.init(allocator),
            .doc_scratch = undefined,
            .memory = .{ .backing = undefined, .max_bytes = options.base.max_bytes },
            .transient = .{ .backing = allocator, .max_bytes = options.base.max_bytes, .refund = true },
            .plan = .{},
            .context = undefined,
        };
        errdefer inner.work_storage.deinit();

        inner.memory.backing = inner.work_storage.allocator();
        inner.transient.external = &inner.memory.requested;
        inner.memory.external = &inner.transient.requested;
        inner.doc_scratch = std.heap.ArenaAllocator.init(inner.transient.allocator());
        errdefer inner.doc_scratch.deinit();

        inner.context = .{
            .plan = &inner.plan,
            .reader = reader,
            .allocator = inner.memory.allocator(),
            .options = options.base,
            .discover_depth = discover_depth,
            .transient_allocator = inner.transient.allocator(),
            .doc_scratch = &inner.doc_scratch,
            .ignore_cursor_snapshot = options.ignore_cursor_snapshot,
            .allow_embedded_membership = options.allow_embedded_membership,
            .bounded_leaf_composite = options.bounded_leaf_composite,
            .require_mergeable_script = true,
        };
        errdefer {
            var vals = inner.context.discoveries.valueIterator();
            while (vals.next()) |d| d.*.deinit();
        }

        inner.plan.query_hash = options.query_hash_override orelse query_hash;
        inner.context.validate(&inner.plan, requests, 1) catch |err|
            return if (err == error.OutOfMemory and (inner.memory.limited or inner.transient.limited)) error.QueryTooComplex else err;

        if (discover_depth) |d| {
            if (!inner.plan.composite_depths[d]) {
                inner.active = false;
                return .{ .inner = inner };
            }
        }

        if (options.page_keys) |pks| {
            var it = pks.iterator();
            while (it.next()) |entry| {
                const keys = inner.context.allocator.alloc([]const u8, entry.value_ptr.*.len) catch |err|
                    return if (err == error.OutOfMemory and (inner.memory.limited or inner.transient.limited)) error.QueryTooComplex else err;
                for (keys, entry.value_ptr.*) |*dst, k| {
                    dst.* = inner.context.allocator.dupe(u8, k) catch |err|
                        return if (err == error.OutOfMemory and (inner.memory.limited or inner.transient.limited)) error.QueryTooComplex else err;
                }
                inner.context.page_keys.put(inner.context.allocator, entry.key_ptr.*, keys) catch |err|
                    return if (err == error.OutOfMemory and (inner.memory.limited or inner.transient.limited)) error.QueryTooComplex else err;
            }
        }
        inner.context.states = inner.context.initStates(requests) catch |err|
            return if (err == error.OutOfMemory and (inner.memory.limited or inner.transient.limited)) error.QueryTooComplex else err;
        return .{ .inner = inner };
    }

    pub fn isActive(self: *const PartialSession) bool {
        return self.inner.active;
    }

    pub fn deinit(self: *PartialSession) void {
        self.inner.context.deinitBoundedKeys();
        var vals = self.inner.context.discoveries.valueIterator();
        while (vals.next()) |d| d.*.deinit();
        self.inner.doc_scratch.deinit();
        self.inner.work_storage.deinit();
        self.inner.allocator.destroy(self.inner);
        self.* = undefined;
    }

    pub fn docVisitor(self: *PartialSession) FrameDocVisitor {
        return .{ .ctx = self.inner, .visit = visitCallback };
    }

    fn visitCallback(ctx_ptr: *anyopaque, segment: usize, doc: u32, score: f32) anyerror!void {
        const inner: *Inner = @ptrCast(@alignCast(ctx_ptr));
        if (!inner.active) return;
        inner.context.visitScored(segment, doc, score) catch |err|
            return if (err == error.OutOfMemory and (inner.memory.limited or inner.transient.limited)) error.QueryTooComplex else err;
    }

    pub fn finishPartial(self: *PartialSession) !Partial.Result {
        const inner = self.inner;
        const storage = try inner.allocator.create(std.heap.ArenaAllocator);
        errdefer inner.allocator.destroy(storage);
        storage.* = std.heap.ArenaAllocator.init(inner.allocator);
        errdefer storage.deinit();

        inner.context.flushFastStates(inner.context.states, true) catch |err|
            return if (err == error.OutOfMemory and (inner.memory.limited or inner.transient.limited)) error.QueryTooComplex else err;
        inner.memory.backing = storage.allocator();
        defer inner.memory.backing = inner.work_storage.allocator();
        const nodes = inner.context.exportPartialStates(inner.context.allocator, inner.context.states) catch |err|
            return if (err == error.OutOfMemory and (inner.memory.limited or inner.transient.limited)) error.QueryTooComplex else err;
        return .{ .allocator = inner.allocator, .storage = storage, .nodes = nodes };
    }

    pub fn finishDiscovery(self: *PartialSession) !Partial.DiscoveryResult {
        const inner = self.inner;
        const storage = try inner.allocator.create(std.heap.ArenaAllocator);
        errdefer inner.allocator.destroy(storage);
        storage.* = std.heap.ArenaAllocator.init(inner.allocator);
        errdefer storage.deinit();

        if (!inner.active) return .{ .allocator = inner.allocator, .storage = storage, .entries = &.{} };
        inner.memory.backing = storage.allocator();
        defer inner.memory.backing = inner.work_storage.allocator();
        const out = inner.context.allocator.alloc(Partial.DiscoveryEntry, inner.context.discoveries.count()) catch |err|
            return if (err == error.OutOfMemory and (inner.memory.limited or inner.transient.limited)) error.QueryTooComplex else err;
        var it = inner.context.discoveries.iterator();
        var idx: usize = 0;
        while (it.next()) |entry| : (idx += 1) {
            const items = entry.value_ptr.*.heap.items;
            try selection_mod.sort([]u8, items, &inner.context);
            const copied = inner.context.allocator.alloc([]const u8, items.len) catch |err|
                return if (err == error.OutOfMemory and (inner.memory.limited or inner.transient.limited)) error.QueryTooComplex else err;
            for (copied, items) |*dst, k| {
                dst.* = inner.context.ownBytes(inner.context.allocator, k) catch |err|
                    return if (err == error.OutOfMemory and (inner.memory.limited or inner.transient.limited)) error.QueryTooComplex else err;
            }
            out[idx] = .{
                .scope = entry.key_ptr.*,
                .size = std.math.cast(u32, entry.value_ptr.*.request.kind.composite.size) orelse std.math.maxInt(u32),
                .keys = copied,
            };
        }
        return .{ .allocator = inner.allocator, .storage = storage, .entries = out };
    }
};
// The owner remains alive through every synchronous pass and joined worker.
const QueryInput = union(enum) {
    raw: search_mod.Query,
    prepared: *const reader_mod.PreparedQuery,
};
fn aggregateOwned(reader: *const Reader, allocator: std.mem.Allocator, input: QueryInput, requests: []const Request, options: Options) !Result {
    try model.validateOptions(options);
    // Collectors retain their own work budgets. This scope only adds the
    // request cancellation token and preserves an existing parent budget.
    var scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    if (options.cancelled != null) scope.enter();
    defer if (options.cancelled != null) scope.leave();
    try execution_mod.charge(0);
    const storage = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(storage);
    storage.* = std.heap.ArenaAllocator.init(allocator);
    errdefer storage.deinit();
    var work_storage = std.heap.ArenaAllocator.init(allocator);
    defer work_storage.deinit();
    var memory = Budget{ .backing = work_storage.allocator(), .max_bytes = options.max_bytes };
    var plan = RequestPlan{};
    var context = Context{ .plan = &plan, .reader = reader, .allocator = memory.allocator(), .options = options };
    return execute(&context, &plan, input, requests, allocator, storage, &memory) catch |err| return memory.mapOom(err);
}
fn execute(context: *Context, preparation: *RequestPlan, input: QueryInput, requests: []const Request, allocator: std.mem.Allocator, storage: *std.heap.ArenaAllocator, memory: *Budget) !Result {
    const prebound: ?reader_mod.CheckedPrepared = switch (input) {
        .prepared => |query| try reader_mod.checkedPrepared(context.reader, query),
        .raw => null,
    };
    var transient = Budget{ .backing = allocator, .max_bytes = memory.max_bytes, .refund = true, .external = &memory.requested };
    memory.external = &transient.requested;
    defer memory.external = null;
    context.transient_allocator = transient.allocator();
    var doc_scratch = std.heap.ArenaAllocator.init(transient.allocator());
    defer doc_scratch.deinit();
    context.doc_scratch = &doc_scratch;
    defer context.doc_scratch = null;
    var owned: reader_mod.PreparedQuery = undefined;
    const owner = switch (input) {
        .raw => |query| blk: {
            owned = context.reader.prepare(transient.allocator(), query) catch |err| return transient.mapOom(err);
            break :blk &owned;
        },
        .prepared => |prepared| prepared,
    };
    defer if (input == .raw) owned.deinit();
    const compiled = prebound orelse try reader_mod.checkedPrepared(context.reader, owner);
    preparation.query_hash = compiled.fingerprint();
    context.validate(preparation, requests, 1) catch |err| return transient.mapOom(err);
    if (context.options.spill != null) return executeSpill(context, compiled, requests, allocator, storage, memory, &transient) catch |err| return transient.mapOom(err);
    if (context.options.streaming_composite) {
        if (context.options.parallel_workers != 1 or context.options.segment_partials) return error.InvalidQuery;
        for (context.plan.composite_depths, 0..) |needed, depth| {
            if (!needed) continue;
            var scratch = std.heap.ArenaAllocator.init(transient.allocator());
            defer scratch.deinit();
            var options = context.options;
            options.max_work -|= context.work;
            options.max_nodes -|= context.nodes;
            options.max_buckets -|= context.buckets;
            var phase = Context{ .reader = context.reader, .allocator = scratch.allocator(), .options = options, .plan = context.plan, .page_keys = context.page_keys, .discover_depth = depth, .transient_allocator = transient.allocator(), .doc_scratch = &doc_scratch };
            defer {
                var values = phase.discoveries.valueIterator();
                while (values.next()) |discovery| discovery.*.deinit();
            }
            phase.states = phase.initStates(requests) catch |err| return transient.mapOom(err);
            compiled.visitMatchingDocs(transient.allocator(), &phase) catch |err| return transient.mapOom(err);
            try context.chargeLocal(phase.work);
            var discovered = phase.discoveries.iterator();
            while (discovered.next()) |entry| {
                const keys = try context.allocator.alloc([]const u8, entry.value_ptr.*.heap.items.len);
                for (keys, entry.value_ptr.*.heap.items) |*dst, key| dst.* = try context.allocator.dupe(u8, key);
                try context.page_keys.put(context.allocator, entry.key_ptr.*, keys);
            }
        }
    }
    context.states = context.initStates(requests) catch |err| return transient.mapOom(err);
    if (context.options.segment_partials or context.options.parallel_workers > 1) {
        if (context.options.parallel_workers > 1) {
            try collectParallel(context, compiled, requests, memory);
        } else {
            for (0..context.reader.segments.len) |ord| {
                var scratch = std.heap.ArenaAllocator.init(allocator);
                defer scratch.deinit();
                var local_memory = Budget{ .backing = scratch.allocator(), .max_bytes = memory.max_bytes -| (memory.requested +| transient.requested) };
                var options = context.options;
                options.max_work -|= context.work;
                options.max_nodes -|= context.nodes;
                options.max_buckets -|= context.buckets;
                var partial = Context{ .reader = context.reader, .allocator = local_memory.allocator(), .options = options, .plan = context.plan, .needs_score = context.needs_score };
                collectSegment(&partial, compiled, requests, ord, &local_memory, allocator) catch |err| return local_memory.mapOom(err);
                // Cumulative limits count temporary states as well as the retained reducer.
                memory.requested += local_memory.requested;
                try context.mergePartial(&partial);
            }
        }
    } else {
        compiled.visitMatchingDocs(transient.allocator(), context) catch |err| return transient.mapOom(err);
    }
    const output = context.finish(context.states) catch |err| return transient.mapOom(err);
    var usage = context.cursor_usage.valueIterator();
    while (usage.next()) |used| if (!used.*) return error.StaleCursor;
    // Charge compact output alongside still-live collector/preparation memory.
    memory.backing = storage.allocator();
    return .{ .allocator = allocator, .storage = storage, .aggregations = try context.ownOutputs(context.allocator, output) };
}

inline fn termOrderLess(budget: anytype, order: @FieldType(TermsOptions, "order"), left_docs: u64, left: []const u8, right_docs: u64, right: []const u8) !bool {
    if (order == .count_desc and left_docs != right_docs) return left_docs > right_docs;
    try budget.charge(@min(left.len, right.len));
    return std.mem.lessThan(u8, left, right);
}

const SpillHit = struct {
    key: []const u8,
    docs: u64,
    values: u64,
    child: ?struct { matched: u64, missing: u64, count: u64 } = null,
};

const SpillTop = struct {
    allocator: std.mem.Allocator,
    options: TermsOptions,
    items: std.ArrayList(SpillHit) = .empty,
    total: u64 = 0,
    fn deinit(self: *@This()) void {
        for (self.items.items) |item| self.allocator.free(item.key);
        self.items.deinit(self.allocator);
    }
    fn before(self: *const @This(), budget: *Context, left: SpillHit, right: SpillHit) !bool {
        try budget.charge(1);
        if (self.options.metric_order) |order| {
            if (left.child.?.count != right.child.?.count) return if (order.direction == .asc) left.child.?.count < right.child.?.count else left.child.?.count > right.child.?.count;
            return termOrderLess(budget, .key_asc, left.docs, left.key, right.docs, right.key);
        }
        return termOrderLess(budget, self.options.order, left.docs, left.key, right.docs, right.key);
    }
    fn add(self: *@This(), record: SpillHit, budget: *Context) !void {
        self.total = std.math.add(u64, self.total, record.docs) catch return error.NumericOverflow;
        if (self.options.limit == 0) return;
        if (self.items.items.len < self.options.limit) {
            var owned = record;
            owned.key = try self.allocator.dupe(u8, record.key);
            self.items.append(self.allocator, owned) catch |err| {
                self.allocator.free(owned.key);
                return err;
            };
            var at = self.items.items.len - 1;
            while (at > 0) {
                const parent = (at - 1) / 2;
                if (!try self.before(budget, self.items.items[parent], self.items.items[at])) break;
                std.mem.swap(SpillHit, &self.items.items[parent], &self.items.items[at]);
                at = parent;
            }
            return;
        }
        if (!try self.before(budget, record, self.items.items[0])) return;
        const key = try self.allocator.dupe(u8, record.key);
        self.allocator.free(self.items.items[0].key);
        self.items.items[0] = record;
        self.items.items[0].key = key;
        var at: usize = 0;
        while (at * 2 + 1 < self.items.items.len) {
            var child = at * 2 + 1;
            if (child + 1 < self.items.items.len and try self.before(budget, self.items.items[child], self.items.items[child + 1])) child += 1;
            if (!try self.before(budget, self.items.items[at], self.items.items[child])) break;
            std.mem.swap(SpillHit, &self.items.items[at], &self.items.items[child]);
            at = child;
        }
    }
};

const SpillCollector = struct {
    owner: *Context,
    chunk: Context,
    arena: *std.heap.ArenaAllocator,
    memory: *Budget,
    runs: *spill_mod.Runs,
    requests: []const Request,
    totals: []Output,
    workspace: std.mem.Allocator,
    fn start(self: *@This()) !void {
        self.chunk.work = 0;
        self.chunk.nodes = 0;
        self.chunk.buckets = 0;
        self.chunk.serial = 0;
        self.chunk.next_serial = 0;
        self.chunk.options.max_work = self.owner.options.max_work -| self.owner.work;
        self.chunk.states = try self.chunk.initStates(self.requests);
        try self.owner.chargeLocal(self.chunk.work);
        self.chunk.work = 0;
    }
    pub fn visit(self: *@This(), segment: usize, doc: u32) !void {
        self.chunk.options.max_work = self.owner.options.max_work -| self.owner.work;
        try self.chunk.visit(segment, doc);
        try self.owner.chargeLocal(self.chunk.work);
        self.chunk.work = 0;
        // A document remains indivisible for distinct document counts. One
        // document that cannot fit the remaining chunk space fails, never retries.
        if (self.memory.requested >= self.memory.max_bytes / 2) try self.flush(true);
    }
    fn flush(self: *@This(), comptime restart: bool) !void {
        var count: usize = 0;
        for (self.chunk.states) |state| count += state.terms.count();
        const records = try self.workspace.alloc(spill_mod.Record, count);
        defer self.workspace.free(records);
        var at: usize = 0;
        for (self.chunk.states, self.totals, 0..) |state, *total, root| {
            total.matched_docs = std.math.add(u64, total.matched_docs, state.matched) catch return error.NumericOverflow;
            total.missing_docs = std.math.add(u64, total.missing_docs, state.missing) catch return error.NumericOverflow;
            var values = state.terms.valueIterator();
            while (values.next()) |bucket| {
                records[at] = .{ .root = @intCast(root), .key = bucket.*.key.term, .docs = bucket.*.docs, .values = bucket.*.values };
                if (bucket.*.children.len != 0) {
                    const child = &bucket.*.children[0];
                    records[at].child = .{ .matched = child.matched, .missing = child.missing, .registers = child.cardinality.?.registers };
                }
                at += 1;
            }
        }
        try selection_mod.sortBy(spill_mod.Record, records, self.owner, struct {
            fn less(budget: *Context, left: spill_mod.Record, right: spill_mod.Record) !bool {
                try budget.charge(1 + @min(left.key.len, right.key.len));
                return spill_mod.Record.order(left, right) == .lt;
            }
        }.less);
        try self.runs.add(records, self.owner);
        _ = self.arena.reset(.free_all);
        self.memory.requested = 0;
        if (restart) try self.start();
    }
};

fn executeSpill(context: *Context, compiled: reader_mod.CheckedPrepared, requests: []const Request, allocator: std.mem.Allocator, storage: *std.heap.ArenaAllocator, memory: *Budget, transient: *Budget) !Result {
    const options = context.options.spill.?;
    if (context.options.parallel_workers != 1 or context.options.segment_partials or context.options.streaming_composite or options.chunk_bytes == 0 or options.max_disk_bytes == 0) return error.InvalidQuery;
    for (requests) |request| {
        if (request.kind != .terms or request.children.len > 1 or request.pipelines.len != 0) return error.InvalidQuery;
        if (request.children.len == 1) {
            const child = request.children[0];
            if (child.kind != .cardinality or child.kind.cardinality.mode != .hll or child.children.len != 0 or child.pipelines.len != 0) return error.InvalidQuery;
        }
        // validate() already checked the child name/type and metric selector.
        if (request.kind.terms.metric_order) |order| if (request.children.len == 0 or order.metric != .cardinality) return error.InvalidQuery;
    }
    if (requests.len > context.options.max_nodes) return error.QueryTooComplex;
    const workspace = transient.allocator();
    const totals = try workspace.alloc(Output, requests.len);
    defer workspace.free(totals);
    for (totals, requests) |*total, request| total.* = .{ .name = request.name, .matched_docs = 0, .missing_docs = 0 };
    defer for (totals) |total| {
        for (total.buckets) |bucket| workspace.free(bucket.children);
        workspace.free(total.buckets);
    };
    const layouts = try workspace.alloc(?Cardinality.Options, requests.len);
    defer workspace.free(layouts);
    for (layouts, requests) |*layout, request| layout.* = if (request.children.len == 0) null else request.children[0].kind.cardinality;
    var runs = try spill_mod.Runs.init(workspace, context.reader.io, options.*);
    runs.children = layouts;
    var closed = false;
    defer if (!closed) runs.close() catch {};
    {
        // Reserve collector space before using the remaining budget for run
        // sorting, two readers and their bounded key buffers. Output is charged
        // against the same request budget later, while selection remains live.
        const available = memory.max_bytes -| (memory.requested +| transient.requested);
        if (options.chunk_bytes > available / 10) return error.QueryTooComplex;
        memory.requested += options.chunk_bytes;
        defer memory.requested -= options.chunk_bytes;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var chunk_memory = Budget{ .backing = arena.allocator(), .max_bytes = options.chunk_bytes };
        var collector = SpillCollector{ .owner = context, .chunk = .{ .reader = context.reader, .allocator = chunk_memory.allocator(), .options = context.options, .plan = context.plan, .transient_allocator = workspace, .doc_scratch = context.doc_scratch }, .arena = &arena, .memory = &chunk_memory, .runs = &runs, .requests = requests, .totals = totals, .workspace = workspace };
        collector.start() catch |err| return chunk_memory.mapOom(err);
        compiled.visitMatchingDocs(workspace, &collector) catch |err| return chunk_memory.mapOom(err);
        collector.flush(false) catch |err| return chunk_memory.mapOom(err);
    }
    const selected = try workspace.alloc(SpillTop, requests.len);
    defer workspace.free(selected);
    for (selected, requests) |*top, request| top.* = .{ .allocator = workspace, .options = request.kind.terms };
    defer for (selected) |*top| top.deinit();
    context.nodes = requests.len;
    if (try runs.finish(context)) |run| {
        var stream = try runs.reader(run);
        defer stream.deinit();
        while (try stream.next(context)) |record| {
            if (record.root >= requests.len) return error.CorruptFile;
            // Global distinct keys, never a silently redefined chunk limit.
            if (context.buckets == context.options.max_buckets) return error.QueryTooComplex;
            context.buckets += 1;
            const children = requests[record.root].children.len;
            if (children > context.options.max_nodes - context.nodes) return error.QueryTooComplex;
            context.nodes += children;
            var hit = SpillHit{ .key = record.key, .docs = record.docs, .values = record.values };
            if (record.child) |child| {
                const collector = Cardinality.Collector{ .options = layouts[record.root].?, .registers = child.registers };
                try context.charge(child.registers.len);
                hit.child = .{ .matched = child.matched, .missing = child.missing, .count = try collector.count() };
            }
            try selected[record.root].add(hit, context);
        }
    }
    for (selected, totals, requests) |*top, *total, request| {
        try selection_mod.sortBy(SpillHit, top.items.items, .{ .top = top, .budget = context }, struct {
            fn less(c: anytype, left: SpillHit, right: SpillHit) !bool {
                return c.top.before(c.budget, left, right);
            }
        }.less);
        const buckets = try workspace.alloc(Bucket, top.items.items.len);
        // Every slot is cleanup-safe before any child allocation can fail.
        for (buckets) |*bucket| bucket.* = .{ .key = .{ .term = "" }, .doc_count = 0, .value_count = 0, .children = &.{} };
        total.buckets = buckets;
        total.other_docs = top.total;
        for (buckets, top.items.items) |*bucket, record| {
            bucket.* = .{ .key = .{ .term = record.key }, .doc_count = record.docs, .value_count = record.values, .children = &.{} };
            if (record.child) |child| {
                const output = try workspace.alloc(Output, 1);
                output[0] = .{ .name = request.children[0].name, .matched_docs = child.matched, .missing_docs = child.missing, .cardinality = child.count, .cardinality_approximate = true };
                bucket.children = output;
            }
            total.other_docs -= record.docs;
        }
    }
    memory.backing = storage.allocator();
    const output = try context.ownOutputs(context.allocator, totals);
    closed = true;
    try runs.close();
    return .{ .allocator = allocator, .storage = storage, .aggregations = output };
}

const CompositeDiscovery = struct {
    context: *Context,
    request: *const Request,
    sources: *const Tuples.Prepared,
    allocator: std.mem.Allocator,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    heap: std.PriorityQueue([]u8, void, maxKeyOrder) = .initContext({}),
    after: ?[]u8 = null,
    fn maxKeyOrder(_: void, a: []u8, b: []u8) std.math.Order {
        // Max-heap: largest key stays at index 0 (`peek()`) for O(1) rejection & O(log K) eviction.
        return std.mem.order(u8, b, a);
    }
    fn deinit(self: *CompositeDiscovery) void {
        for (self.heap.items) |key| self.allocator.free(key);
        self.heap.deinit(self.allocator);
        self.seen.deinit(self.allocator);
        if (self.after) |key| self.allocator.free(key);
    }
    pub fn visit(self: *CompositeDiscovery, segment: usize, doc: u32) !void {
        try self.context.charge(1);
        const options = self.request.kind.composite;
        var stack_buf: [512]u8 = undefined;
        var stack_keys: [1][]const u8 = undefined;
        const rows = try self.sources.documentFast(self.context.docAllocator(), &stack_buf, &stack_keys, &self.context.reader.segments[segment], doc, self.context);
        const capacity = std.math.add(usize, options.size, 1) catch return error.QueryTooComplex;
        if (capacity > self.context.options.max_buckets) return error.QueryTooComplex;
        for (rows.keys) |key| {
            if (self.after) |after| if (!std.mem.lessThan(u8, after, key)) continue;
            if (self.heap.count() == capacity) {
                const worst = self.heap.peek().?;
                try self.context.charge(1 + @min(worst.len, key.len));
                if (!std.mem.lessThan(u8, key, worst)) continue;
            }
            try self.context.charge(1 + key.len);
            if (self.seen.contains(key)) continue;
            if (self.heap.count() == capacity) {
                const owned = try self.allocator.dupe(u8, key);
                errdefer self.allocator.free(owned);
                try self.seen.put(self.allocator, owned, {});
                errdefer _ = self.seen.remove(owned);
                try self.heap.push(self.allocator, owned);
                const evicted = self.heap.pop().?;
                _ = self.seen.remove(evicted);
                self.allocator.free(evicted);
            } else {
                if (self.context.buckets >= self.context.options.max_buckets) return error.QueryTooComplex;
                const owned = try self.allocator.dupe(u8, key);
                errdefer self.allocator.free(owned);
                try self.seen.put(self.allocator, owned, {});
                errdefer _ = self.seen.remove(owned);
                try self.heap.push(self.allocator, owned);
                self.context.buckets += 1;
            }
        }
    }
};

const Worker = struct {
    scratch: std.heap.ArenaAllocator,
    memory: Budget,
    context: Context,
    compiled: reader_mod.CheckedPrepared,
    requests: []const Request,
    ord: usize,
    thread: ?std.Thread = null,
    failure: ?anyerror = null,
    execution_parent: ?*execution_mod.Scope,
    cancelled: *std.atomic.Value(bool),

    fn run(self: *Worker) void {
        var scope = execution_mod.Scope{ .cancelled = self.cancelled, .max_work = std.math.maxInt(usize) };
        scope.enterWithParent(self.execution_parent);
        defer scope.leave();
        collectSegment(&self.context, self.compiled, self.requests, self.ord, &self.memory, std.heap.page_allocator) catch |err| {
            self.failure = if (err == error.OutOfMemory and self.memory.limited) error.QueryTooComplex else err;
            self.cancelled.store(true, .release);
        };
    }
    fn join(self: *Worker) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

fn workerFailure(workers: []const Worker) ?anyerror {
    // Preserve the originating failure when siblings only observed its token.
    for (workers) |worker| if (worker.failure) |err| {
        if (err != error.SearchCancelled) return err;
    };
    for (workers) |worker| if (worker.failure) |err| return err;
    return null;
}

fn collectParallel(context: *Context, compiled: reader_mod.CheckedPrepared, requests: []const Request, memory: *Budget) !void {
    var start: usize = 0;
    while (start < context.reader.segments.len) {
        const count = @min(context.options.parallel_workers, context.reader.segments.len - start);
        var workers: [16]Worker = undefined;
        var initialized: usize = 0;
        var cancelled = std.atomic.Value(bool).init(false);
        // Even spawn/reducer failure joins every started worker before freeing state.
        defer {
            cancelled.store(true, .release);
            for (workers[0..initialized]) |*worker| worker.join();
            for (workers[0..initialized]) |*worker| worker.scratch.deinit();
        }
        var options = context.options;
        options.max_work = (options.max_work -| context.work) / count;
        options.max_nodes = (options.max_nodes -| context.nodes) / count;
        options.max_buckets = (options.max_buckets -| context.buckets) / count;
        const occupied = memory.requested +| (if (memory.external) |external| external.* else 0);
        const bytes = (memory.max_bytes -| occupied) / count;
        for (workers[0..count], 0..) |*worker, offset| {
            worker.* = .{
                // Do not invoke the caller's potentially single-threaded allocator.
                .scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator),
                .memory = .{ .backing = undefined, .max_bytes = bytes },
                .context = .{ .reader = context.reader, .allocator = undefined, .options = options, .plan = context.plan, .needs_score = context.needs_score },
                .compiled = compiled,
                .requests = requests,
                .ord = start + offset,
                .execution_parent = execution_mod.current(),
                .cancelled = &cancelled,
            };
            initialized += 1;
            worker.memory.backing = worker.scratch.allocator();
            worker.context.allocator = worker.memory.allocator();
            worker.thread = try std.Thread.spawn(.{}, Worker.run, .{worker});
        }
        for (workers[0..count]) |*worker| worker.join();
        // Prefer the original failure over cancellation observed by another worker.
        if (workerFailure(workers[0..count])) |err| return err;
        // Account for all temporaries before allocating any reducer state.
        for (workers[0..count]) |worker| {
            memory.requested += worker.memory.requested;
        }
        for (workers[0..count]) |*worker| try context.mergePartial(&worker.context);
        start += count;
    }
}

fn collectSegment(context: *Context, compiled: reader_mod.CheckedPrepared, requests: []const Request, ord: usize, memory: *Budget, backing: std.mem.Allocator) !void {
    var transient = Budget{ .backing = backing, .max_bytes = memory.max_bytes, .refund = true, .external = &memory.requested };
    memory.external = &transient.requested;
    context.transient_allocator = transient.allocator();
    var doc_scratch = std.heap.ArenaAllocator.init(transient.allocator());
    defer doc_scratch.deinit();
    context.doc_scratch = &doc_scratch;
    defer {
        memory.external = null;
        context.transient_allocator = null;
        context.doc_scratch = null;
    }
    context.states = context.initStates(requests) catch |err| return transient.mapOom(err);
    compiled.visitSegmentDocs(transient.allocator(), ord, context) catch |err| return transient.mapOom(err);
}





fn facetKey(path: []const u8, options: FacetOptions) !?[]const u8 {
    return facet_path_mod.descendantValidatedRoot(path, options.root, options.depth, options.encoding);
}

test "percentiles tree metric ordering global reduction missing ties limits and snapshot" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "tag", .type = .string, .fast = true, .multi_valued = true });
    _ = try definition.addField(.{ .name = "n", .type = .u64, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, path, &definition);
    defer writer.deinit();
    for ([_][]const []const u8{ &.{ "0", "0" }, &.{ "10", "100" } }) |values| {
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "a" }, .{ .field_id = 0, .value = "a" }, .{ .field_id = 1, .value = values[0] }, .{ .field_id = 1, .value = values[1] } } });
        try writer.flushSegment();
    }
    for ([_][]const u8{ "b", "e" }) |tag| try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = tag }, .{ .field_id = 1, .value = "6" } } });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "c" }} });
    try writer.commit();
    const all: zs.search.Query = .{ .root = .match_all };
    var retained: Result = undefined;
    {
        var old = try Reader.open(a, io, path);
        defer old.deinit();
        const children = [_]Request{
            .{ .name = "distribution", .field = 1, .kind = .{ .percentiles = .{ .percents = &.{ 0, 50, 100 } } } },
            .{ .name = "summary", .field = 1, .kind = .{ .stats = .{ .extended = true } } },
        };
        var requests = [_]Request{.{ .name = "tags", .field = 0, .kind = .{ .terms = .{ .limit = 4, .metric_order = .{ .child = "distribution", .metric = .percentile, .percent = 50 } } }, .children = &children }};
        retained = try old.aggregateTree(a, all, &requests, .{});
        errdefer retained.deinit();
        var reduced = try old.aggregateTree(a, all, &requests, .{ .segment_partials = true });
        defer reduced.deinit();
        try std.testing.expectEqualDeep(retained.aggregations, reduced.aggregations);
        var parallel = try old.aggregateTree(a, all, &requests, .{ .parallel_workers = 2 });
        defer parallel.deinit();
        try std.testing.expectEqualDeep(reduced.aggregations, parallel.aggregations);
        const buckets = retained.aggregations[0].buckets;
        for (buckets, [_][]const u8{ "b", "e", "a", "c" }) |bucket, expected| try std.testing.expectEqualStrings(expected, bucket.key.term);
        try std.testing.expectEqual(@as(f128, 5), buckets[2].children[0].percentiles.?[1].value.?);
        try std.testing.expectEqual(@as(u64, 4), buckets[2].children[0].value_count.?);
        try std.testing.expectEqual(@as(u64, 1), buckets[3].children[0].missing_docs);
        try std.testing.expect(buckets[3].children[0].percentiles.?[1].value == null);
        requests[0].kind.terms.limit = 1;
        var top = try old.aggregateTree(a, all, &requests, .{ .segment_partials = true });
        defer top.deinit();
        try std.testing.expectEqualStrings("b", top.aggregations[0].buckets[0].key.term);
        try std.testing.expectEqual(@as(u64, 4), top.aggregations[0].other_docs);
        requests[0].kind.terms = .{ .metric_order = .{ .child = "summary", .metric = .sum } };
        var summed = try old.aggregateTree(a, all, &requests, .{});
        defer summed.deinit();
        try std.testing.expectEqualStrings("a", summed.aggregations[0].buckets[0].key.term);
        requests[0].kind.terms.metric_order = .{ .child = "summary", .metric = .min, .direction = .asc };
        var ascending = try old.aggregateTree(a, all, &requests, .{});
        defer ascending.deinit();
        try std.testing.expectEqualStrings("a", ascending.aggregations[0].buckets[0].key.term);
        try std.testing.expectEqualStrings("c", ascending.aggregations[0].buckets[3].key.term);
        requests[0].kind.terms.metric_order = .{ .child = "missing", .metric = .sum };
        try std.testing.expectError(error.UnknownAggregationMetric, old.aggregateTree(a, .{ .root = .match_none }, &requests, .{}));
        requests[0].kind.terms.metric_order = .{ .child = "distribution", .metric = .percentile, .percent = 25 };
        try std.testing.expectError(error.InvalidQuery, old.aggregateTree(a, all, &requests, .{}));
        const bounded = [_]Request{.{ .name = "q", .field = 1, .kind = .{ .percentiles = .{ .max_values = 3 } } }};
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &bounded, .{ .segment_partials = true }));
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &children, .{ .max_bytes = 1 }));
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &children, .{ .max_work = 1 }));
        _ = try writer.deleteExactTerm("tag", "a");
        try writer.optimize();
        try writer.commit();
        var current = try Reader.open(a, io, path);
        defer current.deinit();
        var after = try current.aggregateTree(a, all, &children, .{});
        defer after.deinit();
        try std.testing.expectEqual(@as(u64, 2), after.aggregations[0].value_count.?);
        try std.testing.expectEqual(@as(f128, 6), after.aggregations[0].percentiles.?[1].value.?);
        var before = try old.aggregateTree(a, all, &children, .{});
        defer before.deinit();
        try std.testing.expectEqual(@as(u64, 6), before.aggregations[0].value_count.?);
    }
    defer retained.deinit();
    try std.testing.expectEqual(@as(f128, 5), retained.aggregations[0].buckets[2].children[0].percentiles.?[1].value.?);
    // Integer sum/min sorting never rounds large exact values through f64/f128.
    try std.testing.expectEqual(std.math.Order.lt, Partial.compareOrderValue(.{ .unsigned = std.math.maxInt(u128) - 1 }, .{ .unsigned = std.math.maxInt(u128) }));
}
test "percentiles tdigest tree prepared reduction metric order streaming snapshot and ownership" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "tag", .type = .string, .fast = true });
    _ = try definition.addField(.{ .name = "n", .type = .u64 });
    var writer = try lib_mod.IndexWriter.create(a, io, fixture.path(), &definition);
    defer writer.deinit();
    for (0..320) |i| {
        var buffer: [32]u8 = undefined;
        const value = try std.fmt.bufPrint(&buffer, "{d}", .{i / 2 + if (i % 2 == 0) @as(usize, 0) else 10000});
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = if (i % 2 == 0) "a" else "b" }, .{ .field_id = 1, .value = value } } });
        if (i % 80 == 79) try writer.flushSegment();
    }
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "c" }} });
    try writer.commit();
    const children = [_]Request{.{ .name = "q", .field = 1, .kind = .{ .percentiles = .{ .mode = .tdigest, .compression = 20, .percents = &.{ 0, 50, 100 } } } }};
    const groups = [_]Request{.{ .name = "groups", .field = 0, .kind = .{ .terms = .{ .metric_order = .{ .child = "q", .metric = .percentile, .percent = 50 } } }, .children = &children }};
    const all: search_mod.Query = .{ .root = .match_all };
    var retained: Result = undefined;
    {
        var old = try Reader.open(a, io, fixture.path());
        defer old.deinit();
        var prepared = try old.prepare(a, all);
        defer prepared.deinit();
        for ([_]Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 3 } }) |options| {
            var result = try old.aggregateTreePrepared(a, &prepared, &groups, options);
            defer result.deinit();
            const buckets = result.aggregations[0].buckets;
            for (buckets, [_][]const u8{ "b", "a", "c" }, 0..) |bucket, key, i| {
                try std.testing.expectEqualStrings(key, bucket.key.term);
                const metric = bucket.children[0];
                try std.testing.expect(metric.percentiles_approximate);
                if (i == 2) {
                    try std.testing.expectEqual(@as(u64, 0), metric.value_count.?);
                    try std.testing.expectEqual(@as(u64, 1), metric.missing_docs);
                    for (metric.percentiles.?) |value| try std.testing.expect(value.value == null);
                } else {
                    const base: f128 = if (i == 0) 10000 else 0;
                    try std.testing.expectEqual(@as(u64, 160), metric.value_count.?);
                    try std.testing.expectEqual(base, metric.percentiles.?[0].value.?);
                    try std.testing.expectEqual(base + 159, metric.percentiles.?[2].value.?);
                    // Uniform values base+[0,159] are independent expected
                    // input, not a second invocation of the exact collector.
                    try std.testing.expect(@abs(metric.percentiles.?[1].value.? - (base + 79.5)) < 4);
                }
            }
            var limited = children;
            limited[0].kind.percentiles.max_values = 319;
            try std.testing.expectError(error.QueryTooComplex, old.aggregateTreePrepared(a, &prepared, &limited, options));
        }
        const pages = [_]Request{.{ .name = "page", .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }}, .size = 2 } }, .children = &children }};
        var stream = try old.aggregateTreePrepared(a, &prepared, &pages, .{ .streaming_composite = true });
        defer stream.deinit();
        try std.testing.expectEqual(@as(usize, 2), stream.aggregations[0].buckets.len);
        for (stream.aggregations[0].buckets) |bucket| {
            try std.testing.expect(bucket.children[0].percentiles_approximate);
            try std.testing.expectEqual(@as(u64, 160), bucket.children[0].value_count.?);
        }
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTreePrepared(a, &prepared, &children, .{ .max_bytes = 1000 }));
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTreePrepared(a, &prepared, &children, .{ .max_work = 50 }));
        var cancelled = std.atomic.Value(bool).init(true);
        {
            var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 100000 };
            scope.enter();
            defer scope.leave();
            try std.testing.expectError(error.SearchCancelled, old.aggregateTreePrepared(a, &prepared, &children, .{ .parallel_workers = 2 }));
        }
        retained = try old.aggregateTreePrepared(a, &prepared, &children, .{});
        errdefer retained.deinit();
        _ = try writer.deleteExactTerm("tag", "b");
        try writer.commit();
        try writer.optimize();
        var current = try Reader.open(a, io, fixture.path());
        defer current.deinit();
        var changed = try current.aggregateTree(a, all, &children, .{});
        defer changed.deinit();
        try std.testing.expectEqual(@as(u64, 160), changed.aggregations[0].value_count.?);
        try std.testing.expectEqual(@as(f128, 159), changed.aggregations[0].percentiles.?[2].value.?);
        var unchanged = try old.aggregateTreePrepared(a, &prepared, &children, .{});
        defer unchanged.deinit();
        try std.testing.expectEqualDeep(retained.aggregations, unchanged.aggregations);
    }
    defer retained.deinit();
    try std.testing.expect(retained.aggregations[0].percentiles_approximate);
    try std.testing.expectEqual(@as(u64, 320), retained.aggregations[0].value_count.?);
    try std.testing.expectEqual(@as(f128, 10159), retained.aggregations[0].percentiles.?[2].value.?);
}
test "percentiles tree numeric boundary owns encoding checks before collector consumption" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "n", .type = .f64 });
    var writer = try lib_mod.IndexWriter.create(a, io, fixture.path(), &definition);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "3" }} });
    try writer.commit();
    var reader = try Reader.open(a, io, fixture.path());
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const requests = [_]Request{
        .{ .name = "exact", .field = 0, .kind = .{ .percentiles = .{} } },
        .{ .name = "sketch", .field = 0, .kind = .{ .percentiles = .{ .mode = .tdigest } } },
    };
    var preparation = RequestPlan{};
    var context = Context{ .plan = &preparation, .reader = &reader, .allocator = arena.allocator(), .options = .{} };
    try context.validate(&preparation, &requests, 1);
    context.states = try context.initStates(&requests);
    // The actual owner rejects each invalid value before either collector can
    // mutate. Both native rows and projected sources enter this same method.
    for (context.states) |*state| {
        for ([_]u64{ 0xfff8000000000000, 0xfff0000000000000, 0x7fffffffffffffff }) |invalid| {
            try std.testing.expectError(error.CorruptFile, context.numericValue(state, &reader.segments[0], 0, invalid));
            try std.testing.expectEqual(@as(u64, 0), state.percentiles.?.count());
        }
        const work_before = context.work;
        try context.numericValue(state, &reader.segments[0], 0, float_mod.encode(3));
        // numericValue owns exactly one observation charge in both modes;
        // their validated/finite consumers do not charge it a second time.
        try std.testing.expectEqual(work_before + 1, context.work);
    }
    try context.visit(0, 0);
    const output = try context.finish(context.states);
    for (output) |metric| {
        try std.testing.expectEqual(@as(u64, 2), metric.value_count.?);
        for (metric.percentiles.?) |value| try std.testing.expectEqual(@as(f128, 3), value.value.?);
    }
}
test "aggregation prepared programs own mutable requests with unchanged preparation work" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "n", .type = .u64 });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &definition);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "3" }} });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{} });
    try writer.commit();
    var reader = try Reader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    var fields = [_]script_mod.Field{.{ .field = 0 }};
    var initial = [_]?f64{ 0, 0 };
    var stats_code = [_]script_mod.Instruction{ .{ .input = 0 }, .{ .constant = 0 }, .coalesce, .{ .constant = 2 }, .mul };
    var map_code = [_]script_mod.Instruction{ .{ .input = 0 }, .{ .input = 2 }, .{ .constant = 0 }, .coalesce, .add };
    var requests = [_]Request{
        .{ .name = "s", .kind = .{ .stats = .{ .script = .{ .program = .{ .code = &stats_code }, .inputs = &fields } } } },
        .{ .name = "m", .kind = .{ .scripted_metric = .{
            .inputs = &fields,
            .initial = &initial,
            .map = &.{ .{ .code = &map_code }, .{ .code = &.{ .{ .input = 1 }, .{ .constant = 1 }, .add } } },
            .reduce = &.{ .{ .code = &.{ .{ .input = 0 }, .{ .input = 2 }, .add } }, .{ .code = &.{ .{ .input = 1 }, .{ .input = 3 }, .add } } },
            .finalize = .{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .div } },
            .mergeable = true,
        } } },
    };
    const all: search_mod.Query = .{ .root = .match_all };
    for ([_]Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| {
        var result = try reader.aggregateTree(a, all, &requests, options);
        defer result.deinit();
        try std.testing.expectEqual(@as(f64, 6), result.aggregations[0].stats.?.sum.float);
        try std.testing.expectEqualSlices(?f128, &.{ 3, 2 }, result.aggregations[1].scripted_metric.?.state);
        try std.testing.expectEqual(@as(f128, 1.5), result.aggregations[1].scripted_metric.?.value.?);
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var plan = RequestPlan{};
    var context = Context{ .plan = &plan, .reader = &reader, .allocator = arena.allocator(), .options = .{} };
    try context.validate(&plan, &requests, 1);
    // Two names + one duplicate comparison (5), stats code (5), metric
    // initial/input checks (3), map/reduce/finalize code (17): exactly 30.
    try std.testing.expectEqual(@as(usize, 30), context.work);
    stats_code[0] = .add;
    map_code[0] = .add;
    fields[0].field = 999;
    initial[0] = 99;
    context.states = try context.initStates(&requests);
    try context.visit(0, 0);
    try std.testing.expectEqual(@as(f128, 6), context.states[0].metric.float_sum);
    try std.testing.expectEqualSlices(?f128, &.{ 3, 1 }, context.states[1].scripted_metric.?.values[0..2]);
    // A new public request prepares its current contents rather than reusing
    // the earlier proof or accepting mutable descriptors as provenance.
    try std.testing.expectError(error.InvalidScript, reader.aggregateTree(a, all, &requests, .{}));
    stats_code[0] = .{ .input = 0 };
    map_code[0] = .{ .input = 0 };
    fields[0].field = 0;
    initial[0] = 0;
    requests[1].kind.scripted_metric.finalize = .{ .code = &.{ .{ .input = 0 }, .{ .constant = 0 }, .div } };
    try std.testing.expectError(error.ScriptDivisionByZero, reader.aggregateTree(a, all, &requests, .{}));

    // Pipeline definitions and child lookup names are also request-owned.
    // Reuse the actual coordinator/finish path, not an alternate test reducer.
    var child_name = [_]u8{ 'v', 'a', 'l', 'u', 'e' };
    var pipeline_code = [_]script_mod.Instruction{ .{ .input = 0 }, .{ .constant = 2 }, .mul };
    const child = [_]Request{.{ .name = &child_name, .kind = .{ .stats = .{} } }};
    const pipelines = [_]Pipeline.Request{.{ .name = "p", .source = .{ .metric = .{ .child = "value", .metric = .min } }, .operation = .sum_bucket, .script = .{ .code = &pipeline_code } }};
    const histogram_request = [_]Request{.{ .name = "hist", .kind = .{ .histogram = .{ .interval = .{ .integer = .{ .width = 1 } } } }, .children = &child, .pipelines = &pipelines }};
    var pipeline_plan = RequestPlan{};
    var pipeline_context = Context{ .plan = &pipeline_plan, .reader = &reader, .allocator = arena.allocator(), .options = .{} };
    try pipeline_context.validate(&pipeline_plan, &histogram_request, 1);
    pipeline_context.states = try pipeline_context.initStates(&histogram_request);
    child_name[0] = 'x';
    pipeline_code[1] = .{ .constant = 99 };
    try pipeline_context.visit(0, 0);
    const output = try pipeline_context.finish(pipeline_context.states);
    try std.testing.expectEqual(@as(f128, 6), output[0].pipelines[0].value.?);
    try std.testing.expectError(error.UnknownAggregationMetric, reader.aggregateTree(a, all, &histogram_request, .{}));
}
test "raw and prepared metric map reduce publish only after every operation succeeds" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "n", .type = .u64 });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &definition);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "1" }} });
    try writer.commit();
    var reader = try Reader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    const raw = script_mod.Metric{
        .initial = &.{ 4, 0 },
        .map = &.{ .{ .code = &.{.{ .constant = 9 }} }, .{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .div } } },
        .reduce = &.{ .{ .code = &.{.{ .constant = 9 }} }, .{ .code = &.{ .{ .input = 0 }, .{ .input = 3 }, .div } } },
        .finalize = .{ .code = &.{.{ .input = 0 }} },
        .mergeable = true,
    };
    const Limits = struct {
        work: usize = 0,
        max_work: usize = std.math.maxInt(usize),
        cancel_after: ?usize = null,
        pub fn charge(self: *@This(), amount: usize) !void {
            if (self.cancel_after) |after| if (self.work >= after) return error.SearchCancelled;
            if (amount > self.max_work -| self.work) return error.QueryTooComplex;
            self.work += amount;
        }
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var validation = Limits{};
    const prepared = try script_metric.prepare(arena.allocator(), &reader.schema, raw, true, &validation);
    try std.testing.expectEqual(@as(usize, 11), validation.work);
    for ([_]anyerror{ error.ScriptDivisionByZero, error.QueryTooComplex, error.SearchCancelled }) |failure| {
        var collector = script_metric.Collector.init(prepared);
        const limit = Limits{ .max_work = if (failure == error.QueryTooComplex) 1 else std.math.maxInt(usize), .cancel_after = if (failure == error.SearchCancelled) 1 else null };
        var prepared_work = limit;
        try std.testing.expectError(failure, collector.collect(a, &reader.segments[0], 0, &prepared_work));
        try std.testing.expectEqualSlices(?f128, &.{ 4, 0 }, collector.values[0..2]);
        prepared_work = limit;
        const right = script_metric.Collector.init(prepared);
        try std.testing.expectError(failure, collector.merge(&right, &prepared_work));
        try std.testing.expectEqualSlices(?f128, &.{ 4, 0 }, collector.values[0..2]);
    }
    var invalid_metric = raw;
    invalid_metric.initial = &.{};
    try std.testing.expectError(error.InvalidScript, script_metric.prepare(arena.allocator(), &reader.schema, invalid_metric, true, &validation));
}
test "aggregation tree joined workers inherit parent request budget and recover" {
    const zs = lib_mod;
    const execution = execution_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "n", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, io, path, &definition);
    defer writer.deinit();
    for (0..3) |_| {
        for (0..128) |_| try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "1" }} });
        try writer.flushSegment();
    }
    try writer.commit();
    var reader = try Reader.open(a, io, path);
    defer reader.deinit();
    var prepared = try reader.prepare(a, .{ .root = .match_all });
    defer prepared.deinit();
    const requests = [_]Request{.{ .name = "s", .kind = .{ .stats = .{} } }};
    // The small parent limit survives validation and root initialization, then
    // stops collection inside the joined workers, despite their large own cap.
    var parent = execution.Scope{ .cancelled = null, .max_work = 64 };
    {
        parent.enter();
        defer parent.leave();
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateTreePrepared(a, &prepared, &requests, .{ .parallel_workers = 3 }));
        try std.testing.expectEqual(@as(usize, 64), parent.work.load(.monotonic));
        try std.testing.expect(execution.current() == &parent);
    }
    try std.testing.expect(execution.current() == null);
    // Verify the worker's first checkpoint uses the borrowed parent, before
    // any document is visited, and always leaves the previous TLS scope intact.
    var cancelled = std.atomic.Value(bool).init(true);
    var token = execution.Scope{ .cancelled = &cancelled, .max_work = 1000 };
    var sibling = std.atomic.Value(bool).init(false);
    const test_plan = RequestPlan{};
    const checked = try reader_mod.checkedPrepared(&reader, &prepared);
    var worker = Worker{
        .scratch = std.heap.ArenaAllocator.init(a),
        .memory = .{ .backing = undefined, .max_bytes = 1_000_000 },
        .context = .{ .plan = &test_plan, .reader = &reader, .allocator = undefined, .options = .{} },
        .compiled = checked,
        .requests = &requests,
        .ord = 0,
        .execution_parent = &token,
        .cancelled = &sibling,
    };
    defer worker.scratch.deinit();
    worker.memory.backing = worker.scratch.allocator();
    worker.context.allocator = worker.memory.allocator();
    worker.thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    worker.join();
    try std.testing.expectEqual(error.SearchCancelled, worker.failure.?);
    try std.testing.expect(sibling.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), worker.context.work);
    var failures = [_]Worker{ worker, worker };
    failures[1].failure = error.InvalidDate;
    try std.testing.expectEqual(error.InvalidDate, workerFailure(&failures).?);
    std.mem.swap(Worker, &failures[0], &failures[1]);
    try std.testing.expectEqual(error.InvalidDate, workerFailure(&failures).?);
    // A failed request has no effect on the reusable reader/prepared query.
    var recovered = try reader.aggregateTreePrepared(a, &prepared, &requests, .{ .parallel_workers = 3 });
    defer recovered.deinit();
    try std.testing.expectEqual(@as(u64, 384), recovered.aggregations[0].stats.?.count);
    // Transferring local counters must not charge the execution scope twice.
    var accounting = execution.Scope{ .cancelled = null, .max_work = 100 };
    accounting.enter();
    defer accounting.leave();
    var context = Context{ .plan = &test_plan, .reader = &reader, .allocator = a, .options = .{} };
    try context.charge(7);
    try context.chargeLocal(7);
    try std.testing.expectEqual(@as(usize, 14), context.work);
    try std.testing.expectEqual(@as(usize, 7), accounting.work.load(.monotonic));
    var partial = Context{ .plan = &test_plan, .reader = &reader, .allocator = a, .options = .{}, .work = 5, .nodes = 2, .buckets = 3 };
    try context.mergePartial(&partial);
    try std.testing.expectEqual(@as(usize, 19), context.work);
    try std.testing.expectEqual(@as(usize, 2), context.nodes);
    try std.testing.expectEqual(@as(usize, 3), context.buckets);
    try std.testing.expectEqual(@as(usize, 7), accounting.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), partial.work);
    try std.testing.expectEqual(@as(usize, 0), partial.nodes);
    try std.testing.expectEqual(@as(usize, 0), partial.buckets);
    try context.mergePartial(&partial);
    try std.testing.expectEqual(@as(usize, 19), context.work);
}
test "aggregation tree recursively combines buckets metrics and shared limits" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "tag", .type = .string, .fast = true, .multi_valued = true });
    _ = try definition.addField(.{ .name = "n", .type = .u64, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, path, &definition);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "a" }, .{ .field_id = 0, .value = "a" }, .{ .field_id = 0, .value = "b" }, .{ .field_id = 1, .value = "5" }, .{ .field_id = 1, .value = "5" }, .{ .field_id = 1, .value = "15" } } });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a" }} });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "b" }, .{ .field_id = 1, .value = "25" } } });
    try writer.commit();
    const metrics = [_]Request{.{ .name = "stats", .field = 1, .kind = .{ .stats = .{ .extended = true } } }};
    const hist_children = [_]Request{.{ .name = "tags", .field = 0, .kind = .{ .terms = .{ .order = .key_asc } }, .children = &metrics }};
    const children = [_]Request{
        metrics[0],
        .{ .name = "ranges", .field = 1, .kind = .{ .ranges = &.{ .{ .to = 10 }, .{ .from = 10 }, .{ .from = 100 } } }, .children = &metrics },
        .{ .name = "histogram", .field = 1, .kind = .{ .histogram = .{ .interval = .{ .integer = .{ .width = 10 } }, .min_doc_count = 0, .extended_bounds = .{ .min = 0, .max = 30 } } }, .children = &hist_children },
    };
    const request = [_]Request{.{ .name = "tags", .field = 0, .kind = .{ .terms = .{ .order = .key_asc } }, .children = &children }};
    var result = blk: {
        var reader = try Reader.open(a, io, path);
        defer reader.deinit();
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, .{ .root = .match_all }, &request, .{ .max_buckets = 2 }));
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, .{ .root = .match_all }, &request, .{ .max_depth = 2 }));
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, .{ .root = .match_all }, &request, .{ .max_work = 1 }));
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, .{ .root = .match_all }, &request, .{ .max_bytes = 1 }));
        var compiled = try reader.prepare(a, .{ .root = .match_all });
        defer compiled.deinit();
        var partitioned = try reader.aggregateTreePrepared(a, &compiled, &request, .{ .segment_partials = true });
        defer partitioned.deinit();
        for ([_]usize{ 2, 3, 16 }) |workers| {
            var parallel = try reader.aggregateTreePrepared(a, &compiled, &request, .{ .parallel_workers = workers });
            defer parallel.deinit();
            try std.testing.expectEqualDeep(partitioned.aggregations, parallel.aggregations);
        }
        for ([_]Options{
            .{ .parallel_workers = 2, .max_nodes = 4 },
            .{ .parallel_workers = 2, .max_work = 200 },
            .{ .parallel_workers = 2, .max_bytes = 3000 },
            .{ .parallel_workers = 2, .max_buckets = 4 },
        }) |limited| {
            try std.testing.expectError(error.QueryTooComplex, reader.aggregateTreePrepared(a, &compiled, &request, limited));
        }
        try std.testing.expectError(error.InvalidQuery, reader.aggregateTreePrepared(a, &compiled, &request, .{ .parallel_workers = 0 }));
        try std.testing.expectError(error.InvalidQuery, reader.aggregateTreePrepared(a, &compiled, &request, .{ .parallel_workers = 17 }));
        var recovered = try reader.aggregateTree(a, .{ .root = .match_all }, &request, .{ .parallel_workers = 2 });
        defer recovered.deinit();
        try std.testing.expectEqualDeep(partitioned.aggregations, recovered.aggregations);
        var direct = try reader.aggregateTreePrepared(a, &compiled, &request, .{});
        errdefer direct.deinit();
        try std.testing.expectEqualDeep(direct.aggregations, partitioned.aggregations);
        break :blk direct;
    };
    defer result.deinit();
    const tags = result.aggregations[0].buckets;
    try std.testing.expectEqual(@as(usize, 2), tags.len);
    try std.testing.expectEqualStrings("a", tags[0].key.term);
    try std.testing.expectEqual(@as(u64, 2), tags[0].doc_count);
    try std.testing.expectEqual(@as(u64, 1), tags[0].children[0].stats.?.missing_docs);
    try std.testing.expectEqual(@as(u128, 25), tags[0].children[0].stats.?.sum.unsigned);
    const low = tags[0].children[1].buckets[0];
    try std.testing.expectEqual(@as(u64, 1), low.doc_count);
    try std.testing.expectEqual(@as(u64, 2), low.value_count);
    // A bucket passes the whole matching document to its metric, not just the qualifying values.
    try std.testing.expectEqual(@as(u128, 25), low.children[0].stats.?.sum.unsigned);
    const histogram_buckets = tags[0].children[2].buckets;
    try std.testing.expectEqual(@as(usize, 4), histogram_buckets.len);
    try std.testing.expectEqual(@as(u64, 1), histogram_buckets[0].doc_count);
    try std.testing.expectEqual(@as(u64, 2), histogram_buckets[0].value_count);
    try std.testing.expectEqual(@as(u128, 25), histogram_buckets[0].children[0].buckets[0].children[0].stats.?.sum.unsigned);
    try std.testing.expectEqual(@as(usize, 0), histogram_buckets[3].children[0].buckets.len);
    try std.testing.expectEqual(@as(u128, 50), tags[1].children[0].stats.?.sum.unsigned);
}
test "aggregation tree hierarchical facets deduplicate ancestors and retain child metrics" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "path", .type = .string, .fast = true, .multi_valued = true });
    _ = try definition.addField(.{ .name = "n", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, io, path, &definition);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "/tech/ai" }, .{ .field_id = 0, .value = "/tech/search" }, .{ .field_id = 1, .value = "10" } } });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "/tech/ai" }, .{ .field_id = 0, .value = "/books" }, .{ .field_id = 1, .value = "20" } } });
    try writer.commit();
    var reader = try Reader.open(a, io, path);
    defer reader.deinit();
    const children = [_]Request{.{ .name = "sum", .field = 1, .kind = .{ .stats = .{} } }};
    var result = try reader.aggregateTree(a, .{ .root = .match_all }, &.{
        .{ .name = "root", .field = 0, .kind = .{ .facet = .{} }, .children = &children },
        .{ .name = "tech", .field = 0, .kind = .{ .facet = .{ .root = "/tech", .terms = .{ .order = .key_asc } } }, .children = &children },
    }, .{});
    defer result.deinit();
    const root = result.aggregations[0].buckets[0];
    try std.testing.expectEqualStrings("/tech", root.key.term);
    try std.testing.expectEqual(@as(u64, 2), root.doc_count);
    try std.testing.expectEqual(@as(u64, 3), root.value_count);
    try std.testing.expectEqual(@as(u128, 30), root.children[0].stats.?.sum.unsigned);
    try std.testing.expectEqualStrings("/tech/ai", result.aggregations[1].buckets[0].key.term);
    try std.testing.expectEqual(@as(u64, 2), result.aggregations[1].buckets[0].doc_count);
    try std.testing.expect((try facetKey("/technology/ai", .{ .root = "/tech" })) == null);
    try std.testing.expectError(error.InvalidFacetPath, facetKey("/tech//ai", .{}));
}
test "aggregation tree segment reduction preserves global winner and variance" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "tag", .type = .string, .fast = true });
    _ = try definition.addField(.{ .name = "n", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, io, path, &definition);
    defer writer.deinit();
    for ([_][]const u8{ "a", "b" }, 0..) |local_winner, partition| {
        for (0..3) |_| try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = local_winner }, .{ .field_id = 1, .value = "100" } } });
        for (0..2) |i| {
            var buffer: [20]u8 = undefined;
            const value = try std.fmt.bufPrint(&buffer, "{d}", .{1 + partition * 4 + i * 2});
            try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "c" }, .{ .field_id = 1, .value = value } } });
        }
        try writer.flushSegment();
    }
    try writer.commit();
    var reader = try Reader.open(a, io, path);
    defer reader.deinit();
    const requests = [_]Request{.{ .name = "top", .field = 0, .kind = .{ .terms = .{ .limit = 1 } }, .children = &.{.{ .name = "stats", .field = 1, .kind = .{ .stats = .{ .extended = true } } }} }};
    var reduced = try reader.aggregateTree(a, .{ .root = .match_all }, &requests, .{ .segment_partials = true });
    defer reduced.deinit();
    const result = reduced.aggregations[0];
    try std.testing.expectEqualStrings("c", result.buckets[0].key.term);
    try std.testing.expectEqual(@as(u64, 4), result.buckets[0].doc_count);
    try std.testing.expectEqual(@as(u64, 6), result.other_docs);
    try std.testing.expectEqual(@as(u128, 16), result.buckets[0].children[0].stats.?.sum.unsigned);
    try std.testing.expectEqual(@as(f64, 5), result.buckets[0].children[0].stats.?.variance_population.?);
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, .{ .root = .match_all }, &requests, .{ .segment_partials = true, .max_nodes = 3 }));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, .{ .root = .match_all }, &requests, .{ .segment_partials = true, .max_work = 30 }));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, .{ .root = .match_all }, &requests, .{ .segment_partials = true, .max_bytes = 1000 }));
}
test "aggregation tree filters overlap empty nested and snapshot reduction" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "n", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, io, path, &definition);
    defer writer.deinit();
    for ([_][]const u8{ "1", "5", "9" }) |v| {
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = v }} });
        try writer.flushSegment();
    }
    try writer.commit();
    var reader = try Reader.open(a, io, path);
    defer reader.deinit();
    const all: zs.search.Query = .{ .root = .match_all };
    const high: zs.search.Query = .{ .root = .{ .range = .{ .field = 0, .min = 5, .max = 9 } } };
    const filters = [_]Filter{ .{ .name = "all", .query = all }, .{ .name = "high", .query = high }, .{ .name = "empty", .query = .{ .root = .match_none } } };
    const nested = [_]Request{.{ .name = "inner", .kind = .{ .filters = &filters }, .children = &.{.{ .name = "sum", .field = 0, .kind = .{ .stats = .{} } }} }};
    const requests = [_]Request{.{ .name = "outer", .kind = .{ .filters = &filters }, .children = &nested }};
    var direct = try reader.aggregateTree(a, all, &requests, .{});
    defer direct.deinit();
    var reduced = try reader.aggregateTree(a, all, &requests, .{ .segment_partials = true });
    defer reduced.deinit();
    try std.testing.expectEqualDeep(direct.aggregations, reduced.aggregations);
    const buckets = reduced.aggregations[0].buckets;
    try std.testing.expectEqualStrings("high", buckets[1].key.filter);
    try std.testing.expectEqual(@as(u64, 3), buckets[0].doc_count);
    try std.testing.expectEqual(@as(u64, 2), buckets[1].doc_count);
    try std.testing.expectEqual(@as(u64, 0), buckets[2].doc_count);
    try std.testing.expectEqual(@as(u128, 14), buckets[1].children[0].buckets[0].children[0].stats.?.sum.unsigned);
    try std.testing.expectEqual(@as(u64, 0), buckets[2].children[0].buckets[0].children[0].stats.?.count);
    _ = try writer.deleteQuery(high);
    try writer.commit();
    var current = try Reader.open(a, io, path);
    defer current.deinit();
    var after = try current.aggregateTree(a, all, &requests, .{ .segment_partials = true });
    defer after.deinit();
    try std.testing.expectEqual(@as(u64, 1), after.aggregations[0].buckets[0].doc_count);
    try std.testing.expectEqual(@as(u64, 0), after.aggregations[0].buckets[1].doc_count);
    var old = try reader.aggregateTree(a, high, &requests, .{});
    defer old.deinit();
    try std.testing.expectEqual(@as(u64, 2), old.aggregations[0].buckets[0].doc_count);
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, all, &requests, .{ .max_work = 2 }));
    const duplicate = [_]Request{.{ .name = "f", .kind = .{ .filters = &.{ filters[0], filters[0] } } }};
    try std.testing.expectError(error.DuplicateAggregationName, reader.aggregateTree(a, all, &duplicate, .{}));
}
test "aggregation tree escaped facet components persist update delete merge and own results" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "id", .type = .string });
    _ = try definition.addField(.{ .name = "path", .type = .string, .indexed = false, .fast = true, .multi_valued = true });
    _ = try definition.addField(.{ .name = "n", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, io, path, &definition);
    defer writer.deinit();
    const first = try zs.facet_path.encode(a, &.{ "한/글", "a\\b", "leaf" });
    defer a.free(first);
    const second = try zs.facet_path.encode(a, &.{ "한/글", "a\\b", "other" });
    defer a.free(second);
    for ([_][]const u8{ "one", "two" }) |id| {
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = id },     .{ .field_id = 1, .value = first },
            .{ .field_id = 1, .value = second }, .{ .field_id = 1, .value = first },
            .{ .field_id = 2, .value = "7" },
        } });
        try writer.flushSegment();
    }
    try writer.commit();
    const all: zs.search.Query = .{ .root = .match_all };
    const one: zs.search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "one" } } };
    const requests = [_]Request{.{
        .name = "paths",
        .field = 1,
        .kind = .{ .facet = .{ .root = "/한\\/글", .encoding = .escaped, .terms = .{ .order = .key_asc } } },
        .children = &.{.{ .name = "metric", .field = 2, .kind = .{ .stats = .{} } }},
    }};
    var retained: Result = undefined;
    {
        var old = try Reader.open(a, io, path);
        defer old.deinit();
        var direct = try old.aggregateTree(a, all, &requests, .{});
        defer direct.deinit();
        retained = try old.aggregateTree(a, all, &requests, .{ .segment_partials = true });
        errdefer retained.deinit();
        try std.testing.expectEqualDeep(direct.aggregations, retained.aggregations);
        try std.testing.expectEqual(@as(usize, 1), retained.aggregations[0].buckets.len);
        const bucket = retained.aggregations[0].buckets[0];
        try std.testing.expectEqualStrings("/한\\/글/a\\\\b", bucket.key.term);
        try std.testing.expectEqual(@as(u64, 2), bucket.doc_count);
        try std.testing.expectEqual(@as(u64, 4), bucket.value_count);
        try std.testing.expectEqual(@as(u128, 14), bucket.children[0].stats.?.sum.unsigned);
        try std.testing.expectEqual(@as(usize, 1), try writer.deleteQuery(one));
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "one" }, .{ .field_id = 1, .value = "/한\\/글/new\\/child" }, .{ .field_id = 2, .value = "10" } } });
        try std.testing.expectEqual(@as(usize, 1), try writer.deleteExactTerm("id", "two"));
        try writer.optimize();
        try writer.commit();
        var current = try Reader.open(a, io, path);
        defer current.deinit();
        var updated = try current.aggregateTree(a, all, &requests, .{ .segment_partials = true });
        defer updated.deinit();
        try std.testing.expectEqual(@as(usize, 1), updated.aggregations[0].buckets.len);
        try std.testing.expectEqualStrings("/한\\/글/new\\/child", updated.aggregations[0].buckets[0].key.term);
        try std.testing.expectEqual(@as(u64, 1), updated.aggregations[0].buckets[0].doc_count);
        var again = try old.aggregateTree(a, all, &requests, .{});
        defer again.deinit();
        try std.testing.expectEqualDeep(retained.aggregations, again.aggregations);
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_bytes = 1 }));
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_work = 2 }));
    }
    defer retained.deinit();
    try std.testing.expectEqualStrings("/한\\/글/a\\\\b", retained.aggregations[0].buckets[0].key.term);
    // Bad encoded column values fail when visited, rather than becoming wrong ancestors.
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 1, .value = "/bad\\q" }} });
    try writer.commit();
    var invalid = try Reader.open(a, io, path);
    defer invalid.deinit();
    try std.testing.expectError(error.InvalidFacetPath, invalid.aggregateTree(a, all, &requests, .{}));
}
test "aggregation results retain emitted output rather than collector scratch" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "key", .type = .string, .fast = true, .indexed = false });
    _ = try definition.addField(.{ .name = "value", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, io, path, &definition);
    defer writer.deinit();
    for (0..256) |id| {
        var text: [768]u8 = @splat('k');
        _ = try std.fmt.bufPrint(text[0..4], "{d:0>4}", .{id});
        var number: [16]u8 = undefined;
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = &text },
            .{ .field_id = 1, .value = try std.fmt.bufPrint(&number, "{d}", .{id}) },
        } });
        if (id % 64 == 63) try writer.flushSegment();
    }
    try writer.commit();
    var terms_memory = Budget{ .backing = a, .max_bytes = 16 * 1024 * 1024, .refund = true };
    var tree_memory = Budget{ .backing = a, .max_bytes = 16 * 1024 * 1024, .refund = true };
    // Disable in-place resize so the successful run identifies a deterministic
    // final backing allocation in compact output, after collection has finished.
    var terms_allocations = std.testing.FailingAllocator.init(terms_memory.allocator(), .{ .resize_fail_index = 0 });
    var tree_allocations = std.testing.FailingAllocator.init(tree_memory.allocator(), .{ .resize_fail_index = 0 });
    var retained_terms: ?terms_mod.Result = null;
    defer if (retained_terms) |*value| value.deinit();
    var retained_tree: ?Result = null;
    defer if (retained_tree) |*value| value.deinit();
    {
        var reader = try Reader.open(a, io, path);
        defer reader.deinit();
        retained_terms = try reader.aggregateTerms(terms_allocations.allocator(), .{ .root = .match_all }, 0, .{ .limit = 1, .order = .key_asc });
        const requests = [_]Request{.{ .name = "keys", .field = 0, .kind = .{ .terms = .{ .limit = 1, .order = .key_asc } }, .children = &.{
            .{ .name = "percentiles", .field = 1, .kind = .{ .percentiles = .{ .percents = &.{ 0, 50, 100 } } } },
            .{ .name = "hit", .kind = .{ .top_hits = .{ .size = 1, .sorts = &.{.{ .field = 0, .kind = .string }}, .fields = &.{0} } } },
        } }};
        retained_tree = try reader.aggregateTree(tree_allocations.allocator(), .{ .root = .match_all }, &requests, .{ .max_bytes = 8 * 1024 * 1024 });
        var failed_terms = std.testing.FailingAllocator.init(a, .{ .fail_index = terms_allocations.alloc_index - 1, .resize_fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, reader.aggregateTerms(failed_terms.allocator(), .{ .root = .match_all }, 0, .{ .limit = 1, .order = .key_asc }));
        try std.testing.expect(failed_terms.has_induced_failure);
        try std.testing.expectEqual(failed_terms.allocated_bytes, failed_terms.freed_bytes);
        var failed_tree = std.testing.FailingAllocator.init(a, .{ .fail_index = tree_allocations.alloc_index - 1, .resize_fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, reader.aggregateTree(failed_tree.allocator(), .{ .root = .match_all }, &requests, .{ .max_bytes = 8 * 1024 * 1024 }));
        try std.testing.expect(failed_tree.has_induced_failure);
        try std.testing.expectEqual(failed_tree.allocated_bytes, failed_tree.freed_bytes);
    }
    try std.testing.expect(terms_memory.peak_bytes > 128 * 1024);
    try std.testing.expect(tree_memory.peak_bytes > 128 * 1024);
    try std.testing.expect(terms_memory.requested < 32 * 1024);
    try std.testing.expect(tree_memory.requested < 32 * 1024);
    try std.testing.expectEqual(@as(u64, 255), retained_terms.?.other_docs);
    try std.testing.expectEqualStrings("0000", retained_terms.?.buckets[0].key[0..4]);
    const output = retained_tree.?.aggregations[0];
    try std.testing.expectEqual(@as(u64, 255), output.other_docs);
    const bucket = output.buckets[0];
    try std.testing.expectEqualStrings(retained_terms.?.buckets[0].key, bucket.key.term);
    for (bucket.children[0].percentiles.?) |percentile| try std.testing.expectEqual(@as(f128, 0), percentile.value.?);
    const hit = bucket.children[1].top_hits.?[0];
    try std.testing.expectEqualStrings(bucket.key.term, hit.sort_values[0].text);
    try std.testing.expectEqualStrings(bucket.key.term, hit.fields[0].values[0].text);
    retained_terms.?.deinit();
    retained_terms = null;
    retained_tree.?.deinit();
    retained_tree = null;
    try std.testing.expectEqual(@as(usize, 0), terms_memory.requested);
    try std.testing.expectEqual(@as(usize, 0), tree_memory.requested);
}
test "ZS-457 Core Context.validate rejects terms shard_size == 0" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var s = schema.Schema.init(a);
    defer s.deinit();
    _ = try s.addField(.{ .name = "k", .type = .string, .fast = true });
    const Writer = @import("../index/write/writer.zig").IndexWriter;
    var w = try Writer.create(a, io, path, &s);
    defer w.deinit();
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a" }} });
    try w.commit();
    var reader = try Reader.open(a, io, path);
    defer reader.deinit();
    const bad = [_]Request{.{ .name = "t", .field = 0, .kind = .{ .terms = .{ .limit = 0, .shard_size = 0 } } }};
    try std.testing.expectError(error.InvalidQuery, reader.aggregateTree(a, .{ .root = .match_all }, &bad, .{}));
}
