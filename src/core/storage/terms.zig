//! Term dictionary/FST encoding and borrowed traversal; independent of index orchestration.
const allocation_test_mod = @import("../testing/allocations.zig");
const varint = @import("varint.zig");
const io = @import("io.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

const Error = io.Error;
const Sink = io.Sink;
const ListSink = io.ListSink;
const writeHeader = io.writeHeader;
const verifyHeader = io.verifyHeader;
const putU16 = io.putU16;
const putU64 = io.putU64;
const getU16 = io.getU16;
const getU32 = io.getU32;
const getU64 = io.getU64;
const format_version = io.format_version;
const appendPostings = @import("../testing/postings.zig").appendPostings; // Existing integration tests.
pub const magic_term: u32 = 0x5754524d;

// ---------------------------------------------------------------------------
// term dict (.term) v2 — FST 기반 용어 사전
//
// 파일: [header][num_sections u16]
//   섹션 × n: [field_id u16][num_terms u32][fst_len u64][FST 바이트]
//   푸터: [num_sections u16][section_offset u64 × n][footer_offset u64(마지막 8바이트)]
//
// FST: 정렬된 바이트 키 → u64 출력(포스팅 오프셋). df는 포스팅 헤더에서 지연 로드.
// Node: flags u8, optional final_output varint, num_arcs u16.
// flags 0/1: interleaved label u8 + output varint + target varint.
// flags 2/3 (>=4 arcs): output_width u8, target_width u8, labels[n],
// little-endian outputs[n * output_width], targets[n * target_width].
// 공통 접미 경로는 직렬화 중복 제거 테이블로 하나의 노드로 공유된다(FST의 핵심).
// ---------------------------------------------------------------------------

pub const TermInfo = struct {
    doc_freq: u32,
    postings_offset: u64,
};

/// FST 빌더 — 키는 엄격 오름차순으로 추가돼야 한다.
/// 2-way 고정 상한 레지스트리(최대 8,192슬롯 = 128 KiB, Tantivy/Lucene 모델)로
/// 무제한 HashMap 팽창·재해싱 없이 접미 노드를 공유한다.
pub const FstBuilder = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,
    registry: []RegistrySlot = &.{},
    registry_entries: usize = 0,
    record: std.ArrayList(u8) = .empty,
    frontier: std.ArrayList(Node) = .empty,
    prev_key: std.ArrayList(u8) = .empty,
    num_keys: u64 = 0,
    finished: bool = false,
    final_leaf: ?u64 = null,

    const min_registry_slots: usize = 128;
    const max_registry_slots: usize = 8192; // 8192 * 16B = 128 KiB fixed cap
    const RegistrySlot = struct {
        offset: u64 = 0,
        length: u32 = 0,
        hash: u32 = 0,
    };

    const Arc = struct { label: u8, target: u64, output: u64 = 0 };
    const Node = struct {
        arcs: std.ArrayList(Arc) = .empty,
        final: bool = false,
        final_output: u64 = 0,
        /// 부모로 향할 아크의 출력 (컴파일 시 아크 레코드에 기록된다)
        entering_output: u64 = 0,
    };

    pub fn init(gpa: Allocator) FstBuilder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *FstBuilder) void {
        self.out.deinit(self.gpa);
        if (self.registry.len != 0) self.gpa.free(self.registry);
        self.record.deinit(self.gpa);
        for (self.frontier.items) |*n| n.arcs.deinit(self.gpa);
        self.frontier.deinit(self.gpa);
        self.prev_key.deinit(self.gpa);
    }

    pub fn numKeys(self: *const FstBuilder) u64 {
        return self.num_keys;
    }

    pub fn add(self: *FstBuilder, key: []const u8, output: u64) Error!void {
        if (self.finished) return error.CorruptFile;
        const previous = self.prev_key.items;
        const p = commonPrefixLen(previous, key);
        if (self.num_keys > 0 and (p == key.len or (p < previous.len and previous[p] > key[p]))) return error.CorruptFile;
        if (key.len == 0) {
            try self.frontier.append(self.gpa, .{ .final = true, .final_output = output });
            self.num_keys += 1;
            return;
        }
        // --- 출력 공유 정규화 (컴파일 이전 — frontier는 아직 가변) ---
        // 공유 접두 아크들의 출력 합 S가 새 키 출력 T를 초과하면 초과분을
        // 해당 아크에서 덜어 노드의 기존 분기(아크·final 출력)에 배가한다.
        // 기존 키들의 총출력은 보존되고, 접미 구조가 출력과 무관해져 공유된다.
        var acc: u64 = 0;
        var i: usize = 1;
        while (i <= p) : (i += 1) {
            const o = self.frontier.items[i].entering_output;
            if (acc + o > output) {
                const delta = acc + o - output;
                self.frontier.items[i].entering_output = o - delta;
                self.pushOutputDown(i, delta);
                acc += o - delta;
            } else {
                acc += o;
            }
        }

        // --- 접두를 벗어난 깊이의 노드 컴파일 (깊은 것부터) ---
        const prev_len = self.prev_key.items.len;
        var d: usize = prev_len;
        while (d > p) : (d -= 1) {
            const addr = try self.compileNode(d);
            const parent = &self.frontier.items[d - 1];
            try parent.arcs.append(self.gpa, .{
                .label = self.prev_key.items[d - 1],
                .target = addr,
                .output = self.frontier.items[d].entering_output,
            });
        }
        // --- 새 경로 확장: 잔여 출력을 첫 신규 아크에 싣는다 ---
        while (self.frontier.items.len <= key.len) {
            try self.frontier.append(self.gpa, .{});
        }
        for (self.frontier.items[p + 1 .. key.len + 1]) |*n| {
            n.arcs.clearRetainingCapacity();
            n.final = false;
            n.final_output = 0;
            n.entering_output = 0;
        }
        self.frontier.items[p + 1].entering_output = output - acc;
        const end = &self.frontier.items[key.len];
        end.final = true;
        end.final_output = 0;
        // prev_key 갱신
        self.prev_key.shrinkRetainingCapacity(p);
        try self.prev_key.appendSlice(self.gpa, key[p..]);
        self.num_keys += 1;
    }

    /// 노드 d의 모든 기존 분기 출력에 delta 배가 (총출력 보존).
    /// 분기 = 이미 컴파일된 자식 아크들 + 이 노드에서 끝나는 키(final) +
    /// 이전 키 경로가 계속 이어지는 frontier[d+1] 진입 아크.
    fn pushOutputDown(self: *FstBuilder, d: usize, delta: u64) void {
        const node = &self.frontier.items[d];
        if (node.final) node.final_output += delta;
        for (node.arcs.items) |*arc| arc.output += delta;
        if (d + 1 <= self.prev_key.items.len and d + 1 < self.frontier.items.len) {
            self.frontier.items[d + 1].entering_output += delta;
        }
    }

    pub fn finish(self: *FstBuilder) Error!void {
        if (self.finished) return error.CorruptFile;
        if (self.num_keys == 0) {
            // 빈 FST: 루트만 (비파이널)
            try self.out.append(self.gpa, 0);
            try putU16(&self.out, self.gpa, 0);
            try putU64(&self.out, self.gpa, 0); // 루트 = 0
            self.finished = true;
            return;
        }
        // 루트 직전까지 컴파일
        const prev_len = self.prev_key.items.len;
        var d: usize = prev_len;
        while (d > 0) : (d -= 1) {
            const addr = try self.compileNode(d);
            const parent = &self.frontier.items[d - 1];
            try parent.arcs.append(self.gpa, .{
                .label = self.prev_key.items[d - 1],
                .target = addr,
                .output = self.frontier.items[d].entering_output,
            });
        }
        const root_addr = try self.compileNode(0);
        try putU64(&self.out, self.gpa, root_addr);
        self.finished = true;
    }

    /// 완성된 FST 바이트 (finish 후). deinit까지 빌려주며 이후 쓰기는 거절한다.
    pub fn bytes(self: *const FstBuilder) []const u8 {
        std.debug.assert(self.finished);
        return self.out.items;
    }

    fn compileNode(self: *FstBuilder, d: usize) Error!u64 {
        const node = &self.frontier.items[d];
        // Every terminal without arcs or residual output has the same disk
        // record. Keep its address for this dictionary's entire lifetime.
        const leaf = node.final and node.final_output == 0 and node.arcs.items.len == 0;
        if (leaf) if (self.final_leaf) |address| return address;
        const rec = &self.record;
        rec.clearRetainingCapacity();
        const separated = node.arcs.items.len >= 4;
        try rec.append(self.gpa, @as(u8, if (node.final) 1 else 0) | @as(u8, if (separated) 2 else 0));
        if (node.final) try varint.appendU64(rec, self.gpa, node.final_output);
        try putU16(rec, self.gpa, @intCast(node.arcs.items.len));
        if (separated) {
            var max_output: u64 = 0;
            var max_target: u64 = 0;
            for (node.arcs.items) |arc| {
                max_output = @max(max_output, arc.output);
                max_target = @max(max_target, arc.target);
            }
            const output_width: u8 = @intCast(@max(1, (64 - @clz(max_output) + 7) / 8));
            const target_width: u8 = @intCast(@max(1, (64 - @clz(max_target) + 7) / 8));
            try rec.appendSlice(self.gpa, &.{ output_width, target_width });
            for (node.arcs.items) |arc| try rec.append(self.gpa, arc.label);
            for (node.arcs.items) |arc| try appendFstPacked(rec, self.gpa, arc.output, output_width);
            for (node.arcs.items) |arc| try appendFstPacked(rec, self.gpa, arc.target, target_width);
        } else {
            for (node.arcs.items) |arc| {
                try rec.append(self.gpa, arc.label);
                try varint.appendU64(rec, self.gpa, arc.output);
                try varint.appendU64(rec, self.gpa, arc.target);
            }
        }
        const address = self.out.items.len;
        if (leaf) {
            try self.out.appendSlice(self.gpa, rec.items);
            self.final_leaf = address;
            return address;
        }
        const h_full = std.hash.Wyhash.hash(0, rec.items);
        const h32: u32 = @truncate(h_full);
        if (self.registry.len == 0 or (self.registry.len < max_registry_slots and self.registry_entries > self.registry.len / 2)) {
            const next_len = if (self.registry.len == 0) min_registry_slots else self.registry.len * 2;
            const next = try self.gpa.alloc(RegistrySlot, next_len);
            @memset(next, .{});
            const mask = next_len - 1;
            for (self.registry) |slot| {
                if (slot.length == 0) continue;
                const b = (@as(usize, slot.hash) & mask) & ~@as(usize, 1);
                if (next[b].length == 0) next[b] = slot else next[b + 1] = slot;
            }
            if (self.registry.len != 0) self.gpa.free(self.registry);
            self.registry = next;
        }
        const mask = self.registry.len - 1;
        const b = (@as(usize, h32) & mask) & ~@as(usize, 1);
        const out_bytes = self.out.items;
        const s0 = self.registry[b];
        if (s0.length == rec.items.len and s0.hash == h32 and std.mem.eql(u8, out_bytes[@intCast(s0.offset)..][0..s0.length], rec.items)) {
            return s0.offset;
        }
        const s1 = self.registry[b + 1];
        if (s1.length == rec.items.len and s1.hash == h32 and std.mem.eql(u8, out_bytes[@intCast(s1.offset)..][0..s1.length], rec.items)) {
            // LRU promote hit to way 0.
            self.registry[b] = s1;
            self.registry[b + 1] = s0;
            return s1.offset;
        }
        try self.out.appendSlice(self.gpa, rec.items);
        const inserted = RegistrySlot{ .offset = @intCast(address), .length = @intCast(rec.items.len), .hash = h32 };
        if (s0.length == 0) {
            self.registry[b] = inserted;
            self.registry_entries += 1;
        } else {
            if (s1.length == 0) self.registry_entries += 1;
            self.registry[b + 1] = s0;
            self.registry[b] = inserted;
        }
        return @intCast(address);
    }
};

