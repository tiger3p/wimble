//! Explicit HTML stripping profile: lexical recovery, inline joins, block
//! separators and preserved tag spans; never constructs a DOM.
const allocation_test_mod = @import("../testing/allocations.zig");
const cf = @import("char_contract.zig");
const unicode_core_data_mod = @import("../text/data/unicode_core_data.zig");
const html_entity_mod = @import("html_entity.zig");

// Test-only module dependencies.
const char_filter_mod = @import("char_filter.zig");
const analyzer_mod = @import("analyzer.zig");
const schema_mod = @import("../model/schema.zig");
const snapshot_mod = @import("../index/catalog/snapshot.zig");

const std = @import("std");

const inline_tags = [_][]const u8{ "a", "b", "i", "q", "s", "u", "abbr", "acronym", "basefont", "bdo", "big", "cite", "code", "dfn", "em", "font", "img", "input", "kbd", "label", "samp", "select", "small", "span", "strike", "strong", "sub", "sup", "textarea", "tt", "var" };
const Parser = struct {
    a: std.mem.Allocator,
    source: cf.Output,
    config: cf.Config,
    work: usize = 0,
    text: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(cf.Span) = .empty,
    fn charge(self: *Parser, cost: usize) cf.Error!void {
        if (cost > self.config.max_work -| self.work) return error.NormalizationTooLarge;
        self.work += cost;
    }
    fn original(self: *Parser, begin: usize, end: usize) cf.Error!void {
        const bytes = self.source.text[begin..end];
        if (bytes.len > self.config.max_output_bytes -| self.text.items.len) return error.NormalizationTooLarge;
        try self.charge(bytes.len);
        try self.text.appendSlice(self.a, bytes);
        for (begin..end) |i| try self.spans.append(self.a, cf.spanAt(self.source, i));
    }
    fn replacement(self: *Parser, begin: usize, end: usize, bytes: []const u8) cf.Error!void {
        if (bytes.len > self.config.max_output_bytes -| self.text.items.len) return error.NormalizationTooLarge;
        try self.charge(bytes.len);
        try self.text.appendSlice(self.a, bytes);
        try self.spans.appendNTimes(self.a, .{ .start = cf.spanAt(self.source, begin).start, .end = cf.spanAt(self.source, end - 1).end, .exact = false }, bytes.len);
    }
    fn escaped(self: *Parser, name: []const u8) cf.Error!bool {
        for (self.config.escaped_tags) |tag| {
            try self.charge(1 + @min(tag.len, name.len));
            if (std.ascii.eqlIgnoreCase(tag, name)) return true;
        }
        return false;
    }
    fn scalar(self: *Parser, at: usize) cf.Error!struct { cp: u21, width: u3 } {
        const width = std.unicode.utf8ByteSequenceLength(self.source.text[at]) catch return error.InvalidUtf8;
        try self.charge(width);
        return .{ .cp = std.unicode.utf8Decode(self.source.text[at..][0..width]) catch return error.InvalidUtf8, .width = width };
    }
    fn nameChar(self: *Parser, cp: u21, first: bool) cf.Error!bool {
        if (cp < 128) return cp == ':' or cp == '_' or std.ascii.isAlphabetic(@intCast(cp)) or (!first and (std.ascii.isDigit(@intCast(cp)) or cp == '-' or cp == '.'));
        return if (first) self.property("ID_Start", cp) else self.property("ID_Continue", cp);
    }
    fn property(self: *Parser, comptime name: []const u8, cp: u21) cf.Error!bool {
        const data = unicode_core_data_mod;
        const ranges = if (std.mem.eql(u8, name, "White_Space")) &data.white_space else if (std.mem.eql(u8, name, "ID_Start")) &data.id_start else &data.id_continue;
        var low: usize = 0;
        var high = ranges.len;
        while (low < high) {
            try self.charge(1);
            const middle = low + (high - low) / 2;
            const range = ranges[middle];
            if (cp < range.lo) high = middle else if (cp > range.hi) low = middle + 1 else return true;
        }
        return false;
    }
    fn spaces(self: *Parser, start: usize) cf.Error!usize {
        var at = start;
        while (at < self.source.text.len) {
            const s = try self.scalar(at);
            const white = if (s.cp < 128) std.ascii.isWhitespace(@intCast(s.cp)) else try self.property("White_Space", s.cp);
            if (!white) break;
            at += s.width;
        }
        return at;
    }
    fn quoted(self: *Parser, start: usize) cf.Error!?usize {
        const input = self.source.text;
        const quote = input[start];
        var at = start + 1;
        while (at < input.len) {
            try self.charge(1);
            if (input[at] == quote) return at + 1;
            if (input[at] == '\\' and at + 1 < input.len) at += 1;
            at += 1;
        }
        return null;
    }
    /// Nested SSI inside a comment masks quoted terminators; ordinary HTML
    /// comments use their first --> regardless of quoted text.
    fn comment(self: *Parser, start: usize) cf.Error!usize {
        const input = self.source.text;
        var at = start + 4;
        while (at < input.len) {
            try self.charge(1);
            if (std.mem.startsWith(u8, input[at..], "<!--#")) {
                at = try self.ssi(at + 5);
                continue;
            }
            if (std.mem.startsWith(u8, input[at..], "-->")) return at + 3;
            at += 1;
        }
        return input.len;
    }
    fn ssi(self: *Parser, start: usize) cf.Error!usize {
        const input = self.source.text;
        var at = start;
        while (at < input.len) {
            try self.charge(1);
            if (input[at] == '\'' or input[at] == '"') {
                at = (try self.quoted(at)) orelse return input.len;
                continue;
            }
            if (std.mem.startsWith(u8, input[at..], "-->")) return at + 3;
            at += 1;
        }
        return input.len;
    }
    fn raw(self: *Parser, start: usize, name: []const u8) cf.Error!?struct { start: usize, end: usize } {
        const input = self.source.text;
        var at = start;
        while (at < input.len) {
            try self.charge(1);
            if (std.mem.startsWith(u8, input[at..], "<!--")) {
                at += 4;
                while (at < input.len) {
                    try self.charge(1);
                    if (std.mem.startsWith(u8, input[at..], "<!--#")) {
                        at = try self.ssi(at + 5);
                        continue;
                    }
                    if (input[at] == '\'' or input[at] == '"') {
                        at = (try self.quoted(at)) orelse return null;
                        continue;
                    }
                    if (std.mem.startsWith(u8, input[at..], "-->")) {
                        at += 3;
                        break;
                    }
                    at += 1;
                }
                continue;
            }
            if (std.mem.startsWith(u8, input[at..], "</")) {
                const begin = try self.spaces(at + 2);
                try self.charge(name.len);
                if (name.len <= input.len - begin and std.ascii.eqlIgnoreCase(input[begin..][0..name.len], name)) {
                    const end = try self.spaces(begin + name.len);
                    if (end < input.len and input[end] == '>') return .{ .start = at, .end = end + 1 };
                }
            }
            at += 1;
        }
        return null;
    }
    /// Returns next input offset only when a construct was recognized.
    fn angle(self: *Parser, start: usize) cf.Error!?usize {
        const input = self.source.text;
        if (std.mem.startsWith(u8, input[start..], "<!--")) return try self.comment(start);
        if (std.mem.startsWith(u8, input[start..], "<![CDATA[")) {
            var end = start + 9;
            while (end < input.len and !std.mem.startsWith(u8, input[end..], "]]>")) : (end += 1) try self.charge(1);
            try self.original(start + 9, end);
            return if (end < input.len) end + 3 else end;
        }
        if (std.mem.startsWith(u8, input[start..], "<!")) {
            var end = start + 2;
            while (end < input.len and input[end] != '>') : (end += 1) try self.charge(1);
            return if (end < input.len) end + 1 else null;
        }
        if (std.mem.startsWith(u8, input[start..], "<?")) {
            var end = start + 2;
            while (end < input.len and input[end] != '>') : (end += 1) try self.charge(1);
            return if (end < input.len and (input[end - 1] == '?' or input[end - 1] == '/')) end + 1 else null;
        }
        var at = start + 1;
        const closing = at < input.len and input[at] == '/';
        if (closing) at += 1;
        at = try self.spaces(at);
        if (at == input.len) return null;
        const begin = at;
        const first = try self.scalar(at);
        if (!try self.nameChar(first.cp, true)) return null;
        at += first.width;
        while (at < input.len) {
            const s = try self.scalar(at);
            if (!try self.nameChar(s.cp, false)) break;
            at += s.width;
        }
        const name = input[begin..at];
        const preserved = try self.escaped(name);
        if (at == input.len) {
            if (preserved) try self.original(start, at);
            return at;
        }
        if (closing) {
            const end = try self.spaces(at);
            if (end == input.len or input[end] != '>') return null;
            at = end + 1;
        } else {
            const tail = try self.spaces(at);
            if (tail == at and input[at] != '=' and input[at] != '>' and input[at] != '/') return null;
            at = tail;
            while (at < input.len and input[at] != '>') {
                try self.charge(1);
                if (std.mem.startsWith(u8, input[at..], "<!--#")) {
                    at = try self.ssi(at + 5);
                    continue;
                }
                if (input[at] == '<') return null;
                if (input[at] == '\'' or input[at] == '"') {
                    at = (try self.quoted(at)) orelse return null;
                    continue;
                }
                at += 1;
            }
            if (at == input.len) return null;
            at += 1;
        }
        const raw_tag = !closing and input[at - 2] != '/' and (std.ascii.eqlIgnoreCase(name, "script") or std.ascii.eqlIgnoreCase(name, "style"));
        if (raw_tag) {
            const close = try self.raw(at, name);
            if (preserved) {
                try self.original(start, at);
                if (close) |end| try self.original(end.start, end.end);
            } else if (close) |end| try self.replacement(start, end.end, "\n");
            return if (close) |end| end.end else input.len;
        }
        if (preserved) {
            try self.original(start, at);
        } else {
            var inline_tag = false;
            for (inline_tags) |tag| {
                try self.charge(1 + @min(tag.len, name.len));
                if (std.ascii.eqlIgnoreCase(tag, name)) {
                    inline_tag = true;
                    break;
                }
            }
            if (!inline_tag) try self.replacement(start, at, "\n");
        }
        return at;
    }
    fn run(self: *Parser) cf.Error!cf.Output {
        const input = self.source.text;
        var at: usize = 0;
        while (at < input.len) {
            try self.charge(1);
            if (input[at] == '<') if (try self.angle(at)) |end| {
                at = end;
                continue;
            };
            if (input[at] == '&') {
                var buffer: [4]u8 = undefined;
                if (try html_entity_mod.entity(input[at + 1 ..], &buffer, &self.work, self.config.max_work)) |entity| {
                    const end = at + 1 + entity.consumed;
                    try self.replacement(at, end, entity.text);
                    at = end;
                    continue;
                }
            }
            const s = try self.scalar(at);
            try self.original(at, at + s.width);
            at += s.width;
        }
        return .{ .text = self.text.items, .spans = self.spans.items };
    }
};
pub fn apply(a: std.mem.Allocator, source: cf.Output, config: cf.Config) cf.Error!cf.Output {
    var parser = Parser{ .a = a, .source = source, .config = config };
    return parser.run();
}

