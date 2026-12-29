//! Repository-owned query grammar: implicit OR, AND precedence, unary +/-/NOT,
//! groups, field scope, exact phrases, ranges, boosts and multi-term queries.
const index_mod = @import("../testing/index.zig");
const typed_values = @import("../values/typed.zig");
const search = @import("model.zig");
const schema_mod = @import("../model/schema.zig");
const analysis = @import("../analysis/analyzer.zig");
const synonyms_mod = @import("../analysis/synonyms.zig");
const json_fields_mod = @import("../json/fields.zig");
const geo_mod = @import("../spatial/geo.zig");
const multiterm_mod = @import("multiterm.zig");

const execution_mod = @import("../runtime/execution.zig");
const text_mod = @import("../json/text.zig");
const token_graph_mod = @import("prepare/token_graph.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const Allocator = std.mem.Allocator;
const Part = struct { node: search.Node, occur: search.Occur = .should };

pub const SynonymBinding = struct {
    field: u16,
    map: *const synonyms_mod.Map,
    keep_original: bool = true,
};
pub const Options = struct {
    default_operator: enum { any, all } = .any,
    /// Empty selects all indexed text fields. Explicit field scopes bypass this list.
    default_fields: []const struct { field: u16, boost: f32 = 1 } = &.{},
    /// null sums fields; a value selects disjunction-max with this tie breaker.
    field_tie_breaker: ?f32 = null,
    synonyms: []const SynonymBinding = &.{},
    fuzzy_rewrite: multiterm_mod.Rewrite = .constant_score,
    fuzzy_max_expansions: usize = 1024,
    fuzzy_prefix_length: usize = 0,
    fuzzy_transpositions: bool = true,
    /// Approximate prefix followed by any suffix, with a unit expansion weight.
    fuzzy_starts_with: bool = false,
};
pub fn parse(arena: Allocator, schema: *const schema_mod.Schema, input: []const u8) !search.Query {
    return parseWithOptions(arena, schema, input, .{});
}

pub fn parseWithOptions(arena: Allocator, schema: *const schema_mod.Schema, input: []const u8, options: Options) !search.Query {
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    if (options.fuzzy_max_expansions == 0) return error.QueryTooComplex;
    if (options.default_fields.len > 64) return error.QueryTooComplex;
    if (options.field_tie_breaker) |tie| if (!std.math.isFinite(tie) or tie < 0 or tie > 1) return error.InvalidQuery;
    for (options.default_fields, 0..) |field, i| {
        if (field.field >= schema.numFields()) return error.UnknownField;
        const def = schema.queryField(field.field);
        if (!def.indexed or (def.type != .text and def.type != .string) or !std.math.isFinite(field.boost) or field.boost < 0) return error.InvalidQuery;
        for (options.default_fields[0..i]) |prior| if (prior.field == field.field) return error.InvalidQuery;
    }
    for (options.synonyms, 0..) |binding, i| {
        if (binding.field >= schema.numFields()) return error.UnknownField;
        for (options.synonyms[0..i]) |previous| if (previous.field == binding.field) return error.DuplicateSynonymBinding;
    }
    var p = Parser{ .arena = arena, .schema = schema, .input = input, .options = options };
    const root = try p.expression(null);
    p.space();
    if (p.i != input.len) return error.InvalidQuery;
    return .{ .root = root };
}

pub const MatchOptions = struct { mode: enum { any, all, phrase } = .any };
/// Analyze literal text in one field; punctuation is never query syntax.
/// Reuses the same analyzer, synonyms and token-graph lowering as the parser.
pub fn matchText(arena: Allocator, schema: *const schema_mod.Schema, field: u16, input: []const u8, options: MatchOptions) !search.Query {
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    if (field >= schema.numFields()) return error.UnknownField;
    const def = schema.queryField(field);
    if (def.type != .text or !def.indexed) return error.InvalidQuery;
    var p = Parser{ .arena = arena, .schema = schema, .input = input, .literal_text = true, .options = .{
        .default_operator = if (options.mode == .all) .all else .any,
    } };
    return .{ .root = try p.textNode(field, input, options.mode == .phrase, null) };
}

const Parser = struct {
    literal_text: bool = false,
    arena: Allocator,
    schema: *const schema_mod.Schema,
    input: []const u8,
    i: usize = 0,
    depth: usize = 0,
    clauses: usize = 0,
    options: Options,
    json_context: ?[]const []const u8 = null,
    fn fieldBoost(self: *const Parser, field: ?u16, fid: u16) ?f32 {
        if (field) |wanted| return if (wanted == fid) 1 else null;
        if (self.options.default_fields.len > 0) {
            for (self.options.default_fields) |selected| if (selected.field == fid) return selected.boost;
            return null;
        }
        const def = self.schema.queryField(fid);
        return if (def.type == .text and def.indexed) 1 else null;
    }
    fn space(self: *Parser) void {
        while (self.i < self.input.len and std.ascii.isWhitespace(self.input[self.i])) self.i += 1;
    }
    fn keyword(self: *Parser, kw: []const u8) bool {
        self.space();
        if (!std.mem.startsWith(u8, self.input[self.i..], kw)) return false;
        const end = self.i + kw.len;
        if (end < self.input.len and !std.ascii.isWhitespace(self.input[end]) and self.input[end] != '(' and self.input[end] != ')') return false;
        self.i = end;
        return true;
    }
    fn expression(self: *Parser, field: ?u16) anyerror!search.Node {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > 64) return error.QueryTooComplex;
        var parts: std.ArrayList(Part) = .empty;
        try parts.append(self.arena, try self.conjunction(field));
        while (true) {
            self.space();
            if (self.i == self.input.len or self.input[self.i] == ')') break;
            _ = self.keyword("OR");
            try parts.append(self.arena, try self.conjunction(field));
        }
        return try self.combine(parts.items, false);
    }
    fn conjunction(self: *Parser, field: ?u16) !Part {
        var parts: std.ArrayList(Part) = .empty;
        try parts.append(self.arena, try self.unary(field));
        while (true) {
            if (self.keyword("AND")) {
                try parts.append(self.arena, try self.unary(field));
                continue;
            }
            self.space();
            if (self.options.default_operator != .all or self.i == self.input.len or self.input[self.i] == ')') break;
            const saved = self.i;
            if (self.keyword("OR")) {
                self.i = saved;
                break;
            }
            try parts.append(self.arena, try self.unary(field));
        }
        if (parts.items.len == 1) return parts.items[0];
        return .{ .node = try self.combine(parts.items, true) };
    }
    fn combine(self: *Parser, parts: []const Part, required: bool) !search.Node {
        if (parts.len == 1 and parts[0].occur != .must_not) return parts[0].node;
        var musts: std.ArrayList(search.Node) = .empty;
        var shoulds: std.ArrayList(search.Node) = .empty;
        var nots: std.ArrayList(search.Node) = .empty;
        for (parts) |part| switch (part.occur) {
            .must => try musts.append(self.arena, part.node),
            .must_not => try nots.append(self.arena, part.node),
            .should => if (required) {
                try musts.append(self.arena, part.node);
            } else {
                try shoulds.append(self.arena, part.node);
            },
        };
        return .{ .boolean = .{ .musts = musts.items, .shoulds = shoulds.items, .must_nots = nots.items } };
    }
    fn unary(self: *Parser, field: ?u16) !Part {
        self.space();
        var occur: search.Occur = .should;
        if (self.i < self.input.len and (self.input[self.i] == '+' or self.input[self.i] == '-')) {
            occur = if (self.input[self.i] == '+') .must else .must_not;
            self.i += 1;
        } else if (self.keyword("NOT")) occur = .must_not;
        return .{ .node = try self.atom(field), .occur = occur };
    }
    fn word(self: *Parser) ![]const u8 {
        self.space();
        const start = self.i;
        while (self.i < self.input.len) {
            const c = self.input[self.i];
            if (std.ascii.isWhitespace(c) or std.mem.indexOfScalar(u8, "():^~[]{}\"", c) != null) break;
            if (c == '\\') {
                self.i += 1;
                if (self.i == self.input.len) return error.InvalidQuery;
            }
            self.i += 1;
        }
        if (start == self.i) return error.InvalidQuery;
        return self.input[start..self.i];
    }
    fn dateBoundary(self: *Parser) ![]const u8 {
        self.space();
        const quoted = self.i < self.input.len and self.input[self.i] == '"';
        if (quoted) self.i += 1;
        const start = self.i;
        while (self.i < self.input.len) : (self.i += 1) {
            const c = self.input[self.i];
            if (quoted and c == '\\') {
                self.i += 1;
                if (self.i == self.input.len) return error.InvalidQuery;
                continue;
            }
            if (c == '"' or (!quoted and (std.ascii.isWhitespace(c) or c == ']' or c == '}'))) break;
        }
        if (start == self.i) return error.InvalidQuery;
        const value = self.input[start..self.i];
        if (quoted) {
            if (self.i == self.input.len or self.input[self.i] != '"') return error.InvalidQuery;
            self.i += 1;
        }
        return value;
    }
    fn unescape(self: *Parser, text: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\') {
                i += 1;
                if (i == text.len) return error.InvalidQuery;
            }
            try out.append(self.arena, text[i]);
        }
        return out.items;
    }
    fn atom(self: *Parser, inherited: ?u16) anyerror!search.Node {
        self.space();
        self.clauses += 1;
        if (self.clauses > 2048) return error.QueryTooComplex;
        if (self.i == self.input.len) return error.InvalidQuery;
        var node: search.Node = undefined;
        const c = self.input[self.i];
        if (c == '(') {
            self.i += 1;
            node = try self.expression(inherited);
            self.space();
            if (self.i == self.input.len or self.input[self.i] != ')') return error.InvalidQuery;
            self.i += 1;
        } else if (c == '"') {
            self.i += 1;
            const start = self.i;
            while (self.i < self.input.len and self.input[self.i] != '"') {
                if (self.input[self.i] == '\\') self.i += 1;
                self.i += 1;
            }
            if (self.i >= self.input.len) return error.InvalidQuery;
            const text = self.input[start..self.i];
            self.i += 1;
            node = try self.textNode(inherited, text, true, null);
            if (self.i < self.input.len and self.input[self.i] == '~') {
                self.i += 1;
                const slop = std.fmt.parseInt(u32, try self.word(), 10) catch return error.InvalidQuery;
                applyPhraseSlop(&node, slop);
            }
        } else if (c == '/') {
            self.i += 1;
            const start = self.i;
            var quoted_pattern = false;
            while (self.i < self.input.len) {
                const byte = self.input[self.i];
                if (byte == '/' and !quoted_pattern) break;
                if (byte == '"') quoted_pattern = !quoted_pattern;
                if (byte == '\\' and !quoted_pattern) self.i += 1;
                self.i += 1;
            }
            if (self.i >= self.input.len) return error.InvalidQuery;
            const raw = self.input[start..self.i];
            self.i += 1;
            var alternatives: std.ArrayList(search.Node) = .empty;
            for (self.schema.fields.items, 0..) |_, fid| {
                var def = self.schema.queryField(@intCast(fid));
                const field_boost = self.fieldBoost(inherited, @intCast(fid)) orelse continue;
                var json_path: ?[]const []const u8 = null;
                if (def.type == .json) {
                    if (!def.json_options.analyzed_strings) return error.InvalidQuery;
                    json_path = self.json_context orelse return error.InvalidQuery;
                    def.type = .text;
                }
                if (!def.indexed or (def.type != .text and def.type != .string)) return error.InvalidQuery;
                const normalizer = try self.schema.queryNormalizer(def);
                const structured = normalizer != null or analysis.hasNormalization(def.analysis_chain);
                const normalized = if (structured)
                    try self.arena.dupe(u8, raw)
                else blk: {
                    const pre = try analysis.normalizeNonAsciiForField(self.arena, raw, def.analyzer, def.type != .text, def.analysis_chain);
                    break :blk if (analysis.normalizesLowercase(def.analyzer, def.type != .text, def.analysis_chain))
                        try lowercaseRegexPattern(self.arena, pre)
                    else
                        pre;
                };
                var owned_chain: ?analysis.Chain = null;
                if (structured) {
                    const default_filters: []const analysis.FilterKind = if (analysis.usesUnicodeLowercase(def.analyzer, def.type != .text, null))
                        &.{.unicode_simple_lowercase_16}
                    else if (analysis.normalizesLowercase(def.analyzer, def.type != .text, null))
                        &.{.ascii_lowercase}
                    else
                        &.{};
                    const chain = def.analysis_chain orelse analysis.Chain{ .tokenizer = .keyword, .filters = default_filters };
                    owned_chain = try chain.clone(self.arena);
                }
                const ext_spec = if (def.analysis_chain) |ch| ch.external_tokenizer else null;
                try alternatives.append(self.arena, .{ .multi_term = .{ .field = @intCast(fid), .json_path = json_path, .kind = .regex, .text = normalized, .regex_options = .{ .normalization_chain = owned_chain, .normalization_provider = if (normalizer) |n| try n.cloneForQuery(self.arena, ext_spec) else null } } });
                try self.finishField(&alternatives, alternatives.items.len - 1, field_boost);
            }
            node = if (alternatives.items.len == 0) .match_none else if (alternatives.items.len == 1) alternatives.items[0] else .{ .boolean = .{ .shoulds = alternatives.items } };
            if (inherited == null and alternatives.items.len > 1) if (self.options.field_tie_breaker) |tie| {
                node = .{ .disjunction_max = .{ .queries = alternatives.items, .tie_breaker = tie } };
            };
        } else if (c == '[' or c == '{') {
            const fid = inherited orelse return error.InvalidQuery;
            self.i += 1;
            const date_field = self.schema.queryField(fid).type == .date or self.schema.queryField(fid).type == .ip or self.schema.queryField(fid).type == .json;
            self.space();
            const lower_quoted = self.i < self.input.len and self.input[self.i] == '"';
            const lower = if (date_field) try self.dateBoundary() else try self.word();
            if (!self.keyword("TO")) return error.InvalidQuery;
            self.space();
            const upper_quoted = self.i < self.input.len and self.input[self.i] == '"';
            const upper = if (date_field) try self.dateBoundary() else try self.word();
            self.space();
            if (self.i == self.input.len or (self.input[self.i] != ']' and self.input[self.i] != '}')) return error.InvalidQuery;
            const include_upper = self.input[self.i] == ']';
            self.i += 1;
            const def = self.schema.queryField(fid);
            if (def.type.isNumeric()) {
                var min: u64 = if (std.mem.eql(u8, lower, "*")) 0 else try typed_values.parseNumeric(def.type, lower);
                var max: u64 = if (std.mem.eql(u8, upper, "*")) std.math.maxInt(u64) else try typed_values.parseNumeric(def.type, upper);
                var empty_range = false;
                if (c == '{' and !std.mem.eql(u8, lower, "*")) {
                    if (min == std.math.maxInt(u64)) empty_range = true else min += 1;
                }
                if (!include_upper and !std.mem.eql(u8, upper, "*")) {
                    if (max == 0) empty_range = true else max -= 1;
                }
                node = if (empty_range or min > max) .match_none else .{ .range = .{ .field = fid, .min = min, .max = max } };
            } else if (def.type == .json) {
                const path = self.json_context orelse return error.InvalidQuery;
                const low: ?json_fields_mod.Value = if (!lower_quoted and std.mem.eql(u8, lower, "*")) null else try self.jsonLiteral(lower, lower_quoted);
                const high: ?json_fields_mod.Value = if (!upper_quoted and std.mem.eql(u8, upper, "*")) null else try self.jsonLiteral(upper, upper_quoted);
                node = .{ .json_path = .{ .field = fid, .path = path, .predicate = .{ .range = .{ .min = low, .max = high, .include_min = c == '[', .include_max = include_upper } } } };
            } else if (def.type == .i64_point) {
                node = try self.integerBox(i64, fid, lower, upper, c == '[', include_upper);
            } else if (def.type == .u64_point) {
                node = try self.integerBox(u64, fid, lower, upper, c == '[', include_upper);
            } else if (def.type == .geo_point) {
                if (c != '[' or !include_upper) return error.InvalidQuery;
                const low = if (std.mem.eql(u8, lower, "*")) geo_mod.Point{ .lat = -90, .lon = -180 } else try self.geoPoint(lower);
                const high = if (std.mem.eql(u8, upper, "*")) geo_mod.Point{ .lat = 90, .lon = 180 } else try self.geoPoint(upper);
                node = .{ .geo_box = .{ .field = fid, .min_lat = low.lat, .max_lat = high.lat, .min_lon = low.lon, .max_lon = high.lon } };
            } else if (def.type == .ip) {
                var low = if (std.mem.eql(u8, lower, "*")) @as([16]u8, @splat(0)) else try typed_values.ip(lower);
                var high = if (std.mem.eql(u8, upper, "*")) @as([16]u8, @splat(0xff)) else try typed_values.ip(upper);
                var empty_range = false;
                if (c == '{' and !std.mem.eql(u8, lower, "*")) {
                    const n = std.mem.readInt(u128, &low, .big);
                    if (n == std.math.maxInt(u128)) empty_range = true else std.mem.writeInt(u128, &low, n + 1, .big);
                }
                if (!include_upper and !std.mem.eql(u8, upper, "*")) {
                    const n = std.mem.readInt(u128, &high, .big);
                    if (n == 0) empty_range = true else std.mem.writeInt(u128, &high, n - 1, .big);
                }
                node = if (empty_range or std.mem.order(u8, &low, &high) == .gt) .match_none else .{ .ip_range = .{ .field = fid, .min = low, .max = high } };
            } else {
                node = .{ .multi_term = .{ .field = fid, .kind = .range, .text = try self.normalizedLiteral(def, lower), .upper = try self.normalizedLiteral(def, upper), .lower_unbounded = std.mem.eql(u8, lower, "*"), .upper_unbounded = std.mem.eql(u8, upper, "*"), .include_lower = c == '[', .include_upper = include_upper } };
            }
        } else {
            const token = try self.word();
            if (std.mem.eql(u8, token, "AND") or std.mem.eql(u8, token, "OR") or std.mem.eql(u8, token, "NOT")) return error.InvalidQuery;
            if (self.i < self.input.len and self.input[self.i] == ':') {
                self.i += 1;
                if (std.mem.eql(u8, token, "*") and self.i < self.input.len and self.input[self.i] == '*') {
                    self.i += 1;
                    node = .match_all;
                } else {
                    const old_json = self.json_context;
                    defer self.json_context = old_json;
                    self.json_context = null;
                    const fid = if (self.schema.fieldByName(try self.unescape(token))) |id| id else blk: {
                        var selected: ?u16 = null;
                        var length: usize = 0;
                        for (self.schema.fields.items, 0..) |def, id| {
                            if (def.type == .json and def.name.len > length and token.len > def.name.len and token[def.name.len] == '.' and std.mem.startsWith(u8, token, def.name)) {
                                selected = @intCast(id);
                                length = def.name.len;
                            }
                        }
                        const id = selected orelse return error.UnknownField;
                        self.json_context = try json_fields_mod.splitPath(self.arena, token[length + 1 ..]);
                        break :blk id;
                    };
                    self.depth += 1;
                    defer self.depth -= 1;
                    if (self.depth > 64) return error.QueryTooComplex;
                    node = try self.atom(fid);
                }
            } else if (std.mem.eql(u8, token, "*") and inherited != null) {
                node = if (self.json_context) |path| .{ .json_path = .{ .field = inherited.?, .path = path } } else .{ .exists = inherited.? };
            } else {
                var edits: ?u8 = null;
                if (self.i < self.input.len and self.input[self.i] == '~') {
                    self.i += 1;
                    edits = std.fmt.parseInt(u8, try self.word(), 10) catch return error.InvalidQuery;
                    if (edits.? > 2) return error.InvalidQuery;
                }
                node = try self.textNode(inherited, token, false, edits);
            }
        }
        if (self.i < self.input.len and self.input[self.i] == '^') {
            self.i += 1;
            const factor = std.fmt.parseFloat(f32, try self.word()) catch return error.InvalidQuery;
            if (!std.math.isFinite(factor) or factor < 0) return error.InvalidQuery;
            const child = try self.arena.create(search.Node);
            child.* = node;
            node = .{ .boost = .{ .query = child, .factor = factor } };
        }
        return node;
    }
    fn normalizedLiteral(self: *Parser, def: schema_mod.FieldDef, raw: []const u8) ![]const u8 {
        return self.schema.normalizeField(self.arena, def, try self.unescape(raw));
    }
    fn jsonLiteral(self: *Parser, raw: []const u8, quoted: bool) !json_fields_mod.Value {
        const text = try self.unescape(raw);
        if (!quoted) if (json_fields_mod.literal(text)) |v| return v else |_| {
            if (text.len > 0 and (std.ascii.isDigit(text[0]) or (text.len > 1 and text[0] == '-' and std.ascii.isDigit(text[1])))) return error.InvalidQuery;
        };
        return .{ .string = text };
    }
    fn integerPointBoundary(self: *Parser, comptime T: type, fid: u16, raw: []const u8, unbounded: T) ![]T {
        const result = try self.arena.alloc(T, self.schema.field(fid).dimensions);
        if (std.mem.eql(u8, raw, "*")) {
            @memset(result, unbounded);
            return result;
        }
        var parts = std.mem.splitScalar(u8, raw, ',');
        for (result) |*value| {
            const part = parts.next() orelse return error.InvalidQuery;
            if (T == u64) {
                if (part.len == 0) return error.InvalidQuery;
                for (part) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidQuery;
            }
            value.* = std.fmt.parseInt(T, part, 10) catch return error.InvalidQuery;
        }
        if (parts.next() != null) return error.InvalidQuery;
        return result;
    }
    fn geoPoint(_: *Parser, text: []const u8) !geo_mod.Point {
        var parts = std.mem.splitScalar(u8, text, ',');
        const point = geo_mod.Point{
            .lat = std.fmt.parseFloat(f64, parts.next() orelse return error.InvalidQuery) catch return error.InvalidQuery,
            .lon = std.fmt.parseFloat(f64, parts.next() orelse return error.InvalidQuery) catch return error.InvalidQuery,
        };
        if (parts.next() != null) return error.InvalidQuery;
        try geo_mod.check(point);
        return point;
    }
    fn geoLiteral(self: *Parser, field: u16, text: []const u8) !search.Node {
        const geo = geo_mod;
        if (std.mem.startsWith(u8, text, "distance:")) {
            const last = std.mem.lastIndexOfScalar(u8, text, ',') orelse return error.InvalidQuery;
            const center = try self.geoPoint(text[9..last]);
            const radius = std.fmt.parseFloat(f64, text[last + 1 ..]) catch return error.InvalidQuery;
            const query = geo.Distance{ .field = field, .lat = center.lat, .lon = center.lon, .radius = radius };
            _ = try geo.distanceBounds(query);
            return .{ .geo_distance = query };
        }
        if (std.mem.startsWith(u8, text, "polygon:")) {
            const JsonPolygon = struct { shell: []const [2]f64, holes: []const []const [2]f64 = &.{} };
            const input = text[8..];
            if (input.len == 0) return error.InvalidQuery;
            if (input.len > 16 * 1024 * 1024) return error.QueryTooComplex;
            try execution_mod.charge(input.len);
            const definitions = if (input[0] == '[')
                std.json.parseFromSliceLeaky([]const JsonPolygon, self.arena, input, .{}) catch |err| return if (err == error.OutOfMemory) err else error.InvalidQuery
            else blk: {
                const one = try self.arena.alloc(JsonPolygon, 1);
                one[0] = std.json.parseFromSliceLeaky(JsonPolygon, self.arena, input, .{}) catch |err| return if (err == error.OutOfMemory) err else error.InvalidQuery;
                break :blk one;
            };
            if (definitions.len > 1024) return error.QueryTooComplex;
            const polygons = try self.arena.alloc(geo.Polygon, definitions.len);
            var count: usize = 0;
            for (definitions, polygons) |definition, *polygon| {
                if (definition.shell.len > 65_536 -| count or definition.holes.len > 1024) return error.QueryTooComplex;
                count += definition.shell.len;
                const shell = try self.arena.alloc(geo.Point, definition.shell.len);
                for (shell, definition.shell) |*dst, v| dst.* = .{ .lat = v[0], .lon = v[1] };
                const holes = try self.arena.alloc(geo.Ring, definition.holes.len);
                for (holes, definition.holes) |*dst, values| {
                    if (values.len > 65_536 -| count) return error.QueryTooComplex;
                    count += values.len;
                    const points = try self.arena.alloc(geo.Point, values.len);
                    for (points, values) |*p, v| p.* = .{ .lat = v[0], .lon = v[1] };
                    dst.* = points;
                }
                polygon.* = .{ .shell = shell, .holes = holes };
            }
            const query = geo.Polygons{ .field = field, .polygons = polygons };
            try geo.validate(query);
            return .{ .geo_polygons = query };
        }
        const encoded = try geo.encode(try self.geoPoint(text));
        const point = geo.decode(&encoded);
        return .{ .geo_box = .{ .field = field, .min_lat = point.lat, .max_lat = point.lat, .min_lon = point.lon, .max_lon = point.lon } };
    }
    fn integerBox(self: *Parser, comptime T: type, fid: u16, lower: []const u8, upper: []const u8, include_lower: bool, include_upper: bool) !search.Node {
        const min = try self.integerPointBoundary(T, fid, lower, std.math.minInt(T));
        const max = try self.integerPointBoundary(T, fid, upper, std.math.maxInt(T));
        for (min, max) |*low, *high| {
            if (!include_lower and !std.mem.eql(u8, lower, "*")) {
                if (low.* == std.math.maxInt(T)) return .match_none;
                low.* += 1;
            }
            if (!include_upper and !std.mem.eql(u8, upper, "*")) {
                if (high.* == std.math.minInt(T)) return .match_none;
                high.* -= 1;
            }
            if (low.* > high.*) return .match_none;
        }
        return if (T == u64) .{ .u64_point_range = .{ .field = fid, .min = min, .max = max } } else .{ .i64_point_range = .{ .field = fid, .min = min, .max = max } };
    }
    /// Normalize literal runs while retaining wildcard syntax. Newly produced metacharacters
    /// are escaped, so NFKC of a fullwidth star does not widen the query language.
    fn normalizedWildcard(self: *Parser, def: schema_mod.FieldDef, raw: []const u8) ![]u8 {
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(self.arena);
        var literal: std.ArrayList(u8) = .empty;
        defer literal.deinit(self.arena);
        const Flush = struct {
            fn run(a: Allocator, schema: *const schema_mod.Schema, defn: schema_mod.FieldDef, text: *std.ArrayList(u8), out: *std.ArrayList(u8)) !void {
                if (text.items.len == 0) return;
                const normalized = try schema.normalizeField(a, defn, text.items);
                defer a.free(normalized);
                for (normalized) |byte| {
                    if (byte == '*' or byte == '?' or byte == '\\') try out.append(a, '\\');
                    try out.append(a, byte);
                }
                text.clearRetainingCapacity();
            }
        };
        var i: usize = 0;
        while (i < raw.len) {
            const byte = raw[i];
            if (byte == '*' or byte == '?') {
                try Flush.run(self.arena, self.schema, def, &literal, &output);
                try output.append(self.arena, byte);
                i += 1;
            } else {
                if (byte == '\\') {
                    i += 1;
                    if (i == raw.len) return error.InvalidQuery;
                }
                const size = try std.unicode.utf8ByteSequenceLength(raw[i]);
                try literal.appendSlice(self.arena, raw[i..][0..size]);
                i += size;
            }
        }
        try Flush.run(self.arena, self.schema, def, &literal, &output);
        return output.toOwnedSlice(self.arena);
    }

    fn hasWildcard(raw: []const u8) bool {
        var escaped = false;
        for (raw) |ch| {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (ch == '\\') {
                escaped = true;
                continue;
            }
            if (ch == '*' or ch == '?') return true;
        }
        return false;
    }
    fn textNode(self: *Parser, field: ?u16, raw: []const u8, phrase: bool, edits: ?u8) !search.Node {
        var alternatives: std.ArrayList(search.Node) = .empty;
        for (self.schema.fields.items, 0..) |_, fid| {
            var def = self.schema.queryField(@intCast(fid));
            const boost = self.fieldBoost(field, @intCast(fid)) orelse continue;
            var json_path: ?[]const []const u8 = null;
            if (def.type == .json) {
                const path = self.json_context orelse return error.InvalidQuery;
                if (!phrase and (edits != null or hasWildcard(raw))) {
                    if (!def.json_options.analyzed_strings) return error.InvalidQuery;
                    json_path = path;
                    def.type = .text;
                } else {
                    const literal = try self.jsonLiteral(raw, phrase);
                    if (def.json_options.analyzed_strings and literal == .string) {
                        json_path = path;
                        def.type = .text;
                    } else {
                        const start = alternatives.items.len;
                        try alternatives.append(self.arena, .{ .json_path = .{ .field = @intCast(fid), .path = path, .predicate = .{ .equal = literal } } });
                        try self.finishField(&alternatives, start, boost);
                        continue;
                    }
                }
            }
            if (def.type.isNumeric()) {
                if (phrase or edits != null or hasWildcard(raw)) return error.InvalidQuery;
                const value = try typed_values.parseBoundary(def.type, try self.unescape(raw));
                const start = alternatives.items.len;
                try alternatives.append(self.arena, .{ .range = .{ .field = @intCast(fid), .min = value, .max = value } });
                try self.finishField(&alternatives, start, boost);
                continue;
            }
            if (def.type == .i64_point) {
                if (edits != null or hasWildcard(raw)) return error.InvalidQuery;
                const text = try self.unescape(raw);
                const start = alternatives.items.len;
                try alternatives.append(self.arena, try self.integerBox(i64, @intCast(fid), text, text, true, true));
                try self.finishField(&alternatives, start, boost);
                continue;
            }
            if (def.type == .u64_point) {
                if (edits != null or hasWildcard(raw)) return error.InvalidQuery;
                const text = try self.unescape(raw);
                const start = alternatives.items.len;
                try alternatives.append(self.arena, try self.integerBox(u64, @intCast(fid), text, text, true, true));
                try self.finishField(&alternatives, start, boost);
                continue;
            }
            if (def.type == .geo_point) {
                if (edits != null or hasWildcard(raw)) return error.InvalidQuery;
                const start = alternatives.items.len;
                try alternatives.append(self.arena, try self.geoLiteral(@intCast(fid), try self.unescape(raw)));
                try self.finishField(&alternatives, start, boost);
                continue;
            }
            if (def.type == .ip) {
                if (edits != null or hasWildcard(raw)) return error.InvalidQuery;
                const text = try self.unescape(raw);
                const range = if (std.mem.indexOfScalar(u8, text, '/') != null) try typed_values.cidr(@intCast(fid), text) else blk: {
                    const value = try typed_values.ip(text);
                    break :blk typed_values.IpRange{ .field = @intCast(fid), .min = value, .max = value };
                };
                try alternatives.append(self.arena, .{ .ip_range = range });
                continue;
            }
            if (!def.indexed or (def.type != .text and def.type != .string)) return error.InvalidQuery;
            const start = alternatives.items.len;
            const multi = !self.literal_text and !phrase and (edits != null or hasWildcard(raw));
            if (multi) {
                const normalized = if (edits != null) try self.normalizedLiteral(def, raw) else try self.normalizedWildcard(def, raw);
                try alternatives.append(self.arena, .{ .multi_term = .{ .field = @intCast(fid), .json_path = json_path, .kind = if (edits != null) (if (self.options.fuzzy_starts_with) .fuzzy_prefix else .fuzzy) else .wildcard, .text = normalized, .max_edits = edits orelse 2, .rewrite = if (edits != null) self.options.fuzzy_rewrite else .constant_score, .max_expansions = if (edits != null) self.options.fuzzy_max_expansions else 1024, .prefix_length = self.options.fuzzy_prefix_length, .transpositions = self.options.fuzzy_transpositions } });
                try self.finishField(&alternatives, start, boost);
                continue;
            }
            var tokens: []const analysis.PositionedToken = try analysis.tokenizeAll(self.arena, &(try self.schema.configureAnalyzer(self.arena, def)), if (self.literal_text) raw else try self.unescape(raw));
            var expanded = false;
            var synonym_map = self.schema.synonymMap(@intCast(fid));
            var keep_original = def.synonym_keep_original;
            for (self.options.synonyms) |binding| if (binding.field == fid) {
                synonym_map = binding.map;
                keep_original = binding.keep_original;
                break;
            };
            if (synonym_map) |map| {
                const expansion = try map.expand(self.arena, tokens, keep_original, .{});
                tokens = expansion.tokens;
                expanded = expansion.changed;
            }
            if (json_path) |path| {
                const qualified = try self.arena.dupe(analysis.PositionedToken, tokens);
                for (qualified) |*token| token.text = try text_mod.term(self.arena, path, def.json_options, token.text);
                tokens = qualified;
            }
            if (phrase or expanded) {
                try alternatives.append(self.arena, try token_graph_mod.phrase(self.arena, @intCast(fid), tokens, 0, .{}));
            } else for (tokens) |tok| try alternatives.append(self.arena, .{ .term = .{ .field = @intCast(fid), .term = tok.text } });
            try self.finishField(&alternatives, start, boost);
        }
        if (alternatives.items.len == 0) return .match_none;
        if (alternatives.items.len == 1) return alternatives.items[0];
        if (field == null) if (self.options.field_tie_breaker) |tie| return .{ .disjunction_max = .{ .queries = alternatives.items, .tie_breaker = tie } };
        return .{ .boolean = .{ .shoulds = alternatives.items } };
    }
    fn finishField(self: *Parser, alternatives: *std.ArrayList(search.Node), start: usize, boost: f32) !void {
        const count = alternatives.items.len - start;
        if (count == 0) return;
        var node = alternatives.items[start];
        if (count > 1) {
            const clauses = try self.arena.dupe(search.Node, alternatives.items[start..]);
            node = .{ .boolean = if (self.options.default_operator == .all) .{ .musts = clauses } else .{ .shoulds = clauses } };
        }
        if (boost != 1) {
            const child = try self.arena.create(search.Node);
            child.* = node;
            node = .{ .boost = .{ .query = child, .factor = boost } };
        }
        alternatives.items.len = start + 1;
        alternatives.items[start] = node;
    }
};

