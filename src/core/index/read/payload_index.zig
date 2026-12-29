//! Optional numeric spatial trees and JSON dictionaries/postings. Columns remain authoritative.

const allocation_test_mod = @import("../../testing/allocations.zig");
const column_codec = @import("../../storage/columns.zig");
const checksum_mod = @import("../../storage/checksum.zig");
const index_mod = @import("../../testing/index.zig");
const f = @import("../../storage/formats.zig");
const directory = @import("../catalog/directory.zig");
const schema_mod = @import("../../model/schema.zig");
const json_mod = @import("../../json/fields.zig");
const json_codec = @import("../../json/codec.zig");
const cv = @import("../../values/view.zig");
const cd = @import("../../values/delta.zig");
const execution_mod = @import("../../runtime/execution.zig");
const tree_mod = @import("../../spatial/tree.zig");
const typed_mod = @import("../../values/typed.zig");
const query_memory_mod = @import("../../runtime/memory.zig");
const numeric_mod = @import("../../values/numeric.zig");
const values_presence_mod = @import("../../values/presence.zig");
const binary_mod = @import("../../values/binary.zig");
const image_mod = @import("../../values/image.zig");
const json_path_mod = @import("../../json/path.zig");

const std = @import("std");
const TestIndex = index_mod.Index;
const A = std.mem.Allocator;
/// Existing codec safety ceiling for one base-field construction arena.
pub const base_arena_limit: usize = 512 * 1024 * 1024;
/// Current payload files, excluding checksum ledger/manifest. Numeric inputs
/// count present values; JSON canonical bytes bound both flattened entry count
/// and unescaped string bytes. Selection of indexed paths can only reduce them.
pub fn outputBound(def: schema_mod.FieldDef, values: u64, canonical_bytes: u64, segments: u64) !u64 {
    if (!configured(def) or segments == 0) return 0;
    if (def.type.isNumeric()) {
        const trees = try tree_mod.partitionedImageBound(.{ .dimensions = 1, .bytes_per_axis = 8 }, values, segments);
        return std.math.add(u64, trees, try std.math.mul(u64, segments, 17 + 4));
    }
    // Per distinct key: path u16, key length u32, doc count u32, table u64.
    // Every entry can add a doc u32 and a numeric key of at most 17 bytes;
    // total string key bytes cannot exceed canonical input bytes.
    const entries = canonical_bytes;
    const keys = try std.math.add(u64, canonical_bytes, try std.math.mul(u64, entries, 17));
    const records = try std.math.add(u64, keys, try std.math.mul(u64, entries, 2 + 4 + 4 + 8 + 4));
    return std.math.add(u64, try std.math.mul(u64, segments, 17 + 8 + 8 + 4), records);
}
pub const BuildResources = struct { heap_bytes_bound: usize, codec_limit_exceeded: bool };
/// One sequential payload builder. Includes its private arena and FileSink;
/// input mappings and IO backend are separate. No document rows are scanned.
pub fn resourceBound(a: A, def: schema_mod.FieldDef, values: u64, canonical_bytes: u64) !BuildResources {
    if (!configured(def)) return .{ .heap_bytes_bound = 0, .codec_limit_exceeded = false };
    var temporary = std.heap.ArenaAllocator.init(a);
    defer temporary.deinit();
    var trace = @import("../../storage/allocation_trace.zig").Trace{ .backing = temporary.allocator() };
    _ = try Builder.init(trace.allocator(), def);
    const numeric = def.type.isNumeric();
    const n = std.math.cast(usize, if (numeric) values else canonical_bytes) orelse return error.CostTooLarge;
    var bytes = trace.requested_bytes;
    var calls = trace.allocation_calls;
    const entries = if (numeric) try std.math.mul(usize, n, @sizeOf(Entry)) else if (n == 0) 0 else try std.math.mul(usize, std.ArrayList(Entry).growCapacity(n), 3 * @sizeOf(Entry));
    const keys = if (numeric) try std.math.mul(usize, n, 8) else try std.math.add(usize, std.math.cast(usize, canonical_bytes) orelse return error.CostTooLarge, try std.math.mul(usize, n, 17));
    bytes = try std.math.add(usize, bytes, try std.math.add(usize, entries, keys));
    calls = try std.math.add(usize, calls, try std.math.add(usize, n, if (numeric) @as(usize, @intFromBool(n != 0)) else n));
    var exceeded = n > std.math.maxInt(u32);
    if (numeric) {
        const tree = try tree_mod.resourceBound(.{ .dimensions = 1, .bytes_per_axis = 8 }, n);
        bytes = try std.math.add(usize, bytes, try std.math.add(usize, tree.heap_bytes, try std.math.mul(usize, n, @sizeOf(tree_mod.Point))));
        calls = try std.math.add(usize, calls, 3);
        exceeded = exceeded or tree.codec_limit_exceeded;
    } else {
        bytes = try std.math.add(usize, bytes, try std.math.mul(usize, try std.math.add(usize, n, 1), @sizeOf(u64)));
        calls = try std.math.add(usize, calls, 1);
    }
    const sink = try directory.FileSink.resourceBound(0, 0);
    bytes = try std.math.add(usize, bytes, sink.growth_peak_bytes);
    calls = try std.math.add(usize, calls, 2);
    const alignment = @max(@alignOf(Entry), @alignOf(tree_mod.Point), @alignOf(directory.FileSink), @alignOf(u64));
    const bound = try @import("../../runtime/arena_cost.zig").heapBound(0, bytes, try std.math.mul(usize, calls, alignment - 1), calls);
    return .{ .heap_bytes_bound = bound, .codec_limit_exceeded = exceeded };
}

