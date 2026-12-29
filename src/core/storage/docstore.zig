//! Stored-field block codec, owned decoded cache and original-field copies.
const allocation_test_mod = @import("../testing/allocations.zig");
const varint = @import("varint.zig");
const io = @import("io.zig");
const lz4 = @import("lz4.zig");

const lz4_min_match = lz4.lz4_min_match;
const compressionBound = lz4.compressionBound;
const lz4Compress = lz4.lz4Compress;
const lz4Decompress = lz4.lz4Decompress;

const std = @import("std");
const Allocator = std.mem.Allocator;

const Error = io.Error;
const Sink = io.Sink;
const ListSink = io.ListSink;
const writeHeader = io.writeHeader;
const verifyHeader = io.verifyHeader;
const putU16 = io.putU16;
const getU16 = io.getU16;
const getU32 = io.getU32;
const getU64 = io.getU64;
const format_version = io.format_version;
pub const magic_store: u32 = 0x57535452;

// ---------------------------------------------------------------------------
// docstore (.store)
//   [header]
//   블록: [comp_len u32][uncomp_len u32][LZ4 데이터] (최대 16KiB/64문서)
//   16KiB를 넘는 단일 문서는 독립 블록으로 저장한다.
//   블록 내 레코드: [num_fields u16][field_id u16][len vbyte][bytes] ×
//   푸터: [num_blocks u32][num_docs u32]
//         [first_doc u32, block_offset u64] × num_blocks [footer_offset u64]
// ---------------------------------------------------------------------------

pub const store_block_bytes: usize = 16 * 1024;
/// Maximum documents in a block, not a document-to-block divisor.
pub const store_block_docs: u32 = 64;

const BlockIndex = struct { first_doc: u32, offset: u64 };
const block_index_bytes: usize = 12;

pub const StoredField = struct {
    field_id: u16,
    value: []const u8,
};

pub fn recordSize(fields: []const StoredField) Error!usize {
    if (fields.len > std.math.maxInt(u16)) return error.CorruptFile;
    var record_bytes: usize = 2;
    for (fields) |field| {
        if (field.value.len > std.math.maxInt(u32)) return error.CorruptFile;
        // Exact serialized size determines the boundary before adding the
        // document. Zero still has a one-byte canonical varint.
        const bits: u32 = 32 - @clz(@as(u32, @intCast(field.value.len)) | 1);
        const length_bytes: usize = (bits + 6) / 7;
        record_bytes = std.math.add(usize, record_bytes, 2 + length_bytes) catch return error.CorruptFile;
        record_bytes = std.math.add(usize, record_bytes, field.value.len) catch return error.CorruptFile;
    }
    if (record_bytes > std.math.maxInt(u32)) return error.CorruptFile;
    return record_bytes;
}

/// Owns staging buffers and borrows the sink until deinit. After an error that
/// changes output, discard the sink and deinit; partial writes are not retryable.
pub const DocStoreWriter = struct {
    gpa: Allocator,
    sink: Sink,
    cur_block: std.ArrayList(u8) = .empty,
    cur_block_docs: u32 = 0,
    total_docs: u32 = 0,
    blocks: std.ArrayList(BlockIndex) = .empty,
    comp_buf: []u8 = &.{},
    finished: bool = false,

    pub fn init(gpa: Allocator, sk: Sink) Error!DocStoreWriter {
        var w = DocStoreWriter{ .gpa = gpa, .sink = sk };
        try w.writeHeader();
        return w;
    }

    fn writeHeader(self: *DocStoreWriter) Error!void {
        var b: [6]u8 = undefined;
        std.mem.writeInt(u32, b[0..4], magic_store, .little);
        std.mem.writeInt(u16, b[4..6], format_version, .little);
        try self.sink.bytes(&b);
    }

    pub fn deinit(self: *DocStoreWriter) void {
        if (self.comp_buf.len > 0) self.gpa.free(self.comp_buf);
        self.cur_block.deinit(self.gpa);
        self.blocks.deinit(self.gpa);
    }

    pub fn addDoc(self: *DocStoreWriter, fields: []const StoredField) Error!void {
        if (self.finished or fields.len > std.math.maxInt(u16) or self.total_docs == std.math.maxInt(u32)) return error.CorruptFile;
        const record_bytes = try recordSize(fields);
        if (self.cur_block_docs != 0 and (self.cur_block.items.len >= store_block_bytes or record_bytes > store_block_bytes - self.cur_block.items.len)) try self.compressBlock();
        try self.cur_block.ensureUnusedCapacity(self.gpa, record_bytes);
        try putU16(&self.cur_block, self.gpa, @intCast(fields.len));
        for (fields) |f| {
            try putU16(&self.cur_block, self.gpa, f.field_id);
            try varint.appendU32(&self.cur_block, self.gpa, @intCast(f.value.len));
            try self.cur_block.appendSlice(self.gpa, f.value);
        }
        self.cur_block_docs += 1;
        self.total_docs += 1;
        if (self.cur_block_docs == store_block_docs or self.cur_block.items.len >= store_block_bytes) try self.compressBlock();
    }

    fn compressBlock(self: *DocStoreWriter) Error!void {
        if (self.cur_block_docs == 0) return;
        const offset = self.sink.pos;
        try self.blocks.append(self.gpa, .{ .first_doc = self.total_docs - self.cur_block_docs, .offset = offset });

        // LZ4 블록 — 최악의 경우 원본 + 원본/255 + 16
        const src = self.cur_block.items;
        const worst = try compressionBound(src.len);
        if (self.comp_buf.len < worst) {
            self.comp_buf = self.gpa.realloc(self.comp_buf, worst) catch return error.OutOfMemory;
        }
        const r = lz4Compress(src, self.comp_buf[0..worst]);
        if (r.written > std.math.maxInt(u32)) return error.CorruptFile;
        try self.sink.u32v(@intCast(r.written));
        try self.sink.u32v(@intCast(src.len));
        try self.sink.bytes(self.comp_buf[0..r.written]);
        self.cur_block.clearRetainingCapacity();
        self.cur_block_docs = 0;
    }

    /// 압축된 블록을 그대로 복사 (머지 — 삭제가 없는 블록의 재압축 회피).
    /// bytes = [comp_len u32][uncomp_len u32][압축 데이터]. doc_count = 블록 문서 수.
    /// 블록 내 레코드 순서가 곧 문서 순서이므로 재번호링과 무관하게 정확하다.
    pub fn rawBlock(self: *DocStoreWriter, bytes: []const u8, doc_count: u32) Error!void {
        if (self.finished) return error.CorruptFile;
        if (doc_count == 0 or doc_count > store_block_docs or self.cur_block_docs != 0 or bytes.len < 8 or getU32(bytes, 0) != bytes.len - 8) return error.CorruptFile;
        const decoded = getU32(bytes, 4);
        if (decoded < 2 * doc_count or (decoded > store_block_bytes and doc_count != 1)) return error.CorruptFile;
        const next_docs = std.math.add(u32, self.total_docs, doc_count) catch return error.CorruptFile;
        const offset = self.sink.pos;
        try self.blocks.append(self.gpa, .{ .first_doc = self.total_docs, .offset = offset });
        try self.sink.bytes(bytes);
        self.total_docs = next_docs;
    }

    pub fn finish(self: *DocStoreWriter) Error!void {
        if (self.finished) return error.CorruptFile;
        try self.compressBlock();
        const footer_offset = self.sink.pos;
        try self.sink.u32v(@intCast(self.blocks.items.len));
        try self.sink.u32v(self.total_docs);
        for (self.blocks.items) |block| {
            try self.sink.u32v(block.first_doc);
            try self.sink.u64v(block.offset);
        }
        try self.sink.u64v(footer_offset);
        self.finished = true;
    }
};

