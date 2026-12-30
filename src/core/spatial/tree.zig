//! Immutable block KD-tree over canonical sortable big-endian tuples.
//! The binary column owns the bytes; traversal owns only a document bitset.
const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const execution = @import("../runtime/execution.zig");
const formats_mod = @import("../storage/formats.zig");
const presence_mod = @import("../values/presence.zig");

// Test-only module dependencies.
const binary_mod = @import("../values/binary.zig");
const typed_mod = @import("../values/typed.zig");
const schema_mod = @import("../model/schema.zig");
const lib_mod = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const A = std.mem.Allocator;
const head = 20;
const leaf_size = 32;
const absent = std.math.maxInt(u32);
const TraverseError = execution.Error || error{ CorruptFile, InvalidQuery };
pub const Spec = struct {
    dimensions: u8,
    bytes_per_axis: u8,
    /// The authoritative row may carry geometry after its bounding tuple.
    prefix: bool = false,
    pub fn coordinates(self: Spec, value: []const u8) ![]const u8 {
        const width = @as(usize, self.dimensions) * self.bytes_per_axis;
        if (value.len < width or (!self.prefix and value.len != width)) return error.InvalidPoint;
        return value[0..width];
    }
};
pub const Options = struct { max_bytes: usize = 256 * 1024 * 1024, max_work: usize = 100_000_000 };
const Entry = struct { doc: u32, ordinal: u32, value: []const u8 };
pub const Resources = struct { image_bytes: usize, heap_bytes: usize, work_units_bound: usize, codec_limit_exceeded: bool };
pub fn resourceBound(spec: Spec, count: usize) !Resources {
    if (!validSpec(spec)) return error.InvalidPoint;
    const leaves = if (count == 0) 0 else try std.math.ceilPowerOfTwo(usize, (try std.math.add(usize, count, leaf_size - 1)) / leaf_size);
    const nodes = if (leaves == 0) 0 else (try std.math.mul(usize, leaves, 2)) - 1;
    const tuple = @as(usize, spec.dimensions) * spec.bytes_per_axis;
    const points = try std.math.mul(usize, count, tuple + 12);
    const encoded_nodes = try std.math.mul(usize, nodes, 16 + 2 * tuple);
    const image = try std.math.add(usize, head, try std.math.add(usize, points, encoded_nodes));
    const scratch = try std.math.mul(usize, try scratchEntries(spec, count), @sizeOf(Entry));
    const heap = try std.math.add(usize, image, scratch);
    var work = try std.math.mul(usize, count, 2 * (1 + tuple));
    if (spec.dimensions == 1) {
        work = try std.math.add(usize, work, try std.math.mul(usize, nodes, 2 * tuple));
        if (count > 1) work = try std.math.add(usize, work, try std.math.mul(usize, tuple, try std.math.add(usize, try std.math.mul(usize, count, 2), 256)));
    } else {
        const levels: usize = 1 + std.math.log2_int_ceil(usize, @max(count, 1));
        const bounds = try std.math.mul(usize, try std.math.mul(usize, count, levels), tuple);
        const comparisons = try std.math.mul(usize, try std.math.mul(usize, count, try std.math.mul(usize, levels, levels)), 4 * (1 + @as(usize, spec.bytes_per_axis)) + 1);
        work = try std.math.add(usize, work, try std.math.add(usize, bounds, comparisons));
    }
    return .{ .image_bytes = image, .heap_bytes = heap, .work_units_bound = work, .codec_limit_exceeded = count > std.math.maxInt(u32) or heap > (Options{}).max_bytes or work > (Options{}).max_work };
}
pub fn partitionedImageBound(spec: Spec, count: u64, segments: u64) !u64 {
    if (!validSpec(spec)) return error.InvalidPoint;
    const tuple = @as(u64, spec.dimensions) * spec.bytes_per_axis;
    const nodes = try std.math.mul(u64, try std.math.add(u64, count / leaf_size, segments), 4);
    return std.math.add(u64, try std.math.mul(u64, segments, head), try std.math.add(u64, try std.math.mul(u64, count, tuple + 12), try std.math.mul(u64, nodes, 16 + 2 * tuple)));
}
fn scratchEntries(spec: Spec, count: usize) !usize {
    return std.math.mul(usize, count, if (spec.dimensions == 1 and count > 1) @as(usize, 2) else 1);
}
const Work = struct {
    used: usize = 0,
    max: usize,
    fn charge(self: *Work, n: usize) !void {
        try execution.charge(n);
        if (n > self.max -| self.used) return error.QueryTooComplex;
        self.used += n;
    }
};
const Sort = struct {
    axis: usize,
    width: usize,
    work: *Work,
    fn less(s: Sort, left: Entry, right: Entry) !bool {
        try s.work.charge(1 + s.width);
        const order = std.mem.order(u8, left.value[s.axis * s.width ..][0..s.width], right.value[s.axis * s.width ..][0..s.width]);
        return order == .lt or (order == .eq and left.ordinal < right.ordinal);
    }
    fn sift(s: Sort, entries: []Entry, initial: usize) !void {
        var root = initial;
        while (root < entries.len / 2) {
            var child = root * 2 + 1;
            if (child + 1 < entries.len and try s.less(entries[child], entries[child + 1])) child += 1;
            if (!try s.less(entries[root], entries[child])) return;
            std.mem.swap(Entry, &entries[root], &entries[child]);
            root = child;
        }
    }
    fn run(s: Sort, entries: []Entry) !void {
        var root = entries.len / 2;
        while (root != 0) {
            root -= 1;
            try s.sift(entries, root);
        }
        var end = entries.len;
        while (end > 1) {
            end -= 1;
            try s.work.charge(1);
            std.mem.swap(Entry, &entries[0], &entries[end]);
            try s.sift(entries[0..end], 0);
        }
    }
};
fn nodesFor(n: usize) usize {
    if (n == 0) return 0;
    if (n <= leaf_size) return 1;
    return 1 + nodesFor(n / 2) + nodesFor(n - n / 2);
}
fn validSpec(spec: Spec) bool {
    return spec.dimensions > 0 and spec.dimensions <= 16 and
        (spec.bytes_per_axis == 4 or spec.bytes_per_axis == 8 or (spec.dimensions == 1 and spec.bytes_per_axis == 16));
}
fn get(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}
fn put(bytes: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at..][0..4], value, .little);
}

pub fn build(a: A, spec: Spec, rows: []const []const []const u8, options: Options) ![]u8 {
    if (rows.len > std.math.maxInt(u32)) return error.InvalidPoint;
    return buildInput(false, a, spec, @intCast(rows.len), rows, options);
}
/// Sparse input for indexes whose physical document IDs are not dense (column deltas).
pub const Point = struct { doc: u32, value: []const u8 };
pub const ValuePoint = struct {
    doc: u32,
    ordinal: u32,
    bytes: [128]u8 = undefined,
    len: u8,
    pub inline fn slice(self: *const ValuePoint) []const u8 {
        return self.bytes[0..self.len];
    }
};
pub fn buildPoints(a: A, spec: Spec, docs: u32, points: []const Point, options: Options) ![]u8 {
    return buildInput(true, a, spec, docs, points, options);
}