fn applyPhraseSlop(node: *search.Node, slop: u32) void {
    switch (node.*) {
        .phrase => |*ph| ph.slop = slop,
        .boolean => |b| {
            for (b.shoulds) |*child| applyPhraseSlop(@constCast(child), slop);
            for (b.musts) |*child| applyPhraseSlop(@constCast(child), slop);
        },
        .boost => |b| applyPhraseSlop(@constCast(b.query), slop),
        .disjunction_max => |d| for (d.queries) |*child| applyPhraseSlop(@constCast(child), slop),
        else => {},
    }
}

/// Build rule terms using the exact persisted analysis configuration of a field.
/// The returned map owns its configuration-independent analyzed terms.
pub fn analyzeSynonyms(a: Allocator, schema: *const schema_mod.Schema, field: u16, rules: []const synonyms_mod.TextRule, limits: synonyms_mod.Limits) !synonyms_mod.Map {
    if (field >= schema.numFields()) return error.UnknownField;
    const def = schema.queryField(field);
    if (!def.indexed or (def.type != .text and def.type != .string)) return error.InvalidSynonymField;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const analyzer = try schema.configureAnalyzer(scratch.allocator(), def);
    return synonyms_mod.Map.initAnalyzed(a, &analyzer, rules, limits);
}

fn isPredefinedRegexClassEscape(byte: u8) bool {
    return switch (byte) {
        'd', 'D', 'w', 'W', 's', 'S' => true,
        else => false,
    };
}

