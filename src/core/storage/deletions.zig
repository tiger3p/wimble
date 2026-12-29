//! Owned deletion mask and current-format integrity checks.
const io = @import("io.zig");
const presence = @import("../values/presence.zig");
const LiveImage = @import("../values/image.zig").LiveImage;

const std = @import("std");
const Allocator = std.mem.Allocator;

const Error = io.Error;
const writeHeader = io.writeHeader;
const verifyHeader = io.verifyHeader;
const putU32 = io.putU32;
const getU32 = io.getU32;
pub const magic_del: u32 = 0x5744454c;
const fixed_bytes: usize = 6 + 4 + 4;

pub fn imageBytes(num_docs: u32) usize {
    return fixed_bytes + (@as(usize, num_docs) + 7) / 8;
}

// ---------------------------------------------------------------------------
// delete bitmap (.del)
//   [header][num_docs u32][deleted_count u32][bitmap (num_docs+7)/8 바이트]
//   비트 1 = 삭제됨. 파일이 없으면 삭제 없음.
// ---------------------------------------------------------------------------

pub const DelBitmap = struct {
    num_docs: u32,
    deleted_count: u32 = 0,
    bits: []u8, // gpa 소유
    /// Read-only snapshot projection; the segment view owns its image lease.
    projection: ?struct { image: *const LiveImage, segment: u32 } = null,

    pub fn init(gpa: Allocator, num_docs: u32) Error!DelBitmap {
        const words = (@as(usize, num_docs) + 7) / 8;
        const bits = gpa.alloc(u8, words) catch return error.OutOfMemory;
        @memset(bits, 0);
        return .{ .num_docs = num_docs, .bits = bits };
    }

    pub fn deinit(self: *DelBitmap, gpa: Allocator) void {
        std.debug.assert(self.projection == null);
        gpa.free(self.bits);
    }

    pub fn isDeleted(self: *const DelBitmap, doc_id: u32) bool {
        if (doc_id >= self.num_docs) return true;
        if (self.projection) |p| return p.image.isDeleted(.{ .segment = p.segment, .doc = doc_id });
        return presence.contains(self.bits, doc_id);
    }

    /// Borrow an effective little-endian mask without a dense RAM copy.
    pub fn word(self: *const DelBitmap, comptime Word: type, first: u32) Word {
        var result = presence.word(Word, self.bits, first);
        if (self.projection) |p| {
            const offset: u6 = @truncate(first);
            var index = first / 64;
            const head = p.image.word(p.segment, index) >> offset;
            result |= if (@bitSizeOf(Word) >= 64) @as(Word, head) else @as(Word, @truncate(head));
            var produced: usize = 64 - @as(usize, offset);
            while (produced < @bitSizeOf(Word)) : (produced += 64) {
                index += 1;
                const value = p.image.word(p.segment, index);
                const part: Word = if (@bitSizeOf(Word) >= 64) @as(Word, value) else @truncate(value);
                result |= part << @intCast(produced);
            }
        }
        return result;
    }

    pub fn deleteDoc(self: *DelBitmap, doc_id: u32) void {
        std.debug.assert(self.projection == null);
        const mask = @as(u8, 1) << @intCast(doc_id % 8);
        if (self.bits[doc_id / 8] & mask == 0) {
            self.bits[doc_id / 8] |= mask;
            self.deleted_count += 1;
        }
    }

    pub fn serialize(self: *const DelBitmap, list: *std.ArrayList(u8), gpa: Allocator) Error!void {
        try writeHeader(list, gpa, magic_del);
        try putU32(list, gpa, self.num_docs);
        try putU32(list, gpa, self.deleted_count);
        if (self.projection != null) {
            for (0..(@as(usize, self.num_docs) + 7) / 8) |byte| try list.append(gpa, self.word(u8, @intCast(byte * 8)));
        } else try list.appendSlice(gpa, self.bits);
    }

    pub fn parse(gpa: Allocator, image: []const u8) Error!DelBitmap {
        var off = try verifyHeader(image, magic_del);
        if (off + 8 > image.len) return error.CorruptFile;
        const num_docs = getU32(image, off);
        const deleted = getU32(image, off + 4);
        off += 8;
        const words = (@as(usize, num_docs) + 7) / 8;
        if (off + words != image.len or deleted > num_docs) return error.CorruptFile;
        var bit_count: u64 = 0;
        for (image[off..]) |byte| bit_count += @popCount(byte);
        if (bit_count != deleted) return error.CorruptFile;
        if (num_docs % 8 != 0 and words > 0) {
            const mask = (@as(u8, 1) << @as(u3, @intCast(num_docs % 8))) - 1;
            if (image[image.len - 1] & ~mask != 0) return error.CorruptFile;
        }
        const bits = gpa.dupe(u8, image[off..]) catch return error.OutOfMemory;
        return .{ .num_docs = num_docs, .deleted_count = deleted, .bits = bits };
    }
};

test "del bitmap roundtrip" {
    const gpa = std.testing.allocator;
    var bm = try DelBitmap.init(gpa, 100);
    defer bm.deinit(gpa);
    bm.deleteDoc(0);
    bm.deleteDoc(63);
    bm.deleteDoc(64);
    bm.deleteDoc(63); // 중복 무시
    try std.testing.expectEqual(@as(u32, 3), bm.deleted_count);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try bm.serialize(&out, gpa);
    try std.testing.expectEqual(imageBytes(bm.num_docs), out.items.len);
    var bm2 = try DelBitmap.parse(gpa, out.items);
    defer bm2.deinit(gpa);
    try std.testing.expect(bm2.isDeleted(0));
    try std.testing.expect(!bm2.isDeleted(1));
    try std.testing.expect(bm2.isDeleted(63));
    try std.testing.expect(bm2.isDeleted(64));
    try std.testing.expectEqual(@as(u32, 97), bm2.num_docs - bm2.deleted_count);
}
