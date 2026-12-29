//! Correlated object predicates. Preparation owns paths and Boolean programs;
//! one streaming evaluator reuses O(query nodes) state across rows. No source
//! reparsing or per-clause decoding. Ordinary path leaves still flatten arrays
//! inside their selected object; another nested node establishes a new scope.
const std = @import("std");
const json = @import("fields.zig");
const codec = @import("codec.zig");
const budget_mod = @import("../query/prepare/budget.zig");
const execution = @import("../runtime/execution.zig");
const text_mod = @import("nested_text.zig");
const analysis = @import("../analysis/analyzer.zig");
const schema_mod = @import("../model/schema.zig");

const A = std.mem.Allocator;
const Id = u16;
const inactive = std.math.maxInt(u16);
pub const Path = struct { path: []const []const u8, predicate: json.Predicate = .exists };
pub const Boolean = struct {
    musts: []const Filter = &.{},
    shoulds: []const Filter = &.{},
    must_nots: []const Filter = &.{},
    minimum_should_match: ?u32 = null,
};
pub const Nested = struct { path: []const []const u8, filter: *const Filter };
pub const Text = struct { path: []const []const u8, terms: []const []const u8, mode: text_mod.Mode = .all };
pub const Filter = union(enum) { path: Path, boolean: Boolean, nested: Nested, text: Text };
pub const Query = struct {
    field: u16,
    /// Empty selects the root object; child nested paths must be nonempty.
    path: []const []const u8,
    filter: Filter,
    /// Engine-prepared only. Raw callers must leave null.
    prepared: ?*const Prepared = null,
};
const BooleanOp = struct { musts: []const Id, shoulds: []const Id, must_nots: []const Id, minimum: u32 };
const Op = union(enum) { path: struct { path: []const u8, predicate: json.Predicate }, text: struct { path: []const u8, matcher: usize }, boolean: BooleanOp, nested: void };
const Node = struct { scope: Id, op: Op };
const Scope = struct { path: []const u8, parent: ?Id, output: Id, root: Id = 0, nodes: []const Id = &.{} };
const Data = struct { nodes: []const Node, scopes: []const Scope, text: []const text_mod.Plan };
pub const Prepared = opaque {
    fn data(self: *const Prepared) *const Data {
        return @ptrCast(@alignCast(self));
    }
};