// The two input contracts differ only while counting/filling the existing
// Entry scratch. One owner constructs every stored tree image after that.
fn buildInput(comptime sparse: bool, a: A, spec: Spec, docs: u32, input: anytype, options: Options) ![]u8 {
    if (!validSpec(spec)) return error.InvalidPoint;
    const tuple_bytes = @as(usize, spec.dimensions) * spec.bytes_per_axis;
    var work = Work{ .max = options.max_work };
    const count = if (sparse) input.len else blk: {
        var count: usize = 0;
        for (input) |row| {
            try work.charge(1);
            count = std.math.add(usize, count, row.len) catch return error.QueryTooComplex;
            for (row) |value| {
                try work.charge(tuple_bytes);
                _ = try spec.coordinates(value);
            }
        }
        break :blk count;
    };
    if (count > std.math.maxInt(u32) or count > options.max_bytes / (@sizeOf(Entry) + tuple_bytes + 12)) return error.QueryTooComplex;
    const nodes = nodesFor(count);
    const point_bytes = try std.math.mul(usize, count, tuple_bytes + 8);
    const inverse_bytes = try std.math.mul(usize, count, 4);
    const node_bytes = try std.math.mul(usize, nodes, 16 + 2 * tuple_bytes);
    const size = try std.math.add(usize, head, try std.math.add(usize, point_bytes, try std.math.add(usize, inverse_bytes, node_bytes)));
    const scratch_count = try scratchEntries(spec, count);
    const scratch_bytes = try std.math.mul(usize, scratch_count, @sizeOf(Entry));
    if (size > options.max_bytes or scratch_bytes > options.max_bytes - size) return error.QueryTooComplex;
    const scratch = try a.alloc(Entry, scratch_count);
    defer a.free(scratch);
    const entries = scratch[0..count];
    if (sparse) {
        for (entries, input, 0..) |*entry, point_value, ordinal| {
            try work.charge(1 + tuple_bytes);
            if (point_value.doc >= docs) return error.InvalidPoint;
            entry.* = .{ .doc = point_value.doc, .ordinal = @intCast(ordinal), .value = try spec.coordinates(point_value.value) };
        }
    } else {
        var ordinal: usize = 0;
        for (input, 0..) |row, doc| for (row) |value| {
            entries[ordinal] = .{ .doc = @intCast(doc), .ordinal = @intCast(ordinal), .value = try spec.coordinates(value) };
            ordinal += 1;
        };
    }
    const image = try a.alloc(u8, size);
    errdefer a.free(image);
    @memcpy(image[0..4], "WMP1");
    std.mem.writeInt(u16, image[4..6], 1, .little);
    image[6] = spec.dimensions;
    image[7] = spec.bytes_per_axis | (if (spec.prefix) @as(u8, 128) else 0);
    put(image, 8, @intCast(docs));
    put(image, 12, @intCast(count));
    put(image, 16, @intCast(nodes));
    var builder = Builder{ .image = image, .spec = spec, .tuple_bytes = tuple_bytes, .node_offset = head + point_bytes + inverse_bytes, .work = &work };
    if (spec.dimensions == 1 and count > 1) try builder.sortScalar(entries, scratch[count..]);
    if (count != 0) _ = try builder.node(entries, 0, 0);
    std.debug.assert(builder.next == nodes);
    for (entries, 0..) |entry, i| {
        try work.charge(1 + tuple_bytes);
        const at = head + i * (tuple_bytes + 8);
        put(image, at, entry.doc);
        put(image, at + 4, entry.ordinal);
        @memcpy(image[at + 8 ..][0..tuple_bytes], entry.value);
        put(image, head + point_bytes + @as(usize, entry.ordinal) * 4, @intCast(i));
    }
    return image;
}
const Builder = struct {
    image: []u8,
    spec: Spec,
    tuple_bytes: usize,
    node_offset: usize,
    next: u32 = 0,
    work: *Work,
    fn sortScalar(self: *Builder, entries: []Entry, scratch: []Entry) !void {
        // Stable LSD radix order preserves the initial ordinal tie-break.
        // Canonical big-endian keys have an even width, so the last pass
        // writes back into entries without another whole-array copy.
        var source = entries;
        var target = scratch;
        var byte = self.tuple_bytes;
        while (byte != 0) {
            byte -= 1;
            var offsets: [256]usize = @splat(0);
            for (source) |entry| {
                try self.work.charge(1);
                offsets[entry.value[byte]] += 1;
            }
            try self.work.charge(offsets.len);
            var total: usize = 0;
            for (&offsets) |*offset| {
                const count = offset.*;
                offset.* = total;
                total += count;
            }
            for (source) |entry| {
                try self.work.charge(1);
                const offset = &offsets[entry.value[byte]];
                target[offset.*] = entry;
                offset.* += 1;
            }
            std.mem.swap([]Entry, &source, &target);
        }
        std.debug.assert(source.ptr == entries.ptr);
    }
    fn node(self: *Builder, entries: []Entry, start: u32, depth: usize) anyerror!u32 {
        const id = self.next;
        self.next += 1;
        const at = self.node_offset + @as(usize, id) * (16 + 2 * self.tuple_bytes);
        const bounds = self.image[at + 16 ..][0 .. 2 * self.tuple_bytes];
        @memcpy(bounds[0..self.tuple_bytes], entries[0].value);
        @memcpy(bounds[self.tuple_bytes..], entries[0].value);
        if (self.spec.dimensions == 1) {
            try self.work.charge(2 * self.tuple_bytes);
            @memcpy(bounds[self.tuple_bytes..], entries[entries.len - 1].value);
        } else for (entries) |entry| {
            try self.work.charge(self.tuple_bytes);
            for (0..self.spec.dimensions) |axis| {
                const offset = axis * self.spec.bytes_per_axis;
                const v = entry.value[offset..][0..self.spec.bytes_per_axis];
                const low = bounds[offset..][0..self.spec.bytes_per_axis];
                const high = bounds[self.tuple_bytes + offset ..][0..self.spec.bytes_per_axis];
                if (std.mem.order(u8, v, low) == .lt) @memcpy(low, v);
                if (std.mem.order(u8, v, high) == .gt) @memcpy(high, v);
            }
        }
        put(self.image, at, start);
        put(self.image, at + 4, @intCast(entries.len));
        put(self.image, at + 8, absent);
        put(self.image, at + 12, absent);
        if (entries.len > leaf_size) {
            // Fallible heapsort checks limits/cancellation inside comparisons,
            // rather than only before a potentially large root sort.
            // Scalar entries already have a stable total order. Other
            // dimensions rotate axes at each split.
            if (self.spec.dimensions > 1)
                try (Sort{ .axis = depth % self.spec.dimensions, .width = self.spec.bytes_per_axis, .work = self.work }).run(entries);
            const mid = entries.len / 2;
            const left = try self.node(entries[0..mid], start, depth + 1);
            const right = try self.node(entries[mid..], start + @as(u32, @intCast(mid)), depth + 1);
            put(self.image, at + 8, left);
            put(self.image, at + 12, right);
        }
        return id;
    }
};
pub const Reader = struct {
    const max_tuple_bytes = 128;
    const max_point_stride = max_tuple_bytes + 8;
    const max_node_stride = 16 + 2 * max_tuple_bytes;

    source: formats_mod.ByteSource = .{ .slice = &.{} },
    image: []const u8,
    spec: Spec,
    docs: u32,
    count: u32,
    nodes: u32,
    tuple_bytes: usize,
    point_stride: usize,
    inverse_offset: usize,
    node_offset: usize,

    /// Header-only decoding of immutable bytes validated by the column reader.
    pub fn init(image: []const u8) !Reader {
        return initSource(.fromSlice(image));
    }

    pub fn initSource(source: formats_mod.ByteSource) !Reader {
        const total = std.math.cast(usize, source.len()) orelse return error.CorruptFile;
        if (total < head) return error.CorruptFile;
        var hdr: [head]u8 = undefined;
        try source.readExact(0, &hdr);
        if (!std.mem.eql(u8, hdr[0..4], "WMP1") or std.mem.readInt(u16, hdr[4..6], .little) != 1) return error.CorruptFile;
        const spec = Spec{ .dimensions = hdr[6], .bytes_per_axis = hdr[7] & 127, .prefix = hdr[7] & 128 != 0 };
        if (!validSpec(spec)) return error.CorruptFile;
        const tuple_bytes = @as(usize, spec.dimensions) * spec.bytes_per_axis;
        const count = get(&hdr, 12);
        const nodes = get(&hdr, 16);
        const inverse_offset = std.math.add(usize, head, std.math.mul(usize, count, tuple_bytes + 8) catch return error.CorruptFile) catch return error.CorruptFile;
        const node_offset = std.math.add(usize, inverse_offset, std.math.mul(usize, count, 4) catch return error.CorruptFile) catch return error.CorruptFile;
        const end = std.math.add(usize, node_offset, std.math.mul(usize, nodes, 16 + 2 * tuple_bytes) catch return error.CorruptFile) catch return error.CorruptFile;
        if (end != total or (count == 0) != (nodes == 0) or @as(u64, nodes) > @as(u64, count) * 2) return error.CorruptFile;
        return .{
            .source = source,
            .image = source.sliceOrNull() orelse &.{},
            .spec = spec,
            .docs = get(&hdr, 8),
            .count = count,
            .nodes = nodes,
            .tuple_bytes = tuple_bytes,
            .point_stride = tuple_bytes + 8,
            .inverse_offset = inverse_offset,
            .node_offset = node_offset,
        };
    }

    inline fn sliceBytes(self: Reader) ?[]const u8 {
        if (self.source == .file) return null;
        return if (self.source.slice.len != 0) self.source.slice else self.image;
    }

    inline fn readPoint(self: Reader, index: usize, buf: *[max_point_stride]u8) error{CorruptFile}![]const u8 {
        const off = head + index * self.point_stride;
        if (self.sliceBytes()) |img| return img[off..][0..self.point_stride];
        self.source.readExact(off, buf[0..self.point_stride]) catch return error.CorruptFile;
        return buf[0..self.point_stride];
    }

    inline fn readPointBatch(self: Reader, start: usize, batch_count: usize, buf: *[leaf_size * max_point_stride]u8) error{CorruptFile}![]const u8 {
        std.debug.assert(batch_count <= leaf_size);
        const bytes = batch_count * self.point_stride;
        const off = head + start * self.point_stride;
        if (self.sliceBytes()) |img| return img[off..][0..bytes];
        self.source.readExact(off, buf[0..bytes]) catch return error.CorruptFile;
        return buf[0..bytes];
    }

    inline fn readInverse(self: Reader, ordinal: usize) error{CorruptFile}!u32 {
        const off = self.inverse_offset + ordinal * 4;
        if (self.sliceBytes()) |img| return get(img, off);
        return self.source.readU32(off) catch return error.CorruptFile;
    }

    pub fn pointAtValue(self: Reader, index: usize) error{CorruptFile}!ValuePoint {
        if (index >= self.count) return error.CorruptFile;
        var pbuf: [max_point_stride]u8 = undefined;
        const p = try self.readPoint(index, &pbuf);
        var out = ValuePoint{ .doc = get(p, 0), .ordinal = get(p, 4), .len = @intCast(self.tuple_bytes) };
        @memcpy(out.bytes[0..self.tuple_bytes], p[8 .. 8 + self.tuple_bytes]);
        return out;
    }

    pub fn pointOrdinalValue(self: Reader, ordinal: usize) error{CorruptFile}!ValuePoint {
        if (ordinal >= self.count) return error.CorruptFile;
        const idx = try self.readInverse(ordinal);
        return self.pointAtValue(idx);
    }

    const TraverseScratch = struct {
        node_buf: [max_node_stride]u8 = undefined,
        batch_buf: [leaf_size * max_point_stride]u8 = undefined,
    };

    inline fn sliceBytesFast(self: Reader) []const u8 {
        return if (self.source.slice.len != 0) self.source.slice else self.image;
    }

    inline fn readNodeMode(self: Reader, comptime is_paged: bool, index: usize, buf: if (is_paged) *[max_node_stride]u8 else void) error{CorruptFile}![]const u8 {
        const stride = 16 + 2 * self.tuple_bytes;
        const off = self.node_offset + index * stride;
        if (!is_paged) return self.sliceBytesFast()[off..][0..stride];
        self.source.readExact(off, buf[0..stride]) catch return error.CorruptFile;
        return buf[0..stride];
    }

    inline fn readPointBatchMode(self: Reader, comptime is_paged: bool, start: usize, batch_count: usize, buf: if (is_paged) *[leaf_size * max_point_stride]u8 else void) error{CorruptFile}![]const u8 {
        std.debug.assert(batch_count <= leaf_size);
        const bytes = batch_count * self.point_stride;
        const off = head + start * self.point_stride;
        if (!is_paged) return self.sliceBytesFast()[off..][0..bytes];
        self.source.readExact(off, buf[0..bytes]) catch return error.CorruptFile;
        return buf[0..bytes];
    }

    /// Proves cell bounds and ordinal bijection before an optional payload index is queried.
    pub fn validateStructure(self: Reader) !void {
        var batch_buf: [leaf_size * max_point_stride]u8 = undefined;
        var base_i: usize = 0;
        while (base_i < self.count) {
            const chunk: usize = @min(@as(usize, leaf_size), self.count - base_i);
            const batch = try self.readPointBatch(base_i, chunk, &batch_buf);
            for (0..chunk) |local| {
                const i = base_i + local;
                try execution.charge(1);
                const p = batch[local * self.point_stride ..][0..self.point_stride];
                const ordinal = get(p, 4);
                if (get(p, 0) >= self.docs or ordinal >= self.count or (try self.readInverse(ordinal)) != i) return error.CorruptFile;
            }
            base_i += chunk;
        }
        if (self.count != 0) {
            var next: u32 = 0;
            if (self.source == .file) {
                try self.validateNode(true, &next, 0, self.count, 0, &batch_buf);
            } else {
                try self.validateNode(false, &next, 0, self.count, 0, {});
            }
            if (next != self.nodes) return error.CorruptFile;
        }
    }
    fn validateBox(self: Reader, low: []const u8, high: []const u8) TraverseError!void {
        if (low.len != self.tuple_bytes or high.len != self.tuple_bytes) return error.InvalidQuery;
        for (0..self.spec.dimensions) |axis| {
            const at = axis * self.spec.bytes_per_axis;
            if (std.mem.order(u8, low[at..][0..self.spec.bytes_per_axis], high[at..][0..self.spec.bytes_per_axis]) == .gt) return error.InvalidQuery;
        }
    }
    pub fn countUpper(self: Reader, low: []const u8, high: []const u8) TraverseError!u64 {
        try self.validateBox(low, high);
        if (self.nodes == 0) return 0;
        if (self.source == .file) return self.countPaged(false, low, high);
        return self.countNode(false, false, 0, low, high, 0, {});
    }
    /// Exact point count, not distinct document count. Complete cells reuse
    /// validated counts; boundary leaves test actual values. A consumer needs
    /// its own document bijection proof before treating this as a doc count.
    pub fn countExact(self: Reader, low: []const u8, high: []const u8) TraverseError!u64 {
        try self.validateBox(low, high);
        if (self.nodes == 0) return 0;
        if (self.source == .file) return self.countPaged(true, low, high);
        return self.countNode(false, true, 0, low, high, 0, {});
    }
    noinline fn countPaged(self: Reader, comptime exact: bool, low: []const u8, high: []const u8) TraverseError!u64 {
        var scratch: TraverseScratch = undefined;
        return self.countNode(true, exact, 0, low, high, 0, &scratch);
    }
    fn countNode(self: Reader, comptime is_paged: bool, comptime exact: bool, id: u32, low: []const u8, high: []const u8, depth: usize, scratch: if (is_paged) *TraverseScratch else void) TraverseError!u64 {
        if (depth > 32 or id >= self.nodes) return error.CorruptFile;
        const n = try self.readNodeMode(is_paged, id, if (is_paged) &scratch.node_buf else {});
        var inside = true;
        for (0..self.spec.dimensions) |axis| {
            try execution.charge(1);
            const at = axis * self.spec.bytes_per_axis;
            const l = n[16 + at ..][0..self.spec.bytes_per_axis];
            const h = n[16 + self.tuple_bytes + at ..][0..self.spec.bytes_per_axis];
            if (std.mem.order(u8, h, low[at..][0..self.spec.bytes_per_axis]) == .lt or std.mem.order(u8, l, high[at..][0..self.spec.bytes_per_axis]) == .gt) return 0;
            if (std.mem.order(u8, l, low[at..][0..self.spec.bytes_per_axis]) == .lt or std.mem.order(u8, h, high[at..][0..self.spec.bytes_per_axis]) == .gt) inside = false;
        }
        if (inside or (!exact and get(n, 8) == absent)) return get(n, 4);
        if (get(n, 8) == absent) {
            const start = get(n, 0);
            const count = get(n, 4);
            if (start > self.count or count > self.count - start or count > leaf_size) return error.CorruptFile;
            const batch = try self.readPointBatchMode(is_paged, start, count, if (is_paged) &scratch.batch_buf else {});
            var matches: u64 = 0;
            for (0..count) |local| {
                try execution.charge(1);
                const p = batch[local * self.point_stride ..][0..self.point_stride];
                var included = true;
                for (0..self.spec.dimensions) |axis| {
                    const at = axis * self.spec.bytes_per_axis;
                    const value = p[8 + at ..][0..self.spec.bytes_per_axis];
                    if (std.mem.order(u8, value, low[at..][0..self.spec.bytes_per_axis]) == .lt or std.mem.order(u8, value, high[at..][0..self.spec.bytes_per_axis]) == .gt) {
                        included = false;
                        break;
                    }
                }
                matches += @intFromBool(included);
            }
            return matches;
        }
        const left_id = get(n, 8);
        const right_id = get(n, 12);
        return try self.countNode(is_paged, exact, left_id, low, high, depth + 1, scratch) + try self.countNode(is_paged, exact, right_id, low, high, depth + 1, scratch);
    }
    pub fn intersectDocs(self: Reader, low: []const u8, high: []const u8, visitor: anytype) (TraverseError || error{OutOfMemory})!void {
        try self.validateBox(low, high);
        if (self.nodes == 0) return;
        if (self.source == .file) return self.intersectDocsPaged(low, high, visitor);
        try self.visitDocs(false, 0, low, high, visitor, 0, {});
    }
    noinline fn intersectDocsPaged(self: Reader, low: []const u8, high: []const u8, visitor: anytype) (TraverseError || error{OutOfMemory})!void {
        var scratch: TraverseScratch = undefined;
        try self.visitDocs(true, 0, low, high, visitor, 0, &scratch);
    }
    fn visitDocs(self: Reader, comptime is_paged: bool, id: u32, low: []const u8, high: []const u8, visitor: anytype, depth: usize, scratch: if (is_paged) *TraverseScratch else void) (TraverseError || error{OutOfMemory})!void {
        if (depth > 32 or id >= self.nodes) return error.CorruptFile;
        const n = try self.readNodeMode(is_paged, id, if (is_paged) &scratch.node_buf else {});
        const start = get(n, 0);
        const count = get(n, 4);
        if (start > self.count or count > self.count - start) return error.CorruptFile;
        var inside = true;
        for (0..self.spec.dimensions) |axis| {
            try execution.charge(1);
            const at = axis * self.spec.bytes_per_axis;
            const l = n[16 + at ..][0..self.spec.bytes_per_axis];
            const h = n[16 + self.tuple_bytes + at ..][0..self.spec.bytes_per_axis];
            if (std.mem.order(u8, h, low[at..][0..self.spec.bytes_per_axis]) == .lt or std.mem.order(u8, l, high[at..][0..self.spec.bytes_per_axis]) == .gt) return;
            if (std.mem.order(u8, l, low[at..][0..self.spec.bytes_per_axis]) == .lt or std.mem.order(u8, h, high[at..][0..self.spec.bytes_per_axis]) == .gt) inside = false;
        }
        if (inside or get(n, 8) == absent) {
            var offset: usize = 0;
            while (offset < count) {
                const chunk: usize = @min(@as(usize, leaf_size), count - offset);
                const batch = try self.readPointBatchMode(is_paged, start + offset, chunk, if (is_paged) &scratch.batch_buf else {});
                for (0..chunk) |local| {
                    try execution.charge(1);
                    const p = batch[local * self.point_stride ..][0..self.point_stride];
                    var matches = true;
                    if (!inside) for (0..self.spec.dimensions) |axis| {
                        const at = axis * self.spec.bytes_per_axis;
                        const value = p[8 + at ..][0..self.spec.bytes_per_axis];
                        if (std.mem.order(u8, value, low[at..][0..self.spec.bytes_per_axis]) == .lt or std.mem.order(u8, value, high[at..][0..self.spec.bytes_per_axis]) == .gt) {
                            matches = false;
                            break;
                        }
                    };
                    if (matches) {
                        const doc = get(p, 0);
                        if (doc >= self.docs) return error.CorruptFile;
                        try visitor.visit(doc);
                    }
                }
                offset += chunk;
            }
            return;
        }
        const left_id = get(n, 8);
        const right_id = get(n, 12);
        try self.visitDocs(is_paged, left_id, low, high, visitor, depth + 1, scratch);
        try self.visitDocs(is_paged, right_id, low, high, visitor, depth + 1, scratch);
    }
    /// Allocation-free bijection/cell validation against the authoritative column.
    pub fn validate(self: Reader, column: anytype) !void {
        if (self.docs != column.docs or self.count != column.valueCount()) return error.CorruptFile;
        var batch_buf: [leaf_size * max_point_stride]u8 = undefined;
        var coord_buf: [max_tuple_bytes]u8 = undefined;
        var base_i: usize = 0;
        while (base_i < self.count) {
            const chunk: usize = @min(@as(usize, leaf_size), self.count - base_i);
            const batch = try self.readPointBatch(base_i, chunk, &batch_buf);
            for (0..chunk) |local| {
                const i = base_i + local;
                try execution.charge(self.tuple_bytes + 1);
                const p = batch[local * self.point_stride ..][0..self.point_stride];
                const doc = get(p, 0);
                const ordinal = get(p, 4);
                if (doc >= self.docs or ordinal >= self.count or (try self.readInverse(ordinal)) != i) return error.CorruptFile;
                const range = try column.docRange(doc);
                if (ordinal < range.start or ordinal >= range.end) return error.CorruptFile;
                const row = try column.row(doc);
                const source = try row.readCoordinates(@intCast(ordinal - range.start), self.spec, &coord_buf);
                if (!std.mem.eql(u8, p[8 .. 8 + self.tuple_bytes], source)) return error.CorruptFile;
            }
            base_i += chunk;
        }
        if (self.count == 0) return;
        var next: u32 = 0;
        if (self.source == .file) {
            try self.validateNode(true, &next, 0, self.count, 0, &batch_buf);
        } else {
            try self.validateNode(false, &next, 0, self.count, 0, {});
        }
        if (next != self.nodes) return error.CorruptFile;
    }
    fn validateNode(self: Reader, comptime is_paged: bool, next: *u32, start: u32, count: u32, depth: usize, leaf_batch_buf: if (is_paged) *[leaf_size * max_point_stride]u8 else void) anyerror!void {
        if (depth > 32 or next.* >= self.nodes or count == 0) return error.CorruptFile;
        try execution.charge(1 + self.tuple_bytes);
        var node_buf: if (is_paged) [max_node_stride]u8 else void = undefined;
        const n = try self.readNodeMode(is_paged, next.*, if (is_paged) &node_buf else {});
        next.* += 1;
        if (get(n, 0) != start or get(n, 4) != count) return error.CorruptFile;
        const low = n[16..][0..self.tuple_bytes];
        const high = n[16 + self.tuple_bytes ..][0..self.tuple_bytes];
        if (count <= leaf_size) {
            if (get(n, 8) != absent or get(n, 12) != absent) return error.CorruptFile;
            const batch = try self.readPointBatchMode(is_paged, start, count, leaf_batch_buf);
            for (0..self.spec.dimensions) |axis| {
                const at = axis * self.spec.bytes_per_axis;
                var actual_low = batch[8 + at ..][0..self.spec.bytes_per_axis];
                var actual_high = actual_low;
                for (0..count) |local| {
                    try execution.charge(self.spec.bytes_per_axis);
                    const value = batch[local * self.point_stride + 8 + at ..][0..self.spec.bytes_per_axis];
                    if (std.mem.order(u8, value, actual_low) == .lt) actual_low = value;
                    if (std.mem.order(u8, value, actual_high) == .gt) actual_high = value;
                }
                if (!std.mem.eql(u8, actual_low, low[at..][0..self.spec.bytes_per_axis]) or !std.mem.eql(u8, actual_high, high[at..][0..self.spec.bytes_per_axis])) return error.CorruptFile;
            }
        } else {
            if (get(n, 8) != next.*) return error.CorruptFile;
            if (next.* >= self.nodes) return error.CorruptFile;
            var left_buf: if (is_paged) [max_node_stride]u8 else void = undefined;
            const left = try self.readNodeMode(is_paged, next.*, if (is_paged) &left_buf else {});
            try self.validateNode(is_paged, next, start, count / 2, depth + 1, leaf_batch_buf);
            if (get(n, 12) != next.*) return error.CorruptFile;
            if (next.* >= self.nodes) return error.CorruptFile;
            var right_buf: if (is_paged) [max_node_stride]u8 else void = undefined;
            const right = try self.readNodeMode(is_paged, next.*, if (is_paged) &right_buf else {});
            try self.validateNode(is_paged, next, start + count / 2, count - count / 2, depth + 1, leaf_batch_buf);
            const split = (depth % self.spec.dimensions) * self.spec.bytes_per_axis;
            if (std.mem.order(u8, left[16 + self.tuple_bytes + split ..][0..self.spec.bytes_per_axis], right[16 + split ..][0..self.spec.bytes_per_axis]) == .gt) return error.CorruptFile;
            for (0..self.spec.dimensions) |axis| {
                const at = axis * self.spec.bytes_per_axis;
                const l = left[16 + at ..][0..self.spec.bytes_per_axis];
                const r = right[16 + at ..][0..self.spec.bytes_per_axis];
                const lh = left[16 + self.tuple_bytes + at ..][0..self.spec.bytes_per_axis];
                const rh = right[16 + self.tuple_bytes + at ..][0..self.spec.bytes_per_axis];
                if (!std.mem.eql(u8, low[at..][0..self.spec.bytes_per_axis], if (std.mem.order(u8, l, r) == .lt) l else r) or
                    !std.mem.eql(u8, high[at..][0..self.spec.bytes_per_axis], if (std.mem.order(u8, lh, rh) == .gt) lh else rh)) return error.CorruptFile;
            }
        }
    }
    pub fn intersect(self: Reader, low: []const u8, high: []const u8, bits: []u8) TraverseError!void {
        if (bits.len != presence_mod.maskBytes(self.docs)) return error.InvalidQuery;
        try self.validateBox(low, high);
        if (self.nodes == 0) return;
        if (self.source == .file) return self.intersectPaged(low, high, bits);
        try self.visit(false, 0, low, high, bits, 0, {});
    }
    noinline fn intersectPaged(self: Reader, low: []const u8, high: []const u8, bits: []u8) TraverseError!void {
        var scratch: TraverseScratch = undefined;
        try self.visit(true, 0, low, high, bits, 0, &scratch);
    }
    fn visit(self: Reader, comptime is_paged: bool, id: u32, low: []const u8, high: []const u8, bits: []u8, depth: usize, scratch: if (is_paged) *TraverseScratch else void) TraverseError!void {
        if (depth > 32 or id >= self.nodes) return error.CorruptFile;
        const n = try self.readNodeMode(is_paged, id, if (is_paged) &scratch.node_buf else {});
        const start = get(n, 0);
        const count = get(n, 4);
        if (start > self.count or count > self.count - start) return error.CorruptFile;
        var inside = true;
        for (0..self.spec.dimensions) |axis| {
            try execution.charge(self.spec.bytes_per_axis);
            const at = axis * self.spec.bytes_per_axis;
            const cell_low = n[16 + at ..][0..self.spec.bytes_per_axis];
            const cell_high = n[16 + self.tuple_bytes + at ..][0..self.spec.bytes_per_axis];
            if (std.mem.order(u8, cell_high, low[at..][0..self.spec.bytes_per_axis]) == .lt or std.mem.order(u8, cell_low, high[at..][0..self.spec.bytes_per_axis]) == .gt) return;
            if (std.mem.order(u8, cell_low, low[at..][0..self.spec.bytes_per_axis]) == .lt or std.mem.order(u8, cell_high, high[at..][0..self.spec.bytes_per_axis]) == .gt) inside = false;
        }
        if (inside or get(n, 8) == absent) {
            var offset: usize = 0;
            while (offset < count) {
                const chunk: usize = @min(@as(usize, leaf_size), count - offset);
                const batch = try self.readPointBatchMode(is_paged, start + offset, chunk, if (is_paged) &scratch.batch_buf else {});
                for (0..chunk) |local| {
                    try execution.charge(1);
                    const p = batch[local * self.point_stride ..][0..self.point_stride];
                    if (!inside) {
                        var matches = true;
                        for (0..self.spec.dimensions) |axis| {
                            try execution.charge(self.spec.bytes_per_axis);
                            const at = axis * self.spec.bytes_per_axis;
                            const value = p[8 + at ..][0..self.spec.bytes_per_axis];
                            if (std.mem.order(u8, value, low[at..][0..self.spec.bytes_per_axis]) == .lt or std.mem.order(u8, value, high[at..][0..self.spec.bytes_per_axis]) == .gt) {
                                matches = false;
                                break;
                            }
                        }
                        if (!matches) continue;
                    }
                    const doc = get(p, 0);
                    if (doc >= self.docs) return error.CorruptFile;
                    presence_mod.set(bits, doc);
                }
                offset += chunk;
            }
        } else {
            const left_id = get(n, 8);
            const right_id = get(n, 12);
            try self.visit(is_paged, left_id, low, high, bits, depth + 1, scratch);
            try self.visit(is_paged, right_id, low, high, bits, depth + 1, scratch);
        }
    }
};

