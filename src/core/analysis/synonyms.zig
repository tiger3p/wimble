//! Immutable query-time multi-token synonym rules. Rule terms are already analyzed.
const allocation_test_mod = @import("../testing/allocations.zig");
const analyzer_mod = @import("analyzer.zig");
const execution = @import("../runtime/execution.zig");

// Test-only module dependencies.
const token_graph_mod = @import("../query/prepare/token_graph.zig");

const std = @import("std");
const Token = analyzer_mod.PositionedToken;
pub const Rule = struct { input: []const []const u8, output: []const []const u8 };
pub const TextRule = struct { input: []const u8, output: []const u8 };
/// Deep-copy textual rules. The caller owns the array and both strings per rule.
pub fn cloneTextRules(a: std.mem.Allocator, source: []const TextRule) std.mem.Allocator.Error![]TextRule {
    const rules = try a.alloc(TextRule, source.len);
    errdefer a.free(rules);
    var copied: usize = 0;
    errdefer for (rules[0..copied]) |rule| {
        a.free(rule.input);
        a.free(rule.output);
    };
    for (source, rules) |rule, *target| {
        const input = try a.dupe(u8, rule.input);
        errdefer a.free(input);
        target.* = .{ .input = input, .output = try a.dupe(u8, rule.output) };
        copied += 1;
    }
    return rules;
}

/// Release only a cloneTextRules result, using the same allocator.
pub fn freeTextRules(a: std.mem.Allocator, rules: []const TextRule) void {
    for (rules) |rule| {
        a.free(rule.input);
        a.free(rule.output);
    }
    a.free(rules);
}

