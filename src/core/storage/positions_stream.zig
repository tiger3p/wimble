//! Current position values: full 128-value packed blocks and a varint tail.
const varint = @import("varint.zig");
const bitpack = @import("packed_u32.zig");
const gap_decode_mod = @import("gap_decode.zig");

const std = @import("std");

pub const block_len: usize = 128;
pub const BudgetError = error{ SearchCancelled, QueryTooComplex };
pub const Error = error{CorruptFile} || BudgetError;
pub const Reader = struct {
    bytes: []const u8,
    total: usize,
    full_blocks: usize,
    payload: usize,
    tail_at: usize,
    encoded_len: usize,
    anchor_block: usize = 0,
    anchor_byte: usize,
    loaded: ?usize = null,
    cache: [block_len]u32 = undefined,
    /// Reuse the decoded cache allocation between posting blocks. Unloaded
    /// cache bytes are never observed, so do not clear/copy 512 bytes merely
    /// to reset the small navigation descriptor.
    pub fn reset(self: *Reader, bytes: []const u8, total: usize) error{CorruptFile}!void {
        if (total == 0) return error.CorruptFile;
        const full = total / block_len;
        const tail = total % block_len;
        self.total = total;
        self.full_blocks = full;
        self.anchor_block = 0;
        self.loaded = null;
        if (full == 0) {
            const consumed = varint.decodeU32Many(bytes, self.cache[0..tail]) catch return error.CorruptFile;
            self.encoded_len = consumed;
            self.bytes = bytes[0..consumed];
            self.payload = 0;
            self.tail_at = 0;
            self.anchor_byte = 0;
            self.loaded = 0;
            return;
        }
        if (bytes.len < 2 or full > bytes.len - 2) return error.CorruptFile;
        const tail_bytes = std.mem.readInt(u16, bytes[0..2], .little);
        if (tail_bytes < tail or tail_bytes > tail * 5) return error.CorruptFile;
        const payload = 2 + full;
        var end = payload;
        for (bytes[2..payload]) |bits| {
            if (bits > 32) return error.CorruptFile;
            const count = @as(usize, bits) * (block_len / 8);
            if (count > bytes.len - end) return error.CorruptFile;
            end += count;
        }
        if (tail_bytes > bytes.len - end) return error.CorruptFile;
        self.bytes = bytes[0 .. end + tail_bytes];
        self.payload = payload;
        self.tail_at = end;
        self.encoded_len = end + tail_bytes;
        self.anchor_byte = payload;
    }
    inline fn account(charge: anytype, amount: usize) BudgetError!void {
        if (comptime @typeInfo(@TypeOf(charge)) == .@"fn") return charge(amount);
        return charge.charge(amount);
    }
    fn load(self: *Reader, index: usize, charge: anytype) Error!void {
        if (self.loaded == index) return;
        if (index > self.full_blocks) return error.CorruptFile;
        if (index == self.full_blocks) {
            const count = self.total % block_len;
            if (count == 0) return error.CorruptFile;
            try account(charge, count);
            self.loaded = null;
            const consumed = varint.decodeU32Many(self.bytes[self.tail_at..], self.cache[0..count]) catch return error.CorruptFile;
            if (consumed != self.bytes.len - self.tail_at) return error.CorruptFile;
        } else {
            if (index < self.anchor_block) {
                self.anchor_block = 0;
                self.anchor_byte = self.payload;
            }
            try account(charge, index - self.anchor_block + block_len);
            while (self.anchor_block < index) : (self.anchor_block += 1) {
                const count = @as(usize, self.bytes[2 + self.anchor_block]) * (block_len / 8);
                self.anchor_byte += count;
            }
            const bits = self.bytes[2 + index];
            // This public Reader retains checked raw framing. Only an exact
            // slice becomes a typed frame for the common values kernel.
            switch (bits) {
                inline 0...32 => |width_bits| bitpack.decodeValues(width_bits, self.bytes[self.anchor_byte..][0 .. @as(usize, width_bits) * 16], &self.cache),
                else => return error.CorruptFile,
            }
        }
        self.loaded = index;
    }
    const ValueInterpretation = enum { stored_values, document_positions };

    pub fn read(self: *Reader, start: usize, out: []u32, charge: anytype) Error!void {
        return self.readValues(start, out, charge, .stored_values);
    }
    pub fn readPositions(self: *Reader, start: usize, out: []u32, charge: anytype) Error!void {
        return self.readValues(start, out, charge, .document_positions);
    }
    /// document_positions starts a document on each call; only a physical block
    /// boundary carries its preceding position forward. load() may replace the
    /// borrowed gap cache, so restore each chunk before loading the next block.
    /// Keep logical document consumption in its caller's frame; physical block
    /// decoding remains shared. This boundary avoids a call per position read.
    inline fn readValues(self: *Reader, start: usize, out: []u32, charge: anytype, comptime interpretation: ValueInterpretation) Error!void {
        if (start > self.total or out.len > self.total - start) return error.CorruptFile;
        if (out.len == 0) return;
        const first_blk = start / block_len;
        const last_blk = (start + out.len - 1) / block_len;
        if (first_blk == last_blk) {
            try self.load(first_blk, charge);
            const offset = start % block_len;
            if (interpretation == .document_positions) {
                try account(charge, out.len);
                _ = try gap_decode_mod.restoreFrom(out, self.cache[offset..][0..out.len], null);
            } else {
                @memcpy(out, self.cache[offset..][0..out.len]);
            }
            return;
        }
        var at = start;
        var written: usize = 0;
        var carry: ?u32 = null;
        while (written < out.len) {
            try self.load(at / block_len, charge);
            const offset = at % block_len;
            const count = @min(block_len - offset, out.len - written);
            if (interpretation == .document_positions) {
                try account(charge, count);
                const values = out[written..][0..count];
                const gaps = self.cache[offset..][0..count];
                carry = try gap_decode_mod.restoreFrom(values, gaps, carry);
            } else @memcpy(out[written..][0..count], self.cache[offset..][0..count]);
            at += count;
            written += count;
        }
    }
};