pub const DocStoreReader = struct {
    pub fn openHeapBytes(docs: u32) usize {
        const words = @as(usize, docs / 64) + @intFromBool(docs % 64 != 0);
        return words * (@sizeOf(u64) + @sizeOf(u32));
    }
    pub const BlockInfo = struct {
        first_doc: u32,
        end_doc: u32,
        byte_offset: u64,
    };
    const CacheEntry = struct {
        /// bytes is the validated prefix; capacity owns the full allocation.
        bytes: []u8,
        capacity: usize,
        offsets: [store_block_docs]u32,
        docs: u32,
        previous: ?u32 = null,
        next: ?u32 = null,
    };
    const PagedFile = struct {
        io: std.Io,
        file: std.Io.File,
        size: u64,
    };
    image: []const u8,
    footer_bytes: []const u8 = &.{},
    footer_owned: ?[]u8 = null,
    paged: ?PagedFile = null,
    num_blocks: u32,
    num_docs: u32,
    footer_off: u64,
    /// Immutable address index built with the footer proof. Each u64 describes
    /// block starts in 64 document IDs; prefix counts starts before that word.
    /// This word width is independent of the maximum documents in a block.
    block_starts: []const u64,
    block_ranks: []const u32,
    cache_gpa: Allocator,
    /// Zero retains one working block for sequential merge/integrity readers.
    /// IndexReader divides a bounded decoded-byte allowance among its segments.
    cache_limit_bytes: usize = 0,
    cache: std.AutoHashMapUnmanaged(u32, CacheEntry) = .empty,
    cache_head: ?u32 = null,
    cache_tail: ?u32 = null,
    /// Live allocation capacities plus the optional private spare capacity.
    cache_bytes: usize = 0,
    spare_bytes: []u8 = &.{},
    cache_hits: u64 = 0,
    cache_misses: u64 = 0,
    decoded_bytes: u64 = 0,
    cached_block: u32 = std.math.maxInt(u32),
    /// Alias of the most recent LRU entry, or an owned oversized/working block.
    cached_bytes: []u8 = &.{},
    cached_capacity: usize = 0,
    cached_owned: bool = true,
    cached_offsets: [store_block_docs]u32 = undefined,
    cached_docs: u32 = 0,
    cached_first_doc: u32 = 0,

    fn initFromFooter(
        gpa: Allocator,
        image: []const u8,
        footer_bytes: []const u8,
        footer_owned: ?[]u8,
        paged: ?PagedFile,
        footer_off: u64,
    ) Error!DocStoreReader {
        if (footer_bytes.len < 16) return error.CorruptFile;
        const num_blocks = getU32(footer_bytes, 0);
        const num_docs = getU32(footer_bytes, 4);
        const index_bytes = footer_bytes.len - 16;
        if (index_bytes % block_index_bytes != 0 or index_bytes / block_index_bytes != num_blocks) return error.CorruptFile;
        if ((num_blocks == 0) != (num_docs == 0) or (num_blocks == 0 and footer_off != 6)) return error.CorruptFile;
        if (@as(u64, num_docs) > @as(u64, num_blocks) * store_block_docs) return error.CorruptFile;
        const rank_words = @as(usize, num_docs / 64) + @intFromBool(num_docs % 64 != 0);
        _ = std.math.mul(usize, rank_words, @sizeOf(u64)) catch return error.CorruptFile;
        const block_starts: []u64 = if (rank_words == 0) &.{} else gpa.alloc(u64, rank_words) catch return error.OutOfMemory;
        errdefer gpa.free(block_starts);
        const block_ranks: []u32 = if (rank_words == 0) &.{} else gpa.alloc(u32, rank_words) catch return error.OutOfMemory;
        errdefer gpa.free(block_ranks);
        @memset(block_starts, 0);
        var ranked_words: usize = 0;
        for (0..num_blocks) |i| {
            const at = 8 + i * block_index_bytes;
            const first_doc = getU32(footer_bytes, at);
            const end_doc = if (i + 1 < num_blocks) getU32(footer_bytes, at + block_index_bytes) else num_docs;
            if ((i == 0 and first_doc != 0) or first_doc >= end_doc or end_doc > num_docs or end_doc - first_doc > store_block_docs) return error.CorruptFile;
            const start = getU64(footer_bytes, at + 4);
            const end = if (i + 1 < num_blocks) getU64(footer_bytes, at + block_index_bytes + 4) else footer_off;
            if (start < 6 or end > footer_off or start > end or end - start < 8) return error.CorruptFile;
            if (i == 0 and start != 6) return error.CorruptFile;
            const word = first_doc / 64;
            while (ranked_words <= word) : (ranked_words += 1) block_ranks[ranked_words] = @intCast(i);
            block_starts[word] |= @as(u64, 1) << @as(u6, @intCast(first_doc % 64));
        }
        while (ranked_words < rank_words) : (ranked_words += 1) block_ranks[ranked_words] = num_blocks;
        return .{
            .image = image,
            .footer_bytes = footer_bytes,
            .footer_owned = footer_owned,
            .paged = paged,
            .num_blocks = num_blocks,
            .num_docs = num_docs,
            .footer_off = footer_off,
            .block_starts = block_starts,
            .block_ranks = block_ranks,
            .cache_gpa = gpa,
        };
    }

    pub fn init(gpa: Allocator, image: []const u8) Error!DocStoreReader {
        _ = try verifyHeader(image, magic_store);
        if (image.len < 22) return error.CorruptFile;
        const footer_off = std.math.cast(usize, getU64(image, image.len - 8)) orelse return error.CorruptFile;
        if (footer_off < 6 or footer_off > image.len - 16) return error.CorruptFile;
        return initFromFooter(gpa, image, image[footer_off..], null, null, footer_off);
    }

    /// Initialize a block-paged reader directly over an open positional file
    /// without memory-mapping the whole `.store` image. Takes ownership of `file`
    /// only on success; caller closes `file` on error.
    pub fn initFromFile(gpa: Allocator, io_handle: std.Io, file: std.Io.File, size: u64) Error!DocStoreReader {
        if (size < 22) return error.CorruptFile;
        var hdr: [6]u8 = undefined;
        if ((file.readPositionalAll(io_handle, &hdr, 0) catch return error.CorruptFile) != hdr.len) return error.CorruptFile;
        _ = try verifyHeader(&hdr, magic_store);
        var tail: [8]u8 = undefined;
        if ((file.readPositionalAll(io_handle, &tail, size - 8) catch return error.CorruptFile) != tail.len) return error.CorruptFile;
        const footer_off = std.mem.readInt(u64, &tail, .little);
        if (footer_off < 6 or footer_off > size - 16) return error.CorruptFile;
        const footer_len_u64 = size - footer_off;
        var footer_hdr: [8]u8 = undefined;
        if ((file.readPositionalAll(io_handle, &footer_hdr, footer_off) catch return error.CorruptFile) != footer_hdr.len) return error.CorruptFile;
        const num_blocks = std.mem.readInt(u32, footer_hdr[0..4], .little);
        const num_docs = std.mem.readInt(u32, footer_hdr[4..8], .little);
        const expected_footer_len: u64 = 16 + @as(u64, num_blocks) * block_index_bytes;
        if (footer_len_u64 != expected_footer_len) return error.CorruptFile;
        if ((num_blocks == 0) != (num_docs == 0) or (num_blocks == 0 and footer_off != 6)) return error.CorruptFile;
        if (@as(u64, num_blocks) * 8 > footer_off - 6) return error.CorruptFile;
        if (@as(u64, num_docs) > @as(u64, num_blocks) * store_block_docs) return error.CorruptFile;
        const footer_len = std.math.cast(usize, footer_len_u64) orelse return error.CorruptFile;
        const footer_owned = gpa.alloc(u8, footer_len) catch return error.OutOfMemory;
        errdefer gpa.free(footer_owned);
        if ((file.readPositionalAll(io_handle, footer_owned, footer_off) catch return error.CorruptFile) != footer_len) return error.CorruptFile;
        return initFromFooter(gpa, &.{}, footer_owned, footer_owned, .{ .io = io_handle, .file = file, .size = size }, footer_off);
    }

    pub fn deinit(self: *DocStoreReader) void {
        if (self.cached_owned and self.cached_bytes.len > 0) self.cache_gpa.free(self.cached_bytes.ptr[0..self.cached_capacity]);
        var entries = self.cache.valueIterator();
        while (entries.next()) |entry| self.cache_gpa.free(entry.bytes.ptr[0..entry.capacity]);
        self.cache_gpa.free(self.spare_bytes);
        self.spare_bytes = &.{};
        self.cache.deinit(self.cache_gpa);
        self.cache_gpa.free(self.block_starts);
        self.cache_gpa.free(self.block_ranks);
        if (self.footer_owned) |fb| self.cache_gpa.free(fb);
        if (self.paged) |p| p.file.close(p.io);
        self.footer_owned = null;
        self.footer_bytes = &.{};
        self.paged = null;
        self.block_starts = &.{};
        self.block_ranks = &.{};
        self.cache = .empty;
        self.cached_bytes = &.{};
        self.cached_capacity = 0;
        self.cached_block = std.math.maxInt(u32);
        self.cached_owned = true;
        self.cache_head = null;
        self.cache_tail = null;
        self.cache_bytes = 0;
    }

    fn blockOffset(self: *const DocStoreReader, block: u32) Error!u64 {
        return (try self.blockInfo(block)).byte_offset;
    }

    /// Validated immutable block boundaries, shared by random access and merge.
    pub fn blockInfo(self: *const DocStoreReader, block: u32) Error!BlockInfo {
        if (block >= self.num_blocks) return error.CorruptFile;
        const at = 8 + @as(usize, block) * block_index_bytes;
        const first = getU32(self.footer_bytes, at);
        const end = if (block + 1 < self.num_blocks) getU32(self.footer_bytes, at + block_index_bytes) else self.num_docs;
        if (first >= end or end > self.num_docs or end - first > store_block_docs) return error.CorruptFile;
        return .{ .first_doc = first, .end_doc = end, .byte_offset = getU64(self.footer_bytes, at + 4) };
    }

    /// Return the raw on-disk `[comp_len][uncomp_len][compressed]` frame for `block`
    /// (zero-copy borrow when slice-backed; allocated in `a` when file-paged).
    pub fn readRawBlock(self: *const DocStoreReader, a: Allocator, block: u32) Error!struct { bytes: []const u8, owned: bool } {
        const info = try self.blockInfo(block);
        const next_off = if (block + 1 < self.num_blocks)
            getU64(self.footer_bytes, 8 + @as(usize, block + 1) * block_index_bytes + 4)
        else
            self.footer_off;
        if (next_off < info.byte_offset + 8) return error.CorruptFile;
        if (self.paged) |p| {
            var hdr: [8]u8 = undefined;
            if ((p.file.readPositionalAll(p.io, &hdr, info.byte_offset) catch return error.CorruptFile) != 8) return error.CorruptFile;
            const comp_len = std.mem.readInt(u32, hdr[0..4], .little);
            if (comp_len != next_off - info.byte_offset - 8) return error.CorruptFile;
            const frame_len = std.math.add(usize, 8, comp_len) catch return error.CorruptFile;
            const buf = a.alloc(u8, frame_len) catch return error.OutOfMemory;
            errdefer a.free(buf);
            @memcpy(buf[0..8], &hdr);
            if ((p.file.readPositionalAll(p.io, buf[8..], info.byte_offset + 8) catch return error.CorruptFile) != comp_len) return error.CorruptFile;
            return .{ .bytes = buf, .owned = true };
        }
        const off = std.math.cast(usize, info.byte_offset) orelse return error.CorruptFile;
        if (off > self.image.len or self.image.len - off < 8) return error.CorruptFile;
        const comp_len = getU32(self.image, off);
        if (comp_len != next_off - info.byte_offset - 8 or comp_len > self.image.len - off - 8) return error.CorruptFile;
        return .{ .bytes = self.image[off .. off + 8 + comp_len], .owned = false };
    }

    fn blockForDoc(self: *const DocStoreReader, doc_id: u32) Error!u32 {
        if (doc_id >= self.num_docs) return error.CorruptFile;
        if (self.cached_block != std.math.maxInt(u32) and doc_id >= self.cached_first_doc and doc_id - self.cached_first_doc < self.cached_docs) return self.cached_block;
        const word = doc_id / 64;
        const bit: u6 = @intCast(doc_id % 64);
        const through_doc = @as(u64, std.math.maxInt(u64)) >> (63 - bit);
        // init proved coverage from document zero and completely initialized
        // these arrays. Even a word with no starts inherits a nonzero rank.
        return self.block_ranks[word] + @as(u32, @popCount(self.block_starts[word] & through_doc)) - 1;
    }

    fn touch(self: *DocStoreReader, block: u32) void {
        if (self.cache_head == block) return;
        const entry = self.cache.get(block).?;
        if (entry.previous) |previous| self.cache.getPtr(previous).?.next = entry.next;
        if (entry.next) |next| self.cache.getPtr(next).?.previous = entry.previous;
        if (self.cache_tail == block) self.cache_tail = entry.previous;
        self.cache.getPtr(block).?.previous = null;
        self.cache.getPtr(block).?.next = self.cache_head;
        if (self.cache_head) |head| self.cache.getPtr(head).?.previous = block;
        self.cache_head = block;
    }

    fn releaseSpare(self: *DocStoreReader) void {
        self.cache_bytes -= self.spare_bytes.len;
        self.cache_gpa.free(self.spare_bytes);
        self.spare_bytes = &.{};
    }

    /// Only an already-required eviction can supply a spare. Never retire an
    /// extra live entry just to retain private scratch capacity.
    fn evict(self: *DocStoreReader, incoming_capacity: usize, allow_spare: bool) void {
        const block = self.cache_tail.?;
        const entry = self.cache.get(block).?;
        if (entry.previous) |previous| self.cache.getPtr(previous).?.next = null else self.cache_head = null;
        self.cache_tail = entry.previous;
        self.cache_bytes -= entry.capacity;
        if (!self.cached_owned and self.cached_block == block) {
            self.cached_bytes = &.{};
            self.cached_capacity = 0;
            self.cached_block = std.math.maxInt(u32);
        }
        _ = self.cache.remove(block);
        if (allow_spare and self.spare_bytes.len == 0 and entry.capacity <= store_block_bytes and
            self.cache_bytes <= self.cache_limit_bytes - incoming_capacity and
            entry.capacity <= self.cache_limit_bytes - incoming_capacity - self.cache_bytes)
        {
            self.spare_bytes = entry.bytes.ptr[0..entry.capacity];
            self.cache_bytes += entry.capacity;
        } else self.cache_gpa.free(entry.bytes.ptr[0..entry.capacity]);
    }

    /// Validate record boundaries once per decode; random access then needs no
    /// scan through the preceding documents in the same compressed block.
    fn indexBlock(bytes: []const u8, offsets: *[store_block_docs]u32) Error!u32 {
        var off: usize = 0;
        var docs: u32 = 0;
        while (off < bytes.len) {
            if (docs == store_block_docs or bytes.len - off < 2) return error.CorruptFile;
            offsets[docs] = @intCast(off);
            docs += 1;
            const fields = getU16(bytes, off);
            off += 2;
            if (fields > (bytes.len - off) / 3) return error.CorruptFile;
            for (0..fields) |_| {
                if (bytes.len - off < 3) return error.CorruptFile;
                off += 2;
                var cur = varint.Cursor.init(bytes[off..]);
                const len = cur.readU32() catch return error.CorruptFile;
                off += cur.pos;
                if (len > bytes.len - off) return error.CorruptFile;
                off += len;
            }
        }
        if (docs == 0) return error.CorruptFile;
        return docs;
    }

    fn load(self: *DocStoreReader, block: u32) Error!void {
        if (block == self.cached_block) {
            self.cache_hits +|= 1;
            return;
        }
        if (self.cache.get(block)) |entry| {
            if (self.cached_owned and self.cached_bytes.len > 0) self.cache_gpa.free(self.cached_bytes.ptr[0..self.cached_capacity]);
            self.cached_owned = false;
            self.cached_bytes = entry.bytes;
            self.cached_capacity = entry.capacity;
            self.cached_offsets = entry.offsets;
            self.cached_docs = entry.docs;
            // This entry was published only after complete block validation.
            // The same immutable footer was bounded at open; a hit needs its
            // first document, not another range check or compressed offset.
            self.cached_first_doc = getU32(self.footer_bytes, 8 + @as(usize, block) * block_index_bytes);
            self.cached_block = block;
            self.touch(block);
            self.cache_hits +|= 1;
            return;
        }
        const info = try self.blockInfo(block);
        const next = if (block + 1 < self.num_blocks)
            getU64(self.footer_bytes, 8 + @as(usize, block + 1) * block_index_bytes + 4)
        else
            self.footer_off;
        var comp_len: u32 = 0;
        var uncomp_len: u32 = 0;
        var stack_comp: [24 * 1024]u8 = undefined;
        var heap_comp: ?[]u8 = null;
        defer if (heap_comp) |hc| self.cache_gpa.free(hc);
        const comp_slice: []const u8 = if (self.paged) |p| blk_p: {
            if (info.byte_offset > p.size or p.size - info.byte_offset < 8) return error.CorruptFile;
            var hdr: [8]u8 = undefined;
            if ((p.file.readPositionalAll(p.io, &hdr, info.byte_offset) catch return error.CorruptFile) != 8) return error.CorruptFile;
            comp_len = std.mem.readInt(u32, hdr[0..4], .little);
            uncomp_len = std.mem.readInt(u32, hdr[4..8], .little);
            if (next < info.byte_offset + 8 or comp_len != next - info.byte_offset - 8 or uncomp_len < 2 or @as(u64, uncomp_len) > @as(u64, comp_len) * 255) return error.CorruptFile;
            const dst: []u8 = if (comp_len <= stack_comp.len) stack_comp[0..comp_len] else blk_h: {
                heap_comp = self.cache_gpa.alloc(u8, comp_len) catch return error.OutOfMemory;
                break :blk_h heap_comp.?;
            };
            if ((p.file.readPositionalAll(p.io, dst, info.byte_offset + 8) catch return error.CorruptFile) != comp_len) return error.CorruptFile;
            break :blk_p dst;
        } else blk_m: {
            const off = std.math.cast(usize, info.byte_offset) orelse return error.CorruptFile;
            if (off > self.image.len or self.image.len - off < 8) return error.CorruptFile;
            comp_len = getU32(self.image, off);
            uncomp_len = getU32(self.image, off + 4);
            if (next < off + 8 or comp_len != next - off - 8 or uncomp_len < 2 or @as(u64, uncomp_len) > @as(u64, comp_len) * 255) return error.CorruptFile;
            break :blk_m self.image[off + 8 .. off + 8 + comp_len];
        };
        const expected_docs = info.end_doc - info.first_doc;
        if (uncomp_len < 2 * expected_docs or (uncomp_len > store_block_bytes and expected_docs != 1)) return error.CorruptFile;
        // The checked decoder owns initialization. Keep its output private
        // until decoding, record validation, and cache preparation all succeed.
        const ordinary = uncomp_len <= store_block_bytes and self.cache_limit_bytes > 0 and uncomp_len <= self.cache_limit_bytes;
        const reused = ordinary and self.spare_bytes.len >= uncomp_len and self.spare_bytes.len <= self.cache_limit_bytes;
        var output = if (reused) blk: {
            const allocation = self.spare_bytes;
            self.spare_bytes = &.{};
            self.cache_bytes -= allocation.len;
            break :blk std.Io.Writer.Allocating.initOwnedSlice(self.cache_gpa, allocation);
        } else blk: {
            // A private spare has no live document aliases. Releasing it first
            // avoids overlapping an incompatible spare with a fresh decode.
            self.releaseSpare();
            break :blk std.Io.Writer.Allocating.initCapacity(self.cache_gpa, uncomp_len) catch return error.OutOfMemory;
        };
        defer {
            // On failure only private scratch was touched. Restore its full
            // capacity, but never publish partially decoded bytes or offsets.
            // Keep reused allocations out of Writer's raw-free error cleanup.
            if (reused and output.writer.buffer.len != 0) {
                self.spare_bytes = output.writer.buffer;
                self.cache_bytes += output.writer.buffer.len;
                output.writer.buffer = &.{};
            }
            output.deinit();
        }
        const fresh = output.writer.unusedCapacitySlice()[0..uncomp_len];
        try lz4Decompress(comp_slice, fresh);
        var offsets: [store_block_docs]u32 = undefined;
        const docs = try indexBlock(fresh, &offsets);
        if (docs != expected_docs) return error.CorruptFile;
        // Complete all fallible preparation before retiring any old entry.
        const retained = self.cache_limit_bytes > 0 and output.writer.buffer.len <= self.cache_limit_bytes;
        if (retained) try self.cache.ensureUnusedCapacity(self.cache_gpa, 1);
        output.writer.advance(fresh.len);
        const initialized = output.toArrayList();
        const allocation = initialized.allocatedSlice();
        const owned = initialized.items;
        if (self.cached_owned and self.cached_bytes.len > 0) self.cache_gpa.free(self.cached_bytes.ptr[0..self.cached_capacity]);
        if (retained) {
            while (self.cache_bytes > self.cache_limit_bytes - allocation.len or self.cache.count() >= 128) self.evict(allocation.len, ordinary);
            self.cache.putAssumeCapacity(block, .{ .bytes = owned, .capacity = allocation.len, .offsets = offsets, .docs = docs, .next = self.cache_head });
            if (self.cache_head) |head| self.cache.getPtr(head).?.previous = block else self.cache_tail = block;
            self.cache_head = block;
            self.cache_bytes += allocation.len;
        } else {
            // An existing large document is still readable. Retain one working
            // block, rather than keeping an oversized row alongside the LRU.
            while (self.cache_tail != null) self.evict(0, false);
        }
        self.cached_owned = !retained;
        self.cached_bytes = owned;
        self.cached_capacity = allocation.len;
        self.cached_offsets = offsets;
        self.cached_docs = docs;
        self.cached_first_doc = info.first_doc;
        self.cached_block = block;
        self.cache_misses +|= 1;
        self.decoded_bytes +|= owned.len;
    }

    /// Returned fields and bytes belong to gpa and outlive cache eviction.
    pub fn getDoc(self: *DocStoreReader, gpa: Allocator, doc_id: u32) Error![]StoredField {
        try self.load(try self.blockForDoc(doc_id));
        if (doc_id < self.cached_first_doc) return error.CorruptFile;
        const want = doc_id - self.cached_first_doc;
        if (want >= self.cached_docs) return error.CorruptFile;
        const block_bytes = self.cached_bytes;
        var rec_off: usize = self.cached_offsets[want];
        const nf = getU16(block_bytes, rec_off);
        rec_off += 2;
        const fields = gpa.alloc(StoredField, nf) catch return error.OutOfMemory;
        var j: u16 = 0;
        errdefer {
            for (fields[0..j]) |field| gpa.free(field.value);
            gpa.free(fields);
        }
        while (j < nf) : (j += 1) {
            fields[j].field_id = getU16(block_bytes, rec_off);
            rec_off += 2;
            var cur = varint.Cursor.init(block_bytes[rec_off..]);
            const len = cur.readU32() catch return error.CorruptFile;
            rec_off += cur.pos;
            fields[j].value = gpa.dupe(u8, block_bytes[rec_off .. rec_off + len]) catch return error.OutOfMemory;
            rec_off += len;
        }
        return fields;
    }
};