const Builder = struct {
    a: A,
    options: json.Options,
    budget: *budget_mod.Budget,
    nodes: std.ArrayList(Node) = .empty,
    scopes: std.ArrayList(Scope) = .empty,
    text: std.ArrayList(text_mod.Plan) = .empty,

    fn preparePath(self: *@This(), parts: []const []const u8, parent: []const u8, root: bool) !struct { parts: []const []const u8, encoded: []const u8 } {
        if (parts.len == 0 and root) return .{ .parts = &.{}, .encoded = &.{} };
        var bytes: usize = 0;
        if (parts.len > 128) return error.InvalidQuery;
        for (parts) |part| bytes = std.math.add(usize, bytes, part.len +| 12) catch return error.QueryTooComplex;
        try self.budget.addTermBytes(bytes);
        const prepared = try json.prepare(self.a, .{ .field = 0, .path = parts }, self.options);
        if (prepared.encoded_path.len > 16 * 1024 -| parent.len) return error.InvalidQuery;
        var count: usize = 0;
        var at: usize = 0;
        while (at < parent.len) {
            at += 4 + std.mem.readInt(u32, parent[at..][0..4], .little);
            count += 1;
        }
        if (prepared.path.len > 128 - count) return error.InvalidQuery;
        try self.budget.addTermBytes(parent.len + prepared.encoded_path.len);
        return .{ .parts = prepared.path, .encoded = try std.mem.concat(self.a, u8, &.{ parent, prepared.encoded_path }) };
    }
    fn predicateBytes(self: *@This(), predicate: json.Predicate) !void {
        switch (predicate) {
            .equal => |v| if (v == .string) try self.budget.addTermBytes(v.string.len),
            .range => |r| {
                if (r.min) |v| if (v == .string) try self.budget.addTermBytes(v.string.len);
                if (r.max) |v| if (v == .string) try self.budget.addTermBytes(v.string.len);
            },
            else => {},
        }
    }
    fn filter(self: *@This(), input: Filter, scope: Id, depth: usize) anyerror!struct { owned: Filter, id: Id } {
        try self.budget.enter(depth);
        const id: Id = @intCast(self.nodes.items.len);
        try self.nodes.append(self.a, .{ .scope = scope, .op = .nested });
        switch (input) {
            .text => |t| {
                if (!self.options.analyzed_strings or t.terms.len == 0 or (t.mode == .phrase and t.terms.len > 64)) return error.InvalidQuery;
                try self.budget.addNodes(t.terms.len);
                const path = try self.preparePath(t.path, self.scopes.items[scope].path, false);
                const terms = try self.a.alloc([]const u8, t.terms.len);
                for (t.terms, terms) |term, *owned| {
                    if (term.len == 0 or !std.unicode.utf8ValidateSlice(term)) return error.InvalidQuery;
                    try self.budget.addTermBytes(term.len);
                    owned.* = try self.a.dupe(u8, term);
                }
                self.nodes.items[id].op = .{ .text = .{ .path = path.encoded, .matcher = self.text.items.len } };
                try self.text.append(self.a, .{ .terms = terms, .mode = t.mode });
                return .{ .owned = .{ .text = .{ .path = path.parts, .terms = terms, .mode = t.mode } }, .id = id };
            },
            .path => |p| {
                const path = try self.preparePath(p.path, self.scopes.items[scope].path, false);
                try self.predicateBytes(p.predicate);
                // Prepare the predicate once. Canonical paths are already owned.
                const predicate = try json.preparePredicate(self.a, p.predicate);
                self.nodes.items[id].op = .{ .path = .{ .path = path.encoded, .predicate = predicate } };
                return .{ .owned = .{ .path = .{ .path = path.parts, .predicate = predicate } }, .id = id };
            },
            .nested => |n| {
                const path = try self.preparePath(n.path, self.scopes.items[scope].path, false);
                const child_scope: Id = @intCast(self.scopes.items.len);
                try self.scopes.append(self.a, .{ .path = path.encoded, .parent = scope, .output = id });
                const child = try self.filter(n.filter.*, child_scope, depth + 1);
                self.scopes.items[child_scope].root = child.id;
                const owned = try self.a.create(Filter);
                owned.* = child.owned;
                return .{ .owned = .{ .nested = .{ .path = path.parts, .filter = owned } }, .id = id };
            },
            .boolean => |b| {
                var owned = b;
                var op = BooleanOp{ .musts = &.{}, .shoulds = &.{}, .must_nots = &.{}, .minimum = b.minimum_should_match orelse @as(u32, if (b.musts.len == 0 and b.shoulds.len != 0) 1 else 0) };
                if (b.shoulds.len > std.math.maxInt(u32)) return error.QueryTooComplex;
                inline for (.{ "musts", "shoulds", "must_nots" }) |name| {
                    const input_children = @field(b, name);
                    if (input_children.len > self.budget.remainingNodes()) return error.QueryTooComplex;
                    const children = try self.a.alloc(Filter, input_children.len);
                    const ids = try self.a.alloc(Id, input_children.len);
                    for (input_children, children, ids) |child, *out, *child_id| {
                        const prepared = try self.filter(child, scope, depth + 1);
                        out.* = prepared.owned;
                        child_id.* = prepared.id;
                    }
                    @field(owned, name) = children;
                    @field(op, name) = ids;
                }
                self.nodes.items[id].op = .{ .boolean = op };
                return .{ .owned = .{ .boolean = owned }, .id = id };
            },
        }
    }
};