pub const Limits = struct { max_rules: usize = 65536, max_tokens: usize = 4096, max_bytes: usize = 16 * 1024 * 1024, max_work: usize = 1000000 };
pub const Expansion = struct { tokens: []const Token, changed: bool };
pub const Map = struct {
    arena: std.heap.ArenaAllocator,
    rules: []const Rule,
    /// Analyze both sides with the same field analyzer before constructing an owned map.
    /// Holes/stacked tokens are rejected: dropping them would change rule semantics.
    pub fn initAnalyzed(a: std.mem.Allocator, analyzer: *const analyzer_mod.Analyzer, rules: []const TextRule, limits: Limits) !Map {
        if (rules.len > limits.max_rules) return error.QueryTooComplex;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const overhead = std.math.mul(usize, rules.len, @sizeOf(Rule)) catch return error.QueryTooComplex;
        if (overhead > limits.max_bytes) return error.QueryTooComplex;
        var budget = Budget(false){ .limits = limits, .bytes = overhead };
        const prepared = try temp.alloc(Rule, rules.len);
        for (rules, prepared) |rule, *out| {
            out.* = .{
                .input = try analyzeSide(temp, a, analyzer, rule.input, &budget),
                .output = try analyzeSide(temp, a, analyzer, rule.output, &budget),
            };
        }
        return init(a, prepared, limits);
    }
    pub fn init(a: std.mem.Allocator, rules: []const Rule, limits: Limits) !Map {
        if (rules.len > limits.max_rules) return error.QueryTooComplex;
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const owned = arena.allocator();
        var bytes = std.math.mul(usize, rules.len, @sizeOf(Rule)) catch return error.QueryTooComplex;
        if (bytes > limits.max_bytes) return error.QueryTooComplex;
        const copy = try owned.alloc(Rule, rules.len);
        for (rules, copy) |rule, *target| {
            target.* = .{ .input = try copyTerms(owned, rule.input, &bytes, limits), .output = try copyTerms(owned, rule.output, &bytes, limits) };
        }
        std.mem.sort(Rule, copy, {}, lessRule);
        // Identical rules must not duplicate scoring paths.
        var n: usize = 0;
        for (copy) |rule| {
            if (n > 0 and compareTerms(copy[n - 1].input, rule.input) == .eq and compareTerms(copy[n - 1].output, rule.output) == .eq) continue;
            copy[n] = rule;
            n += 1;
        }
        return .{ .arena = arena, .rules = copy[0..n] };
    }
    pub fn deinit(self: *Map) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Returns arena-owned output. Incoming graphs are rejected, never flattened.
    pub fn expand(self: *const Map, a: std.mem.Allocator, input: []const Token, keep_original: bool, limits: Limits) !Expansion {
        return self.expandImpl(false, a, input, keep_original, limits);
    }
    /// Shared expansion with work/cancellation charged to the active search.
    pub fn expandRequest(self: *const Map, a: std.mem.Allocator, input: []const Token, keep_original: bool, limits: Limits) !Expansion {
        return self.expandImpl(true, a, input, keep_original, limits);
    }
    fn expandImpl(self: *const Map, comptime request: bool, a: std.mem.Allocator, input: []const Token, keep_original: bool, limits: Limits) !Expansion {
        if (request) try execution.charge(0);
        if (input.len > limits.max_tokens) return error.QueryTooComplex;
        for (input, 0..) |token, i| {
            if (token.position_length != 1 or token.pos == std.math.maxInt(u32) or token.start > token.end or (i > 0 and token.pos <= input[i - 1].pos)) return error.InvalidTokenGraph;
        }
        var result: std.ArrayList(Token) = .empty;
        var budget = Budget(request){ .limits = limits };
        var i: usize = 0;
        var out_pos: u32 = 0;
        var previous_end: u32 = 0;
        var changed = false;
        var matches: std.ArrayList(usize) = .empty;
        defer matches.deinit(a);
        while (i < input.len) {
            out_pos = std.math.add(u32, out_pos, input[i].pos - previous_end) catch return error.QueryTooComplex;
            matches.clearRetainingCapacity();
            var longest: usize = 0;
            var r = self.lowerBound(input[i].text);
            while (r < self.rules.len and std.mem.eql(u8, self.rules[r].input[0], input[i].text)) : (r += 1) {
                try budget.charge(1);
                const rule = self.rules[r];
                if (rule.input.len > input.len - i or rule.input.len < longest) continue;
                var matched = true;
                for (rule.input, 0..) |term, k| {
                    try budget.charge(term.len + 1);
                    if ((k > 0 and input[i + k].pos != input[i + k - 1].pos + 1) or !std.mem.eql(u8, term, input[i + k].text)) {
                        matched = false;
                        break;
                    }
                }
                if (!matched) continue;
                if (rule.input.len > longest) {
                    matches.clearRetainingCapacity();
                    longest = rule.input.len;
                }
                if (matches.items.len >= limits.max_tokens) return error.QueryTooComplex;
                try matches.append(a, r);
            }
            if (longest == 0) {
                var token = input[i];
                token.pos = out_pos;
                try budget.append(a, &result, token);
                previous_end = input[i].pos + 1;
                out_pos = std.math.add(u32, out_pos, 1) catch return error.QueryTooComplex;
                i += 1;
                continue;
            }
            changed = true;
            // Private internal vertices per alternative prevent mixed-path phrases.
            var internal: usize = if (keep_original) longest - 1 else 0;
            for (matches.items) |id| internal = std.math.add(usize, internal, self.rules[id].output.len - 1) catch return error.QueryTooComplex;
            const width = std.math.cast(u32, std.math.add(usize, internal, 1) catch return error.QueryTooComplex) orelse return error.QueryTooComplex;
            const end = std.math.add(u32, out_pos, width) catch return error.QueryTooComplex;
            var private = std.math.add(u32, out_pos, 1) catch return error.QueryTooComplex;
            if (keep_original) {
                for (input[i..][0..longest], 0..) |source, k| {
                    var token = source;
                    token.pos = if (k == 0) out_pos else private + @as(u32, @intCast(k - 1));
                    const dest = if (k + 1 == longest) end else private + @as(u32, @intCast(k));
                    token.position_length = dest - token.pos;
                    try budget.append(a, &result, token);
                }
                private += @intCast(longest - 1);
            }
            for (matches.items) |id| {
                const output = self.rules[id].output;
                // A replacement identical to the original is redundant when retained.
                if (keep_original and compareTerms(self.rules[id].input, output) == .eq) continue;
                for (output, 0..) |term, k| {
                    const start = if (k == 0) out_pos else private + @as(u32, @intCast(k - 1));
                    const dest = if (k + 1 == output.len) end else private + @as(u32, @intCast(k));
                    try budget.append(a, &result, .{ .text = term, .pos = start, .position_length = dest - start, .start = input[i].start, .end = input[i + longest - 1].end });
                }
                private += @intCast(output.len - 1);
            }
            previous_end = input[i + longest - 1].pos + 1;
            out_pos = end;
            i += longest;
        }
        std.mem.sort(Token, result.items, {}, struct {
            fn less(_: void, x: Token, y: Token) bool {
                return x.pos < y.pos;
            }
        }.less);
        return .{ .tokens = try result.toOwnedSlice(a), .changed = changed };
    }
    fn lowerBound(self: *const Map, term: []const u8) usize {
        var lo: usize = 0;
        var hi = self.rules.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.rules[mid].input[0], term) == .lt) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};
