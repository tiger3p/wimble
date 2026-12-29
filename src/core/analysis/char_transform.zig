//! Source-preserving HTML text extraction and bounded whole-match replacement.
const cf = @import("char_contract.zig");
const execution_mod = @import("../runtime/execution.zig");
const Regex = @import("../text/regex.zig");
const html_entity_mod = @import("html_entity.zig");
// Test-only module dependencies.
const char_filter_mod = @import("char_filter.zig");
const html_entities_mod = @import("../text/data/html_entities.zig");

const std = @import("std");

fn regexError(err: Regex.Error) cf.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.QueryTooComplex => error.NormalizationTooLarge,
        error.SearchCancelled => error.SearchCancelled,
        else => error.InvalidAnalyzerConfig,
    };
}
pub fn apply(a: std.mem.Allocator, source: cf.Output, config: cf.Config) cf.Error!cf.Output {
    var engines: std.ArrayList(Regex.Engine) = .empty;
    defer {
        for (engines.items) |*e| e.deinit();
        engines.deinit(a);
    }
    var work: usize = 0;
    if (config.kind == .regex) for (config.mappings) |rule| {
        var engine = Regex.Engine.init(a, rule.from, .{}, config.max_work -| work) catch |err| return regexError(err);
        errdefer engine.deinit();
        if (engine.accept(engine.root)) return error.InvalidAnalyzerConfig;
        work += engine.work;
        try engines.append(a, engine);
    };
    var text: std.ArrayList(u8) = .empty;
    var spans: std.ArrayList(cf.Span) = .empty;
    var at: usize = 0;
    while (at < source.text.len) {
        execution_mod.charge(0) catch |err| return switch (err) {
            error.SearchCancelled => error.SearchCancelled,
            error.QueryTooComplex => error.NormalizationTooLarge,
        };
        if (work >= config.max_work) return error.NormalizationTooLarge;
        work += 1;
        var consumed: usize = std.unicode.utf8ByteSequenceLength(source.text[at]) catch return error.InvalidUtf8;
        var replacement = source.text[at..][0..consumed];
        var scalar_bytes: [4]u8 = undefined;
        if (config.kind == .html) {
            if (source.text[at] == '<' and at + 1 < source.text.len and (std.ascii.isAlphabetic(source.text[at + 1]) or source.text[at + 1] == '/' or source.text[at + 1] == '!')) {
                var end = at + 1;
                var quote: u8 = 0;
                const comment = std.mem.startsWith(u8, source.text[at..], "<!--");
                while (end < source.text.len) : (end += 1) {
                    if (work >= config.max_work) return error.NormalizationTooLarge;
                    work += 1;
                    const ch = source.text[end];
                    if (comment) {
                        if (std.mem.startsWith(u8, source.text[end..], "-->")) {
                            end += 2;
                            break;
                        }
                    } else if (quote != 0) {
                        if (ch == quote) quote = 0;
                    } else if (ch == '\'' or ch == '"') {
                        quote = ch;
                    } else if (ch == '>') break;
                }
                if (end < source.text.len) {
                    consumed = end - at + 1;
                    replacement = " ";
                    var name_end = at + 1;
                    while (name_end < end and std.ascii.isAlphabetic(source.text[name_end])) : (name_end += 1) {}
                    const name = source.text[at + 1 .. name_end];
                    if (std.ascii.eqlIgnoreCase(name, "script") or std.ascii.eqlIgnoreCase(name, "style")) {
                        var close = end + 1;
                        while (close < source.text.len) : (close += 1) {
                            if (work >= config.max_work) return error.NormalizationTooLarge;
                            work += 1;
                            if (source.text[close] != '<' or close + 2 + name.len >= source.text.len) continue;
                            if (source.text[close + 1] != '/' or !std.ascii.eqlIgnoreCase(source.text[close + 2 ..][0..name.len], name)) continue;
                            var tail = close + 2 + name.len;
                            while (tail < source.text.len and std.ascii.isWhitespace(source.text[tail])) : (tail += 1) {
                                if (work >= config.max_work) return error.NormalizationTooLarge;
                                work += 1;
                            }
                            if (tail < source.text.len and source.text[tail] == '>') {
                                consumed = tail - at + 1;
                                break;
                            }
                        }
                        if (close == source.text.len) consumed = source.text.len - at;
                    }
                }
            } else if (source.text[at] == '&') {
                if (try entity(source.text[at + 1 ..], &scalar_bytes, &work, config.max_work)) |decoded| {
                    consumed = decoded.consumed + 1;
                    replacement = decoded.text;
                }
            }
        } else {
            var longest: usize = 0;
            for (engines.items, config.mappings) |*engine, rule| {
                const before = engine.work;
                engine.max_work = engine.work +| (config.max_work -| work);
                var state = engine.root;
                var end = at;
                while (end < source.text.len and state != 0) {
                    const width = std.unicode.utf8ByteSequenceLength(source.text[end]) catch return error.InvalidUtf8;
                    state = engine.advance(state, std.unicode.utf8Decode(source.text[end..][0..width]) catch return error.InvalidUtf8) catch |err| return regexError(err);
                    end += width;
                    if (engine.accept(state) and end - at > longest) {
                        longest = end - at;
                        replacement = rule.to;
                    }
                }
                work += engine.work - before;
            }
            if (longest > 0) consumed = longest;
        }
        if (replacement.len > config.max_output_bytes -| text.items.len or replacement.len > config.max_work -| work) return error.NormalizationTooLarge;
        work += replacement.len;
        try text.appendSlice(a, replacement);
        if (std.mem.eql(u8, replacement, source.text[at..][0..consumed])) {
            for (0..consumed) |i| try spans.append(a, cf.spanAt(source, at + i));
        } else try spans.appendNTimes(a, .{ .start = cf.spanAt(source, at).start, .end = cf.spanAt(source, at + consumed - 1).end, .exact = false }, replacement.len);
        at += consumed;
    }
    return .{ .text = text.items, .spans = spans.items };
}

pub const entity = html_entity_mod.entity;

test "HTML all named references numeric recovery and original spans" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const table = html_entities_mod;
    for (table.entries) |entry| {
        const input = try std.fmt.allocPrint(alloc, "&{s}", .{entry.name});
        const result = try char_filter_mod.apply(alloc, input, &.{.{ .kind = .html }});
        try std.testing.expectEqualStrings(entry.value, result.text);
        try std.testing.expectEqual(entry.value.len, result.spans.len);
        for (result.spans) |span| {
            try std.testing.expectEqual(@as(u32, 0), span.start);
            try std.testing.expectEqual(@as(u32, @intCast(input.len)), span.end);
            try std.testing.expect(!span.exact);
        }
    }
    const input = "&notit; &#X80; &#0; &#xD800; &#99999999999999; &unknown;";
    const result = try char_filter_mod.apply(alloc, input, &.{.{ .kind = .html }});
    try std.testing.expectEqualStrings("¬it; € � � � &unknown;", result.text);
    try std.testing.expectError(error.NormalizationTooLarge, char_filter_mod.apply(alloc, input, &.{.{ .kind = .html, .max_work = 2 }}));
}