test "docstore roundtrip many docs" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var ls = ListSink{ .list = &out, .gpa = gpa };
    var w = try DocStoreWriter.init(gpa, ls.sink());
    defer w.deinit();
    var buf: [64]u8 = undefined;
    var title_buf: [32]u8 = undefined;
    const n: u32 = 200; // 블록 경계(64) 넘기기
    for (0..n) |i| {
        const v0 = std.fmt.bufPrint(&title_buf, "title-{d}", .{i}) catch unreachable;
        const v1 = std.fmt.bufPrint(&buf, "본문 내용 {d} 한국어", .{i}) catch unreachable;
        try w.addDoc(&.{
            .{ .field_id = 0, .value = v0 },
            .{ .field_id = 1, .value = v1 },
        });
    }
    try w.finish();
    try std.testing.expectEqual(n, w.total_docs);
    const sealed_len = out.items.len;
    try std.testing.expectError(error.CorruptFile, w.finish());
    try std.testing.expectError(error.CorruptFile, w.addDoc(&.{}));
    try std.testing.expectError(error.CorruptFile, w.rawBlock(&.{}, 1));
    try std.testing.expectEqual(sealed_len, out.items.len);

    var r = try DocStoreReader.init(gpa, out.items);
    defer r.deinit();
    // 경계 문서들 검증
    const check_ids = [_]u32{ 0, 1, 63, 64, 65, 127, 128, 199 };
    for (check_ids) |id| {
        const fields = try r.getDoc(gpa, id);
        defer {
            for (fields) |f| gpa.free(f.value);
            gpa.free(fields);
        }
        try std.testing.expectEqual(@as(usize, 2), fields.len);
        const expect0 = std.fmt.bufPrint(&title_buf, "title-{d}", .{id}) catch unreachable;
        const expect1 = std.fmt.bufPrint(&buf, "본문 내용 {d} 한국어", .{id}) catch unreachable;
        try std.testing.expectEqual(@as(u16, 0), fields[0].field_id);
        try std.testing.expectEqualStrings(expect0, fields[0].value);
        try std.testing.expectEqual(@as(u16, 1), fields[1].field_id);
        try std.testing.expectEqualStrings(expect1, fields[1].value);
    }
}

