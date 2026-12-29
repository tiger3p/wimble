//! Owned immutable TZif provider. No process-global TZ state or libc dependency.
const allocation_test_mod = @import("../testing/allocations.zig");
const civil_mod = @import("civil.zig");
// Test helpers use the public date parsing/calendar API.
const date = @import("datetime.zig");

const std = @import("std");

const Transition = struct { at: i64, offset: ?i32 };
pub const max_file_bytes = 1024 * 1024;
pub const Zone = struct {
    allocator: std.mem.Allocator,
    transitions: []Transition,
    offsets: []?i32,
    future: ?Posix,
    sha256: [32]u8,

    pub fn deinit(self: *Zone) void {
        self.allocator.free(self.transitions);
        self.allocator.free(self.offsets);
        self.* = undefined;
    }
    pub fn load(a: std.mem.Allocator, io: std.Io, directory: []const u8, name: []const u8) !Zone {
        if (name.len == 0 or name.len > 255 or name[0] == '/') return error.InvalidTimezoneName;
        var parts = std.mem.splitScalar(u8, name, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidTimezoneName;
            for (part) |b| if (!std.ascii.isAlphanumeric(b) and b != '_' and b != '-' and b != '+') return error.InvalidTimezoneName;
        }
        const path = try std.fs.path.join(a, &.{ directory, name });
        defer a.free(path);
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return if (err == error.FileNotFound) error.UnknownTimezone else err;
        defer file.close(io);
        const size = try file.length(io);
        if (size > max_file_bytes) return error.TimezoneTooLarge;
        const bytes = try a.alloc(u8, @intCast(size));
        defer a.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.InvalidTimezone;
        return parse(a, bytes);
    }
    pub fn parse(a: std.mem.Allocator, bytes: []const u8) !Zone {
        if (bytes.len > max_file_bytes) return error.TimezoneTooLarge;
        var h = try Header.read(bytes);
        var width: usize = 4;
        var start: usize = 44;
        if (h.version != 0) {
            start += try h.size(4);
            if (start > bytes.len) return error.InvalidTimezone;
            const next = try Header.read(bytes[start..]);
            if (next.version != h.version) return error.InvalidTimezone;
            h = next;
            start += 44;
            width = 8;
        }
        const length = try h.size(width);
        if (length > bytes.len - start) return error.InvalidTimezone;
        if (h.leaps != 0) return error.UnsupportedTimezoneLeaps;
        const data = bytes[start .. start + length];
        const types_start = h.times * (width + 1);
        const names = data[types_start + h.types * 6 ..][0..h.chars];
        const offsets = try a.alloc(?i32, h.types);
        errdefer a.free(offsets);
        for (offsets, 0..) |*offset, i| {
            const t = data[types_start + i * 6 ..][0..6];
            const value = std.mem.readInt(i32, t[0..4], .big);
            if (value < -89999 or value > 93599 or t[4] > 1 or t[5] >= names.len) return error.InvalidTimezone;
            const rest = names[t[5]..];
            const end = std.mem.indexOfScalar(u8, rest, 0) orelse return error.InvalidTimezone;
            offset.* = if (std.mem.eql(u8, rest[0..end], "-00")) null else value;
        }
        const indicators = data[types_start + h.types * 6 + h.chars ..];
        for (indicators) |b| if (b > 1) return error.InvalidTimezone;
        if (h.ut > 0) for (0..h.types) |i| {
            if (indicators[h.standard + i] == 1 and (h.standard == 0 or indicators[i] != 1)) return error.InvalidTimezone;
        };
        const transitions = try a.alloc(Transition, h.times);
        errdefer a.free(transitions);
        for (transitions, 0..) |*t, i| {
            const at: i64 = if (width == 8) std.mem.readInt(i64, data[i * 8 ..][0..8], .big) else std.mem.readInt(i32, data[i * 4 ..][0..4], .big);
            const index = data[h.times * width + i];
            if (index >= h.types or (i > 0 and at <= transitions[i - 1].at)) return error.InvalidTimezone;
            t.* = .{ .at = at, .offset = offsets[index] };
        }
        const footer = bytes[start + length ..];
        var future: ?Posix = null;
        if (width == 8) {
            if (footer.len < 2 or footer[0] != '\n' or footer[footer.len - 1] != '\n') return error.InvalidTimezone;
            if (footer.len > 2) future = try Posix.parse(footer[1 .. footer.len - 1], h.version);
        } else if (footer.len != 0) return error.InvalidTimezone;
        if (future) |rule| if (transitions.len > 0) {
            const last = transitions[transitions.len - 1];
            if (last.offset == null or rule.offsetAt(last.at) != last.offset.?) return error.InvalidTimezone;
        };
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
        return .{ .allocator = a, .transitions = transitions, .offsets = offsets, .future = future, .sha256 = hash };
    }
    pub fn offsetAt(self: *const Zone, seconds: i64) !i32 {
        if (self.transitions.len == 0) {
            if (self.future) |rule| return rule.offsetAt(seconds);
            return self.offsets[0] orelse error.TimezoneOutOfRange;
        }
        const end = self.upperBound(seconds);
        if (end == 0) return self.offsets[0] orelse error.TimezoneOutOfRange;
        if (end == self.transitions.len) {
            if (self.future) |rule| return rule.offsetAt(seconds);
            // An empty footer is explicitly unspecified after the last transition.
            return error.TimezoneOutOfRange;
        }
        return self.transitions[end - 1].offset orelse error.TimezoneOutOfRange;
    }
    fn upperBound(self: *const Zone, seconds: i64) usize {
        var lo: usize = 0;
        var hi = self.transitions.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.transitions[mid].at <= seconds) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
    /// Earliest UTC representation on overlap; first valid instant on a gap.
    pub fn resolveBoundary(self: *const Zone, local: i64) !i64 {
        var best: ?i64 = null;
        for (self.offsets) |offset| if (offset) |v| try self.candidate(local, v, &best);
        if (self.future) |rule| {
            try self.candidate(local, rule.standard, &best);
            if (rule.daylight) |v| try self.candidate(local, v, &best);
        }
        if (best) |v| return v;
        const low = std.math.sub(i64, local, 93599) catch return error.NumericOverflow;
        const high = std.math.add(i64, local, 89999) catch return error.NumericOverflow;
        var i = self.upperBound(low -| 1);
        while (i < self.transitions.len and self.transitions[i].at <= high) : (i += 1) {
            const t = self.transitions[i];
            const before = self.offsetAt(t.at -| 1) catch continue;
            const after = self.offsetAt(t.at) catch continue;
            if (gap(local, t.at, before, after)) return t.at;
        }
        if (self.future) |rule| if (rule.daylight != null) {
            const year = civil_mod.civil(@divFloor(local, 86400)).year;
            for (0..3) |j| {
                const y = year - 1 + @as(i64, @intCast(j));
                for (rule.events(y)) |event| {
                    if (self.transitions.len > 0 and event.at <= self.transitions[self.transitions.len - 1].at) continue;
                    const at = std.math.cast(i64, event.at) orelse continue;
                    const before = try self.offsetAt(at -| 1);
                    const after = try self.offsetAt(at);
                    if (gap(local, at, before, after)) return at;
                }
            }
        };
        return error.TimezoneOutOfRange;
    }
    fn candidate(self: *const Zone, local: i64, offset: i32, best: *?i64) !void {
        const utc = std.math.sub(i64, local, offset) catch return error.NumericOverflow;
        const actual = self.offsetAt(utc) catch return;
        if (actual == offset and (best.* == null or utc < best.*.?)) best.* = utc;
    }
};
fn gap(local: i64, at: i64, before: i32, after: i32) bool {
    return after > before and @as(i128, local) >= @as(i128, at) + before and @as(i128, local) < @as(i128, at) + after;
}
const Header = struct {
    version: u8,
    ut: usize,
    standard: usize,
    leaps: usize,
    times: usize,
    types: usize,
    chars: usize,
    fn read(b: []const u8) !Header {
        if (b.len < 44 or !std.mem.eql(u8, b[0..4], "TZif") or (b[4] != 0 and b[4] != '2' and b[4] != '3' and b[4] != '4')) return error.InvalidTimezone;
        const h: Header = .{ .version = b[4], .ut = std.mem.readInt(u32, b[20..24], .big), .standard = std.mem.readInt(u32, b[24..28], .big), .leaps = std.mem.readInt(u32, b[28..32], .big), .times = std.mem.readInt(u32, b[32..36], .big), .types = std.mem.readInt(u32, b[36..40], .big), .chars = std.mem.readInt(u32, b[40..44], .big) };
        if (h.types == 0 or h.types > 256 or h.chars == 0 or h.times > 100000 or (h.ut != 0 and h.ut != h.types) or (h.standard != 0 and h.standard != h.types)) return error.InvalidTimezone;
        return h;
    }
    fn size(h: Header, width: usize) !usize {
        const value: u64 = @as(u64, h.times) * (width + 1) + h.types * 6 + h.chars + @as(u64, h.leaps) * (width + 4) + h.ut + h.standard;
        if (value > max_file_bytes) return error.TimezoneTooLarge;
        return @intCast(value);
    }
};