const magic: u32 = 0x57464958;
const header: usize = 17;
pub fn configured(def: schema_mod.FieldDef) bool {
    return def.filter_index or (def.type == .json and def.json_options.indexed_paths.len != 0);
}
pub fn baseExt(buffer: []u8, field: u16) ![]const u8 {
    return std.fmt.bufPrint(buffer, "fi.{d}", .{field});
}
pub fn overlayExt(buffer: []u8, field: u16, stamp: u64) ![]const u8 {
    return std.fmt.bufPrint(buffer, "cv.{d}.{x}.fi", .{ field, stamp });
}
fn numericKey(value: u64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .big);
    return bytes;
}
fn jsonKey(a: A, value: json_mod.Value) ![]const u8 {
    if (value == .string) {
        const bytes = try a.alloc(u8, 1 + value.string.len);
        bytes[0] = 2;
        @memcpy(bytes[1..], value.string);
        return bytes;
    }
    if (value == .boolean) return a.dupe(u8, &.{ 1, @intFromBool(value.boolean) });
    const number: f128 = switch (value) {
        .i64 => |v| @floatFromInt(v),
        .u64 => |v| @floatFromInt(v),
        .f64 => |v| @floatCast(v),
        else => unreachable,
    };
    const raw: u128 = @bitCast(if (number == 0) @as(f128, 0) else number);
    const encoded = if (raw >> 127 != 0) ~raw else raw ^ (@as(u128, 1) << 127);
    const bytes = try a.alloc(u8, 17);
    bytes[0] = 0;
    std.mem.writeInt(u128, bytes[1..17], encoded, .big);
    return bytes;
}
const Entry = struct { path: u16, key: []const u8, doc: u32 };
fn entryLess(left: Entry, right: Entry) execution_mod.Error!bool {
    try execution_mod.charge(1 + @min(left.key.len, right.key.len));
    if (left.path != right.path) return left.path < right.path;
    const cmp = std.mem.order(u8, left.key, right.key);
    return if (cmp == .eq) left.doc < right.doc else cmp == .lt;
}
fn idLess(left: u32, right: u32) execution_mod.Error!bool {
    try execution_mod.charge(1);
    return left < right;
}
fn sift(comptime T: type, items: []T, initial: usize, comptime less: fn (T, T) execution_mod.Error!bool) execution_mod.Error!void {
    var root = initial;
    while (root < items.len / 2) {
        var child = root * 2 + 1;
        if (child + 1 < items.len and try less(items[child], items[child + 1])) child += 1;
        if (!try less(items[root], items[child])) return;
        std.mem.swap(T, &items[root], &items[child]);
        root = child;
    }
}
fn checkedSort(comptime T: type, items: []T, comptime less: fn (T, T) execution_mod.Error!bool) execution_mod.Error!void {
    var root = items.len / 2;
    while (root != 0) {
        root -= 1;
        try sift(T, items, root, less);
    }
    var end = items.len;
    while (end > 1) {
        try execution_mod.charge(1);
        end -= 1;
        std.mem.swap(T, &items[0], &items[end]);
        try sift(T, items[0..end], 0, less);
    }
}
fn sameKey(left: Entry, right: Entry) execution_mod.Error!bool {
    try execution_mod.charge(1 + @min(left.key.len, right.key.len));
    return left.path == right.path and std.mem.eql(u8, left.key, right.key);
}
const Builder = struct {
    a: A,
    def: schema_mod.FieldDef,
    paths: []const []const u8,
    entries: std.ArrayList(Entry) = .empty,
    fn init(a: A, def: schema_mod.FieldDef) !Builder {
        const paths = try a.alloc([]const u8, def.json_options.indexed_paths.len);
        for (paths, def.json_options.indexed_paths) |*out, path| out.* = try json_mod.encodePath(a, path);
        return .{ .a = a, .def = def, .paths = paths };
    }
    fn number(self: *Builder, doc: u32, value: u64) !void {
        try execution_mod.charge(1);
        try self.entries.append(self.a, .{ .path = 0, .key = try self.a.dupe(u8, &numericKey(value)), .doc = doc });
    }
    fn json(self: *Builder, doc: u32, bytes: []const u8) !void {
        var iterator = try json_mod.Iterator.init(bytes, self.def.json_options);
        while (try iterator.next()) |entry| {
            try execution_mod.charge(1);
            for (self.paths, 0..) |path, i| {
                try execution_mod.charge(1 + @min(path.len, entry.path.len));
                if (!std.mem.eql(u8, path, entry.path)) continue;
                try self.entries.append(self.a, .{ .path = @intCast(i), .key = try jsonKey(self.a, entry.value), .doc = doc });
                break;
            }
        }
    }
    fn writeNumeric(self: *Builder, dir: *directory.Directory, id: []const u8, ext: []const u8, field: u16, docs: u32) !void {
        const spatial = tree_mod;
        const points = try self.a.alloc(spatial.Point, self.entries.items.len);
        for (points, self.entries.items) |*point_value, entry| point_value.* = .{ .doc = entry.doc, .value = entry.key };
        const tree = try spatial.buildPoints(self.a, .{ .dimensions = 1, .bytes_per_axis = 8 }, docs, points, .{});
        const fs = try directory.FileSink.create(self.a, dir.io, dir, id, ext);
        var finished = false;
        errdefer if (!finished) fs.abort();
        var writer = Output{ .sink = fs.sink() };
        writer.integer(u32, magic) catch |err| return fs.resolveError(err);
        writer.integer(u16, 1) catch |err| return fs.resolveError(err);
        writer.integer(u8, 0) catch |err| return fs.resolveError(err);
        writer.integer(u16, field) catch |err| return fs.resolveError(err);
        writer.integer(u32, docs) catch |err| return fs.resolveError(err);
        writer.integer(u32, 0) catch |err| return fs.resolveError(err);
        writer.bytes(tree) catch |err| return fs.resolveError(err);
        writer.sink.u32v(writer.crc.final()) catch |err| return fs.resolveError(err);
        try fs.finish();
        finished = true;
    }
    fn write(self: *Builder, dir: *directory.Directory, id: []const u8, ext: []const u8, field: u16, docs: u32) !void {
        if (self.def.type.isNumeric()) return self.writeNumeric(dir, id, ext, field, docs);
        try checkedSort(Entry, self.entries.items, entryLess);
        var count: u32 = 0;
        for (self.entries.items, 0..) |entry, i| if (i == 0 or !try sameKey(entry, self.entries.items[i - 1])) {
            count = std.math.add(u32, count, 1) catch return error.FilterIndexTooLarge;
        };
        const fs = try directory.FileSink.create(self.a, dir.io, dir, id, ext);
        var finished = false;
        errdefer if (!finished) fs.abort();
        var writer = Output{ .sink = fs.sink() };
        writer.integer(u32, magic) catch |err| return fs.resolveError(err);
        writer.integer(u16, 1) catch |err| return fs.resolveError(err);
        writer.integer(u8, @intFromBool(self.def.type == .json)) catch |err| return fs.resolveError(err);
        writer.integer(u16, field) catch |err| return fs.resolveError(err);
        writer.integer(u32, docs) catch |err| return fs.resolveError(err);
        writer.integer(u32, count) catch |err| return fs.resolveError(err);
        const offsets = try self.a.alloc(u64, @as(usize, count) + 1);
        var begin: usize = 0;
        var group: usize = 0;
        while (begin < self.entries.items.len) {
            const key = self.entries.items[begin];
            var end = begin + 1;
            var unique: u32 = 1;
            while (end < self.entries.items.len and try sameKey(key, self.entries.items[end])) : (end += 1) if (self.entries.items[end].doc != self.entries.items[end - 1].doc) {
                unique += 1;
            };
            offsets[group] = writer.sink.pos;
            writer.integer(u16, key.path) catch |err| return fs.resolveError(err);
            writer.integer(u32, @intCast(key.key.len)) catch |err| return fs.resolveError(err);
            writer.bytes(key.key) catch |err| return fs.resolveError(err);
            writer.integer(u32, unique) catch |err| return fs.resolveError(err);
            var previous: ?u32 = null;
            for (self.entries.items[begin..end]) |entry| {
                if (previous != null and entry.doc == previous.?) continue;
                writer.integer(u32, entry.doc) catch |err| return fs.resolveError(err);
                previous = entry.doc;
            }
            begin = end;
            group += 1;
        }
        offsets[group] = writer.sink.pos;
        const table = writer.sink.pos;
        for (offsets) |offset| writer.integer(u64, offset) catch |err| return fs.resolveError(err);
        writer.integer(u64, table) catch |err| return fs.resolveError(err);
        writer.sink.u32v(writer.crc.final()) catch |err| return fs.resolveError(err);
        try fs.finish();
        finished = true;
    }
};
const Output = struct {
    sink: f.Sink,
    crc: checksum_mod.Crc32 = .init(),
    fn bytes(self: *Output, value: []const u8) !void {
        try self.sink.bytes(value);
        self.crc.update(value);
    }
    fn integer(self: *Output, comptime T: type, value: T) !void {
        var buffer: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buffer, value, .little);
        try self.bytes(&buffer);
    }
};
const Term = struct {
    path: u16,
    key: []const u8,
    docs: []const u8,
    fn count(self: Term) usize {
        return self.docs.len / 4;
    }
};
pub const Reader = struct {
    image: []const u8,
    field: u16,
    docs: u32,
    json: bool,
    terms: u32,
    table: usize,
    tree: ?tree_mod.Reader = null,
    pub fn init(image: []const u8, def: schema_mod.FieldDef) !Reader {
        return initMode(image, def, true);
    }

    /// Numeric snapshot open validates framing, checksum, schema and point
    /// membership. The full tree-cell proof remains an offline integrity task.
    pub fn open(image: []const u8, def: schema_mod.FieldDef) !Reader {
        return initMode(image, def, false);
    }

    fn initMode(image: []const u8, def: schema_mod.FieldDef, validate_tree: bool) !Reader {
        if (image.len < header + 20 or f.getU32(image, 0) != magic or f.getU16(image, 4) != 1 or image[6] > 1) return error.CorruptFile;
        if (checksum_mod.Crc32.hash(image[0 .. image.len - 4]) != f.getU32(image, image.len - 4)) return error.CorruptFile;
        if (image[6] == 0) {
            if (!def.type.isNumeric() or f.getU32(image, 13) != 0) return error.CorruptFile;
            const tree = try tree_mod.Reader.init(image[header .. image.len - 4]);
            if (tree.spec.prefix or tree.spec.dimensions != 1 or tree.spec.bytes_per_axis != 8 or tree.docs != f.getU32(image, 9)) return error.CorruptFile;
            const reader = Reader{ .image = image, .field = f.getU16(image, 7), .docs = tree.docs, .json = false, .terms = 0, .table = 0, .tree = tree };
            if (validate_tree) try reader.validateContents(def);
            return reader;
        }
        const table = f.getU64(image, image.len - 12);
        const terms = f.getU32(image, 13);
        if (table < header or table > image.len - 12 or (@as(u64, terms) + 1) * 8 != image.len - 12 - table) return error.CorruptFile;
        const r = Reader{ .image = image, .field = f.getU16(image, 7), .docs = f.getU32(image, 9), .json = true, .terms = terms, .table = @intCast(table) };
        if (def.type != .json or r.offset(0) != header or r.offset(terms) != table) return error.CorruptFile;
        var prev: ?Term = null;
        for (0..terms) |i| {
            const begin = r.offset(i);
            const end = r.offset(i + 1);
            if (begin > end or end > table or end - begin < 10) return error.CorruptFile;
            const bytes = image[@intCast(begin)..@intCast(end)];
            const key_len = f.getU32(bytes, 2);
            if (key_len > bytes.len - 10) return error.CorruptFile;
            const count = f.getU32(bytes, 6 + key_len);
            if (count == 0 or @as(u64, count) * 4 != bytes.len - key_len - 10) return error.CorruptFile;
            const entry = r.term(@intCast(i));
            if (entry.path >= def.json_options.indexed_paths.len or entry.key.len == 0) return error.CorruptFile;
            switch (entry.key[0]) {
                0 => {
                    if (entry.key.len != 17) return error.CorruptFile;
                    const encoded = std.mem.readInt(u128, entry.key[1..17], .big);
                    const number: f128 = @bitCast(if (encoded >> 127 != 0) encoded ^ (@as(u128, 1) << 127) else ~encoded);
                    if (!std.math.isFinite(number) or encoded == (@as(u128, 1) << 127) - 1) return error.CorruptFile;
                },
                1 => if (entry.key.len != 2 or entry.key[1] > 1) return error.CorruptFile,
                2 => if (!std.unicode.utf8ValidateSlice(entry.key[1..])) return error.CorruptFile,
                else => return error.CorruptFile,
            }
            if (prev) |p| if (p.path > entry.path or (p.path == entry.path and std.mem.order(u8, p.key, entry.key) != .lt)) return error.CorruptFile;
            var previous_doc: ?u32 = null;
            for (0..entry.count()) |j| {
                const doc = f.getU32(entry.docs, j * 4);
                if (doc >= r.docs or (previous_doc != null and doc <= previous_doc.?)) return error.CorruptFile;
                previous_doc = doc;
            }
            prev = entry;
        }
        return r;
    }
    pub fn validateContents(self: Reader, def: schema_mod.FieldDef) !void {
        if (self.json) return;
        const tree = self.tree orelse return error.CorruptFile;
        try tree.validateStructure();
        for (0..tree.count) |i| if (!typed_mod.validNumericEncoding(def.type, std.mem.readInt(u64, tree.pointAt(i).value[0..8], .big))) return error.CorruptFile;
    }
    pub fn integrityReceipt(self: Reader) checksum_mod.Receipt {
        const footer = self.image[self.image.len - 4 ..];
        return .{ .size = self.image.len, .crc32 = checksum_mod.Crc32.extend(f.getU32(footer, 0), footer) };
    }
    fn offset(self: Reader, n: usize) u64 {
        return f.getU64(self.image, self.table + n * 8);
    }
    fn term(self: Reader, n: u32) Term {
        const bytes = self.image[@intCast(self.offset(n))..@intCast(self.offset(@as(usize, n) + 1))];
        const length = f.getU32(bytes, 2);
        return .{ .path = f.getU16(bytes, 0), .key = bytes[6..][0..length], .docs = bytes[10 + length ..] };
    }
    fn contains(self: Reader, path: u16, key: []const u8, doc: u32) !bool {
        var low: u32 = 0;
        var high = self.terms;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const entry = self.term(mid);
            try execution_mod.charge(1 + @min(entry.key.len, key.len));
            if (entry.path < path or (entry.path == path and std.mem.order(u8, entry.key, key) == .lt)) low = mid + 1 else high = mid;
        }
        if (low == self.terms) return false;
        const entry = self.term(low);
        if (entry.path != path or !std.mem.eql(u8, entry.key, key)) return false;
        var begin: usize = 0;
        var end = entry.count();
        while (begin < end) {
            try execution_mod.charge(1);
            const mid = begin + (end - begin) / 2;
            if (f.getU32(entry.docs, mid * 4) < doc) begin = mid + 1 else end = mid;
        }
        return begin < entry.count() and f.getU32(entry.docs, begin * 4) == doc;
    }
    fn lower(self: Reader, path: u16, key: []const u8, inclusive: bool) execution_mod.Error!u32 {
        var low: u32 = 0;
        var high = self.terms;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const t = self.term(mid);
            try execution_mod.charge(1 + @min(t.key.len, key.len));
            const cmp = std.mem.order(u8, t.key, key);
            if (t.path < path or (t.path == path and (cmp == .lt or (!inclusive and cmp == .eq)))) low = mid + 1 else high = mid;
        }
        return low;
    }
};