fn appendClassEndpoint(out: *std.ArrayList(u8), arena: Allocator, byte: u8) !void {
    if (byte == '\\' or byte == ']' or byte == '-') try out.append(arena, '\\');
    try out.append(arena, byte);
}

fn appendClassRange(out: *std.ArrayList(u8), arena: Allocator, lo: u8, hi: u8) !void {
    try appendClassEndpoint(out, arena, lo);
    if (lo != hi) {
        try out.append(arena, '-');
        try appendClassEndpoint(out, arena, hi);
    }
}

/// ASCII-lowercase a regex pattern while preserving predefined escapes (`\D`, `\W`, `\S`)
/// and splitting character-class ranges overlapping `'A'..'Z'` (e.g. `[Z-a]` -> `[z[-a]`,
/// `[A-z]` -> `[a-z[-z]`) so valid ASCII ranges never invert or drop punctuation.
fn lowercaseRegexPattern(arena: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, raw.len);
    var i: usize = 0;
    var quoted = false;
    while (i < raw.len) {
        const b = raw[i];
        if (quoted) {
            if (b == '"') quoted = false;
            try out.append(arena, std.ascii.toLower(b));
            i += 1;
            continue;
        }
        if (b == '"') {
            quoted = true;
            try out.append(arena, b);
            i += 1;
            continue;
        }
        if (b == '\\') {
            try out.append(arena, '\\');
            i += 1;
            if (i < raw.len) {
                try out.append(arena, raw[i]);
                i += 1;
            }
            continue;
        }
        if (b != '[') {
            try out.append(arena, std.ascii.toLower(b));
            i += 1;
            continue;
        }
        try out.append(arena, '[');
        i += 1;
        if (i < raw.len and raw[i] == '^') {
            try out.append(arena, '^');
            i += 1;
        }
        while (i < raw.len) {
            const first_start = i;
            const escaped_first = raw[i] == '\\';
            if (escaped_first) i += 1;
            if (i >= raw.len) {
                try out.appendSlice(arena, raw[first_start..]);
                break;
            }
            const first = raw[i];
            i += 1;
            if (escaped_first and isPredefinedRegexClassEscape(first)) {
                try out.appendSlice(arena, raw[first_start..i]);
                if (i < raw.len and raw[i] == ']') {
                    try out.append(arena, ']');
                    i += 1;
                    break;
                }
                continue;
            }
            if (i + 1 < raw.len and raw[i] == '-' and raw[i + 1] != ']') {
                i += 1; // consume '-'
                const escaped_last = raw[i] == '\\';
                if (escaped_last) i += 1;
                if (i >= raw.len) {
                    try out.appendSlice(arena, raw[first_start..]);
                    break;
                }
                const last = raw[i];
                i += 1;
                if ((escaped_first and std.ascii.isAlphabetic(first)) or (escaped_last and std.ascii.isAlphabetic(last))) {
                    try out.appendSlice(arena, raw[first_start..i]);
                } else if (first < 128 and last < 128 and first <= last and first <= 'Z' and last >= 'A') {
                    if (first < 'A') try appendClassRange(&out, arena, first, '@');
                    try appendClassRange(&out, arena, std.ascii.toLower(@max(first, 'A')), std.ascii.toLower(@min(last, 'Z')));
                    if (last > 'Z') try appendClassRange(&out, arena, '[', last);
                } else {
                    try out.appendSlice(arena, raw[first_start..i]);
                }
            } else if (escaped_first) {
                try out.appendSlice(arena, raw[first_start..i]);
            } else {
                try out.append(arena, std.ascii.toLower(first));
            }
            if (i < raw.len and raw[i] == ']') {
                try out.append(arena, ']');
                i += 1;
                break;
            }
        }
    }
    return out.toOwnedSlice(arena);
}