const Rule = struct {
    kind: enum { julian, day, month },
    a: i64,
    b: i64 = 0,
    c: i64 = 0,
    seconds: i32 = 7200,
    fn at(self: Rule, year: i64, offset: i32) i128 {
        const jan = civil_mod.daysFromCivil(year, 1, 1);
        const days = switch (self.kind) {
            .day => jan + self.a,
            .julian => jan + self.a - 1 + @as(i64, if (self.a >= 60 and civil_mod.monthDays(year, 2) == 29) 1 else 0),
            .month => blk: {
                const first = civil_mod.daysFromCivil(year, self.a, 1);
                var day = 1 + @mod(self.c - @mod(first + 4, 7), 7) + (self.b - 1) * 7;
                if (day > civil_mod.monthDays(year, self.a)) day -= 7;
                break :blk first + day - 1;
            },
        };
        return @as(i128, days) * 86400 + self.seconds - offset;
    }
};
const Event = struct { at: i128, offset: i32 };
const Posix = struct {
    standard: i32,
    daylight: ?i32 = null,
    start: Rule = undefined,
    end: Rule = undefined,
    fn parse(text: []const u8, version: u8) !Posix {
        var p = Parser{ .text = text, .extended = version >= '3' };
        try p.name();
        var result = Posix{ .standard = -try p.time(24, true) };
        if (p.pos == text.len) return result;
        try p.name();
        result.daylight = if (p.peek() != ',') -try p.time(24, true) else result.standard + 3600;
        if (result.daylight.? < -89999 or result.daylight.? > 93599) return error.InvalidTimezone;
        try p.expect(',');
        result.start = try p.rule();
        try p.expect(',');
        result.end = try p.rule();
        if (p.pos != text.len) return error.InvalidTimezone;
        return result;
    }
    fn events(self: Posix, year: i64) [2]Event {
        return .{ .{ .at = self.start.at(year, self.standard), .offset = self.daylight.? }, .{ .at = self.end.at(year, self.daylight.?), .offset = self.standard } };
    }
    fn offsetAt(self: Posix, utc: i64) i32 {
        if (self.daylight == null) return self.standard;
        const year = civil_mod.civil(@divFloor(utc, 86400)).year;
        var latest: i128 = std.math.minInt(i128);
        var offset = self.standard;
        // Signed/extended rule times can cross the year boundary.
        for (0..3) |i| {
            const events_for_year = self.events(year - 1 + @as(i64, @intCast(i)));
            for (events_for_year, 0..) |event, kind| {
                if (event.at <= utc and (event.at > latest or (event.at == latest and kind == 0))) {
                    latest = event.at;
                    offset = event.offset;
                }
            }
        }
        return offset;
    }
};
const Parser = struct {
    text: []const u8,
    pos: usize = 0,
    extended: bool,
    fn peek(p: *Parser) u8 {
        return if (p.pos < p.text.len) p.text[p.pos] else 0;
    }
    fn expect(p: *Parser, byte: u8) !void {
        if (p.peek() != byte) return error.InvalidTimezone;
        p.pos += 1;
    }
    fn name(p: *Parser) !void {
        const quoted = p.peek() == '<';
        if (quoted) p.pos += 1;
        const start = p.pos;
        while (std.ascii.isAlphabetic(p.peek()) or (quoted and (std.ascii.isDigit(p.peek()) or p.peek() == '+' or p.peek() == '-'))) p.pos += 1;
        if (p.pos - start < 3 or std.mem.eql(u8, p.text[start..p.pos], "-00")) return error.InvalidTimezone;
        if (quoted) try p.expect('>');
    }
    fn number(p: *Parser, max: i32) !i32 {
        if (!std.ascii.isDigit(p.peek())) return error.InvalidTimezone;
        var value: i32 = 0;
        while (std.ascii.isDigit(p.peek())) : (p.pos += 1) {
            const digit: i32 = p.peek() - '0';
            if (value > @divTrunc(max - digit, 10)) return error.InvalidTimezone;
            value = value * 10 + digit;
            if (value > max) return error.InvalidTimezone;
        }
        return value;
    }
    fn time(p: *Parser, max_hour: i32, signed: bool) !i32 {
        var sign: i32 = 1;
        if (p.peek() == '-' or p.peek() == '+') {
            if (!signed) return error.InvalidTimezone;
            if (p.peek() == '-') sign = -1;
            p.pos += 1;
        }
        var seconds = (try p.number(max_hour)) * 3600;
        if (p.peek() == ':') {
            p.pos += 1;
            seconds += (try p.number(59)) * 60;
            if (p.peek() == ':') {
                p.pos += 1;
                seconds += try p.number(59);
            }
        }
        return sign * seconds;
    }
    fn rule(p: *Parser) !Rule {
        var r: Rule = undefined;
        if (p.peek() == 'M') {
            p.pos += 1;
            r = .{ .kind = .month, .a = try p.number(12) };
            try p.expect('.');
            r.b = try p.number(5);
            try p.expect('.');
            r.c = try p.number(6);
            if (r.a == 0 or r.b == 0) return error.InvalidTimezone;
        } else if (p.peek() == 'J') {
            p.pos += 1;
            r = .{ .kind = .julian, .a = try p.number(365) };
            if (r.a == 0) return error.InvalidTimezone;
        } else r = .{ .kind = .day, .a = try p.number(365) };
        if (p.peek() == '/') {
            p.pos += 1;
            r.seconds = try p.time(if (p.extended) 167 else 24, p.extended);
        }
        return r;
    }
};

