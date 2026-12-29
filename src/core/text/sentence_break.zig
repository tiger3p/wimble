//! Unicode 16 default sentence boundaries with optional CLDR 46 suppressions.
const data = @import("data/sentence_break_data.zig");

const std = @import("std");

pub const Class = data.Class;
const Token = struct { start: u32, end: u32, kind: Class };
pub fn classify(cp: u21, budget: anytype) !Class {
    var lo: usize = 0;
    var hi: usize = data.ranges.len;
    while (lo < hi) {
        try budget.charge(1);
        const mid = lo + (hi - lo) / 2;
        if (data.ranges[mid].hi < cp) lo = mid + 1 else hi = mid;
    }
    return if (lo < data.ranges.len and data.ranges[lo].lo <= cp) data.ranges[lo].kind else .other;
}
fn paragraph(kind: Class) bool {
    return kind == .cr or kind == .lf or kind == .sep;
}
fn ignored(kind: Class) bool {
    return kind == .extend or kind == .format;
}
fn lookaheadStop(kind: Class) bool {
    return kind == .lower or kind == .upper or kind == .o_letter or paragraph(kind) or kind == .a_term or kind == .s_term;
}
pub fn localeSuppressions(locale: []const u8) ![]const []const u8 {
    if (locale.len == 0 or locale.len > 64) return error.InvalidQuery;
    var buffer: [64]u8 = undefined;
    for (locale, buffer[0..locale.len]) |c, *out| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidQuery;
        out.* = if (c == '-') '_' else c;
    }
    var name = buffer[0..locale.len];
    while (true) {
        for (data.locales) |entry| if (std.mem.eql(u8, entry.name, name)) return entry.suppressions;
        name = name[0 .. std.mem.lastIndexOfScalar(u8, name, '_') orelse return &.{}];
    }
}
fn suppressed(text: []const u8, terminal_end: usize, suppressions: []const []const u8, budget: anytype) !bool {
    for (suppressions) |word| {
        try budget.charge(1 + word.len);
        if (word.len > terminal_end) continue;
        const begin = terminal_end - word.len;
        if (!std.mem.eql(u8, text[begin..terminal_end], word)) continue;
        if (begin > 0) {
            var prior = begin - 1;
            while (text[prior] & 0xc0 == 0x80) prior -= 1;
            const kind = try classify(try std.unicode.utf8Decode(text[prior..begin]), budget);
            if (kind == .upper or kind == .lower or kind == .o_letter or kind == .numeric or ignored(kind)) continue;
        }
        return true;
    }
    return false;
}
/// Returned offsets include 0/end. Caller allocator controls all scratch/result bytes.
/// Locale suppressions tailor default boundaries; no normalization of original bytes.
pub fn boundaries(a: std.mem.Allocator, text: []const u8, suppressions: []const []const u8, budget: anytype) ![]const u32 {
    if (text.len > std.math.maxInt(u32)) return error.QueryTooComplex;
    if (suppressions.len > 1024) return error.InvalidQuery;
    for (suppressions) |word| {
        try budget.charge(1 + word.len);
        if (word.len == 0 or word.len > 256 or !std.unicode.utf8ValidateSlice(word)) return error.InvalidQuery;
    }
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(a);
    var at: usize = 0;
    while (at < text.len) {
        try budget.charge(1);
        const width = std.unicode.utf8ByteSequenceLength(text[at]) catch return error.InvalidUtf8;
        if (width > text.len - at) return error.InvalidUtf8;
        const cp = std.unicode.utf8Decode(text[at..][0..width]) catch return error.InvalidUtf8;
        try tokens.append(a, .{ .start = @intCast(at), .end = @intCast(at + width), .kind = try classify(cp, budget) });
        at += width;
    }
    const next_lower = try a.alloc(bool, tokens.items.len);
    defer a.free(next_lower);
    var next = false;
    var i = tokens.items.len;
    while (i > 0) {
        i -= 1;
        try budget.charge(1);
        const kind = tokens.items[i].kind;
        if (lookaheadStop(kind)) next = kind == .lower;
        next_lower[i] = next;
    }
    var result: std.ArrayList(u32) = .empty;
    errdefer result.deinit(a);
    try result.append(a, 0);
    var previous: Class = .other;
    var previous_two: Class = .other;
    var terminal: ?Class = null;
    var terminal_end: u32 = 0;
    var spaces = false;
    for (tokens.items, 0..) |token, index| {
        try budget.charge(1);
        const current = token.kind;
        const raw_previous = if (index == 0) Class.other else tokens.items[index - 1].kind;
        const separator_break = index > 0 and paragraph(raw_previous) and !(raw_previous == .cr and current == .lf);
        const boundary = if (index == 0) false else if (raw_previous == .cr and current == .lf) false else if (separator_break) true else if (ignored(current)) false else if (previous == .a_term and current == .numeric) false else if ((previous_two == .upper or previous_two == .lower) and previous == .a_term and current == .upper) false else if (terminal == .a_term and next_lower[index]) false else if (terminal != null and (current == .s_continue or current == .a_term or current == .s_term)) false else if (terminal != null and !spaces and (current == .close or current == .sp or paragraph(current))) false else if (terminal != null and (current == .sp or paragraph(current))) false else terminal != null;
        if (boundary and (separator_break or !try suppressed(text, terminal_end, suppressions, budget))) try result.append(a, token.start);
        if (ignored(current) and index > 0 and !paragraph(raw_previous)) continue;
        const significant = if (ignored(current)) Class.other else current;
        previous_two = previous;
        previous = significant;
        if (significant == .a_term or significant == .s_term) {
            terminal = significant;
            terminal_end = token.end;
            spaces = false;
        } else if (terminal != null and significant == .close and !spaces) {
            // Keep the terminator and closing-punctuation suffix.
        } else if (terminal != null and significant == .sp) spaces = true else {
            terminal = null;
            spaces = false;
        }
    }
    if (text.len > 0) try result.append(a, @intCast(text.len));
    return result.toOwnedSlice(a);
}