test "query profile boolean fields weights patterns phrase and snapshots" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "title", .type = .text, .analyzer = "whitespace", .offsets = true });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .offsets = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for ([_][2][]const u8{ .{ "alpha", "beta" }, .{ "alpha x beta", "none" }, .{ "beta", "none" }, .{ "none", "alpha" } }) |row| try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = row[0] }, .{ .field_id = 1, .value = row[1] } } });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const options = Options{ .default_operator = .all, .default_fields = &.{ .{ .field = 0, .boost = 3 }, .{ .field = 1 } }, .field_tie_breaker = 0.1 };
    const all = try parseWithOptions(alloc, &reader.schema, "alpha beta", options);
    const hits = try reader.search(alloc, all, 10);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    try std.testing.expectEqualSlices(search.Hit, try reader.searchExhaustive(alloc, all, 10), hits);
    const only_title = Options{ .default_operator = .all, .default_fields = &.{.{ .field = 0, .boost = 3 }} };
    const Cases = struct { input: []const u8, ids: []const u32, options: ?Options = null };
    for ([_]Cases{
        .{ .input = "alpha beta", .ids = &.{ 0, 1 } },
        .{ .input = "alpha beta OR body:alpha", .ids = &.{ 0, 1, 3 } },
        .{ .input = "alpha -beta", .ids = &.{3} },
        .{ .input = "\"alpha beta\"~1", .ids = &.{1} },
        .{ .input = "alp*", .ids = &.{ 0, 1, 3 } },
        .{ .input = "/alpha/", .ids = &.{ 0, 1, 3 } },
        .{ .input = "alpha beta", .ids = &.{1}, .options = only_title },
        .{ .input = "body:alpha", .ids = &.{3}, .options = only_title },
        .{ .input = "/alpha/", .ids = &.{ 0, 1 }, .options = only_title },
    }) |case| {
        const query = try parseWithOptions(alloc, &reader.schema, case.input, case.options orelse options);
        const found = try reader.search(alloc, query, 10);
        try std.testing.expectEqual(case.ids.len, found.len);
        var ids: [4]u32 = undefined;
        for (found, 0..) |hit, i| {
            try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
            ids[i] = hit.doc_id;
        }
        std.mem.sort(u32, ids[0..found.len], {}, std.sort.asc(u32));
        try std.testing.expectEqualSlices(u32, case.ids, ids[0..found.len]);
    }
    try std.testing.expectError(error.InvalidQuery, parseWithOptions(alloc, &reader.schema, "alpha", .{ .default_fields = &.{ .{ .field = 0 }, .{ .field = 0 } } }));
    try std.testing.expectError(error.InvalidQuery, parseWithOptions(alloc, &reader.schema, "alpha", .{ .field_tie_breaker = 2 }));
    var prepared = try reader.prepare(a, all);
    defer prepared.deinit();
    _ = try writer.deleteExactTerm("title", "x");
    try writer.commit();
    var refreshed = try zs.IndexReader.open(a, io, path);
    defer refreshed.deinit();
    try std.testing.expectEqualSlices(search.Hit, hits, try reader.searchPrepared(alloc, &prepared, 10));
    try std.testing.expectError(error.StalePreparedQuery, refreshed.searchPrepared(alloc, &prepared, 10));
}
test "ZS-364 parser preserves ^boost on empty exclusive ranges and splits upper-overlapping regex classes" {
    const a = std.testing.allocator;
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .indexed = true });
    _ = try schema.addField(.{ .name = "u", .type = .u64, .indexed = true, .fast = true });
    _ = try schema.addField(.{ .name = "ip", .type = .ip, .indexed = true, .fast = true });

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. Empty exclusive u64/ip ranges must still parse trailing ^boost instead of returning early.
    const q1 = try parse(aa, &schema, "u:{18446744073709551615 TO *}^2.5");
    try std.testing.expect(q1.root == .boost);
    try std.testing.expectEqual(@as(f32, 2.5), q1.root.boost.factor);
    try std.testing.expect(q1.root.boost.query.* == .match_none);

    const q2 = try parse(aa, &schema, "u:{* TO 0}^3");
    try std.testing.expect(q2.root == .boost);
    try std.testing.expectEqual(@as(f32, 3.0), q2.root.boost.factor);
    try std.testing.expect(q2.root.boost.query.* == .match_none);

    const q3 = try parse(aa, &schema, "ip:{* TO ::}^4");
    try std.testing.expect(q3.root == .boost);
    try std.testing.expectEqual(@as(f32, 4.0), q3.root.boost.factor);
    try std.testing.expect(q3.root.boost.query.* == .match_none);

    // 2. Regex /[Z-a]/ and /[A-z]/ lowercase without inverting ranges or dropping punctuation.
    const regex_mod = @import("../text/regex.zig");
    const r1 = try parse(aa, &schema, "body:/[Z-a]/");
    var e1 = try regex_mod.Engine.init(a, r1.root.multi_term.text, .{}, 100_000);
    defer e1.deinit();
    try std.testing.expect(e1.accept(try e1.advance(e1.root, 'z')));
    try std.testing.expect(e1.accept(try e1.advance(e1.root, 'a')));
    try std.testing.expect(e1.accept(try e1.advance(e1.root, '_')));
    try std.testing.expect(e1.accept(try e1.advance(e1.root, '[')));
    try std.testing.expect(!e1.accept(try e1.advance(e1.root, 'b')));

    const r2 = try parse(aa, &schema, "body:/[A-z]/");
    var e2 = try regex_mod.Engine.init(a, r2.root.multi_term.text, .{}, 100_000);
    defer e2.deinit();
    try std.testing.expect(e2.accept(try e2.advance(e2.root, '_')));
    try std.testing.expect(e2.accept(try e2.advance(e2.root, 'm')));
    try std.testing.expect(!e2.accept(try e2.advance(e2.root, '0')));

    // 3. Invalid ASCII alphabetic escapes in character-class ranges must remain preserved so regex.Engine rejects them.
    const r_bad1 = try parse(aa, &schema, "body:/[\\A-Z]/");
    try std.testing.expectError(error.InvalidQuery, regex_mod.Engine.init(a, r_bad1.root.multi_term.text, .{}, 100_000));
    const r_bad2 = try parse(aa, &schema, "body:/[A-\\Z]/");
    try std.testing.expectError(error.InvalidQuery, regex_mod.Engine.init(a, r_bad2.root.multi_term.text, .{}, 100_000));
}