fn commonPrefixLen(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[i] == b[i]) i += 1;
    return i;
}

fn appendFstPacked(out: *std.ArrayList(u8), gpa: Allocator, value: u64, width: u8) Error!void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    try out.appendSlice(gpa, bytes[0..width]);
}

fn readFstPacked(bytes: []const u8) u64 {
    return switch (bytes.len) {
        inline 1...8 => |width| std.mem.readInt(@Int(.unsigned, width * 8), bytes[0..width], .little),
        else => unreachable, // NodeView validates nonzero widths before slicing.
    };
}

/// Branching nodes separate labels from fixed-width outputs/targets. Small
/// current-format nodes use interleaved varints. DFS enumeration is sorted.
pub const FstReader = struct {
    fst: []const u8,
    paged: ?io.PagedFile = null,
    section_off: u64 = 0,
    fst_len: usize = 0,
    root: u64,
    num_keys: u64,

    pub fn init(fst: []const u8, num_keys: u64) Error!FstReader {
        if (fst.len < 8) return error.CorruptFile;
        const root = getU64(fst, fst.len - 8);
        if (root >= fst.len - 8) return error.CorruptFile;
        return .{
            .fst = fst,
            .fst_len = fst.len,
            .root = root,
            .num_keys = num_keys,
        };
    }

    pub fn initFromFile(pf: io.PagedFile, section_off: u64, fst_len: usize, num_keys: u64) Error!FstReader {
        if (fst_len < 8) return error.CorruptFile;
        var b8: [8]u8 = undefined;
        try pf.readExact(section_off + @as(u64, fst_len - 8), &b8);
        const root = getU64(&b8, 0);
        if (root >= fst_len - 8) return error.CorruptFile;
        return .{
            .fst = &.{},
            .paged = pf,
            .section_off = section_off,
            .fst_len = fst_len,
            .root = root,
            .num_keys = num_keys,
        };
    }

    const NodeView = struct {
        final: bool,
        final_output: u64,
        num_arcs: u16,
        arcs_off: usize, // compact records or separated label array
        output_width: u8 = 0,
        target_width: u8 = 0,
    };

    fn node(self: *const FstReader, off: u64) Error!NodeView {
        if (off >= self.fst_len - 8) return error.CorruptFile;
        const o: usize = @intCast(off);
        if (self.paged) |pf| {
            const avail = (self.fst_len - 8) - o;
            const want: usize = @min(avail, 16);
            var buf: [16]u8 = undefined;
            try pf.readExact(self.section_off + off, buf[0..want]);
            const flags = buf[0];
            if (flags > 3) return error.CorruptFile;
            var pos: usize = 1;
            var nv = NodeView{ .final = false, .final_output = 0, .num_arcs = 0, .arcs_off = o + 1 };
            if (flags & 1 != 0) {
                nv.final = true;
                var consumed: usize = 0;
                nv.final_output = varint.decodeU64(buf[pos..want], &consumed) catch return error.CorruptFile;
                pos += consumed;
                nv.arcs_off += consumed;
            }
            if (pos + 2 > want) return error.CorruptFile;
            nv.num_arcs = getU16(buf[0..want], pos);
            if (nv.num_arcs > 256) return error.CorruptFile;
            pos += 2;
            nv.arcs_off += 2;
            if (flags & 2 != 0) {
                if (nv.num_arcs < 4 or pos + 2 > want) return error.CorruptFile;
                nv.output_width = buf[pos];
                nv.target_width = buf[pos + 1];
                if (nv.output_width == 0 or nv.output_width > 8 or nv.target_width == 0 or nv.target_width > 8) return error.CorruptFile;
                nv.arcs_off += 2;
                const size = @as(usize, nv.num_arcs) * (1 + @as(usize, nv.output_width) + nv.target_width);
                if (size > self.fst_len - 8 - nv.arcs_off) return error.CorruptFile;
            }
            return nv;
        }
        if (self.fst[o] > 3) return error.CorruptFile;
        var nv = NodeView{ .final = false, .final_output = 0, .num_arcs = 0, .arcs_off = o + 1 };
        if (self.fst[o] & 1 != 0) {
            nv.final = true;
            var consumed: usize = 0;
            nv.final_output = varint.decodeU64(self.fst[nv.arcs_off .. self.fst.len - 8], &consumed) catch return error.CorruptFile;
            nv.arcs_off += consumed;
        }
        if (nv.arcs_off + 2 > self.fst.len - 8) return error.CorruptFile;
        nv.num_arcs = getU16(self.fst, nv.arcs_off);
        if (nv.num_arcs > 256) return error.CorruptFile;
        nv.arcs_off += 2;
        if (self.fst[o] & 2 != 0) {
            if (nv.num_arcs < 4 or nv.arcs_off + 2 > self.fst.len - 8) return error.CorruptFile;
            nv.output_width = self.fst[nv.arcs_off];
            nv.target_width = self.fst[nv.arcs_off + 1];
            if (nv.output_width == 0 or nv.output_width > 8 or nv.target_width == 0 or nv.target_width > 8) return error.CorruptFile;
            nv.arcs_off += 2;
            const size = @as(usize, nv.num_arcs) * (1 + @as(usize, nv.output_width) + nv.target_width);
            if (size > self.fst.len - 8 - nv.arcs_off) return error.CorruptFile;
        }
        return nv;
    }

    /// 아크 위치에서 (label, output, target, 다음 아크 위치)
    const ArcView = struct { label: u8, output: u64, target: u64, next: usize };
    fn arcAt(self: *const FstReader, off: usize) Error!ArcView {
        if (off >= self.fst_len - 8) return error.CorruptFile;
        if (self.paged) |pf| {
            const avail = (self.fst_len - 8) - off;
            const want: usize = @min(avail, 21);
            var buf: [21]u8 = undefined;
            try pf.readExact(self.section_off + @as(u64, off), buf[0..want]);
            const label = buf[0];
            var c1: usize = 0;
            const output = varint.decodeU64(buf[1..want], &c1) catch return error.CorruptFile;
            var c2: usize = 0;
            const target = varint.decodeU64(buf[1 + c1 .. want], &c2) catch return error.CorruptFile;
            return .{ .label = label, .output = output, .target = target, .next = off + 1 + c1 + c2 };
        }
        const label = self.fst[off];
        var c1: usize = 0;
        const output = varint.decodeU64(self.fst[off + 1 .. self.fst.len - 8], &c1) catch return error.CorruptFile;
        var c2: usize = 0;
        const target = varint.decodeU64(self.fst[off + 1 + c1 .. self.fst.len - 8], &c2) catch return error.CorruptFile;
        return .{ .label = label, .output = output, .target = target, .next = off + 1 + c1 + c2 };
    }

    const Transition = struct { label: u8, output: u64, target: u64 };
    fn packedArc(self: *const FstReader, nv: NodeView, i: usize) Transition {
        const outputs = nv.arcs_off + nv.num_arcs;
        const targets = outputs + @as(usize, nv.num_arcs) * nv.output_width;
        const o = outputs + i * nv.output_width;
        const t = targets + i * nv.target_width;
        return .{
            .label = self.fst[nv.arcs_off + i],
            .output = readFstPacked(self.fst[o..][0..nv.output_width]),
            .target = readFstPacked(self.fst[t..][0..nv.target_width]),
        };
    }

    fn packedArcChecked(self: *const FstReader, nv: NodeView, i: usize) Error!Transition {
        if (self.paged) |pf| {
            const outputs = nv.arcs_off + nv.num_arcs;
            const targets = outputs + @as(usize, nv.num_arcs) * nv.output_width;
            const o = outputs + i * nv.output_width;
            const t = targets + i * nv.target_width;
            var lb: [1]u8 = undefined;
            try pf.readExact(self.section_off + @as(u64, nv.arcs_off + i), &lb);
            var ob: [8]u8 = undefined;
            try pf.readExact(self.section_off + @as(u64, o), ob[0..nv.output_width]);
            var tb: [8]u8 = undefined;
            try pf.readExact(self.section_off + @as(u64, t), tb[0..nv.target_width]);
            return .{
                .label = lb[0],
                .output = readFstPacked(ob[0..nv.output_width]),
                .target = readFstPacked(tb[0..nv.target_width]),
            };
        }
        return self.packedArc(nv, i);
    }

    fn packedLabels(self: *const FstReader, nv: NodeView, buf: *[256]u8) Error![]const u8 {
        if (self.paged) |pf| {
            try pf.readExact(self.section_off + @as(u64, nv.arcs_off), buf[0..nv.num_arcs]);
            return buf[0..nv.num_arcs];
        }
        return self.fst[nv.arcs_off..][0..nv.num_arcs];
    }

    fn packedLabelAt(self: *const FstReader, nv: NodeView, i: usize) Error!u8 {
        if (self.paged) |pf| {
            var b: [1]u8 = undefined;
            try pf.readExact(self.section_off + @as(u64, nv.arcs_off + i), &b);
            return b[0];
        }
        return self.fst[nv.arcs_off + i];
    }

    fn peekByte(self: *const FstReader, off: usize) Error!u8 {
        if (off >= self.fst_len - 8) return error.CorruptFile;
        if (self.paged) |pf| {
            var b: [1]u8 = undefined;
            try pf.readExact(self.section_off + @as(u64, off), &b);
            return b[0];
        }
        return self.fst[off];
    }

    const PrefixPosition = struct { node_off: u64, sum: u64 };
    fn lookupFrom(self: *const FstReader, start: PrefixPosition, suffix: []const u8) Error!?u64 {
        const position = (try self.prefixFrom(start, &.{suffix})) orelse return null;
        const nv = try self.node(position.node_off);
        if (!nv.final) return null;
        return std.math.add(u64, position.sum, nv.final_output) catch return error.CorruptFile;
    }

    inline fn prefixPosition(self: *const FstReader, parts: []const []const u8) Error!?PrefixPosition {
        return self.prefixFrom(.{ .node_off = self.root, .sum = 0 }, parts);
    }
    inline fn prefixFrom(self: *const FstReader, start: PrefixPosition, parts: []const []const u8) Error!?PrefixPosition {
        var off = start.node_off;
        var sum = start.sum;
        for (parts) |key| {
            for (key) |kb| {
                const nv = try self.node(off);
                if (nv.output_width != 0) {
                    var labels_buf: [256]u8 = undefined;
                    const labels = try self.packedLabels(nv, &labels_buf);
                    const i = std.mem.indexOfScalar(u8, labels, kb) orelse return null;
                    const a = try self.packedArcChecked(nv, i);
                    if (a.target >= off) return error.CorruptFile;
                    sum = std.math.add(u64, sum, a.output) catch return error.CorruptFile;
                    off = a.target;
                    continue;
                }
                var pos = nv.arcs_off;

                var found = false;
                var i: u16 = 0;
                while (i < nv.num_arcs) : (i += 1) {
                    const a = try self.arcAt(pos);
                    if (a.label == kb) {
                        if (a.target >= off) return error.CorruptFile;
                        sum = std.math.add(u64, sum, a.output) catch return error.CorruptFile;
                        off = a.target;
                        found = true;
                        break;
                    }
                    pos = a.next;
                }
                if (!found) return null;
            }
        }
        return .{ .node_off = off, .sum = sum };
    }

    /// DFS 열거 (정렬 순서). term은 이터레이터 내부 버퍼 (다음 next까지 유효).
    /// reader는 값으로 보유한다(작은 구조체) — 자기참조 포인터의 댕글링을 원천 차단.
    pub const Iterator = struct {
        reader: FstReader,
        gpa: Allocator,
        term_buf: std.ArrayList(u8) = .empty,
        stack: std.ArrayList(Frame) = .empty,
        started: bool = false,

        const Frame = struct {
            node_off: u64,
            // Compact arcs_off advances; separated label tables keep it fixed.
            nv: NodeView,
            arc_i: u16,
            sum: u64, // 이 노드까지의 아크 출력 합
        };

        pub const Entry = struct {
            term: []const u8,
            output: u64,
        };

        pub fn deinit(self: *Iterator) void {
            self.stack.deinit(self.gpa);
            self.term_buf.deinit(self.gpa);
        }

        /// Start a fresh iterator at a literal-prefix subtree. A filtered
        /// caller must seed its matching state with these same prefix bytes.
        pub fn seekPrefixParts(self: *Iterator, parts: []const []const u8) Error!void {
            std.debug.assert(!self.started);
            self.started = true;
            const position = (try self.reader.prefixPosition(parts)) orelse return;
            const nv = try self.reader.node(position.node_off);
            for (parts) |part| try self.term_buf.appendSlice(self.gpa, part);
            try self.stack.append(self.gpa, .{ .node_off = position.node_off, .nv = nv, .arc_i = 0, .sum = position.sum });
        }

        pub fn next(self: *Iterator) Error!?Entry {
            var all = struct {
                pub fn push(_: *@This(), _: u8) Error!bool {
                    return true;
                }
                pub fn pop(_: *@This()) void {}
                pub fn accept(_: *@This()) bool {
                    return true;
                }
            }{};
            return self.nextFiltered(&all);
        }

        /// Intersect a byte-prefix state machine with the persisted FST.
        /// A rejected push must leave filter state unchanged. pop restores the parent.
        /// No recursion or fixed-size term buffer; errors terminate this traversal.
        pub fn nextFiltered(self: *Iterator, filter: anytype) !?Entry {
            if (!self.started) {
                self.started = true;
                const nv = try self.reader.node(self.reader.root);
                try self.stack.append(self.gpa, .{ .node_off = self.reader.root, .nv = nv, .arc_i = 0, .sum = 0 });
            }
            while (self.stack.items.len > 0) {
                const ti = self.stack.items.len - 1;
                const parent = self.stack.items[ti];
                if (parent.nv.final) {
                    self.stack.items[ti].nv.final = false;
                    if (filter.accept()) return .{
                        .term = self.term_buf.items,
                        .output = std.math.add(u64, parent.sum, parent.nv.final_output) catch return error.CorruptFile,
                    };
                }
                if (parent.arc_i == parent.nv.num_arcs) {
                    // Frames own no allocations. Inactive slots are never read;
                    // keep reusable navigation storage until iterator deinit.
                    self.stack.items.len = ti;
                    if (ti > 0) {
                        filter.pop();
                        self.term_buf.shrinkRetainingCapacity(self.term_buf.items.len - 1);
                    }
                    continue;
                }
                const FilterT = @typeInfo(@TypeOf(filter)).pointer.child;
                if (comptime @hasDecl(FilterT, "nextLiveByte")) {
                    if (parent.nv.output_width != 0) {
                        var labels_buf: [256]u8 = undefined;
                        const labels = try self.reader.packedLabels(parent.nv, &labels_buf);
                        var idx: usize = parent.arc_i;
                        var matched_idx: ?usize = null;
                        while (idx < labels.len) {
                            const cur_label = labels[idx];
                            if (idx > 0 and cur_label <= labels[idx - 1]) return error.CorruptFile;
                            const want = filter.nextLiveByte(cur_label) orelse {
                                idx = labels.len;
                                break;
                            };
                            if (want == cur_label) {
                                matched_idx = idx;
                                break;
                            }
                            // Binary-search forward in the sorted label table for `want`.
                            var lo: usize = idx + 1;
                            var hi: usize = labels.len;
                            while (lo < hi) {
                                const mid = lo + (hi - lo) / 2;
                                if (labels[mid] < want) lo = mid + 1 else hi = mid;
                            }
                            idx = lo;
                        }
                        if (matched_idx) |mi| {
                            self.stack.items[ti].arc_i = @intCast(mi + 1);
                            const arc = try self.reader.packedArcChecked(parent.nv, @intCast(mi));
                            if (arc.target >= parent.node_off) return error.CorruptFile;
                            if (!try filter.push(arc.label)) continue;
                            try self.term_buf.append(self.gpa, arc.label);
                            const child_nv = try self.reader.node(arc.target);
                            try self.stack.append(self.gpa, .{ .node_off = arc.target, .nv = child_nv, .arc_i = 0, .sum = std.math.add(u64, parent.sum, arc.output) catch return error.CorruptFile });
                        } else {
                            self.stack.items[ti].arc_i = parent.nv.num_arcs;
                        }
                        continue;
                    } else {
                        // Compact varint node (1..3 arcs): peek the first byte before decoding
                        // varints so dead subtrees (e.g. non-ASCII second chars) exit immediately.
                        const peek_label = try self.reader.peekByte(parent.nv.arcs_off);
                        const want = filter.nextLiveByte(peek_label) orelse {
                            self.stack.items[ti].arc_i = parent.nv.num_arcs;
                            continue;
                        };
                        const a = try self.reader.arcAt(parent.nv.arcs_off);
                        self.stack.items[ti].nv.arcs_off = a.next;
                        self.stack.items[ti].arc_i += 1;
                        if (a.target >= parent.node_off) return error.CorruptFile;
                        if (want > a.label) continue;
                        if (!try filter.push(a.label)) continue;
                        try self.term_buf.append(self.gpa, a.label);
                        const child_nv = try self.reader.node(a.target);
                        try self.stack.append(self.gpa, .{ .node_off = a.target, .nv = child_nv, .arc_i = 0, .sum = std.math.add(u64, parent.sum, a.output) catch return error.CorruptFile });
                        continue;
                    }
                }
                const a: ArcView = if (parent.nv.output_width != 0) separated: {
                    const arc = try self.reader.packedArcChecked(parent.nv, parent.arc_i);
                    if (parent.arc_i > 0 and arc.label <= (try self.reader.packedLabelAt(parent.nv, parent.arc_i - 1))) return error.CorruptFile;
                    break :separated .{ .label = arc.label, .output = arc.output, .target = arc.target, .next = parent.nv.arcs_off };
                } else try self.reader.arcAt(parent.nv.arcs_off);

                self.stack.items[ti].nv.arcs_off = a.next;
                self.stack.items[ti].arc_i += 1;
                // Builder emits children before parents. Reject cycles and bogus targets.
                if (a.target >= parent.node_off) return error.CorruptFile;
                if (!try filter.push(a.label)) continue;
                try self.term_buf.append(self.gpa, a.label);
                const child_nv = try self.reader.node(a.target);
                try self.stack.append(self.gpa, .{ .node_off = a.target, .nv = child_nv, .arc_i = 0, .sum = std.math.add(u64, parent.sum, a.output) catch return error.CorruptFile });
            }
            return null;
        }
    };

    pub fn iterate(self: *const FstReader, gpa: Allocator) Iterator {
        return .{ .reader = self.*, .gpa = gpa };
    }
};