fn width(values: []const u32) u6 {
    var maximum: u32 = 0;
    for (values) |value| maximum |= value;
    return @intCast(32 - @clz(maximum));
}
pub fn write(sink: anytype, values: []const u32) !void {
    const full = values.len / block_len;
    const tail = values[full * block_len ..];
    // The tail length belongs in the packed header. Encode it once and submit
    // its contiguous bytes after the full blocks.
    var tail_bytes: [(block_len - 1) * varint.max_len_u32]u8 = undefined;
    var used: usize = 0;
    for (tail) |value| used += varint.writeU32(tail_bytes[used..], value);
    if (full != 0) {
        try sink.u16v(@intCast(used));
        for (0..full) |i| try sink.bytes(&.{@as(u8, width(values[i * block_len ..][0..block_len]))});
        var payload_bytes: [512]u8 = undefined;
        for (0..full) |i| {
            const block = values[i * block_len ..][0..block_len];
            const bits = width(block);
            const bytes = payload_bytes[0 .. @as(usize, bits) * 16];
            bitpack.encode(bits, block, bytes);
            try sink.bytes(bytes);
        }
    }
    if (used != 0) try sink.bytes(tail_bytes[0..used]);
}

fn noCharge(_: usize) BudgetError!void {}
test "position stream reconstructs all widths tails boundaries and sparse reads" {
    const a = std.testing.allocator;
    for (0..33) |bits| for ([_]usize{ 1, 127, 128, 129, 255, 256, 257 }) |total| {
        var expected: [257]u32 = undefined;
        const mask = (@as(u64, 1) << @intCast(bits)) - 1;
        for (expected[0..total], 0..) |*value, i| value.* = @intCast((@as(u64, i) * 2654435761 ^ 0xa53c19e7) & mask);
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        const full = total / block_len;
        var tail: std.ArrayList(u8) = .empty;
        defer tail.deinit(a);
        for (expected[full * block_len .. total]) |value| {
            var buf: [5]u8 = undefined;
            try tail.appendSlice(a, buf[0..varint.writeU32(&buf, value)]);
        }
        if (full != 0) {
            var header: [2]u8 = undefined;
            std.mem.writeInt(u16, &header, @intCast(tail.items.len), .little);
            try bytes.appendSlice(a, &header);
            try bytes.appendNTimes(a, @intCast(bits), full);
            for (0..full) |block| {
                const begin = bytes.items.len;
                const size = bits * 16;
                try bytes.appendNTimes(a, 0, size);
                for (expected[block * block_len ..][0..block_len], 0..) |value, i| {
                    for (0..bits) |bit| if ((@as(u64, value) >> @intCast(bit)) & 1 != 0) {
                        const at = (i / 4) * bits + bit;
                        const byte = ((at / 32) * 4 + i % 4) * 4 + (at % 32) / 8;
                        bytes.items[begin + byte] |= @as(u8, 1) << @intCast(at % 8);
                    };
                }
            }
        }
        try bytes.appendSlice(a, tail.items);
        var reader: Reader = undefined;
        try reader.reset(bytes.items, total);
        try std.testing.expectEqual(bytes.items.len, reader.encoded_len);
        var actual: [257]u32 = undefined;
        try reader.read(0, actual[0..total], noCharge);
        try std.testing.expectEqualSlices(u32, expected[0..total], actual[0..total]);
        for ([_]usize{ total - 1, 0, total / 2 }) |at| {
            try reader.read(at, actual[0..1], noCharge);
            try std.testing.expectEqual(expected[at], actual[0]);
        }
        // Reconstruct several independently selected document slices directly
        // from immutable cache blocks, including cross-block carry and tails.
        for ([_]usize{ 0, total / 2, total - 1 }) |start| {
            var wanted: [257]u32 = undefined;
            var sum: u64 = 0;
            var overflow = false;
            for (expected[start..total], 0..) |gap, index| {
                sum += gap;
                if (index != 0) sum += 1;
                if (sum > std.math.maxInt(u32)) {
                    overflow = true;
                    break;
                }
                wanted[index] = @intCast(sum);
            }
            if (overflow) {
                try std.testing.expectError(error.CorruptFile, reader.readPositions(start, actual[0 .. total - start], noCharge));
            } else {
                try reader.readPositions(start, actual[0 .. total - start], noCharge);
                try std.testing.expectEqualSlices(u32, wanted[0 .. total - start], actual[0 .. total - start]);
            }
            // Position reconstruction must not mutate cached encoded gaps.
            try reader.read(start, actual[0 .. total - start], noCharge);
            try std.testing.expectEqualSlices(u32, expected[start..total], actual[0 .. total - start]);
        }
        try std.testing.expectError(error.CorruptFile, reader.read(total, actual[0..1], noCharge));
        if (bits != 0 and bytes.items.len > 1) try std.testing.expectError(error.CorruptFile, reader.reset(bytes.items[0 .. bytes.items.len - 1], total));
    };
    var bad: Reader = undefined;
    try std.testing.expectError(error.CorruptFile, bad.reset(&.{ 0, 0, 33 }, 128));
    try std.testing.expectError(error.CorruptFile, bad.reset(&.{}, 0));
}

