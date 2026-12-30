//! Scalar column framing, block index and request-local cursors.
const allocation_test_mod = @import("../testing/allocations.zig");
const io = @import("io.zig");
const posting_codec = @import("postings.zig");
const execution_mod = @import("../runtime/execution.zig");
const directory = @import("../index/catalog/directory.zig");
const presence_mod = @import("../values/presence.zig");

// Test-only module dependencies.
const test_index = @import("../testing/index.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

const Error = io.Error;
const Sink = io.Sink;
const ListSink = io.ListSink;
const writeHeader = io.writeHeader;
const verifyHeader = io.verifyHeader;
const putU16 = io.putU16;
const putU32 = io.putU32;
const putU64 = io.putU64;
const getU16 = io.getU16;
const getU32 = io.getU32;
const getU64 = io.getU64;
const format_version = io.format_version;

const test_postings = @import("../testing/postings.zig");
const appendPostings = test_postings.appendPostings;
const writePostings = test_postings.writePostings;
const PostingsIterator = posting_codec.PostingsIterator;
pub const magic_column: u32 = 0x57434f4c;

// ---------------------------------------------------------------------------
// fast field 컬럼 (.column)
//   [header][num_cols u16]
//   컬럼: [field_id u16][num_values u32][num_blocks u32][블록...]
//   블록(128값): [min u64][bitwidth u8][패킹된 비트 ceil(n*w/8)바이트] — 값-min을 LE로 비트패킹
//   푸터: [col_offset u64 × num_cols][footer_offset u64(마지막 8바이트)]
//
//   i64는 부호 비트 반전으로 순서를 보존하는 u64에 사상한다.
// ---------------------------------------------------------------------------

pub const column_block_len: usize = 128;
pub const max_encoded_block_bytes: usize = 9 + column_block_len * 8;

/// 한 블록 패킹. LSB 우선 비트 스트림으로 값-min을 인코딩 (8개 단위 워드 패킹).
fn packColumnBlock(list: *std.ArrayList(u8), gpa: Allocator, vals: []const u64) Error!void {
    var mn: u64 = std.math.maxInt(u64);
    var mx: u64 = 0;
    for (vals) |v| {
        mn = @min(mn, v);
        mx = @max(mx, v);
    }
    const range = mx -% mn;
    const bitwidth: u16 = if (range == 0) 0 else @intCast(64 - @clz(range));
    try putU64(list, gpa, mn);
    try list.append(gpa, @intCast(bitwidth));
    if (bitwidth == 0) return;
    const bytes_needed = (vals.len * bitwidth + 7) / 8;
    const bits_start = list.items.len;
    try list.resize(gpa, bits_start + bytes_needed);
    const buf = list.items[bits_start..];
    switch (bitwidth) {
        inline 1...64 => |width| packColumnWidth(width, vals, buf, mn),
        else => unreachable,
    }
}

fn packColumnWidth(comptime width: u16, vals: []const u64, buf: []u8, minimum: u64) void {
    var i: usize = 0;
    var offset: usize = 0;
    const base: @Vector(8, u64) = @splat(minimum);
    while (i + 8 <= vals.len) : ({
        i += 8;
        offset += width;
    }) {
        const rel: [8]u64 = @as(@Vector(8, u64), vals[i..][0..8].*) -% base;
        var words: [(width + 7) / 8]u64 = @splat(0);
        inline for (0..8) |j| {
            const bit = j * width;
            const shift = bit % 64;
            const widx = bit / 64;
            words[widx] |= rel[j] << shift;
            if (shift + width > 64) {
                words[widx + 1] |= rel[j] >> (64 - shift);
            }
        }
        inline for (0..words.len) |j| {
            const size: usize = @min(8, width - j * 8);
            const Int = @Int(.unsigned, size * 8);
            std.mem.writeInt(Int, buf[offset + j * 8 ..][0..size], @truncate(words[j]), .little);
        }
    }
    if (i < vals.len) {
        var window: u128 = 0;
        var have: u16 = 0;
        for (vals[i..]) |v| {
            window |= @as(u128, v -% minimum) << @intCast(have);
            have += width;
            while (have >= 8) {
                buf[offset] = @truncate(window);
                offset += 1;
                window >>= 8;
                have -= 8;
            }
        }
        if (have > 0) {
            buf[offset] = @truncate(window);
        }
    }
}

/// 한 블록 언패킹. 사용한 바이트만큼 오프셋을 진행한다.
fn unpackColumnBlock(image: []const u8, off: usize, n: usize, out: []u64) Error!usize {
    if (n > out.len or n > column_block_len or off > image.len or image.len - off < 9) return error.CorruptFile;
    const mn = getU64(image, off);
    const bitwidth: u16 = image[off + 8];
    if (bitwidth > 64) return error.CorruptFile;
    var pos = off + 9;
    if (bitwidth == 0) {
        for (out[0..n]) |*v| v.* = mn;
        return pos;
    }
    const bytes = (n * bitwidth + 7) / 8;
    if (pos + bytes > image.len) return error.CorruptFile;
    const buf = image[pos .. pos + bytes];
    switch (bitwidth) {
        inline 1...64 => |width| try unpackColumnWidth(width, buf, out[0..n], mn),
        else => unreachable,
    }
    pos += bytes;
    return pos;
}

// Eight u64 values occupy exactly width bytes. The tail uses a wider window
// because a non-byte-aligned 64-bit value may span nine bytes.
fn unpackColumnWidth(comptime width: u16, buf: []const u8, out: []u64, minimum: u64) Error!void {
    const mask: u64 = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << width) - 1;
    var i: usize = 0;
    var offset: usize = 0;
    while (i + 8 <= out.len) : ({
        i += 8;
        offset += width;
    }) {
        var words: [(width + 7) / 8]u64 = undefined;
        inline for (0..words.len) |j| {
            const size: usize = @min(8, width - j * 8);
            const Int = @Int(.unsigned, size * 8);
            words[j] = std.mem.readInt(Int, buf[offset + j * 8 ..][0..size], .little);
        }
        var relative: [8]u64 = undefined;
        inline for (0..8) |j| {
            const bit = j * width;
            const shift = bit % 64;
            var value = words[bit / 64] >> shift;
            if (shift + width > 64) value |= words[bit / 64 + 1] << (64 - shift);
            relative[j] = value & mask;
        }
        // Check the entire group before storing it. Unsigned wraparound is
        // exactly an overflow below minimum, including width 64.
        const base: @Vector(8, u64) = @splat(minimum);
        const decoded = base +% @as(@Vector(8, u64), relative);
        if (@reduce(.Or, decoded < base)) return error.CorruptFile;
        out[i..][0..8].* = decoded;
    }
    var window: u128 = 0;
    var have: u16 = 0;
    for (out[i..]) |*value| {
        while (have < width) {
            window |= @as(u128, buf[offset]) << @intCast(have);
            offset += 1;
            have += 8;
        }
        value.* = std.math.add(u64, minimum, @as(u64, @truncate(window)) & mask) catch return error.CorruptFile;
        window >>= width;
        have -= width;
    }
}

/// Borrowed framing of one immutable block. A cursor caches this projection,
/// rather than materializing values which its consumer may never request.
const PackedBlock = struct {
    payload: []const u8,
    minimum: u64,
    mask: u64,
    width: u7,

    fn init(block: []const u8, n: usize) Error!PackedBlock {
        if (block.len < 9 or n > column_block_len) return error.CorruptFile;
        const width: usize = block[8];
        if (width > 64 or (n * width + 7) / 8 != block.len - 9) return error.CorruptFile;
        return fromFramed(block);
    }

    // Only the checked parser above and the mapped owner's validated block
    // projection use this. It is not a borrowed-slice promotion API.
    fn fromFramed(block: []const u8) PackedBlock {
        const width: u7 = @intCast(block[8]);
        return .{ .payload = block[9..], .minimum = getU64(block, 0), .width = width, .mask = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1 };
    }

    /// Checked value extraction for unverified/raw column readers.
    inline fn value(self: *const PackedBlock, ordinal: usize) Error!u64 {
        if (self.width == 0) return self.minimum;
        const bit = ordinal * @as(usize, self.width);
        const first = bit / 8;
        const shift: u6 = @intCast(bit % 8);
        const tail = self.payload[first..];
        var raw: u64 = if (tail.len >= 8)
            std.mem.readInt(u64, tail[0..8], .little)
        else switch (tail.len) {
            inline 1...7 => |n| std.mem.readInt(@Int(.unsigned, n * 8), tail[0..n], .little),
            else => return error.CorruptFile,
        };
        raw >>= shift;
        if (@as(u8, self.width) + @as(u8, shift) > 64) {
            if (tail.len < 9) return error.CorruptFile;
            raw |= @as(u64, tail[8]) << @as(u6, @intCast(64 - @as(u7, shift)));
        }
        return std.math.add(u64, self.minimum, raw & self.mask) catch return error.CorruptFile;
    }

    /// Extraction for blocks already validated at MappedOwner.open (every block's
    /// width, payload extent, and overflow freedom were proven at open time).
    inline fn valueValidated(self: *const PackedBlock, ordinal: usize) u64 {
        if (self.width == 0) return self.minimum;
        const bit = ordinal * @as(usize, self.width);
        const first = bit / 8;
        const shift: u6 = @intCast(bit % 8);
        const tail = self.payload[first..];
        var raw: u64 = if (tail.len >= 8)
            std.mem.readInt(u64, tail[0..8], .little)
        else switch (tail.len) {
            inline 1...7 => |n| std.mem.readInt(@Int(.unsigned, n * 8), tail[0..n], .little),
            else => unreachable,
        };
        raw >>= shift;
        if (@as(u8, self.width) + @as(u8, shift) > 64) {
            raw |= @as(u64, tail[8]) << @as(u6, @intCast(64 - @as(u7, shift)));
        }
        return self.minimum +% (raw & self.mask);
    }
};

fn columnValue(block: []const u8, n: usize, ordinal: usize) (Error || execution_mod.Error)!u64 {
    if (ordinal >= n) return error.CorruptFile;
    const encoded = try PackedBlock.init(block, n);
    const bit = ordinal * @as(usize, encoded.width);
    const bytes = if (encoded.width == 0) 0 else @min(8, encoded.payload.len - bit / 8) + @intFromBool(@as(usize, encoded.width) + bit % 8 > 64);
    try execution_mod.charge(1 + bytes);
    return encoded.value(ordinal);
}

