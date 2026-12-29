//! Arena-owned positional AST preparation. Only schema and the caller's shared
//! budget are borrowed; normalization never sees an unowned caller tree.
const schema_mod = @import("../../model/schema.zig");
const term_dict_codec = @import("../../storage/terms.zig");
const spans = @import("../spans.zig");
const intervals_mod = @import("../intervals.zig");
const paging = @import("../paging.zig");
const budget_mod = @import("budget.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;
const QueryBudget = budget_mod.Budget;
const CompileError = error{ OutOfMemory, InvalidQuery, QueryTooComplex, SearchCancelled };

pub const Context = struct {
    schema: *const schema_mod.Schema,

    pub fn prepareSpan(self: Context, arena: Allocator, span: spans.Query, depth: usize, budget: *QueryBudget) CompileError!spans.Query {
        try self.validatePositionalLimits(span.field, span.max_work, span.max_intervals, span.max_bytes);
        var result = span;
        result.source = try self.prepareSpanSource(arena, span.source, depth, budget, false);
        return result;
    }

    pub fn prepareInterval(self: Context, arena: Allocator, interval: intervals_mod.Query, depth: usize, budget: *QueryBudget) CompileError!intervals_mod.Query {
        if (!std.math.isFinite(interval.pivot) or interval.pivot <= 0 or !std.math.isFinite(interval.exponent) or interval.exponent <= 0) return error.InvalidQuery;
        try self.validatePositionalLimits(interval.field, interval.max_work, interval.max_intervals, interval.max_bytes);
        var result = interval;
        result.source = try self.prepareSpanSource(arena, interval.source, depth, budget, true);
        result.source = try self.normalizeIntervalSource(arena, result.source, budget);
        var normalized_nodes: usize = 0;
        try checkNormalizedSpan(result.source, depth, &normalized_nodes);
        try budget.addWork(normalized_nodes);
        return result;
    }

    fn prepareSpanSource(self: Context, arena: Allocator, source: spans.Source, depth: usize, budget: *QueryBudget, interval_mode: bool) CompileError!spans.Source {
        try budget.enter(depth);
        switch (source) {
            .extend => |v| {
                if (!interval_mode) return error.InvalidQuery;
                const child = try arena.create(spans.Source);
                child.* = try self.prepareSpanSource(arena, v.source.*, depth + 1, budget, interval_mode);
                return .{ .extend = .{ .source = child, .before = v.before, .after = v.after } };
            },
            .field_mask => |masked| {
                if (masked.field >= self.schema.numFields()) return error.InvalidQuery;
                const def = self.schema.field(masked.field);
                if (!def.isLexical() or !def.positions) return error.InvalidQuery;
                const child = try arena.create(spans.Source);
                child.* = try self.prepareSpanSource(arena, masked.source.*, depth + 1, budget, interval_mode);
                return .{ .field_mask = .{ .field = masked.field, .source = child } };
            },
            .positioned => |p| {
                if (p.terms.len == 0 or p.terms.len > 64 or p.positions.len != p.terms.len or p.positions[0] != 0 or p.positions[p.positions.len - 1] == std.math.maxInt(u32)) return error.InvalidQuery;
                const terms = try arena.alloc([]const u8, p.terms.len);
                for (p.terms, p.positions, 0..) |term, position, i| {
                    if (i > 0 and position <= p.positions[i - 1]) return error.InvalidQuery;
                    terms[i] = (try self.prepareSpanSource(arena, .{ .term = term }, depth + 1, budget, interval_mode)).term;
                }
                return .{ .positioned = .{ .terms = terms, .positions = try arena.dupe(u32, p.positions) } };
            },
            .relation => |relation| {
                const primary = try arena.create(spans.Source);
                primary.* = try self.prepareSpanSource(arena, relation.source.*, depth + 1, budget, interval_mode);
                const reference = try arena.create(spans.Source);
                reference.* = try self.prepareSpanSource(arena, relation.reference.*, depth + 1, budget, interval_mode);
                return .{ .relation = .{ .source = primary, .reference = reference, .kind = relation.kind } };
            },
            .none => return .none,
            .term => |term| {
                if (term.len > term_dict_codec.max_term_len or !std.unicode.utf8ValidateSlice(term)) return error.InvalidQuery;
                try budget.addTermBytes(term.len);
                return .{ .term = try arena.dupe(u8, term) };
            },
            .or_sources, .near, .phrase => {
                const children = switch (source) {
                    .near => |near| near.sources,
                    .phrase => |phrase| phrase,
                    else => source.or_sources,
                };
                if (children.len > budget.remainingNodes()) return error.QueryTooComplex;
                if ((source == .near or source == .phrase) and (children.len == 0 or children.len > 64 or (!interval_mode and source == .near and children.len < 2))) return error.InvalidQuery;
                const result = try arena.alloc(spans.Source, children.len);
                for (children, result) |child, *out| out.* = try self.prepareSpanSource(arena, child, depth + 1, budget, interval_mode);
                if ((source == .phrase or source == .near) and result.len == 1) return result[0];
                if (source == .phrase) return .{ .phrase = result };
                if (source == .near) return .{ .near = .{ .sources = result, .slop = source.near.slop, .ordered = source.near.ordered } };
                // SpanOr preserves duplicate occurrences and their frequency contribution.
                // Interval disjunctions instead collapse identical sources into minimal windows.
                if (!interval_mode) return .{ .or_sources = result };
                var unique: std.AutoHashMapUnmanaged([32]u8, void) = .empty;
                var selected: std.ArrayList(spans.Source) = .empty;
                for (result) |child| {
                    const work = spanSourceWork(child);
                    try budget.addWork(work);
                    const entry = try unique.getOrPut(arena, paging.spanFingerprint(child));
                    if (!entry.found_existing) try selected.append(arena, child);
                }
                if (selected.items.len == 1) return selected.items[0];
                return .{ .or_sources = try selected.toOwnedSlice(arena) };
            },
            .repeating => |repeat| {
                if (!interval_mode) return error.InvalidQuery;
                if (repeat.count < 1 or repeat.count > 64) return error.InvalidQuery;
                const child = try arena.create(spans.Source);
                child.* = try self.prepareSpanSource(arena, repeat.source.*, depth + 1, budget, interval_mode);
                return .{ .repeating = .{ .source = child, .count = repeat.count } };
            },
            .filter => |filter| {
                if (!interval_mode) return error.InvalidQuery;
                const child = try arena.create(spans.Source);
                child.* = try self.prepareSpanSource(arena, filter.source.*, depth + 1, budget, interval_mode);
                return .{ .filter = .{ .source = child, .max_gaps = filter.max_gaps, .max_width = filter.max_width } };
            },
            .position_range => |range| {
                if (range.start > range.end) return error.InvalidQuery;
                const child = try arena.create(spans.Source);
                child.* = try self.prepareSpanSource(arena, range.source.*, depth + 1, budget, interval_mode);
                return .{ .position_range = .{ .source = child, .start = range.start, .end = range.end } };
            },
            .excluding => |exclude| {
                const include = try arena.create(spans.Source);
                const excluded = try arena.create(spans.Source);
                include.* = try self.prepareSpanSource(arena, exclude.include.*, depth + 1, budget, interval_mode);
                excluded.* = try self.prepareSpanSource(arena, exclude.exclude.*, depth + 1, budget, interval_mode);
                return .{ .excluding = .{ .include = include, .exclude = excluded, .pre = exclude.pre, .post = exclude.post } };
            },
            .containing, .within => |pair| {
                const big = try arena.create(spans.Source);
                const little = try arena.create(spans.Source);
                big.* = try self.prepareSpanSource(arena, pair.big.*, depth + 1, budget, interval_mode);
                little.* = try self.prepareSpanSource(arena, pair.little.*, depth + 1, budget, interval_mode);
                const result = spans.Pair{ .big = big, .little = little };
                return if (source == .containing) .{ .containing = result } else .{ .within = result };
            },
        }
    }
    fn isSingletonInterval(source: spans.Source) bool {
        return switch (source) {
            .term => true,
            .none => false,
            .positioned => |p| p.positions.len > 0 and p.positions[p.positions.len - 1] == 0,
            .repeating => |repeat| repeat.count == 1 and isSingletonInterval(repeat.source.*),
            .filter => |filter| isSingletonInterval(filter.source.*),
            .field_mask => |masked| isSingletonInterval(masked.source.*),
            .extend => |v| v.before == 0 and v.after == 0 and isSingletonInterval(v.source.*),
            .position_range => |range| isSingletonInterval(range.source.*),
            .excluding => |exclude| isSingletonInterval(exclude.include.*),
            .containing => |pair| isSingletonInterval(pair.big.*),
            .within => |pair| isSingletonInterval(pair.little.*),
            .relation => |relation| isSingletonInterval(relation.source.*),
            .near => |near| near.sources.len == 1 and isSingletonInterval(near.sources[0]),
            .phrase => |children| children.len == 1 and isSingletonInterval(children[0]),
            .or_sources => |children| blk: {
                for (children) |child| if (!isSingletonInterval(child)) break :blk false;
                break :blk children.len > 0;
            },
        };
    }
    fn splitIntervalDisjunction(self: Context, arena: Allocator, source: spans.Source, budget: *QueryBudget) CompileError![]const spans.Source {
        const choices = try self.pullUpIntervals(arena, source, budget);
        var singletons: std.ArrayList(spans.Source) = .empty;
        var wider: std.ArrayList(spans.Source) = .empty;
        for (choices) |choice| {
            if (isSingletonInterval(choice)) try singletons.append(arena, choice) else try wider.append(arena, choice);
        }
        if (singletons.items.len > 0) {
            if (singletons.items.len > 1) {
                try budget.addNodes(1);
            }
            const grouped: spans.Source = if (singletons.items.len == 1) singletons.items[0] else .{ .or_sources = try singletons.toOwnedSlice(arena) };
            try wider.insert(arena, 0, grouped);
        }
        return wider.toOwnedSlice(arena);
    }
    /// Max-gaps pulls disjunctions up after ordinary normalization. Rebuilt near
    /// nodes keep their subsource boundaries and duplicate roles (native constructors
    /// do not re-run factory flattening or repeated-source grouping here).
    fn pullUpIntervals(self: Context, arena: Allocator, source: spans.Source, budget: *QueryBudget) CompileError![]const spans.Source {
        if (source == .or_sources) {
            var flat: std.ArrayList(spans.Source) = .empty;
            for (source.or_sources) |child| {
                try budget.addWork(1);
                const pulled = try self.pullUpIntervals(arena, child, budget);
                if (pulled.len > 4096 -| flat.items.len) return error.QueryTooComplex;
                try flat.appendSlice(arena, pulled);
            }
            return flat.toOwnedSlice(arena);
        }
        if (source == .repeating) {
            const repeat = source.repeating;
            if (repeat.count == 0) return &.{.none};
            const options = try self.splitIntervalDisjunction(arena, repeat.source.*, budget);
            if (options.len == 0) return &.{.none};
            if (repeat.count == 1) return options;
            if (options.len == 1) {
                try budget.addNodes(2);
                const child = try arena.create(spans.Source);
                child.* = options[0];
                const singleton = try arena.alloc(spans.Source, 1);
                singleton[0] = .{ .repeating = .{ .source = child, .count = repeat.count } };
                return singleton;
            }
            var combinations: usize = 1;
            for (0..repeat.count) |_| {
                if (options.len > 4096 / combinations) return error.QueryTooComplex;
                combinations *= options.len;
            }
            const results = try arena.alloc(spans.Source, combinations);
            for (results, 0..) |*out, ordinal| {
                try budget.addNodes(@as(usize, repeat.count) + 1);
                const selected = try arena.alloc(spans.Source, repeat.count);
                var choice = ordinal;
                for (selected) |*item| {
                    item.* = options[choice % options.len];
                    choice /= options.len;
                }
                out.* = .{ .near = .{ .sources = selected, .ordered = true, .slop = std.math.maxInt(u32) } };
            }
            return results;
        }
        if (source == .extend) {
            const v = source.extend;
            const alternatives = try self.pullUpIntervals(arena, v.source.*, budget);
            const results = try arena.alloc(spans.Source, alternatives.len);
            for (alternatives, results) |alternative, *out| {
                try budget.addNodes(2);
                const child = try arena.create(spans.Source);
                child.* = alternative;
                out.* = .{ .extend = .{ .source = child, .before = v.before, .after = v.after } };
            }
            return results;
        }
        if (source == .field_mask) {
            const masked = source.field_mask;
            const alternatives = try self.pullUpIntervals(arena, masked.source.*, budget);
            const results = try arena.alloc(spans.Source, alternatives.len);
            for (alternatives, results) |alternative, *out| {
                try budget.addNodes(2);
                const child = try arena.create(spans.Source);
                child.* = alternative;
                out.* = .{ .field_mask = .{ .field = masked.field, .source = child } };
            }
            return results;
        }
        if (source == .near) {
            const children = source.near.sources;
            const choices = try arena.alloc([]const spans.Source, children.len);
            var combinations: usize = 1;
            for (children, choices) |child, *options| {
                options.* = try self.splitIntervalDisjunction(arena, child, budget);
                if (options.len == 0) return &.{.none};
                if (options.len > 4096 / combinations) return error.QueryTooComplex;
                combinations *= options.len;
            }
            if (combinations > 1) {
                const results = try arena.alloc(spans.Source, combinations);
                for (results, 0..) |*out, ordinal| {
                    try budget.addNodes(children.len + 1);
                    const selected = try arena.alloc(spans.Source, children.len);
                    var choice = ordinal;
                    for (choices, selected) |options, *item| {
                        item.* = options[choice % options.len];
                        choice /= options.len;
                    }
                    out.* = .{ .near = .{ .sources = selected, .ordered = source.near.ordered, .slop = source.near.slop } };
                }
                return results;
            }
        } else if (source == .filter and source.filter.max_gaps == null and source.filter.max_width != null) {
            const choices = try self.splitIntervalDisjunction(arena, source.filter.source.*, budget);
            if (choices.len > 1) {
                const results = try arena.alloc(spans.Source, choices.len);
                for (choices, results) |choice, *out| {
                    try budget.addNodes(2);
                    const child = try arena.create(spans.Source);
                    child.* = choice;
                    out.* = .{ .filter = .{ .source = child, .max_width = source.filter.max_width } };
                }
                return results;
            }
        }
        const singleton = try arena.alloc(spans.Source, 1);
        singleton[0] = source;
        return singleton;
    }
    fn normalizeIntervalSource(self: Context, arena: Allocator, source: spans.Source, budget: *QueryBudget) CompileError!spans.Source {
        try budget.addWork(1);
        if (source == .near and source.near.slop != std.math.maxInt(u32)) {
            try budget.addNodes(2);
            const child = try arena.create(spans.Source);
            child.* = .{ .near = .{ .sources = source.near.sources, .ordered = source.near.ordered, .slop = std.math.maxInt(u32) } };
            return self.normalizeIntervalSource(arena, .{ .filter = .{ .source = child, .max_gaps = source.near.slop } }, budget);
        }
        var result = source;
        switch (source) {
            .relation => |relation| {
                @constCast(relation.source).* = try self.normalizeIntervalSource(arena, relation.source.*, budget);
                @constCast(relation.reference).* = try self.normalizeIntervalSource(arena, relation.reference.*, budget);
            },
            .term, .none, .positioned => {},
            .field_mask => |masked| @constCast(masked.source).* = try self.normalizeIntervalSource(arena, masked.source.*, budget),
            .extend => |v| @constCast(v.source).* = try self.normalizeIntervalSource(arena, v.source.*, budget),
            .position_range => |range| @constCast(range.source).* = try self.normalizeIntervalSource(arena, range.source.*, budget),
            .filter => |filter| {
                const normalized = try self.normalizeIntervalSource(arena, filter.source.*, budget);
                const alternatives = if (filter.max_gaps != null) try self.pullUpIntervals(arena, normalized, budget) else &.{normalized};
                if (alternatives.len == 0) return .none;
                if (alternatives.len > 1) {
                    const filtered = try arena.alloc(spans.Source, alternatives.len);
                    for (alternatives, filtered) |alternative, *out| {
                        try budget.addNodes(2);
                        const child = try arena.create(spans.Source);
                        child.* = alternative;
                        out.* = .{ .filter = .{ .source = child, .max_gaps = filter.max_gaps, .max_width = filter.max_width } };
                    }
                    return .{ .or_sources = filtered };
                }
                @constCast(filter.source).* = alternatives[0];
            },
            .repeating => |repeat| @constCast(repeat.source).* = try self.normalizeIntervalSource(arena, repeat.source.*, budget),
            .excluding => |exclude| {
                @constCast(exclude.include).* = try self.normalizeIntervalSource(arena, exclude.include.*, budget);
                @constCast(exclude.exclude).* = try self.normalizeIntervalSource(arena, exclude.exclude.*, budget);
            },
            .containing, .within => |pair| {
                @constCast(pair.big).* = try self.normalizeIntervalSource(arena, pair.big.*, budget);
                @constCast(pair.little).* = try self.normalizeIntervalSource(arena, pair.little.*, budget);
            },
            .or_sources, .near, .phrase => {
                const children = switch (source) {
                    .near => |near| near.sources,
                    .phrase => |phrase| phrase,
                    else => source.or_sources,
                };
                var flat: std.ArrayList(spans.Source) = .empty;
                for (children) |child| {
                    const normalized = try self.normalizeIntervalSource(arena, child, budget);
                    if (source == .or_sources and normalized == .or_sources) {
                        try flat.appendSlice(arena, normalized.or_sources);
                    } else if (source == .near and source.near.slop == std.math.maxInt(u32) and normalized == .near and normalized.near.slop == std.math.maxInt(u32) and normalized.near.ordered == source.near.ordered) {
                        try flat.appendSlice(arena, normalized.near.sources);
                    } else try flat.append(arena, normalized);
                }
                if (source == .phrase) {
                    // Distribute varied-length disjunctions before minimal-window
                    // selection. Preserve duplicate roles and nested boundaries.
                    const choices = try self.pullUpIntervals(arena, .{ .near = .{ .sources = try flat.toOwnedSlice(arena), .ordered = true, .slop = std.math.maxInt(u32) } }, budget);
                    if (choices.len == 0) return .none;
                    const results = try arena.alloc(spans.Source, choices.len);
                    for (choices, results) |choice, *out| {
                        try budget.addNodes(2);
                        const child = try arena.create(spans.Source);
                        child.* = choice;
                        out.* = .{ .filter = .{ .source = child, .max_gaps = 0 } };
                    }
                    return if (results.len == 1) results[0] else .{ .or_sources = results };
                }
                if (source == .near and flat.items.len > 64) return error.QueryTooComplex;
                var groups: std.ArrayList(spans.Source) = .empty;
                var counts: std.ArrayList(u16) = .empty;
                var unique: std.AutoHashMapUnmanaged([32]u8, usize) = .empty;
                const consecutive = source == .near and source.near.ordered;
                var previous: ?[32]u8 = null;
                for (flat.items) |child| {
                    const fingerprint = paging.spanFingerprint(child);
                    // Hashing walks bounded source trees; account structural input work.
                    const work = spanSourceWork(child);
                    try budget.addWork(work);
                    if (consecutive) {
                        if (previous) |old| if (std.mem.eql(u8, &old, &fingerprint)) {
                            counts.items[counts.items.len - 1] += 1;
                            continue;
                        };
                    } else if (unique.get(fingerprint)) |id| {
                        if (source == .near) counts.items[id] += 1;
                        continue;
                    }
                    try unique.put(arena, fingerprint, groups.items.len);
                    try groups.append(arena, child);
                    try counts.append(arena, 1);
                    previous = fingerprint;
                }
                if (source == .or_sources) return if (groups.items.len == 0) .none else if (groups.items.len == 1) groups.items[0] else .{ .or_sources = try groups.toOwnedSlice(arena) };
                for (groups.items, counts.items) |*child, copies| if (copies > 1) {
                    const repeated = try arena.create(spans.Source);
                    repeated.* = child.*;
                    child.* = .{ .repeating = .{ .source = repeated, .count = copies } };
                };
                if (groups.items.len == 1) {
                    result = groups.items[0];
                    if (source.near.slop != std.math.maxInt(u32)) {
                        const child = try arena.create(spans.Source);
                        child.* = result;
                        return .{ .filter = .{ .source = child, .max_gaps = source.near.slop } };
                    }
                } else result = .{ .near = .{ .sources = try groups.toOwnedSlice(arena), .ordered = source.near.ordered, .slop = source.near.slop } };
            },
        }
        return result;
    }
    fn checkNormalizedSpan(source: spans.Source, depth: usize, nodes: *usize) CompileError!void {
        if (depth > 64 or nodes.* >= 4096) return error.QueryTooComplex;
        nodes.* += 1;
        switch (source) {
            .field_mask => |masked| try checkNormalizedSpan(masked.source.*, depth + 1, nodes),
            .extend => |v| try checkNormalizedSpan(v.source.*, depth + 1, nodes),
            .relation => |relation| {
                try checkNormalizedSpan(relation.source.*, depth + 1, nodes);
                try checkNormalizedSpan(relation.reference.*, depth + 1, nodes);
            },
            .term, .none => {},
            .positioned => |p| {
                if (p.terms.len > 4096 - nodes.*) return error.QueryTooComplex;
                nodes.* += p.terms.len;
            },
            .or_sources, .near, .phrase => {
                const children = switch (source) {
                    .near => |near| near.sources,
                    .phrase => |phrase| phrase,
                    else => source.or_sources,
                };
                for (children) |child| try checkNormalizedSpan(child, depth + 1, nodes);
            },
            .repeating => |repeat| try checkNormalizedSpan(repeat.source.*, depth + 1, nodes),
            .filter => |filter| try checkNormalizedSpan(filter.source.*, depth + 1, nodes),
            .position_range => |range| try checkNormalizedSpan(range.source.*, depth + 1, nodes),
            .excluding => |exclude| {
                try checkNormalizedSpan(exclude.include.*, depth + 1, nodes);
                try checkNormalizedSpan(exclude.exclude.*, depth + 1, nodes);
            },
            .containing, .within => |pair| {
                try checkNormalizedSpan(pair.big.*, depth + 1, nodes);
                try checkNormalizedSpan(pair.little.*, depth + 1, nodes);
            },
        }
    }
    fn spanSourceWork(source: spans.Source) usize {
        return switch (source) {
            .field_mask => |masked| 1 + spanSourceWork(masked.source.*),
            .extend => |v| 1 + spanSourceWork(v.source.*),
            .positioned => |p| blk: {
                var work: usize = 1;
                for (p.terms) |term| work += term.len + 1;
                break :blk work;
            },
            .relation => |relation| 1 + spanSourceWork(relation.source.*) + spanSourceWork(relation.reference.*),
            .term => |term| 1 + term.len,
            .none => 1,
            .or_sources, .phrase => |children| blk: {
                var work: usize = 1;
                for (children) |child| work += spanSourceWork(child);
                break :blk work;
            },
            .near => |near| blk: {
                var work: usize = 1;
                for (near.sources) |child| work += spanSourceWork(child);
                break :blk work;
            },
            .repeating => |repeat| 1 + spanSourceWork(repeat.source.*),
            .filter => |filter| 1 + spanSourceWork(filter.source.*),
            .position_range => |range| 1 + spanSourceWork(range.source.*),
            .excluding => |exclude| 1 + spanSourceWork(exclude.include.*) + spanSourceWork(exclude.exclude.*),
            .containing, .within => |pair| 1 + spanSourceWork(pair.big.*) + spanSourceWork(pair.little.*),
        };
    }

    fn validatePositionalLimits(self: Context, field: u16, max_work: usize, max_intervals: usize, max_bytes: usize) CompileError!void {
        if (field >= self.schema.numFields()) return error.InvalidQuery;
        const def = self.schema.field(field);
        if (!def.isLexical() or !def.positions) return error.InvalidQuery;
        if (max_work == 0 or max_intervals == 0 or max_bytes == 0 or max_work > 10_000_000 or max_intervals > 100_000 or max_bytes > 32 * 1024 * 1024) return error.QueryTooComplex;
    }
};