/// Builds the original per-field index only after the immutable column files exist.
pub fn buildBase(a: A, dir: *directory.Directory, id: []const u8, docs: u32, schema: *const schema_mod.Schema) !void {
    for (schema.fields.items, 0..) |def, fid| {
        if (!configured(def)) continue;
        var budget = query_memory_mod.Budget{ .backing = a, .max_bytes = base_arena_limit };
        var arena = std.heap.ArenaAllocator.init(budget.allocator());
        defer arena.deinit();
        const scratch = arena.allocator();
        var builder = try Builder.init(scratch, def);
        if (def.type.isNumeric()) {
            var mapping = try dir.mapSegmentFile(id, if (def.multi_valued) directory.ext_numeric_lists else directory.ext_column);
            defer mapping.destroy();
            if (def.multi_valued) {
                const source = try numeric_mod.Reader.init(mapping.bytes());
                const column = (try source.field(@intCast(fid))) orelse return error.CorruptFile;
                try builder.entries.ensureTotalCapacityPrecise(scratch, column.values.len / 8);
                for (0..docs) |doc| {
                    const row = try column.row(@intCast(doc));
                    for (0..row.len()) |i| try builder.number(@intCast(doc), try row.at(i));
                }
            } else {
                var present_map = try dir.mapSegmentFile(id, directory.ext_presence);
                defer present_map.destroy();
                const presence = try values_presence_mod.Reader.init(present_map.bytes(), docs, schema.numFields());
                // Reserve by present values, not by all documents: sparse fields
                // must not allocate a dense Entry array. Ignore padding bits.
                const present = presence.column(@intCast(fid));
                const remainder: u3 = @intCast(docs % 8);
                const tail_mask: u8 = if (remainder == 0) 0xff else (@as(u8, 1) << remainder) - 1;
                var values: usize = 0;
                for (present, 0..) |byte, i| {
                    try execution_mod.charge(1);
                    values += @popCount(if (i + 1 == present.len) byte & tail_mask else byte);
                }
                try builder.entries.ensureTotalCapacityPrecise(scratch, values);
                const source = try column_codec.ColumnReader.init(mapping.bytes());
                var cursor = try source.cursor((try source.columnForField(@intCast(fid))) orelse return error.CorruptFile);
                for (0..docs) |doc| if (values_presence_mod.contains(presence.column(@intCast(fid)), @intCast(doc))) try builder.number(@intCast(doc), try cursor.get(@intCast(doc)));
            }
        } else {
            var mapping = try dir.mapSegmentFile(id, directory.ext_binary);
            defer mapping.destroy();
            const source = try binary_mod.Reader.init(mapping.bytes());
            const column = (try source.field(@intCast(fid))) orelse return error.CorruptFile;
            for (0..docs) |doc| {
                const row = try column.row(@intCast(doc));
                for (0..row.len()) |i| try builder.json(@intCast(doc), try row.at(i));
            }
        }
        var name: [64]u8 = undefined;
        try builder.write(dir, id, try baseExt(&name, @intCast(fid)), @intCast(fid), docs);
    }
}
pub fn buildColumnImage(a: A, dir: *directory.Directory, id: []const u8, ref: cd.Ref, stamp: u64, def: schema_mod.FieldDef) !void {
    if (!configured(def)) return;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var builder = try Builder.init(arena.allocator(), def);
    var name: [64]u8 = undefined;
    var mapping = try dir.mapSegmentFile(id, try ref.ext(&name, stamp));
    defer mapping.destroy();
    const source = try cd.Reader.init(mapping.bytes());
    if (def.type.isNumeric()) {
        var values: usize = 0;
        for (0..source.rows) |n| {
            try execution_mod.charge(1);
            values = std.math.add(usize, values, source.rowAt(@intCast(n)).len()) catch return error.FilterIndexTooLarge;
        }
        try builder.entries.ensureTotalCapacityPrecise(arena.allocator(), values);
    }
    for (0..source.rows) |n| {
        const row = source.rowAt(@intCast(n));
        const doc = source.doc(@intCast(n));
        if (def.type.isNumeric()) {
            for (0..row.len()) |i| try builder.number(doc, try row.number(i));
        } else {
            for (0..row.len()) |i| try builder.json(doc, try row.value(i));
        }
    }
    try builder.write(dir, id, try overlayExt(&name, ref.field, stamp), ref.field, source.docs);
}
const Bound = struct { key: ?[]const u8 = null, inclusive: bool = true };
const Field = struct { id: u16, def: schema_mod.FieldDef, base_stamp: u64 = 0, delta_stamp: u64 = 0, base_map: directory.MappedFile, base: Reader, delta_map: ?directory.MappedFile = null, delta: ?Reader = null, shadows: ?cd.Reader = null, numeric_source: ?*const NumericSource = null, ordered_documents: bool = false, document_source: union(enum) { absent, pending, validated: *const DocumentSource } = .absent };