/// Explicit indexed-term byte limit, matching Lucene's term-length ceiling.
pub const max_term_len: usize = 32766;

pub const TermDictWriter = struct {
    gpa: Allocator,
    sink: Sink,
    section_offsets: std.ArrayList(u64) = .empty,
    phase: union(enum) {
        between_fields,
        field: struct { id: u16, builder: FstBuilder },
        finished,
    } = .between_fields,

    pub fn init(gpa: Allocator, sk: Sink) Error!TermDictWriter {
        var w = TermDictWriter{ .gpa = gpa, .sink = sk };
        try w.writeHeader();
        return w;
    }

    fn writeHeader(self: *TermDictWriter) Error!void {
        var b: [6]u8 = undefined;
        std.mem.writeInt(u32, b[0..4], magic_term, .little);
        std.mem.writeInt(u16, b[4..6], format_version, .little);
        try self.sink.bytes(&b);
    }

    pub fn deinit(self: *TermDictWriter) void {
        switch (self.phase) {
            .field => |*field| field.builder.deinit(),
            else => {},
        }
        self.section_offsets.deinit(self.gpa);
    }

    pub fn beginField(self: *TermDictWriter, field_id: u16) Error!void {
        if (self.phase != .between_fields or self.section_offsets.items.len == std.math.maxInt(u16)) return error.CorruptFile;
        self.section_offsets.append(self.gpa, self.sink.pos) catch return error.OutOfMemory;
        self.phase = .{ .field = .{ .id = field_id, .builder = FstBuilder.init(self.gpa) } };
    }

    /// 정렬 순서로 호출. doc_freq는 무시된다(v2 포스팅 헤더에서 지연 로드됨).
    pub fn addTerm(self: *TermDictWriter, term: []const u8, info: TermInfo) Error!void {
        if (term.len > max_term_len) return error.CorruptFile;
        switch (self.phase) {
            .field => |*field| {
                if (field.builder.numKeys() == std.math.maxInt(u32)) return error.CorruptFile;
                try field.builder.add(term, info.postings_offset);
            },
            else => return error.CorruptFile,
        }
    }

    /// 섹션 기록 — 헤더(num_terms/fst_len 포함)는 이 시점에 확정되므로 백패치 불필요.
    pub fn endField(self: *TermDictWriter) Error!void {
        switch (self.phase) {
            .field => |*field| {
                // An encoding/write failure aborts the output. Keep ownership
                // here until deinit; partially written sinks are not retried.
                try field.builder.finish();
                try self.sink.u16v(field.id);
                try self.sink.u32v(@intCast(field.builder.numKeys()));
                try self.sink.u64v(@intCast(field.builder.bytes().len));
                try self.sink.bytes(field.builder.bytes());
                field.builder.deinit();
            },
            else => return error.CorruptFile,
        }
        self.phase = .between_fields;
    }

    pub fn finish(self: *TermDictWriter) Error!void {
        if (self.phase != .between_fields) return error.CorruptFile;
        const footer_offset = self.sink.pos;
        try self.sink.u16v(@intCast(self.section_offsets.items.len));
        for (self.section_offsets.items) |off| try self.sink.u64v(off);
        try self.sink.u64v(footer_offset);
        self.phase = .finished;
    }
};