fn analyzeSide(a: std.mem.Allocator, backing: std.mem.Allocator, analyzer: *const analyzer_mod.Analyzer, text: []const u8, budget: *Budget(false)) ![]const []const u8 {
    if (text.len > budget.limits.max_bytes) return error.QueryTooComplex;
    try budget.charge(text.len);
    // Release tokenizer/filter buffers after each side; retain only copied rule terms.
    var stream_arena = std.heap.ArenaAllocator.init(backing);
    defer stream_arena.deinit();
    var stream = try analyzer.tokenStream(stream_arena.allocator(), text);
    var terms: std.ArrayList([]const u8) = .empty;
    while (stream.next()) {
        try budget.charge(stream.token.text.len + 1);
        if (stream.token.increment != 1 or stream.token.position_length != 1 or stream.token.text.len == 0) return error.InvalidSynonymRule;
        if (terms.items.len >= budget.limits.max_tokens) return error.QueryTooComplex;
        const bytes = std.math.add(usize, @sizeOf([]const u8), stream.token.text.len) catch return error.QueryTooComplex;
        if (bytes > budget.limits.max_bytes - budget.bytes) return error.QueryTooComplex;
        budget.bytes += bytes;
        try terms.append(a, try a.dupe(u8, stream.token.text));
    }
    if ((try stream.end()).increment != 0 or terms.items.len == 0) return error.InvalidSynonymRule;
    return terms.toOwnedSlice(a);
}
fn Budget(comptime request: bool) type {
    return struct {
        limits: Limits,
        work: usize = 0,
        bytes: usize = 0,
        fn charge(self: *@This(), amount: usize) !void {
            if (amount > self.limits.max_work - self.work) return error.QueryTooComplex;
            self.work += amount;
            if (request) try execution.charge(amount);
        }
        fn append(self: *@This(), a: std.mem.Allocator, list: *std.ArrayList(Token), token: Token) !void {
            try self.charge(token.text.len + 1);
            const amount = std.math.add(usize, @sizeOf(Token), token.text.len) catch return error.QueryTooComplex;
            if (list.items.len >= self.limits.max_tokens or amount > self.limits.max_bytes - self.bytes) return error.QueryTooComplex;
            self.bytes += amount;
            var owned = token;
            owned.text = try a.dupe(u8, token.text);
            try list.append(a, owned);
        }
    };
}
fn copyTerms(a: std.mem.Allocator, terms: []const []const u8, bytes: *usize, limits: Limits) ![]const []const u8 {
    if (terms.len == 0 or terms.len > limits.max_tokens) return error.InvalidSynonymRule;
    const overhead = std.math.mul(usize, terms.len, @sizeOf([]const u8)) catch return error.QueryTooComplex;
    if (overhead > limits.max_bytes - bytes.*) return error.QueryTooComplex;
    bytes.* += overhead;
    const result = try a.alloc([]const u8, terms.len);
    for (terms, result) |term, *target| {
        if (term.len == 0 or !std.unicode.utf8ValidateSlice(term)) return error.InvalidSynonymRule;
        if (term.len > limits.max_bytes - bytes.*) return error.QueryTooComplex;
        bytes.* += term.len;
        target.* = try a.dupe(u8, term);
    }
    return result;
}
fn compareTerms(x: []const []const u8, y: []const []const u8) std.math.Order {
    for (x[0..@min(x.len, y.len)], y[0..@min(x.len, y.len)]) |left, right| {
        const order = std.mem.order(u8, left, right);
        if (order != .eq) return order;
    }
    return std.math.order(x.len, y.len);
}
fn lessRule(_: void, x: Rule, y: Rule) bool {
    const order = compareTerms(x.input, y.input);
    return if (order == .eq) compareTerms(x.output, y.output) == .lt else order == .lt;
}