test "Unicode16 sentence break official conformance and bounded locale suppression" {
    const a = std.testing.allocator;
    const contents = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "testdata/unicode-16.0.0/auxiliary/SentenceBreakTest.txt", a, .limited(1024 * 1024));
    defer a.free(contents);
    var budget = struct {
        work: usize = 0,
        max_work: usize = 100_000_000,
        pub fn charge(self: *@This(), n: usize) !void {
            if (n > self.max_work -| self.work) return error.QueryTooComplex;
            self.work += n;
        }
    }{};
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var checked: usize = 0;
    while (lines.next()) |line| {
        const raw = std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len], " \t\r");
        if (raw.len == 0) continue;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        var expected: std.ArrayList(u32) = .empty;
        defer expected.deinit(a);
        var words = std.mem.tokenizeAny(u8, raw, " \t");
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "÷")) {
                try expected.append(a, @intCast(text.items.len));
            } else if (!std.mem.eql(u8, word, "×")) {
                var bytes: [4]u8 = undefined;
                const len = try std.unicode.utf8Encode(try std.fmt.parseInt(u21, word, 16), &bytes);
                try text.appendSlice(a, bytes[0..len]);
            }
        }
        const actual = try boundaries(a, text.items, &.{}, &budget);
        defer a.free(actual);
        if (!std.mem.eql(u32, expected.items, actual)) std.debug.print("Sentence break failed: {s}\n", .{line});
        try std.testing.expectEqualSlices(u32, expected.items, actual);
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 512), checked); // Pinned Unicode16 fixture: Lines:512.
    const english = try localeSuppressions("en-US");
    const tailored = try boundaries(a, "Mr. Smith left. Next.", english, &budget);
    defer a.free(tailored);
    try std.testing.expectEqualSlices(u32, &.{ 0, 16, 21 }, tailored);
    try std.testing.expectError(error.InvalidQuery, localeSuppressions("en:invalid"));
    budget.max_work = budget.work + 1;
    try std.testing.expectError(error.QueryTooComplex, boundaries(a, "Text.", &.{}, &budget));
}