fn checkWriterPhases(gpa: Allocator) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var ls = ListSink{ .list = &out, .gpa = gpa };
    var writer = try TermDictWriter.init(gpa, ls.sink());
    defer writer.deinit();
    const info = TermInfo{ .doc_freq = 1, .postings_offset = 17 };
    try std.testing.expectError(error.CorruptFile, writer.addTerm("a", info));
    try std.testing.expectError(error.CorruptFile, writer.endField());
    try writer.beginField(0);
    try std.testing.expectError(error.CorruptFile, writer.beginField(1));
    try std.testing.expectError(error.CorruptFile, writer.finish());
    try writer.addTerm("a", info);
    try writer.endField();
    try writer.beginField(1);
    try writer.endField(); // Empty FST uses the same sealing contract.
    try writer.finish();
    const sealed = try gpa.dupe(u8, out.items);
    defer gpa.free(sealed);
    try std.testing.expectError(error.CorruptFile, writer.beginField(2));
    try std.testing.expectError(error.CorruptFile, writer.addTerm("b", info));
    try std.testing.expectError(error.CorruptFile, writer.endField());
    try std.testing.expectError(error.CorruptFile, writer.finish());
    try std.testing.expectEqualSlices(u8, sealed, out.items);
    var reader = try TermDictReader.init(gpa, out.items);
    defer reader.deinit();
    try std.testing.expectEqual(@as(?u64, 17), try reader.lookup(0, "a"));
    try std.testing.expectEqual(@as(?u64, null), try reader.lookup(1, "a"));
    try std.testing.expectEqual(@as(u32, 1), reader.sections[0].num_terms);
    try std.testing.expectEqual(@as(u32, 0), reader.sections[1].num_terms);

    for ([_]bool{ false, true }) |populated| {
        var builder = FstBuilder.init(gpa);
        defer builder.deinit();
        if (populated) try builder.add("a", 17);
        try builder.finish();
        const borrowed = builder.bytes();
        try std.testing.expectError(error.CorruptFile, builder.add("b", 19));
        try std.testing.expectError(error.CorruptFile, builder.finish());
        try std.testing.expectEqual(borrowed.ptr, builder.bytes().ptr);
        try std.testing.expectEqual(borrowed.len, builder.bytes().len);
        const fst = try FstReader.init(borrowed, builder.numKeys());
        try std.testing.expectEqual(@as(?u64, if (populated) 17 else null), try testFstLookup(&fst, "a"));
    }
}

