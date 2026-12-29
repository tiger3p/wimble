//! String-local token matching for correlated JSON filters. Analysis is shared
//! by sibling clauses; phrase matching uses the ordinary positional evaluator.
const std = @import("std");
const analysis = @import("../analysis/analyzer.zig");
const indexing = @import("../analysis/indexing.zig");
const synonyms = @import("../analysis/synonyms.zig");
const schema_mod = @import("../model/schema.zig");
const spans = @import("../query/spans.zig");
const execution = @import("../runtime/execution.zig");
const A = std.mem.Allocator;

pub const Mode = enum { all, any, phrase };
/// Terms are indexed tokens, without implicit query analysis.
pub const Plan = struct { terms: []const []const u8, mode: Mode };
const Matcher = struct { plan: Plan, phrase: ?spans.Node = null };

/// All allocations belong to the enclosing query arena. The inner arena reuses
/// analysis storage between strings; no token borrow survives begin().
pub const Evaluator = struct {
    allocator: A,
    scratch: std.heap.ArenaAllocator,
    analyzer: analysis.Analyzer,
    rules: ?*const synonyms.Map,
    keep_original: bool,
    options: indexing.Options,
    matchers: []Matcher,

    pub fn init(a: A, schema: *const schema_mod.Schema, field: u16, plans: []const Plan) !Evaluator {
        const def = schema.field(field);
        if (!def.json_options.analyzed_strings) return error.InvalidQuery;
        const matchers = try a.alloc(Matcher, plans.len);
        for (plans, matchers) |plan, *matcher| {
            matcher.* = .{ .plan = plan };
            if (plan.mode != .phrase) continue;
            const children = try a.alloc(spans.Node, plan.terms.len);
            const references = try a.alloc(*spans.Node, plan.terms.len);
            const positions = try a.alloc(u32, plan.terms.len);
            for (children, references, positions, 0..) |*child, *ref, *position, i| {
                child.* = .{ .operation = .{ .leaf = i } };
                ref.* = child;
                position.* = @intCast(i);
            }
            matcher.phrase = .{ .operation = .{ .positioned = .{ .children = references, .positions = positions } } };
        }
        return .{ .allocator = a, .scratch = .init(a), .analyzer = try schema.configureAnalyzer(a, def), .rules = schema.indexSynonymMap(field), .keep_original = def.index_synonym_keep_original, .options = def.index_graph, .matchers = matchers };
    }
    pub fn begin(self: *@This(), value: []const u8) ![]const analysis.PositionedToken {
        _ = self.scratch.reset(.retain_capacity);
        try execution.charge(value.len);
        return (try indexing.collectRequest(self.scratch.allocator(), &self.analyzer, value, self.rules, self.keep_original, self.options)).tokens;
    }
    pub fn matches(self: *@This(), index: usize, tokens: []const analysis.PositionedToken) !bool {
        const matcher = &self.matchers[index];
        const plan = matcher.plan;
        if (matcher.phrase) |*root| {
            const Provider = struct {
                allocator: A,
                terms: []const []const u8,
                tokens: []const analysis.PositionedToken,
                pub fn positions(p: @This(), term: usize) ![]const u32 {
                    var out: std.ArrayList(u32) = .empty;
                    for (p.tokens) |token| {
                        try execution.charge(1 + @min(token.text.len, p.terms[term].len));
                        if (std.mem.eql(u8, token.text, p.terms[term])) try out.append(p.allocator, token.pos);
                    }
                    return out.items;
                }
            };
            // Allocation/work is also charged to the enclosing request. The
            // existing indexed graph policy bounds tokens and phrase intervals.
            var limits = spans.Limits{ .max_work = std.math.maxInt(usize), .max_bytes = std.math.maxInt(usize), .max_intervals = self.options.max_tokens };
            return (try root.evaluate(self.allocator, &limits, Provider{ .allocator = self.scratch.allocator(), .terms = plan.terms, .tokens = tokens })).len != 0;
        }
        for (plan.terms) |term| {
            var found = false;
            for (tokens) |token| {
                try execution.charge(1 + @min(token.text.len, term.len));
                if (std.mem.eql(u8, token.text, term)) {
                    found = true;
                    break;
                }
            }
            if (plan.mode == .all and !found) return false;
            if (plan.mode == .any and found) return true;
        }
        return plan.mode == .all;
    }
};