/// 컬럼 파일 작성. columns[i] = (field_id, 값들) 쌍. 값 개수는 모든 컬럼이 같아야 한다.
pub fn writeColumns(
    list: *std.ArrayList(u8),
    gpa: Allocator,
    num_docs: u32,
    columns: []const ColumnData,
) Error!void {
    try writeHeader(list, gpa, magic_column);
    try putU16(list, gpa, @intCast(columns.len));
    const col_starts = try gpa.alloc(u64, columns.len);
    defer gpa.free(col_starts);
    for (columns, 0..) |col, ci| {
        col_starts[ci] = @intCast(list.items.len);
        std.debug.assert(col.values.len == num_docs);
        try putU16(list, gpa, col.field_id);
        try putU32(list, gpa, num_docs);
        const num_blocks = (num_docs + column_block_len - 1) / column_block_len;
        try putU32(list, gpa, @intCast(num_blocks));
        var off: usize = 0;
        while (off < col.values.len) : (off += column_block_len) {
            const n = @min(column_block_len, col.values.len - off);
            try packColumnBlock(list, gpa, col.values[off .. off + n]);
        }
    }
    const footer_offset: u64 = @intCast(list.items.len);
    try putU16(list, gpa, @intCast(columns.len)); // 푸터에도 개수 (검증용)
    for (col_starts) |cs| try putU64(list, gpa, cs);
    try putU64(list, gpa, footer_offset);
}

pub const ColumnData = struct {
    field_id: u16,
    values: []const u64,
};

/// File/list streaming column encoder. Working values are bounded to one 128-row block.
pub const ColumnStreamWriter = struct {
    sink: *Sink,
    gpa: Allocator,
    num_docs: u32,
    num_cols: u16,
    starts: std.ArrayList(u64) = .empty,
    previous: ?u16 = null,
    written: u32 = 0,
    count: usize = 0,
    values: [column_block_len]u64 = undefined,
    scratch: std.ArrayList(u8) = .empty,
    finished: bool = false,
    failed: bool = false,

    pub fn init(sink: *Sink, gpa: Allocator, num_docs: u32, num_cols: u16) !ColumnStreamWriter {
        if (sink.pos != 0) return error.CorruptFile;
        try sink.u32v(magic_column);
        try sink.u16v(format_version);
        try sink.u16v(num_cols);
        return .{ .sink = sink, .gpa = gpa, .num_docs = num_docs, .num_cols = num_cols };
    }
    pub fn deinit(self: *ColumnStreamWriter) void {
        self.starts.deinit(self.gpa);
        self.scratch.deinit(self.gpa);
    }
    pub fn startField(self: *ColumnStreamWriter, field_id: u16) !void {
        if (self.failed or self.finished or self.starts.items.len >= self.num_cols or self.count != 0) return error.CorruptFile;
        if (self.previous) |previous| if (field_id <= previous or self.written != self.num_docs) return error.CorruptFile;
        errdefer self.failed = true;
        try self.starts.append(self.gpa, self.sink.pos);
        try self.sink.u16v(field_id);
        try self.sink.u32v(self.num_docs);
        try self.sink.u32v(@intCast((@as(u64, self.num_docs) + column_block_len - 1) / column_block_len));
        self.previous = field_id;
        self.written = 0;
    }
    pub fn append(self: *ColumnStreamWriter, value: u64) !void {
        if (self.failed or self.finished or self.previous == null or self.written >= self.num_docs) return error.CorruptFile;
        errdefer self.failed = true;
        self.values[self.count] = value;
        self.count += 1;
        self.written += 1;
        if (self.count == column_block_len or self.written == self.num_docs) {
            self.scratch.clearRetainingCapacity();
            try packColumnBlock(&self.scratch, self.gpa, self.values[0..self.count]);
            try self.sink.bytes(self.scratch.items);
            self.count = 0;
        }
    }
    pub fn finish(self: *ColumnStreamWriter) !void {
        if (self.failed or self.finished or self.starts.items.len != self.num_cols or self.count != 0 or (self.num_cols > 0 and self.written != self.num_docs)) return error.CorruptFile;
        errdefer self.failed = true;
        const footer = self.sink.pos;
        try self.sink.u16v(self.num_cols);
        for (self.starts.items) |start| try self.sink.u64v(start);
        try self.sink.u64v(footer);
        self.finished = true;
    }
};