fn testFstLookup(reader: *const FstReader, key: []const u8) Error!?u64 {
    return reader.lookupFrom(.{ .node_off = reader.root, .sum = 0 }, key);
}

test "term writer phases own field state and sealed bytes through failure cleanup" {
    try checkWriterPhases(std.testing.allocator);
    try allocation_test_mod.checkAllFailures(std.testing.allocator, checkWriterPhases, .{});
    const FailingSink = struct {
        fail: bool = false,
        fn write(ctx: *anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail) return error.WriteFailed;
        }
    };
    var sink = FailingSink{};
    var writer = try TermDictWriter.init(std.testing.allocator, .{ .ctx = &sink, .writeFn = FailingSink.write });
    defer writer.deinit();
    try writer.beginField(0);
    try writer.addTerm("a", .{ .doc_freq = 1, .postings_offset = 17 });
    sink.fail = true;
    try std.testing.expectError(error.WriteFailed, writer.endField());
    // The failed output is discarded; the unfinished field still owns its FST.
    try std.testing.expect(writer.phase == .field);
}

pub const TermDictReader = struct {
    pub fn openHeapBytes(sections: usize) !usize {
        return std.math.mul(usize, sections, @sizeOf(SectionMeta) + 256 * @sizeOf(FirstByte.Route));
    }
    image: []const u8,
    sections: []SectionMeta,
    gpa: Allocator,

    pub const SectionMeta = struct {
        field_id: u16,
        num_terms: u32,
        fst: FstReader,
        first: FirstByte,
        advised: [4]std.atomic.Value(u64) = @splat(.init(0)),
    };
    /// The root is shared by every point lookup. Only its byte transitions
    /// are resident; all deeper nodes continue to borrow the mapped file.
    const FirstByte = struct {
        const Route = struct {
            position: FstReader.PrefixPosition,
            last_posting_page: std.atomic.Value(u64) = .init(0),
        };
        labels: [4]u64 = @splat(0),
        routes: []Route,
        empty_output: ?u64,

        fn init(gpa: Allocator, fst: FstReader) Error!FirstByte {
            const root = try fst.node(fst.root);
            const routes = try gpa.alloc(Route, root.num_arcs);
            errdefer gpa.free(routes);
            var first = FirstByte{ .routes = routes, .empty_output = if (root.final) root.final_output else null };
            var offset = root.arcs_off;
            var previous: ?u8 = null;
            for (routes, 0..) |*route, i| {
                const arc: FstReader.Transition = if (root.output_width != 0) try fst.packedArcChecked(root, i) else compact: {
                    const arc = try fst.arcAt(offset);
                    offset = arc.next;
                    break :compact .{ .label = arc.label, .target = arc.target, .output = arc.output };
                };
                if (arc.target >= fst.root or (previous != null and previous.? >= arc.label)) return error.CorruptFile;
                previous = arc.label;
                first.labels[arc.label / 64] |= @as(u64, 1) << @truncate(arc.label);
                route.* = .{ .position = .{ .node_off = arc.target, .sum = arc.output } };
            }
            return first;
        }

        fn get(self: *const FirstByte, byte: u8) ?*Route {
            const word = byte / 64;
            const bit = @as(u64, 1) << @truncate(byte);
            if (self.labels[word] & bit == 0) return null;
            var rank: usize = @popCount(self.labels[word] & (bit - 1));
            for (self.labels[0..word]) |prior| rank += @popCount(prior);
            return &self.routes[rank];
        }
    };

    pub fn init(gpa: Allocator, image: []const u8) Error!TermDictReader {
        _ = try verifyHeader(image, magic_term);
        if (image.len < 8) return error.CorruptFile;
        const footer_off: usize = @intCast(getU64(image, image.len - 8));
        if (footer_off > image.len or image.len - footer_off < 2) return error.CorruptFile;
        const num_sections = getU16(image, footer_off);
        if (footer_off + 2 + @as(usize, num_sections) * 8 + 8 != image.len) return error.CorruptFile;
        if (footer_off < 6) return error.CorruptFile;
        if (num_sections == 0 and footer_off != 6) return error.CorruptFile;
        const sections = gpa.alloc(SectionMeta, num_sections) catch return error.OutOfMemory;
        errdefer gpa.free(sections);
        var i: usize = 0;
        errdefer for (sections[0..i]) |section| gpa.free(section.first.routes);
        while (i < num_sections) : (i += 1) {
            const sec_off: usize = @intCast(getU64(image, footer_off + 2 + i * 8));
            const sec_end: usize = if (i + 1 < num_sections) @intCast(getU64(image, footer_off + 2 + (i + 1) * 8)) else footer_off;
            if (sec_off < 6 or sec_end > footer_off or sec_off > sec_end or sec_end - sec_off < 14) return error.CorruptFile;
            if (i == 0 and sec_off != 6) return error.CorruptFile;
            const field_id = getU16(image, sec_off);
            const num_terms = getU32(image, sec_off + 2);
            const fst_len: usize = @intCast(getU64(image, sec_off + 6));
            if (fst_len != sec_end - sec_off - 14) return error.CorruptFile;
            if (i > 0 and field_id <= sections[i - 1].field_id) return error.CorruptFile;
            const fst = try FstReader.init(image[sec_off + 14 .. sec_end], num_terms);
            sections[i] = .{ .field_id = field_id, .num_terms = num_terms, .fst = fst, .first = try FirstByte.init(gpa, fst) };
        }
        return .{ .image = image, .sections = sections, .gpa = gpa };
    }

    pub fn initSource(gpa: Allocator, src: io.ByteSource) Error!TermDictReader {
        if (src == .slice) return init(gpa, src.slice);
        const pf = src.file;
        const size = std.math.cast(usize, pf.size) orelse return error.CorruptFile;
        if (size < 16) return error.CorruptFile;
        var hdr: [6]u8 = undefined;
        try pf.readExact(0, &hdr);
        _ = try verifyHeader(&hdr, magic_term);
        var tail: [8]u8 = undefined;
        try pf.readExact(size - 8, &tail);
        const footer_off = std.math.cast(usize, getU64(&tail, 0)) orelse return error.CorruptFile;
        if (footer_off < 6 or footer_off > size or size - footer_off < 10) return error.CorruptFile;
        var ns_buf: [2]u8 = undefined;
        try pf.readExact(footer_off, &ns_buf);
        const num_sections = getU16(&ns_buf, 0);
        if (footer_off + 2 + @as(usize, num_sections) * 8 + 8 != size) return error.CorruptFile;
        if (num_sections == 0 and footer_off != 6) return error.CorruptFile;
        const sec_offs_bytes = gpa.alloc(u8, @as(usize, num_sections) * 8) catch return error.OutOfMemory;
        defer gpa.free(sec_offs_bytes);
        if (sec_offs_bytes.len != 0) try pf.readExact(footer_off + 2, sec_offs_bytes);

        const sections = gpa.alloc(SectionMeta, num_sections) catch return error.OutOfMemory;
        errdefer gpa.free(sections);
        var i: usize = 0;
        errdefer for (sections[0..i]) |section| gpa.free(section.first.routes);
        while (i < num_sections) : (i += 1) {
            const sec_off = std.math.cast(usize, getU64(sec_offs_bytes, i * 8)) orelse return error.CorruptFile;
            const sec_end: usize = if (i + 1 < num_sections)
                (std.math.cast(usize, getU64(sec_offs_bytes, (i + 1) * 8)) orelse return error.CorruptFile)
            else
                footer_off;
            if (sec_off < 6 or sec_end > footer_off or sec_off > sec_end or sec_end - sec_off < 14) return error.CorruptFile;
            if (i == 0 and sec_off != 6) return error.CorruptFile;
            var shdr: [14]u8 = undefined;
            try pf.readExact(sec_off, &shdr);
            const field_id = getU16(&shdr, 0);
            const num_terms = getU32(&shdr, 2);
            const fst_len = std.math.cast(usize, getU64(&shdr, 6)) orelse return error.CorruptFile;
            if (fst_len != sec_end - sec_off - 14) return error.CorruptFile;
            if (i > 0 and field_id <= sections[i - 1].field_id) return error.CorruptFile;
            const fst = try FstReader.initFromFile(pf, sec_off + 14, fst_len, num_terms);
            sections[i] = .{ .field_id = field_id, .num_terms = num_terms, .fst = fst, .first = try FirstByte.init(gpa, fst) };
        }
        return .{ .image = &.{}, .sections = sections, .gpa = gpa };
    }

    pub fn deinit(self: *TermDictReader) void {
        for (self.sections) |section| self.gpa.free(section.first.routes);
        self.gpa.free(self.sections);
    }

    fn findSection(self: *const TermDictReader, field_id: u16) ?*SectionMeta {
        for (self.sections) |*s| {
            if (s.field_id == field_id) return s;
        }
        return null;
    }
    pub fn sectionFor(self: *const TermDictReader, field_id: u16) ?*const SectionMeta {
        return self.findSection(field_id);
    }
    /// The first mapped node this lookup will actually read. Each first byte
    /// issues at most one hint for the lifetime of this immutable dictionary.
    pub fn takeLookupHint(self: *const TermDictReader, field_id: u16, term: []const u8) ?usize {
        if (self.image.len == 0 or term.len == 0) return null;
        const sec = self.findSection(field_id) orelse return null;
        const route = sec.first.get(term[0]) orelse return null;
        const word = &sec.advised[term[0] / 64];
        const bit = @as(u64, 1) << @truncate(term[0]);
        if ((word.load(.monotonic) & bit) != 0 or (word.fetchOr(bit, .monotonic) & bit) != 0) return null;
        return @intFromPtr(sec.fst.fst.ptr) - @intFromPtr(self.image.ptr) + @as(usize, @intCast(route.position.node_off));
    }

    pub const Posting = struct {
        offset: u64,
        last_page: ?*std.atomic.Value(u64),

        pub fn takePageHint(self: Posting) bool {
            const last = self.last_page orelse return false;
            const page = self.offset / std.heap.pageSize() + 1;
            return last.load(.monotonic) != page and last.swap(page, .monotonic) != page;
        }
    };
    pub fn findPosting(self: *const TermDictReader, field_id: u16, term: []const u8) Error!?Posting {
        const sec = self.sectionFor(field_id) orelse return null;
        if (term.len == 0) return if (sec.first.empty_output) |offset| .{ .offset = offset, .last_page = null } else null;
        const route = sec.first.get(term[0]) orelse return null;
        const offset = try sec.fst.lookupFrom(route.position, term[1..]) orelse return null;
        return .{ .offset = offset, .last_page = &route.last_posting_page };
    }
    /// 용어 검색 → 포스팅 오프셋. df는 호출자가 포스팅 이미지 헤더에서 읽는다
    /// (용어 사전 파일과 포스팅 파일은 별개의 매핑이다).
    pub fn lookup(self: *const TermDictReader, field_id: u16, term: []const u8) Error!?u64 {
        return if (try self.findPosting(field_id, term)) |posting| posting.offset else null;
    }

    /// 섹션 전체 순회 (머지용). 용어는 이터레이터 내부 버퍼 (다음 next까지 유효).
    pub const Iterator = struct {
        it: ?FstReader.Iterator,

        pub const Entry = struct {
            term: []const u8,
            postings_offset: u64,
        };

        pub fn next(self: *Iterator) Error!?Entry {
            const it = if (self.it) |*it| it else return null;
            const e = (try it.next()) orelse return null;
            return .{ .term = e.term, .postings_offset = e.output };
        }

        pub fn deinit(self: *Iterator) void {
            if (self.it) |*it| it.deinit();
        }

        pub fn seekPrefixParts(self: *Iterator, parts: []const []const u8) Error!void {
            if (self.it) |*it| try it.seekPrefixParts(parts);
        }

        /// Position the FST and seed its filter as one operation. The filter's
        /// enterLiteralPrefix must describe the same prefix parts.
        /// An absent field does not touch the filter.
        pub fn seekPrefixPartsFiltered(self: *Iterator, parts: []const []const u8, filter: anytype) !void {
            if (self.it == null) return;
            try filter.enterLiteralPrefix();
            try self.seekPrefixParts(parts);
        }

        pub fn nextFiltered(self: *Iterator, filter: anytype) !?Entry {
            const it = if (self.it) |*it| it else return null;
            const e = (try it.nextFiltered(filter)) orelse return null;
            return .{ .term = e.term, .postings_offset = e.output };
        }
    };

    pub fn iterate(self: *const TermDictReader, field_id: u16) Iterator {
        return self.iterateWithAllocator(field_id, self.gpa);
    }

    /// Iterator scratch uses allocator; term bytes remain valid until next/seek/deinit.
    /// Missing fields own no scratch.
    pub fn iterateWithAllocator(self: *const TermDictReader, field_id: u16, allocator: Allocator) Iterator {
        const sec = self.sectionFor(field_id) orelse return .{ .it = null };
        return .{ .it = sec.fst.iterate(allocator) };
    }
};