test "stored byte boundaries exact varints oversized documents and empty stores" {
    const a = std.testing.allocator;
    var empty: std.ArrayList(u8) = .empty;
    defer empty.deinit(a);
    var empty_sink = ListSink{ .list = &empty, .gpa = a };
    var empty_writer = try DocStoreWriter.init(a, empty_sink.sink());
    defer empty_writer.deinit();
    try empty_writer.finish();
    var empty_allocator = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var empty_reader = try DocStoreReader.init(empty_allocator.allocator(), empty.items);
    defer empty_reader.deinit();
    try std.testing.expectEqual(@as(u32, 0), empty_reader.num_docs);
    try std.testing.expectEqual(@as(u32, 0), empty_reader.num_blocks);
    try std.testing.expectEqual(@as(usize, 0), empty_allocator.alloc_index);
    try std.testing.expectError(error.CorruptFile, empty_reader.getDoc(a, 0));

    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    var sink = ListSink{ .list = &image, .gpa = a };
    var writer = try DocStoreWriter.init(a, sink.sink());
    defer writer.deinit();
    const value = @as([store_block_bytes]u8, @splat('x'));
    // Two records of exactly 8192 bytes; then 132 + 16252 bytes. The
    // one-byte length for 127 must not be rounded up during preflight.
    for ([_]usize{ 8186, 8186, 127, 16246, store_block_bytes }) |len|
        try writer.addDoc(&.{.{ .field_id = 7, .value = value[0..len] }});
    for (0..65) |_| try writer.addDoc(&.{});
    try writer.finish();
    var reader = try DocStoreReader.init(a, image.items);
    defer reader.deinit();
    reader.cache_limit_bytes = 2 * store_block_bytes;
    try std.testing.expectEqual(@as(u32, 70), reader.num_docs);
    try std.testing.expectEqual(@as(u32, 5), reader.num_blocks);
    const starts = [_]u32{ 0, 2, 4, 5, 69 };
    const ends = [_]u32{ 2, 4, 5, 69, 70 };
    const lengths = [_]u32{ 16384, 16384, 16391, 128, 2 };
    for (starts, ends, lengths, 0..) |first, end, len, block| {
        const info = try reader.blockInfo(@intCast(block));
        try std.testing.expectEqual(first, info.first_doc);
        try std.testing.expectEqual(end, info.end_doc);
        try std.testing.expectEqual(len, getU32(image.items, @as(usize, @intCast(info.byte_offset)) + 4));
    }
    for ([_]u32{ 69, 2, 0, 4, 68, 3, 1, 5 }) |doc| {
        const fields = try reader.getDoc(a, doc);
        defer {
            for (fields) |field| a.free(field.value);
            a.free(fields);
        }
        if (doc < 5) {
            const values = [_]usize{ 8186, 8186, 127, 16246, store_block_bytes };
            try std.testing.expectEqual(@as(usize, 1), fields.len);
            try std.testing.expectEqual(@as(u16, 7), fields[0].field_id);
            try std.testing.expectEqualSlices(u8, value[0..values[doc]], fields[0].value);
        } else try std.testing.expectEqual(@as(usize, 0), fields.len);
    }
    // Retain two variable blocks, then alternate LRU hits with same-block
    // hits. Restoring first_doc must not decode again or select another row.
    for ([_]u32{ 0, 2 }) |doc| {
        const fields = try reader.getDoc(a, doc);
        defer {
            for (fields) |field| a.free(field.value);
            a.free(fields);
        }
    }
    const warm_hits = reader.cache_hits;
    const warm_misses = reader.cache_misses;
    const warm_decoded = reader.decoded_bytes;
    for ([_]u32{ 0, 1, 2, 3 }) |doc| {
        const fields = try reader.getDoc(a, doc);
        defer {
            for (fields) |field| a.free(field.value);
            a.free(fields);
        }
        const values = [_]usize{ 8186, 8186, 127, 16246 };
        try std.testing.expectEqual(@as(usize, 1), fields.len);
        try std.testing.expectEqualSlices(u8, value[0..values[doc]], fields[0].value);
        try std.testing.expectEqual(@as(u32, if (doc < 2) 0 else 2), reader.cached_first_doc);
    }
    try std.testing.expectEqual(warm_hits + 4, reader.cache_hits);
    try std.testing.expectEqual(warm_misses, reader.cache_misses);
    try std.testing.expectEqual(warm_decoded, reader.decoded_bytes);
    try std.testing.expectError(error.CorruptFile, reader.getDoc(a, reader.num_docs));
    // The previous common header is rejected independently of manifest checks.
    std.mem.writeInt(u16, image.items[4..6], 6, .little);
    try std.testing.expectError(error.CorruptFile, DocStoreReader.init(a, image.items));
}

test "stored immutable address rank handles bit63 empty tail words and random access" {
    const a = std.testing.allocator;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    var sink = ListSink{ .list = &image, .gpa = a };
    var writer = try DocStoreWriter.init(a, sink.sink());
    defer writer.deinit();
    var value = @as([store_block_bytes]u8, @splat('v'));
    const docs = 137;
    // Oversized rows force independently known starts at 0, 1, 63, 64, 65,
    // 126 and 127. The last block crosses into a partial word with no starts.
    for (0..docs) |doc| {
        std.mem.writeInt(u32, value[0..4], @intCast(doc), .little);
        const oversized = doc == 0 or doc == 63 or doc == 64 or doc == 126;
        try writer.addDoc(&.{.{ .field_id = 9, .value = value[0..if (oversized) value.len else 4] }});
    }
    try writer.finish();
    for ([_]usize{ 0, 8 * store_block_bytes }) |cache_limit| {
        var reader = try DocStoreReader.init(a, image.items);
        defer reader.deinit();
        reader.cache_limit_bytes = cache_limit;
        try std.testing.expectEqual(@as(u32, 7), reader.num_blocks);
        // Coprime permutation, reverse and sequential orders exercise actual
        // getDoc with both a working block and retained decoded-cache hits.
        for (0..3) |order| {
            for (0..docs) |i| {
                const doc: u32 = @intCast(switch (order) {
                    0 => i * 53 % docs,
                    1 => docs - 1 - i,
                    else => i,
                });
                const fields = try reader.getDoc(a, doc);
                defer {
                    for (fields) |field| a.free(field.value);
                    a.free(fields);
                }
                const expected_block: u32 = switch (doc) {
                    0 => 0,
                    1...62 => 1,
                    63 => 2,
                    64 => 3,
                    65...125 => 4,
                    126 => 5,
                    else => 6,
                };
                const expected_len: usize = if (doc == 0 or doc == 63 or doc == 64 or doc == 126) value.len else 4;
                try std.testing.expectEqual(expected_block, reader.cached_block);
                try std.testing.expectEqual(@as(usize, 1), fields.len);
                try std.testing.expectEqual(@as(u16, 9), fields[0].field_id);
                try std.testing.expectEqual(expected_len, fields[0].value.len);
                try std.testing.expectEqual(doc, getU32(fields[0].value, 0));
                try std.testing.expectEqualSlices(u8, value[4..expected_len], fields[0].value[4..]);
            }
        }
        if (cache_limit != 0) {
            try std.testing.expectEqual(@as(u64, 7), reader.cache_misses);
            try std.testing.expectEqual(@as(u64, 3 * docs - 7), reader.cache_hits);
        }
        try std.testing.expectError(error.CorruptFile, reader.getDoc(a, docs));
        try std.testing.expectError(error.CorruptFile, reader.getDoc(a, std.math.maxInt(u32)));
    }
}

test "stored variable footer rejects malformed ranges and preserves cache on count mismatch" {
    const a = std.testing.allocator;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    var sink = ListSink{ .list = &image, .gpa = a };
    var writer = try DocStoreWriter.init(a, sink.sink());
    defer writer.deinit();
    const value = @as([6000]u8, @splat('v'));
    for (0..5) |_| try writer.addDoc(&.{.{ .field_id = 0, .value = &value }});
    try writer.finish();
    const valid = try a.dupe(u8, image.items);
    defer a.free(valid);
    const footer: usize = @intCast(getU64(valid, valid.len - 8));
    for ([_]struct { at: usize, value: u32 }{
        .{ .at = footer, .value = std.math.maxInt(u32) },
        .{ .at = footer + 4, .value = 0 },
        .{ .at = footer + 4, .value = 4 },
        .{ .at = footer + 8, .value = 1 },
        .{ .at = footer + 8 + block_index_bytes, .value = 0 },
        .{ .at = footer + 8 + block_index_bytes, .value = 65 },
    }) |mutation| {
        @memcpy(image.items, valid);
        std.mem.writeInt(u32, image.items[mutation.at..][0..4], mutation.value, .little);
        try std.testing.expectError(error.CorruptFile, DocStoreReader.init(a, image.items));
    }
    for ([_]struct { at: usize, value: u64 }{
        .{ .at = footer + 12, .value = 7 },
        .{ .at = footer + 12 + block_index_bytes, .value = 6 },
        .{ .at = image.items.len - 8, .value = std.math.maxInt(u64) },
    }) |mutation| {
        @memcpy(image.items, valid);
        std.mem.writeInt(u64, image.items[mutation.at..][0..8], mutation.value, .little);
        try std.testing.expectError(error.CorruptFile, DocStoreReader.init(a, image.items));
    }
    @memcpy(image.items, valid);
    // A short footer cannot request a document-sized allocation before its
    // ranges have been validated, even when the allocator would fail first.
    std.mem.writeInt(u32, image.items[footer + 4 ..][0..4], std.math.maxInt(u32), .little);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.CorruptFile, DocStoreReader.init(failing.allocator(), image.items));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    @memcpy(image.items, valid);
    // A structurally legal footer claims three documents in the first block,
    // which really contains two. Only complete record validation can reject it.
    std.mem.writeInt(u32, image.items[footer + 8 + block_index_bytes ..][0..4], 3, .little);
    var reader = try DocStoreReader.init(a, image.items);
    var live = true;
    defer if (live) reader.deinit();
    reader.cache_limit_bytes = 2 * store_block_bytes;
    const held = try reader.getDoc(a, 4);
    defer {
        for (held) |field| a.free(field.value);
        a.free(held);
    }
    const previous = reader.cached_bytes.ptr;
    const bytes = reader.cache_bytes;
    const misses = reader.cache_misses;
    const decoded = reader.decoded_bytes;
    try std.testing.expectError(error.CorruptFile, reader.getDoc(a, 0));
    try std.testing.expectEqual(@as(u32, 2), reader.cached_block);
    try std.testing.expectEqual(previous, reader.cached_bytes.ptr);
    try std.testing.expectEqual(@as(u32, 4), reader.cached_first_doc);
    try std.testing.expectEqual(bytes, reader.cache_bytes);
    try std.testing.expectEqual(@as(u32, 1), reader.cache.count());
    try std.testing.expectEqual(misses, reader.cache_misses);
    try std.testing.expectEqual(decoded, reader.decoded_bytes);
    reader.deinit();
    live = false;
    try std.testing.expectEqualSlices(u8, &value, held[0].value);
}