pub const ColumnReader = struct {
    source: io.ByteSource = .{ .slice = &.{} },
    image: []const u8,
    num_cols: u16,
    // Borrowed from Indexed. Empty for the original allocation-free reader.
    block_starts: []const usize = &.{},
    block_offsets: []const usize = &.{},
    summaries: []const Summary = &.{},

    /// Exact extrema of present physical values. Missing slots and padding
    /// never contribute; zero present values leave extrema unspecified.
    pub const Summary = struct {
        minimum: u64 = std.math.maxInt(u64),
        maximum: u64 = 0,
        present_count: u32 = 0,
    };

    /// Immutable sparse metadata, owned by the segment and shared by its queries.
    /// `reader` borrows the metadata arrays and the original mapped image.
    pub const Indexed = struct {
        reader: ColumnReader,
        pub fn deinit(self: *Indexed, allocator: Allocator) void {
            allocator.free(self.reader.block_starts);
            allocator.free(self.reader.block_offsets);
            allocator.free(self.reader.summaries);
            self.* = undefined;
        }
    };

    /// Build once after mapping a column file with its validated immutable
    /// presence reader. All blocks are validated and summarized before random
    /// access may bypass them; the persisted codec is unchanged.
    pub fn withBlockIndexAndPresence(self: ColumnReader, allocator: Allocator, presence: presence_mod.Reader) !Indexed {
        const starts = try allocator.alloc(usize, @as(usize, self.num_cols) + 1);
        errdefer allocator.free(starts);
        starts[0] = 0;
        for (0..self.num_cols) |col| {
            const info = try self.columnInfo(@intCast(col));
            const blocks = (@as(usize, info.num_values) + column_block_len - 1) / column_block_len;
            starts[col + 1] = std.math.add(usize, starts[col], blocks) catch return error.CorruptFile;
        }
        const offsets = try allocator.alloc(usize, starts[self.num_cols]);
        errdefer allocator.free(offsets);
        const summaries = try allocator.alloc(Summary, self.num_cols);
        errdefer allocator.free(summaries);
        var values: [column_block_len]u64 = undefined;
        var window: [16 * 1024]u8 = undefined;
        for (0..self.num_cols) |col| {
            const info = try self.columnInfo(@intCast(col));
            // The segment's schema/column cross-check follows this call.
            // Never index presence using an unchecked persisted field id.
            if (info.field_id >= presence.fields or info.num_values != presence.num_docs) return error.CorruptFile;
            const bits = presence.column(info.field_id);
            if (bits.len != (@as(usize, info.num_values) + 7) / 8) return error.CorruptFile;
            summaries[col] = .{};
            const end = try self.colEnd(@intCast(col));
            var pos = (try self.colOffset(@intCast(col))) + 10;
            switch (self.source) {
                .slice => |img| {
                    for (offsets[starts[col]..starts[col + 1]], 0..) |*offset, block| {
                        const n = @min(column_block_len, info.num_values - block * column_block_len);
                        try execution_mod.charge(n);
                        offset.* = pos;
                        pos = try unpackColumnBlock(img[0..end], pos, n, &values);
                        try execution_mod.charge(n);
                        for (values[0..n], 0..) |value, local| {
                            const doc = block * column_block_len + local;
                            if (bits[doc / 8] & (@as(u8, 1) << @as(u3, @intCast(doc % 8))) == 0) continue;
                            summaries[col].minimum = @min(summaries[col].minimum, value);
                            summaries[col].maximum = @max(summaries[col].maximum, value);
                            summaries[col].present_count += 1;
                        }
                    }
                },
                .file => |pf| {
                    var win_file_off: usize = pos;
                    var win_off: usize = 0;
                    var win_len: usize = 0;
                    for (offsets[starts[col]..starts[col + 1]], 0..) |*offset, block| {
                        const n = @min(column_block_len, info.num_values - block * column_block_len);
                        try execution_mod.charge(n);
                        offset.* = pos;
                        const unread_file = end -| win_file_off;
                        if (win_len - win_off < max_encoded_block_bytes and unread_file > 0) {
                            const rem = win_len - win_off;
                            if (rem != 0 and win_off != 0) @memmove(window[0..rem], window[win_off..win_len]);
                            win_off = 0;
                            win_len = rem;
                            const fetch: usize = @min(window.len - win_len, end - win_file_off);
                            if (fetch != 0) {
                                try pf.readExact(win_file_off, window[win_len .. win_len + fetch]);
                                win_len += fetch;
                                win_file_off += fetch;
                            }
                        }
                        const next_off = try unpackColumnBlock(window[0..win_len], win_off, n, &values);
                        pos += next_off - win_off;
                        win_off = next_off;
                        try execution_mod.charge(n);
                        for (values[0..n], 0..) |value, local| {
                            const doc = block * column_block_len + local;
                            if (bits[doc / 8] & (@as(u8, 1) << @as(u3, @intCast(doc % 8))) == 0) continue;
                            summaries[col].minimum = @min(summaries[col].minimum, value);
                            summaries[col].maximum = @max(summaries[col].maximum, value);
                            summaries[col].present_count += 1;
                        }
                    }
                },
            }
            if (pos != end) return error.CorruptFile;
        }
        var indexed = self;
        indexed.block_starts = starts;
        indexed.block_offsets = offsets;
        indexed.summaries = summaries;
        return .{ .reader = indexed };
    }

    pub fn init(image: []const u8) Error!ColumnReader {
        return initSource(.fromSlice(image));
    }

    pub fn initSource(source: io.ByteSource) Error!ColumnReader {
        if (source == .slice) {
            const image = source.slice;
            _ = try verifyHeader(image, magic_column);
            if (image.len < 8) return error.CorruptFile;
            const footer_off: usize = @intCast(getU64(image, image.len - 8));
            if (footer_off > image.len or image.len - footer_off < 2) return error.CorruptFile;
            const n = getU16(image, footer_off);
            if (footer_off + 2 + @as(usize, n) * 8 + 8 != image.len) return error.CorruptFile;
            const hdr_n = getU16(image, try verifyHeader(image, magic_column));
            if (hdr_n != n) return error.CorruptFile;
            if (footer_off < 8) return error.CorruptFile;
            var previous_field: ?u16 = null;
            for (0..n) |i| {
                const start = getU64(image, footer_off + 2 + i * 8);
                const end = if (i + 1 < n) getU64(image, footer_off + 2 + (i + 1) * 8) else footer_off;
                if (start < 8 or end > footer_off or start > end or end - start < 10) return error.CorruptFile;
                if (i == 0 and start != 8) return error.CorruptFile;
                const fid = getU16(image, @intCast(start));
                if (previous_field) |prev| if (fid <= prev) return error.CorruptFile;
                previous_field = fid;
                const count = getU32(image, @as(usize, @intCast(start)) + 2);
                const blocks = getU32(image, @as(usize, @intCast(start)) + 6);
                if (blocks != (@as(u64, count) + column_block_len - 1) / column_block_len or blocks > (end - start - 10) / 9) return error.CorruptFile;
                if (count == 0 and end - start != 10) return error.CorruptFile;
            }
            if (n == 0 and footer_off != 8) return error.CorruptFile;
            return .{ .source = source, .image = image, .num_cols = n };
        }
        const total = std.math.cast(usize, source.len()) orelse return error.CorruptFile;
        if (total < 18) return error.CorruptFile;
        var hdr: [8]u8 = undefined;
        try source.readExact(0, &hdr);
        _ = try verifyHeader(hdr[0..6], magic_column);
        const hdr_n = getU16(&hdr, 6);
        const footer_off = std.math.cast(usize, try source.readU64(total - 8)) orelse return error.CorruptFile;
        if (footer_off < 8 or footer_off > total or total - footer_off < 2) return error.CorruptFile;
        const n = try source.readU16(footer_off);
        if (hdr_n != n or footer_off + 2 + @as(usize, n) * 8 + 8 != total) return error.CorruptFile;
        var previous_field: ?u16 = null;
        for (0..n) |i| {
            const start = try source.readU64(footer_off + 2 + i * 8);
            const end: u64 = if (i + 1 < n) try source.readU64(footer_off + 2 + (i + 1) * 8) else footer_off;
            if (start < 8 or end > footer_off or start > end or end - start < 10) return error.CorruptFile;
            if (i == 0 and start != 8) return error.CorruptFile;
            var chdr: [10]u8 = undefined;
            try source.readExact(start, &chdr);
            const fid = getU16(&chdr, 0);
            if (previous_field) |prev| if (fid <= prev) return error.CorruptFile;
            previous_field = fid;
            const count = getU32(&chdr, 2);
            const blocks = getU32(&chdr, 6);
            if (blocks != (@as(u64, count) + column_block_len - 1) / column_block_len or blocks > (end - start - 10) / 9) return error.CorruptFile;
            if (count == 0 and end - start != 10) return error.CorruptFile;
        }
        if (n == 0 and footer_off != 8) return error.CorruptFile;
        return .{ .source = source, .image = &.{}, .num_cols = n };
    }

    fn totalLen(self: *const ColumnReader) usize {
        return switch (self.source) {
            .slice => |s| if (s.len != 0) s.len else self.image.len,
            .file => |f| @intCast(f.size),
        };
    }

    fn colEnd(self: *const ColumnReader, col: u16) Error!usize {
        if (col >= self.num_cols) return error.CorruptFile;
        if (self.source == .file) {
            const footer = try self.source.readU64(self.source.len() - 8);
            return @intCast(if (col + 1 < self.num_cols) try self.source.readU64(footer + 2 + @as(u64, col + 1) * 8) else footer);
        }
        const img = if (self.source.slice.len != 0) self.source.slice else self.image;
        const footer = getU64(img, img.len - 8);
        return @intCast(if (col + 1 < self.num_cols) getU64(img, @as(usize, @intCast(footer)) + 2 + @as(usize, col + 1) * 8) else footer);
    }

    fn colOffset(self: *const ColumnReader, col: u16) Error!usize {
        if (col >= self.num_cols) return error.CorruptFile;
        if (self.source == .file) {
            const footer_off = try self.source.readU64(self.source.len() - 8);
            return @intCast(try self.source.readU64(footer_off + 2 + @as(u64, col) * 8));
        }
        const img = if (self.source.slice.len != 0) self.source.slice else self.image;
        const footer_off: usize = @intCast(getU64(img, img.len - 8));
        return @intCast(getU64(img, footer_off + 2 + @as(usize, col) * 8));
    }

    /// 컬럼의 field_id와 값 개수.
    pub fn columnInfo(self: *const ColumnReader, col: u16) Error!struct { field_id: u16, num_values: u32 } {
        const off = try self.colOffset(col);
        const total = self.totalLen();
        if (off > total or total - off < 8) return error.CorruptFile;
        if (self.source == .file) {
            var buf: [6]u8 = undefined;
            try self.source.readExact(off, &buf);
            return .{ .field_id = getU16(&buf, 0), .num_values = getU32(&buf, 2) };
        }
        const img = if (self.source.slice.len != 0) self.source.slice else self.image;
        return .{ .field_id = getU16(img, off), .num_values = getU32(img, off + 2) };
    }

    pub fn columnForField(self: *const ColumnReader, field_id: u16) Error!?u16 {
        var i: u16 = 0;
        while (i < self.num_cols) : (i += 1) {
            const info = try self.columnInfo(i);
            if (info.field_id == field_id) return i;
        }
        return null;
    }

    /// Segment-owned readers locate one block and decode only the requested value.
    /// Standalone allocation-free readers retain the original cursor fallback.
    pub fn getValue(self: *const ColumnReader, col: u16, doc: u32) (Error || execution_mod.Error)!u64 {
        if (self.block_starts.len != 0) {
            const info = try self.columnInfo(col);
            if (doc >= info.num_values) return error.CorruptFile;
            const block = self.block_starts[col] + doc / column_block_len;
            const start = self.block_offsets[block];
            const end = if (block + 1 < self.block_starts[col + 1]) self.block_offsets[block + 1] else try self.colEnd(col);
            const n = @min(column_block_len, info.num_values - doc / column_block_len * column_block_len);
            if (self.source == .file) {
                if (start > end or end - start > max_encoded_block_bytes) return error.CorruptFile;
                var blk_buf: [max_encoded_block_bytes]u8 = undefined;
                try self.source.readExact(start, blk_buf[0 .. end - start]);
                return columnValue(blk_buf[0 .. end - start], n, doc % column_block_len);
            }
            const img = if (self.source.slice.len != 0) self.source.slice else self.image;
            return columnValue(img[start..end], n, doc % column_block_len);
        }
        var reader = try self.cursor(col);
        return try reader.get(doc);
    }

    /// Query-owned cursor. Indexed immutable columns cache encoded framing;
    /// unindexed sequential readers decode blocks to discover their boundaries.
    pub const Cursor = struct {
        image: []const u8,
        paged: ?io.PagedFile = null,
        first: usize,
        next: usize,
        num_values: u32,
        block_start: u32 = 0,
        count: u32 = 0,
        cache: union(enum) { decoded: [column_block_len]u64, encoded: PackedBlock } = .{ .decoded = undefined },
        // Borrow immutable metadata validated by withBlockIndex at segment open.
        block_offsets: []const usize = &.{},
        summary: ?*const Summary = null,
        failed: bool = false,

        pub const Bounds = struct { first_doc: u32, next_doc: u32, minimum: u64, maximum: u64 };

        fn limitLen(self: *const Cursor) usize {
            return if (self.paged) |pf| @intCast(pf.size) else self.image.len;
        }

        /// The immutable offset index was validated against every decoded value
        /// at open. The codec's min/width is a conservative range, not a count.
        pub fn bounds(self: *Cursor, doc: u32) Error!?Bounds {
            if (self.failed or doc >= self.num_values) return error.CorruptFile;
            if (self.block_offsets.len == 0) return null;
            errdefer self.failed = true;
            const block = doc / column_block_len;
            if (block >= self.block_offsets.len) return error.CorruptFile;
            const limit = self.limitLen();
            const start = self.block_offsets[block];
            const end = if (block + 1 < self.block_offsets.len) self.block_offsets[block + 1] else limit;
            if (start > end or end > limit or end - start < 9) return error.CorruptFile;
            const first: u32 = @intCast(block * column_block_len);
            const count: usize = @min(column_block_len, self.num_values - first);
            var hdr9: [9]u8 = undefined;
            const hdr: []const u8 = if (self.paged) |pf| blk: {
                try pf.readExact(start, &hdr9);
                break :blk &hdr9;
            } else self.image[start .. start + 9];
            const width = hdr[8];
            if (width > 64 or 9 + (count * width + 7) / 8 != end - start) return error.CorruptFile;
            const minimum = getU64(hdr, 0);
            const mask = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
            return .{ .first_doc = first, .next_doc = first + @as(u32, @intCast(count)), .minimum = minimum, .maximum = minimum +| mask };
        }

        pub inline fn get(self: *Cursor, doc: u32) Error!u64 {
            if (self.failed) return error.CorruptFile;
            if (doc >= self.num_values) return error.CorruptFile;
            errdefer self.failed = true;
            if (self.count == 0 or doc < self.block_start or doc - self.block_start >= self.count) try self.refill(doc);
            const ordinal = doc - self.block_start;
            return switch (self.cache) {
                .encoded => |*frame| frame.value(ordinal),
                .decoded => |*values| values[ordinal],
            };
        }

        // Keep boundary discovery and validation out of repeated cached reads.
        // Cache replacement remains solely this cursor's responsibility.
        noinline fn refill(self: *Cursor, doc: u32) Error!void {
            const limit = self.limitLen();
            if (self.block_offsets.len != 0) {
                const block = doc / column_block_len;
                if (block >= self.block_offsets.len) return error.CorruptFile;
                const start = self.block_offsets[block];
                const end = if (block + 1 < self.block_offsets.len) self.block_offsets[block + 1] else limit;
                if (start > end or end > limit) return error.CorruptFile;
                self.block_start = @intCast(block * column_block_len);
                self.count = @min(column_block_len, self.num_values - self.block_start);
                if (self.paged) |pf| {
                    if (end - start > max_encoded_block_bytes) return error.CorruptFile;
                    var blk_buf: [max_encoded_block_bytes]u8 = undefined;
                    try pf.readExact(start, blk_buf[0 .. end - start]);
                    _ = try PackedBlock.init(blk_buf[0 .. end - start], self.count);
                    self.cache = .{ .decoded = undefined };
                    _ = try unpackColumnBlock(blk_buf[0 .. end - start], 0, self.count, &self.cache.decoded);
                    return;
                }
                self.cache = .{ .encoded = try PackedBlock.init(self.image[start..end], self.count) };
                return;
            }
            if (doc < self.block_start) {
                self.next = self.first;
                self.block_start = 0;
                self.count = 0;
            }
            while (self.count == 0 or doc - self.block_start >= self.count) {
                self.block_start += self.count;
                self.count = @min(column_block_len, self.num_values - self.block_start);
                self.cache = .{ .decoded = undefined };
                if (self.paged) |pf| {
                    if (self.next > limit) {
                        self.failed = true;
                        return error.CorruptFile;
                    }
                    const avail = @min(max_encoded_block_bytes, limit - self.next);
                    var blk_buf: [max_encoded_block_bytes]u8 = undefined;
                    pf.readExact(self.next, blk_buf[0..avail]) catch |err| {
                        self.failed = true;
                        return err;
                    };
                    const used = unpackColumnBlock(blk_buf[0..avail], 0, self.count, &self.cache.decoded) catch |err| {
                        self.failed = true;
                        return err;
                    };
                    self.next += used;
                } else {
                    self.next = unpackColumnBlock(self.image, self.next, self.count, &self.cache.decoded) catch |err| {
                        self.failed = true;
                        return err;
                    };
                }
                if (self.block_start + self.count == self.num_values and self.next != limit) {
                    self.failed = true;
                    return error.CorruptFile;
                }
            }
        }
    };

    pub fn cursor(self: *const ColumnReader, col: u16) Error!Cursor {
        const off = try self.colOffset(col);
        const total = self.totalLen();
        if (off > total or total - off < 10) return error.CorruptFile;
        const info = try self.columnInfo(col);
        const num_values = info.num_values;
        if ((@as(u64, num_values) + column_block_len - 1) / column_block_len > (total - off - 10) / 9) return error.CorruptFile;
        const end = try self.colEnd(col);
        if (self.source == .file) {
            return .{
                .image = &.{},
                .paged = (try self.source.subSource(0, end)).file,
                .first = off + 10,
                .next = off + 10,
                .num_values = num_values,
                .block_offsets = if (self.block_starts.len == 0) &.{} else self.block_offsets[self.block_starts[col]..self.block_starts[col + 1]],
                .summary = if (self.summaries.len == 0) null else &self.summaries[col],
            };
        }
        const img = if (self.source.slice.len != 0) self.source.slice else self.image;
        return .{
            .image = img[0..end],
            .first = off + 10,
            .next = off + 10,
            .num_values = num_values,
            .block_offsets = if (self.block_starts.len == 0) &.{} else self.block_offsets[self.block_starts[col]..self.block_starts[col + 1]],
            .summary = if (self.summaries.len == 0) null else &self.summaries[col],
        };
    }
};

