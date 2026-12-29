//! Bounded capture replacement with conservative composed source spans.
const allocation_test_mod = @import("../testing/allocations.zig");
const cf = @import("char_contract.zig");
const execution_mod = @import("../runtime/execution.zig");
const regex = @import("../text/regex.zig");
const capture = @import("../text/regex_capture.zig");

// Test-only module dependencies.
const char_filter_mod = @import("char_filter.zig");
const analyzer_mod = @import("analyzer.zig");

const std = @import("std");

const Piece = union(enum) { literal: []const u8, group: u32 };
const Rule = struct { matcher: capture.Matcher, pieces: []const Piece };
fn regexError(err: regex.Error) cf.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.QueryTooComplex => error.NormalizationTooLarge,
        error.SearchCancelled => error.SearchCancelled,
        else => error.InvalidAnalyzerConfig,
    };
}
fn charge(work: *usize, limit: usize, cost: usize) cf.Error!void {
    execution_mod.charge(0) catch |err| return switch (err) {
        error.SearchCancelled => error.SearchCancelled,
        error.QueryTooComplex => error.NormalizationTooLarge,
    };
    if (cost > limit -| work.*) return error.NormalizationTooLarge;
    work.* += cost;
}
fn reference(matcher: *capture.Matcher, name: []const u8) ?u32 {
    const number = std.fmt.parseInt(u32, name, 10) catch return matcher.engine.captures.get(name);
    return if (number <= matcher.engine.capture_count) number else null;
}
fn template(a: std.mem.Allocator, matcher: *capture.Matcher, text: []const u8, work: *usize, limit: usize) cf.Error![]const Piece {
    try charge(work, limit, text.len);
    var parts: std.ArrayList(Piece) = .empty;
    var i: usize = 0;
    var begin: usize = 0;
    while (i < text.len) {
        if (text[i] != '$') {
            i += 1;
            continue;
        }
        if (i > begin) try parts.append(a, .{ .literal = text[begin..i] });
        if (i + 1 < text.len and text[i + 1] == '$') {
            try parts.append(a, .{ .literal = "$" });
            i += 2;
        } else {
            const from = i + 1;
            var end = from;
            var next = from;
            if (from < text.len and text[from] == '{') {
                end = from + 1;
                while (end < text.len and text[end] != '}') : (end += 1) {}
                if (end == text.len) {
                    try parts.append(a, .{ .literal = "$" });
                    i += 1;
                    begin = i;
                    continue;
                }
                next = end + 1;
                if (reference(matcher, text[from + 1 .. end])) |group| try parts.append(a, .{ .group = group });
            } else {
                while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) : (end += 1) {}
                next = end;
                if (end == from) {
                    try parts.append(a, .{ .literal = "$" });
                } else if (reference(matcher, text[from..end])) |group| try parts.append(a, .{ .group = group });
            }
            i = next;
        }
        begin = i;
    }
    if (begin < text.len) try parts.append(a, .{ .literal = text[begin..] });
    return parts.items;
}
fn boundary(source: cf.Output, at: usize) u32 {
    if (at < source.text.len) return cf.spanAt(source, at).start;
    return if (at == 0) 0 else cf.spanAt(source, at - 1).end;
}
fn append(a: std.mem.Allocator, text: *std.ArrayList(u8), spans: *std.ArrayList(cf.Span), bytes: []const u8, span: cf.Span, work: *usize, config: cf.Config) cf.Error!void {
    if (bytes.len > config.max_output_bytes -| text.items.len) return error.NormalizationTooLarge;
    try charge(work, config.max_work, bytes.len);
    try text.appendSlice(a, bytes);
    try spans.appendNTimes(a, span, bytes.len);
}
pub fn apply(a: std.mem.Allocator, source: cf.Output, config: cf.Config) cf.Error!cf.Output {
    var rules: std.ArrayList(Rule) = .empty;
    defer {
        for (rules.items) |*rule| rule.matcher.deinit();
        rules.deinit(a);
    }
    var work: usize = 0;
    for (config.mappings) |mapping| {
        try charge(&work, config.max_work, 1);
        var matcher = capture.Matcher.init(a, mapping.from, .{}, config.max_work -| work) catch |err| return regexError(err);
        errdefer matcher.deinit();
        try charge(&work, config.max_work, matcher.engine.work);
        const pieces = try template(a, &matcher, mapping.to, &work, config.max_work);
        try rules.append(a, .{ .matcher = matcher, .pieces = pieces });
    }
    var text: std.ArrayList(u8) = .empty;
    var spans: std.ArrayList(cf.Span) = .empty;
    var at: usize = 0;
    var last_nonempty_end: ?usize = null;
    while (at <= source.text.len) {
        try charge(&work, config.max_work, 1);
        var selected: ?capture.Match = null;
        var rule_index: usize = 0;
        for (rules.items, 0..) |*rule, i| {
            const before = rule.matcher.engine.work;
            rule.matcher.engine.max_work = before +| (config.max_work -| work);
            var result = rule.matcher.findFrom(source.text, at) catch |err| return regexError(err);
            if (result) |found| if (found.whole().start == found.whole().end and last_nonempty_end == found.whole().end) {
                result = if (found.whole().end == source.text.len) null else rule.matcher.findFrom(source.text, found.whole().end + (std.unicode.utf8ByteSequenceLength(source.text[found.whole().end]) catch return error.InvalidUtf8)) catch |err| return regexError(err);
            };
            try charge(&work, config.max_work, rule.matcher.engine.work - before);
            if (result) |matched| {
                if (selected == null or matched.whole().start < selected.?.whole().start or (matched.whole().start == selected.?.whole().start and matched.whole().end > selected.?.whole().end)) {
                    selected = matched;
                    rule_index = i;
                }
            }
        }
        if (selected) |matched| {
            const range = matched.whole();
            const gap = range.start - at;
            if (gap > config.max_output_bytes -| text.items.len) return error.NormalizationTooLarge;
            try charge(&work, config.max_work, gap);
            try text.appendSlice(a, source.text[at..range.start]);
            for (at..range.start) |i| try spans.append(a, cf.spanAt(source, i));
            at = range.start;
            const output_start = text.items.len;
            const span = cf.Span{ .start = boundary(source, at), .end = if (range.end > at) cf.spanAt(source, range.end - 1).end else boundary(source, at), .exact = false };
            for (rules.items[rule_index].pieces) |piece| {
                try charge(&work, config.max_work, 1);
                switch (piece) {
                    .literal => |bytes| try append(a, &text, &spans, bytes, span, &work, config),
                    .group => |group| if (matched.groups[group]) |g| {
                        try append(a, &text, &spans, source.text[g.start..g.end], span, &work, config);
                    },
                }
            }
            if (std.mem.eql(u8, source.text[at..range.end], text.items[output_start..])) for (output_start..text.items.len, at..range.end) |out, original| {
                spans.items[out] = cf.spanAt(source, original);
            };
            if (range.end > at) {
                at = range.end;
                last_nonempty_end = at;
                continue;
            }
        } else {
            const tail = source.text[at..];
            if (tail.len > config.max_output_bytes -| text.items.len) return error.NormalizationTooLarge;
            try charge(&work, config.max_work, tail.len);
            try text.appendSlice(a, tail);
            for (at..source.text.len) |i| try spans.append(a, cf.spanAt(source, i));
            break;
        }
        if (at == source.text.len) break;
        // After a zero-width match copy one whole scalar, never split UTF-8.
        const width = std.unicode.utf8ByteSequenceLength(source.text[at]) catch return error.InvalidUtf8;
        if (width > config.max_output_bytes -| text.items.len) return error.NormalizationTooLarge;
        try charge(&work, config.max_work, width);
        try text.appendSlice(a, source.text[at..][0..width]);
        for (0..width) |i| try spans.append(a, cf.spanAt(source, at + i));
        at += width;
    }
    return .{ .text = text.items, .spans = spans.items };
}