fn checkPrefixSubtree(allocator: Allocator) !void {
    const keys = [_][]const u8{ "", "a", "ab", "abc", "ab가", "ac", "b", "가", "가나" };
    var builder = FstBuilder.init(allocator);
    defer builder.deinit();
    for (keys, 0..) |key, i| try builder.add(key, i * 17 + 5);
    try builder.finish();
    const reader = try FstReader.init(builder.bytes(), keys.len);
    for ([_][]const u8{ "", "a", "ab", "abc", "ad", "가", "가나", "가나다" }) |prefix| {
        for (0..prefix.len + 1) |split| {
            var iterator = reader.iterate(allocator);
            defer iterator.deinit();
            try iterator.seekPrefixParts(&.{ prefix[0..split], prefix[split..] });
            for (keys, 0..) |key, i| {
                if (!std.mem.startsWith(u8, key, prefix)) continue;
                const entry = (try iterator.next()).?;
                try std.testing.expectEqualStrings(key, entry.term);
                try std.testing.expectEqual(@as(u64, i * 17 + 5), entry.output);
            }
            try std.testing.expect((try iterator.next()) == null);
        }
    }
}

test "fst — 노드 공유로 크기 절감 (공통 접미)" {
    const gpa = std.testing.allocator;
    // 키 = 2자리 고유번호 + 60바이트 공통 접미. 접미 공유가 없다면 키당
    // ~62개 노드가 필요하나, 공유되면 100×2 + 61개로 충분해야 한다.
    var b = FstBuilder.init(gpa);
    defer b.deinit();
    var buf: [80]u8 = undefined;
    const suffix = "shared_suffix_of_sixty_bytes_padding_padding_padding_pad!";
    for (0..100) |i| {
        const s = std.fmt.bufPrint(&buf, "{d:0>2}{s}", .{ i, suffix }) catch unreachable;
        try b.add(s, i);
    }
    try b.finish();
    const total_key_bytes = 100 * (2 + suffix.len);
    // 노드 레코드 ~6바이트 기준: 공유 시 ~1000바이트 미만, 미공유 시 ~37000바이트.
    // 절반 기준으로 판정해 여유를 둔다.
    try std.testing.expect(b.bytes().len < total_key_bytes / 2);
    const reader = try FstReader.init(b.bytes(), 100);
    for (0..100) |i| {
        const key = try std.fmt.bufPrint(&buf, "{d:0>2}{s}", .{ i, suffix });
        try std.testing.expectEqual(@as(?u64, @intCast(i)), try testFstLookup(&reader, key));
    }
    try std.testing.expectEqual(@as(?u64, null), try testFstLookup(&reader, suffix));
}