/// Uses the enclosing query's arena and shared node/path/work budget.
pub fn prepare(a: A, query: Query, options: json.Options, depth: usize, budget: *budget_mod.Budget) !Query {
    if (query.prepared != null) return error.InvalidQuery;
    var builder = Builder{ .a = a, .options = options, .budget = budget };
    const path = try builder.preparePath(query.path, &.{}, true);
    try builder.scopes.append(a, .{ .path = path.encoded, .parent = null, .output = 0 });
    const root = try builder.filter(query.filter, 0, depth + 1);
    builder.scopes.items[0].root = root.id;
    const counts = try a.alloc(usize, builder.scopes.items.len);
    @memset(counts, 0);
    for (builder.nodes.items) |node| counts[node.scope] += 1;
    for (builder.scopes.items, counts) |*scope, count| scope.nodes = try a.alloc(Id, count);
    @memset(counts, 0);
    for (builder.nodes.items, 0..) |node, id| {
        @constCast(builder.scopes.items[node.scope].nodes)[counts[node.scope]] = @intCast(id);
        counts[node.scope] += 1;
    }
    const data = try a.create(Data);
    data.* = .{ .nodes = builder.nodes.items, .scopes = builder.scopes.items, .text = builder.text.items };
    return .{ .field = query.field, .path = path.parts, .filter = root.owned, .prepared = @ptrCast(data) };
}

pub const MatchedScope = struct {
    row_index: u32,
    ordinal: u32,
    event_start: u32,
    event_end: u32,
};

/// Collect every object occurrence matching `encoded_path` inside a full ZJS3 row
/// (without a correlated filter). Retains full checked validation to EOF.
pub fn collectAllScopes(a: A, input: codec.RowEvents, encoded_path: []const u8, row_index: u32, out: *std.ArrayList(MatchedScope)) !void {
    switch (input) {
        .checked => |events| try collectAllScopesStream(a, events, encoded_path, row_index, 0, out),
        .mapped => |events| try collectAllScopesStream(a, events, encoded_path, row_index, 0, out),
    }
}

/// Collect every object occurrence matching `encoded_path` inside an already-validated
/// ZJS3 byte sub-slice `bytes[start..end)`. Returned offsets are relative to `bytes`.
pub fn collectAllScopesInSlice(a: A, bytes: []const u8, start: u32, end: u32, encoded_path: []const u8, row_index: u32, out: *std.ArrayList(MatchedScope)) !void {
    if (start > end or end > bytes.len) return error.CorruptFile;
    const events = codec.SliceEvents.init(bytes[start..end]);
    try collectAllScopesStream(a, events, encoded_path, row_index, start, out);
}

fn collectAllScopesStream(a: A, input: anytype, encoded_path: []const u8, row_index: u32, base_offset: usize, out: *std.ArrayList(MatchedScope)) !void {
    var events = input;
    var depth: u16 = 0;
    var active_depth: u16 = inactive;
    var active_start: u32 = 0;
    var ordinal: u32 = 0;
    while (true) {
        const ev_start = base_offset + events.offset;
        const event = (try events.next()) orelse break;
        switch (event) {
            .object => |path| {
                try execution.charge(1 + @min(encoded_path.len, path.len));
                if (active_depth == inactive and std.mem.eql(u8, encoded_path, path)) {
                    active_depth = depth;
                    active_start = @intCast(ev_start);
                }
                if (depth >= 128) return error.CorruptFile;
                depth += 1;
            },
            .leaf => {},
            .end => {
                if (depth == 0) return error.CorruptFile;
                depth -= 1;
                if (active_depth == depth) {
                    const end_off: u32 = @intCast(base_offset + events.offset);
                    try out.append(a, .{
                        .row_index = row_index,
                        .ordinal = ordinal,
                        .event_start = active_start,
                        .event_end = end_off,
                    });
                    ordinal += 1;
                    active_depth = inactive;
                }
            },
        }
    }
    if (depth != 0 or active_depth != inactive) return error.CorruptFile;
}