test "capture char filter composed offsets empty scalar progress precedence and limits" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const analysis = analyzer_mod;
    const analyzer = try analysis.configured(alloc, "default", false, &.{}, .{ .tokenizer = .whitespace, .char_filters = &.{
        .{ .kind = .html },
        .{ .kind = .regex_capture, .mappings = &.{.{ .from = "(?<first>한)(글)", .to = "${2} ${first} $$" }} },
    } });
    var stream = try analyzer.tokenStream(alloc, "<b>한글</b> Z");
    for ([_][]const u8{ "글", "한", "$" }) |term| {
        try std.testing.expect(stream.next());
        try std.testing.expectEqualStrings(term, stream.token.text);
        try std.testing.expectEqual(@as(u32, 3), stream.token.start);
        try std.testing.expectEqual(@as(u32, 9), stream.token.end);
        try std.testing.expect(!stream.token.exact_byte_offsets);
    }
    try std.testing.expect(stream.next());
    try std.testing.expectEqualStrings("Z", stream.token.text);
    try std.testing.expect(stream.token.exact_byte_offsets);
    try std.testing.expect(!stream.next());
    try std.testing.expectEqual(@as(u32, 15), (try stream.end()).offset);
    const zero = try char_filter_mod.apply(alloc, "한", &.{.{ .kind = .regex_capture, .mappings = &.{.{ .from = "()", .to = "X" }} }});
    try std.testing.expectEqualStrings("X한X", zero.text);
    try std.testing.expectEqualDeep(cf.Span{ .start = 0, .end = 0, .exact = false }, zero.spans[0]);
    try std.testing.expectEqualDeep(cf.Span{ .start = 3, .end = 3, .exact = false }, zero.spans[4]);
    const precedence = try char_filter_mod.apply(alloc, "ab", &.{.{ .kind = .regex_capture, .mappings = &.{ .{ .from = "(a|ab)", .to = "short" }, .{ .from = "(ab)", .to = "long" }, .{ .from = "ab", .to = "tie" } } }});
    try std.testing.expectEqualStrings("long", precedence.text);
    const identity = try char_filter_mod.apply(alloc, "한글", &.{.{ .kind = .regex_capture, .mappings = &.{.{ .from = "(한)(글)", .to = "$1$2" }} }});
    try std.testing.expectEqualStrings("한글", identity.text);
    try std.testing.expectEqual(@as(usize, "한글".len), identity.spans.len);
    for (identity.spans, 0..) |span, i| try std.testing.expectEqualDeep(cf.Span{ .start = @intCast(i), .end = @intCast(i + 1) }, span);
    try std.testing.expectError(error.NormalizationTooLarge, char_filter_mod.apply(alloc, "a", &.{.{ .kind = .regex_capture, .mappings = &.{.{ .from = "(a)", .to = "xxxx" }}, .max_output_bytes = 3 }}));
    try std.testing.expectError(error.NormalizationTooLarge, char_filter_mod.apply(alloc, "a", &.{.{ .kind = .regex_capture, .mappings = &.{.{ .from = "(a)", .to = "x" }}, .max_work = 1 }}));
    try std.testing.expectError(error.InvalidAnalyzerConfig, char_filter_mod.apply(alloc, "a", &.{.{ .kind = .regex_capture, .mappings = &.{.{ .from = "(a)\\1", .to = "x" }} }}));
}

test "capture char filter all allocation failures" {
    const Helpers = struct {
        fn check(a: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const result = try char_filter_mod.apply(arena.allocator(), "aa12 bb34", &.{.{ .kind = .regex_capture, .mappings = &.{.{ .from = "(?<word>[a-z]+)([0-9]+)", .to = "$2-${word}-$$" }} }});
            try std.testing.expectEqualStrings("12-aa-$ 34-bb-$", result.text);
        }
    };
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Helpers.check, .{});
}