test "fst separated and compact arcs preserve labels outputs and corruption errors" {
    const a = std.testing.allocator;
    for ([_]usize{ 0, 1, 3, 4, 16, 32, 256 }) |degree| {
        var builder = FstBuilder.init(a);
        defer builder.deinit();
        // Independent compact-node image: one final leaf followed by a root with
        // every output on its edge, without builder output factoring.
        var compact_image: std.ArrayList(u8) = .empty;
        defer compact_image.deinit(a);
        try compact_image.appendSlice(a, &.{ 1, 0, 0, 0, 0 });
        try putU16(&compact_image, a, @intCast(degree));
        for (0..degree) |i| {
            const label: u8 = @intCast(i);
            const output = (@as(u64, @intCast(i)) << 56) | (i * 131071);
            try builder.add(&.{label}, output);
            try compact_image.append(a, label);
            try varint.appendU64(&compact_image, a, output);
            try varint.appendU64(&compact_image, a, 0);
        }
        try putU64(&compact_image, a, 4);
        try builder.finish();
        const fresh = try FstReader.init(builder.bytes(), degree);
        const old = try FstReader.init(compact_image.items, degree);
        for ([_]FstReader{ fresh, old }) |reader| {
            for (0..256) |i| {
                const label: u8 = @intCast(i);
                const expected: ?u64 = if (i < degree) (@as(u64, @intCast(i)) << 56) | (i * 131071) else null;
                try std.testing.expectEqual(expected, try testFstLookup(&reader, &.{label}));
                try std.testing.expectEqual(@as(?u64, null), try testFstLookup(&reader, &.{ label, 0 }));
            }
            var it = reader.iterate(a);
            defer it.deinit();
            for (0..degree) |i| {
                const entry = (try it.next()).?;
                try std.testing.expectEqualSlices(u8, &.{@intCast(i)}, entry.term);
                try std.testing.expectEqual((@as(u64, @intCast(i)) << 56) | (i * 131071), entry.output);
            }
            try std.testing.expectEqual(@as(?FstReader.Iterator.Entry, null), try it.next());
        }
        if (degree >= 4) {
            const nv = try fresh.node(fresh.root);
            try std.testing.expect(nv.output_width > 0);
            const bytes = try a.dupe(u8, builder.bytes());
            defer a.free(bytes);
            const bad = try FstReader.init(bytes, degree);
            bytes[nv.arcs_off - 2] = 9;
            try std.testing.expectError(error.CorruptFile, testFstLookup(&bad, &.{0}));
            @memcpy(bytes, builder.bytes());
            const target_start = nv.arcs_off + degree * (1 + @as(usize, nv.output_width));
            @memset(bytes[target_start..][0..nv.target_width], 255);
            try std.testing.expectError(error.CorruptFile, testFstLookup(&bad, &.{0}));
            @memcpy(bytes, builder.bytes());
            bytes[nv.arcs_off + 1] = bytes[nv.arcs_off];
            var it = bad.iterate(a);
            defer it.deinit();
            _ = try it.next();
            try std.testing.expectError(error.CorruptFile, it.next());
        }
    }
}