/// Owns both the backing reader and the index validated against those exact bytes.
/// No constructor accepts a borrowed reader or a caller-built index. The segment
/// must retain this owner for all of its request-local cursors.
pub const MappedOwner = opaque {
    pub fn openHeapBytes(docs: u32, fields: usize) !usize {
        if (fields == 0) return 0;
        const blocks = @as(usize, docs / column_block_len) + @intFromBool(docs % column_block_len != 0);
        const starts = try std.math.mul(usize, try std.math.add(usize, fields, 1), @sizeOf(usize));
        const offsets = try std.math.mul(usize, try std.math.mul(usize, fields, blocks), @sizeOf(usize));
        const summaries = try std.math.mul(usize, fields, @sizeOf(ColumnReader.Summary));
        return std.math.add(usize, @sizeOf(MappedStorage), try std.math.add(usize, starts, try std.math.add(usize, offsets, summaries)));
    }
    pub fn open(allocator: Allocator, dir: *directory.Directory, segment_id: []const u8, presence: presence_mod.Reader) !*MappedOwner {
        var reader_handle = try dir.openBlockReader(segment_id, directory.ext_column);
        errdefer reader_handle.close();
        var indexed = try (try ColumnReader.initSource(reader_handle.byteSource())).withBlockIndexAndPresence(allocator, presence);
        errdefer indexed.deinit(allocator);
        const owned = try allocator.create(MappedStorage);
        owned.* = .{ .reader_handle = reader_handle, .indexed = indexed };
        return @ptrCast(owned);
    }

    pub fn deinit(self: *MappedOwner, allocator: Allocator) void {
        const owned: *MappedStorage = @ptrCast(@alignCast(self));
        owned.indexed.deinit(allocator);
        owned.reader_handle.close();
        allocator.destroy(owned);
    }

    /// Checked borrowing for random-access and codec APIs; there is no inverse
    /// promotion from this mutable copy to an owner-bound cursor.
    pub fn borrowedReader(self: *const MappedOwner) ColumnReader {
        return self.storage().indexed.reader;
    }

    /// Bytes of the immutable column file owned by this handle when memory-mapped.
    pub fn integrityBytes(self: *const MappedOwner) ?[]const u8 {
        return self.storage().reader_handle.slice();
    }

    pub fn isMapped(self: *const MappedOwner) bool {
        return self.storage().reader_handle.isMapped();
    }

    pub fn cursor(self: *const MappedOwner, field_id: u16) Error!MappedCursor {
        const reader = &self.storage().indexed.reader;
        const col = (try reader.columnForField(field_id)) orelse return error.CorruptFile;
        const info = try reader.columnInfo(col);
        const end = try reader.colEnd(col);
        if (reader.source == .file) {
            return .{
                .image = &.{},
                .paged = (try reader.source.subSource(0, end)).file,
                .num_values = info.num_values,
                .block_offsets = reader.block_offsets[reader.block_starts[col]..reader.block_starts[col + 1]],
                .summary = &reader.summaries[col],
            };
        }
        return .{
            .image = reader.image[0..end],
            .num_values = info.num_values,
            .block_offsets = reader.block_offsets[reader.block_starts[col]..reader.block_starts[col + 1]],
            .summary = &reader.summaries[col],
        };
    }

    fn storage(self: *const MappedOwner) *const MappedStorage {
        return @ptrCast(@alignCast(self));
    }
};

const MappedStorage = struct {
    reader_handle: directory.BlockReader,
    indexed: ColumnReader.Indexed,
};

