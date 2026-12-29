// Test-only module dependencies.
const analysis = @import("analyzer.zig");

const std = @import("std");

test "direct default stream vs chain equivalence" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inputs = [_][]const u8{
        "Zig로 한국어 검색엔진 만들기",
        "Hello, World! cafés 러시아어",
        "한국어",
        "가나다라마바사아자차",
        "alpha beta alpha beta gamma",
        "The quick brown fox is gone",
        &@as([5 * 1000:0]u8, comptime repeat: {
            @setEvalBranchQuota(5000);
            var bytes: [5 * 1000:0]u8 = undefined;
            for (0..1000) |i| @memcpy(bytes[i * 5 ..][0..5], "UPPER");
            bytes[5 * 1000] = 0;
            break :repeat bytes;
        }),
        &@as([3 * 2000:0]u8, comptime repeat: {
            @setEvalBranchQuota(9000);
            var bytes: [3 * 2000:0]u8 = undefined;
            for (0..2000) |i| @memcpy(bytes[i * 3 ..][0..3], "가");
            bytes[3 * 2000] = 0;
            break :repeat bytes;
        }),
    };
    for (inputs) |in| {
        const chain = try analysis.tokenizeAll(arena, &analysis.default_analyzer, in);
        var ds = try analysis.DirectDefaultStream.init(arena, in);
        var i: usize = 0;
        while (ds.next()) |t| {
            if (i >= chain.len) {
                std.debug.print("MISMATCH '{s}': direct에 더 많은 토큰\n", .{in});
                return error.TestUnexpectedResult;
            }
            if (!std.mem.eql(u8, t.text, chain[i].text)) {
                std.debug.print("MISMATCH '{s}'[{d}]: direct='{s}' chain='{s}'\n", .{ in, i, t.text, chain[i].text });
                return error.TestUnexpectedResult;
            }
            try std.testing.expectEqual(chain[i].start, t.start);
            try std.testing.expectEqual(chain[i].end, t.end);
            i += 1;
        }
        if (i != chain.len) {
            std.debug.print("MISMATCH '{s}': direct {d}개 vs chain {d}개\n", .{ in, i, chain.len });
            return error.TestUnexpectedResult;
        }
    }
}

test "direct whitespace stream vs chain equivalence" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inputs = [_][]const u8{
        "",
        "  Alpha\tbeta\nGAMMA  ",
        "ASCII와 UTF-8 Mixed",
        "already lowercase",
    };
    for (inputs) |input| {
        const chain = try analysis.tokenizeAll(arena, &analysis.whitespace_analyzer, input);
        var stream = try analysis.DirectWhitespaceStream.init(arena, input);
        var i: usize = 0;
        while (stream.next()) |token| : (i += 1) {
            try std.testing.expect(i < chain.len);
            try std.testing.expectEqualStrings(chain[i].text, token.text);
            try std.testing.expectEqual(chain[i].pos, i);
            try std.testing.expectEqual(chain[i].start, token.start);
            try std.testing.expectEqual(chain[i].end, token.end);
        }
        try std.testing.expectEqual(chain.len, i);
    }
}

test "direct whitespace stream carries boundaries across vectors blocks and the final byte" {
    const allocator = std.testing.allocator;
    var bytes: [257]u8 = undefined;
    for (0..65) |shift| {
        for (&bytes, 0..) |*byte, i| {
            const pos = (i + shift) % bytes.len;
            byte.* = switch (pos) {
                0...77 => 'A',
                78...150 => '\t',
                151...216 => if (pos % 2 == 0) 'Z' else ' ',
                217...222 => @intCast(9 + pos - 217),
                else => @truncate(pos),
            };
        }
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const input = bytes[0 .. bytes.len - shift];
        var actual = try analysis.DirectWhitespaceStream.init(arena.allocator(), input);
        var cursor: usize = 0;
        while (actual.next()) |token| {
            while (cursor < input.len and std.ascii.isWhitespace(input[cursor])) cursor += 1;
            const start = cursor;
            while (cursor < input.len and !std.ascii.isWhitespace(input[cursor])) cursor += 1;
            try std.testing.expectEqual(start, token.start);
            try std.testing.expectEqual(cursor, token.end);
            try std.testing.expectEqual(cursor - start, token.text.len);
            for (input[start..cursor], token.text) |source, normalized| try std.testing.expectEqual(std.ascii.toLower(source), normalized);
        }
        for (input[cursor..]) |byte| try std.testing.expect(std.ascii.isWhitespace(byte));
        try std.testing.expect(actual.next() == null);
    }
}