test "fst separated builder and traversal reclaim every allocation failure" {
    try allocation_test_mod.checkAllFailures(std.testing.allocator, struct {
        fn run(a: Allocator) !void {
            var b = FstBuilder.init(a);
            defer b.deinit();
            for (0..16) |i| try b.add(&.{ @intCast(i), 255 }, i * 65537);
            try b.finish();
            const reader = try FstReader.init(b.bytes(), 16);
            var it = reader.iterate(a);
            defer it.deinit();
            for (0..16) |i| {
                const expected: u64 = i * 65537;
                try std.testing.expectEqual(@as(?u64, expected), try testFstLookup(&reader, &.{ @intCast(i), 255 }));
                try std.testing.expectEqual(expected, (try it.next()).?.output);
            }
            try std.testing.expectEqual(@as(?FstReader.Iterator.Entry, null), try it.next());
        }
    }.run, .{});
}

test "fst fixed width metadata reads every width without tail overread" {
    for ([_]u64{ 0, 1, 0x80ff7f010204080f, std.math.maxInt(u64) }) |value| {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, value, .little);
        for (1..9) |width| {
            const mask = @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast((8 - width) * 8));
            try std.testing.expectEqual(value & mask, readFstPacked(bytes[0..width]));
        }
    }
}

test "fst prefix subtree preserves split UTF8 prefixes empty roots missing paths and outputs" {
    try checkPrefixSubtree(std.testing.allocator);
}

test "fst prefix subtree releases every failed allocation" {
    try allocation_test_mod.checkAllFailures(std.testing.allocator, checkPrefixSubtree, .{});
}

test "term dict first-byte routes cover empty terms and the full byte alphabet" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var sink = ListSink{ .list = &bytes, .gpa = a };
    var writer = try TermDictWriter.init(a, sink.sink());
    defer writer.deinit();
    try writer.beginField(0);
    try writer.addTerm("", .{ .doc_freq = 1, .postings_offset = 300 });
    for (0..256) |byte| {
        try writer.addTerm(&.{ @intCast(byte), 0xff }, .{ .doc_freq = 1, .postings_offset = byte });
    }
    try writer.endField();
    try writer.finish();
    var dict = try TermDictReader.init(a, bytes.items);
    defer dict.deinit();
    try std.testing.expectEqual(@as(?u64, 300), try dict.lookup(0, ""));
    try std.testing.expectEqual(@as(?usize, null), dict.takeLookupHint(0, ""));
    try std.testing.expectEqual(@as(?usize, null), dict.takeLookupHint(1, "x"));
    for (0..256) |byte| {
        try std.testing.expect(dict.takeLookupHint(0, &.{@intCast(byte)}).? < bytes.items.len);
        try std.testing.expectEqual(@as(?usize, null), dict.takeLookupHint(0, &.{ @intCast(byte), 0xff }));
        try std.testing.expectEqual(@as(?u64, byte), try dict.lookup(0, &.{ @intCast(byte), 0xff }));
        const found = (try dict.findPosting(0, &.{ @intCast(byte), 0xff })).?;
        try std.testing.expect(found.takePageHint());
        try std.testing.expect(!found.takePageHint());
        try std.testing.expectEqual(@as(?u64, null), try dict.lookup(0, &.{@intCast(byte)}));
    }
}

test "term dict write read lookup" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var idx: std.ArrayList(u8) = .empty;
    var positions: std.ArrayList(u8) = .empty;
    defer idx.deinit(gpa);
    defer positions.deinit(gpa);
    var offsets: [16]u64 = undefined;
    var ls = ListSink{ .list = &out, .gpa = gpa };
    var w = try TermDictWriter.init(gpa, ls.sink());
    defer w.deinit();
    try w.beginField(0);
    const sorted = [_][]const u8{ "google", "hello", "hello_world", "xyz", "국어", "한국" };
    for (sorted, 0..) |t, i| {
        const docs = [_]u32{@intCast(i)};
        const freqs = [_]u32{1};
        const off = try appendPostings(&idx, &positions, gpa, &docs, &freqs, &.{}, false);
        offsets[i] = off;
        try w.addTerm(t, .{ .doc_freq = 1, .postings_offset = off });
    }
    try w.endField();
    try w.beginField(2);
    {
        const docs = [_]u32{7};
        const freqs = [_]u32{1};
        const off = try appendPostings(&idx, &positions, gpa, &docs, &freqs, &.{}, false);
        try w.addTerm("exact", .{ .doc_freq = 1, .postings_offset = off });
    }
    try w.endField();
    try w.finish();

    var r = try TermDictReader.init(gpa, out.items);
    defer r.deinit();
    for (sorted, 0..) |t, i| {
        const off = (try r.lookup(0, t)).?;
        try std.testing.expectEqual(offsets[i], off);
        // df는 포스팅 헤더에서
        try std.testing.expectEqual(@as(u32, 1), getU32(idx.items, @intCast(off)));
    }
    try std.testing.expectEqual(@as(?u64, null), try r.lookup(0, "zzz"));
    try std.testing.expectEqual(@as(?u64, null), try r.lookup(0, "aaa"));
    try std.testing.expectEqual(@as(?u64, null), try r.lookup(0, "hello2"));
    try std.testing.expectEqual(@as(?u64, null), try r.lookup(1, "google"));
    try std.testing.expect((try r.lookup(2, "exact")) != null);

    // 순회: 정렬 순서 그대로
    var it = r.iterate(0);
    defer it.deinit();
    var count: usize = 0;
    while (try it.next()) |e| {
        try std.testing.expectEqualStrings(sorted[count], e.term);
        count += 1;
    }
    try std.testing.expectEqual(sorted.len, count);
}

test "term dict many terms — FST 접미 공유" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var idx: std.ArrayList(u8) = .empty;
    var positions: std.ArrayList(u8) = .empty;
    defer idx.deinit(gpa);
    defer positions.deinit(gpa);
    var ls = ListSink{ .list = &out, .gpa = gpa };
    var w = try TermDictWriter.init(gpa, ls.sink());
    defer w.deinit();
    try w.beginField(0);
    var buf: [16]u8 = undefined;
    const n: u32 = 2000;
    for (0..n) |i| {
        const s = std.fmt.bufPrint(&buf, "term{d:0>6}", .{i}) catch unreachable;
        const docs = [_]u32{@intCast(i % 97)};
        const freqs = [_]u32{@intCast(1 + i % 5)};
        const off = try appendPostings(&idx, &positions, gpa, &docs, &freqs, &.{}, false);
        try w.addTerm(s, .{ .doc_freq = 1, .postings_offset = off });
    }
    try w.endField();
    try w.finish();

    var r = try TermDictReader.init(gpa, out.items);
    defer r.deinit();
    for (0..n) |i| {
        const s = std.fmt.bufPrint(&buf, "term{d:0>6}", .{i}) catch unreachable;
        try std.testing.expect((try r.lookup(0, s)) != null);
    }
    try std.testing.expectEqual(@as(?u64, null), try r.lookup(0, "term000005x"));
    try std.testing.expectEqual(@as(?u64, null), try r.lookup(0, "aaa"));
    var it = r.iterate(0);
    defer it.deinit();
    var count: u32 = 0;
    while (try it.next()) |_| count += 1;
    try std.testing.expectEqual(n, count);
}