test "spatial tree single dimension large scalar ranges fit bounded build work" {
    const a = std.testing.allocator;
    const count = 50_000;
    const values = try a.alloc([8]u8, count);
    defer a.free(values);
    const points = try a.alloc(Point, count);
    defer a.free(points);
    const bits = try a.alloc(u8, presence_mod.maskBytes(count));
    defer a.free(bits);
    for (0..4) |pattern| {
        for (points, values, 0..) |*point, *value, i| {
            const number: u64 = switch (pattern) {
                0 => 5,
                1 => (i * 37) % 257,
                2 => i,
                else => count - 1 - i,
            };
            std.mem.writeInt(u64, value, number, .big);
            point.* = .{ .doc = @intCast((i * 7919) % count), .value = value };
        }
        const image = blk: {
            var scope = execution.Scope{ .cancelled = null, .max_work = 2_000_000 };
            scope.enter();
            defer scope.leave();
            // A linear allowance rejects comparison sorting or repeated
            // descendant-bound scans while preserving cancellation checks.
            const result = try buildPoints(a, .{ .dimensions = 1, .bytes_per_axis = 8 }, count, points, .{ .max_work = 2_000_000 });
            std.debug.print("spatial single-dimension points={d} pattern={d} build_work={d}\n", .{ count, pattern, scope.work.load(.monotonic) });
            break :blk result;
        };
        defer a.free(image);
        const tree = try Reader.init(image);
        try tree.validateStructure();
        for (points, 0..) |point, ordinal| {
            const restored = try tree.pointOrdinalValue(ordinal);
            try std.testing.expectEqual(point.doc, restored.doc);
            try std.testing.expectEqualSlices(u8, point.value, restored.slice());
        }
        for ([_][2]u64{ .{ 0, 256 }, .{ 0, 0 }, .{ 5, 5 }, .{ 7, 31 }, .{ 256, 256 }, .{ 257, 300 } }) |range| {
            var low: [8]u8 = undefined;
            var high: [8]u8 = undefined;
            std.mem.writeInt(u64, &low, range[0], .big);
            std.mem.writeInt(u64, &high, range[1], .big);
            @memset(bits, 0);
            try tree.intersect(&low, &high, bits);
            var exact_points: u64 = 0;
            for (points, 0..) |point, i| {
                const expected: u64 = switch (pattern) {
                    0 => 5,
                    1 => (i * 37) % 257,
                    2 => i,
                    else => count - 1 - i,
                };
                const matches = expected >= range[0] and expected <= range[1];
                exact_points += @intFromBool(matches);
                try std.testing.expectEqual(matches, presence_mod.bit(bits, point.doc));
            }
            try std.testing.expectEqual(exact_points, try tree.countExact(&low, &high));
        }
    }
}