/// Issued only after the snapshot checks both physical indexes against their
/// columns. The pointer binds the immutable maps and shadow domain together;
/// copying a Field cannot promote different readers to this capability.
const NumericSource = opaque {
    fn field(self: *const NumericSource) *const Field {
        return @ptrCast(@alignCast(self));
    }
};

/// This owner proved exactly one physical base value for every document and
/// no overlay/shadow. Source ordinal equals doc, including boundary values.
/// No mutable cursor or membership allocation is retained by this predicate.
pub const DocumentRange = struct {
    source: *const DocumentSource,
    minimum: u64,
    maximum: u64,

    pub fn count(self: DocumentRange) !u32 {
        if (self.minimum > self.maximum) return 0;
        const low = numericKey(self.minimum);
        const high = numericKey(self.maximum);
        return @intCast(try self.source.field().base.tree.?.countExact(&low, &high));
    }

    pub const Interval = struct { first: u32, end: u32 };

    /// Only an owner-verified nondecreasing, complete scalar column maps a
    /// value range to one document interval. No candidate allocation is needed.
    pub fn interval(self: DocumentRange) !?Interval {
        const field = self.source.field();
        if (!field.ordered_documents) return null;
        if (self.minimum > self.maximum) return .{ .first = 0, .end = 0 };
        return .{ .first = try self.bound(self.minimum, false), .end = try self.bound(self.maximum, true) };
    }

    fn bound(self: DocumentRange, value: u64, exclusive: bool) !u32 {
        const field = self.source.field();
        if (field.base.docs == 0) return 0;
        const first = std.mem.readInt(u64, field.base.tree.?.pointOrdinal(0).value[0..8], .big);
        if (value < first or (!exclusive and value == first)) return 0;
        const last = std.mem.readInt(u64, field.base.tree.?.pointOrdinal(field.base.docs - 1).value[0..8], .big);
        if (value > last or (exclusive and value == last)) return field.base.docs;
        var low: u32 = 0;
        var high = field.base.docs;
        while (low < high) {
            try execution_mod.charge(1);
            const mid = low + (high - low) / 2;
            const found = std.mem.readInt(u64, field.base.tree.?.pointOrdinal(mid).value[0..8], .big);
            if (found < value or (exclusive and found == value)) low = mid + 1 else high = mid;
        }
        return low;
    }

    pub fn matches(self: DocumentRange, doc: u32) bool {
        const field = self.source.field();
        if (doc >= field.base.docs) return false;
        const value = std.mem.readInt(u64, field.base.tree.?.pointOrdinal(doc).value[0..8], .big);
        return value >= self.minimum and value <= self.maximum;
    }

    /// Reuses the numeric producer's owned representation. The validated
    /// scalar source needs no column recheck or second membership allocation.
    pub fn materialize(self: DocumentRange, a: A) !NumericCandidates {
        const plan = (try NumericPlan.init(self.source.field(), self.minimum, self.maximum, .unknown, null)).?;
        return plan.materialize(a);
    }
};

