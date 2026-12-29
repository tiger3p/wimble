//! Raw typed execution descriptors. Preparation copies descriptors and owned bytes.
pub const values = @import("../../values/local.zig");
pub const ValueRef = values.ValueRef;
pub const Binding = values.Binding;
pub const Type = values.Type;
pub const Scalar = values.Scalar;
pub const Address = values.Address;
pub const PreparedColumns = values.PreparedColumns;
pub const OwnedColumnSet = values.OwnedColumnSet;
pub const CandidateRows = @import("rows.zig").CandidateRows;
pub const OwnedRows = @import("rows.zig").OwnedRows;
pub const PreparedQuery = @import("../../index/read/reader.zig").PreparedQuery;
pub const PreparedMembership = @import("../membership.zig").PreparedMembership;
pub const PreparedVectorQuery = @import("vector.zig").PreparedVectorQuery;
pub const Source = union(enum) { query: *const PreparedQuery, rows: *const CandidateRows, vector: *const PreparedVectorQuery };
pub const UnaryOp = enum { negate, abs, ln, log10, log1p, exp, sqrt };
pub const DecayKind = enum { exp, gauss, linear };
pub const Decay = struct { kind: DecayKind, input: u32, origin: f64, scale: f64, offset: f64 = 0.0, decay: f64 = 0.5 };
pub const Clamp = struct { input: u32, min: f64, max: f64 };
pub const ConditionOp = enum { eq, ne, lt, le, gt, ge };
pub const Conditional = struct { left: u32, op: ConditionOp, right: u32, then_expr: u32, else_expr: u32 };
pub const Expression = union(enum) {
    score,
    value: Binding,
    constant: struct { type: Type, value: ?Scalar },
    unary: struct { op: UnaryOp, input: u32 },
    arithmetic: struct { op: enum { add, sub, mul, div, min, max, coalesce }, left: u32, right: u32 },
    clamp: Clamp,
    decay: Decay,
    conditional: Conditional,
};
pub const Predicate = union(enum) {
    exists: Binding,
    compare: struct { left: Binding, right: Scalar, op: ConditionOp },
    compare_bindings: struct { left: Binding, right: Binding, op: ConditionOp },
    not: u32,
    conjunction: struct { left: u32, right: u32 },
    disjunction: struct { left: u32, right: u32 },
};
pub const OrderTerm = struct { key: union(enum) { score, value: Binding }, desc: bool = false, missing_first: bool = false };
pub const TieInput = struct { namespace: []const u8, key: Binding, domain: []const Address };
pub const FrameInputs = struct {
    source: Source,
    score_context: [32]u8,
    score: ?Binding = null,
    /// Optional prepared membership filter for `.vector` sources, streamed in a
    /// single pass without materializing a dense per-segment bitmap.
    filter: ?*const PreparedQuery = null,
    membership: ?*const PreparedMembership = null,
    columns: ?*const PreparedColumns = null,
    expressions: []const Expression = &.{},
    predicates: []const Predicate = &.{},
    order: []const OrderTerm = &.{},
    tie: *const @import("tie.zig").PreparedTieOrder,
};
pub const ValueAggregate = struct {
    kind: enum { count, sum, min, max, avg, terms, histogram, date_histogram, cardinality },
    binding: Binding,
    population: enum { selected, all_values } = .selected,
    interval: ?f64 = null,
    offset: f64 = 0.0,
    precision: u8 = 12,
};
pub const max_collapse_inner_hits: u32 = 16;
pub const Collapse = struct {
    binding: Binding,
    inner_hits: u32 = 1,
};
pub const DocVisitor = struct {
    ctx: *anyopaque,
    visit: *const fn (*anyopaque, usize, u32, f32) anyerror!void,
};
pub const CollectRequest = struct {
    limit: usize,
    exact_count: bool = false,
    /// Whole matched population, before after/TopK; Result owns the addresses.
    matched_addresses: bool = false,
    aggregates: []const ValueAggregate = &.{},
    projection: []const Binding = &.{},
    collapse: ?Collapse = null,
    /// Minimum final score threshold for Top-K hit inclusion (must be finite when set).
    min_score: ?f32 = null,
    /// Optional streaming visitor invoked once per matched live document (after
    /// membership & predicates and final score computation, before min_score/Top-K).
    doc_visitor: ?DocVisitor = null,
};
pub const Budget = struct {
    pub fn charge(_: @This(), amount: usize) !void {
        try @import("../../runtime/execution.zig").charge(amount);
    }
};
