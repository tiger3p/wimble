//! Mutable in-memory postings backed by a chunked bump arena (`PostingArena`)
//! and exponentially-growing unrolled linked blocks of delta-VByte postings
//! (Tantivy `stacker` model). Eliminates per-term heap allocations and cuts
//! active RAM per posting by 4–6x while preserving exact memory accounting and
//! atomic OOM rollback on promotion/append.
const term_dict_codec = @import("../../storage/terms.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Chunked bump arena storing 4-byte aligned variable-sized posting blocks
/// (16..4096 B). Chunks grow 4 KiB -> 8 KiB -> 16 KiB -> 32 KiB -> 64 KiB so
/// tiny fields pay minimal overhead while large text fields amortize to 64 KiB
/// slabs. Addresses are compact 32-bit `(chunk_idx << 14) | (byte_off >> 2)`
/// handles covering up to 16 GiB per field with O(chunks) teardown.
pub const PostingArena = struct {
    pub const null_addr: u32 = std.math.maxInt(u32);
    pub const min_chunk_bytes: usize = 4 * 1024;
    pub const max_chunk_bytes: usize = 64 * 1024;
    pub const min_block_bytes: u16 = 16;
    pub const max_block_bytes: u16 = 4096;
    const offset_bits: u5 = 14; // (1 << 14) * 4 == 64 KiB
    const offset_mask: u32 = (1 << offset_bits) - 1;

    chunks: std.ArrayList([]u8) = .empty,
    cur_used: usize = 0,
    chunk_bytes_total: usize = 0,

    pub const Mark = struct {
        chunks_len: usize,
        cur_used: usize,
    };

    pub fn mark(self: *const PostingArena) Mark {
        return .{ .chunks_len = self.chunks.items.len, .cur_used = self.cur_used };
    }

    pub fn rewind(self: *PostingArena, gpa: Allocator, saved: Mark) void {
        while (self.chunks.items.len > saved.chunks_len) {
            const chunk = self.chunks.pop().?;
            self.chunk_bytes_total -= chunk.len;
            gpa.free(chunk);
        }
        self.cur_used = saved.cur_used;
        if (self.chunks.items.len == 0 and self.chunks.capacity != 0) {
            self.chunks.deinit(gpa);
            self.chunks = .empty;
        }
    }

    pub fn deinit(self: *PostingArena, gpa: Allocator) void {
        for (self.chunks.items) |chunk| gpa.free(chunk);
        self.chunks.deinit(gpa);
        self.* = .{};
    }

    pub fn memoryUsage(self: *const PostingArena) usize {
        return self.chunk_bytes_total + self.chunks.capacity * @sizeOf([]u8);
    }

    fn nextChunkSize(self: *const PostingArena) usize {
        if (self.chunks.items.len == 0) return min_chunk_bytes;
        const last = self.chunks.items[self.chunks.items.len - 1].len;
        return @min(max_chunk_bytes, last * 2);
    }

    pub fn allocBlock(self: *PostingArena, gpa: Allocator, size: u16) !u32 {
        std.debug.assert(size >= min_block_bytes and size <= max_block_bytes and (size & 3) == 0);
        if (self.chunks.items.len == 0 or self.chunks.items[self.chunks.items.len - 1].len - self.cur_used < size) {
            const chunk_len = @max(self.nextChunkSize(), @as(usize, size));
            try self.chunks.ensureUnusedCapacity(gpa, 1);
            const chunk = try gpa.alloc(u8, chunk_len);
            self.chunks.appendAssumeCapacity(chunk);
            self.chunk_bytes_total += chunk_len;
            self.cur_used = 0;
        }
        const chunk_idx = self.chunks.items.len - 1;
        const max_chunks: usize = (@as(usize, 1) << (32 - @as(u6, offset_bits))) - 1;
        if (chunk_idx >= max_chunks) return error.OutOfMemory;
        const off = self.cur_used;
        self.cur_used += size;
        const addr: u32 = (@as(u32, @intCast(chunk_idx)) << offset_bits) | @as(u32, @intCast(off >> 2));
        // Initialize next-block trailer to null_addr.
        const blk = self.slice(addr, size);
        std.mem.writeInt(u32, blk[size - 4 ..][0..4], null_addr, .little);
        return addr;
    }

    pub inline fn slice(self: *const PostingArena, addr: u32, len: usize) []u8 {
        const chunk = self.chunks.items[addr >> offset_bits];
        const off: usize = @as(usize, addr & offset_mask) << 2;
        return chunk[off..][0..len];
    }
};

inline fn encodeVarint64(val: u64, out: *[10]u8) usize {
    var v = val;
    var n: usize = 0;
    while (v >= 0x80) : (v >>= 7) {
        out[n] = @as(u8, @truncate(v)) | 0x80;
        n += 1;
    }
    out[n] = @truncate(v);
    return n + 1;
}

inline fn nextBlockCap(cap: u16) u16 {
    if (cap == 0) return PostingArena.min_block_bytes;
    return @min(PostingArena.max_block_bytes, cap * 2);
}

pub const TermData = union(enum) {
    empty,
    small: Small,
    multiple: Multiple,

    // Keep the first 1-2 cross-document postings inline in the same slot size
    // as `Multiple` so rare terms consume zero arena blocks.
    const Small = struct {
        const doc_capacity = 2;
        const pos_capacity = (@sizeOf(Multiple) - 2 - 2 * doc_capacity * @sizeOf(u32)) / @sizeOf(u32);
        ids: [doc_capacity]u32 = undefined,
        freqs: [doc_capacity]u32 = undefined,
        pos: [pos_capacity]u32 = undefined,
        docs: u8 = 0,
        positions: u8 = 0,

        pub fn view(self: *const Small) struct { docids: []const u32, freqs: []const u32, positions: []const u32 } {
            return .{ .docids = self.ids[0..self.docs], .freqs = self.freqs[0..self.docs], .positions = self.pos[0..self.positions] };
        }
        inline fn tryAppend(self: *Small, doc: u32, frequency: u32, positions: []const u32, repeated: bool) !bool {
            if ((!repeated and self.docs == doc_capacity) or positions.len > pos_capacity - self.positions) return false;
            if (repeated) {
                self.freqs[self.docs - 1] = try std.math.add(u32, self.freqs[self.docs - 1], frequency);
            } else {
                self.ids[self.docs] = doc;
                self.freqs[self.docs] = frequency;
                self.docs += 1;
            }
            @memcpy(self.pos[self.positions..][0..positions.len], positions);
            self.positions += @intCast(positions.len);
            return true;
        }
    };
    comptime {
        if (@sizeOf(Small) > @sizeOf(Multiple)) @compileError("inline postings exceed existing entry size");
    }

    /// Arena-backed exponentially unrolled linked list of delta-VByte postings.
    /// - Without positions: closed docs emit `varint64((doc_delta << 1) | (freq==1))`
    ///   plus optional `varint64(freq - 1)`; the open doc lives inline in
    ///   `(last_doc, last_frequency)` so repeated tokens need zero writes.
    /// - With positions: each doc emits `varint64(doc_delta)` followed by
    ///   `varint64(pos_delta + 1)` per position, terminated by `0x00` when the
    ///   next document opens (last document ends at stream tail).
    pub const Multiple = struct {
        head_addr: u32 = PostingArena.null_addr,
        tail_addr: u32 = PostingArena.null_addr,
        tail_pos: u16 = 0,
        tail_cap: u16 = 0,
        docs: u32 = 0,
        last_doc: u32 = 0,
        prev_flushed_doc: u32 = 0,
        last_frequency: u32 = 0,
        last_pos: u32 = 0,

        fn writeBytes(self: *Multiple, arena: *PostingArena, gpa: Allocator, bytes: []const u8) !void {
            var remaining = bytes;
            while (remaining.len > 0) {
                if (self.tail_addr == PostingArena.null_addr or self.tail_pos == self.tail_cap - 4) {
                    const cap = nextBlockCap(self.tail_cap);
                    const next_addr = try arena.allocBlock(gpa, cap);
                    if (self.tail_addr == PostingArena.null_addr) {
                        self.head_addr = next_addr;
                    } else {
                        const prev_blk = arena.slice(self.tail_addr, self.tail_cap);
                        std.mem.writeInt(u32, prev_blk[self.tail_cap - 4 ..][0..4], next_addr, .little);
                    }
                    self.tail_addr = next_addr;
                    self.tail_cap = cap;
                    self.tail_pos = 0;
                }
                const avail: usize = (self.tail_cap - 4) - self.tail_pos;
                const take = @min(avail, remaining.len);
                const blk = arena.slice(self.tail_addr, self.tail_cap);
                @memcpy(blk[self.tail_pos..][0..take], remaining[0..take]);
                self.tail_pos += @intCast(take);
                remaining = remaining[take..];
            }
        }

        inline fn writeVarint(self: *Multiple, arena: *PostingArena, gpa: Allocator, val: u64) !void {
            if (self.tail_addr != PostingArena.null_addr) {
                const limit = self.tail_cap - 4;
                if (limit - self.tail_pos >= 10) {
                    const blk = arena.slice(self.tail_addr, self.tail_cap);
                    var v = val;
                    var p: usize = self.tail_pos;
                    while (v >= 0x80) : (v >>= 7) {
                        blk[p] = @as(u8, @truncate(v)) | 0x80;
                        p += 1;
                    }
                    blk[p] = @truncate(v);
                    self.tail_pos = @intCast(p + 1);
                    return;
                }
            }
            var buf: [10]u8 = undefined;
            const n = encodeVarint64(val, &buf);
            try self.writeBytes(arena, gpa, buf[0..n]);
        }

        fn restoreLinkOnError(saved: Multiple, arena: *const PostingArena) void {
            if (saved.tail_addr != PostingArena.null_addr) {
                const blk = arena.slice(saved.tail_addr, saved.tail_cap);
                std.mem.writeInt(u32, blk[saved.tail_cap - 4 ..][0..4], PostingArena.null_addr, .little);
            }
        }

        pub fn append(self: *Multiple, arena: *PostingArena, gpa: Allocator, doc: u32, frequency: u32, positions: []const u32, with_positions: bool, repeated: bool) !void {
            const next_frequency = if (repeated) try std.math.add(u32, self.last_frequency, frequency) else frequency;
            if (!with_positions and repeated) {
                self.last_frequency = next_frequency;
                return;
            }
            // Hot fast-path for single-token positional append (no OOM possible
            // when the current tail block already has >= 12 free bytes: at most
            // 1B doc separator + 5B u32 doc_delta + 6B u32+1 pos_delta).
            if (with_positions and positions.len == 1 and self.tail_addr != PostingArena.null_addr and (!repeated or self.last_frequency > 0)) {
                const limit: usize = self.tail_cap - 4;
                const avail: usize = limit - self.tail_pos;
                if (avail >= 12) {
                    const blk = arena.slice(self.tail_addr, self.tail_cap);
                    var p: usize = self.tail_pos;
                    const pos_val = positions[0];
                    if (!repeated) {
                        if (self.docs != 0) {
                            blk[p] = 0;
                            p += 1;
                        }
                        var d: u64 = if (self.docs == 0) doc else doc - self.last_doc;
                        while (d >= 0x80) : (d >>= 7) {
                            blk[p] = @as(u8, @truncate(d)) | 0x80;
                            p += 1;
                        }
                        blk[p] = @truncate(d);
                        p += 1;
                        var pv: u64 = @as(u64, pos_val) + 1;
                        while (pv >= 0x80) : (pv >>= 7) {
                            blk[p] = @as(u8, @truncate(pv)) | 0x80;
                            p += 1;
                        }
                        blk[p] = @truncate(pv);
                        p += 1;
                        self.tail_pos = @intCast(p);
                        self.last_doc = doc;
                        self.docs += 1;
                        self.last_pos = pos_val;
                        self.last_frequency = 1;
                    } else {
                        var pv: u64 = @as(u64, pos_val - self.last_pos) + 1;
                        while (pv >= 0x80) : (pv >>= 7) {
                            blk[p] = @as(u8, @truncate(pv)) | 0x80;
                            p += 1;
                        }
                        blk[p] = @truncate(pv);
                        p += 1;
                        self.tail_pos = @intCast(p);
                        self.last_pos = pos_val;
                        self.last_frequency += 1;
                    }
                    return;
                }
            }
            const saved_self = self.*;
            const saved_arena = arena.mark();
            errdefer {
                arena.rewind(gpa, saved_arena);
                restoreLinkOnError(saved_self, arena);
                self.* = saved_self;
            }
            if (!with_positions) {
                if (self.docs != 0) {
                    const doc_delta: u32 = if (self.docs == 1) self.last_doc else self.last_doc - self.prev_flushed_doc;
                    const tag: u64 = (@as(u64, doc_delta) << 1) | @intFromBool(self.last_frequency == 1);
                    try self.writeVarint(arena, gpa, tag);
                    if (self.last_frequency > 1) try self.writeVarint(arena, gpa, self.last_frequency - 1);
                    self.prev_flushed_doc = self.last_doc;
                }
                self.last_doc = doc;
                self.last_frequency = next_frequency;
                self.docs += 1;
            } else {
                if (!repeated) {
                    if (self.docs != 0) try self.writeBytes(arena, gpa, &.{0});
                    const doc_delta: u32 = if (self.docs == 0) doc else doc - self.last_doc;
                    try self.writeVarint(arena, gpa, doc_delta);
                    self.last_doc = doc;
                    self.docs += 1;
                    self.last_pos = 0;
                    self.last_frequency = 0;
                }
                for (positions) |p| {
                    const delta: u64 = if (self.last_frequency == 0) p else p - self.last_pos;
                    try self.writeVarint(arena, gpa, delta + 1);
                    self.last_pos = p;
                    self.last_frequency += 1;
                }
            }
        }

        pub const Row = struct {
            doc: u32,
            frequency: u32,
            positions: []const u32,
        };

        pub const Rows = struct {
            arena: *const PostingArena,
            cur_blk: []const u8,
            blk_addr: u32,
            blk_cap: u16,
            blk_pos: u16,
            tail_addr: u32,
            tail_pos: u16,
            remaining: u32,
            cur_doc: u32 = 0,
            first_doc: bool = true,
            final_doc: u32,
            final_frequency: u32,
            with_positions: bool,
            pos_buf: *std.ArrayList(u32),
            pos_alloc: Allocator,

            inline fn atEnd(self: *const Rows) bool {
                if (self.blk_addr == PostingArena.null_addr) return true;
                return self.blk_addr == self.tail_addr and self.blk_pos >= self.tail_pos;
            }

            inline fn readByte(self: *Rows) u8 {
                if (self.blk_pos == self.blk_cap - 4) {
                    self.blk_addr = std.mem.readInt(u32, self.cur_blk[self.blk_cap - 4 ..][0..4], .little);
                    self.blk_cap = nextBlockCap(self.blk_cap);
                    self.cur_blk = self.arena.slice(self.blk_addr, self.blk_cap);
                    self.blk_pos = 0;
                }
                const b = self.cur_blk[self.blk_pos];
                self.blk_pos += 1;
                return b;
            }

            inline fn readVarint64(self: *Rows) u64 {
                var result: u64 = 0;
                var shift: u6 = 0;
                while (true) {
                    const b = self.readByte();
                    result |= @as(u64, b & 0x7f) << shift;
                    if ((b & 0x80) == 0) return result;
                    shift += 7;
                }
            }

            pub fn next(self: *Rows) Allocator.Error!?Row {
                if (self.remaining == 0) return null;
                self.remaining -= 1;
                if (!self.with_positions) {
                    if (self.remaining == 0) {
                        return .{ .doc = self.final_doc, .frequency = self.final_frequency, .positions = &.{} };
                    }
                    const tag = self.readVarint64();
                    const doc_delta: u32 = @intCast(tag >> 1);
                    self.cur_doc = if (self.first_doc) doc_delta else self.cur_doc + doc_delta;
                    self.first_doc = false;
                    const freq: u32 = if ((tag & 1) != 0) 1 else @as(u32, @intCast(self.readVarint64())) + 1;
                    return .{ .doc = self.cur_doc, .frequency = freq, .positions = &.{} };
                }
                const doc_delta: u32 = @intCast(self.readVarint64());
                self.cur_doc = if (self.first_doc) doc_delta else self.cur_doc + doc_delta;
                self.first_doc = false;
                self.pos_buf.clearRetainingCapacity();
                var cur_pos: u32 = 0;
                var first_pos = true;
                while (!self.atEnd()) {
                    const v = self.readVarint64();
                    if (v == 0) break;
                    const delta: u32 = @intCast(v - 1);
                    cur_pos = if (first_pos) delta else cur_pos + delta;
                    first_pos = false;
                    try self.pos_buf.append(self.pos_alloc, cur_pos);
                }
                return .{ .doc = self.cur_doc, .frequency = @intCast(self.pos_buf.items.len), .positions = self.pos_buf.items };
            }
        };

        /// Borrows `arena` and `pos_buf` for read-only traversal during flush.
        pub fn rows(self: *const Multiple, arena: *const PostingArena, with_positions: bool, pos_buf: *std.ArrayList(u32), pos_alloc: Allocator) Rows {
            const init_cap: u16 = if (self.head_addr == PostingArena.null_addr) 0 else PostingArena.min_block_bytes;
            return .{
                .arena = arena,
                .cur_blk = if (self.head_addr == PostingArena.null_addr) &.{} else arena.slice(self.head_addr, init_cap),
                .blk_addr = self.head_addr,
                .blk_cap = init_cap,
                .blk_pos = 0,
                .tail_addr = self.tail_addr,
                .tail_pos = self.tail_pos,
                .remaining = self.docs,
                .final_doc = self.last_doc,
                .final_frequency = self.last_frequency,
                .with_positions = with_positions,
                .pos_buf = pos_buf,
                .pos_alloc = pos_alloc,
            };
        }
    };

    pub fn append(self: *TermData, arena: *PostingArena, gpa: Allocator, doc: u32, pos: u32, with_positions: bool) !void {
        _ = try self.appendDocument(arena, gpa, doc, 1, &.{pos}, with_positions);
    }

    /// One document contribution. Raw inversion uses frequency one; prepared
    /// inversion supplies a complete immutable position slice for the term.
    /// Returns whether this append opened a new document row.
    pub inline fn appendDocument(self: *TermData, arena: *PostingArena, gpa: Allocator, doc: u32, frequency: u32, positions: []const u32, with_positions: bool) !bool {
        std.debug.assert(frequency != 0 and (!with_positions or positions.len == frequency));
        const row = if (with_positions) positions else &.{};
        const repeated = switch (self.*) {
            .empty => false,
            .small => |*v| v.ids[v.docs - 1] == doc,
            .multiple => |*v| {
                const same = v.last_doc == doc;
                try v.append(arena, gpa, doc, frequency, row, with_positions, same);
                return !same;
            },
        };
        if (self.* == .small) {
            if (try self.small.tryAppend(doc, frequency, row, repeated)) return !repeated;
        } else {
            var small: Small = .{};
            if (try small.tryAppend(doc, frequency, row, false)) {
                self.* = .{ .small = small };
                return true;
            }
        }

        try self.promote(arena, gpa, doc, frequency, row, with_positions, repeated);
        return !repeated;
    }

    fn promote(self: *TermData, arena: *PostingArena, gpa: Allocator, doc: u32, frequency: u32, row: []const u32, with_positions: bool, repeated: bool) !void {
        const saved_arena = arena.mark();
        errdefer arena.rewind(gpa, saved_arena);
        var result: Multiple = .{};
        if (self.* == .small) {
            const small = &self.small;
            var cursor: usize = 0;
            for (small.ids[0..small.docs], small.freqs[0..small.docs]) |id, freq| {
                const count: usize = if (with_positions) freq else 0;
                try result.append(arena, gpa, id, freq, small.pos[cursor..][0..count], with_positions, false);
                cursor += count;
            }
        }
        try result.append(arena, gpa, doc, frequency, row, with_positions, repeated);
        self.* = .{ .multiple = result };
    }
};

/// Compact term lookup for indexing. Terms are sorted when a segment is sealed,
/// so the lookup table only stores a hash and dense entry id. Keys and posting
/// values grow together in the dense entry list.
const TermMap = struct {
    const Entry = struct {
        tag_tail: u32,
        key: []const u8,
        value: TermData,
    };
    const Entries = std.MultiArrayList(Entry);
    const Slot = struct {
        hash: u32 = 0,
        entry_plus_one: u32 = 0,
    };
    entries: Entries = .{},
    slots: []Slot = &.{},

    const Tag = struct {
        bits: u64,
        const hashed: u64 = 1 << 63;

        fn init(key: []const u8) Tag {
            if (key.len > 7) return .{ .bits = std.hash.Wyhash.hash(0, key) | hashed };
            const payload: u64 = switch (key.len) {
                0 => 0,
                1 => key[0],
                2, 3 => @as(u64, std.mem.readInt(u16, key[0..2], .little)) |
                    (@as(u64, key[key.len - 1]) << @intCast(8 * (key.len - 1))),
                4...7 => @as(u64, std.mem.readInt(u32, key[0..4], .little)) |
                    (@as(u64, std.mem.readInt(u32, key[key.len - 4 ..][0..4], .little)) << @intCast(8 * (key.len - 4))),
                else => unreachable,
            };
            return .{ .bits = payload | (@as(u64, 1) << @intCast(key.len * 8)) };
        }

        fn mixed(self: Tag) u64 {
            return self.bits *% 0x9e3779b97f4a7c15;
        }
    };

    fn probe(self: *const TermMap, key: []const u8, mixed: u64) usize {
        const h: u32 = @truncate(mixed >> 32);
        const mask = self.slots.len - 1;
        var bucket: usize = h & mask;
        while (true) : (bucket = (bucket + 1) & mask) {
            const slot = self.slots[bucket];
            if (slot.entry_plus_one == 0) return bucket;
            if (slot.hash != h) continue;
            const index = slot.entry_plus_one - 1;
            if (self.entries.items(.tag_tail)[index] != @as(u32, @truncate(mixed))) continue;
            if (key.len <= 7 or std.mem.eql(u8, self.entries.items(.key)[index], key)) return bucket;
        }
    }

    fn insertSlot(slots: []Slot, key_hash: u32, index: usize) void {
        const mask = slots.len - 1;
        var bucket: usize = key_hash & mask;
        while (slots[bucket].entry_plus_one != 0) bucket = (bucket + 1) & mask;
        slots[bucket] = .{ .hash = key_hash, .entry_plus_one = @intCast(index + 1) };
    }

    fn ensureSlotCapacity(self: *TermMap, gpa: Allocator, count: usize) !void {
        if (self.slots.len != 0 and count <= self.slots.len / 2) return;
        var capacity: usize = if (self.slots.len == 0) 64 else std.math.mul(usize, self.slots.len, 2) catch return error.OutOfMemory;
        while (count > capacity / 2) capacity = std.math.mul(usize, capacity, 2) catch return error.OutOfMemory;
        const replacement = try gpa.alloc(Slot, capacity);
        errdefer gpa.free(replacement);
        @memset(replacement, .{});
        for (self.slots) |slot| {
            if (slot.entry_plus_one != 0) insertSlot(replacement, slot.hash, slot.entry_plus_one - 1);
        }
        if (self.slots.len != 0) gpa.free(self.slots);
        self.slots = replacement;
    }

    fn intern(self: *TermMap, gpa: Allocator, arena: Allocator, key: []const u8) !u32 {
        const mixed = Tag.init(key).mixed();
        const h: u32 = @truncate(mixed >> 32);
        var bucket: usize = undefined;
        if (self.slots.len != 0) {
            bucket = self.probe(key, mixed);
            const existing = self.slots[bucket].entry_plus_one;
            if (existing != 0) return existing - 1;
        }
        if (self.entries.len == std.math.maxInt(u32)) return error.OutOfMemory;
        if (self.entries.len >= self.slots.len / 2) {
            try self.ensureSlotCapacity(gpa, self.entries.len + 1);
            bucket = self.probe(key, mixed);
        }
        try self.entries.ensureUnusedCapacity(gpa, 1);
        const owned_key = try arena.dupe(u8, key);
        const index = self.entries.len;
        self.entries.appendAssumeCapacity(.{ .tag_tail = @truncate(mixed), .key = owned_key, .value = .empty });
        self.slots[bucket] = .{ .hash = h, .entry_plus_one = @intCast(index + 1) };
        return @intCast(index);
    }

    pub fn ensureTotalCapacity(self: *TermMap, gpa: Allocator, capacity: usize) !void {
        try self.ensureSlotCapacity(gpa, capacity);
        try self.entries.ensureTotalCapacity(gpa, capacity);
    }

    pub fn keys(self: *const TermMap) []const []const u8 {
        return self.entries.items(.key);
    }

    pub fn values(self: *TermMap) []TermData {
        return self.entries.items(.value);
    }

    fn deinit(self: *TermMap, gpa: Allocator) void {
        self.entries.deinit(gpa);
        if (self.slots.len != 0) gpa.free(self.slots);
        self.* = .{};
    }

    fn memoryUsage(self: *const TermMap) usize {
        return Entries.capacityInBytes(self.entries.capacity) + self.slots.len * @sizeOf(Slot);
    }
};

test "term interning distinguishes binary short keys lengths and shared word prefixes after growth" {
    const a = std.testing.allocator;
    var storage = std.heap.ArenaAllocator.init(a);
    defer storage.deinit();
    var map: TermMap = .{};
    defer map.deinit(a);
    var sample: [10]u8 = @splat(0);
    for (0..sample.len + 1) |len| {
        for (0..if (len == 0) @as(usize, 1) else 256) |suffix| {
            if (len > 0) sample[len - 1] = @intCast(suffix);
            const id = try map.intern(a, storage.allocator(), sample[0..len]);
            try std.testing.expectEqual(if (len == 0) 0 else 1 + (len - 1) * 256 + suffix, id);
        }
        @memset(&sample, 0);
    }
    for (map.keys(), 0..) |key, id| {
        try std.testing.expectEqual(id, try map.intern(a, storage.allocator(), key));
    }
}

pub const FieldMem = struct {
    map: TermMap = .{},
    arena: PostingArena = .{},

    pub fn deinit(self: *FieldMem, gpa: Allocator) void {
        self.arena.deinit(gpa);
        self.map.deinit(gpa);
        self.* = .{};
    }

    pub fn memoryUsage(self: *const FieldMem) usize {
        return @sizeOf(FieldMem) + self.arena.memoryUsage() + self.map.memoryUsage();
    }

    pub fn add(
        self: *FieldMem,
        arena: Allocator,
        gpa: Allocator,
        term: []const u8,
        doc_id: u32,
        pos: u32,
        with_positions: bool,
    ) !void {
        if (term.len > term_dict_codec.max_term_len) return error.TermTooLong;
        const index = try self.map.intern(gpa, arena, term);
        const value = &self.map.values()[index];
        if (with_positions) {
            _ = try value.appendDocument(&self.arena, gpa, doc_id, 1, &.{pos}, true);
        } else {
            _ = try value.appendDocument(&self.arena, gpa, doc_id, 1, &.{}, false);
        }
    }
};

test "writer interleaved posting rows match slice encoding across block boundaries" {
    const codec = @import("../../storage/postings.zig");
    const ListSink = @import("../../storage/io.zig").ListSink;
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |with_positions| {
        var posting_arena: PostingArena = .{};
        defer posting_arena.deinit(a);
        var value: TermData = .empty;
        var pos_scratch: std.ArrayList(u32) = .empty;
        defer pos_scratch.deinit(a);
        var docs: [129]u32 = undefined;
        var freqs: [129]u32 = undefined;
        var positions: [3 * 129]u32 = undefined;
        var used: usize = 0;
        for (&docs, &freqs, 0..) |*doc, *freq, i| {
            doc.* = @intCast(i * 3);
            freq.* = @intCast(i % 3 + 1);
            for (0..freq.*) |j| {
                const p: u32 = @intCast(4 * j + 1);
                try value.append(&posting_arena, a, doc.*, p, with_positions);
                if (with_positions) {
                    positions[used] = p;
                    used += 1;
                }
            }
            const n = i + 1;
            if (n < 127) continue;
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const scratch = arena.allocator();
            var images: [4]std.ArrayList(u8) = @splat(.empty);
            var sinks: [4]@import("../../storage/io.zig").Sink = undefined;
            var lists: [4]ListSink = undefined;
            for (&images, &sinks, &lists) |*image, *sink, *list| {
                list.* = .{ .list = image, .gpa = scratch };
                sink.* = list.sink();
            }
            var workspace = codec.PostingsWorkspace.init(scratch);
            defer workspace.deinit();
            const actual = try codec.writePostingRows(&sinks[0], &sinks[1], &workspace, value.multiple.docs, value.multiple.rows(&posting_arena, with_positions, &pos_scratch, a), with_positions, null);
            const expected = try codec.writePostingsWithWorkspace(&sinks[2], &sinks[3], &workspace, docs[0..n], freqs[0..n], positions[0..used], with_positions, null);
            try std.testing.expectEqual(expected, actual);
            try std.testing.expectEqualSlices(u8, images[2].items, images[0].items);
            try std.testing.expectEqualSlices(u8, images[3].items, images[1].items);
        }
    }
}