test "spatial scalar radix widths allocation and explicit limits" {
    const a = std.testing.allocator;
    var values: [65][16]u8 = undefined;
    var points: [65]Point = undefined;
    const Run = struct {
        fn run(alloc: A, spec: Spec, input: []const Point) !void {
            const image = try buildPoints(alloc, spec, 65, input, .{});
            defer alloc.free(image);
            const reader = try Reader.init(image);
            try reader.validateStructure();
            for (1..reader.count) |i| try std.testing.expect(std.mem.order(u8, (try reader.pointAtValue(i - 1)).slice(), (try reader.pointAtValue(i)).slice()) != .gt);
            for (input, 0..) |point, ordinal| {
                const restored = try reader.pointOrdinalValue(ordinal);
                try std.testing.expectEqual(point.doc, restored.doc);
                try std.testing.expectEqualSlices(u8, point.value, restored.slice());
            }
        }
    };
    for ([_]u8{ 4, 8, 16 }) |width| {
        for (&points, &values, 0..) |*point, *value, i| {
            for (value, 0..) |*byte, j| byte.* = @truncate((64 - i) * (j + 13));
            point.* = .{ .doc = @intCast(i), .value = value[0..width] };
        }
        const spec = Spec{ .dimensions = 1, .bytes_per_axis = width };
        try allocation_test_mod.checkAllFailures(a, Run.run, .{ spec, &points });
        const bytes = head + points.len * (@as(usize, width) + 12) + nodesFor(points.len) * (16 + 2 * @as(usize, width));
        try std.testing.expectError(error.QueryTooComplex, buildPoints(a, spec, 65, &points, .{ .max_bytes = bytes + points.len * @sizeOf(Entry) }));
        try std.testing.expectError(error.QueryTooComplex, buildPoints(a, spec, 65, &points, .{ .max_work = points.len * (1 + @as(usize, width)) + 5 }));
        var cancelled = std.atomic.Value(bool).init(true);
        var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 100_000_000 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.SearchCancelled, buildPoints(a, spec, 65, &points, .{}));
    }
}

