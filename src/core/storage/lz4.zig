//! Pure-Zig LZ4 raw block codec (no frame header).
//! Format: repeated sequences of [token][ext_lit_len][literals][offset u16][ext_match_len].
const std = @import("std");
const io = @import("io.zig");

pub const Error = io.Error;
pub const lz4_min_match: usize = 4;
const lz4_table_bytes = 16 * 1024;

pub fn compressionBound(length: usize) Error!usize {
    return std.math.add(usize, length, length / 255 + 64) catch return error.CorruptFile;
}

/// Raw LZ4 block. The caller provides `compressionBound(input.len)` bytes.
pub fn lz4Compress(input: []const u8, output: []u8) struct { written: usize } {
    if (input.len <= 12) return .{ .written = finishLiterals(input, output) };
    return .{ .written = if (input.len <= std.math.maxInt(u16))
        encodeBlock(u16, input, output)
    else
        encodeBlock(u32, input, output) };
}

fn hashSlot(comptime Offset: type, bytes: []const u8) usize {
    const slots = lz4_table_bytes / @sizeOf(Offset);
    const value = std.mem.readInt(u32, bytes[0..4], .little);
    return (value *% 2654435761) >> (32 - comptime std.math.log2_int(usize, slots));
}

fn extendedLength(output: []u8, length: usize) usize {
    if (length < 255) {
        output[0] = @intCast(length);
        return 1;
    }
    const full = length / 255;
    @memset(output[0..full], 255);
    output[full] = @intCast(length % 255);
    return full + 1;
}

fn finishLiterals(literals: []const u8, output: []u8) usize {
    output[0] = @intCast(@as(u8, @min(literals.len, 15)) << 4);
    const start = 1 + if (literals.len >= 15) extendedLength(output[1..], literals.len - 15) else @as(usize, 0);
    @memcpy(output[start..][0..literals.len], literals);
    return start + literals.len;
}

fn matchEnd(input: []const u8, start: usize, distance: usize, limit: usize) usize {
    var end = start + lz4_min_match;
    while (limit - end >= 8) : (end += 8) {
        const a = std.mem.readInt(u64, input[end..][0..8], .little);
        const b = std.mem.readInt(u64, input[end - distance ..][0..8], .little);
        if (a != b) return end + @ctz(a ^ b) / 8;
    }
    while (end < limit and input[end] == input[end - distance]) end += 1;
    return end;
}

fn encodeBlock(comptime Offset: type, input: []const u8, output: []u8) usize {
    var candidates: [lz4_table_bytes / @sizeOf(Offset)]Offset = @splat(0);
    const last_start = input.len - 12;
    const limit = input.len - 5;
    var anchor: usize = 0;
    var op: usize = 0;
    var ip: usize = 1;
    var slot = hashSlot(Offset, input[ip..]);
    while (ip <= last_start) {
        var misses: usize = 0;
        const distance: usize = while (true) {
            const previous = candidates[slot];
            candidates[slot] = @truncate(ip);
            const delta = @as(Offset, @truncate(ip)) -% previous;
            const next = ip + 1 + misses / 64;
            const next_slot = if (next <= last_start) hashSlot(Offset, input[next..]) else 0;
            if (delta != 0 and delta <= std.math.maxInt(u16) and delta <= ip and
                std.mem.readInt(u32, input[ip - delta ..][0..4], .little) == std.mem.readInt(u32, input[ip..][0..4], .little))
                break delta;
            if (next > last_start) return op + finishLiterals(input[anchor..], output[op..]);
            ip = next;
            slot = next_slot;
            misses += 1;
        };
        const end = matchEnd(input, ip, distance, limit);
        while (ip > anchor and ip > distance and input[ip - 1] == input[ip - distance - 1]) ip -= 1;
        const literals = ip - anchor;
        const code = end - ip - lz4_min_match;
        output[op] = @intCast((@as(u8, @min(literals, 15)) << 4) | @min(code, 15));
        op += 1;
        if (literals >= 15) op += extendedLength(output[op..], literals - 15);
        if (literals <= 8 and output.len - op >= 8) {
            output[op..][0..8].* = input[anchor..][0..8].*;
        } else if (literals <= 16 and output.len - op >= 16 and input.len - anchor >= 16) {
            output[op..][0..16].* = input[anchor..][0..16].*;
        } else {
            @memcpy(output[op..][0..literals], input[anchor..ip]);
        }
        op += literals;
        std.mem.writeInt(u16, output[op..][0..2], @intCast(distance), .little);
        op += 2;
        if (code >= 15) op += extendedLength(output[op..], code - 15);
        ip = end;
        anchor = end;
        if (ip > last_start) break;
        candidates[hashSlot(Offset, input[ip - 2 ..])] = @truncate(ip - 2);
        slot = hashSlot(Offset, input[ip..]);
    }
    return op + finishLiterals(input[anchor..], output[op..]);
}