test "stored pre-add split keeps exact byte limit and isolates one-byte oversize" {
    const a = std.testing.allocator;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    var sink = ListSink{ .list = &image, .gpa = a };
    var writer = try DocStoreWriter.init(a, sink.sink());
    defer writer.deinit();
    const value = @as([(store_block_bytes - 5)]u8, @splat('b'));
    // These values use a two-byte length varint, so each record has six
    // framing bytes. Adding the next record must not overfill its predecessor.
    for ([_]usize{ store_block_bytes - 7, store_block_bytes - 6, store_block_bytes - 5 }) |len|
        try writer.addDoc(&.{.{ .field_id = 0, .value = value[0..len] }});
    try writer.addDoc(&.{});
    try writer.finish();
    var reader = try DocStoreReader.init(a, image.items);
    defer reader.deinit();
    try std.testing.expectEqual(@as(u32, 4), reader.num_docs);
    try std.testing.expectEqual(@as(u32, 4), reader.num_blocks);
    for ([_]u32{ store_block_bytes - 1, store_block_bytes, store_block_bytes + 1, 2 }, 0..) |len, block| {
        const info = try reader.blockInfo(@intCast(block));
        try std.testing.expectEqual(@as(u32, @intCast(block)), info.first_doc);
        try std.testing.expectEqual(@as(u32, @intCast(block + 1)), info.end_doc);
        try std.testing.expectEqual(len, getU32(image.items, @as(usize, @intCast(info.byte_offset)) + 4));
        const fields = try reader.getDoc(a, @intCast(block));
        defer {
            for (fields) |field| a.free(field.value);
            a.free(fields);
        }
        if (block < 3) {
            try std.testing.expectEqual(@as(usize, 1), fields.len);
            try std.testing.expectEqualSlices(u8, value[0 .. len - 6], fields[0].value);
        } else try std.testing.expectEqual(@as(usize, 0), fields.len);
    }
}

test "lz4 encoder leaves a literal tail and bounds match starts across table widths" {
    const a = std.testing.allocator;
    for ([_]usize{ 0, 4, 12, 13, 255, 65_535, 65_536, 140_000 }) |len| {
        const source = try a.alloc(u8, len);
        defer a.free(source);
        for (source, 0..) |*v, i| v.* = @intCast(i % 37);
        const encoded = try a.alloc(u8, try compressionBound(len));
        defer a.free(encoded);
        const block = encoded[0..lz4Compress(source, encoded).written];
        var ip: usize = 0;
        var produced: usize = 0;
        // Parse sequence boundaries independently of our decoder.
        while (true) {
            const token = block[ip];
            ip += 1;
            var literals: usize = token >> 4;
            if (literals == 15) while (true) {
                const extension = block[ip];
                ip += 1;
                literals += extension;
                if (extension != 255) break;
            };
            try std.testing.expectEqualSlices(u8, source[produced..][0..literals], block[ip..][0..literals]);
            ip += literals;
            produced += literals;
            if (ip == block.len) {
                try std.testing.expect(literals >= @min(len, 5));
                break;
            }
            try std.testing.expect(len - produced >= 12);
            const distance = std.mem.readInt(u16, block[ip..][0..2], .little);
            ip += 2;
            try std.testing.expect(distance > 0 and distance <= produced);
            var match: usize = 4 + @as(usize, token & 15);
            if (match == 19) while (true) {
                const extension = block[ip];
                ip += 1;
                match += extension;
                if (extension != 255) break;
            };
            try std.testing.expectEqualSlices(u8, source[produced - distance ..][0..match], source[produced..][0..match]);
            produced += match;
        }
        try std.testing.expectEqual(len, produced);
    }
}

test "lz4 roundtrip random" {
    var prng = std.Random.DefaultPrng.init(31);
    const rand = prng.random();
    var src: [8192]u8 = undefined;
    var dst: [16384]u8 = undefined;
    var back: [8192]u8 = undefined;
    // 다양한 패턴: 반복(압축 잘 됨) + 랜덤(인커넌트) + 경계 길이
    for (0..40) |t| {
        const mode = t % 4;
        const len: usize = switch (t % 5) {
            0 => 4,
            1 => 15,
            2 => 255 * 2 + 7,
            3 => 4096,
            else => 8192,
        };
        switch (mode) {
            0 => {
                for (src[0..len]) |*b| b.* = 0xAB;
            },
            1 => {
                for (src[0..len]) |*b| b.* = rand.int(u8);
            },
            2 => {
                for (src[0..len], 0..) |*b, i| b.* = @truncate(i / 3);
            },
            else => {
                for (src[0..len], 0..) |*b, i| {
                    b.* = if (i % 100 < 50) 'A' else rand.int(u8);
                }
            },
        }
        const r = lz4Compress(src[0..len], &dst);
        try lz4Decompress(dst[0..r.written], back[0..len]);
        try std.testing.expectEqualSlices(u8, src[0..len], back[0..len]);
    }
}

test "lz4 overlapping matches decode independent periodic blocks and guard boundaries" {
    const a = std.testing.allocator;
    for ([_]usize{ 1, 2, 3, 4, 7, 8, 15, 16, 31, 255, 4096, 65535 }) |offset| {
        for ([_]usize{ 4, 7, 15, 19, 31, 255, 4096, 66000 }) |match_len| {
            // Construct encoded bytes directly. The independent answer is a
            // repeated prefix followed by five literals, without our compressor.
            var encoded: std.ArrayList(u8) = .empty;
            defer encoded.deinit(a);
            const prefix = try a.alloc(u8, offset);
            defer a.free(prefix);
            for (prefix, 0..) |*byte, i| byte.* = @truncate(i *% 37 +% 19);
            const match_code = match_len - lz4_min_match;
            try encoded.append(a, @as(u8, @intCast(@min(offset, 15))) << 4 | @as(u8, @intCast(@min(match_code, 15))));
            if (offset >= 15) {
                var extra = offset - 15;
                while (extra >= 255) : (extra -= 255) try encoded.append(a, 255);
                try encoded.append(a, @intCast(extra));
            }
            try encoded.appendSlice(a, prefix);
            try encoded.append(a, @truncate(offset));
            try encoded.append(a, @truncate(offset >> 8));
            if (match_code >= 15) {
                var extra = match_code - 15;
                while (extra >= 255) : (extra -= 255) try encoded.append(a, 255);
                try encoded.append(a, @intCast(extra));
            }
            try encoded.appendSlice(a, &.{ 0x50, 't', 'a', 'i', 'l', '!' });
            const output = try a.alloc(u8, offset + match_len + 5 + 2);
            defer a.free(output);
            @memset(output, 0xCC);
            try lz4Decompress(encoded.items, output[1 .. output.len - 1]);
            try std.testing.expectEqual(@as(u8, 0xCC), output[0]);
            try std.testing.expectEqual(@as(u8, 0xCC), output[output.len - 1]);
            for (output[1 .. 1 + offset + match_len], 0..) |byte, i| try std.testing.expectEqual(prefix[i % offset], byte);
            try std.testing.expectEqualStrings("tail!", output[1 + offset + match_len .. output.len - 1]);
            try std.testing.expectError(error.CorruptFile, lz4Decompress(encoded.items, output[1 .. output.len - 2]));
        }
    }
}

test "lz4 short sequences preserve initialized prefix and exact slice boundaries" {
    var encoded: [128]u8 = undefined;
    var expected: [128]u8 = undefined;
    var guarded: [130]u8 = undefined;
    for (0..16) |literals| {
        for (4..20) |match_len| {
            for ([_]usize{ 1, 2, 17, 18, 19, 22 + literals }) |offset| {
                for ([_]usize{ 0, 1, 5, 13, 14, 15, 16, 27, 28, 31, 32, 40 }) |tail| {
                    // Independent encoded seed: 18 literals and a four-byte
                    // backreference establish 22 initialized output bytes.
                    encoded[0] = 0xf0;
                    encoded[1] = 3;
                    for (0..18) |i| {
                        encoded[2 + i] = @intCast(i + 33);
                        expected[i] = @intCast(i + 33);
                    }
                    encoded[20] = 18;
                    encoded[21] = 0;
                    @memcpy(expected[18..22], expected[0..4]);
                    var ip: usize = 22;
                    var op: usize = 22;
                    const match_code = match_len - lz4_min_match;
                    encoded[ip] = @as(u8, @intCast(@min(literals, 15))) << 4 |
                        @as(u8, @intCast(@min(match_code, 15)));
                    ip += 1;
                    if (literals == 15) {
                        encoded[ip] = 0;
                        ip += 1;
                    }
                    for (0..literals) |i| {
                        const byte: u8 = @intCast(i + 97);
                        encoded[ip] = byte;
                        expected[op] = byte;
                        ip += 1;
                        op += 1;
                    }
                    const offset_at = ip;
                    std.mem.writeInt(u16, encoded[ip..][0..2], @intCast(offset), .little);
                    ip += 2;
                    if (match_code == 15) {
                        encoded[ip] = 0;
                        ip += 1;
                    }
                    // Byte-at-a-time recurrence is the independent overlap
                    // oracle; neither the compressor nor decoder supplies it.
                    for (0..match_len) |_| {
                        expected[op] = expected[op - offset];
                        op += 1;
                    }
                    encoded[ip] = @as(u8, @intCast(@min(tail, 15))) << 4;
                    ip += 1;
                    if (tail >= 15) {
                        encoded[ip] = @intCast(tail - 15);
                        ip += 1;
                    }
                    for (0..tail) |i| {
                        const byte: u8 = @intCast(224 + i % 16);
                        encoded[ip] = byte;
                        expected[op] = byte;
                        ip += 1;
                        op += 1;
                    }
                    @memset(&guarded, 0xcc);
                    try lz4Decompress(encoded[0..ip], guarded[1 .. 1 + op]);
                    try std.testing.expectEqualSlices(u8, expected[0..op], guarded[1 .. 1 + op]);
                    try std.testing.expectEqual(@as(u8, 0xcc), guarded[0]);
                    try std.testing.expectEqual(@as(u8, 0xcc), guarded[1 + op]);
                    if (tail == 0) {
                        // Existing decoder also accepts an exact match-ending
                        // block, without the optional empty final literal token.
                        try lz4Decompress(encoded[0 .. ip - 1], guarded[1 .. 1 + op]);
                        try std.testing.expectEqualSlices(u8, expected[0..op], guarded[1 .. 1 + op]);
                    }
                    @memset(&guarded, 0xcc);
                    try std.testing.expectError(error.CorruptFile, lz4Decompress(encoded[0..ip], guarded[1..op]));
                    try std.testing.expectEqual(@as(u8, 0xcc), guarded[op]);
                    try std.testing.expectError(error.CorruptFile, lz4Decompress(encoded[0..ip], guarded[1 .. op + 2]));
                    std.mem.writeInt(u16, encoded[offset_at..][0..2], 0, .little);
                    try std.testing.expectError(error.CorruptFile, lz4Decompress(encoded[0..ip], guarded[1 .. 1 + op]));
                    std.mem.writeInt(u16, encoded[offset_at..][0..2], @intCast(23 + literals), .little);
                    try std.testing.expectError(error.CorruptFile, lz4Decompress(encoded[0..ip], guarded[1 .. 1 + op]));
                    if (literals == 14 and match_len == 18 and offset == 18 and tail == 40) {
                        // A proven short sequence followed by a long,
                        // self-overlapping match must consume only the logical
                        // prefix, never the speculative extra output bytes.
                        std.mem.writeInt(u16, encoded[offset_at..][0..2], 18, .little);
                        const tail_at = ip - tail - 2;
                        @memcpy(encoded[tail_at..][0..4], &[_]u8{ 0x0f, 1, 0, 21 });
                        @memset(expected[op - tail .. op], expected[op - tail - 1]);
                        @memset(&guarded, 0xcc);
                        try lz4Decompress(encoded[0 .. tail_at + 4], guarded[1 .. 1 + op]);
                        try std.testing.expectEqualSlices(u8, expected[0..op], guarded[1 .. 1 + op]);
                        try std.testing.expectEqual(@as(u8, 0xcc), guarded[1 + op]);
                        try std.testing.expectError(error.CorruptFile, lz4Decompress(encoded[0 .. tail_at + 2], guarded[1 .. 1 + op]));
                        try std.testing.expectError(error.CorruptFile, lz4Decompress(encoded[0 .. tail_at + 3], guarded[1 .. 1 + op]));
                        encoded[tail_at + 1] = 0;
                        try std.testing.expectError(error.CorruptFile, lz4Decompress(encoded[0 .. tail_at + 4], guarded[1 .. 1 + op]));
                    }
                }
            }
        }
    }
}