fn repairCrc(image: []u8) void {
    std.mem.writeInt(u32, image[image.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(image[0 .. image.len - 4]), .little);
}
test "spatial tree persisted cells exact independent boxes and corruption" {
    const binary = binary_mod;
    const typed = typed_mod;
    const f = formats_mod;
    const a = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const def = schema_mod.FieldDef{ .name = "p", .type = .i64_point, .dimensions = 2, .multi_valued = true };
    const rows = try arena.alloc([]const []const u8, 257);
    for (rows, 0..) |*row, doc| {
        const n: usize = if (doc % 17 == 0) 0 else if (doc % 11 == 0) 2 else 1;
        const values = try arena.alloc([]const u8, n);
        for (values, 0..) |*value, j| {
            const x = @as(i64, @intCast((doc * 37 + j * 13) % 101)) - 50;
            const y = @as(i64, @intCast((doc * 23 + j * 7) % 97)) - 48;
            value.* = try typed.encode(arena, def, try std.fmt.allocPrint(arena, "[{d},{d}]", .{ x, y }));
        }
        row.* = values;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var target = f.ListSink{ .list = &out, .gpa = a };
    var writer = try binary.Writer.init(target.sink(), @intCast(rows.len), 1);
    try writer.fieldIndexed(a, 0, rows, def);
    try writer.finish();
    const reader = try binary.Reader.init(out.items);
    const col = (try reader.field(0)).?;
    const tree = col.tree.?;
    try std.testing.expect(tree.nodes > 1);
    const bits = try arena.alloc(u8, presence_mod.maskBytes(@intCast(rows.len)));
    for ([_][4]i64{
        .{ -50, -48, 50, 48 }, .{ -7, -13, 19, 31 }, .{ 0, 0, 0, 0 }, .{ 100, 100, 101, 101 }, .{ -50, -48, -49, -47 },
    }) |box| {
        const low = try typed.encode(arena, def, try std.fmt.allocPrint(arena, "[{d},{d}]", .{ box[0], box[1] }));
        const high = try typed.encode(arena, def, try std.fmt.allocPrint(arena, "[{d},{d}]", .{ box[2], box[3] }));
        @memset(bits, 0);
        try tree.intersect(low, high, bits);
        for (rows, 0..) |row, doc| {
            var expected = false;
            for (0..row.len) |j| {
                const x = @as(i64, @intCast((doc * 37 + j * 13) % 101)) - 50;
                const y = @as(i64, @intCast((doc * 23 + j * 7) % 97)) - 48;
                expected = expected or (x >= box[0] and x <= box[2] and y >= box[1] and y <= box[3]);
            }
            try std.testing.expectEqual(expected, presence_mod.bit(bits, @intCast(doc)));
        }
    }
    const at = @intFromPtr(tree.image.ptr) - @intFromPtr(out.items.ptr);
    // CRC-correct corruption must fail structural validation, including
    // bijection, point/source equality, cell containment and child topology.
    for ([_]usize{
        at + 6, // invalid dimensions
        at + head, // point document id
        at + head + 4, // source ordinal
        at + head + 8, // coordinate disagrees with source
        at + tree.inverse_offset, // inverse permutation
        at + tree.node_offset, // node start
        at + tree.node_offset + 4, // node count
        at + tree.node_offset + 8, // child cycle
        at + tree.node_offset + 16, // cell bound
    }) |offset| {
        const damaged = try a.dupe(u8, out.items);
        defer a.free(damaged);
        damaged[offset] ^= 0x80;
        repairCrc(damaged);
        try std.testing.expectError(error.CorruptFile, binary.Reader.init(damaged));
    }
    for ([_]usize{ 0, 13, 31, 39, at, at + head, out.items.len - 1 }) |end| try std.testing.expectError(error.CorruptFile, binary.Reader.init(out.items[0..end]));
    const Allocations = struct {
        fn run(alloc: A, input: []const []const []const u8) !void {
            const image = try build(alloc, .{ .dimensions = 2, .bytes_per_axis = 8 }, input, .{});
            defer alloc.free(image);
        }
    };
    try allocation_test_mod.checkAllFailures(a, Allocations.run, .{rows});
    try std.testing.expectError(error.QueryTooComplex, build(a, tree.spec, rows, .{ .max_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, build(a, tree.spec, rows, .{ .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, build(a, tree.spec, rows, .{ .max_work = 10_000 }));
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 100_000 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.SearchCancelled, build(a, tree.spec, rows, .{}));
    try std.testing.expectError(error.SearchCancelled, tree.intersect(&(@as([16]u8, @splat(0))), &(@as([16]u8, @splat(0xff))), bits));
}

test "spatial tree query cells independent oracle update NRT merge and owned request limits" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "p", .type = .i64_point, .dimensions = 2, .multi_valued = true });
    _ = try schema.addField(.{ .name = "id", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..193) |doc| {
        const x = @as(i64, @intCast(doc % 17)) - 8;
        const y = @as(i64, @intCast(doc % 13)) - 6;
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = try std.fmt.allocPrint(arena, "[{d},{d}]", .{ x, y }) },
            .{ .field_id = 0, .value = try std.fmt.allocPrint(arena, "[{d},{d}]", .{ y, x }) },
            .{ .field_id = 1, .value = try std.fmt.allocPrint(arena, "{d}", .{doc}) },
        } });
        if (doc == 95 or doc == 191) try writer.flushSegment();
    }
    try writer.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    const q: zs.search.Query = .{ .root = .{ .i64_point_range = .{ .field = 0, .min = &.{ -2, -3 }, .max = &.{ 3, 2 } } } };
    var prepared = try old.prepare(a, q);
    defer prepared.deinit();
    var retained = try old.searchOwnedPrepared(a, &prepared, &.{}, 200, null, .{});
    defer retained.deinit();
    var independent: usize = 0;
    var expected_docs: [193]bool = @splat(false);
    for (0..193) |doc| {
        const x = @as(i64, @intCast(doc % 17)) - 8;
        const y = @as(i64, @intCast(doc % 13)) - 6;
        expected_docs[doc] = (x >= -2 and x <= 3 and y >= -3 and y <= 2) or (y >= -2 and y <= 3 and x >= -3 and x <= 2);
        if (expected_docs[doc]) independent += 1;
    }
    try std.testing.expectEqual(independent, retained.page.hits.len);
    for (retained.page.hits) |hit| {
        const doc: usize = @intCast(try old.segments[hit.segment_ord].columnValue(1, hit.doc_id));
        try std.testing.expect(doc < expected_docs.len);
        try std.testing.expect(expected_docs[doc]);
        expected_docs[doc] = false;
    }
    const saved = old.segments[0].binary_reader.?;
    const col = (try saved.field(0)).?;
    try std.testing.expect(col.tree.?.nodes > 1);
    try std.testing.expectEqualSlices(zs.search.Hit, retained.page.hits, try old.searchExhaustive(arena, q, 200));
    const Allocations = struct {
        fn run(alloc: A, reader: *zs.IndexReader, query: *const zs.PreparedQuery) !void {
            var result = try reader.searchOwnedPrepared(alloc, query, &.{}, 200, null, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Allocations.run, .{ &old, &prepared });
    try std.testing.expectError(error.QueryTooComplex, old.searchOwnedPrepared(a, &prepared, &.{}, 200, null, .{ .max_work = 5 }));
    try std.testing.expectError(error.QueryTooComplex, old.searchOwnedPrepared(a, &prepared, &.{}, 200, null, .{ .max_bytes = 64 }));
    const id1: zs.search.Query = .{ .root = .{ .range = .{ .field = 1, .min = 1, .max = 1 } } };
    _ = try writer.deleteQuery(id1);
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "[0,0]" }, .{ .field_id = 1, .value = "999999" } } });
    var nrt = try writer.reader();
    defer nrt.deinit();
    try std.testing.expectEqual(@as(u64, independent + 1), try nrt.count(arena, q));
    try std.testing.expectEqual(@as(u64, independent), try old.countPrepared(arena, &prepared));
    try std.testing.expectError(error.StalePreparedQuery, nrt.countPrepared(arena, &prepared));
    try writer.optimize();
    try writer.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(u64, independent + 1), try merged.count(arena, q));
    try std.testing.expect((try merged.segments[0].binary_reader.?.field(0)).?.tree != null);
    try zs.integrity.checkIndex(a, io, path);
    try std.testing.expectEqual(independent, retained.page.hits.len);
}