test "synonym expansion longest match isolated alternatives and holes" {
    const a = std.testing.allocator;
    var map = try Map.init(a, &.{
        .{ .input = &.{"new"}, .output = &.{"fresh"} },
        .{ .input = &.{ "new", "york" }, .output = &.{"ny"} },
        .{ .input = &.{ "new", "york" }, .output = &.{ "big", "apple" } },
        .{ .input = &.{ "new", "york" }, .output = &.{"ny"} },
    }, .{});
    defer map.deinit();
    try std.testing.expectEqual(@as(usize, 3), map.rules.len);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const input = [_]Token{
        .{ .text = "new", .pos = 0, .start = 0, .end = 3 },
        .{ .text = "york", .pos = 1, .start = 4, .end = 8 },
        .{ .text = "city", .pos = 2, .start = 9, .end = 13 },
    };
    const expanded = try map.expand(arena.allocator(), &input, true, .{});
    try std.testing.expect(expanded.changed);
    const node = try token_graph_mod.phrase(arena.allocator(), 0, expanded.tokens, 0, .{});
    try std.testing.expectEqual(@as(usize, 3), node.boolean.shoulds.len);
    var alternatives: u8 = 0;
    for (node.boolean.shoulds) |branch| {
        const terms = branch.phrase.terms;
        try std.testing.expectEqualStrings("city", terms[terms.len - 1]);
        if (std.mem.eql(u8, terms[0], "ny")) {
            alternatives |= 1;
            try std.testing.expectEqual(@as(usize, 2), terms.len);
        } else if (std.mem.eql(u8, terms[0], "new")) {
            alternatives |= 2;
            try std.testing.expectEqualStrings("york", terms[1]);
        } else {
            alternatives |= 4;
            try std.testing.expectEqualStrings("big", terms[0]);
            try std.testing.expectEqualStrings("apple", terms[1]);
        }
    }
    try std.testing.expectEqual(@as(u8, 7), alternatives);
    var hole = input;
    hole[1].pos = 2;
    hole[2].pos = 3;
    const separated = try map.expand(arena.allocator(), &hole, false, .{});
    try std.testing.expectEqualStrings("fresh", separated.tokens[0].text);
    try std.testing.expectEqual(@as(u32, 2), separated.tokens[1].pos);
    try std.testing.expectError(error.QueryTooComplex, map.expand(arena.allocator(), &input, true, .{ .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, map.expand(arena.allocator(), &input, true, .{ .max_bytes = 1 }));
    var graph = input;
    graph[0].position_length = 2;
    try std.testing.expectError(error.InvalidTokenGraph, map.expand(arena.allocator(), &graph, true, .{}));
}

test "analyzed synonym rules share normalization and reject lost positions" {
    const a = std.testing.allocator;
    const analysis = analyzer_mod;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const analyzer = try analysis.configured(arena.allocator(), "default", false, &.{}, .{ .tokenizer = .whitespace, .filters = &.{ .nfkc_16, .unicode_full_casefold_16 } });
    var map = try Map.initAnalyzed(a, &analyzer, &.{.{ .input = "ＮＥＷ ＹＯＲＫ", .output = "Straße" }}, .{});
    defer map.deinit();
    try std.testing.expectEqualStrings("new", map.rules[0].input[0]);
    try std.testing.expectEqualStrings("york", map.rules[0].input[1]);
    try std.testing.expectEqualStrings("strasse", map.rules[0].output[0]);
    const stops = try analysis.configured(arena.allocator(), "whitespace", false, &.{"the"}, null);
    for ([_][]const u8{ "the", "the city", "new the york", "city the", "" }) |input| {
        try std.testing.expectError(error.InvalidSynonymRule, Map.initAnalyzed(a, &stops, &.{.{ .input = input, .output = "place" }}, .{}));
    }
    try std.testing.expectError(error.InvalidUtf8, Map.initAnalyzed(a, &analyzer, &.{.{ .input = "\xff", .output = "place" }}, .{}));
    try std.testing.expectError(error.QueryTooComplex, Map.initAnalyzed(a, &analyzer, &.{.{ .input = "new york", .output = "ny" }}, .{ .max_work = 1 }));
    const Failure = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var owned = try Map.initAnalyzed(alloc, &analysis.whitespace_analyzer, &.{.{ .input = "NEW YORK", .output = "NY" }}, .{});
            defer owned.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failure.run, .{});
}