/// Encoded-only query state created by MappedOwner.cursor. Its bound slices
/// borrow that immutable owner; the raw sequential decoder's 128-value buffer
/// and mode tag never enter this path. This is not an external-mutation policy.
pub const MappedCursor = struct {
    image: []const u8,
    paged: ?io.PagedFile = null,
    paged_payload_off: usize = 0,
    paged_payload_end: usize = 0,
    num_values: u32,
    block_offsets: []const usize,
    summary: ?*const ColumnReader.Summary,
    block_start: u32 = 0,
    count: u32 = 0,
    cache: PackedBlock = undefined,
    failed: bool = false,

    pub const Bounds = ColumnReader.Cursor.Bounds;

    pub fn bounds(self: *MappedCursor, doc: u32) Error!?Bounds {
        if (self.failed or doc >= self.num_values) return error.CorruptFile;
        const first: u32 = @intCast(doc / column_block_len * column_block_len);
        const count = @min(column_block_len, self.num_values - first);
        if (self.paged) |pf| {
            const block = doc / column_block_len;
            const start = self.block_offsets[block];
            var hdr: [9]u8 = undefined;
            pf.readExact(start, &hdr) catch |err| {
                self.failed = true;
                return err;
            };
            const width: u7 = @intCast(hdr[8]);
            const minimum = getU64(&hdr, 0);
            const mask = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
            return .{ .first_doc = first, .next_doc = first + @as(u32, @intCast(count)), .minimum = minimum, .maximum = minimum +| mask };
        }
        const encoded = self.frame(doc / column_block_len);
        return .{ .first_doc = first, .next_doc = first + @as(u32, @intCast(count)), .minimum = encoded.minimum, .maximum = encoded.minimum +| encoded.mask };
    }

    pub inline fn get(self: *MappedCursor, doc: u32) Error!u64 {
        if (self.failed or doc >= self.num_values) return error.CorruptFile;
        if (self.paged != null) return self.getPaged(doc);
        if (self.count == 0 or doc < self.block_start or doc - self.block_start >= self.count) self.refill(doc);
        return self.cache.valueValidated(doc - self.block_start);
    }

    noinline fn getPaged(self: *MappedCursor, doc: u32) Error!u64 {
        const pf = self.paged.?;
        if (self.count == 0 or doc < self.block_start or doc - self.block_start >= self.count) {
            const block = doc / column_block_len;
            const start = self.block_offsets[block];
            const end = if (block + 1 < self.block_offsets.len) self.block_offsets[block + 1] else @as(usize, @intCast(pf.size));
            var hdr: [9]u8 = undefined;
            pf.readExact(start, &hdr) catch |err| {
                self.failed = true;
                return err;
            };
            const width: u7 = @intCast(hdr[8]);
            self.block_start = @intCast(block * column_block_len);
            self.count = @min(column_block_len, self.num_values - self.block_start);
            self.paged_payload_off = start + 9;
            self.paged_payload_end = end;
            self.cache = .{
                .payload = &.{},
                .minimum = getU64(&hdr, 0),
                .width = width,
                .mask = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1,
            };
        }
        if (self.cache.width == 0) return self.cache.minimum;
        const ordinal = doc - self.block_start;
        const bit = @as(usize, ordinal) * @as(usize, self.cache.width);
        const byte_pos = self.paged_payload_off + bit / 8;
        const shift: u6 = @intCast(bit % 8);
        const need: usize = @min(@as(usize, 9), self.paged_payload_end - byte_pos);
        var tail: [9]u8 = undefined;
        pf.readExact(byte_pos, tail[0..need]) catch |err| {
            self.failed = true;
            return err;
        };
        var raw: u64 = if (need >= 8)
            std.mem.readInt(u64, tail[0..8], .little)
        else switch (need) {
            inline 1...7 => |n| std.mem.readInt(@Int(.unsigned, @as(u16, n) * 8), tail[0..n], .little),
            else => unreachable,
        };
        raw >>= shift;
        if (@as(u8, self.cache.width) + @as(u8, shift) > 64) {
            raw |= @as(u64, tail[8]) << @as(u6, @intCast(64 - @as(u7, shift)));
        }
        return self.cache.minimum +% (raw & self.cache.mask);
    }

    noinline fn loadPagedBlock(self: *MappedCursor, pf: io.PagedFile, doc: u32, buf: *[max_encoded_block_bytes]u8) Error!PackedBlock {
        const block = doc / column_block_len;
        const start = self.block_offsets[block];
        const end = if (block + 1 < self.block_offsets.len) self.block_offsets[block + 1] else @as(usize, @intCast(pf.size));
        const len = end - start;
        pf.readExact(start, buf[0..len]) catch |err| {
            self.failed = true;
            return err;
        };
        const encoded = PackedBlock.fromFramed(buf[0..len]);
        self.block_start = @intCast(block * column_block_len);
        self.count = @min(column_block_len, self.num_values - self.block_start);
        self.paged_payload_off = start + 9;
        self.paged_payload_end = end;
        self.cache = .{ .payload = &.{}, .minimum = encoded.minimum, .width = encoded.width, .mask = encoded.mask };
        return encoded;
    }

    /// Batch value read for a slice of document IDs (typically sorted ascending
    /// from a posting block). Groups consecutive rows inside each 128-doc physical
    /// column block so refill and width dispatch are amortized across the block.
    pub fn readValues(self: *MappedCursor, docs: []const u32, out: []u64) Error!void {
        if (self.paged != null) return self.readValuesPaged(docs, out);
        return self.readValuesImpl(false, docs, out);
    }

    noinline fn readValuesPaged(self: *MappedCursor, docs: []const u32, out: []u64) Error!void {
        return self.readValuesImpl(true, docs, out);
    }

    inline fn readValuesImpl(self: *MappedCursor, comptime is_paged: bool, docs: []const u32, out: []u64) Error!void {
        std.debug.assert(docs.len == out.len);
        if (docs.len == 0) return;
        if (self.failed) return error.CorruptFile;
        var paged_buf: if (is_paged) [max_encoded_block_bytes]u8 else void = undefined;
        var paged_loaded_block: u32 = std.math.maxInt(u32);
        var paged_encoded: PackedBlock = undefined;
        var i: usize = 0;
        while (i < docs.len) {
            const first_doc = docs[i];
            if (first_doc >= self.num_values) return error.CorruptFile;
            const encoded: PackedBlock = if (is_paged) blk_p: {
                const want_start: u32 = @intCast(first_doc / column_block_len * column_block_len);
                if (paged_loaded_block != want_start) {
                    paged_encoded = try self.loadPagedBlock(self.paged.?, first_doc, &paged_buf);
                    paged_loaded_block = want_start;
                }
                break :blk_p paged_encoded;
            } else blk_m: {
                if (self.count == 0 or first_doc < self.block_start or first_doc - self.block_start >= self.count) self.refill(first_doc);
                break :blk_m self.cache;
            };
            const block_start = self.block_start;
            const block_count = self.count;
            var end = i + 1;
            while (end < docs.len) : (end += 1) {
                const d = docs[end];
                if (d < block_start or d - block_start >= block_count) break;
            }
            if (encoded.width == 0) {
                @memset(out[i..end], encoded.minimum);
            } else if (encoded.width <= 57) {
                const width: usize = encoded.width;
                const mask = encoded.mask;
                const minimum = encoded.minimum;
                const payload = encoded.payload;
                const safe_bytes = payload.len -| 8;
                for (docs[i..end], out[i..end]) |d, *dst| {
                    const bit = @as(usize, d - block_start) * width;
                    const byte_off = bit >> 3;
                    if (byte_off <= safe_bytes and payload.len >= 8) {
                        const raw = std.mem.readInt(u64, payload[byte_off..][0..8], .little) >> @as(u6, @intCast(bit & 7));
                        dst.* = minimum +% (raw & mask);
                    } else {
                        dst.* = encoded.valueValidated(d - block_start);
                    }
                }
            } else {
                for (docs[i..end], out[i..end]) |d, *dst| {
                    dst.* = encoded.valueValidated(d - block_start);
                }
            }
            i = end;
        }
    }

    /// Filter a sorted slice of document IDs (with active bitmask `live`) against
    /// `[low, high]` using the 128-doc physical column block cache and block-level
    /// `[minimum, minimum +| mask]` short-circuiting.
    pub fn refineDocs(
        self: *MappedCursor,
        docs: []const u32,
        live: u128,
        low: u64,
        high: u64,
        comptime check_boolean: bool,
        consumer: anytype,
    ) anyerror!u128 {
        if (self.paged != null) return self.refineDocsPaged(docs, live, low, high, check_boolean, consumer);
        return self.refineDocsImpl(false, docs, live, low, high, check_boolean, consumer);
    }

    noinline fn refineDocsPaged(
        self: *MappedCursor,
        docs: []const u32,
        live: u128,
        low: u64,
        high: u64,
        comptime check_boolean: bool,
        consumer: anytype,
    ) anyerror!u128 {
        return self.refineDocsImpl(true, docs, live, low, high, check_boolean, consumer);
    }

    inline fn refineDocsImpl(
        self: *MappedCursor,
        comptime is_paged: bool,
        docs: []const u32,
        live: u128,
        low: u64,
        high: u64,
        comptime check_boolean: bool,
        consumer: anytype,
    ) anyerror!u128 {
        if (live == 0) return 0;
        if (self.failed) return error.CorruptFile;
        var paged_buf: if (is_paged) [max_encoded_block_bytes]u8 else void = undefined;
        var paged_loaded_block: u32 = std.math.maxInt(u32);
        var paged_encoded: PackedBlock = undefined;
        var remaining = live;
        var matched: u128 = 0;
        while (remaining != 0) {
            const first_slot: usize = @ctz(remaining);
            const first_doc = docs[first_slot];
            if (first_doc >= self.num_values) return error.CorruptFile;
            const encoded: PackedBlock = if (is_paged) blk_p: {
                const want_start: u32 = @intCast(first_doc / column_block_len * column_block_len);
                if (paged_loaded_block != want_start) {
                    paged_encoded = try self.loadPagedBlock(self.paged.?, first_doc, &paged_buf);
                    paged_loaded_block = want_start;
                }
                break :blk_p paged_encoded;
            } else blk_m: {
                if (self.count == 0 or first_doc < self.block_start or first_doc - self.block_start >= self.count) self.refill(first_doc);
                break :blk_m self.cache;
            };
            const block_start = self.block_start;
            const block_end = @as(u64, block_start) + self.count;
            const block_min = encoded.minimum;
            const block_max = encoded.minimum +| encoded.mask;
            const all_out = !check_boolean and (block_min > high or block_max < low);
            const all_in = !check_boolean and (block_min >= low and block_max <= high);
            while (remaining != 0) {
                const slot: usize = @ctz(remaining);
                const doc = docs[slot];
                if (doc >= block_end) break;
                remaining &= remaining - 1;
                if (!try consumer.eligibleInBlock(doc)) continue;
                if (all_out) continue;
                if (all_in) {
                    matched |= @as(u128, 1) << @as(u7, @intCast(slot));
                    continue;
                }
                const val = encoded.valueValidated(doc - block_start);
                if (check_boolean) {
                    try consumer.checkBoolean();
                    if (val > 1) return error.CorruptFile;
                }
                if (val >= low and val <= high) matched |= @as(u128, 1) << @as(u7, @intCast(slot));
            }
        }
        return matched;
    }

    /// Consume a logical mask through the existing physical block cache.
    /// The native consumer checks eligibility before any value access. Its
    /// callbacks must not refill this cursor or call external code. A local
    /// framing borrow keeps projection fields stable through its bounded use;
    /// the caller's mask and a physical block may have different boundaries.
    pub fn refineMask(self: *MappedCursor, first: u32, source: u64, consumer: anytype) anyerror!u64 {
        return self.refineMaskMode(first, source, consumer, false);
    }

    /// Return only the first matching bit. No later row is visited or decoded;
    /// seeking and full refinement share the same physical framing owner.
    pub fn firstMatchMask(self: *MappedCursor, first: u32, source: u64, consumer: anytype) anyerror!u64 {
        return self.refineMaskMode(first, source, consumer, true);
    }

    fn refineMaskMode(self: *MappedCursor, first: u32, source: u64, consumer: anytype, comptime first_only: bool) anyerror!u64 {
        if (self.paged != null) return self.refineMaskModePaged(first, source, consumer, first_only);
        return self.refineMaskModeImpl(false, first, source, consumer, first_only);
    }

    noinline fn refineMaskModePaged(self: *MappedCursor, first: u32, source: u64, consumer: anytype, comptime first_only: bool) anyerror!u64 {
        return self.refineMaskModeImpl(true, first, source, consumer, first_only);
    }

    inline fn refineMaskModeImpl(self: *MappedCursor, comptime is_paged: bool, first: u32, source: u64, consumer: anytype, comptime first_only: bool) anyerror!u64 {
        const Consumer = switch (@typeInfo(@TypeOf(consumer))) {
            .pointer => |pointer| pointer.child,
            else => @TypeOf(consumer),
        };
        var paged_buf: if (is_paged) [max_encoded_block_bytes]u8 else void = undefined;
        var paged_loaded_block: u32 = std.math.maxInt(u32);
        var paged_encoded: PackedBlock = undefined;
        var remaining = source;
        var matched: u64 = 0;
        while (remaining != 0) {
            const shift: u6 = @intCast(@ctz(remaining));
            const doc = std.math.add(u32, first, shift) catch return error.CorruptFile;
            if (!try consumer.eligible(doc)) {
                remaining &= remaining - 1;
                continue;
            }
            // As in get(), caller bounds failures do not poison the cursor.
            if (self.failed or doc >= self.num_values) return error.CorruptFile;
            const encoded: PackedBlock = if (is_paged) blk_p: {
                const want_start: u32 = @intCast(doc / column_block_len * column_block_len);
                if (paged_loaded_block != want_start) {
                    paged_encoded = try self.loadPagedBlock(self.paged.?, doc, &paged_buf);
                    paged_loaded_block = want_start;
                }
                break :blk_p paged_encoded;
            } else blk_m: {
                if (self.count == 0 or doc < self.block_start or doc - self.block_start >= self.count) self.refill(doc);
                break :blk_m self.cache;
            };
            const block_first = self.block_start;
            const block_end = @as(u64, block_first) + self.count;
            const end: u7 = @intCast(@min(@as(u64, 64), block_end - first));
            const valid = if (end == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(end))) - 1;
            var group = remaining & valid;
            remaining &= ~group;
            var prechecked = true;
            while (group != 0) {
                const slot: u6 = @intCast(@ctz(group));
                group &= group - 1;
                const current = std.math.add(u32, first, slot) catch return error.CorruptFile;
                if (!prechecked) {
                    // The first admitted row checked the cursor's domain, and
                    // this group ends at the same immutable physical block.
                    // Only this producer can offer the bounded callback.
                    const eligible = if (@hasDecl(Consumer, "eligibleInBlock"))
                        try consumer.eligibleInBlock(current)
                    else
                        try consumer.eligible(current);
                    if (!eligible) continue;
                }
                prechecked = false;
                // Ascending mask slots and this block's clipped end prove the
                // ordinal, without repeating get's cursor/refill preparation.
                const value_ = encoded.value(current - block_first) catch |err| {
                    self.failed = true;
                    return err;
                };
                // Predicate/budget failures do not poison a decoded value.
                if (try consumer.matches(value_)) {
                    matched |= @as(u64, 1) << slot;
                    if (first_only) return matched;
                }
            }
        }
        return matched;
    }

    // Complete index validation at open proved the offset, width and payload
    // extent relationships. Bounds and refill consume that same projection.
    fn frame(self: *const MappedCursor, block: usize) PackedBlock {
        const start = self.block_offsets[block];
        const end = if (block + 1 < self.block_offsets.len) self.block_offsets[block + 1] else self.image.len;
        return PackedBlock.fromFramed(self.image[start..end]);
    }

    noinline fn refill(self: *MappedCursor, doc: u32) void {
        self.block_start = @intCast(doc / column_block_len * column_block_len);
        self.count = @min(column_block_len, self.num_values - self.block_start);
        self.cache = self.frame(doc / column_block_len);
    }
};

const RejectingSink = struct {
    fail: bool = false,
    fn write(ctx: *anyopaque, _: []const u8) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.fail) return error.WriteFailed;
    }
};