fn pair(csv: []const u8) ![2]i64 {
    var parts = std.mem.splitScalar(u8, csv, ',');
    const x = try std.fmt.parseInt(i64, parts.next() orelse return error.InvalidPoint, 10);
    const y = try std.fmt.parseInt(i64, parts.next() orelse return error.InvalidPoint, 10);
    if (parts.next() != null) return error.InvalidPoint;
    return .{ x, y };
}

test "spatial tree pinned Lucene grid complete hits order scores and bound semantics" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "p", .type = .i64_point, .dimensions = 2, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const docs = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fixtures/spatial_tree_docs.tsv", arena, .limited(1 << 20));
    var rows = std.mem.tokenizeScalar(u8, docs, '\n');
    while (rows.next()) |row| {
        var cells = std.mem.splitScalar(u8, row, '\t');
        _ = cells.next();
        var values = std.mem.tokenizeScalar(u8, cells.next().?, ';');
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        while (values.next()) |value| try fields.append(arena, .{ .field_id = 0, .value = try std.fmt.allocPrint(arena, "[{s}]", .{value}) });
        try writer.addEncodedDocument(.{ .fields = fields.items });
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    try std.testing.expect((try reader.segments[0].binary_reader.?.field(0)).?.tree.?.nodes > 1);
    const fixture = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fixtures/lucene_spatial_tree.tsv", arena, .limited(1 << 20));
    rows = std.mem.tokenizeScalar(u8, fixture, '\n');
    var checked: usize = 0;
    while (rows.next()) |row| {
        var cells = std.mem.splitScalar(u8, row, '\t');
        if (!std.mem.eql(u8, cells.next().?, "Q")) continue;
        const low = try pair(cells.next().?);
        const high = try pair(cells.next().?);
        const query: zs.search.Query = .{ .root = .{ .i64_point_range = .{ .field = 0, .min = &low, .max = &high } } };
        const hits = try reader.search(arena, query, 1100);
        try std.testing.expectEqualSlices(zs.search.Hit, hits, try reader.searchExhaustive(arena, query, 1100));
        var ids = std.mem.tokenizeScalar(u8, cells.next().?, ',');
        for (hits) |hit| {
            try std.testing.expectEqual(try std.fmt.parseInt(u32, ids.next() orelse return error.MissingNativeHit, 10), hit.doc_id);
            try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }
        try std.testing.expect(ids.next() == null);
        try std.testing.expectEqual(@as(u64, hits.len), try reader.count(arena, query));
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), checked);
}