const DocumentSource = opaque {
    fn field(self: *const DocumentSource) *const Field {
        return @ptrCast(@alignCast(self));
    }
};
/// Query-arena-owned approximations. Columns still decide membership. The
/// legacy DF estimate is independent of the cheaper candidate representation.
pub const NumericCandidates = struct {
    values: union(enum) { ids: []const u32, bitmap: []u8 },
    count: u32,
    approximate: u32,
};
/// Borrows an immutable payload field for this snapshot. Planning visits only
/// tree bounds; candidate buffers and point traversal belong to materialize().
/// A known approximate DF needs no exact candidate count during lowering.
pub const NumericPlan = struct {
    source: union(enum) { raw: *const Field, snapshot: *const NumericSource },
    minimum: u64,
    maximum: u64,
    bitmap_bytes: ?usize,
    approximate: ?u32,
    ram: ?image_mod.SegmentValues = null,

    fn inputField(self: NumericPlan) *const Field {
        return switch (self.source) {
            .raw => |input| input,
            .snapshot => |owner| owner.field(),
        };
    }

    pub fn exact(self: NumericPlan) bool {
        return self.source == .snapshot;
    }

    fn init(field: *const Field, minimum: u64, maximum: u64, coverage: cv.NumericCursor.RangeCoverage, ram: ?image_mod.SegmentValues) !?NumericPlan {
        const source: @FieldType(NumericPlan, "source") = if (field.numeric_source) |owner| .{ .snapshot = owner } else .{ .raw = field };
        const input = switch (source) {
            .raw => |raw| raw,
            .snapshot => |owner| owner.field(),
        };
        if (minimum > maximum) return .{ .source = source, .minimum = minimum, .maximum = maximum, .bitmap_bytes = null, .approximate = 0 };
        const low = numericKey(minimum);
        const high = numericKey(maximum);
        var upper = try input.base.tree.?.countUpper(&low, &high);
        if (input.delta) |delta| upper +|= try delta.tree.?.countUpper(&low, &high);
        if (ram) |memory| upper +|= memory.count(field.id);
        // This is the existing DF contract: these ranges had no materialized
        // candidates and advertised docs. Their exact count is not a planning
        // demand, so the new bitmap may wait for actual enumeration.
        const fixed_df = upper > @max(@as(u64, 64), @as(u64, input.base.docs) / 4);
        // A proven all/presence predicate already has a bounded mask producer.
        if (fixed_df and coverage != .unknown) return null;
        // Upper includes duplicate points and shadowed rows. Cap the distinct
        // estimate before multiplying; representation does not change DF.
        const bytes = @as(usize, input.base.docs / 8) + @intFromBool(input.base.docs % 8 != 0);
        const use_bitmap = coverage == .unknown and upper != 0 and
            @as(u64, bytes) <= @min(upper, input.base.docs) * @sizeOf(u32);
        if (fixed_df and !use_bitmap) return null;
        return .{
            .source = source,
            .minimum = minimum,
            .maximum = maximum,
            .bitmap_bytes = if (use_bitmap) bytes else null,
            .approximate = if (fixed_df) input.base.docs else null,
            .ram = ram,
        };
    }

    /// Build privately and return only a complete result. Failure leaves the
    /// borrowed plan reusable and does not publish a partial mask or count.
    pub fn materialize(self: NumericPlan, a: A) !NumericCandidates {
        if (self.minimum > self.maximum) return .{ .values = .{ .ids = &.{} }, .count = 0, .approximate = 0 };
        return materializeNumericCandidates(a, self);
    }
};
pub const View = struct {
    pub fn openHeapBytes(schema: *const schema_mod.Schema) !usize {
        var count: usize = 0;
        for (schema.fields.items) |def| if (configured(def)) {
            count += 1;
        };
        if (count == 0) return 0;
        // Growing list plus final owned slice, including a non-in-place resize.
        return std.math.mul(usize, 2 * std.ArrayList(Field).growCapacity(count), @sizeOf(Field));
    }
    allocator: A,
    fields: []Field = &.{},
    pub fn open(a: A, dir: *directory.Directory, id: []const u8, docs: u32, schema: *const schema_mod.Schema, segment: anytype) !View {
        var list: std.ArrayList(Field) = .empty;
        errdefer {
            for (list.items) |*field| {
                field.base_map.destroy();
                if (field.delta_map) |*m| m.destroy();
            }
            list.deinit(a);
        }
        for (schema.fields.items, 0..) |def, fid| {
            if (!configured(def)) continue;
            var name: [64]u8 = undefined;
            const overlay = segment.columns.field(@intCast(fid));
            const ext = if (overlay != null and overlay.?.ref.base != 0) try overlayExt(&name, @intCast(fid), overlay.?.ref.base) else try baseExt(&name, @intCast(fid));
            var mapping = try dir.mapSegmentFile(id, ext);
            errdefer mapping.destroy();
            const base = try Reader.open(mapping.bytes(), def);
            if (base.field != fid or base.docs != docs) return error.CorruptFile;
            var field = Field{ .id = @intCast(fid), .def = def, .base_stamp = if (overlay) |o| o.ref.base else 0, .base_map = mapping, .base = base };
            errdefer if (field.delta_map) |*m| m.destroy();
            if (overlay) |o| if (o.ref.delta != 0) {
                field.delta_stamp = o.ref.delta;
                field.delta_map = try dir.mapSegmentFile(id, try overlayExt(&name, @intCast(fid), o.ref.delta));
                field.delta = try Reader.open(field.delta_map.?.bytes(), def);
                if (field.delta.?.field != fid or field.delta.?.docs != docs) return error.CorruptFile;
                field.shadows = o.changes orelse return error.CorruptFile;
            };
            if (def.type.isNumeric()) {
                const proof = try verifyNumericField(&field, segment);
                if (proof.complete_scalar) field.document_source = .pending;
                field.ordered_documents = proof.ordered_documents;
            }
            try list.append(a, field);
        }
        const fields = try list.toOwnedSlice(a);
        // Publish only after every physical source passed validation and the
        // owning array has its final address. No caller-built reader promotion.
        for (fields) |*field| {
            if (field.def.type.isNumeric()) field.numeric_source = @ptrCast(field);
            if (field.document_source == .pending) field.document_source = .{ .validated = @ptrCast(field) };
        }
        return .{ .allocator = a, .fields = fields };
    }

    /// Return bytes only for an exact file name owned by this snapshot.
    pub fn integrityBytes(self: *const View, ext: []const u8) ?[]const u8 {
        var name: [64]u8 = undefined;
        for (self.fields) |*field| {
            const base_name = if (field.base_stamp != 0)
                overlayExt(&name, field.id, field.base_stamp) catch return null
            else
                baseExt(&name, field.id) catch return null;
            if (std.mem.eql(u8, ext, base_name)) return field.base_map.bytes();
            if (field.delta_map) |*map| {
                const delta_name = overlayExt(&name, field.id, field.delta_stamp) catch return null;
                if (std.mem.eql(u8, ext, delta_name)) return map.bytes();
            }
        }
        return null;
    }

    pub fn integrityReceipt(self: *const View, ext: []const u8) ?checksum_mod.Receipt {
        var name: [64]u8 = undefined;
        for (self.fields) |*field| {
            const base_name = if (field.base_stamp != 0)
                overlayExt(&name, field.id, field.base_stamp) catch return null
            else
                baseExt(&name, field.id) catch return null;
            if (std.mem.eql(u8, ext, base_name)) return field.base.integrityReceipt();
            if (field.delta) |delta| {
                const delta_name = overlayExt(&name, field.id, field.delta_stamp) catch return null;
                if (std.mem.eql(u8, ext, delta_name)) return delta.integrityReceipt();
            }
        }
        return null;
    }

    /// Offline integrity proves each physical base/delta index against its own
    /// authoritative column image, including base rows shadowed in this snapshot.
    pub fn verify(self: *const View, a: A, segment: anytype) !void {
        for (self.fields) |field| {
            const column = segment.columns.fieldPtr(field.id);
            const sources = [_]?cd.Reader{ if (column) |c| c.base else null, if (column) |c| c.changes else null };
            if (field.def.type.isNumeric()) {
                try field.base.validateContents(field.def);
                if (field.delta) |delta| try delta.validateContents(field.def);
                _ = try verifyNumericField(&field, segment);
                continue;
            }
            var paths_arena = std.heap.ArenaAllocator.init(a);
            defer paths_arena.deinit();
            const paths_a = paths_arena.allocator();
            const paths = try paths_a.alloc([]const u8, field.def.json_options.indexed_paths.len);
            for (paths, field.def.json_options.indexed_paths) |*out, path| out.* = try json_mod.encodePath(paths_a, path);
            const original = if (sources[0] == null) (try (segment.binary_reader orelse return error.CorruptFile).field(field.id)) orelse return error.CorruptFile else null;
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            for ([_]?Reader{ field.base, field.delta }, sources, 0..) |maybe, source, source_ordinal| if (maybe) |index| {
                var expected: u64 = 0;
                const rows = if (source) |s| s.rows else segment.meta.num_docs;
                for (0..rows) |row_index| {
                    try execution_mod.charge(1);
                    if (!scratch.reset(.retain_capacity)) return error.OutOfMemory;
                    const allocator = scratch.allocator();
                    const doc: u32 = if (source) |s| s.doc(@intCast(row_index)) else @intCast(row_index);
                    const row: cv.BytesRow = if (source) |s| .{ .overlay = s.rowAt(@intCast(row_index)) } else .{ .stored = try original.?.row(doc) };
                    var seen: std.StringHashMapUnmanaged(void) = .empty;
                    for (0..row.len()) |i| {
                        var iterator = if (source != null) try column.?.jsonSourceIterator(@intCast(source_ordinal), @intCast(row_index), i) else json_codec.RowIterator{ .events = .{ .checked = try json_codec.Events.init(try row.at(i), field.def.json_options) } };
                        while (try iterator.next()) |entry| {
                            for (paths, 0..) |path, path_id| {
                                try execution_mod.charge(1 + @min(path.len, entry.path.len));
                                if (!std.mem.eql(u8, entry.path, path)) continue;
                                const key = try jsonKey(allocator, entry.value);
                                const identity = try allocator.alloc(u8, key.len + 2);
                                std.mem.writeInt(u16, identity[0..2], @intCast(path_id), .little);
                                @memcpy(identity[2..], key);
                                const found = try seen.getOrPut(allocator, identity);
                                if (found.found_existing) break;
                                if (!try index.contains(@intCast(path_id), key, doc)) return error.CorruptFile;
                                expected += 1;
                                break;
                            }
                        }
                    }
                }
                var actual: u64 = 0;
                for (0..index.terms) |i| {
                    try execution_mod.charge(1);
                    actual += index.term(@intCast(i)).count();
                }
                if (actual != expected) return error.CorruptFile;
            };
        }
    }
    pub fn deinit(self: *View) void {
        for (self.fields) |*field| {
            field.base_map.destroy();
            if (field.delta_map) |*m| m.destroy();
        }
        self.allocator.free(self.fields);
        self.fields = &.{};
    }
    fn find(self: *const View, fid: u16) ?*const Field {
        for (self.fields) |*field| if (field.id == fid) return field;
        return null;
    }
    pub fn numericPlan(self: *const View, fid: u16, minimum: u64, maximum: u64, coverage: cv.NumericCursor.RangeCoverage) !?NumericPlan {
        const field = self.find(fid) orelse return null;
        if (!field.def.type.isNumeric()) return null;
        return NumericPlan.init(field, minimum, maximum, coverage, null);
    }
    pub fn documentRange(self: *const View, fid: u16, minimum: u64, maximum: u64) ?DocumentRange {
        const field = self.find(fid) orelse return null;
        const source = field.numeric_source orelse return null;
        // Read the proof's original owner, never a copied caller-set tag.
        const document_source = switch (source.field().document_source) {
            .validated => |owner| owner,
            else => return null,
        };
        return .{ .source = document_source, .minimum = minimum, .maximum = maximum };
    }
    pub fn numeric(self: *const View, a: A, fid: u16, minimum: u64, maximum: u64, coverage: cv.NumericCursor.RangeCoverage) !?NumericCandidates {
        const plan = (try self.numericPlan(fid, minimum, maximum, coverage)) orelse return null;
        return try plan.materialize(a);
    }
    pub fn json(self: *const View, a: A, query: json_mod.Query) !?[]const u32 {
        const field = self.find(query.field) orelse return null;
        if (field.def.type != .json) return null;
        var path: ?u16 = null;
        for (field.def.json_options.indexed_paths, 0..) |p, i| {
            if (p.len != query.path.len) continue;
            var same = true;
            for (p, query.path) |l, r| {
                try execution_mod.charge(1 + @min(l.len, r.len));
                same = same and std.mem.eql(u8, l, r);
            }
            if (same) {
                path = @intCast(i);
                break;
            }
        }
        if (path == null) return null;
        var low = Bound{};
        var high = Bound{};
        switch (query.predicate) {
            .exists => {},
            .equal => |value| {
                const key = try jsonKey(a, value);
                low.key = key;
                high.key = key;
            },
            .range => |range| {
                if (range.min) |value| low = .{ .key = try jsonKey(a, value), .inclusive = range.include_min };
                if (range.max) |value| high = .{ .key = try jsonKey(a, value), .inclusive = range.include_max };
            },
        }
        return candidates(a, field.*, path.?, low, high);
    }
};
fn verifyNumericField(field: *const Field, segment: anytype) !struct { complete_scalar: bool, ordered_documents: bool } {
    const column = segment.columns.fieldPtr(field.id);
    const sources = [_]?cd.Reader{ if (column) |c| c.base else null, if (column) |c| c.changes else null };
    var cursor = try segment.numericCursor(field.id);
    cursor.overlay = null;
    var complete_scalar = field.delta == null and field.shadows == null;
    var ordered = true;
    var previous: ?u64 = null;
    for ([_]?Reader{ field.base, field.delta }, sources) |maybe, source| if (maybe) |index| {
        const tree = index.tree.?;
        var ordinal: usize = 0;
        const rows = if (source) |s| s.rows else segment.meta.num_docs;
        for (0..rows) |row_index| {
            try execution_mod.charge(1);
            const doc: u32 = if (source) |s| s.doc(@intCast(row_index)) else @intCast(row_index);
            const row: cv.NumericRow = if (source) |s| .{ .overlay = s.rowAt(@intCast(row_index)) } else try cursor.row(doc);
            if (rows != segment.meta.num_docs or doc != row_index or row.len() != 1) complete_scalar = false;
            for (0..row.len()) |i| {
                try execution_mod.charge(1);
                if (ordinal >= tree.count) return error.CorruptFile;
                const point = tree.pointOrdinal(ordinal);
                const value = try row.at(i);
                if (previous) |last| if (value < last) {
                    ordered = false;
                };
                previous = value;
                if (point.doc != doc or !std.mem.eql(u8, point.value, &numericKey(value))) return error.CorruptFile;
                ordinal += 1;
            }
        }
        if (ordinal != tree.count) return error.CorruptFile;
    };
    return .{ .complete_scalar = complete_scalar, .ordered_documents = complete_scalar and ordered and field.def.type != .boolean };
}

