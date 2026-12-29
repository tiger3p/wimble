//! Prepared frame owns immutable inputs, bindings and canonical ordering evidence.
const std = @import("std");
const model = @import("model.zig");
const values = model.values;
const reader_mod = @import("../../index/read/reader.zig");
const program = @import("../../script/program.zig");
const execution = @import("../../runtime/execution.zig");
const A = std.mem.Allocator;
const bind = @import("bindings.zig").bind;
const bindRow = @import("bindings.zig").bindRow;
pub const Bound = values.Bound;
pub const Scalar = model.Scalar;
pub const CompareMode = enum { float, integer, exact };
pub const BoundExpression = union(enum) {
    score,
    value: Bound,
    constant: ?Scalar,
    unary: struct { op: model.UnaryOp, input: u32, float_program: ?*const program.Prepared },
    arithmetic: struct { op: @FieldType(@FieldType(model.Expression, "arithmetic"), "op"), left: u32, right: u32, float_program: ?*const program.Prepared },
    clamp: model.Clamp,
    decay: model.Decay,
    conditional: struct {
        left: u32,
        op: model.ConditionOp,
        right: u32,
        then_expr: u32,
        else_expr: u32,
        compare_mode: CompareMode,
        result_mode: CompareMode,
    },
};
pub const BoundPredicate = union(enum) {
    exists: Bound,
    compare: struct { left: Bound, right: Scalar, op: model.ConditionOp },
    compare_bindings: struct { left: Bound, right: Bound, op: model.ConditionOp, compare_mode: CompareMode },
    not: u32,
    conjunction: struct { left: u32, right: u32 },
    disjunction: struct { left: u32, right: u32 },
};
fn resolveCompareMode(lt: model.Type, rt: model.Type) ?CompareMode {
    if (lt.numeric() and rt.numeric()) {
        const flt = lt.kind == .f32 or lt.kind == .f64 or lt.kind == .real or rt.kind == .f32 or rt.kind == .f64 or rt.kind == .real;
        return if (flt) .float else .integer;
    }
    if (lt.kind == rt.kind) return .exact;
    return null;
}
pub const Order = struct { binding: ?Bound, desc: bool, missing_first: bool };
pub const ExecutionFrame = opaque {
    const Data = struct {
        allocator: A,
        arena: std.heap.ArenaAllocator,
        snapshot: [32]u8,
        score_context: [32]u8,
        identity: [32]u8,
        source: union(enum) { query: reader_mod.PreparedQuery, rows: *model.CandidateRows, vector: *model.PreparedVectorQuery },
        filter: ?reader_mod.PreparedQuery = null,
        columns: ?*model.PreparedColumns = null,
        membership: ?*model.PreparedMembership = null,
        expressions: []const BoundExpression = &.{},
        eager_expr: []const bool = &.{},
        score: ?Bound = null,
        types: []const model.Type = &.{},
        predicates: []const BoundPredicate = &.{},
        predicates_use_score: bool = false,
        order: []const Order = &.{},
        tie: *@import("tie.zig").PreparedTieOrder,
    };
    fn data(self: *const ExecutionFrame) *const Data {
        return @ptrCast(@alignCast(self));
    }
    /// Read-only execution view. Ownership and allocator authority stay private.
    pub const View = struct {
        snapshot: [32]u8,
        score_context: [32]u8,
        identity: [32]u8,
        source: model.Source,
        filter: ?*const model.PreparedQuery,
        columns: ?*const model.PreparedColumns,
        membership: ?*const model.PreparedMembership,
        expressions: []const BoundExpression,
        eager_expr: []const bool,
        score: ?Bound,
        types: []const model.Type,
        predicates: []const BoundPredicate,
        predicates_use_score: bool,
        order: []const Order,
        tie: *const @import("tie.zig").PreparedTieOrder,
    };
    pub fn borrow(self: *const ExecutionFrame) View {
        const d = self.data();
        return .{ .snapshot = d.snapshot, .score_context = d.score_context, .identity = d.identity, .source = switch (d.source) {
            .query => |*q| .{ .query = q },
            .rows => |r| .{ .rows = r },
            .vector => |v| .{ .vector = v },
        }, .filter = if (d.filter) |*f| f else null, .columns = d.columns, .membership = d.membership, .score = d.score, .expressions = d.expressions, .eager_expr = d.eager_expr, .types = d.types, .predicates = d.predicates, .predicates_use_score = d.predicates_use_score, .order = d.order, .tie = d.tie };
    }
    pub fn prepare(a: A, reader: *const reader_mod.IndexReader, input: model.FrameInputs) !*ExecutionFrame {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const storage = arena.allocator();
        const d = try a.create(Data);
        errdefer a.destroy(d);
        d.* = .{ .allocator = a, .arena = undefined, .snapshot = reader.snapshot_hash, .score_context = input.score_context, .identity = undefined, .source = undefined, .tie = undefined };
        if (input.filter != null and input.source != .vector) return error.InvalidQuery;
        switch (input.source) {
            .vector => |query| {
                if (!std.mem.eql(u8, &query.snapshot(), &reader.snapshot_hash)) return error.StalePreparedQuery;
                d.source = .{ .vector = try query.retain() };
            },
            .query => |query| {
                if (!std.mem.eql(u8, &query.snapshot(), &reader.snapshot_hash)) return error.StalePreparedQuery;
                if (query.demand() == .membership) return error.UnpreparedScore;
                d.source = .{ .query = try query.retain() };
            },
            .rows => |rows| {
                if (!std.mem.eql(u8, &rows.snapshot(), &reader.snapshot_hash) or !std.mem.eql(u8, &rows.scoreContext(), &input.score_context)) return error.StaleCandidates;
                if (rows.scores() == null and input.score == null) for (input.order) |order| {
                    if (order.key == .score) return error.UnpreparedScore;
                };
                d.source = .{ .rows = try rows.retain() };
            },
        }
        errdefer switch (d.source) {
            .query => |*q| q.deinit(),
            .rows => |rows| rows.release(),
            .vector => |vector| vector.release(),
        };
        if (input.filter) |filter| {
            if (!std.mem.eql(u8, &filter.snapshot(), &reader.snapshot_hash)) return error.StalePreparedQuery;
            d.filter = try filter.retain();
        }
        errdefer if (d.filter) |*filter| filter.deinit();
        if (input.columns) |columns| {
            if (!std.mem.eql(u8, &columns.snapshot(), &reader.snapshot_hash)) return error.StaleColumns;
            d.columns = try columns.retain();
        }
        errdefer if (d.columns) |columns| columns.release();
        if (input.membership) |membership| {
            if (!std.mem.eql(u8, &membership.snapshot(), &reader.snapshot_hash)) return error.StaleMembership;
            d.membership = try membership.retain();
        }
        errdefer if (d.membership) |membership| membership.release();
        const expressions = try storage.alloc(BoundExpression, input.expressions.len);
        const types = try storage.alloc(model.Type, input.expressions.len);
        for (input.expressions, expressions, types, 0..) |expression, *bound, *kind, i| {
            try execution.charge(1);
            const prefix = types[0..i];
            switch (expression) {
                .score => {
                    if (d.source == .rows and d.source.rows.scores() == null) return error.UnpreparedScore;
                    bound.* = .score;
                    kind.* = .{ .kind = .real };
                },
                .value => |raw| {
                    var value = try bind(storage, reader, d.columns, prefix, raw);
                    value.type = try value.type.clone(storage);
                    bound.* = .{ .value = value };
                    kind.* = value.type;
                    kind.multi = false;
                },
                .constant => |raw| {
                    if (raw.type.multi) return error.InvalidExpression;
                    if (raw.value) |v| try values.validate(raw.type, v);
                    kind.* = try raw.type.clone(storage);
                    bound.* = .{ .constant = if (raw.value) |v| try v.clone(storage) else null };
                },
                .unary => |raw| {
                    if (raw.input >= i or !types[raw.input].numeric()) return error.InvalidExpression;
                    const source = types[raw.input].kind;
                    const always_float = switch (raw.op) {
                        .ln, .log10, .log1p, .exp, .sqrt => true,
                        .negate, .abs => false,
                    };
                    const floating = always_float or source == .f32 or source == .f64 or source == .real;
                    kind.* = .{ .kind = if (floating) .real else .integer };
                    const op: program.Instruction = switch (raw.op) {
                        .negate => .negate,
                        .abs => .abs,
                        .ln => .ln,
                        .log10 => .log10,
                        .log1p => .log1p,
                        .exp => .exp,
                        .sqrt => .sqrt,
                    };
                    bound.* = .{ .unary = .{ .op = raw.op, .input = raw.input, .float_program = if (floating) try program.prepare(storage, .{ .code = &.{ .{ .input = 0 }, op } }, 1, model.Budget{}) else null } };
                },
                .arithmetic => |raw| {
                    if (raw.left >= i or raw.right >= i or !types[raw.left].numeric() or !types[raw.right].numeric()) return error.InvalidExpression;
                    const left = types[raw.left].kind;
                    const right = types[raw.right].kind;
                    const floating = left == .f32 or left == .f64 or left == .real or right == .f32 or right == .f64 or right == .real;
                    kind.* = .{ .kind = if (floating) .real else .integer };
                    const op: program.Instruction = switch (raw.op) {
                        .add => .add,
                        .sub => .sub,
                        .mul => .mul,
                        .div => .div,
                        .min => .min,
                        .max => .max,
                        .coalesce => .coalesce,
                    };
                    bound.* = .{ .arithmetic = .{ .op = raw.op, .left = raw.left, .right = raw.right, .float_program = if (floating) try program.prepare(storage, .{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, op } }, 2, model.Budget{}) else null } };
                },
                .clamp => |raw| {
                    if (raw.input >= i or !types[raw.input].numeric()) return error.InvalidExpression;
                    if (!std.math.isFinite(raw.min) or !std.math.isFinite(raw.max) or raw.min > raw.max) return error.InvalidExpression;
                    kind.* = .{ .kind = .real };
                    bound.* = .{ .clamp = raw };
                },
                .decay => |raw| {
                    if (raw.input >= i or !types[raw.input].numeric()) return error.InvalidExpression;
                    if (!std.math.isFinite(raw.origin) or !std.math.isFinite(raw.scale) or raw.scale <= 0 or !std.math.isFinite(raw.offset) or raw.offset < 0 or !std.math.isFinite(raw.decay) or raw.decay <= 0 or raw.decay >= 1) return error.InvalidExpression;
                    kind.* = .{ .kind = .real };
                    bound.* = .{ .decay = raw };
                },
                .conditional => |raw| {
                    if (raw.left >= i or raw.right >= i or raw.then_expr >= i or raw.else_expr >= i) return error.InvalidExpression;
                    const compare_mode = resolveCompareMode(types[raw.left], types[raw.right]) orelse return error.InvalidExpression;

                    const tt = types[raw.then_expr];
                    const et = types[raw.else_expr];
                    const result_mode: CompareMode = if (tt.kind == .boolean and et.kind == .boolean) blk: {
                        kind.* = tt;
                        break :blk .exact;
                    } else if (tt.numeric() and et.numeric()) blk: {
                        const flt = tt.kind == .f32 or tt.kind == .f64 or tt.kind == .real or et.kind == .f32 or et.kind == .f64 or et.kind == .real;
                        kind.* = .{ .kind = if (flt) .real else .integer };
                        break :blk if (flt) .float else .integer;
                    } else if (tt.kind == et.kind) blk: {
                        kind.* = tt;
                        break :blk .exact;
                    } else return error.InvalidExpression;

                    bound.* = .{ .conditional = .{
                        .left = raw.left,
                        .op = raw.op,
                        .right = raw.right,
                        .then_expr = raw.then_expr,
                        .else_expr = raw.else_expr,
                        .compare_mode = compare_mode,
                        .result_mode = result_mode,
                    } };
                },
            }
        }
        d.expressions = expressions;
        d.types = types;
        if (input.score) |raw| {
            const score = try bind(storage, reader, d.columns, types, raw);
            if (!score.type.numeric()) return error.InvalidScore;
            d.score = score;
        }
        const predicates = try storage.alloc(BoundPredicate, input.predicates.len);
        for (input.predicates, predicates, 0..) |predicate, *bound, i| {
            try execution.charge(1);
            switch (predicate) {
                .exists => |raw| bound.* = .{ .exists = try bindRow(storage, reader, d.columns, types, raw) },
                .compare => |raw| {
                    const left = try bind(storage, reader, d.columns, types, raw.left);
                    try values.validate(left.type, raw.right);
                    bound.* = .{ .compare = .{ .left = left, .right = try raw.right.clone(storage), .op = raw.op } };
                },
                .compare_bindings => |raw| {
                    const left = try bind(storage, reader, d.columns, types, raw.left);
                    const right = try bind(storage, reader, d.columns, types, raw.right);
                    const compare_mode = resolveCompareMode(left.type, right.type) orelse return error.InvalidPredicate;
                    bound.* = .{ .compare_bindings = .{ .left = left, .right = right, .op = raw.op, .compare_mode = compare_mode } };
                },
                .not => |index| {
                    if (index >= i) return error.InvalidPredicate;
                    bound.* = .{ .not = index };
                },
                .conjunction => |raw| {
                    if (raw.left >= i or raw.right >= i) return error.InvalidPredicate;
                    bound.* = .{ .conjunction = .{ .left = raw.left, .right = raw.right } };
                },
                .disjunction => |raw| {
                    if (raw.left >= i or raw.right >= i) return error.InvalidPredicate;
                    bound.* = .{ .disjunction = .{ .left = raw.left, .right = raw.right } };
                },
            }
        }
        d.predicates = predicates;
        if (predicates.len != 0) {
            const expr_uses_score = try storage.alloc(bool, expressions.len);
            for (expressions, expr_uses_score) |expr, *u| {
                u.* = switch (expr) {
                    .score => true,
                    .value => |b| b.source == .computed and expr_uses_score[b.source.computed],
                    .unary => |un| expr_uses_score[un.input],
                    .arithmetic => |ar| expr_uses_score[ar.left] or expr_uses_score[ar.right],
                    .clamp => |c| expr_uses_score[c.input],
                    .decay => |dc| expr_uses_score[dc.input],
                    .conditional => |cond| expr_uses_score[cond.left] or expr_uses_score[cond.right] or expr_uses_score[cond.then_expr] or expr_uses_score[cond.else_expr],
                    .constant => false,
                };
            }
            var pred_score = false;
            for (predicates) |pred| switch (pred) {
                .exists => |b| if (b.source == .computed and expr_uses_score[b.source.computed]) {
                    pred_score = true;
                },
                .compare => |c| if (c.left.source == .computed and expr_uses_score[c.left.source.computed]) {
                    pred_score = true;
                },
                .compare_bindings => |c| {
                    if ((c.left.source == .computed and expr_uses_score[c.left.source.computed]) or
                        (c.right.source == .computed and expr_uses_score[c.right.source.computed]))
                    {
                        pred_score = true;
                    }
                },
                else => {},
            };
            d.predicates_use_score = pred_score;
        }
        const orders = try storage.alloc(Order, input.order.len);
        for (input.order, orders) |raw, *order| order.* = .{ .binding = switch (raw.key) {
            .score => null,
            .value => |value| try bind(storage, reader, d.columns, types, value),
        }, .desc = raw.desc, .missing_first = raw.missing_first };
        d.order = orders;
        // Identify top-level/unguarded expressions vs branch-only conditional expressions
        // so untaken `if` branches short-circuit cleanly while unguarded expressions still
        // surface numeric faults deterministically.
        const eager_expr = try storage.alloc(bool, expressions.len);
        @memset(eager_expr, false);
        if (expressions.len != 0) {
            const has_parent = try storage.alloc(bool, expressions.len);
            @memset(has_parent, false);
            for (expressions) |expr| switch (expr) {
                .value => |b| if (b.source == .computed) {
                    has_parent[b.source.computed] = true;
                },
                .unary => |u| has_parent[u.input] = true,
                .arithmetic => |ar| {
                    has_parent[ar.left] = true;
                    has_parent[ar.right] = true;
                },
                .clamp => |c| has_parent[c.input] = true,
                .decay => |dc| has_parent[dc.input] = true,
                .conditional => |cond| {
                    has_parent[cond.left] = true;
                    has_parent[cond.right] = true;
                    has_parent[cond.then_expr] = true;
                    has_parent[cond.else_expr] = true;
                },
                .score, .constant => {},
            };
            // Expressions consumed by predicates are evaluated lazily only when
            // short-circuiting predicate evaluation reaches them; never mark them
            // as unguarded top-level roots.
            for (predicates) |pred| switch (pred) {
                .exists => |b| if (b.source == .computed) {
                    has_parent[b.source.computed] = true;
                },
                .compare => |c| if (c.left.source == .computed) {
                    has_parent[c.left.source.computed] = true;
                },
                .compare_bindings => |c| {
                    if (c.left.source == .computed) has_parent[c.left.source.computed] = true;
                    if (c.right.source == .computed) has_parent[c.right.source.computed] = true;
                },
                else => {},
            };
            for (has_parent, eager_expr) |p, *e| {
                if (!p) e.* = true;
            }
            if (d.score) |sc| if (sc.source == .computed) {
                eager_expr[sc.source.computed] = true;
            };
            for (orders) |ord| if (ord.binding) |b| if (b.source == .computed) {
                eager_expr[b.source.computed] = true;
            };
            var idx = expressions.len;
            while (idx > 0) {
                idx -= 1;
                if (!eager_expr[idx]) continue;
                switch (expressions[idx]) {
                    .value => |b| if (b.source == .computed) {
                        eager_expr[b.source.computed] = true;
                    },
                    .unary => |u| eager_expr[u.input] = true,
                    .arithmetic => |ar| {
                        eager_expr[ar.left] = true;
                        eager_expr[ar.right] = true;
                    },
                    .clamp => |c| eager_expr[c.input] = true,
                    .decay => |dc| eager_expr[dc.input] = true,
                    .conditional => |cond| {
                        eager_expr[cond.left] = true;
                        eager_expr[cond.right] = true;
                    },
                    .score, .constant => {},
                }
            }
        }
        d.eager_expr = eager_expr;
        if (!std.mem.eql(u8, &input.tie.snapshot(), &reader.snapshot_hash)) return error.StaleTieOrder;
        d.tie = try input.tie.retain();
        errdefer d.tie.release();
        // Bind the order, expression semantics and source identity, not a chunk's
        // column payload or its temporary frame allocation address.
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("wimble-typed-order-v1");
        hash.update(&d.snapshot);
        hash.update(&input.score_context);
        hash.update(&switch (input.source) {
            .query => |q| q.fingerprint(),
            .rows => |r| r.query(),
            .vector => |v| v.fingerprint(),
        });
        if (input.filter) |f| {
            hash.update("filter:");
            hash.update(&f.fingerprint());
        }
        const descriptor = try std.json.Stringify.valueAlloc(storage, .{ .order = input.order, .expressions = input.expressions, .predicates = input.predicates, .score = input.score }, .{});
        hash.update(descriptor);
        hash.update(&d.tie.identity());
        // Result types are part of the order even if a caller reuses SlotIds.
        const order_types = try std.json.Stringify.valueAlloc(storage, types, .{});
        hash.update(order_types);
        for (orders) |order| if (order.binding) |binding| {
            const encoded = try std.json.Stringify.valueAlloc(storage, binding.type, .{});
            hash.update(encoded);
        };
        d.identity = hash.finalResult();
        d.arena = arena;
        return @ptrCast(d);
    }
    pub fn release(self: *ExecutionFrame) void {
        const d: *Data = @ptrCast(@alignCast(self));
        const a = d.allocator;
        switch (d.source) {
            .query => |*q| q.deinit(),
            .rows => |rows| rows.release(),
            .vector => |vector| vector.release(),
        }
        if (d.filter) |*filter| filter.deinit();
        if (d.columns) |columns| columns.release();
        if (d.membership) |membership| membership.release();
        d.tie.release();
        d.arena.deinit();
        a.destroy(d);
    }
    pub fn key(self: *const ExecutionFrame, address: model.Address) ![]const u8 {
        return self.data().tie.key(address);
    }
};
pub const PreparedAfterKey = opaque {
    const Data = struct {
        allocator: A,
        storage: std.heap.ArenaAllocator,
        identity: [32]u8,
        values: []const ?Scalar,
        namespace: []const u8,
        key: []const u8,
    };
    pub const View = struct { identity: [32]u8, values: []const ?Scalar, namespace: []const u8, key: []const u8 };
    fn data(self: *const PreparedAfterKey) *const Data {
        return @ptrCast(@alignCast(self));
    }
    pub fn borrow(self: *const PreparedAfterKey) View {
        const d = self.data();
        return .{ .identity = d.identity, .values = d.values, .namespace = d.namespace, .key = d.key };
    }
    pub fn prepare(a: A, frame: *const ExecutionFrame, tuple: []const ?Scalar, namespace: []const u8, key: []const u8) !*PreparedAfterKey {
        const d = frame.data();
        if (tuple.len != d.order.len) return error.InvalidAfterKey;
        var storage = std.heap.ArenaAllocator.init(a);
        errdefer storage.deinit();
        const arena = storage.allocator();
        const copy = try arena.alloc(?Scalar, tuple.len);
        for (tuple, copy, d.order) |value, *out, order| {
            if (value) |v| {
                try values.validate(if (order.binding) |b| b.type else .{ .kind = .f32 }, v);
                out.* = try v.clone(arena);
            } else {
                if (order.binding == null) return error.InvalidAfterKey;
                out.* = null;
            }
        }
        const owned = try a.create(Data);
        errdefer a.destroy(owned);
        const owned_namespace = try arena.dupe(u8, namespace);
        const owned_key = try arena.dupe(u8, key);
        owned.* = .{ .allocator = a, .storage = storage, .identity = d.identity, .values = copy, .namespace = owned_namespace, .key = owned_key };
        return @ptrCast(owned);
    }
    pub fn deinit(self: *PreparedAfterKey) void {
        const d = @constCast(self.data());
        const a = d.allocator;
        d.storage.deinit();
        a.destroy(d);
    }
};
