//! Shared HTML data-state entity decoding with the existing work budget.
const cf = @import("char_contract.zig");
const html_entities_mod = @import("../text/data/html_entities.zig");
const std = @import("std");

// HTML data-state rules: longest named prefix, optional legacy semicolon,
// numeric invalid scalar replacement and the historical Windows-1252 mapping.
// This is text extraction, so the attribute-state exception does not apply.
pub fn entity(input: []const u8, buffer: *[4]u8, work: *usize, limit: usize) cf.Error!?struct { consumed: usize, text: []const u8 } {
    if (input.len == 0) return null;
    if (input[0] == '#') {
        var i: usize = 1;
        const hex = i < input.len and (input[i] == 'x' or input[i] == 'X');
        if (hex) i += 1;
        const first = i;
        var value: u32 = 0;
        while (i < input.len) : (i += 1) {
            const digit = std.fmt.charToDigit(input[i], if (hex) 16 else 10) catch break;
            if (work.* >= limit) return error.NormalizationTooLarge;
            work.* += 1;
            value = @min(0x110000, value * (if (hex) @as(u32, 16) else 10) + digit);
        }
        if (i == first) return null;
        if (i < input.len and input[i] == ';') i += 1;
        const c1 = [_]u21{ 0x20ac, 0x81, 0x201a, 0x192, 0x201e, 0x2026, 0x2020, 0x2021, 0x2c6, 0x2030, 0x160, 0x2039, 0x152, 0x8d, 0x17d, 0x8f, 0x90, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x2dc, 0x2122, 0x161, 0x203a, 0x153, 0x9d, 0x17e, 0x178 };
        const cp: u21 = if (value == 0 or value > 0x10ffff or (value >= 0xd800 and value <= 0xdfff)) 0xfffd else if (value >= 0x80 and value <= 0x9f) c1[value - 0x80] else @intCast(value);
        const width = std.unicode.utf8Encode(cp, buffer) catch unreachable;
        return .{ .consumed = i, .text = buffer[0..width] };
    }
    const table = html_entities_mod;
    var size = @min(input.len, table.max_name_bytes);
    while (size > 0) : (size -= 1) {
        var low: usize = 0;
        var high: usize = table.entries.len;
        while (low < high) {
            if (size > limit -| work.*) return error.NormalizationTooLarge;
            work.* += size;
            const middle = low + (high - low) / 2;
            switch (std.mem.order(u8, input[0..size], table.entries[middle].name)) {
                .lt => high = middle,
                .gt => low = middle + 1,
                .eq => return .{ .consumed = size, .text = table.entries[middle].value },
            }
        }
    }
    return null;
}