const Span = struct { begin: u32, end: u32 };
fn span(reader: Reader, path: u16, low: Bound, high: Bound) execution_mod.Error!Span {
    const begin = try reader.lower(path, low.key orelse &.{}, low.inclusive);
    const end = if (high.key) |key| try reader.lower(path, key, !high.inclusive) else if (path < std.math.maxInt(u16)) try reader.lower(path + 1, &.{}, true) else reader.terms;
    return .{ .begin = begin, .end = @max(begin, end) };
}
fn candidates(a: A, field: Field, path: u16, low: Bound, high: Bound) !?[]const u32 {
    var upper: u64 = 0;
    for ([_]?Reader{ field.base, field.delta }) |maybe| if (maybe) |r| {
        const range = try span(r, path, low, high);
        for (range.begin..range.end) |i| {
            try execution_mod.charge(1);
            upper +|= r.term(@intCast(i)).count();
        }
    };
    // Overestimates (including shadowed/deleted docs) are safe. Broad predicates stream.
    if (upper > @max(@as(u64, 64), @as(u64, field.base.docs) / 4)) return null;
    var ids: std.ArrayList(u32) = .empty;
    errdefer ids.deinit(a);
    for ([_]?Reader{ field.base, field.delta }, 0..) |maybe, source| if (maybe) |r| {
        const range = try span(r, path, low, high);
        for (range.begin..range.end) |i| {
            const term = r.term(@intCast(i));
            for (0..term.count()) |j| {
                try execution_mod.charge(1);
                const doc = f.getU32(term.docs, j * 4);
                if (source == 0) if (field.shadows) |shadow| if (shadow.find(doc) != null) continue;
                try ids.append(a, doc);
            }
        }
    };
    ids.items.len = try orderedUnique(a, ids.items, field.base.docs);
    return try ids.toOwnedSlice(a);
}
fn numericCandidates(a: A, field: Field, minimum: u64, maximum: u64, coverage: cv.NumericCursor.RangeCoverage) !?NumericCandidates {
    const plan = (try NumericPlan.init(&field, minimum, maximum, coverage, null)) orelse return null;
    return try plan.materialize(a);
}

fn materializeNumericCandidates(a: A, plan: NumericPlan) !NumericCandidates {
    const field = plan.inputField();
    const low = numericKey(plan.minimum);
    const high = numericKey(plan.maximum);
    const bitmap = if (plan.bitmap_bytes) |bytes| try a.alloc(u8, bytes) else null;
    errdefer if (bitmap) |bits| a.free(bits);
    if (bitmap) |bits| {
        try execution_mod.charge(bits.len);
        @memset(bits, 0);
    }
    var ids: std.ArrayList(u32) = .empty;
    errdefer ids.deinit(a);
    const Collector = struct {
        a: A,
        ids: *std.ArrayList(u32),
        bitmap: ?[]u8,
        docs: u32,
        count: u32 = 0,
        shadow: ?cd.Reader,
        ram: ?image_mod.SegmentValues,
        field: u16,
        pub fn visit(self: *@This(), doc: u32) !void {
            if (doc >= self.docs) return error.CorruptFile;
            if (self.shadow) |shadow| if (shadow.find(doc) != null) return;
            if (self.ram) |memory| if (memory.row(self.field, doc) != null) return;
            try self.add(doc);
        }
        fn add(self: *@This(), doc: u32) !void {
            if (self.bitmap) |bits| {
                // Tree traversal charged this point before calling the sink.
                // Duplicates and base/delta overlap consume no second ID slot.
                const bit = @as(u8, 1) << @as(u3, @intCast(doc % 8));
                if (bits[doc / 8] & bit == 0) self.count += 1;
                bits[doc / 8] |= bit;
            } else try self.ids.append(self.a, doc);
        }
    };
    var collector = Collector{ .a = a, .ids = &ids, .bitmap = bitmap, .docs = field.base.docs, .shadow = field.shadows, .ram = plan.ram, .field = field.id };
    try field.base.tree.?.intersectDocs(&low, &high, &collector);
    if (field.delta) |delta| {
        collector.shadow = null;
        try delta.tree.?.intersectDocs(&low, &high, &collector);
    }
    if (plan.ram) |memory| {
        var it = memory.iterator(field.id);
        while (it.next()) |entry| {
            try execution_mod.charge(1);
            const current = cv.NumericRow{ .overlay = entry.row.row() };
            const matches = try current.containsRange(plan.minimum, plan.maximum);
            if (matches) try collector.add(entry.doc);
        }
    }
    if (bitmap) |bits| return .{ .values = .{ .bitmap = bits }, .count = collector.count, .approximate = plan.approximate orelse collector.count };
    ids.items.len = try orderedUnique(a, ids.items, field.base.docs);
    const count: u32 = @intCast(ids.items.len);
    return .{ .values = .{ .ids = try ids.toOwnedSlice(a) }, .count = count, .approximate = count };
}

/// Dense enough candidate lists can be ordered and deduplicated by membership.
/// Bound the bitmap to at most twice the existing u32 candidate storage; sparse
/// lists retain the comparison sort and never allocate by the whole segment size.
fn orderedUnique(a: A, ids: []u32, docs: u32) !usize {
    const words = (@as(usize, docs) + 63) / 64;
    if (ids.len >= 128 and words <= ids.len) {
        try execution_mod.charge(words);
        const bits = try a.alloc(u64, words);
        defer a.free(bits);
        @memset(bits, 0);
        var start: usize = 0;
        while (start < ids.len) {
            const end = start + @min(@as(usize, 128), ids.len - start);
            try execution_mod.charge(end - start);
            for (ids[start..end]) |doc| {
                if (doc >= docs) return error.CorruptFile;
                bits[doc / 64] |= @as(u64, 1) << @as(u6, @intCast(doc % 64));
            }
            start = end;
        }
        var n: usize = 0;
        for (bits, 0..) |word, index| {
            try execution_mod.charge(1 + @as(usize, @popCount(word)));
            var remaining = word;
            while (remaining != 0) {
                ids[n] = @intCast(index * 64 + @ctz(remaining));
                n += 1;
                remaining &= remaining - 1;
            }
        }
        return n;
    }
    try checkedSort(u32, ids, idLess);
    var n: usize = 0;
    for (ids) |doc| {
        if (n != 0 and ids[n - 1] == doc) continue;
        ids[n] = doc;
        n += 1;
    }
    return n;
}