fn instant(text: []const u8) !i64 {
    return @divFloor(try date.parse(text), 1000000);
}

test "timezone IANA transitions future rules gaps overlaps and calendar boundaries" {
    const a = std.testing.allocator;
    var ny = try Zone.load(a, std.testing.io, "testdata/fixtures/timezone", "America/New_York");
    defer ny.deinit();
    try std.testing.expectEqual(@as(i32, -18000), try ny.offsetAt(try instant("2024-03-10T06:59:59Z")));
    try std.testing.expectEqual(@as(i32, -14400), try ny.offsetAt(try instant("2024-03-10T07:00:00Z")));
    try std.testing.expectEqual(@as(i32, -14400), try ny.offsetAt(try instant("2050-07-01T00:00:00Z")));
    try std.testing.expectEqual(@as(i32, -18000), try ny.offsetAt(try instant("2050-01-01T00:00:00Z")));
    try std.testing.expectEqual(try instant("2024-11-03T05:30:00Z"), try ny.resolveBoundary(try instant("2024-11-03T01:30:00Z")));
    try std.testing.expectEqual(try instant("2024-03-10T07:00:00Z"), try ny.resolveBoundary(try instant("2024-03-10T02:30:00Z")));
    const daily = date.Calendar{ .unit = .day, .zone = &ny };
    const spring = try daily.index(try date.parse("2024-03-10T12:00:00Z"));
    const fall = try daily.index(try date.parse("2024-11-03T12:00:00Z"));
    try std.testing.expectEqual(@as(i128, 23 * 3600 * 1000000), try daily.key(spring + 1) - try daily.key(spring));
    try std.testing.expectEqual(@as(i128, 25 * 3600 * 1000000), try daily.key(fall + 1) - try daily.key(fall));
    for ([_]i64{ std.math.minInt(i64), -1, 0, std.math.maxInt(i64) }) |value| {
        for (std.enums.values(date.Unit)) |unit| {
            const cal = date.Calendar{ .unit = unit, .zone = &ny };
            const index = try cal.index(value);
            try std.testing.expect(try cal.key(index) <= value);
            try std.testing.expect(try cal.key(index + 1) > value);
        }
    }
    const cases = [_]struct { name: []const u8, wall: []const u8, utc: []const u8 }{
        .{ .name = "America/Havana", .wall = "2024-11-03T00:00:00Z", .utc = "2024-11-03T04:00:00Z" },
        .{ .name = "America/Sao_Paulo", .wall = "2018-11-04T00:00:00Z", .utc = "2018-11-04T03:00:00Z" },
        .{ .name = "Australia/Lord_Howe", .wall = "2024-10-06T02:15:00Z", .utc = "2024-10-05T15:30:00Z" },
        .{ .name = "Pacific/Apia", .wall = "2011-12-30T00:00:00Z", .utc = "2011-12-30T10:00:00Z" },
        .{ .name = "Asia/Kathmandu", .wall = "2024-01-01T00:00:00Z", .utc = "2023-12-31T18:15:00Z" },
    };
    for (cases) |case| {
        var zone = try Zone.load(a, std.testing.io, "testdata/fixtures/timezone", case.name);
        defer zone.deinit();
        try std.testing.expectEqual(try instant(case.utc), try zone.resolveBoundary(try instant(case.wall)));
    }
    var dublin = try Zone.load(a, std.testing.io, "testdata/fixtures/timezone", "Europe/Dublin");
    defer dublin.deinit();
    try std.testing.expectEqual(@as(i32, 0), try dublin.offsetAt(try instant("2050-01-01T00:00:00Z")));
    try std.testing.expectEqual(@as(i32, 3600), try dublin.offsetAt(try instant("2050-07-01T00:00:00Z")));
}