test "HTML strip pinned native lexical recovery oracle" {
    const a = std.testing.allocator;
    const contents = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "testdata/fixtures/lucene_html_strip.tsv", a, .limited(1024 * 1024));
    defer a.free(contents);
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        var fields = std.mem.splitScalar(u8, line, '\t');
        const input_hex = fields.next().?;
        const escaped_names = fields.next().?;
        const expected_hex = fields.next().?;
        const input = try alloc.alloc(u8, input_hex.len / 2);
        _ = try std.fmt.hexToBytes(input, input_hex);
        const expected = try alloc.alloc(u8, expected_hex.len / 2);
        _ = try std.fmt.hexToBytes(expected, expected_hex);
        var names = std.mem.splitScalar(u8, escaped_names, ',');
        var tags: std.ArrayList([]const u8) = .empty;
        while (names.next()) |name| if (name.len > 0) try tags.append(alloc, name);
        const result = try char_filter_mod.apply(alloc, input, &.{.{ .kind = .html_strip, .escaped_tags = tags.items }});
        errdefer std.debug.print("HTML native oracle: {s} escaped={s}\n", .{ input, escaped_names });
        try std.testing.expectEqualStrings(expected, result.text);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 64), count);
}

test "HTML strip source spans escaped ownership budgets and all allocation failures" {
    const a = std.testing.allocator;
    const Helpers = struct {
        fn check(allocator: std.mem.Allocator) !void {
            const tag = try allocator.dupe(u8, "B");
            defer allocator.free(tag);
            const configs = try cf.clone(allocator, &.{.{ .kind = .html_strip, .escaped_tags = &.{tag} }});
            defer cf.deinit(allocator, configs);
            @memset(tag, 'x');
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const result = try char_filter_mod.apply(arena.allocator(), "a<b>한</b><div>z</div>", configs);
            try std.testing.expectEqualStrings("a<b>한</b>\nz\n", result.text);
            try std.testing.expectEqualDeep(cf.Span{ .start = 4, .end = 5 }, result.spans[4]);
            try std.testing.expect(!result.spans[11].exact);
        }
    };
    try allocation_test_mod.checkAllFailures(a, Helpers.check, .{});
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const analysis = analyzer_mod;
    const analyzer = try analysis.configured(alloc, "default", false, &.{}, .{ .tokenizer = .whitespace, .char_filters = &.{.{ .kind = .html_strip }} });
    var stream = try analyzer.tokenStream(alloc, "hello<b>world</b> <div>한글</div>");
    try std.testing.expect(stream.next());
    try std.testing.expectEqualStrings("helloworld", stream.token.text);
    try std.testing.expectEqual(@as(u32, 0), stream.token.start);
    try std.testing.expectEqual(@as(u32, 13), stream.token.end);
    try std.testing.expect(!stream.token.exact_byte_offsets);
    try std.testing.expect(stream.next());
    try std.testing.expectEqualStrings("한글", stream.token.text);
    try std.testing.expect(stream.token.exact_byte_offsets);
    try std.testing.expect(!stream.next());
    try std.testing.expectError(error.NormalizationTooLarge, char_filter_mod.apply(alloc, "<b>aaaa</b>", &.{.{ .kind = .html_strip, .max_output_bytes = 3 }}));
    try std.testing.expectError(error.NormalizationTooLarge, char_filter_mod.apply(alloc, "<!--unfinished", &.{.{ .kind = .html_strip, .max_work = 3 }}));
    try std.testing.expectError(error.InvalidAnalyzerConfig, cf.validate(&.{.{ .kind = .html_strip, .escaped_tags = &.{ "b", "B" } }}));
    try std.testing.expectError(error.InvalidAnalyzerConfig, cf.validate(&.{.{ .kind = .html, .escaped_tags = &.{"b"} }}));
    const Schema = schema_mod.Schema;
    var plain_schema = Schema.init(a);
    defer plain_schema.deinit();
    _ = try plain_schema.addField(.{ .name = "body", .type = .text, .analysis_chain = .{ .tokenizer = .whitespace, .char_filters = &.{.{ .kind = .html_strip }} } });
    var kept_schema = Schema.init(a);
    defer kept_schema.deinit();
    _ = try kept_schema.addField(.{ .name = "body", .type = .text, .analysis_chain = .{ .tokenizer = .whitespace, .char_filters = &.{.{ .kind = .html_strip, .escaped_tags = &.{"b"} }} } });
    try std.testing.expect(!std.mem.eql(u8, &snapshot_mod.snapshot(&plain_schema, &.{}), &snapshot_mod.snapshot(&kept_schema, &.{})));
}