test "lz4 malformed matches reject invalid offsets lengths and truncation" {
    var output: [64]u8 = undefined;
    for ([_][]const u8{
        &.{ 0x10, 'a', 0, 0 }, // zero offset
        &.{ 0x10, 'a', 2, 0 }, // offset exceeds decoded prefix
        &.{ 0x10, 'a', 1 }, // truncated offset
        &.{ 0x1F, 'a', 1, 0, 255 }, // unterminated match extension
        &.{ 0xF0, 255 }, // unterminated literal extension
        &.{ 0x20, 'a' }, // literal overread
        &.{ 0x1F, 'a', 1, 0, 255, 0 }, // match exceeds output
    }) |encoded| try std.testing.expectError(error.CorruptFile, lz4Decompress(encoded, &output));
}

test "lz4 short sequence fallback preserves unread aliased input" {
    // Logical copies are disjoint, but a speculative 16-byte literal copy
    // would overwrite the next compressed token. Keep this accepted in-place
    // layout on the generic path without broadening memcpy's alias contract.
    var encoded: [31]u8 = undefined;
    encoded[0] = 0xfe;
    encoded[1] = 3;
    for (0..18) |i| encoded[2 + i] = @intCast(i + 33);
    @memcpy(encoded[20..], &[_]u8{ 18, 0, 0x20, 'x', 'y', 18, 0, 0x0f, 1, 0, 7 });
    var expected: [68]u8 = undefined;
    for (expected[0..36], 0..) |*byte, i| byte.* = @intCast(i % 18 + 33);
    expected[36] = 'x';
    expected[37] = 'y';
    @memcpy(expected[38..42], expected[20..24]);
    @memset(expected[42..], expected[41]);
    var storage: [70]u8 = @splat(0xcc);
    @memcpy(storage[17..48], &encoded);
    try lz4Decompress(storage[17..48], storage[1..69]);
    try std.testing.expectEqualSlices(u8, &expected, storage[1..69]);
    try std.testing.expectEqual(@as(u8, 0xcc), storage[0]);
    try std.testing.expectEqual(@as(u8, 0xcc), storage[69]);
}

test "stored compressed length cannot request an impossible huge allocation" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var list = ListSink{ .list = &out, .gpa = gpa };
    var writer = try DocStoreWriter.init(gpa, list.sink());
    defer writer.deinit();
    try writer.addDoc(&.{.{ .field_id = 0, .value = "alpha" }});
    try writer.finish();
    const valid = try gpa.dupe(u8, out.items);
    defer gpa.free(valid);
    for ([_]u32{ std.math.maxInt(u32), 0xffff_fffe }) |uncompressed| {
        @memcpy(out.items, valid);
        std.mem.writeInt(u32, out.items[10..14], uncompressed, .little);
        var memory: [64 * 1024]u8 = undefined;
        var bounded = std.heap.FixedBufferAllocator.init(&memory);
        var reader = try DocStoreReader.init(bounded.allocator(), out.items);
        defer reader.deinit();
        try std.testing.expectError(error.CorruptFile, reader.getDoc(bounded.allocator(), 0));
    }
}

test "stored block cache bounds eviction ownership and allocation failure" {
    const a = std.testing.allocator;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    var sink = ListSink{ .list = &image, .gpa = a };
    var writer = try DocStoreWriter.init(a, sink.sink());
    defer writer.deinit();
    var value: [32]u8 = @splat('x');
    for (0..256) |doc| {
        std.mem.writeInt(u32, value[0..4], @intCast(doc), .little);
        try writer.addDoc(&.{.{ .field_id = 0, .value = &value }});
    }
    try writer.finish();
    const Case = struct {
        fn release(gpa: Allocator, fields: []StoredField) void {
            for (fields) |field| gpa.free(field.value);
            gpa.free(fields);
        }
        fn run(gpa: Allocator, bytes: []const u8) !void {
            var reader = try DocStoreReader.init(gpa, bytes);
            var live = true;
            defer if (live) reader.deinit();
            reader.cache_limit_bytes = 2 * 64 * 37;
            const held = try reader.getDoc(gpa, 0);
            defer release(gpa, held);
            for ([_]u32{ 64, 0, 128, 64 }) |doc| {
                const fields = try reader.getDoc(gpa, doc);
                defer release(gpa, fields);
                try std.testing.expectEqual(doc, getU32(fields[0].value, 0));
                try std.testing.expect(reader.cache_bytes <= reader.cache_limit_bytes);
                try std.testing.expect(reader.cache.count() <= 2);
            }
            try std.testing.expectEqual(@as(u64, 1), reader.cache_hits);
            try std.testing.expectEqual(@as(u64, 4), reader.cache_misses);
            try std.testing.expect(reader.cache.get(0) == null);
            reader.deinit();
            live = false;
            try std.testing.expectEqual(@as(u32, 0), getU32(held[0].value, 0));
            try std.testing.expectEqualSlices(u8, &@as([28]u8, @splat('x')), held[0].value[4..]);
        }
    };
    try Case.run(a, image.items);
    // Includes either address-index allocation failing during init, before a
    // reader has been published and the caller can install its deinit defer.
    try allocation_test_mod.checkAllFailures(a, Case.run, .{image.items});

    var failing = std.testing.FailingAllocator.init(a, .{});
    var reader = try DocStoreReader.init(failing.allocator(), image.items);
    defer reader.deinit();
    reader.cache_limit_bytes = 2 * 64 * 37;
    const first = try reader.getDoc(a, 0);
    Case.release(a, first);
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, reader.getDoc(a, 64));
    try std.testing.expectEqual(@as(u32, 0), reader.cached_block);
    failing.fail_index = std.math.maxInt(usize);
    const again = try reader.getDoc(a, 0);
    defer Case.release(a, again);
    try std.testing.expectEqual(@as(u32, 0), getU32(again[0].value, 0));

    // Corrupt a different block after opening: one stream writes a literal
    // before rejecting its zero offset; the other decodes completely but has
    // an impossible stored-record field count. Neither may publish partial
    // output or retire the previous cache. The testing allocator checks that
    // both private output owners are released on the error path.
    const corrupt_off: usize = @intCast(try reader.blockOffset(1));
    const saved_header = image.items[corrupt_off..][0..16].*;
    const cached_ptr = reader.cached_bytes.ptr;
    const cached_len = reader.cached_bytes.len;
    const cached_count = reader.cache.count();
    const cached_bytes = reader.cache_bytes;
    const cache_misses = reader.cache_misses;
    const decoded_bytes = reader.decoded_bytes;
    for ([_]struct { encoded: []const u8, decoded: u32 }{
        .{ .encoded = &.{ 0x10, 'a', 0, 0 }, .decoded = 128 },
        .{ .encoded = &.{ 0x2f, 0xff, 0xff, 1, 0, 107 }, .decoded = 128 },
    }) |corrupt| {
        std.mem.writeInt(u32, image.items[corrupt_off..][0..4], @intCast(corrupt.encoded.len), .little);
        std.mem.writeInt(u32, image.items[corrupt_off + 4 ..][0..4], corrupt.decoded, .little);
        @memcpy(image.items[corrupt_off + 8 ..][0..corrupt.encoded.len], corrupt.encoded);
        try std.testing.expectError(error.CorruptFile, reader.getDoc(a, 64));
        try std.testing.expectEqual(@as(u32, 0), reader.cached_block);
        try std.testing.expectEqual(cached_ptr, reader.cached_bytes.ptr);
        try std.testing.expectEqual(cached_len, reader.cached_bytes.len);
        try std.testing.expectEqual(cached_count, reader.cache.count());
        try std.testing.expectEqual(cached_bytes, reader.cache_bytes);
        try std.testing.expectEqual(cache_misses, reader.cache_misses);
        try std.testing.expectEqual(decoded_bytes, reader.decoded_bytes);
        const preserved = try reader.getDoc(a, 0);
        defer Case.release(a, preserved);
        try std.testing.expectEqual(@as(u32, 0), getU32(preserved[0].value, 0));
        try std.testing.expectEqual(@as(u32, 0), getU32(again[0].value, 0));
    }
    @memcpy(image.items[corrupt_off..][0..16], &saved_header);

    // A block larger than the LRU allowance remains readable as one working
    // block; it neither grows the LRU nor invalidates independent results.
    reader.cache_limit_bytes = 1;
    const oversized = try reader.getDoc(a, 128);
    defer Case.release(a, oversized);
    try std.testing.expectEqual(@as(u32, 128), getU32(oversized[0].value, 0));
    try std.testing.expectEqual(@as(usize, 0), reader.cache_bytes);
    try std.testing.expectEqual(@as(u32, 0), reader.cache.count());
}

