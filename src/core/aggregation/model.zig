//! Aggregation request/result contracts, independent of tree execution and Reader.
//! Public aggregation modules re-export these same types; no alternate model exists.
const stats = @import("numeric.zig");
const ranges = @import("ranges.zig");
const histogram = @import("histogram.zig");
const Percentiles = @import("percentiles.zig");
const Tuples = @import("tuple.zig");
const Cardinality = @import("cardinality.zig");
const terms_mod = @import("terms.zig");
const facet_path_mod = @import("facet_path.zig");
const search_mod = @import("../query/model.zig");
const source_mod = @import("../json/source.zig");
const nested_mod = @import("../json/nested.zig");
const spatial_source_mod = @import("../spatial/source.zig");
const script_mod = @import("../script/bindings.zig");
const schema_mod = @import("../model/schema.zig");
const values_source_mod = @import("../values/source.zig");
const std = @import("std");
const spill_mod = @import("spill.zig");
const Schema = schema_mod.Schema;
const search = search_mod;

pub const TopHits = struct {
    pub const Projection = struct {
        field: u16,
        json: ?source_mod.Binding = null,
        spatial: ?spatial_source_mod.Binding = null,
        stored: bool = false,
        pub fn jsonStringify(self: Projection, writer: anytype) !void {
            try writer.beginObject();
            inline for (.{ "field", "json", "stored" }) |name| {
                try writer.objectField(name);
                try writer.write(@field(self, name));
            }
            if (self.spatial) |binding| {
                try writer.objectField("spatial");
                try writer.write(binding);
            }
            try writer.endObject();
        }
    };
    fn sameProjection(x: Projection, y: Projection) bool {
        if (x.field != y.field or x.stored != y.stored) return false;
        if ((x.spatial == null) != (y.spatial == null)) return false;
        if (x.spatial) |b| if (!b.eql(y.spatial.?)) return false;
        const a = x.json orelse return y.json == null;
        const b = y.json orelse return false;
        if (a.type != b.type or a.path.len != b.path.len) return false;
        for (a.path, b.path) |first, second| if (!std.mem.eql(u8, first, second)) return false;
        return true;
    }
    pub const Options = struct {
        sorts: []const search.SortSpec = &.{},
        fields: []const u16 = &.{},
        projections: []const Projection = &.{},
        size: usize = 3,
        from: usize = 0,
        pub fn needsScore(self: @This()) bool {
            if (self.sorts.len == 0) return true;
            for (self.sorts) |spec| if (spec.kind == .score) return true;
            return false;
        }
        pub fn capacity(self: @This()) !usize {
            const n = std.math.add(usize, self.from, self.size) catch return error.QueryTooComplex;
            if (n > 10000) return error.QueryTooComplex;
            return n;
        }
        pub fn validate(self: @This(), schema: *const Schema) !void {
            _ = try self.capacity();
            if (self.sorts.len > 64 or self.fields.len +| self.projections.len > 64) return error.InvalidQuery;
            for (self.sorts) |spec| {
                if (spec.kind == .score) {
                    if (spec.json != null or spec.spatial != null) return error.InvalidQuery;
                    continue;
                }
                if (spec.field >= schema.numFields()) return error.UnknownField;
                const f = try values_source_mod.field(schema, spec.field, spec.json, spec.spatial);
                if (spec.kind == .numeric and !f.type.isNumeric()) return error.NotNumericField;
                if (spec.kind == .string and (!f.fast or (f.type != .text and f.type != .string))) return error.NotStringFastField;
            }
            for (self.fields, 0..) |fid, i| {
                if (fid >= schema.numFields()) return error.UnknownField;
                const f = schema.field(fid);
                if (!f.type.isNumeric() and (!f.fast or (f.type != .text and f.type != .string))) return error.InvalidQuery;
                for (self.fields[0..i]) |prior| if (prior == fid) return error.InvalidQuery;
            }
            for (self.projections, 0..) |p, i| {
                const f = try values_source_mod.field(schema, p.field, p.json, p.spatial);
                if (p.stored) {
                    if (p.json != null or p.spatial != null or !schema.field(p.field).stored) return error.InvalidQuery;
                } else if (!((f.type == .binary or f.type == .json) and p.json == null and p.spatial == null) and !f.type.isNumeric() and (!f.fast or (f.type != .text and f.type != .string))) return error.InvalidQuery;
                for (self.projections[0..i]) |prior| if (sameProjection(prior, p)) return error.InvalidQuery;
                if (p.json == null and p.spatial == null and !p.stored) for (self.fields) |fid| if (fid == p.field) return error.InvalidQuery;
            }
        }
    };
    pub const Value = union(enum) { numeric: u64, text: []const u8, binary: []const u8 };
    pub const Field = struct { field: u16, json: ?source_mod.Binding = null, spatial: ?spatial_source_mod.Binding = null, stored: bool = false, values: []const Value };
    pub const Hit = struct { segment_ord: u32, doc_id: u32, score: ?f32 = null, sort_values: []const search.SortValue, fields: []const Field };
};