const RangeWordProbe = struct {
    scope: *execution_mod.Scope,
    cancelled: *std.atomic.Value(bool),
    cancel_at: ?u32,
    minimum: u64,

    pub fn eligible(self: *@This(), doc: u32) !bool {
        if (self.cancel_at) |at| if (doc == at) self.cancelled.store(true, .release);
        try execution_mod.chargeScope(self.scope, 1);
        try execution_mod.chargeScope(self.scope, 1);
        return doc % 3 != 1;
    }

    pub fn eligibleInBlock(self: *@This(), doc: u32) !bool {
        return self.eligible(doc);
    }

    pub fn matches(self: *@This(), value_: u64) !bool {
        try execution_mod.chargeScope(self.scope, 1);
        return value_ >= self.minimum;
    }
};

fn checkedRangeWord(cursor: *MappedCursor, first: u32, bits: u64, consumer: *RangeWordProbe, comptime first_only: bool) anyerror!u64 {
    var remaining = bits;
    var matched: u64 = 0;
    while (remaining != 0) {
        const shift: u6 = @intCast(@ctz(remaining));
        remaining &= remaining - 1;
        const doc = std.math.add(u32, first, shift) catch return error.CorruptFile;
        if (!try consumer.eligible(doc)) continue;
        if (try consumer.matches(try cursor.get(doc))) {
            matched |= @as(u64, 1) << shift;
            if (first_only) return matched;
        }
    }
    return matched;
}

test "mapped scalar owner binds file validation and encoded cursors across all widths" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var dir = try directory.Directory.create(a, std.testing.io, fixture.path());
    defer dir.close();
    try dir.ensureLayout();
    var values: [131]u64 = undefined;
    var bits = @as([17]u8, @splat(255));
    var presence_image: std.ArrayList(u8) = .empty;
    defer presence_image.deinit(a);
    const present_column: std.ArrayList(u8) = .{ .items = &bits, .capacity = bits.len, .pointer_stability = .{} };
    try presence_mod.write(&presence_image, a, values.len, &.{ present_column, present_column, present_column });
    const present = try presence_mod.Reader.init(presence_image.items, values.len, 3);
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    for (0..65) |width| {
        const maximum = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
        for (&values, 0..) |*value, i| value.* = switch (i % 3) {
            0 => 0,
            1 => maximum,
            else => maximum / 3,
        };
        image.clearRetainingCapacity();
        try writeColumns(&image, a, values.len, &.{ .{ .field_id = 0, .values = &values }, .{ .field_id = 2, .values = &values } });
        var name: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&name, "width-{d}", .{width});
        try dir.writeSegmentFile(id, directory.ext_column, image.items);
        const owner = try MappedOwner.open(a, &dir, id, present);
        defer owner.deinit(a);
        for ([_]u16{ 0, 2 }, 0..) |field, col| {
            var mapped = try owner.cursor(field);
            const reader = owner.borrowedReader();
            var raw = try reader.cursor(@intCast(col));
            for (values, 0..) |expected, doc| {
                try std.testing.expectEqual(expected, try mapped.get(@intCast(doc)));
                try std.testing.expectEqual(expected, try raw.get(@intCast(doc)));
            }
            for ([_]u32{ 130, 0, 128, 127, 129, 7 }) |doc| {
                const bound = (try mapped.bounds(doc)).?;
                try std.testing.expectEqualDeep(try raw.bounds(doc), try mapped.bounds(doc));
                try std.testing.expectEqual(values[doc], try mapped.get(doc));
                try std.testing.expect(doc >= bound.first_doc and doc < bound.next_doc);
                try std.testing.expect(values[doc] >= bound.minimum and values[doc] <= bound.maximum);
            }
            try std.testing.expectEqual(@as(u32, values.len), mapped.summary.?.present_count);
            try std.testing.expectError(error.CorruptFile, mapped.get(values.len));
            try std.testing.expectError(error.CorruptFile, mapped.bounds(values.len));
            // Invalid caller documents do not poison a previously valid cursor.
            try std.testing.expectEqual(values[0], try mapped.get(0));

            // An unaligned logical word crosses a physical block and its short
            // tail. Compare the existing checked scalar path, including exact
            // successful work and cache/poison state at every failure prefix.
            const valid = (@as(u64, 1) << 51) - 1;
            for ([_]u64{ valid, valid & 0x5555555555555555, 1 | (@as(u64, 1) << 48) | (@as(u64, 1) << 50) }) |source| {
                for ([_]usize{ 0, 1, 2, 3, 4, 7, 31, 63, 127, 256 }) |limit| {
                    for ([_]?u32{ null, 128 }) |cancel_at| {
                        for ([_]bool{ false, true }) |first_only| {
                            var scalar_cursor = try owner.cursor(field);
                            var word_cursor = try owner.cursor(field);
                            var scalar_cancelled = std.atomic.Value(bool).init(false);
                            var word_cancelled = std.atomic.Value(bool).init(false);
                            var scalar_scope = execution_mod.Scope{ .cancelled = &scalar_cancelled, .max_work = limit, .local_only = true };
                            var word_scope = execution_mod.Scope{ .cancelled = &word_cancelled, .max_work = limit, .local_only = true };
                            var scalar_probe = RangeWordProbe{ .scope = &scalar_scope, .cancelled = &scalar_cancelled, .cancel_at = cancel_at, .minimum = maximum / 2 };
                            var word_probe = RangeWordProbe{ .scope = &word_scope, .cancelled = &word_cancelled, .cancel_at = cancel_at, .minimum = maximum / 2 };
                            var scalar_error: ?anyerror = null;
                            var word_error: ?anyerror = null;
                            const scalar_bits = (if (first_only) checkedRangeWord(&scalar_cursor, 80, source, &scalar_probe, true) else checkedRangeWord(&scalar_cursor, 80, source, &scalar_probe, false)) catch |err| failed: {
                                scalar_error = err;
                                break :failed @as(u64, 0);
                            };
                            const word_bits = (if (first_only) word_cursor.firstMatchMask(80, source, &word_probe) else word_cursor.refineMask(80, source, &word_probe)) catch |err| failed: {
                                word_error = err;
                                break :failed @as(u64, 0);
                            };
                            try std.testing.expectEqual(scalar_error, word_error);
                            try std.testing.expectEqual(scalar_bits, word_bits);
                            try std.testing.expectEqual(scalar_scope.work.load(.monotonic), word_scope.work.load(.monotonic));
                            try std.testing.expectEqual(scalar_cursor.block_start, word_cursor.block_start);
                            try std.testing.expectEqual(scalar_cursor.count, word_cursor.count);
                            try std.testing.expectEqual(scalar_cursor.failed, word_cursor.failed);
                            if (scalar_error == null) {
                                var expected_bits: u64 = 0;
                                for (0..51) |slot| {
                                    const bit = @as(u64, 1) << @as(u6, @intCast(slot));
                                    const doc = 80 + slot;
                                    if (source & bit != 0 and doc % 3 != 1 and values[doc] >= maximum / 2) {
                                        expected_bits |= bit;
                                        if (first_only) break;
                                    }
                                }
                                try std.testing.expectEqual(expected_bits, word_bits);
                            }
                        }
                    }
                }
            }
        }
        try std.testing.expectError(error.CorruptFile, owner.cursor(1));
    }
    try allocation_test_mod.checkAllFailures(a, struct {
        fn run(allocator: Allocator, directory_: *directory.Directory, presence: presence_mod.Reader) !void {
            const owner = try MappedOwner.open(allocator, directory_, "width-64", presence);
            defer owner.deinit(allocator);
            var cursor = try owner.cursor(2);
            try std.testing.expectEqual(std.math.maxInt(u64), try cursor.get(130));
        }
    }.run, .{ &dir, present });
    {
        var cancelled = std.atomic.Value(bool).init(true);
        var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 0 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.SearchCancelled, MappedOwner.open(a, &dir, "width-64", present));
        cancelled.store(false, .release);
        try std.testing.expectError(error.QueryTooComplex, MappedOwner.open(a, &dir, "width-64", present));
    }
    var bad_presence = present;
    bad_presence.num_docs -= 1;
    try std.testing.expectError(error.CorruptFile, MappedOwner.open(a, &dir, "width-64", bad_presence));
    bad_presence = present;
    bad_presence.fields = 2;
    try std.testing.expectError(error.CorruptFile, MappedOwner.open(a, &dir, "width-64", bad_presence));
    // Corruption in an earlier block is rejected before a cursor can skip it.
    image.items[26] = 65;
    try dir.writeSegmentFile("bad-width", directory.ext_column, image.items);
    try std.testing.expectError(error.CorruptFile, MappedOwner.open(a, &dir, "bad-width", present));
    image.items[26] = 64;
    std.mem.writeInt(u64, image.items[18..26], std.math.maxInt(u64), .little);
    try dir.writeSegmentFile("bad-addition", directory.ext_column, image.items);
    try std.testing.expectError(error.CorruptFile, MappedOwner.open(a, &dir, "bad-addition", present));
}

test "mapped scalar owner preserves empty columns and conservative saturated bounds" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var dir = try directory.Directory.create(a, std.testing.io, fixture.path());
    defer dir.close();
    try dir.ensureLayout();
    const cases = [_][]const u64{ &.{}, &.{ std.math.maxInt(u64) - 2, std.math.maxInt(u64) } };
    for (cases, 0..) |values, ordinal| {
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        try writeColumns(&image, a, @intCast(values.len), &.{.{ .field_id = 0, .values = values }});
        const id: []const u8 = if (ordinal == 0) "empty" else "saturated";
        try dir.writeSegmentFile(id, directory.ext_column, image.items);
        var bits = [_]u8{3};
        const bytes = bits[0 .. (values.len + 7) / 8];
        var presence_image: std.ArrayList(u8) = .empty;
        defer presence_image.deinit(a);
        try presence_mod.write(&presence_image, a, @intCast(values.len), &.{.{ .items = bytes, .capacity = bytes.len, .pointer_stability = .{} }});
        const present = try presence_mod.Reader.init(presence_image.items, @intCast(values.len), 1);
        const owner = try MappedOwner.open(a, &dir, id, present);
        defer owner.deinit(a);
        var cursor = try owner.cursor(0);
        if (values.len == 0) {
            try std.testing.expectError(error.CorruptFile, cursor.get(0));
            try std.testing.expectError(error.CorruptFile, cursor.bounds(0));
            try std.testing.expectEqual(@as(u32, 0), cursor.summary.?.present_count);
        } else {
            try std.testing.expectEqual(std.math.maxInt(u64), (try cursor.bounds(0)).?.maximum);
            for (values, 0..) |expected, doc| try std.testing.expectEqual(expected, try cursor.get(@intCast(doc)));
        }
    }
}