test "ZS-364 corrupt tail load invalidates cached block instead of serving overwritten cache" {
    const a = std.testing.allocator;
    var values: [block_len + 2]u32 = undefined;
    for (&values, 0..) |*v, i| v.* = @intCast(i + 1);
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(a);
    var ls = @import("formats.zig").ListSink{ .list = &encoded, .gpa = a };
    var sink = ls.sink();
    try write(&sink, &values);
    // Corrupt the second tail varint with an unterminated continuation byte while keeping valid header/tail length.
    encoded.items[encoded.items.len - 1] = 0x80;
    var reader: Reader = undefined;
    try reader.reset(encoded.items, values.len);
    var out: [block_len]u32 = undefined;
    try reader.read(0, &out, noCharge);
    try std.testing.expectEqualSlices(u32, values[0..block_len], &out);
    try std.testing.expectError(error.CorruptFile, reader.read(block_len, out[0..2], noCharge));
    try std.testing.expectEqual(@as(?usize, null), reader.loaded);
    // Re-reading block 0 must reload cleanly instead of returning partially overwritten tail data.
    try reader.read(0, &out, noCharge);
    try std.testing.expectEqualSlices(u32, values[0..block_len], &out);
}

test "position stream reuses descriptor across packed and tail blocks without stale cache" {
    const a = std.testing.allocator;
    var reader: Reader = undefined;
    for ([_]usize{ 256, 3, 129, 128, 1 }) |n| {
        var gaps: [256]u32 = undefined;
        var wanted: [256]u32 = undefined;
        var actual: [256]u32 = undefined;
        var total: u32 = 0;
        for (gaps[0..n], 0..) |*gap, i| {
            gap.* = @intCast(i % 7);
            total += gap.* + @as(u32, @intFromBool(i != 0));
            wanted[i] = total;
        }
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(a);
        const Memory = struct {
            buffer: *std.ArrayList(u8),
            pub fn bytes(self: *@This(), data: []const u8) !void {
                try self.buffer.appendSlice(std.testing.allocator, data);
            }
            pub fn u16v(self: *@This(), value: u16) !void {
                var data: [2]u8 = undefined;
                std.mem.writeInt(u16, &data, value, .little);
                try self.bytes(&data);
            }
            pub fn var32(self: *@This(), value: u32) !void {
                var data: [5]u8 = undefined;
                try self.bytes(data[0..varint.writeU32(&data, value)]);
            }
        };
        var sink = Memory{ .buffer = &encoded };
        try write(&sink, gaps[0..n]);
        try reader.reset(encoded.items, n);
        try reader.read(n - 1, actual[0..1], noCharge);
        try reader.readPositions(0, actual[0..n], noCharge);
        try std.testing.expectEqualSlices(u32, wanted[0..n], actual[0..n]);
    }
}