pub const Pipeline = struct {
    pub const Operation = enum { sum_bucket, avg_bucket, min_bucket, max_bucket, cumulative_sum, derivative, moving_average };
    pub const Metric = enum { count, sum, min, max, average, cardinality, script_value };
    pub const Step = struct { aggregation: []const u8, bucket: union(enum) { key: []const u8, index: usize } };
    pub const Source = union(enum) {
        doc_count: void,
        value_count: void,
        metric: struct { child: []const u8, metric: Metric, path: []const Step = &.{} },
        /// Must name an earlier series pipeline; cycles/forward references are invalid.
        pipeline: []const u8,
    };
    pub const Request = struct {
        name: []const u8,
        source: Source,
        operation: Operation,
        gap: enum { skip, insert_zero } = .skip,
        window: usize = 3,
        /// Transform the selected scalar with input[0] before applying the reducer.
        script: ?script_mod.Program = null,
        continuation: ?State = null,
        continuation_by_parent: []const State = &.{},
    };
    pub const State = struct {
        snapshot: [32]u8 = @splat(0),
        scope: [32]u8 = @splat(0),
        /// Binds the complete pipeline plan and this reducer's ordinal within it.
        plan: [32]u8 = @splat(0),
        after: []const u8 = "",
        sum: f128 = 0,
        correction: f128 = 0,
        previous: ?f128 = null,
        extreme: ?f128 = null,
        count: usize = 0,
        position: usize = 0,
        window: []const f128 = &.{},
    };
    pub const Output = struct {
        name: []const u8,
        scope: enum { emitted_buckets, paged_prefix } = .emitted_buckets,
        value: ?f128 = null,
        values: []const ?f128 = &.{},
        state: State = .{},
    };
};

pub const MetricOrder = struct {
    child: []const u8,
    metric: enum { count, sum, min, max, average, variance_population, variance_sample, stddev_population, stddev_sample, percentile, cardinality, script_value },
    percent: ?f64 = null,
    direction: enum { asc, desc } = .desc,
};
pub const TermsOptions = struct {
    limit: usize = 10,
    order: @FieldType(terms_mod.Options, "order") = .count_desc,
    metric_order: ?MetricOrder = null,
    /// Explicit opt-in per-shard truncation budget (`null` = 100% exact default).
    shard_size: ?usize = null,
};
pub const FacetOptions = struct { root: []const u8 = "/", depth: usize = 1, encoding: facet_path_mod.Encoding = .raw, terms: TermsOptions = .{} };

pub const Filter = struct { name: []const u8, query: search_mod.Query };
pub const NestedOptions = struct {
    /// Canonical object path segments from the JSON field root (empty selects root).
    path: []const []const u8,
    /// Optional correlated nested predicate evaluated per object scope.
    filter: ?nested_mod.Filter = null,
};

pub const Request = struct {
    name: []const u8,
    /// Ignored for filters, scripted metrics and tuple sources, which bind their own fields.
    field: u16 = 0,
    json: ?source_mod.Binding = null,
    spatial: ?spatial_source_mod.Binding = null,
    kind: union(enum) {
        filters: []const Filter,
        nested: NestedOptions,
        stats: struct { extended: bool = false, script: ?script_mod.Document = null },
        scripted_metric: script_mod.Metric,
        cardinality: Cardinality.Options,
        percentiles: Percentiles.Options,
        top_hits: TopHits.Options,
        terms: TermsOptions,
        multi_terms: Tuples.Options,
        composite: Tuples.Options,
        facet: FacetOptions,
        ranges: []const ranges.Range,
        histogram: histogram.Options,
    },
    children: []const Request = &.{},
    pipelines: []const Pipeline.Request = &.{},
};
pub const Options = struct {
    /// Optional external count runs; borrowed configuration for this call.
    spill: ?*const spill_mod.Options = null,
    /// Collect isolated segment states and reduce before any bucket truncation.
    segment_partials: bool = false,
    /// 1 is sequential; 2..16 collect independent segments concurrently.
    /// Remaining budgets are reserved equally within each bounded batch.
    /// Reader/prepared query/requests must remain alive and immutable until return.
    /// Custom callbacks (including calendar providers) must support concurrent reads.
    /// Limits count requested allocations, not arena/page/OS thread overhead.
    parallel_workers: usize = 1,
    max_bytes: usize = 64 * 1024 * 1024,
    max_work: usize = 10_000_000,
    /// Borrowed until the call returns, including all joined workers.
    cancelled: ?*const std.atomic.Value(bool) = null,
    max_buckets: usize = 100_000,
    max_nodes: usize = 100_000,
    max_depth: usize = 16,
    /// Composite pages: bounded key discovery then replay for exact children.
    /// Sequential only; one bounded discovery pass per composite depth, then replay.
    streaming_composite: bool = false,
};
pub fn validateOptions(options: Options) !void {
    if (options.parallel_workers == 0 or options.parallel_workers > 16 or options.max_bytes == 0 or options.max_work == 0 or options.max_nodes == 0 or options.max_buckets == 0 or options.max_depth == 0) return error.InvalidQuery;
}
pub const Key = union(enum) { filter: []const u8, term: []const u8, tuple: []const u8, range: usize, histogram: histogram.Key };
pub const Bucket = struct { key: Key, doc_count: u64, value_count: u64, children: []const Output };
pub const Output = struct {
    name: []const u8,
    matched_docs: u64,
    missing_docs: u64,
    other_docs: u64 = 0,
    other_docs_exact: bool = true,
    stats: ?stats.Result = null,
    scripted_metric: ?script_mod.MetricResult = null,
    cardinality: ?u64 = null,
    cardinality_approximate: bool = false,
    percentiles: ?[]const Percentiles.Value = null,
    /// True only when percentiles were explicitly requested in tdigest mode.
    /// Compression is a resource/accuracy tradeoff, not an error guarantee.
    percentiles_approximate: bool = false,
    value_count: ?u64 = null,
    top_hits: ?[]const TopHits.Hit = null,
    snapshot: ?[32]u8 = null,
    next: ?Tuples.Cursor = null,
    buckets: []const Bucket = &.{},
    pipelines: []const Pipeline.Output = &.{},
};
pub const Result = struct {
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    aggregations: []const Output,
    pub fn deinit(self: *Result) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};