test "scalar block index bounds random access work and releases partial allocations" {
    const a = std.testing.allocator;
    var values: [1025]u64 = undefined;
    for (&values, 0..) |*value, i| value.* = switch ((i / column_block_len) % 4) {
        0 => 7,
        1 => (i % column_block_len) * 37 + 3,
        2 => if (i % 2 == 0) std.math.maxInt(u64) else 0,
        3 => std.math.maxInt(u64) - (i % column_block_len),
        else => unreachable,
    };
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try writeColumns(&image, a, values.len, &.{ .{ .field_id = 1, .values = &values }, .{ .field_id = 4, .values = &values } });
    const presence_bytes = try testAllPresent(a, values.len, 5);
    defer a.free(presence_bytes);
    const presence = try presence_mod.Reader.init(presence_bytes, values.len, 5);
    try allocation_test_mod.checkAllFailures(a, struct {
        fn run(allocator: Allocator, bytes: []const u8, present: presence_mod.Reader, expected: []const u64) !void {
            const raw = try ColumnReader.init(bytes);
            var indexed = try raw.withBlockIndexAndPresence(allocator, present);
            defer indexed.deinit(allocator);
            for ([_]u32{ 0, 127, 128, 255, 256, 383, 384, 511, 512, 1024 }) |doc| {
                try std.testing.expectEqual(expected[doc], try indexed.reader.getValue(0, doc));
                try std.testing.expectEqual(expected[doc], try indexed.reader.getValue(1, doc));
            }
        }
    }.run, .{ image.items, presence, &values });
    var indexed = try (try ColumnReader.init(image.items)).withBlockIndexAndPresence(a, presence);
    defer indexed.deinit(a);
    // One offset per 128 values rather than a decompressed value cache.
    try std.testing.expectEqual(@as(usize, 18), indexed.reader.block_offsets.len);
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = values.len * 10 };
    scope.enter();
    defer scope.leave();
    for (0..values.len) |i| {
        const doc = values.len - i - 1;
        try std.testing.expectEqual(values[doc], try indexed.reader.getValue(0, @intCast(doc)));
    }
    try std.testing.expect(scope.work.load(.monotonic) >= values.len);
    try std.testing.expect(scope.work.load(.monotonic) <= values.len * 10);
    try std.testing.expectError(error.CorruptFile, indexed.reader.getValue(0, values.len));
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, indexed.reader.getValue(0, 1024));
}

test "scalar block index decodes every encoded width and rejects corrupt skipped blocks" {
    const a = std.testing.allocator;
    var values: [131]u64 = undefined;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    const presence_bytes = try testAllPresent(a, values.len, 1);
    defer a.free(presence_bytes);
    const presence = try presence_mod.Reader.init(presence_bytes, values.len, 1);
    for (0..65) |width| {
        const maximum = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
        for (&values, 0..) |*value, i| value.* = switch (i % 3) {
            0 => 0,
            1 => maximum,
            else => maximum / 3,
        };
        image.clearRetainingCapacity();
        try writeColumns(&image, a, values.len, &.{.{ .field_id = 0, .values = &values }});
        var indexed = try (try ColumnReader.init(image.items)).withBlockIndexAndPresence(a, presence);
        defer indexed.deinit(a);
        for (values, 0..) |expected, doc| try std.testing.expectEqual(expected, try indexed.reader.getValue(0, @intCast(doc)));
        var cursor = try indexed.reader.cursor(0);
        for (values, 0..) |expected, doc| try std.testing.expectEqual(expected, try cursor.get(@intCast(doc)));
        for (0..values.len) |i| {
            const doc = values.len - 1 - i;
            try std.testing.expectEqual(values[doc], try cursor.get(@intCast(doc)));
        }
    }
    image.clearRetainingCapacity();
    @memset(&values, 1);
    values[1] = 2;
    try writeColumns(&image, a, values.len, &.{.{ .field_id = 0, .values = &values }});
    const original = try a.dupe(u8, image.items);
    defer a.free(original);
    // The final requested row is valid, but opening must reject corruption in an
    // earlier block before random reads are permitted to bypass that block.
    image.items[26] = 65;
    var raw = try ColumnReader.init(image.items);
    try std.testing.expectError(error.CorruptFile, raw.withBlockIndexAndPresence(a, presence));
    @memcpy(image.items, original);
    std.mem.writeInt(u64, image.items[18..26], std.math.maxInt(u64), .little);
    raw = try ColumnReader.init(image.items);
    try std.testing.expectError(error.CorruptFile, raw.withBlockIndexAndPresence(a, presence));
    @memcpy(image.items, original);
    image.items[26] = 0;
    raw = try ColumnReader.init(image.items);
    try std.testing.expectError(error.CorruptFile, raw.withBlockIndexAndPresence(a, presence));
}

fn testAllPresent(a: Allocator, num_docs: u32, fields: u16) ![]u8 {
    const byte_len = (@as(usize, num_docs) + 7) / 8;
    const ones = try a.alloc(u8, byte_len);
    defer a.free(ones);
    @memset(ones, 255);
    const lists = try a.alloc(std.ArrayList(u8), fields);
    defer a.free(lists);
    for (lists) |*l| l.* = .{ .items = ones, .capacity = ones.len, .pointer_stability = .{} };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try presence_mod.write(&out, a, num_docs, lists);
    return out.toOwnedSlice(a);
}

test "query owned column cursor preserves forward backward block access and corruption errors" {
    const gpa = std.testing.allocator;
    var values: [400]u64 = undefined;
    for (&values, 0..) |*v, i| v.* = @as(u64, i) * i * 13;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try writeColumns(&out, gpa, values.len, &.{.{ .field_id = 0, .values = &values }});
    const reader = try ColumnReader.init(out.items);
    var cursor = try reader.cursor(0);
    for (0..values.len) |i| try std.testing.expectEqual(values[i], try cursor.get(@intCast(i)));
    for ([_]u32{ 255, 0, 399, 128, 127, 256 }) |doc| try std.testing.expectEqual(values[doc], try cursor.get(doc));
    out.items[cursor.first + 8] = 65;
    var damaged = try reader.cursor(0);
    try std.testing.expectError(error.CorruptFile, damaged.get(0));
}

test "column roundtrip random" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(777);
    const rand = prng.random();
    // 3컬럼 × 1000값 (블록 경계 128 넘김), 극값 포함
    const n: u32 = 1000;
    var vals0: [n]u64 = undefined;
    for (&vals0) |*v| v.* = rand.int(u64);
    vals0[0] = 0;
    vals0[1] = std.math.maxInt(u64);
    var vals1: [n]u64 = undefined;
    for (&vals1) |*v| v.* = rand.intRangeAtMost(u64, 100, 105); // bitwidth 3
    var vals2: [n]u64 = undefined;
    for (&vals2) |*v| v.* = 7; // 상수 블록

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try writeColumns(&out, gpa, n, &.{
        .{ .field_id = 3, .values = &vals0 },
        .{ .field_id = 5, .values = &vals1 },
        .{ .field_id = 7, .values = &vals2 },
    });
    var r = try ColumnReader.init(out.items);
    try std.testing.expectEqual(@as(u16, 3), r.num_cols);
    try std.testing.expectEqual(@as(?u16, 1), try r.columnForField(5));
    try std.testing.expectEqual(@as(?u16, null), try r.columnForField(9));

    // Cursor 전수 검증
    for ([_][]const u64{ &vals0, &vals1, &vals2 }, 0..) |expected, col| {
        var cur = try r.cursor(@intCast(col));
        for (expected, 0..) |want, doc| try std.testing.expectEqual(want, try cur.get(@intCast(doc)));
    }
    // getValue 임의/경계 조회
    const check = [_]u32{ 0, 1, 127, 128, 129, 255, 256, 999 };
    for (check) |doc| {
        try std.testing.expectEqual(vals0[doc], try r.getValue(0, doc));
        try std.testing.expectEqual(vals1[doc], try r.getValue(1, doc));
    }
}

test "streaming numeric columns match codec across blocks and u64 extremes" {
    const gpa = std.testing.allocator;
    var a: [257]u64 = undefined;
    var b: [257]u64 = undefined;
    for (&a, &b, 0..) |*left, *right, i| {
        left.* = if (i % 3 == 0) 0 else std.math.maxInt(u64) - i;
        right.* = @intCast(i * i);
    }
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(gpa);
    try writeColumns(&expected, gpa, 257, &.{ .{ .field_id = 2, .values = &a }, .{ .field_id = 7, .values = &b } });
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(gpa);
    var list = ListSink{ .list = &actual, .gpa = gpa };
    var sink = list.sink();
    var bounded_memory: [4096]u8 = undefined;
    var bounded = std.heap.FixedBufferAllocator.init(&bounded_memory);
    var stream = try ColumnStreamWriter.init(&sink, bounded.allocator(), 257, 2);
    defer stream.deinit();
    try stream.startField(2);
    try std.testing.expectError(error.CorruptFile, stream.finish());
    for (a) |value| try stream.append(value);
    try stream.startField(7);
    for (b) |value| try stream.append(value);
    try stream.finish();
    try std.testing.expectEqualSlices(u8, expected.items, actual.items);
    try std.testing.expectError(error.CorruptFile, stream.finish());
    const reader = try ColumnReader.init(actual.items);
    var cursor = try reader.cursor(1);
    for (b, 0..) |value, doc| try std.testing.expectEqual(value, try cursor.get(@intCast(doc)));
}

test "failed posting and numeric cursors cannot resume with partially decoded values" {
    const gpa = std.testing.allocator;
    var postings: std.ArrayList(u8) = .empty;
    defer postings.deinit(gpa);
    var posting_positions: std.ArrayList(u8) = .empty;
    defer posting_positions.deinit(gpa);
    const offset = try appendPostings(&postings, &posting_positions, gpa, &.{ 0, 2 }, &.{ 1, 1 }, &.{}, false);
    // The second compact row ends in an unterminated varint, after one row
    // has already been decoded. That partial buffer must never become visible.
    postings.items[postings.items.len - 1] = 0x80;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var iterator = try PostingsIterator.init(arena.allocator(), postings.items, posting_positions.items, offset, false);
    try std.testing.expectError(error.CorruptFile, iterator.nextDoc());
    try std.testing.expectError(error.CorruptFile, iterator.nextDoc());
    try std.testing.expectError(error.CorruptFile, iterator.advance(0));
    try std.testing.expectError(error.CorruptFile, iterator.positions());
    var columns: std.ArrayList(u8) = .empty;
    defer columns.deinit(gpa);
    try writeColumns(&columns, gpa, 2, &.{.{ .field_id = 0, .values = &.{ 1, 2 } }});
    columns.items[26] = 65;
    const reader = try ColumnReader.init(columns.items);
    var cursor = try reader.cursor(0);
    try std.testing.expectError(error.CorruptFile, cursor.get(0));
    try std.testing.expectError(error.CorruptFile, cursor.get(0));
    try std.testing.expectError(error.CorruptFile, cursor.get(1));
}