test "spatial tree empty and sixteen exact axes retain extreme tuple identity" {
    const a = std.testing.allocator;
    const binary = binary_mod;
    const f = formats_mod;
    const empty = try build(a, .{ .dimensions = 1, .bytes_per_axis = 16 }, &.{ &.{}, &.{} }, .{});
    defer a.free(empty);
    const empty_tree = try Reader.init(empty);
    var empty_bits = [_]u8{0};
    try empty_tree.intersect(&(@as([16]u8, @splat(0))), &(@as([16]u8, @splat(0xff))), &empty_bits);
    try std.testing.expectEqual(@as(u8, 0), empty_bits[0]);
    var values: [70][128]u8 = undefined;
    var rows: [70][]const []const u8 = undefined;
    var refs: [70][1][]const u8 = undefined;
    for (&values, &refs, &rows, 0..) |*value, *ref, *row, doc| {
        for (0..16) |axis| {
            const v: i64 = if (axis % 2 == 0) std.math.minInt(i64) + @as(i64, @intCast(doc)) else std.math.maxInt(i64) - @as(i64, @intCast(doc));
            std.mem.writeInt(u64, value[axis * 8 ..][0..8], @as(u64, @bitCast(v)) ^ (@as(u64, 1) << 63), .big);
        }
        ref[0] = value;
        row.* = ref;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var sink = f.ListSink{ .list = &out, .gpa = a };
    var writer = try binary.Writer.init(sink.sink(), rows.len, 1);
    try writer.fieldIndexed(a, 0, &rows, .{ .name = "p", .type = .i64_point, .dimensions = 16 });
    try writer.finish();
    const tree = (try (try binary.Reader.init(out.items)).field(0)).?.tree.?;
    var bits: [9]u8 = @splat(0);
    try tree.intersect(&values[37], &values[37], &bits);
    for (0..rows.len) |doc| try std.testing.expectEqual(doc == 37, presence_mod.bit(&bits, @intCast(doc)));
    try std.testing.expectError(error.InvalidPoint, build(a, .{ .dimensions = 0, .bytes_per_axis = 8 }, &rows, .{}));
    try std.testing.expectError(error.InvalidPoint, build(a, .{ .dimensions = 16, .bytes_per_axis = 16 }, &rows, .{}));
}

test "spatial tree builder failure keeps commit intact and rollback recovers pending files" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "p", .type = .point, .dimensions = 2 });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "[1,2]" }} });
    try writer.commit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "[3,4]" }} });
    {
        var scope = execution.Scope{ .cancelled = null, .max_work = 0 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.QueryTooComplex, writer.flushSegment());
    }
    try std.testing.expectError(error.WriterFailed, writer.commit());
    var before = try zs.IndexReader.open(a, io, path);
    defer before.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u64, 1), try before.count(arena.allocator(), .{ .root = .match_all }));
    try writer.rollback();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "[5,6]" }} });
    try writer.commit();
    var after = try zs.IndexReader.open(a, io, path);
    defer after.deinit();
    try std.testing.expectEqual(@as(u64, 2), try after.count(arena.allocator(), .{ .root = .match_all }));
    try zs.integrity.checkIndex(a, io, path);
}