test "stored spare private reuses capacity and preserves independent results" {
    const a = std.testing.allocator;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    var sink = ListSink{ .list = &image, .gpa = a };
    var writer = try DocStoreWriter.init(a, sink.sink());
    defer writer.deinit();
    var value: [9000]u8 = @splat('x');
    // Each >8KiB record starts its own ordinary block. The 129th distinct
    // block hits the existing 128-entry ceiling while byte capacity has room.
    for (0..130) |doc| {
        std.mem.writeInt(u32, value[0..4], @intCast(doc), .little);
        try writer.addDoc(&.{.{ .field_id = 0, .value = value[0..if (doc == 129) 8500 else value.len] }});
    }
    try writer.finish();
    var reader = try DocStoreReader.init(a, image.items);
    defer reader.deinit();
    reader.cache_limit_bytes = 8 * 1024 * 1024;
    const held = try reader.getDoc(a, 0);
    defer {
        for (held) |field| a.free(field.value);
        a.free(held);
    }
    for (1..129) |doc| {
        const fields = try reader.getDoc(a, @intCast(doc));
        defer {
            for (fields) |field| a.free(field.value);
            a.free(fields);
        }
        try std.testing.expectEqual(@as(u32, @intCast(doc)), getU32(fields[0].value, 0));
        try std.testing.expectEqual(@as(usize, 9000), fields[0].value.len);
    }
    const capacity = 2 + 2 + 2 + 9000;
    const spare = reader.spare_bytes;
    try std.testing.expectEqual(@as(usize, capacity), spare.len);
    try std.testing.expectEqual(@as(usize, 129 * capacity), reader.cache_bytes);
    const smaller = try reader.getDoc(a, 129);
    defer {
        for (smaller) |field| a.free(field.value);
        a.free(smaller);
    }
    try std.testing.expectEqual(@as(u32, 129), getU32(smaller[0].value, 0));
    try std.testing.expectEqual(@as(usize, 8500), smaller[0].value.len);
    try std.testing.expectEqualSlices(u8, &@as([8496]u8, @splat('x')), smaller[0].value[4..]);
    try std.testing.expectEqual(spare.ptr, reader.cached_bytes.ptr);
    try std.testing.expectEqual(@as(usize, capacity), reader.cached_capacity);
    try std.testing.expectEqual(@as(usize, 2 + 2 + 2 + 8500), reader.cached_bytes.len);
    try std.testing.expectEqual(@as(usize, 129 * capacity), reader.cache_bytes);
    try std.testing.expectEqual(@as(u32, 0), getU32(held[0].value, 0));
    try std.testing.expectEqualSlices(u8, &@as([8996]u8, @splat('x')), held[0].value[4..]);
}

test "stored spare reused private decode failure preserves live cache and borrow" {
    const a = std.testing.allocator;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    var sink = ListSink{ .list = &image, .gpa = a };
    var writer = try DocStoreWriter.init(a, sink.sink());
    defer writer.deinit();
    var value: [10000]u8 = @splat('y');
    for (0..131) |doc| {
        std.mem.writeInt(u32, value[0..4], @intCast(doc), .little);
        try writer.addDoc(&.{.{ .field_id = 0, .value = value[0..if (doc == 130) value.len else 9000] }});
    }
    try writer.finish();
    var failing = std.testing.FailingAllocator.init(a, .{});
    var reader = try DocStoreReader.init(failing.allocator(), image.items);
    defer reader.deinit();
    reader.cache_limit_bytes = 8 * 1024 * 1024;
    for (0..129) |doc| {
        const fields = try reader.getDoc(a, @intCast(doc));
        defer {
            for (fields) |field| a.free(field.value);
            a.free(fields);
        }
        try std.testing.expectEqual(@as(u32, @intCast(doc)), getU32(fields[0].value, 0));
    }
    const spare = reader.spare_bytes;
    const borrow = reader.cached_bytes;
    const head = reader.cache_head;
    const tail = reader.cache_tail;
    const capacity = reader.cache_bytes;
    const misses = reader.cache_misses;
    const decoded = reader.decoded_bytes;
    const off: usize = @intCast(try reader.blockOffset(129));
    const saved = image.items[off..][0..16].*;
    for ([_]struct { encoded: []const u8, decoded: u32 }{
        .{ .encoded = &.{ 0x10, 'a', 0, 0 }, .decoded = 128 },
        .{ .encoded = &.{ 0x2f, 0xff, 0xff, 1, 0, 107 }, .decoded = 128 },
    }) |corrupt| {
        std.mem.writeInt(u32, image.items[off..][0..4], @intCast(corrupt.encoded.len), .little);
        std.mem.writeInt(u32, image.items[off + 4 ..][0..4], corrupt.decoded, .little);
        @memcpy(image.items[off + 8 ..][0..corrupt.encoded.len], corrupt.encoded);
        try std.testing.expectError(error.CorruptFile, reader.getDoc(a, 129));
        try std.testing.expectEqual(@as(u32, 128), reader.cached_block);
        try std.testing.expectEqual(borrow.ptr, reader.cached_bytes.ptr);
        try std.testing.expectEqual(borrow.len, reader.cached_bytes.len);
        try std.testing.expectEqual(head, reader.cache_head);
        try std.testing.expectEqual(tail, reader.cache_tail);
        try std.testing.expectEqual(@as(u32, 128), reader.cache.count());
        try std.testing.expectEqual(capacity, reader.cache_bytes);
        try std.testing.expectEqual(spare.ptr, reader.spare_bytes.ptr);
        try std.testing.expectEqual(spare.len, reader.spare_bytes.len);
        try std.testing.expectEqual(misses, reader.cache_misses);
        try std.testing.expectEqual(decoded, reader.decoded_bytes);
        const preserved = try reader.getDoc(a, 128);
        defer {
            for (preserved) |field| a.free(field.value);
            a.free(preserved);
        }
        try std.testing.expectEqual(@as(u32, 128), getU32(preserved[0].value, 0));
        try std.testing.expectEqualSlices(u8, &@as([8996]u8, @splat('y')), preserved[0].value[4..]);
    }
    @memcpy(image.items[off..][0..16], &saved);
    // An incompatible private spare is released before a fresh allocation.
    // Allocation failure must not retire any live entry or current borrow.
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, reader.getDoc(a, 130));
    try std.testing.expectEqual(@as(usize, 0), reader.spare_bytes.len);
    try std.testing.expectEqual(capacity - spare.len, reader.cache_bytes);
    try std.testing.expectEqual(borrow.ptr, reader.cached_bytes.ptr);
    try std.testing.expectEqual(@as(u32, 128), reader.cached_block);
    try std.testing.expectEqual(head, reader.cache_head);
    try std.testing.expectEqual(tail, reader.cache_tail);
    try std.testing.expectEqual(@as(u32, 128), reader.cache.count());
    try std.testing.expectEqual(misses, reader.cache_misses);
    try std.testing.expectEqual(decoded, reader.decoded_bytes);
}

// Test allocator implementation: public Allocator.free still poisons before
// reaching this vtable. Forwarding raw calls here does not bypass product free.
const SpareTestTracker = struct {
    const Record = struct { ptr: [*]u8, len: usize, alignment: std.mem.Alignment };
    backing: Allocator,
    records: [512]?Record = @splat(null),
    live: usize = 0,
    peak: usize = 0,
    allocations: usize = 0,
    frees: usize = 0,

    fn allocator(self: *SpareTestTracker) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
    }
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *SpareTestTracker = @ptrCast(@alignCast(context));
        for (&self.records) |*slot| {
            if (slot.* != null) continue;
            const ptr = self.backing.rawAlloc(len, alignment, ra) orelse return null;
            slot.* = .{ .ptr = ptr, .len = len, .alignment = alignment };
            self.live += len;
            self.peak = @max(self.peak, self.live);
            self.allocations += 1;
            return ptr;
        }
        @panic("test allocation ledger exhausted");
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *SpareTestTracker = @ptrCast(@alignCast(context));
        for (&self.records) |*slot| {
            if (slot.*) |record| {
                if (record.ptr != memory.ptr) continue;
                std.debug.assert(record.len == memory.len);
                std.debug.assert(record.alignment == alignment);
                self.live -= record.len;
                self.frees += 1;
                slot.* = null;
                self.backing.rawFree(memory, alignment, ra);
                return;
            }
        }
        @panic("unknown or repeated decoded allocation release");
    }
    fn findAllocation(self: *const SpareTestTracker, ptr: [*]u8) ?Record {
        for (self.records) |slot| if (slot) |item| {
            if (item.ptr == ptr) return item;
        };
        return null;
    }
    fn check(self: *const SpareTestTracker, reader: *const DocStoreReader) !void {
        var capacity = reader.spare_bytes.len;
        if (reader.spare_bytes.len != 0) {
            const spare = self.findAllocation(reader.spare_bytes.ptr) orelse return error.MissingAllocation;
            try std.testing.expectEqual(spare.len, reader.spare_bytes.len);
            try std.testing.expect(spare.len <= store_block_bytes);
        }
        var entries = reader.cache.valueIterator();
        while (entries.next()) |entry| {
            const owner = self.findAllocation(entry.bytes.ptr) orelse return error.MissingAllocation;
            try std.testing.expectEqual(owner.len, entry.capacity);
            try std.testing.expect(entry.bytes.len <= entry.capacity);
            if (reader.spare_bytes.len != 0) try std.testing.expect(entry.bytes.ptr != reader.spare_bytes.ptr);
            capacity += entry.capacity;
        }
        try std.testing.expectEqual(capacity, reader.cache_bytes);
        try std.testing.expect(capacity <= reader.cache_limit_bytes);
        try std.testing.expect(reader.cache.count() <= 128);
        if (reader.cached_bytes.len != 0) {
            const current = self.findAllocation(reader.cached_bytes.ptr) orelse return error.MissingAllocation;
            try std.testing.expectEqual(current.len, reader.cached_capacity);
            try std.testing.expect(reader.cached_bytes.len <= reader.cached_capacity);
            if (reader.cached_owned) {
                if (reader.spare_bytes.len != 0) try std.testing.expect(reader.cached_bytes.ptr != reader.spare_bytes.ptr);
            } else {
                const entry = reader.cache.get(reader.cached_block) orelse return error.MissingCurrentEntry;
                try std.testing.expectEqual(entry.bytes.ptr, reader.cached_bytes.ptr);
                try std.testing.expectEqual(entry.bytes.len, reader.cached_bytes.len);
                try std.testing.expectEqual(entry.capacity, reader.cached_capacity);
            }
        }
    }
};