test "payload index candidate sorting observes work and cancellation limits" {
    var ids = [_]u32{ 9, 1, 3, 1, 0, 8, 2 };
    try checkedSort(u32, &ids, idLess);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 1, 2, 3, 8, 9 }, &ids);
    const execution = execution_mod;
    var limited = execution.Scope{ .cancelled = null, .max_work = 2 };
    {
        limited.enter();
        defer limited.leave();
        try std.testing.expectError(error.QueryTooComplex, checkedSort(u32, &ids, idLess));
    }
    var flag = std.atomic.Value(bool).init(true);
    var cancelled = execution.Scope{ .cancelled = &flag, .max_work = 1000 };
    cancelled.enter();
    defer cancelled.leave();
    try std.testing.expectError(error.SearchCancelled, checkedSort(u32, &ids, idLess));
}

test "native payload construction completes within derived arena heap bound" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |json| {
        const def = schema_mod.FieldDef{ .name = "field", .type = if (json) .json else .u64, .filter_index = !json, .json_options = .{ .indexed_paths = if (json) &.{&.{"x"}} else &.{} } };
        const encoded = try json_mod.encode(a, def.json_options, "{\"x\":[1,2,\"large\"],\"y\":\"unused\"}");
        defer a.free(encoded);
        const docs = 129;
        const bound = try resourceBound(a, def, docs, if (json) encoded.len * docs else 0);
        var heap = query_memory_mod.Budget{ .backing = a, .max_bytes = bound.heap_bytes_bound, .refund = true };
        var arena = std.heap.ArenaAllocator.init(heap.allocator());
        var live = true;
        defer if (live) arena.deinit();
        var builder = try Builder.init(arena.allocator(), def);
        if (!json) try builder.entries.ensureTotalCapacityPrecise(arena.allocator(), docs);
        for (0..docs) |doc| {
            if (json) try builder.json(@intCast(doc), encoded) else try builder.number(@intCast(doc), doc % 7);
        }
        var fixture = try TestIndex.init();
        defer fixture.deinit();
        var dir = try directory.Directory.create(a, std.testing.io, fixture.path());
        defer dir.close();
        try dir.ensureLayout();
        try builder.write(&dir, "0000000000000000", "payload", 0, docs);
        try std.testing.expect(heap.peak_bytes <= bound.heap_bytes_bound);
        arena.deinit();
        live = false;
        try std.testing.expectEqual(@as(usize, 0), heap.requested);
    }
}

test "payload index sparse numeric bases and deltas reserve actual values within memory" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const presence_mod = values_presence_mod;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var dir = try directory.Directory.create(a, io, path);
    defer dir.close();
    try dir.ensureLayout();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "single", .type = .u64, .filter_index = true });
    _ = try schema.addField(.{ .name = "many", .type = .u64, .multi_valued = true, .filter_index = true });
    const docs = 100_003;
    const id = "0000000000000000";
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var target = f.ListSink{ .list = &bytes, .gpa = a };
    var sink = target.sink();
    var columns = try column_codec.ColumnStreamWriter.init(&sink, a, docs, 1);
    defer columns.deinit();
    try columns.startField(0);
    for (0..docs) |doc| try columns.append(if (doc == 0 or doc == docs - 1) 7 else if (doc == 50_001) 11 else 0);
    try columns.finish();
    try dir.writeSegmentFile(id, directory.ext_column, bytes.items);
    bytes.clearRetainingCapacity();
    var presence = [_]std.ArrayList(u8){ .empty, .empty };
    defer for (&presence) |*bits| bits.deinit(a);
    for (&presence) |*bits| try bits.appendNTimes(a, 0, (docs + 7) / 8);
    for ([_]u32{ 0, 50_001, docs - 1 }) |doc| presence_mod.set(presence[0].items, doc);
    for ([_]u32{ 0, docs - 1 }) |doc| presence_mod.set(presence[1].items, doc);
    try presence_mod.write(&bytes, a, docs, &presence);
    try dir.writeSegmentFile(id, directory.ext_presence, bytes.items);
    bytes.clearRetainingCapacity();
    const rows = try a.alloc([]const u64, docs);
    defer a.free(rows);
    @memset(rows, &.{});
    rows[0] = &.{ 7, 7, 11 };
    rows[docs - 1] = &.{11};
    var numeric = try numeric_mod.Writer.init(target.sink(), docs, 1);
    try numeric.field(a, 1, rows);
    try numeric.finish();
    try dir.writeSegmentFile(id, directory.ext_numeric_lists, bytes.items);
    // A dense Entry reservation for 100003 documents cannot fit this limit.
    // Only the three/four present values and file buffers should be allocated.
    var memory = query_memory_mod.Budget{ .backing = a, .max_bytes = 1024 * 1024, .refund = true };
    try buildBase(memory.allocator(), &dir, id, docs, &schema);
    try std.testing.expectEqual(@as(usize, 0), memory.requested);
    const Check = struct {
        fn range(d: *directory.Directory, ext: []const u8, def: schema_mod.FieldDef, points: u32, min: u64, max: u64, expected: []const u32) !void {
            var mapping = try d.mapSegmentFile(id, ext);
            defer mapping.destroy();
            const reader = try Reader.init(mapping.bytes(), def);
            try std.testing.expectEqual(points, reader.tree.?.count);
            const bits = try std.testing.allocator.alloc(u8, (docs + 7) / 8);
            defer std.testing.allocator.free(bits);
            @memset(bits, 0);
            const low = numericKey(min);
            const high = numericKey(max);
            try reader.tree.?.intersect(&low, &high, bits);
            for (0..docs) |doc| try std.testing.expectEqual(std.mem.indexOfScalar(u32, expected, @intCast(doc)) != null, presence_mod.contains(bits, @intCast(doc)));
        }
    };
    try Check.range(&dir, "fi.0", schema.field(0), 3, 7, 7, &.{ 0, docs - 1 });
    try Check.range(&dir, "fi.0", schema.field(0), 3, 0, 0, &.{});
    try Check.range(&dir, "fi.1", schema.field(1), 4, 11, 11, &.{ 0, docs - 1 });
    bytes.clearRetainingCapacity();
    const ref = cd.Ref{ .field = 1, .delta = 1 };
    var delta = try cd.Writer.init(a, target.sink(), .numeric, 1, docs, &.{ 0, 50_001, docs - 1 });
    defer delta.deinit();
    try delta.numeric(cv.NumericRow{ .slice = &.{ 7, 7 } });
    try delta.numeric(cv.NumericRow{ .slice = &.{} });
    try delta.numeric(cv.NumericRow{ .slice = &.{11} });
    try delta.finish();
    var name: [64]u8 = undefined;
    try dir.writeSegmentFile(id, try ref.ext(&name, 1), bytes.items);
    try buildColumnImage(memory.allocator(), &dir, id, ref, 1, schema.field(1));
    try std.testing.expectEqual(@as(usize, 0), memory.requested);
    try Check.range(&dir, try overlayExt(&name, 1, 1), schema.field(1), 3, 7, 11, &.{ 0, docs - 1 });
}