/// Decompress a raw LZ4 block. `output.len` must be the exact uncompressed size.
pub fn lz4Decompress(input: []const u8, output: []u8) Error!void {
    var ip: usize = 0;
    var op: usize = 0;
    const n = input.len;
    const input_address = @intFromPtr(input.ptr);
    const output_address = @intFromPtr(output.ptr);
    const disjoint = if (input_address < output_address)
        input.len <= output_address - input_address
    else
        output.len <= input_address - output_address;
    const short_sequences = disjoint and n >= 16 and output.len >= 32;
    const short_input_end = n -| 16;
    const short_output_end = output.len -| 32;
    while (ip < n) {
        const token = input[ip];
        ip += 1;
        if (short_sequences and token & 0xf0 != 0xf0 and token & 0x0f != 0x0f and
            ip <= short_input_end and op <= short_output_end)
        {
            const literals: usize = token >> 4;
            const match_at = op + literals;
            const literal_source: *const [16]u8 = @ptrCast(input.ptr + ip);
            const offset_source: *const [2]u8 = @ptrCast(input.ptr + ip + literals);
            const offset = std.mem.readInt(u16, offset_source, .little);
            if (offset >= 18 and offset <= match_at) {
                const literal_target: *[16]u8 = @ptrCast(output.ptr + op);
                literal_target.* = literal_source.*;
                const match_source: *const [18]u8 = @ptrCast(output.ptr + (match_at - offset));
                const match_target: *[18]u8 = @ptrCast(output.ptr + match_at);
                match_target.* = match_source.*;
                ip += literals + 2;
                op += literals + @as(usize, token & 0x0f) + lz4_min_match;
                continue;
            }
        }
        var lit_len: usize = token >> 4;
        if (lit_len == 15) {
            while (true) {
                if (ip >= n) return error.CorruptFile;
                const b = input[ip];
                ip += 1;
                lit_len += b;
                if (b != 255) break;
            }
        }
        if (lit_len > n - ip or lit_len > output.len - op) return error.CorruptFile;
        @memcpy(output[op .. op + lit_len], input[ip .. ip + lit_len]);
        ip += lit_len;
        op += lit_len;
        if (ip >= n) break;
        if (ip + 2 > n) return error.CorruptFile;
        const offset = std.mem.readInt(u16, input[ip..][0..2], .little);
        ip += 2;
        if (offset == 0 or offset > op) return error.CorruptFile;
        var m_len: usize = (token & 0xf) + lz4_min_match;
        if ((token & 0xf) == 15) {
            while (true) {
                if (ip >= n) return error.CorruptFile;
                const b = input[ip];
                ip += 1;
                m_len += b;
                if (b != 255) break;
            }
        }
        if (m_len > output.len - op) return error.CorruptFile;
        if (disjoint and offset >= 8 and m_len <= 16 and output.len - op >= 16) {
            output[op..][0..8].* = output[op - offset ..][0..8].*;
            if (m_len > 8) output[op + 8 ..][0..8].* = output[op + 8 - offset ..][0..8].*;
            op += m_len;
            continue;
        }
        if (offset == 1) {
            @memset(output[op .. op + m_len], output[op - 1]);
        } else {
            var copied: usize = @min(@as(usize, offset), m_len);
            @memcpy(output[op .. op + copied], output[op - offset .. op - offset + copied]);
            while (copied < m_len) {
                const chunk = @min(copied, m_len - copied);
                @memcpy(output[op + copied .. op + copied + chunk], output[op .. op + chunk]);
                copied += chunk;
            }
        }
        op += m_len;
    }
    if (op != output.len) return error.CorruptFile;
}