fn spareTestImage(a: Allocator, lengths: []const usize) ![]u8 {
    var image: std.ArrayList(u8) = .empty;
    errdefer image.deinit(a);
    var sink = ListSink{ .list = &image, .gpa = a };
    var writer = try DocStoreWriter.init(a, sink.sink());
    defer writer.deinit();
    const payload = try a.alloc(u8, 17000);
    defer a.free(payload);
    @memset(payload, 'z');
    for (lengths, 0..) |len, doc| {
        std.mem.writeInt(u32, payload[0..4], @intCast(doc), .little);
        try writer.addDoc(&.{.{ .field_id = 0, .value = payload[0..len] }});
    }
    try writer.finish();
    return image.toOwnedSlice(a);
}
fn spareTestRead(reader: *DocStoreReader, doc: u32, length: usize) !void {
    const a = std.testing.allocator;
    const fields = try reader.getDoc(a, doc);
    defer {
        for (fields) |field| a.free(field.value);
        a.free(fields);
    }
    try std.testing.expectEqual(@as(usize, 1), fields.len);
    try std.testing.expectEqual(@as(u16, 0), fields[0].field_id);
    try std.testing.expectEqual(length, fields[0].value.len);
    try std.testing.expectEqual(doc, getU32(fields[0].value, 0));
    for (fields[0].value[4..]) |byte| try std.testing.expectEqual(@as(u8, 'z'), byte);
}

test "stored spare tracked capacity release size and zero tiny oversized budgets" {
    const a = std.testing.allocator;
    var lengths: [131]usize = @splat(9000);
    lengths[129] = 8500;
    lengths[130] = 17000;
    const image = try spareTestImage(a, &lengths);
    defer a.free(image);
    for ([_]usize{ 0, 1, 2 * 9006, 8 * 1024 * 1024 }) |budget| {
        var tracker = SpareTestTracker{ .backing = a };
        var reader = try DocStoreReader.init(tracker.allocator(), image);
        var live = true;
        defer if (live) reader.deinit();
        reader.cache_limit_bytes = budget;
        for (0..129) |doc| {
            try spareTestRead(&reader, @intCast(doc), lengths[doc]);
            try tracker.check(&reader);
        }
        const previous_live = tracker.live;
        const previous_allocations = tracker.allocations;
        const had_spare = reader.spare_bytes.len != 0;
        tracker.peak = tracker.live;
        try spareTestRead(&reader, 129, lengths[129]);
        try tracker.check(&reader);
        if (had_spare) {
            // Return values use a separate allocator; this is exact reader work.
            try std.testing.expectEqual(previous_allocations, tracker.allocations);
            try std.testing.expectEqual(previous_live, tracker.peak);
            try std.testing.expectEqual(@as(usize, 9006), reader.cached_capacity);
            try std.testing.expectEqual(@as(usize, 8506), reader.cached_bytes.len);
        }
        const before_large = tracker.live;
        const private_capacity = reader.spare_bytes.len;
        tracker.peak = tracker.live;
        try spareTestRead(&reader, 130, lengths[130]);
        try tracker.check(&reader);
        try std.testing.expectEqual(@as(usize, 0), reader.spare_bytes.len);
        // 17000 requires a three-byte length varint; no hidden capacity reuse.
        try std.testing.expectEqual(@as(usize, 17007), reader.cached_capacity);
        try std.testing.expect(tracker.peak <= @max(before_large, before_large - private_capacity + 17007));
        reader.deinit();
        live = false;
        try std.testing.expectEqual(@as(usize, 0), tracker.live);
        try std.testing.expectEqual(tracker.allocations, tracker.frees);
    }
}

test "stored spare tiny budget failed decode allocation preserves working owner" {
    const a = std.testing.allocator;
    const lengths = [_]usize{ 9000, 10000 };
    const image = try spareTestImage(a, &lengths);
    defer a.free(image);
    for ([_]usize{ 0, 1, 8999 }) |budget| {
        var tracker = SpareTestTracker{ .backing = a };
        var failing = std.testing.FailingAllocator.init(tracker.allocator(), .{});
        var reader = try DocStoreReader.init(failing.allocator(), image);
        var live = true;
        defer if (live) reader.deinit();
        reader.cache_limit_bytes = budget;
        try spareTestRead(&reader, 0, lengths[0]);
        const current = reader.cached_bytes;
        const allocated = tracker.live;
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, reader.getDoc(a, 1));
        try std.testing.expectEqual(current.ptr, reader.cached_bytes.ptr);
        try std.testing.expectEqual(current.len, reader.cached_bytes.len);
        try std.testing.expectEqual(allocated, tracker.live);
        try std.testing.expect(reader.cached_owned);
        try std.testing.expectEqual(@as(usize, 0), reader.cache_bytes);
        try std.testing.expectEqual(@as(usize, 0), reader.spare_bytes.len);
        try spareTestRead(&reader, 0, lengths[0]);
        try tracker.check(&reader);
        reader.deinit();
        live = false;
        try std.testing.expectEqual(@as(usize, 0), tracker.live);
        try std.testing.expectEqual(tracker.allocations, tracker.frees);
    }
}

// Independent exact-size LRU model of the previous cache policy. It uses
// fixture record lengths and a plain queue, not reader/codec lookup helpers.
const SpareTestExactLru = struct {
    ids: [128]u32 = undefined,
    lengths: [128]usize = undefined,
    count: usize = 0,
    bytes: usize = 0,
    fn access(self: *SpareTestExactLru, doc: u32, len: usize, budget: usize) bool {
        for (self.ids[0..self.count], 0..) |id, at| {
            if (id != doc) continue;
            const held_len = self.lengths[at];
            std.mem.copyForwards(u32, self.ids[at .. self.count - 1], self.ids[at + 1 .. self.count]);
            std.mem.copyForwards(usize, self.lengths[at .. self.count - 1], self.lengths[at + 1 .. self.count]);
            self.ids[self.count - 1] = doc;
            self.lengths[self.count - 1] = held_len;
            return true;
        }
        while (self.count == 128 or self.bytes + len > budget) {
            self.bytes -= self.lengths[0];
            std.mem.copyForwards(u32, self.ids[0 .. self.count - 1], self.ids[1..self.count]);
            std.mem.copyForwards(usize, self.lengths[0 .. self.count - 1], self.lengths[1..self.count]);
            self.count -= 1;
        }
        self.ids[self.count] = doc;
        self.lengths[self.count] = len;
        self.count += 1;
        self.bytes += len;
        return false;
    }
};

test "stored spare near budget capacity reuse loses a modeled cache hit" {
    const a = std.testing.allocator;
    var lengths: [321]usize = undefined;
    @memset(lengths[0..129], 16000);
    @memset(lengths[129..257], 9000);
    @memset(lengths[257..321], 16370);
    const image = try spareTestImage(a, &lengths);
    defer a.free(image);
    var tracker = SpareTestTracker{ .backing = a };
    var reader = try DocStoreReader.init(tracker.allocator(), image);
    var live = true;
    defer if (live) reader.deinit();
    const budget = 129 * 16006;
    reader.cache_limit_bytes = budget;
    var model = SpareTestExactLru{};
    for (lengths, 0..) |len, doc| {
        // All payloads are <16384: independently known two-byte varints.
        try std.testing.expect(!model.access(@intCast(doc), 6 + len, budget));
        try spareTestRead(&reader, @intCast(doc), len);
        try tracker.check(&reader);
    }
    try std.testing.expectEqual(@as(usize, 128), model.count);
    try std.testing.expectEqual(@as(u32, 127), reader.cache.count());
    try std.testing.expect(reader.cache.get(193) == null);
    try std.testing.expect(reader.cache.get(194) != null);
    // Exact-size baseline still owns193; the overcapacity candidate evicted it.
    try std.testing.expect(model.access(193, 9006, budget));
    const misses = reader.cache_misses;
    try spareTestRead(&reader, 193, 9000);
    try std.testing.expectEqual(misses + 1, reader.cache_misses);
    try tracker.check(&reader);
    reader.deinit();
    live = false;
    try std.testing.expectEqual(@as(usize, 0), tracker.live);
    try std.testing.expectEqual(tracker.allocations, tracker.frees);
}

test "DocStoreReader.initFromFile reads multi-block and oversized documents without whole-file mmap" {
    const a = std.testing.allocator;
    const io_handle = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    var ls = ListSink{ .list = &image, .gpa = a };
    var w = try DocStoreWriter.init(a, ls.sink());
    defer w.deinit();
    const big = try a.alloc(u8, 40 * 1024);
    defer a.free(big);
    @memset(big, 'Z');
    var buf: [64]u8 = undefined;
    for (0..150) |i| {
        if (i == 77) {
            try w.addDoc(&.{.{ .field_id = 2, .value = big }});
        } else {
            const txt = std.fmt.bufPrint(&buf, "paged-doc-{d}", .{i}) catch unreachable;
            try w.addDoc(&.{.{ .field_id = 0, .value = txt }});
        }
    }
    try w.finish();

    try tmp.dir.writeFile(io_handle, .{ .sub_path = "seg.store", .data = image.items });
    const f = try tmp.dir.openFile(io_handle, "seg.store", .{ .mode = .read_only });
    var reader = DocStoreReader.initFromFile(a, io_handle, f, image.items.len) catch |err| {
        f.close(io_handle);
        return err;
    };
    defer reader.deinit();
    reader.cache_limit_bytes = 2 * store_block_bytes;

    for ([_]u32{ 0, 63, 64, 76, 77, 78, 149 }) |doc| {
        const fields = try reader.getDoc(a, doc);
        defer {
            for (fields) |fld| a.free(fld.value);
            a.free(fields);
        }
        try std.testing.expectEqual(@as(usize, 1), fields.len);
        if (doc == 77) {
            try std.testing.expectEqual(@as(u16, 2), fields[0].field_id);
            try std.testing.expectEqualSlices(u8, big, fields[0].value);
        } else {
            const expect = std.fmt.bufPrint(&buf, "paged-doc-{d}", .{doc}) catch unreachable;
            try std.testing.expectEqual(@as(u16, 0), fields[0].field_id);
            try std.testing.expectEqualStrings(expect, fields[0].value);
        }
    }
    const raw0 = try reader.readRawBlock(a, 0);
    defer if (raw0.owned) a.free(raw0.bytes);
    try std.testing.expect(raw0.owned);
    try std.testing.expect(raw0.bytes.len > 8);
}

test "ZS-362 DocStoreReader.initFromFile rejects corrupt footer_off before allocating footer buffer" {
    const a = std.testing.allocator;
    const io_handle = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Craft a 1 MiB file with valid header and tail footer_off=6 pointing at bogus num_blocks.
    const size: usize = 1024 * 1024;
    const raw = try a.alloc(u8, size);
    defer a.free(raw);
    @memset(raw, 0);
    std.mem.writeInt(u32, raw[0..4], magic_store, .little);
    std.mem.writeInt(u16, raw[4..6], @import("io.zig").format_version, .little);
    std.mem.writeInt(u32, raw[6..10], 1, .little); // num_blocks = 1 => expected footer_len = 28 != 1 MiB - 6
    std.mem.writeInt(u32, raw[10..14], 1, .little);
    std.mem.writeInt(u64, raw[size - 8 ..][0..8], 6, .little);

    try tmp.dir.writeFile(io_handle, .{ .sub_path = "corrupt.store", .data = raw });
    const f = try tmp.dir.openFile(io_handle, "corrupt.store", .{ .mode = .read_only });
    defer f.close(io_handle);
    var zero_alloc = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.CorruptFile, DocStoreReader.initFromFile(zero_alloc.allocator(), io_handle, f, size));
    try std.testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
}