test "numeric stream encoder remains failed after a partial block write error" {
    var rejecting: RejectingSink = .{};
    var sink = Sink{ .ctx = &rejecting, .writeFn = RejectingSink.write };
    var writer = try ColumnStreamWriter.init(&sink, std.testing.allocator, 256, 1);
    defer writer.deinit();
    try writer.startField(0);
    for (0..127) |value| try writer.append(value);
    rejecting.fail = true;
    try std.testing.expectError(error.WriteFailed, writer.append(127));
    rejecting.fail = false;
    try std.testing.expectError(error.CorruptFile, writer.append(128));
    try std.testing.expectError(error.CorruptFile, writer.finish());
}

test "column headers and posting block spans reject contradictory layouts" {
    const gpa = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try writeColumns(&bytes, gpa, 2, &.{.{ .field_id = 0, .values = &.{ 1, 2 } }});
    const valid = try gpa.dupe(u8, bytes.items);
    defer gpa.free(valid);
    // Header claims no blocks, though two values and an actual block exist.
    std.mem.writeInt(u32, bytes.items[14..18], 0, .little);
    try std.testing.expectError(error.CorruptFile, ColumnReader.init(bytes.items));
    @memcpy(bytes.items, valid);
    const footer: usize = @intCast(getU64(bytes.items, bytes.items.len - 8));
    std.mem.writeInt(u64, bytes.items[footer + 2 ..][0..8], 7, .little);
    try std.testing.expectError(error.CorruptFile, ColumnReader.init(bytes.items));
    bytes.clearRetainingCapacity();
    var list = ListSink{ .gpa = gpa, .list = &bytes };
    var sink = list.sink();
    var pos_bytes: std.ArrayList(u8) = .empty;
    defer pos_bytes.deinit(gpa);
    var pos_list = ListSink{ .gpa = gpa, .list = &pos_bytes };
    var pos_sink = pos_list.sink();
    // Long lists still use the existing skip/encoded representation.
    var posting_docs: [128]u32 = undefined;
    const posting_freqs: [128]u32 = @splat(1);
    const posting_positions: [128]u32 = @splat(0);
    for (&posting_docs, 0..) |*doc, i| doc.* = @intCast(i);
    const offset = try writePostings(&sink, &pos_sink, gpa, &posting_docs, &posting_freqs, &posting_positions, true, null);
    const base: usize = @intCast(offset);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    // Corrupt block 0 offset beyond available block span.
    const original = getU64(bytes.items, base + 16 + 12);
    std.mem.writeInt(u64, bytes.items[base + 16 + 12 ..][0..8], bytes.items.len, .little);
    var iterator = try PostingsIterator.init(arena.allocator(), bytes.items, pos_bytes.items, offset, true);
    try std.testing.expectError(error.CorruptFile, iterator.nextDoc());
    std.mem.writeInt(u64, bytes.items[base + 16 + 12 ..][0..8], original, .little);
    iterator = try PostingsIterator.init(arena.allocator(), bytes.items, pos_bytes.items, offset, true);
    iterator.doc_limit = 1;
    try std.testing.expectError(error.CorruptFile, iterator.nextDoc());
}

test "column word groups match independent bits all widths tails overflow and truncation" {
    const a = std.testing.allocator;
    for (1..65) |width| {
        for ([_]usize{ 0, 1, 7, 8, 9, 15, 16, 127, 128 }) |n| {
            var image: std.ArrayList(u8) = .empty;
            defer image.deinit(a);
            const mask: u64 = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
            const minimum: u64 = if (width == 64) 0 else 13;
            try putU64(&image, a, minimum);
            try image.append(a, @intCast(width));
            try image.appendNTimes(a, 0, (n * width + 7) / 8);
            var expected: [128]u64 = undefined;
            for (expected[0..n], 0..) |*value, i| {
                const relative: u64 = if (i % 3 == 0) mask else (@as(u64, @intCast(i)) *% 0x9e3779b97f4a7c15) & mask;
                value.* = minimum + relative;
                for (0..width) |bit| {
                    const index = i * width + bit;
                    if ((relative >> @intCast(bit)) & 1 != 0) image.items[9 + index / 8] |= @as(u8, 1) << @intCast(index % 8);
                }
            }
            var decoded: [128]u64 = undefined;
            try std.testing.expectEqual(image.items.len, try unpackColumnBlock(image.items, 0, n, &decoded));
            try std.testing.expectEqualSlices(u64, expected[0..n], decoded[0..n]);
            for (expected[0..n], 0..) |value, ordinal| try std.testing.expectEqual(value, try columnValue(image.items, n, ordinal));
            for (0..image.items.len) |cut| try std.testing.expectError(error.CorruptFile, unpackColumnBlock(image.items[0..cut], 0, n, &decoded));
        }
    }
    var overflow = @as([10]u8, @splat(255));
    overflow[8] = 1;
    var output: [8]u64 = undefined;
    try std.testing.expectError(error.CorruptFile, unpackColumnBlock(&overflow, 0, 8, &output));
    try std.testing.expectError(error.CorruptFile, unpackColumnBlock(&overflow, 0, 1, &output));
    overflow[8] = 65;
    try std.testing.expectError(error.CorruptFile, unpackColumnBlock(&overflow, 0, 1, &output));

    // A single overflowing lane must reject the group, even when every other
    // lane decodes to the valid maximum value. Pack independently, bit by bit.
    for (1..65) |width| {
        for (0..8) |lane| {
            var image: std.ArrayList(u8) = .empty;
            defer image.deinit(a);
            try putU64(&image, a, std.math.maxInt(u64));
            try image.append(a, @intCast(width));
            try image.appendNTimes(a, 0, width);
            const bit = lane * width;
            image.items[9 + bit / 8] |= @as(u8, 1) << @intCast(bit % 8);
            try std.testing.expectError(error.CorruptFile, unpackColumnBlock(image.items, 0, 8, &output));
            try std.testing.expectError(error.CorruptFile, columnValue(image.items, 8, lane));
        }
    }
}

test "indexed column cursor borrows validated block offsets for sparse bidirectional access" {
    const a = std.testing.allocator;
    var values: [4099]u64 = undefined;
    for (&values, 0..) |*value, i| value.* = if (i % 2 == 0) std.math.maxInt(u64) - i else i * 65537;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try writeColumns(&image, a, values.len, &.{ .{ .field_id = 1, .values = &values }, .{ .field_id = 7, .values = &values } });
    const presence_bytes = try testAllPresent(a, values.len, 8);
    defer a.free(presence_bytes);
    const presence = try presence_mod.Reader.init(presence_bytes, values.len, 8);
    var indexed = try (try ColumnReader.init(image.items)).withBlockIndexAndPresence(a, presence);
    defer indexed.deinit(a);
    for ([_]u16{ 0, 1 }) |col| {
        var cursor = try indexed.reader.cursor(col);
        const offsets = indexed.reader.block_offsets[indexed.reader.block_starts[col]..indexed.reader.block_starts[col + 1]];
        try std.testing.expectEqual(offsets.ptr, cursor.block_offsets.ptr);
        try std.testing.expectEqual(@as(usize, 33), cursor.block_offsets.len);
        for ([_]u32{ 4098, 0, 4097, 127, 128, 129, 4096, 1024, 255, 256, 4095, 0 }) |doc| {
            try std.testing.expectEqual(values[doc], try cursor.get(doc));
            try std.testing.expectEqual(doc / column_block_len * column_block_len, cursor.block_start);
        }
        // The cursor validates its selected block boundary and stays poisoned.
        var bad_offsets = try a.dupe(usize, offsets);
        defer a.free(bad_offsets);
        var broken = try indexed.reader.cursor(col);
        broken.block_offsets = bad_offsets;
        bad_offsets[32] += 1;
        try std.testing.expectError(error.CorruptFile, broken.get(4095));
        try std.testing.expectError(error.CorruptFile, broken.get(0));
    }
}

test "scalar presence summaries own exact extrema and clean up failed opens" {
    const a = std.testing.allocator;
    var values: [257]u64 = undefined;
    for (&values, 0..) |*value, doc| value.* = 10 + (doc * 13) % 101;
    values[0] = 0;
    values[256] = std.math.maxInt(u64);
    var bits = @as([33]u8, @splat(255));
    bits[0] &= 254;
    bits[32] = 254; // Last row missing; padding ones are not documents.
    var absent = @as([33]u8, @splat(0));
    absent[32] = 254;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try writeColumns(&image, a, values.len, &.{ .{ .field_id = 0, .values = &values }, .{ .field_id = 1, .values = &values } });
    var presence_image: std.ArrayList(u8) = .empty;
    defer presence_image.deinit(a);
    try presence_mod.write(&presence_image, a, values.len, &.{ .{ .items = &bits, .capacity = bits.len, .pointer_stability = .{} }, .{ .items = &absent, .capacity = absent.len, .pointer_stability = .{} } });
    const presence = try presence_mod.Reader.init(presence_image.items, values.len, 2);
    const raw = try ColumnReader.init(image.items);
    var minimum: u64 = std.math.maxInt(u64);
    var maximum: u64 = 0;
    for (values[1..256]) |value| {
        minimum = @min(minimum, value);
        maximum = @max(maximum, value);
    }
    try allocation_test_mod.checkAllFailures(a, struct {
        fn run(allocator: Allocator, reader: ColumnReader, present: presence_mod.Reader, lo: u64, hi: u64) !void {
            var indexed = try reader.withBlockIndexAndPresence(allocator, present);
            defer indexed.deinit(allocator);
            const summary = (try indexed.reader.cursor(0)).summary.?;
            try std.testing.expectEqual(lo, summary.minimum);
            try std.testing.expectEqual(hi, summary.maximum);
            try std.testing.expectEqual(@as(u32, 255), summary.present_count);
            try std.testing.expectEqual(@as(u32, 0), indexed.reader.summaries[1].present_count);
        }
    }.run, .{ raw, presence, minimum, maximum });
    try std.testing.expect((try raw.cursor(0)).summary == null);

    // Decode and reduction each charge every physical row, including missing
    // rows. Exact boundary and all earlier allocation failures unwind owners.
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = values.len * 4 };
    scope.enter();
    defer scope.leave();
    var indexed = try raw.withBlockIndexAndPresence(a, presence);
    indexed.deinit(a);
    try std.testing.expectEqual(values.len * 4, scope.work.load(.monotonic));
    scope.work.store(0, .monotonic);
    scope.max_work -= 1;
    try std.testing.expectError(error.QueryTooComplex, raw.withBlockIndexAndPresence(a, presence));
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, raw.withBlockIndexAndPresence(a, presence));
    cancelled.store(false, .release);
    scope.max_work = std.math.maxInt(usize);
    // Invalid persisted field/count must be rejected before presence slicing.
    var bad_presence = presence;
    bad_presence.fields = 1;
    try std.testing.expectError(error.CorruptFile, raw.withBlockIndexAndPresence(a, bad_presence));
    bad_presence = presence;
    bad_presence.num_docs -= 1;
    try std.testing.expectError(error.CorruptFile, raw.withBlockIndexAndPresence(a, bad_presence));
}
