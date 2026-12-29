//! Handwritten Korean lexicon fixtures, independent of the original compiler.
const std = @import("std");
const binary = @import("../../vendor/mecab_ko/src/tests/candidate_test_support.zig");
const A = std.mem.Allocator;
pub const Entry = struct { text: []const u8, feature: []const u8, cost: i16 = -100 };
pub fn dictionary(a: A, kind: u32, entries: []const Entry) ![]u8 {
    const keys = try a.alloc(binary.Key, entries.len);
    defer a.free(keys);
    var feature_bytes: usize = 0;
    for (keys, entries) |*key, entry| {
        key.* = .{ .text = entry.text, .cost = entry.cost };
        feature_bytes += entry.feature.len + 1;
    }
    const original = try binary.dictionary(a, kind, keys);
    defer a.free(original);
    const token_start = 72 + std.mem.readInt(u32, original[24..28], .little);
    const pool = token_start + entries.len * 16;
    const bytes = try a.alloc(u8, pool + feature_bytes);
    @memcpy(bytes[0..pool], original[0..pool]);
    binary.put(u32, bytes, 0, @as(u32, @intCast(bytes.len)) ^ 0xef718f77);
    binary.put(u32, bytes, 32, @intCast(feature_bytes));
    var offset: usize = 0;
    for (entries, 0..) |entry, i| {
        binary.put(u32, bytes, token_start + i * 16 + 8, @intCast(offset));
        @memcpy(bytes[pool + offset ..][0..entry.feature.len], entry.feature);
        bytes[pool + offset + entry.feature.len] = 0;
        offset += entry.feature.len + 1;
    }
    return bytes;
}
pub const Fixture = struct {
    allocator: A,
    system: []u8,
    unknown: []u8,
    characters: []u8,
    matrix: [16]u8,
    pub fn init(a: A) !Fixture {
        const system = try dictionary(a, 0, &.{
            .{ .text = "사과나무", .feature = "NNP,*,F,사과나무,Compound,*,*,사과/NNG/*+나무/NNG/*", .cost = -1000 },
            .{ .text = "사과", .feature = "NNG,*,F,사과,*,*,*,*" },
            .{ .text = "나무", .feature = "NNG,*,F,나무,*,*,*,*" },
            .{ .text = "는", .feature = "JX,*,T,는,*,*,*,*" },
            .{ .text = "했", .feature = "VV+EP,*,T,했,Inflect,VV,EP,하/VV/*+았/EP/*" },
            .{ .text = "漢", .feature = "NNG,*,F,한,*,*,*,*" },
        });
        errdefer a.free(system);
        const unknown = try dictionary(a, 2, &.{
            .{ .text = "DEFAULT", .feature = "NNG,*,*,*,*,*,*,*", .cost = 10000 },
            .{ .text = "SPACE", .feature = "SP,*,*,*,*,*,*,*", .cost = 10000 },
            .{ .text = "ALPHA", .feature = "SL,*,*,*,*,*,*,*", .cost = 10000 },
            .{ .text = "BETA", .feature = "SY,*,*,*,*,*,*,*", .cost = 10000 },
        });
        errdefer a.free(unknown);
        return .{ .allocator = a, .system = system, .unknown = unknown, .characters = try binary.chars(a), .matrix = binary.matrix() };
    }
    pub fn deinit(self: *Fixture) void {
        self.allocator.free(self.characters);
        self.allocator.free(self.unknown);
        self.allocator.free(self.system);
        self.* = undefined;
    }
};