test "ZS-361 spatial tree rejects inverted box across all APIs and corrupt out-of-range doc in intersectDocs" {
    const a = std.testing.allocator;
    const spec = Spec{ .dimensions = 1, .bytes_per_axis = 8 };
    var v0: [8]u8 = undefined;
    var v1: [8]u8 = undefined;
    std.mem.writeInt(u64, &v0, 10, .big);
    std.mem.writeInt(u64, &v1, 20, .big);
    const image = try build(a, spec, &.{ &.{&v0}, &.{&v1} }, .{});
    defer a.free(image);
    const reader = try Reader.init(image);

    // Inverted box (low > high) must return InvalidQuery on countUpper, countExact, intersectDocs, and intersect.
    var bits: [1]u8 = @splat(0);
    const Dummy = struct {
        called: bool = false,
        pub fn visit(self: *@This(), _: u32) error{}!void {
            self.called = true;
        }
    };
    var dummy = Dummy{};
    try std.testing.expectError(error.InvalidQuery, reader.countUpper(&v1, &v0));
    try std.testing.expectError(error.InvalidQuery, reader.countExact(&v1, &v0));
    try std.testing.expectError(error.InvalidQuery, reader.intersectDocs(&v1, &v0, &dummy));
    try std.testing.expectError(error.InvalidQuery, reader.intersect(&v1, &v0, &bits));
    try std.testing.expect(!dummy.called);

    // Corrupt point doc >= docs must return CorruptFile BEFORE calling visitor.visit!
    const bad = try a.dupe(u8, image);
    defer a.free(bad);
    std.mem.writeInt(u32, bad[head..][0..4], 999, .little);
    const bad_reader = try Reader.init(bad);
    try std.testing.expectError(error.CorruptFile, bad_reader.intersectDocs(&v0, &v1, &dummy));
    try std.testing.expect(!dummy.called);
}