pub const Evaluator = struct {
    plan: *const Prepared,
    matched: []bool,
    active_depth: []u16,
    text: ?*text_mod.Evaluator = null,
    pub const Field = struct { schema: *const schema_mod.Schema, id: u16 };
    pub fn init(a: A, prepared: *const Prepared, field: ?Field) !Evaluator {
        var result = Evaluator{ .plan = prepared, .matched = try a.alloc(bool, prepared.data().nodes.len), .active_depth = try a.alloc(u16, prepared.data().scopes.len) };
        if (prepared.data().text.len != 0) {
            const source = field orelse return error.InvalidQuery;
            const runtime = try a.create(text_mod.Evaluator);
            runtime.* = try text_mod.Evaluator.init(a, source.schema, source.id, prepared.data().text);
            result.text = runtime;
        }
        return result;
    }
    /// Events come from the immutable snapshot row access boundary. Base rows
    /// retain one checked pass; overlays reuse their existing open-time proof.
    /// Absolute paths strictly increase down stored object scopes, therefore a
    /// compiled scope can have at most one active occurrence at a time.
    pub fn matches(self: *@This(), input: codec.RowEvents) !bool {
        return switch (input) {
            .checked => |events| self.eval(.match_checked, {}, events, 0, 0, {}),
            .mapped => |events| self.eval(.match_mapped, {}, events, 0, 0, {}),
        };
    }
    /// Collect every matching root-scope occurrence (`ordinal`, `[event_start..event_end)`)
    /// without short-circuiting. Base rows run full checked validation to EOF.
    pub fn collectMatches(self: *@This(), a: A, input: codec.RowEvents, row_index: u32, out: *std.ArrayList(MatchedScope)) !void {
        switch (input) {
            .checked => |events| _ = try self.eval(.collect, a, events, row_index, 0, out),
            .mapped => |events| _ = try self.eval(.collect, a, events, row_index, 0, out),
        }
    }
    /// Collect matching root-scope occurrences inside an already-validated ZJS3
    /// sub-slice `bytes[start..end)`. Returned offsets are relative to `bytes`.
    pub fn collectMatchesInSlice(self: *@This(), a: A, bytes: []const u8, start: u32, end: u32, row_index: u32, out: *std.ArrayList(MatchedScope)) !void {
        if (start > end or end > bytes.len) return error.CorruptFile;
        const events = codec.SliceEvents.init(bytes[start..end]);
        _ = try self.eval(.collect, a, events, row_index, start, out);
    }
    const EvalMode = enum { match_checked, match_mapped, collect };
    fn eval(self: *@This(), comptime mode: EvalMode, a: anytype, input: anytype, row_index: u32, base_offset: usize, out: anytype) !bool {
        var events = input;
        @memset(self.active_depth, inactive);
        const plan = self.plan.data();
        var depth: u16 = 0;
        var found = false;
        var root_start: u32 = 0;
        var ordinal: u32 = 0;
        var active_count: usize = 0;
        while (true) {
            const ev_start = if (mode == .collect) base_offset + events.offset else 0;
            const event = (try events.next()) orelse break;
            if (mode == .match_checked and found) continue; // Only the checked base decoder still has work.
            switch (event) {
                .object => |path| {
                    for (plan.scopes, 0..) |scope, i| {
                        try execution.charge(1 + @min(scope.path.len, path.len));
                        if (!std.mem.eql(u8, scope.path, path)) continue;
                        if (scope.parent) |parent| if (self.active_depth[parent] == inactive) continue;
                        if (self.active_depth[i] == inactive) active_count += 1;
                        self.active_depth[i] = depth;
                        if (mode == .collect and scope.parent == null) root_start = @intCast(ev_start);
                        try execution.charge(scope.nodes.len);
                        for (scope.nodes) |id| self.matched[id] = false;
                    }
                    if (depth >= 128) return error.CorruptFile;
                    depth += 1;
                },
                .leaf => |entry| {
                    if (active_count == 0) {
                        try execution.charge(1);
                        continue;
                    }
                    var tokens: ?[]const analysis.PositionedToken = null;
                    for (plan.scopes, 0..) |scope, si| {
                        if (self.active_depth[si] == inactive) continue;
                        for (scope.nodes) |id| {
                            try execution.charge(1);
                            if (self.matched[id]) continue;
                            const node = plan.nodes[id];
                            if (node.op == .text) {
                                const leaf = node.op.text;
                                try execution.charge(@min(leaf.path.len, entry.path.len));
                                if (entry.value != .string or !std.mem.eql(u8, leaf.path, entry.path)) continue;
                                const runtime = self.text orelse return error.InvalidQuery;
                                if (tokens == null) tokens = try runtime.begin(entry.value.string);
                                self.matched[id] = try runtime.matches(leaf.matcher, tokens.?);
                                continue;
                            }
                            if (node.op != .path) continue;
                            const leaf = node.op.path;
                            try execution.charge(@min(leaf.path.len, entry.path.len));
                            if (!std.mem.eql(u8, leaf.path, entry.path)) continue;
                            if (entry.value == .string) try execution.charge(entry.value.string.len);
                            self.matched[id] = json.matches(leaf.predicate, entry.value);
                        }
                    }
                },
                .end => {
                    if (depth == 0) return error.CorruptFile;
                    depth -= 1;
                    if (active_count == 0) continue;
                    for (plan.scopes, 0..) |scope, i| {
                        try execution.charge(1);
                        if (self.active_depth[i] != depth) continue;
                        var at = scope.nodes.len;
                        while (at != 0) {
                            at -= 1;
                            const id = scope.nodes[at];
                            const op = plan.nodes[id].op;
                            if (op == .boolean) {
                                const b = op.boolean;
                                var result = true;
                                for (b.musts) |child| {
                                    try execution.charge(1);
                                    result = result and self.matched[child];
                                }
                                for (b.must_nots) |child| {
                                    try execution.charge(1);
                                    result = result and !self.matched[child];
                                }
                                var shoulds: u32 = 0;
                                for (b.shoulds) |child| {
                                    try execution.charge(1);
                                    shoulds += @intFromBool(self.matched[child]);
                                }
                                self.matched[id] = result and shoulds >= b.minimum;
                            }
                        }
                        self.active_depth[i] = inactive;
                        active_count -= 1;
                        if (mode == .collect) {
                            if (scope.parent == null) {
                                const cur_ord = ordinal;
                                ordinal += 1;
                                if (self.matched[scope.root]) {
                                    const end_off: u32 = @intCast(base_offset + events.offset);
                                    try out.append(a, .{
                                        .row_index = row_index,
                                        .ordinal = cur_ord,
                                        .event_start = root_start,
                                        .event_end = end_off,
                                    });
                                }
                            } else if (self.matched[scope.root]) {
                                self.matched[scope.output] = true;
                            }
                        } else if (self.matched[scope.root]) {
                            if (scope.parent == null) {
                                if (mode == .match_mapped) return true;
                                found = true;
                                continue;
                            }
                            self.matched[scope.output] = true;
                        }
                    }
                },
            }
        }
        if (!found and depth != 0) return error.CorruptFile;
        return found;
    }
};

test "ZS-364 nested SliceEvents rejects depth >= 128 against u16 sentinel collision" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    // 129 nested empty objects -> exceeds depth 128 cap before any sentinel overflow.
    for (0..129) |_| {
        try buf.append(a, @intFromEnum(codec.Tag.object));
        var zero: [4]u8 = @splat(0);
        try buf.appendSlice(a, &zero);
    }
    var out: std.ArrayList(MatchedScope) = .empty;
    defer out.deinit(a);
    try std.testing.expectError(error.CorruptFile, collectAllScopesInSlice(a, buf.items, 0, @intCast(buf.items.len), "", 0, &out));
}