fn allocationLoad(a: std.mem.Allocator) !void {
    var zone = try Zone.load(a, std.testing.io, "testdata/fixtures/timezone", "America/New_York");
    defer zone.deinit();
    _ = try zone.offsetAt(0);
}
test "timezone parser corruption bounds allocation and POSIX variants" {
    const a = std.testing.allocator;
    try allocation_test_mod.checkAllFailures(a, allocationLoad, .{});
    for ([_][]const u8{ "", "../UTC", "/UTC", "Etc//UTC", "Etc/../UTC" }) |name|
        try std.testing.expectError(error.InvalidTimezoneName, Zone.load(a, std.testing.io, "testdata/fixtures/timezone", name));
    try std.testing.expectError(error.UnknownTimezone, Zone.load(a, std.testing.io, "testdata/fixtures/timezone", "Missing"));
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "testdata/fixtures/timezone/America/New_York", a, .limited(max_file_bytes));
    defer a.free(bytes);
    for ([_]usize{ 0, 4, 43, 44, 100, bytes.len - 1 }) |length|
        try std.testing.expectError(error.InvalidTimezone, Zone.parse(a, bytes[0..length]));
    const first = try Header.read(bytes);
    const second = 44 + try first.size(4);
    const original = bytes[second + 39];
    bytes[second + 39] = 0;
    try std.testing.expectError(error.InvalidTimezone, Zone.parse(a, bytes));
    bytes[second + 39] = original;
    bytes[second + 31] = 1;
    try std.testing.expectError(error.UnsupportedTimezoneLeaps, Zone.parse(a, bytes));
    bytes[second + 31] = 0;
    const block = try Header.read(bytes[second..]);
    const end = second + 44 + try block.size(8);
    const no_footer = try a.alloc(u8, end + 2);
    defer a.free(no_footer);
    @memcpy(no_footer[0..end], bytes[0..end]);
    @memcpy(no_footer[end..], "\n\n");
    var truncated = try Zone.parse(a, no_footer);
    defer truncated.deinit();
    const last = truncated.transitions[truncated.transitions.len - 1].at;
    _ = try truncated.offsetAt(last - 1);
    try std.testing.expectError(error.TimezoneOutOfRange, truncated.offsetAt(last));
    // TZDIST's -00 placeholder must not silently become UTC before coverage begins.
    const names_start = second + 44 + block.times * 9 + block.types * 6;
    @memcpy(no_footer[names_start..][0..3], "-00");
    var unknown = try Zone.parse(a, no_footer);
    defer unknown.deinit();
    try std.testing.expectError(error.TimezoneOutOfRange, unknown.offsetAt(unknown.transitions[0].at - 1));
    const all_year = try Posix.parse("XXX3EDT4,0/0,J365/23", '3');
    for ([_][]const u8{ "2024-01-01T04:00:00Z", "2024-06-01T00:00:00Z", "2025-01-01T03:59:59Z" }) |text|
        try std.testing.expectEqual(@as(i32, -14400), all_year.offsetAt(try instant(text)));
    const julian = try Posix.parse("STD0DST,J60/0,J300/0", '3');
    try std.testing.expectEqual(@as(i32, 0), julian.offsetAt(try instant("2024-02-29T12:00:00Z")));
    try std.testing.expectEqual(@as(i32, 3600), julian.offsetAt(try instant("2024-03-01T00:00:00Z")));
    _ = try Posix.parse("<-03>3<-02>,M3.5.0/-2,M10.5.0/26", '3');
    try std.testing.expectError(error.InvalidTimezone, Posix.parse("STD0DST,M3.5.0/-2,M10.5.0/2", '2'));
    for ([_][]const u8{ "UTC", "STD0DST", "STD0DST,M0.1.0,M10.1.0", "STD0DST,M3.1.7,M10.1.0", "STD0DST,J0,J365", "STD0DST,0/168,365", "UTC0\n" }) |text|
        try std.testing.expectError(error.InvalidTimezone, Posix.parse(text, '3'));
}