test "payload candidate dense ordering matches sparse ordering and respects bounded memory" {
    const a = std.testing.allocator;
    for ([_]u32{ 63, 64, 65, 1024, 1_000_000 }) |docs| {
        var input: [513]u32 = undefined;
        for (&input, 0..) |*id, i| id.* = @intCast((i * 197) % docs);
        var oracle = input;
        std.sort.insertion(u32, &oracle, {}, std.sort.asc(u32));
        var n: usize = 0;
        for (oracle) |id| {
            if (n > 0 and oracle[n - 1] == id) continue;
            oracle[n] = id;
            n += 1;
        }
        // Huge, sparse segments need no segment-sized allocation.
        var storage: [16]u64 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(std.mem.asBytes(&storage));
        const got = try orderedUnique(fixed.allocator(), &input, docs);
        try std.testing.expectEqualSlices(u32, oracle[0..n], input[0..got]);
    }
    const Failure = struct {
        fn run(allocator: A) !void {
            var ids: [256]u32 = undefined;
            for (&ids, 0..) |*id, i| id.* = @intCast(255 - i);
            const n = try orderedUnique(allocator, &ids, 256);
            try std.testing.expectEqual(@as(usize, 256), n);
            for (ids, 0..) |id, i| try std.testing.expectEqual(@as(u32, @intCast(i)), id);
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failure.run, .{});
    var bad: [128]u32 = @splat(0);
    bad[127] = 64;
    try std.testing.expectError(error.CorruptFile, orderedUnique(a, &bad, 64));
    var limited = execution_mod.Scope{ .cancelled = null, .max_work = 1 };
    limited.enter();
    defer limited.leave();
    try std.testing.expectError(error.QueryTooComplex, orderedUnique(a, &bad, 64));
}

test "numeric candidate bitmap preserves shadowed duplicate ranges DF and bounded failures" {
    const a = std.testing.allocator;
    const docs = 257;
    const seven = numericKey(7);
    const nine = numericKey(9);
    var points: [docs * 2]tree_mod.Point = undefined;
    for (&points, 0..) |*point, i| point.* = .{ .doc = @intCast(i / 2), .value = &seven };
    const base_image = try tree_mod.buildPoints(a, .{ .dimensions = 1, .bytes_per_axis = 8 }, docs, &points, .{});
    defer a.free(base_image);
    const delta_image = try tree_mod.buildPoints(a, .{ .dimensions = 1, .bytes_per_axis = 8 }, docs, &.{ .{ .doc = 3, .value = &nine }, .{ .doc = 3, .value = &nine } }, .{});
    defer a.free(delta_image);
    var changed_ids: [docs - 1]u32 = undefined;
    for (&changed_ids, 0..) |*id, i| id.* = @intCast(i);
    var changes: std.ArrayList(u8) = .empty;
    defer changes.deinit(a);
    var output = f.ListSink{ .list = &changes, .gpa = a };
    var writer = try cd.Writer.init(a, output.sink(), .numeric, 0, docs, &changed_ids);
    defer writer.deinit();
    for (changed_ids) |id| try writer.numeric(cv.NumericRow{ .slice = if (id == 3) &.{ 9, 9 } else &.{} });
    try writer.finish();
    const field = Field{
        .id = 0,
        .def = .{ .name = "numbers", .type = .u64, .filter_index = true, .multi_valued = true },
        .base_map = undefined,
        .base = .{ .image = &.{}, .field = 0, .docs = docs, .json = false, .terms = 0, .table = 0, .tree = try tree_mod.Reader.init(base_image) },
        .delta = .{ .image = &.{}, .field = 0, .docs = docs, .json = false, .terms = 0, .table = 0, .tree = try tree_mod.Reader.init(delta_image) },
        .shadows = try cd.Reader.init(changes.items),
    };
    const Trial = struct {
        fn run(allocator: A, input: Field) !void {
            const result = (try numericCandidates(allocator, input, 7, 9, .unknown)).?;
            defer switch (result.values) {
                .ids => |ids| allocator.free(ids),
                .bitmap => |bits| allocator.free(bits),
            };
            try std.testing.expect(result.values == .bitmap);
            try std.testing.expectEqual(@as(u32, 2), result.count);
            try std.testing.expectEqual(@as(u32, docs), result.approximate);
            try std.testing.expectEqual(@as(usize, 33), result.values.bitmap.len);
            for (0..docs) |id| try std.testing.expectEqual(id == 3 or id == docs - 1, values_presence_mod.contains(result.values.bitmap, @intCast(id)));
        }
    };
    try allocation_test_mod.checkAllFailures(a, Trial.run, .{field});
    for ([_]cv.NumericCursor.RangeCoverage{ .all, .present }) |coverage| try std.testing.expect(try numericCandidates(a, field, 7, 9, coverage) == null);
    const sparse = (try numericCandidates(a, field, 9, 9, .unknown)).?;
    defer a.free(sparse.values.ids);
    try std.testing.expectEqualSlices(u32, &.{3}, sparse.values.ids);
    try std.testing.expectEqual(@as(u32, 1), sparse.approximate);
    var memory = query_memory_mod.Budget{ .backing = a, .max_bytes = 32, .refund = true };
    try std.testing.expectError(error.OutOfMemory, numericCandidates(memory.allocator(), field, 7, 9, .unknown));
    try std.testing.expectEqual(@as(usize, 0), memory.requested);
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 2 };
    scope.enter();
    defer scope.leave();
    // The two covered tree roots fit; the33-byte bitmap initialization does not.
    try std.testing.expectError(error.QueryTooComplex, numericCandidates(a, field, 7, 9, .unknown));
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, numericCandidates(a, field, 7, 9, .unknown));
}

/// Read-only candidate evidence over file indexes and one bound RAM image.
/// The segment owns the image lease; materialized buffers belong to the caller.
pub const QueryView = struct {
    file: *const View,
    fields: []Field,
    ram: ?image_mod.SegmentValues = null,

    pub fn fromFile(file: *const View) QueryView {
        return .{ .file = file, .fields = file.fields };
    }
    fn memoryFor(self: *const QueryView, fid: u16) ?image_mod.SegmentValues {
        if (self.ram) |memory| if (memory.has(fid)) return memory;
        return null;
    }
    pub fn numericPlan(self: *const QueryView, fid: u16, minimum: u64, maximum: u64, coverage: cv.NumericCursor.RangeCoverage) !?NumericPlan {
        const field = self.file.find(fid) orelse return null;
        if (!field.def.type.isNumeric()) return null;
        return NumericPlan.init(field, minimum, maximum, coverage, self.memoryFor(fid));
    }
    pub fn documentRange(self: *const QueryView, fid: u16, minimum: u64, maximum: u64) ?DocumentRange {
        if (self.memoryFor(fid) != null) return null;
        return self.file.documentRange(fid, minimum, maximum);
    }
    pub fn numeric(self: *const QueryView, a: A, fid: u16, minimum: u64, maximum: u64, coverage: cv.NumericCursor.RangeCoverage) !?NumericCandidates {
        const plan = (try self.numericPlan(fid, minimum, maximum, coverage)) orelse return null;
        return try plan.materialize(a);
    }
    pub fn json(self: *const QueryView, a: A, query: json_mod.Query) !?[]const u32 {
        const old = (try self.file.json(a, query)) orelse return null;
        const memory = self.memoryFor(query.field) orelse return old;
        defer a.free(old);
        const field = self.file.find(query.field).?;
        var prepared = query;
        const encoded = if (query.encoded_path.len != 0) query.encoded_path else try json_path_mod.encodeCanonicalPath(a, query.path, field.def.json_options.expand_dots);
        defer if (query.encoded_path.len == 0) a.free(encoded);
        prepared.encoded_path = encoded;
        var ids: std.ArrayList(u32) = .empty;
        errdefer ids.deinit(a);
        var it = memory.iterator(query.field);
        var dirty = it.next();
        var at: usize = 0;
        while (at < old.len or dirty != null) {
            try execution_mod.charge(1);
            if (dirty == null or (at < old.len and old[at] < dirty.?.doc)) {
                try ids.append(a, old[at]);
                at += 1;
            } else {
                const entry = dirty.?;
                if (at < old.len and old[at] == entry.doc) at += 1;
                if (try json_mod.matchesRow(cv.JsonRow{ .prepared = entry.row }, prepared)) try ids.append(a, entry.doc);
                dirty = it.next();
            }
        }
        return try ids.toOwnedSlice(a);
    }
    pub fn integrityBytes(self: *const QueryView, ext: []const u8) ?[]const u8 {
        return self.file.integrityBytes(ext);
    }
    pub fn integrityReceipt(self: *const QueryView, ext: []const u8) ?checksum_mod.Receipt {
        return self.file.integrityReceipt(ext);
    }
    /// Offline file checking consumes physical values, not current RAM rows.
    pub fn verify(self: *const QueryView, a: A, segment: anytype) !void {
        var physical = try segment.physicalView();
        defer physical.deinit(a);
        try self.file.verify(a, &physical);
    }
};
