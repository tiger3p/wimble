//! Persistent float32 vectors. Exact k-NN is the correctness oracle for future ANN.
const formats = @import("../storage/formats.zig");
const io_codec = @import("../storage/io.zig");
const checksum_mod = @import("../storage/checksum.zig");
const execution_mod = @import("../runtime/execution.zig");
const kernel = @import("kernel.zig");
const config_mod = @import("config.zig");
const directory = @import("../index/catalog/directory.zig");

// Test-only module dependencies.
const search_mod = @import("../query/model.zig");
const test_index = @import("../testing/index.zig");

const rotated = @import("rotated.zig");
const product = @import("product.zig");
const scalar8 = @import("scalar8.zig");
const binary = @import("binary.zig");
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Metric = kernel.Metric;
pub const Datatype = config_mod.Datatype;
pub const Column = struct { field_id: u16, dimensions: u16, metric: Metric, datatype: Datatype = .float32, values: []const f32, present: []const bool };
pub const Error = error{ InvalidVector, CorruptFile, OutOfMemory };
const magic: u32 = 0x5756454e;

pub fn componentBytes(datatype: Datatype) usize {
    return switch (datatype) {
        .float32 => 4,
        .float16 => 2,
        .uint8 => 1,
    };
}

/// Original components retain their encoded byte positions; cosine appends its norm.
pub fn rowStride(dimensions: u16, metric: Metric, datatype: Datatype) usize {
    return 1 + @as(usize, dimensions) * componentBytes(datatype) + @as(usize, if (metric == .cosine) 8 else 0);
}

pub fn storedValue(datatype: Datatype, value: f32) Error!f32 {
    if (!std.math.isFinite(value)) return error.InvalidVector;
    return switch (datatype) {
        .float32 => value,
        .float16 => converted: {
            const compact: f16 = @floatCast(value);
            const expanded: f32 = compact;
            if (!std.math.isFinite(expanded)) return error.InvalidVector;
            break :converted expanded;
        },
        // Match Qdrant's Rust float-to-u8 conversion: truncate, then saturate.
        .uint8 => @floatFromInt(@as(u8, @intFromFloat(std.math.clamp(value, 0, 255)))),
    };
}

/// Borrowed query validation and cosine norm are shared across document scores.
pub const PreparedQuery = struct {
    values: []const f32,
    metric: Metric,
    squared_norm: f64,
    pub fn init(values: []const f32, dimensions: usize, metric: Metric) Error!PreparedQuery {
        if (values.len != dimensions or dimensions == 0 or dimensions > 4096) return error.InvalidVector;
        var norm: kernel.SquaredNorm = .{};
        for (values) |v| {
            if (!std.math.isFinite(v)) return error.InvalidVector;
            if (metric == .cosine or metric == .l2) norm.add(v);
        }
        if (metric == .cosine and norm.value == 0) return error.InvalidVector;
        return .{ .values = values, .metric = metric, .squared_norm = norm.value };
    }
};
pub fn validate(values: []const f32, dimensions: usize, metric: Metric) Error!void {
    _ = try PreparedQuery.init(values, dimensions, metric);
}
/// Preflight the persisted datatype and cosine norm, before any output starts.
pub fn validateStored(values: []const f32, dimensions: usize, metric: Metric, datatype: Datatype) Error!void {
    if (values.len != dimensions or dimensions == 0 or dimensions > 4096) return error.InvalidVector;
    var norm: kernel.SquaredNorm = .{};
    for (values) |value| {
        const stored = try storedValue(datatype, value);
        if (metric == .cosine) norm.add(stored);
    }
    if (metric == .cosine and norm.value == 0) return error.InvalidVector;
}

pub fn parseJson(arena: Allocator, json: []const u8, dimensions: u16, metric: Metric) ![]f32 {
    const parsed = std.json.parseFromSlice([]f32, arena, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidVector,
    };
    defer parsed.deinit();
    try validate(parsed.value, dimensions, metric);
    return try arena.dupe(f32, parsed.value);
}

pub fn write(out: *std.ArrayList(u8), gpa: Allocator, num_docs: u32, columns: []const Column) !void {
    // Reject impossible metadata before appending any output. Reader and stream limits agree.
    if (columns.len > std.math.maxInt(u16)) return error.InvalidVector;
    var previous: ?u16 = null;
    for (columns) |col| {
        if (col.dimensions == 0 or col.dimensions > 4096 or col.present.len != num_docs or col.values.len != @as(usize, num_docs) * col.dimensions) return error.InvalidVector;
        if (previous) |fid| if (col.field_id <= fid) return error.InvalidVector;
        previous = col.field_id;
        for (col.present, 0..) |present, doc| if (present) {
            const row = col.values[doc * col.dimensions .. (doc + 1) * col.dimensions];
            try validate(row, col.dimensions, col.metric);
            try validateStored(row, col.dimensions, col.metric, col.datatype);
        };
    }
    var list = formats.ListSink{ .list = out, .gpa = gpa };
    var sink = list.sink();
    var stream = try StreamWriter.init(&sink, num_docs, @intCast(columns.len));
    for (columns) |col| {
        try stream.startField(col.field_id, col.dimensions, col.metric, col.datatype);
        for (col.present, 0..) |present, doc| {
            const row = col.values[doc * col.dimensions .. (doc + 1) * col.dimensions];
            try stream.writeRow(row, present);
        }
    }
    try stream.finish();
}

/// Writes existing validated rows without materializing a merged vector column.
pub const StreamWriter = struct {
    sink: *formats.Sink,
    crc: std.hash.crc.@"CRC-32/ISO-HDLC" = .init(),
    num_docs: u32,
    remaining_fields: u16,
    remaining_rows: u32 = 0,
    dimensions: u16 = 0,
    stride: usize = 0,
    previous_field: ?u16 = null,
    metric: Metric = .cosine,
    datatype: Datatype = .float32,
    finished: bool = false,
    failed: bool = false,

    pub fn init(sink: *formats.Sink, num_docs: u32, num_fields: u16) !StreamWriter {
        if (sink.pos != 0) return error.InvalidVector;
        var self = StreamWriter{ .sink = sink, .num_docs = num_docs, .remaining_fields = num_fields };
        try self.integer(u32, magic);
        try self.integer(u16, formats.format_version);
        try self.integer(u32, num_docs);
        try self.integer(u16, num_fields);
        return self;
    }
    fn bytes(self: *StreamWriter, data: []const u8) !void {
        if (self.failed) return error.InvalidVector;
        errdefer self.failed = true;
        try self.sink.bytes(data);
        self.crc.update(data);
    }
    fn integer(self: *StreamWriter, comptime T: type, value: T) !void {
        var data: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &data, value, .little);
        try self.bytes(&data);
    }
    pub fn startField(self: *StreamWriter, field_id: u16, dimensions: u16, metric: Metric, datatype: Datatype) !void {
        if (self.failed or self.remaining_rows != 0 or self.remaining_fields == 0 or dimensions == 0 or dimensions > 4096) return error.InvalidVector;
        if (self.previous_field) |previous| if (field_id <= previous) return error.InvalidVector;
        try self.integer(u16, field_id);
        try self.integer(u16, dimensions);
        try self.bytes(&.{@backingInt(metric)});
        try self.bytes(&.{@backingInt(datatype)});
        self.previous_field = field_id;
        self.remaining_fields -= 1;
        self.remaining_rows = self.num_docs;
        self.dimensions = dimensions;
        self.stride = rowStride(dimensions, metric, datatype);
        self.metric = metric;
        self.datatype = datatype;
    }
    /// Serialize one dense row slice into the stream. For absent float32 rows,
    /// caller bytes are retained verbatim while cosine norm remains zero.
    fn writeRow(self: *StreamWriter, row: []const f32, present: bool) !void {
        if (self.failed or self.remaining_rows == 0 or row.len != self.dimensions) return error.InvalidVector;
        try self.bytes(&.{@intFromBool(present)});
        var norm = kernel.SquaredNorm{};
        for (row) |v| {
            const stored: f32 = if (present) try storedValue(self.datatype, v) else switch (self.datatype) {
                .float32 => v,
                .float16, .uint8 => 0,
            };
            switch (self.datatype) {
                .float32 => try self.integer(u32, @bitCast(stored)),
                .float16 => try self.integer(u16, @bitCast(@as(f16, @floatCast(stored)))),
                .uint8 => try self.bytes(&.{@intFromFloat(stored)}),
            }
            if (present and self.metric == .cosine) norm.add(stored);
        }
        if (present and self.metric == .cosine and norm.value == 0) return error.InvalidVector;
        if (self.metric == .cosine) try self.integer(u64, @bitCast(norm.value));
        self.remaining_rows -= 1;
    }
    /// Input must be a row from Reader.init's validated immutable image.
    pub fn copyRow(self: *StreamWriter, reader: Reader, field: Reader.Field, doc: u32) !void {
        if (self.failed or self.remaining_rows == 0 or doc >= reader.num_docs or field.stride != self.stride or field.metric != self.metric or field.datatype != self.datatype) return error.InvalidVector;
        const start = field.start + @as(u64, doc) * field.stride;
        switch (reader.source) {
            .slice => |image| {
                const s: usize = @intCast(start);
                try self.bytes(image[s .. s + field.stride]);
            },
            .file => |pf| {
                var row_buf: [16393]u8 = undefined;
                if (field.stride > row_buf.len) return error.CorruptFile;
                try pf.readExact(start, row_buf[0..field.stride]);
                try self.bytes(row_buf[0..field.stride]);
            },
        }
        self.remaining_rows -= 1;
    }
    pub fn finish(self: *StreamWriter) !void {
        if (self.failed or self.finished or self.remaining_fields != 0 or self.remaining_rows != 0) return error.InvalidVector;
        errdefer self.failed = true;
        try self.sink.u32v(self.crc.final());
        self.finished = true;
    }
};

pub const max_row_bytes: usize = 1 + 4096 * 4 + 8;

pub const Reader = struct {
    source: io_codec.ByteSource,
    num_docs: u32,
    num_fields: u16,
    has_receipt: bool = false,
    crc32: u32 = 0,
    pub const Navigation = union(enum) {
        scalar8: struct { offsets: ?io_codec.ByteSource, data: io_codec.ByteSource, stride: usize = 0 },
        binary: struct { offsets: ?io_codec.ByteSource, data: io_codec.ByteSource, stride: usize = 0 },
        product8: struct { offsets: ?io_codec.ByteSource, data: io_codec.ByteSource, book: io_codec.ByteSource, stride: usize = 0 },
        rotated4: struct { offsets: ?io_codec.ByteSource, data: io_codec.ByteSource, stride: usize = 0 },

        fn rowLength(self: Navigation, dimensions: u16) usize {
            return switch (self) {
                .scalar8 => scalar8.rowBytes(dimensions),
                .product8 => product.rowBytes(dimensions),
                .rotated4 => rotated.rowBytes(dimensions),
                .binary => binary.rowBytes(dimensions),
            };
        }

        pub inline fn rowSlice(self: Navigation, doc: u32, dimensions: u16) ?[]const u8 {
            return switch (self) {
                inline else => |storage| blk: {
                    const data_slice = storage.data.sliceOrNull() orelse break :blk null;
                    const start: usize = if (storage.offsets) |offsets| off_blk: {
                        const off_slice = offsets.sliceOrNull() orelse break :blk null;
                        break :off_blk @intCast(formats.getU64(off_slice, @as(usize, doc) * 8));
                    } else @as(usize, doc) * storage.stride;
                    const len = self.rowLength(dimensions);
                    break :blk data_slice[start..][0..len];
                },
            };
        }

        pub inline fn readRow(self: Navigation, doc: u32, dimensions: u16, buf: []u8) Error![]const u8 {
            if (self.rowSlice(doc, dimensions)) |s| return s;
            return switch (self) {
                inline else => |storage| blk: {
                    const start: u64 = if (storage.offsets) |offsets|
                        offsets.readU64(@as(u64, doc) * 8) catch return error.CorruptFile
                    else
                        @as(u64, doc) * storage.stride;
                    const len = self.rowLength(dimensions);
                    if (len > buf.len) return error.CorruptFile;
                    storage.data.readExact(start, buf[0..len]) catch return error.CorruptFile;
                    break :blk buf[0..len];
                },
            };
        }

        pub fn row(self: Navigation, doc: u32, dimensions: u16) []const u8 {
            return self.rowSlice(doc, dimensions).?;
        }
    };
    pub const Field = struct { dimensions: u16, metric: Metric, datatype: Datatype, start: u64, stride: usize, quantized: ?Navigation = null };

    /// Fast structural reader for freshly-written in-memory images produced by
    /// `write()` in the same flush, where every float, canonical norm, and CRC
    /// has already been validated during serialization. Disk/untrusted bytes
    /// MUST always use `init()` / `initSource()`.
    pub fn initTrusted(image: []const u8) !Reader {
        return initTrustedSource(.fromSlice(image));
    }

    pub fn initTrustedSource(source: io_codec.ByteSource) !Reader {
        return initImpl(false, source);
    }

    pub fn init(image: []const u8) !Reader {
        return initSource(.fromSlice(image));
    }

    pub fn initSource(source: io_codec.ByteSource) !Reader {
        return initImpl(true, source);
    }

    pub fn integrityReceipt(self: Reader) ?checksum_mod.Receipt {
        if (!self.has_receipt) return null;
        return .{ .size = self.source.len(), .crc32 = self.crc32 };
    }

    fn validateRowSlice(comptime datatype: Datatype, metric: Metric, dims: u16, stride: usize, comp_bytes: usize, row: []const u8) Error!void {
        if (row.len != stride or row[0] > 1) return error.CorruptFile;
        const stored_norm = if (metric == .cosine) formats.getU64(row, 1 + comp_bytes) else 0;
        if (row[0] == 0) {
            if (stored_norm != 0) return error.CorruptFile;
            return;
        }
        switch (datatype) {
            .float32 => {
                const U = @Vector(4, u32);
                const exp_mask: U = @splat(0x7f800000);
                const row_bytes = row[1..][0..comp_bytes];
                var norm = kernel.SquaredNorm{};
                var invalid: @Vector(4, bool) = @splat(false);
                var dim: usize = 0;
                const total_words: usize = dims;
                while (total_words - dim >= 4) : (dim += 4) {
                    const bits: U = .{
                        formats.getU32(row_bytes, (dim + 0) * 4),
                        formats.getU32(row_bytes, (dim + 1) * 4),
                        formats.getU32(row_bytes, (dim + 2) * 4),
                        formats.getU32(row_bytes, (dim + 3) * 4),
                    };
                    invalid |= (bits & exp_mask) == exp_mask;
                    if (metric == .cosine) {
                        const vals: @Vector(4, f32) = @bitCast(bits);
                        inline for (0..4) |lane| norm.add(vals[lane]);
                    }
                }
                if (@reduce(.Or, invalid)) return error.CorruptFile;
                while (dim < total_words) : (dim += 1) {
                    const bits = formats.getU32(row_bytes, dim * 4);
                    if (bits & 0x7f800000 == 0x7f800000) return error.CorruptFile;
                    if (metric == .cosine) norm.add(@as(f32, @bitCast(bits)));
                }
                if (metric == .cosine and (norm.value == 0 or stored_norm != @as(u64, @bitCast(norm.value)))) return error.CorruptFile;
            },
            .float16, .uint8 => {
                var norm = kernel.SquaredNorm{};
                for (0..dims) |dim| {
                    const component = 1 + dim * componentBytes(datatype);
                    const scalar: f32 = if (datatype == .float16)
                        @as(f16, @bitCast(formats.getU16(row, component)))
                    else
                        @floatFromInt(row[component]);
                    if (!std.math.isFinite(scalar)) return error.CorruptFile;
                    if (metric == .cosine) norm.add(scalar);
                }
                if (metric == .cosine and (norm.value == 0 or stored_norm != @as(u64, @bitCast(norm.value)))) return error.CorruptFile;
            },
        }
    }

    fn initImpl(comptime verify: bool, source: io_codec.ByteSource) !Reader {
        const total = source.len();
        if (total < 16) return error.CorruptFile;
        var hdr: [12]u8 = undefined;
        source.readExact(0, &hdr) catch return error.CorruptFile;
        _ = formats.verifyHeader(&hdr, magic) catch return error.CorruptFile;
        const end = total - 4;
        var full_crc: u32 = 0;
        if (verify) {
            const actual_crc = source.crc32Range(0, end) catch return error.CorruptFile;
            var foot: [4]u8 = undefined;
            source.readExact(end, &foot) catch return error.CorruptFile;
            if (actual_crc != formats.getU32(&foot, 0)) return error.CorruptFile;
            full_crc = checksum_mod.Crc32.extend(actual_crc, &foot);
        }
        const r = Reader{ .source = source, .num_docs = formats.getU32(&hdr, 6), .num_fields = formats.getU16(&hdr, 10), .has_receipt = verify, .crc32 = full_crc };
        var off: u64 = 12;
        var previous: ?u16 = null;
        for (0..r.num_fields) |_| {
            if (off > end or end - off < 6) return error.CorruptFile;
            var fhdr: [6]u8 = undefined;
            source.readExact(off, &fhdr) catch return error.CorruptFile;
            const fid = formats.getU16(&fhdr, 0);
            const dims = formats.getU16(&fhdr, 2);
            if (dims == 0 or dims > 4096 or fhdr[4] > @backingInt(Metric.manhattan) or fhdr[5] > @backingInt(Datatype.uint8)) return error.CorruptFile;
            if (previous) |p| if (fid <= p) return error.CorruptFile;
            previous = fid;
            const metric: Metric = @fromBackingInt(@intCast(fhdr[4]));
            const datatype: Datatype = @fromBackingInt(@intCast(fhdr[5]));
            const stride = rowStride(dims, metric, datatype);
            const bytes = std.math.mul(u64, r.num_docs, stride) catch return error.CorruptFile;
            if (bytes > end - off - 6) return error.CorruptFile;
            if (verify) {
                const comp_bytes = @as(usize, dims) * componentBytes(datatype);
                switch (source) {
                    .slice => |image| {
                        const base: usize = @intCast(off + 6);
                        switch (datatype) {
                            inline else => |dt| {
                                for (0..r.num_docs) |doc| {
                                    const row = image[base + doc * stride ..][0..stride];
                                    try validateRowSlice(dt, metric, dims, stride, comp_bytes, row);
                                }
                            },
                        }
                    },
                    .file => |pf| {
                        var chunk_buf: [32 * 1024]u8 = undefined;
                        const batch_cap = @max(@as(usize, 1), chunk_buf.len / stride);
                        var doc: usize = 0;
                        switch (datatype) {
                            inline else => |dt| {
                                while (doc < r.num_docs) {
                                    const batch: usize = @min(batch_cap, @as(usize, r.num_docs) - doc);
                                    pf.readExact(off + 6 + @as(u64, doc) * stride, chunk_buf[0 .. batch * stride]) catch return error.CorruptFile;
                                    for (0..batch) |i| {
                                        try validateRowSlice(dt, metric, dims, stride, comp_bytes, chunk_buf[i * stride ..][0..stride]);
                                    }
                                    doc += batch;
                                }
                            },
                        }
                    },
                }
            }
            off += 6 + bytes;
        }
        if (off != end) return error.CorruptFile;
        return r;
    }

    pub const FieldEntry = struct { id: u16, field: Field };
    pub const FieldIterator = struct {
        reader: Reader,
        off: u64 = 12,
        remaining: u16,

        pub fn next(self: *FieldIterator) ?FieldEntry {
            if (self.remaining == 0) return null;
            self.remaining -= 1;
            var fhdr: [6]u8 = undefined;
            self.reader.source.readExact(self.off, &fhdr) catch return null;
            const id = formats.getU16(&fhdr, 0);
            const dims = formats.getU16(&fhdr, 2);
            const metric: Metric = @fromBackingInt(@intCast(fhdr[4]));
            const datatype: Datatype = @fromBackingInt(@intCast(fhdr[5]));
            const stride = rowStride(dims, metric, datatype);
            const entry = FieldEntry{
                .id = id,
                .field = .{ .dimensions = dims, .metric = metric, .datatype = datatype, .start = self.off + 6, .stride = stride },
            };
            self.off += 6 + @as(u64, self.reader.num_docs) * stride;
            return entry;
        }
    };

    pub fn fieldIterator(self: Reader) FieldIterator {
        return .{ .reader = self, .remaining = self.num_fields };
    }

    pub fn field(self: Reader, fid: u16) ?Field {
        var it = self.fieldIterator();
        while (it.next()) |entry| {
            if (entry.id == fid) return entry.field;
        }
        return null;
    }

    pub fn present(self: Reader, f: Field, doc: u32) bool {
        if (doc >= self.num_docs) return false;
        const pos = f.start + @as(u64, doc) * f.stride;
        return switch (self.source) {
            .slice => |image| image[@intCast(pos)] == 1,
            .file => |pf| blk: {
                var b: [1]u8 = undefined;
                pf.readExact(pos, &b) catch break :blk false;
                break :blk b[0] == 1;
            },
        };
    }
    pub fn value(self: Reader, f: Field, doc: u32, dim: usize) f32 {
        const start = f.start + @as(u64, doc) * f.stride + 1 + @as(u64, dim) * componentBytes(f.datatype);
        return switch (f.datatype) {
            .float32 => @bitCast(self.source.readU32(start) catch 0),
            .float16 => @as(f16, @bitCast(self.source.readU16(start) catch 0)),
            .uint8 => switch (self.source) {
                .slice => |image| @floatFromInt(image[@intCast(start)]),
                .file => |pf| blk: {
                    var b: [1]u8 = undefined;
                    pf.readExact(start, &b) catch break :blk 0;
                    break :blk @floatFromInt(b[0]);
                },
            },
        };
    }
    pub fn trySquaredNorm(self: Reader, f: Field, doc: u32) Error!f64 {
        std.debug.assert(f.metric == .cosine);
        const pos = f.start + @as(u64, doc) * f.stride + 1 + @as(u64, f.dimensions) * componentBytes(f.datatype);
        return @bitCast(self.source.readU64(pos) catch return error.CorruptFile);
    }
    pub fn squaredNorm(self: Reader, f: Field, doc: u32) f64 {
        return self.trySquaredNorm(f, doc) catch 0;
    }
    /// Borrow one bounded original row on slice-backed sources; use `readRowBytes`
    /// when `source` may be file-paged.
    pub fn rowBytes(self: Reader, f: Field, doc: u32) []const u8 {
        const start: usize = @intCast(f.start + @as(u64, doc) * f.stride + 1);
        return self.source.slice[start..][0 .. @as(usize, f.dimensions) * componentBytes(f.datatype)];
    }
    pub inline fn readRowBytes(self: Reader, f: Field, doc: u32, buf: []u8) Error![]const u8 {
        const comp_len = @as(usize, f.dimensions) * componentBytes(f.datatype);
        const start = f.start + @as(u64, doc) * f.stride + 1;
        switch (self.source) {
            .slice => |image| {
                const s: usize = @intCast(start);
                return image[s..][0..comp_len];
            },
            .file => |pf| {
                if (comp_len > buf.len) return error.CorruptFile;
                pf.readExact(start, buf[0..comp_len]) catch return error.CorruptFile;
                return buf[0..comp_len];
            },
        }
    }
    pub fn readRowFloats(self: Reader, f: Field, doc: u32, dst: []f32) Error!?[]const f32 {
        if (doc >= self.num_docs or dst.len < f.dimensions or f.stride > max_row_bytes) return error.CorruptFile;
        var row_buf: [max_row_bytes]u8 = undefined;
        const pos = f.start + @as(u64, doc) * f.stride;
        const raw_row: []const u8 = switch (self.source) {
            .slice => |image| image[@intCast(pos)..][0..f.stride],
            .file => |pf| blk: {
                pf.readExact(pos, row_buf[0..f.stride]) catch return error.CorruptFile;
                break :blk row_buf[0..f.stride];
            },
        };
        if (raw_row[0] != 1) return null;
        for (dst[0..f.dimensions], 0..) |*v, i| {
            const off = 1 + i * componentBytes(f.datatype);
            v.* = switch (f.datatype) {
                .float32 => @bitCast(formats.getU32(raw_row, off)),
                .float16 => @as(f16, @bitCast(formats.getU16(raw_row, off))),
                .uint8 => @floatFromInt(raw_row[off]),
            };
        }
        return dst[0..f.dimensions];
    }
    pub fn get(self: Reader, arena: Allocator, f: Field, doc: u32) !?[]f32 {
        var row_buf: [max_row_bytes]u8 = undefined;
        const pos = f.start + @as(u64, doc) * f.stride;
        if (doc >= self.num_docs) return null;
        const raw_row: []const u8 = switch (self.source) {
            .slice => |image| image[@intCast(pos)..][0..f.stride],
            .file => |pf| blk: {
                pf.readExact(pos, row_buf[0..f.stride]) catch return error.CorruptFile;
                break :blk row_buf[0..f.stride];
            },
        };
        if (raw_row[0] != 1) return null;
        const row = try arena.alloc(f32, f.dimensions);
        for (row, 0..) |*v, i| {
            const off = 1 + i * componentBytes(f.datatype);
            v.* = switch (f.datatype) {
                .float32 => @bitCast(formats.getU32(raw_row, off)),
                .float16 => @as(f16, @bitCast(formats.getU16(raw_row, off))),
                .uint8 => @floatFromInt(raw_row[off]),
            };
        }
        return row;
    }
    pub fn score(self: Reader, f: Field, doc: u32, query: []const f32) !f32 {
        return self.scorePrepared(f, doc, try PreparedQuery.init(query, f.dimensions, f.metric));
    }
    pub fn scorePrepared(self: Reader, f: Field, doc: u32, query: PreparedQuery) !f32 {
        return scoreOriginal(self, f, doc, query);
    }
};

/// Original rows borrowed from an owner-held read-only mapping or `BlockReader`.
/// Unlike Reader this view has no slice-only constructor: its backing is derived
/// from a real `MappedFile` or `BlockReader` owner once.
pub const ImmutableReader = struct {
    const Image = opaque {};
    const Backing = union(enum) {
        slice: struct { ptr: *const Image, len: usize },
        file: io_codec.PagedFile,
    };
    backing: Backing,
    num_docs: u32,
    num_fields: u16,
    has_receipt: bool = false,
    crc32: u32 = 0,

    pub fn init(owner: anytype, source: Reader) Error!ImmutableReader {
        const OwnerT = @TypeOf(owner);
        if (OwnerT == *const directory.MappedFile or OwnerT == *directory.MappedFile) {
            const src_slice = source.source.sliceOrNull() orelse return error.CorruptFile;
            const bytes = owner.bytes();
            const base = @intFromPtr(bytes.ptr);
            const start = @intFromPtr(src_slice.ptr);
            if (start < base or start - base > bytes.len or src_slice.len > bytes.len - (start - base)) return error.CorruptFile;
            return .{ .backing = .{ .slice = .{ .ptr = @ptrCast(src_slice.ptr), .len = src_slice.len } }, .num_docs = source.num_docs, .num_fields = source.num_fields, .has_receipt = source.has_receipt, .crc32 = source.crc32 };
        }
        if (OwnerT == *const directory.BlockReader or OwnerT == *directory.BlockReader) {
            switch (owner.backing) {
                .empty, .mapped => {
                    const src_slice = source.source.sliceOrNull() orelse return error.CorruptFile;
                    const bytes = owner.slice() orelse return error.CorruptFile;
                    const base = @intFromPtr(bytes.ptr);
                    const start = @intFromPtr(src_slice.ptr);
                    if (start < base or start - base > bytes.len or src_slice.len > bytes.len - (start - base)) return error.CorruptFile;
                    return .{ .backing = .{ .slice = .{ .ptr = @ptrCast(src_slice.ptr), .len = src_slice.len } }, .num_docs = source.num_docs, .num_fields = source.num_fields, .has_receipt = source.has_receipt, .crc32 = source.crc32 };
                },
                .file => |of| {
                    const pf = switch (source.source) {
                        .file => |f| f,
                        .slice => return error.CorruptFile,
                    };
                    if (pf.file.handle != of.file.handle or pf.base > of.size or pf.size > of.size - pf.base) return error.CorruptFile;
                    return .{ .backing = .{ .file = pf }, .num_docs = source.num_docs, .num_fields = source.num_fields, .has_receipt = source.has_receipt, .crc32 = source.crc32 };
                },
            }
        }
        @compileError("ImmutableReader.init requires *const MappedFile or *const BlockReader");
    }

    pub inline fn isSlice(self: ImmutableReader) bool {
        return self.backing == .slice;
    }

    /// Downgrading to checked borrowing is safe; no inverse slice-only upgrade
    /// exists. Used by original-value copying, not by the scoring hot loop.
    pub inline fn reader(self: ImmutableReader) Reader {
        const src: io_codec.ByteSource = switch (self.backing) {
            .slice => |s| .{ .slice = @as([*]const u8, @ptrCast(s.ptr))[0..s.len] },
            .file => |pf| .{ .file = pf },
        };
        return .{ .source = src, .num_docs = self.num_docs, .num_fields = self.num_fields, .has_receipt = self.has_receipt, .crc32 = self.crc32 };
    }
    pub inline fn field(self: ImmutableReader, fid: u16) ?Reader.Field {
        return self.reader().field(fid);
    }
    pub inline fn rowBytes(self: ImmutableReader, f: Reader.Field, doc: u32) []const u8 {
        return self.reader().rowBytes(f, doc);
    }
    pub inline fn readRowBytes(self: ImmutableReader, f: Reader.Field, doc: u32, buf: []u8) Error![]const u8 {
        return self.reader().readRowBytes(f, doc, buf);
    }
    pub inline fn trySquaredNorm(self: ImmutableReader, f: Reader.Field, doc: u32) Error!f64 {
        return self.reader().trySquaredNorm(f, doc);
    }
    pub inline fn squaredNorm(self: ImmutableReader, f: Reader.Field, doc: u32) f64 {
        return self.reader().squaredNorm(f, doc);
    }

    /// Bind originals and query for one synchronous scoring loop. The mapping
    /// owner and borrowed query must outlive the result. Resolve the field here
    /// so a descriptor from another image cannot supply its row range.
    pub fn prepare(self: ImmutableReader, fid: u16, values: []const f32) !PreparedScorer {
        const f = self.field(fid) orelse return error.CorruptFile;
        // The validated field owns both the metric and row format. Bind them
        // together once, rather than rediscovering them for each selected doc.
        return switch (f.datatype) {
            inline else => |datatype| switch (f.metric) {
                inline else => |metric| @unionInit(PreparedScorer, @tagName(metric) ++ "_" ++ @tagName(datatype), try self.prepareResolvedAs(metric, datatype, f, values)),
            },
        };
    }

    /// The caller has already selected the field's concrete representation.
    /// Resolve the descriptor from this owner and recheck that selection before
    /// returning a concrete scorer without a runtime tag in the hot loop.
    pub fn prepareAs(self: ImmutableReader, comptime metric: Metric, comptime datatype: Datatype, fid: u16, values: []const f32) !PreparedRows(metric, datatype) {
        const f = self.field(fid) orelse return error.CorruptFile;
        return self.prepareResolvedAs(metric, datatype, f, values);
    }

    fn prepareResolvedAs(self: ImmutableReader, comptime metric: Metric, comptime datatype: Datatype, f: Reader.Field, values: []const f32) !PreparedRows(metric, datatype) {
        if (f.metric != metric or f.datatype != datatype) return error.CorruptFile;
        const query = try PreparedQuery.init(values, f.dimensions, metric);
        const raw8_norm: f64 = if (datatype == .uint8 and metric == .cosine) try storedSquaredNormU8(values) else 0;
        const length = std.math.mul(u64, self.num_docs, f.stride) catch return error.CorruptFile;
        const rows_backing: PreparedRows(metric, datatype).RowsBacking = switch (self.backing) {
            .slice => |s| blk: {
                const start_u = std.math.cast(usize, f.start) orelse return error.CorruptFile;
                const len_u = std.math.cast(usize, length) orelse return error.CorruptFile;
                if (start_u > s.len or len_u > s.len - start_u) return error.CorruptFile;
                const rows = @as([*]const u8, @ptrCast(s.ptr))[start_u .. start_u + len_u];
                break :blk .{ .slice = .{ .ptr = @ptrCast(rows.ptr), .len = rows.len } };
            },
            .file => |pf| blk: {
                if (f.start > pf.size or length > pf.size - f.start) return error.CorruptFile;
                const next_base = std.math.add(u64, pf.base, f.start) catch return error.CorruptFile;
                break :blk .{ .file = .{ .io = pf.io, .file = pf.file, .base = next_base, .size = length } };
            },
        };
        return .{
            .rows = rows_backing,
            .dimensions = f.dimensions,
            .num_docs = self.num_docs,
            .values = query.values.ptr,
            .squared_norm = query.squared_norm,
            .raw8_squared_norm = raw8_norm,
        };
    }
};

/// Request-local borrowing from ImmutableReader.prepare, not a slice-to-trusted
/// upgrade. Const fields do not enforce the owner's mapped-image invariant.
/// Quantized navigation descriptors are deliberately absent from exact scoring.
pub const PreparedScorer = union(enum) {
    cosine_float32: PreparedRows(.cosine, .float32),
    dot_float32: PreparedRows(.dot, .float32),
    l2_float32: PreparedRows(.l2, .float32),
    manhattan_float32: PreparedRows(.manhattan, .float32),
    cosine_float16: PreparedRows(.cosine, .float16),
    dot_float16: PreparedRows(.dot, .float16),
    l2_float16: PreparedRows(.l2, .float16),
    manhattan_float16: PreparedRows(.manhattan, .float16),
    cosine_uint8: PreparedRows(.cosine, .uint8),
    dot_uint8: PreparedRows(.dot, .uint8),
    l2_uint8: PreparedRows(.l2, .uint8),
    manhattan_uint8: PreparedRows(.manhattan, .uint8),

    /// Exact preparation is the sole validator and norm owner. Quantized navigation
    /// borrows this raw-norm view (`squared_norm == ||values||^2`) without revalidating.
    pub fn queryView(self: *const PreparedScorer) PreparedQuery {
        return switch (self.*) {
            inline else => |*rows| .{ .values = rows.values[0..rows.dimensions], .metric = @TypeOf(rows.*).prepared_metric, .squared_norm = rows.squared_norm },
        };
    }

    /// Navigation view aligned with original-row scoring (`raw8_squared_norm` on
    /// `.cosine_uint8`, raw `squared_norm` otherwise).
    pub fn originalQueryView(self: *const PreparedScorer) PreparedQuery {
        return switch (self.*) {
            .cosine_uint8 => |*rows| .{ .values = rows.values[0..rows.dimensions], .metric = .cosine, .squared_norm = rows.raw8_squared_norm },
            inline else => |*rows| .{ .values = rows.values[0..rows.dimensions], .metric = @TypeOf(rows.*).prepared_metric, .squared_norm = rows.squared_norm },
        };
    }

    /// Single-row consumers retain the same checked dispatch. A collection
    /// loop may borrow the active payload once for its whole synchronous scan.
    pub fn score(self: *const PreparedScorer, doc: u32) !f32 {
        return switch (self.*) {
            inline else => |*rows| rows.score(doc),
        };
    }
};

pub fn PreparedRows(comptime metric: Metric, comptime datatype: Datatype) type {
    return struct {
        pub const prepared_metric = metric;
        pub const RowsBacking = union(enum) {
            slice: struct { ptr: *const ImmutableReader.Image, len: usize },
            file: io_codec.PagedFile,
        };
        rows: RowsBacking,
        dimensions: u16,
        num_docs: u32,
        values: [*]const f32,
        squared_norm: f64,
        raw8_squared_norm: f64 = 0,

        /// Only metric/layout are established by prepare. A doc supplied by a
        /// generic eligibility or ANN caller still needs bounds and presence.
        pub inline fn score(self: *const @This(), doc: u32) !f32 {
            const result = try self.scoreWide(doc);
            const score_f32: f32 = @floatCast(result);
            if (!std.math.isFinite(score_f32)) return error.InvalidVector;
            return score_f32;
        }
        pub inline fn prefetch(self: *const @This(), doc: u32) void {
            if (doc >= self.num_docs) return;
            switch (self.rows) {
                .slice => |s| {
                    const stride = self.resolvedStride();
                    const base = @as([*]const u8, @ptrCast(s.ptr)) + @as(usize, doc) * stride;
                    @prefetch(base, .{ .rw = .read, .locality = 1, .cache = .data });
                    if (stride > 128) @prefetch(base + 128, .{ .rw = .read, .locality = 1, .cache = .data });
                    if (stride > 256) @prefetch(base + 256, .{ .rw = .read, .locality = 1, .cache = .data });
                    if (stride > 384) @prefetch(base + 384, .{ .rw = .read, .locality = 1, .cache = .data });
                },
                .file => {},
            }
        }

        pub inline fn scoreWide(self: *const @This(), doc: u32) !f64 {
            if (doc >= self.num_docs) return error.InvalidVector;
            const stride = self.resolvedStride();
            switch (self.rows) {
                .slice => |s| {
                    const bytes = @as([*]const u8, @ptrCast(s.ptr))[0..s.len];
                    const row = bytes[@as(usize, doc) * stride ..][0..stride];
                    return self.scoreResolvedRow(false, row);
                },
                .file => |pf| {
                    var row_buf: [max_row_bytes]u8 = undefined;
                    pf.readExact(@as(u64, doc) * stride, row_buf[0..stride]) catch return error.CorruptFile;
                    return self.scoreResolvedRow(false, row_buf[0..stride]);
                },
            }
        }

        pub inline fn maxRangeWide(self: *const @This(), first: u32, count: u32, guard: anytype) !f64 {
            return self.maxRangeWideImpl(false, first, count, guard);
        }

        /// The shared multi-row dictionary validated this range and every row's
        /// presence while opening its immutable image. The caller must retain
        /// that dictionary and owner for the whole synchronous scoring span.
        pub inline fn maxValidatedRangeWide(self: *const @This(), first: u32, count: u32, guard: anytype) !f64 {
            return self.maxRangeWideImpl(true, first, count, guard);
        }

        /// Score all query rows against one document's token range `[first, first + count)`.
        /// Single unified path for BOTH `.slice` (mmap) and `.file` (paged / `on_disk` / encrypted):
        /// - For `.float32` / `.float16` on `.dot` / `.cosine` with `2..256` query rows, runs
        ///   register-tiled `dotTileFloat` SIMD (4×4 on aarch64, 4×2 on x86_64) in one pass
        ///   over document tokens with precomputed per-row inverse norms (`D` sqrts instead of
        ///   `Q * D`), falling back to canonical `f64` on any non-finite tile and to exact
        ///   per-pair guarding whenever remaining work/distance budget is tighter than `Q * D`.
        /// - For other metrics/datatypes on `.file`, reads each token chunk once per pass.
        pub fn sumMaxRangeWide(comptime validated: bool, query_rows: []const @This(), first: u32, count: u32, guard: anytype) !f64 {
            const q_len = query_rows.len;
            if (q_len == 0) return 0;
            const first_qr = &query_rows[0];
            if (!validated and (count == 0 or first >= first_qr.num_docs or count > first_qr.num_docs - first)) return error.InvalidVector;
            if (q_len == 1 or q_len > 256) {
                var sum: f64 = 0;
                for (query_rows) |*qr| sum += try qr.maxRangeWideImpl(validated, first, count, guard);
                return sum;
            }
            const stride = first_qr.resolvedStride();
            const use_tiled = comptime (metric == .dot or metric == .cosine) and (datatype == .float32 or datatype == .float16);
            if (use_tiled) {
                const pairs = std.math.mul(usize, q_len, count) catch 0;
                const batch_charged = if (pairs != 0 and @hasDecl(@TypeOf(guard.*), "tryChargeBatch"))
                    guard.tryChargeBatch(pairs)
                else
                    false;
                if (batch_charged) {
                    var bests: [256]f64 = undefined;
                    var q_ptrs: [256][*]const f32 = undefined;
                    var inv_q_norms: [256]f64 = undefined;
                    for (query_rows, 0..) |*qr, q_idx| {
                        bests[q_idx] = -std.math.inf(f64);
                        q_ptrs[q_idx] = qr.values;
                        if (metric == .cosine) {
                            if (!std.math.isFinite(qr.squared_norm) or !(qr.squared_norm > 0)) return error.InvalidVector;
                            inv_q_norms[q_idx] = 1.0 / @sqrt(qr.squared_norm);
                        }
                    }
                    const dims: usize = first_qr.dimensions;
                    switch (first_qr.rows) {
                        .slice => |s| {
                            const bytes = @as([*]const u8, @ptrCast(s.ptr))[0..s.len];
                            const block = bytes[@as(usize, first) * stride ..][0 .. @as(usize, count) * stride];
                            try scoreTiledBlock(validated, block, count, dims, stride, query_rows, q_ptrs[0..q_len], inv_q_norms[0..q_len], bests[0..q_len]);
                        },
                        .file => |pf| {
                            var chunk_buf: [2 * max_row_bytes]u8 = undefined;
                            const batch_cap: usize = @max(@as(usize, 1), chunk_buf.len / stride);
                            var done: usize = 0;
                            while (done < count) {
                                const batch: usize = @min(batch_cap, @as(usize, count) - done);
                                const byte_len = batch * stride;
                                pf.readExact(@as(u64, first + @as(u32, @intCast(done))) * stride, chunk_buf[0..byte_len]) catch return error.CorruptFile;
                                try scoreTiledBlock(validated, chunk_buf[0..byte_len], batch, dims, stride, query_rows, q_ptrs[0..q_len], inv_q_norms[0..q_len], bests[0..q_len]);
                                done += batch;
                            }
                        },
                    }
                    var sum: f64 = 0;
                    for (bests[0..q_len]) |b| {
                        sum += if (metric == .cosine) (1.0 + std.math.clamp(b, -1.0, 1.0)) / 2.0 else b;
                    }
                    return sum;
                }
            }

            if (first_qr.rows == .slice) {
                var sum: f64 = 0;
                for (query_rows) |*qr| sum += try qr.maxRangeWideImpl(validated, first, count, guard);
                return sum;
            }
            const pf = first_qr.rows.file;
            var bests: [256]f64 = undefined;
            for (bests[0..q_len]) |*b| b.* = -std.math.inf(f64);

            var chunk_buf: [2 * max_row_bytes]u8 = undefined;
            const batch_cap: usize = @max(@as(usize, 1), chunk_buf.len / stride);
            var done: usize = 0;
            while (done < count) {
                const batch: usize = @min(batch_cap, @as(usize, count) - done);
                pf.readExact(@as(u64, first + @as(u32, @intCast(done))) * stride, chunk_buf[0 .. batch * stride]) catch return error.CorruptFile;
                for (query_rows, 0..) |*qr, q_idx| {
                    var best = bests[q_idx];
                    for (0..batch) |i| {
                        try guard.beforeScore();
                        best = @max(best, try qr.scoreResolvedRow(validated, chunk_buf[i * stride ..][0..stride]));
                    }
                    bests[q_idx] = best;
                }
                done += batch;
            }

            var sum: f64 = 0;
            for (bests[0..q_len]) |b| sum += b;
            return sum;
        }

        fn scoreTiledBlock(
            comptime validated: bool,
            block: []const u8,
            num_rows: usize,
            dims: usize,
            stride: usize,
            query_rows: []const @This(),
            q_ptrs: []const [*]const f32,
            inv_q_norms: []const f64,
            bests: []f64,
        ) !void {
            const builtin = @import("builtin");
            const doc_tile: usize = if (builtin.cpu.arch == .aarch64) 4 else 2;
            var d_idx: usize = 0;
            while (num_rows - d_idx >= doc_tile) : (d_idx += doc_tile) {
                try scoreTiledDocs(validated, doc_tile, block[d_idx * stride ..][0 .. doc_tile * stride], dims, stride, query_rows, q_ptrs, inv_q_norms, bests);
            }
            while (d_idx < num_rows) : (d_idx += 1) {
                try scoreTiledDocs(validated, 1, block[d_idx * stride ..][0..stride], dims, stride, query_rows, q_ptrs, inv_q_norms, bests);
            }
        }

        inline fn scoreTiledDocs(
            comptime validated: bool,
            comptime D: usize,
            rows_bytes: []const u8,
            dims: usize,
            stride: usize,
            query_rows: []const @This(),
            q_ptrs: []const [*]const f32,
            inv_q_norms: []const f64,
            bests: []f64,
        ) !void {
            const FloatT = if (datatype == .float32) f32 else f16;
            const comp_bytes = dims * componentBytes(datatype);
            var doc_comps: [D][]const u8 = undefined;
            var inv_d_norms: [D]f64 = undefined;
            inline for (0..D) |r| {
                const row = rows_bytes[r * stride ..][0..stride];
                if (validated) std.debug.assert(row[0] == 1) else if (row[0] != 1) return error.InvalidVector;
                doc_comps[r] = row[1..][0..comp_bytes];
                if (metric == .cosine) {
                    const d_norm: f64 = @bitCast(formats.getU64(row[1..], comp_bytes));
                    if (!std.math.isFinite(d_norm) or d_norm < 0) return error.CorruptFile;
                    if (d_norm == 0) return error.InvalidVector;
                    inv_d_norms[r] = 1.0 / @sqrt(d_norm);
                }
            }
            const q_len = q_ptrs.len;
            var q_idx: usize = 0;
            while (q_len - q_idx >= 4) : (q_idx += 4) {
                const qs = [4][*]const f32{ q_ptrs[q_idx], q_ptrs[q_idx + 1], q_ptrs[q_idx + 2], q_ptrs[q_idx + 3] };
                const dots = kernel.dotTileFloat(FloatT, 4, D, dims, doc_comps, qs);
                inline for (0..D) |r| {
                    const idn: f64 = if (metric == .cosine) inv_d_norms[r] else 0;
                    inline for (0..4) |q| {
                        const iqn: f64 = if (metric == .cosine) inv_q_norms[q_idx + q] else 0;
                        const val = try resolveTiledValue(FloatT, doc_comps[r], query_rows[q_idx + q].values[0..dims], dots[r][q], idn, iqn);
                        bests[q_idx + q] = @max(bests[q_idx + q], val);
                    }
                }
            }
            while (q_idx < q_len) : (q_idx += 1) {
                const qs = [1][*]const f32{q_ptrs[q_idx]};
                const dots = kernel.dotTileFloat(FloatT, 1, D, dims, doc_comps, qs);
                const iqn: f64 = if (metric == .cosine) inv_q_norms[q_idx] else 0;
                inline for (0..D) |r| {
                    const idn: f64 = if (metric == .cosine) inv_d_norms[r] else 0;
                    const val = try resolveTiledValue(FloatT, doc_comps[r], query_rows[q_idx].values[0..dims], dots[r][0], idn, iqn);
                    bests[q_idx] = @max(bests[q_idx], val);
                }
            }
        }

        inline fn resolveTiledValue(
            comptime FloatT: type,
            doc_comp: []const u8,
            q_values: []const f32,
            dot_f32: f32,
            inv_d_norm: f64,
            inv_q_norm: f64,
        ) !f64 {
            const needs_fallback = !std.math.isFinite(dot_f32) or
                (metric == .cosine and dot_f32 == 0 and (inv_d_norm > 1e15 or inv_q_norm > 1e15));
            const dot_f64: f64 = if (!needs_fallback)
                @as(f64, dot_f32)
            else fallback: {
                const sums = if (FloatT == f32)
                    kernel.raw(metric, true, doc_comp, q_values)
                else
                    kernel.raw16(metric, true, doc_comp, q_values);
                if (!sums.finite or !std.math.isFinite(sums.dot)) return error.CorruptFile;
                break :fallback sums.dot;
            };
            return if (metric == .cosine) dot_f64 * inv_d_norm * inv_q_norm else dot_f64;
        }

        inline fn maxRangeWideImpl(self: *const @This(), comptime validated: bool, first: u32, count: u32, guard: anytype) !f64 {
            if (!validated and (count == 0 or first >= self.num_docs or count > self.num_docs - first)) return error.InvalidVector;
            const stride = self.resolvedStride();
            switch (self.rows) {
                .slice => |s| {
                    const bytes = @as([*]const u8, @ptrCast(s.ptr))[0..s.len];
                    var start = @as(usize, first) * stride;
                    var best = -std.math.inf(f64);
                    for (0..count) |_| {
                        try guard.beforeScore();
                        const row = bytes[start..][0..stride];
                        best = @max(best, try self.scoreResolvedRow(validated, row));
                        start += stride;
                    }
                    return best;
                },
                .file => |pf| {
                    var chunk_buf: [2 * max_row_bytes]u8 = undefined;
                    const batch_cap = @max(@as(usize, 1), chunk_buf.len / stride);
                    var best = -std.math.inf(f64);
                    var done: usize = 0;
                    while (done < count) {
                        const batch: usize = @min(batch_cap, @as(usize, count) - done);
                        pf.readExact(@as(u64, first + @as(u32, @intCast(done))) * stride, chunk_buf[0 .. batch * stride]) catch return error.CorruptFile;
                        for (0..batch) |i| {
                            try guard.beforeScore();
                            best = @max(best, try self.scoreResolvedRow(validated, chunk_buf[i * stride ..][0..stride]));
                        }
                        done += batch;
                    }
                    return best;
                },
            }
        }

        inline fn resolvedStride(self: *const @This()) usize {
            return rowStride(self.dimensions, metric, datatype);
        }

        inline fn scoreResolvedRow(self: *const @This(), comptime presence_validated: bool, row: []const u8) !f64 {
            if (presence_validated) std.debug.assert(row[0] == 1) else if (row[0] != 1) return error.InvalidVector;
            // prepare validated this same dimension against the query length.
            // Derive both slices from that fact instead of storing independent
            // lengths whose relationship must be checked again in the kernel.
            const component_bytes = @as(usize, self.dimensions) * componentBytes(datatype);
            const components = row[1..][0..component_bytes];
            const values = self.values[0..self.dimensions];
            const sums = switch (datatype) {
                .float32 => kernel.raw(metric, false, components, values),
                .float16 => kernel.raw16(metric, false, components, values),
                .uint8 => kernel.raw8(metric, components, values),
            };
            if (!sums.finite) return error.CorruptFile;
            return switch (metric) {
                .dot => sums.dot,
                .l2 => 1 / (1 + sums.squared_distance),
                .manhattan => 1 / (1 + sums.absolute_distance),
                .cosine => cosine: {
                    const norm: f64 = @bitCast(formats.getU64(row[1..], components.len));
                    const q_norm = if (datatype == .uint8) self.raw8_squared_norm else self.squared_norm;
                    if (norm == 0 or q_norm == 0) return error.InvalidVector;
                    break :cosine (1 + std.math.clamp(sums.dot / @sqrt(norm * q_norm), -1, 1)) / 2;
                },
            };
        }
    };
}

fn storedSquaredNormU8(values: []const f32) Error!f64 {
    var norm: kernel.SquaredNorm = .{};
    for (values) |v| norm.add(try storedValue(.uint8, v));
    if (norm.value == 0) return error.InvalidVector;
    return norm.value;
}

fn scoreOriginal(source: anytype, f: Reader.Field, doc: u32, query: PreparedQuery) !f32 {
    if (doc >= source.num_docs or query.values.len != f.dimensions or query.metric != f.metric) return error.InvalidVector;
    var resolved_query = query;
    if (f.datatype == .uint8 and f.metric == .cosine) resolved_query.squared_norm = try storedSquaredNormU8(query.values);
    const checked = @TypeOf(source) == Reader;
    const reader_view: Reader = if (checked) source else source.reader();
    const pos = f.start + @as(u64, doc) * f.stride;
    const comp_len = @as(usize, f.dimensions) * componentBytes(f.datatype);
    const length = comp_len + @as(usize, if (!checked and f.metric == .cosine) 8 else 0);
    switch (reader_view.source) {
        .slice => |bytes| {
            const p: usize = @intCast(pos);
            if (bytes[p] != 1) return error.InvalidVector;
            return scoreRow(checked, f.datatype, bytes[p + 1 ..][0..length], &resolved_query);
        },
        .file => |pf| {
            var row_buf: [max_row_bytes]u8 = undefined;
            pf.readExact(pos, row_buf[0 .. 1 + length]) catch return error.CorruptFile;
            if (row_buf[0] != 1) return error.InvalidVector;
            return scoreRow(checked, f.datatype, row_buf[1..][0..length], &resolved_query);
        },
    }
}

/// One arithmetic/error policy for checked bytes and owner-bound originals.
/// Immutable rows include their persisted norm suffix; checked rows recompute
/// the canonical norm because their borrowed image may have mutable aliases.
inline fn scoreRow(comptime checked: bool, datatype: Datatype, row: []const u8, query: *const PreparedQuery) !f32 {
    return switch (datatype) {
        inline else => |resolved| switch (query.metric) {
            inline else => |metric| scoreRowMetric(checked, metric, resolved, row, query.values.len * componentBytes(resolved), query.values, query.squared_norm),
        },
    };
}

inline fn scoreRowMetric(comptime checked: bool, comptime metric: Metric, comptime datatype: Datatype, row: []const u8, component_bytes: usize, values: []const f32, squared_norm: f64) !f32 {
    const components = row[0..component_bytes];
    const sums = switch (datatype) {
        .float32 => kernel.raw(metric, checked, components, values),
        .float16 => kernel.raw16(metric, checked, components, values),
        .uint8 => kernel.raw8(metric, components, values),
    };
    if (!sums.finite) return error.CorruptFile;
    const result = switch (metric) {
        .dot => sums.dot,
        .l2 => 1 / (1 + sums.squared_distance),
        .manhattan => 1 / (1 + sums.absolute_distance),
        .cosine => cosine: {
            const norm: f64 = if (checked) sums.squared_norm else @bitCast(formats.getU64(row, components.len));
            if (norm == 0 or squared_norm == 0) return error.InvalidVector;
            break :cosine (1 + std.math.clamp(sums.dot / @sqrt(norm * squared_norm), -1, 1)) / 2;
        },
    };
    const score_f32: f32 = @floatCast(result);
    if (!std.math.isFinite(score_f32)) return error.InvalidVector;
    return score_f32;
}

test "vector codec checks integrity, dimensions and metrics" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try write(&out, gpa, 2, &.{.{ .field_id = 0, .dimensions = 2, .metric = .cosine, .values = &.{ 1, 0, 0, 1 }, .present = &.{ true, true } }});
    const r = try Reader.init(out.items);
    const f = r.field(0).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1), try r.score(f, 0, &.{ 1, 0 }), 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), try r.score(f, 1, &.{ 1, 0 }), 0.00001);
    out.items[16] ^= 1;
    try std.testing.expectError(error.CorruptFile, Reader.init(out.items));
    try std.testing.expectError(error.InvalidVector, validate(&.{ 0, 0 }, 2, .cosine));
    try std.testing.expectError(error.InvalidVector, validate(&.{std.math.nan(f32)}, 1, .dot));
}

fn testOneColumnLength(num_docs: u32, dimensions: u16, metric: Metric, datatype: Datatype) u64 {
    return 22 + @as(u64, num_docs) * rowStride(dimensions, metric, datatype);
}

test "float16 vector rows round once, score stored values, and reduce storage" {
    const a = std.testing.allocator;
    const values = [_]f32{ 0.1, 0.3333, -0.2, 0.7 };
    const present = [_]bool{ true, true };
    var compact: std.ArrayList(u8) = .empty;
    defer compact.deinit(a);
    try write(&compact, a, present.len, &.{.{
        .field_id = 3,
        .dimensions = 2,
        .metric = .dot,
        .datatype = .float16,
        .values = &values,
        .present = &present,
    }});
    try std.testing.expectEqual(testOneColumnLength(present.len, 2, .dot, .float16), @as(u64, compact.items.len));
    try std.testing.expectEqual(@as(u64, 8), testOneColumnLength(present.len, 2, .dot, .float32) - compact.items.len);

    const reader = try Reader.init(compact.items);
    const field = reader.field(3).?;
    try std.testing.expectEqual(Datatype.float16, field.datatype);
    var rounded: [values.len]f32 = undefined;
    for (values, &rounded) |value, *stored| stored.* = try storedValue(.float16, value);
    for (rounded, 0..) |value, i| try std.testing.expectEqual(value, reader.value(field, @intCast(i / 2), i % 2));
    const query = [_]f32{ 2, -1 };
    try std.testing.expectEqual(try referenceScore(.dot, rounded[0..2], &query), try reader.score(field, 0, &query));
    try std.testing.expectEqual(try referenceScore(.dot, rounded[2..4], &query), try reader.score(field, 1, &query));

    var invalid: std.ArrayList(u8) = .empty;
    defer invalid.deinit(a);
    try std.testing.expectError(error.InvalidVector, write(&invalid, a, 1, &.{.{ .field_id = 0, .dimensions = 1, .metric = .dot, .datatype = .float16, .values = &.{std.math.floatMax(f32)}, .present = &.{true} }}));
    try std.testing.expectError(error.InvalidVector, write(&invalid, a, 1, &.{.{ .field_id = 0, .dimensions = 1, .metric = .cosine, .datatype = .float16, .values = &.{std.math.floatMin(f32)}, .present = &.{true} }}));
}

test "uint8 vector rows truncate saturate score and use one byte per component" {
    const a = std.testing.allocator;
    const values = [_]f32{ -10, 1.9, 254.9, 300 };
    const present = [_]bool{ true, true };
    var compact: std.ArrayList(u8) = .empty;
    defer compact.deinit(a);
    try write(&compact, a, present.len, &.{.{
        .field_id = 4,
        .dimensions = 2,
        .metric = .manhattan,
        .datatype = .uint8,
        .values = &values,
        .present = &present,
    }});
    try std.testing.expectEqual(testOneColumnLength(present.len, 2, .manhattan, .uint8), @as(u64, compact.items.len));
    try std.testing.expectEqual(@as(u64, 12), testOneColumnLength(present.len, 2, .manhattan, .float32) - compact.items.len);
    const reader = try Reader.init(compact.items);
    const field = reader.field(4).?;
    try std.testing.expectEqual(Datatype.uint8, field.datatype);
    const expected = [_]f32{ 0, 1, 254, 255 };
    for (expected, 0..) |value, i| try std.testing.expectEqual(value, reader.value(field, @intCast(i / 2), i % 2));
    try std.testing.expectEqual(@as(f32, 1.0 / 510.0), try reader.score(field, 1, &.{ 0, 0 }));

    var invalid: std.ArrayList(u8) = .empty;
    defer invalid.deinit(a);
    try std.testing.expectError(error.InvalidVector, write(&invalid, a, 1, &.{.{ .field_id = 0, .dimensions = 1, .metric = .cosine, .datatype = .uint8, .values = &.{0.9}, .present = &.{true} }}));
}

test "vector canonical norm suffix preserves mixed fields and streamed source rows" {
    const a = std.testing.allocator;
    const values = [_]f32{ 0x1p27, 1, 1, 1, 1, 0, 0, 0, 0, 0 };
    const present = [_]bool{ true, false };
    const columns = [_]Column{
        .{ .field_id = 0, .dimensions = 5, .metric = .cosine, .values = &values, .present = &present },
        .{ .field_id = 1, .dimensions = 5, .metric = .dot, .values = &values, .present = &present },
        .{ .field_id = 2, .dimensions = 5, .metric = .l2, .values = &values, .present = &present },
    };
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(a);
    try write(&expected, a, present.len, &columns);
    const reader = try Reader.init(expected.items);
    const cosine = reader.field(0).?;
    // Each small square rounds away in dimension order; lane reduction differs.
    try std.testing.expectEqual(@as(f64, 0x1p54), reader.squaredNorm(cosine, 0));
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(reader.squaredNorm(cosine, 1))));
    try std.testing.expectEqual(@as(usize, 29), cosine.stride);
    for (columns[1..]) |column| try std.testing.expectEqual(@as(usize, 21), reader.field(column.field_id).?.stride);
    var length: u64 = 16;
    for (columns) |column| length += testOneColumnLength(present.len, column.dimensions, column.metric, column.datatype) - 16;
    try std.testing.expectEqual(length, @as(u64, expected.items.len));
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(a);
    var list = formats.ListSink{ .list = &actual, .gpa = a };
    var sink = list.sink();
    var stream = try StreamWriter.init(&sink, present.len, columns.len);
    for (columns) |column| {
        const rf = reader.field(column.field_id).?;
        try stream.startField(column.field_id, column.dimensions, column.metric, column.datatype);
        try stream.copyRow(reader, rf, 0);
        try stream.copyRow(reader, rf, 1);
    }
    try stream.finish();
    try std.testing.expectEqualSlices(u8, expected.items, actual.items);
}

test "vector norm metadata rejects valid checksum corruption and previous magic" {
    const a = std.testing.allocator;
    const values = [_]f32{ 3, 4, std.math.nan(f32), std.math.inf(f32) };
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try write(&image, a, 2, &.{.{ .field_id = 0, .dimensions = 2, .metric = .cosine, .values = &values, .present = &.{ true, false } }});
    const reader = try Reader.init(image.items);
    const field = reader.field(0).?;
    for (values, 0..) |value, dimension| try std.testing.expectEqual(@as(u32, @bitCast(value)), @as(u32, @bitCast(reader.value(field, @intCast(dimension / 2), dimension % 2))));
    const clean = try a.dupe(u8, image.items);
    defer a.free(clean);
    const norm_offset = field.start + 1 + @as(usize, field.dimensions) * 4;
    for ([_]f64{ 0, -0.0, -25, 24, std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |invalid| {
        @memcpy(image.items, clean);
        std.mem.writeInt(u64, image.items[norm_offset..][0..8], @bitCast(invalid), .little);
        std.mem.writeInt(u32, image.items[image.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(image.items[0 .. image.items.len - 4]), .little);
        try std.testing.expectError(error.CorruptFile, Reader.init(image.items));
    }
    for ([_]u64{ 1, @bitCast(@as(f64, -0.0)), @bitCast(@as(f64, 25)) }) |invalid| {
        @memcpy(image.items, clean);
        std.mem.writeInt(u64, image.items[norm_offset + field.stride ..][0..8], invalid, .little);
        std.mem.writeInt(u32, image.items[image.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(image.items[0 .. image.items.len - 4]), .little);
        try std.testing.expectError(error.CorruptFile, Reader.init(image.items));
    }
    @memcpy(image.items, clean);
    std.mem.writeInt(u32, image.items[0..4], 0x57564543, .little);
    std.mem.writeInt(u32, image.items[image.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(image.items[0 .. image.items.len - 4]), .little);
    try std.testing.expectError(error.CorruptFile, Reader.init(image.items));
}

test "stream vector rows match codec and reject semantic corruption with valid checksum" {
    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    try write(&source, gpa, 3, &.{.{ .field_id = 2, .dimensions = 2, .metric = .cosine, .values = &.{ 1, 0, 0, 0, 0, 1 }, .present = &.{ true, false, true } }});
    const reader = try Reader.init(source.items);
    const field = reader.field(2).?;
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(gpa);
    var list_sink = formats.ListSink{ .list = &actual, .gpa = gpa };
    var sink = list_sink.sink();
    var stream = try StreamWriter.init(&sink, 2, 1);
    try stream.startField(2, 2, .cosine, .float32);
    try stream.copyRow(reader, field, 0);
    try std.testing.expectError(error.InvalidVector, stream.finish());
    try stream.copyRow(reader, field, 2);
    try stream.finish();
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(gpa);
    try write(&expected, gpa, 2, &.{.{ .field_id = 2, .dimensions = 2, .metric = .cosine, .values = &.{ 1, 0, 0, 1 }, .present = &.{ true, true } }});
    try std.testing.expectEqualSlices(u8, expected.items, actual.items);
    for (0..actual.items.len) |end| try std.testing.expectError(error.CorruptFile, Reader.init(actual.items[0..end]));
    const clean = try gpa.dupe(u8, actual.items);
    defer gpa.free(clean);
    for (0..3) |mode| {
        @memcpy(actual.items, clean);
        switch (mode) {
            0 => actual.items[17] = 2,
            1 => std.mem.writeInt(u32, actual.items[18..22], @bitCast(std.math.nan(f32)), .little),
            else => @memset(actual.items[18..26], 0),
        }
        std.mem.writeInt(u32, actual.items[actual.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(actual.items[0 .. actual.items.len - 4]), .little);
        try std.testing.expectError(error.CorruptFile, Reader.init(actual.items));
    }
}

test "vector writer rejects unreadable metadata before output mutation" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for ([_]u16{ 0, 4097 }) |dimensions| {
        try std.testing.expectError(error.InvalidVector, write(&out, a, 0, &.{.{ .field_id = 0, .dimensions = dimensions, .metric = .dot, .values = &.{}, .present = &.{} }}));
        try std.testing.expectEqual(@as(usize, 0), out.items.len);
    }
    const col = Column{ .field_id = 1, .dimensions = 1, .metric = .dot, .values = &.{}, .present = &.{} };
    try std.testing.expectError(error.InvalidVector, write(&out, a, 0, &.{ col, col }));
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try std.testing.expectError(error.InvalidVector, write(&out, a, 1, &.{.{ .field_id = 0, .dimensions = 1, .metric = .dot, .values = &.{std.math.nan(f32)}, .present = &.{true} }}));
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try write(&out, a, 0, &.{col});
    _ = try Reader.init(out.items);
}

/// Independent scalar oracle uses the caller's original values, not row decode
/// or the kernel's partial sums. Equality here covers these regression inputs,
/// not a new requirement for all alternative floating-point implementations.
fn referenceScore(metric: Metric, values: []const f32, query: []const f32) !f32 {
    var dot: f64 = 0;
    var document_norm: f64 = 0;
    var query_norm: f64 = 0;
    var distance: f64 = 0;
    var absolute_distance: f64 = 0;
    for (values, query) |value, component| {
        const v: f64 = value;
        const q: f64 = component;
        dot += v * q;
        document_norm += v * v;
        query_norm += q * q;
        distance += (v - q) * (v - q);
        absolute_distance += @abs(v - q);
    }
    const result: f32 = @floatCast(switch (metric) {
        .cosine => (1 + std.math.clamp(dot / @sqrt(document_norm * query_norm), -1, 1)) / 2,
        .dot => dot,
        .l2 => 1 / (1 + distance),
        .manhattan => 1 / (1 + absolute_distance),
    });
    if (!std.math.isFinite(result)) return error.InvalidVector;
    return result;
}

test "vector raw row kernels match independent scores for every dimension and tail" {
    const a = std.testing.allocator;
    var values: [4096]f32 = undefined;
    var query: [4096]f32 = undefined;
    for (&values, &query, 0..) |*v, *q, i| {
        v.* = @as(f32, @floatFromInt(@as(i32, @intCast(i * 73 % 509)) - 254)) / 19;
        q.* = @as(f32, @floatFromInt(@as(i32, @intCast(i * 37 % 251)) - 125)) / 23;
    }
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    for ([_]Metric{ .cosine, .dot, .l2, .manhattan }) |metric| {
        for (1..4097) |dimensions| {
            image.clearRetainingCapacity();
            try write(&image, a, 1, &.{.{ .field_id = 0, .dimensions = @intCast(dimensions), .metric = metric, .values = values[0..dimensions], .present = &.{true} }});
            const reader = try Reader.init(image.items);
            const field = reader.field(0).?;
            const expected = try referenceScore(metric, values[0..dimensions], query[0..dimensions]);
            try std.testing.expectEqual(expected, try reader.score(field, 0, query[0..dimensions]));
        }
    }
}

test "vector raw row kernels retain subnormal large cancellation and zero score contracts" {
    const a = std.testing.allocator;
    const tiny: f32 = @bitCast(@as(u32, 1));
    const maximum = std.math.floatMax(f32);
    const cases = [_]struct { values: [5]f32, query: [5]f32 }{
        .{ .values = .{ tiny, -tiny, tiny, 0, tiny }, .query = .{ tiny, tiny, -tiny, tiny, tiny } },
        .{ .values = .{ tiny, 0x1p-126, -tiny, 0, tiny }, .query = .{ 0x1p-126, tiny, tiny, tiny, 0 } },
        .{ .values = .{ maximum, -maximum, maximum, maximum, 1 }, .query = .{ maximum, maximum, -maximum, maximum, -1 } },
        .{ .values = .{ 0x1p70, 1, -0x1p70, 1, 0 }, .query = .{ 1, 1, 1, 1, 0 } },
        .{ .values = .{ maximum, maximum, maximum, maximum, maximum }, .query = .{ maximum, maximum, maximum, maximum, maximum } },
        .{ .values = .{ 0, -0.0, 0, 0, 0 }, .query = .{ 0, 0, 0, 0, 0 } },
    };
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    for ([_]Metric{ .cosine, .dot, .l2, .manhattan }) |metric| {
        for (cases, 0..) |case, index| {
            image.clearRetainingCapacity();
            const column = Column{ .field_id = 0, .dimensions = 5, .metric = metric, .values = &case.values, .present = &.{true} };
            if (metric == .cosine and index == cases.len - 1) {
                try std.testing.expectError(error.InvalidVector, write(&image, a, 1, &.{column}));
                try std.testing.expectError(error.InvalidVector, PreparedQuery.init(&case.query, 5, metric));
                continue;
            }
            try write(&image, a, 1, &.{column});
            const reader = try Reader.init(image.items);
            const field = reader.field(0).?;
            const original = (try reader.get(a, field, 0)).?;
            defer a.free(original);
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&case.values), std.mem.sliceAsBytes(original));
            if (referenceScore(metric, &case.values, &case.query)) |expected| {
                try std.testing.expectEqual(expected, try reader.score(field, 0, &case.query));
            } else |err| {
                try std.testing.expectError(err, reader.score(field, 0, &case.query));
            }
        }
    }
}

test "vector borrowed reader detects nonfinite row mutation in every lane and tail" {
    const a = std.testing.allocator;
    const values = @as([17]f32, @splat(1));
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    for ([_]Metric{ .cosine, .dot, .l2, .manhattan }) |metric| {
        image.clearRetainingCapacity();
        try write(&image, a, 1, &.{.{ .field_id = 0, .dimensions = 17, .metric = metric, .values = &values, .present = &.{true} }});
        const reader = try Reader.init(image.items);
        const field = reader.field(0).?;
        const prepared = try PreparedQuery.init(&values, 17, metric);
        for (0..values.len) |lane| {
            const offset = field.start + 1 + lane * 4;
            for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |invalid| {
                std.mem.writeInt(u32, image.items[offset..][0..4], @bitCast(invalid), .little);
                try std.testing.expectError(error.CorruptFile, reader.scorePrepared(field, 0, prepared));
            }
            std.mem.writeInt(u32, image.items[offset..][0..4], @bitCast(@as(f32, 1)), .little);
        }
        var changed = values;
        changed[0] = 2;
        std.mem.writeInt(u32, image.items[field.start + 1 ..][0..4], @bitCast(changed[0]), .little);
        // The persisted norm remains stale. Checked borrowing must recompute it
        // rather than silently using immutable-image metadata.
        try std.testing.expectEqual(try referenceScore(metric, &changed, &values), try reader.scorePrepared(field, 0, prepared));
        @memset(image.items[field.start + 1 ..][0 .. values.len * 4], 0);
        if (metric == .cosine) {
            try std.testing.expectError(error.InvalidVector, reader.scorePrepared(field, 0, prepared));
        } else {
            try std.testing.expectEqual(try referenceScore(metric, &(@as([17]f32, @splat(0))), &values), try reader.scorePrepared(field, 0, prepared));
        }
        var invalid_query = values;
        for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |invalid| {
            invalid_query[values.len - 1] = invalid;
            try std.testing.expectError(error.InvalidVector, reader.score(field, 0, &invalid_query));
        }
        try std.testing.expectError(error.InvalidVector, reader.score(field, 0, values[0 .. values.len - 1]));
        try std.testing.expectError(error.InvalidVector, reader.scorePrepared(field, 1, prepared));
    }
}

test "vector exact row scores preserve near ties and independent top K order" {
    const a = std.testing.allocator;
    const rows = [_][5]f32{
        .{ 1, 0, 0, 0, 0 },       .{ 1, 0x1p-12, 0, 0, 0 },  .{ 1, 0x1p-11, 0, 0, 0 },
        .{ 1, 0x1p-12, 0, 0, 0 }, .{ -1, 0x1p-20, 0, 0, 0 }, .{ -1, 0x1p-19, 0, 0, 0 },
        .{ 1, 0x1p-10, 0, 0, 0 },
    };
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try write(&image, a, rows.len, &.{.{ .field_id = 0, .dimensions = 5, .metric = .cosine, .values = std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(&rows)), .present = &(@as([rows.len]bool, @splat(true))) }});
    const reader = try Reader.init(image.items);
    const field = reader.field(0).?;
    const Order = struct {
        fn less(_: void, left: search_mod.Hit, right: search_mod.Hit) bool {
            if (left.score != right.score) return left.score > right.score;
            if (left.segment_ord != right.segment_ord) return left.segment_ord < right.segment_ord;
            return left.doc_id < right.doc_id;
        }
    };
    for ([_][5]f32{ .{ 1, 0, 0, 0, 0 }, .{ -1, 0, 0, 0, 0 } }) |query| {
        var expected: [rows.len]search_mod.Hit = undefined;
        for (rows, 0..) |row, doc| expected[doc] = .{ .segment_ord = @intCast(doc % 2), .doc_id = @intCast(doc / 2), .score = try referenceScore(.cosine, &row, &query) };
        std.mem.sort(search_mod.Hit, &expected, {}, Order.less);
        for ([_]usize{ 0, 1, 2, 4, 7, 9 }) |k| {
            var collector = search_mod.TopKCollector.init(a, k);
            defer collector.deinit();
            for (0..rows.len) |reverse| {
                const doc = rows.len - reverse - 1;
                try collector.push(.{ .segment_ord = @intCast(doc % 2), .doc_id = @intCast(doc / 2), .score = try reader.score(field, @intCast(doc), &query) });
            }
            const actual = try collector.results();
            defer a.free(actual);
            try std.testing.expectEqualSlices(search_mod.Hit, expected[0..@min(k, rows.len)], actual);
        }
    }
}

test "vector immutable scoring binds mapped ownership and matches checked arithmetic" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@sizeOf(Reader), @sizeOf(ImmutableReader));
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var dir = try directory.Directory.create(a, std.testing.io, fixture.path());
    defer dir.close();
    try dir.dir.createDir(std.testing.io, "segments", .default_dir);
    var values: [3 * 4096]f32 = undefined;
    var query: [4096]f32 = undefined;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    var ordinal: usize = 0;
    for ([_]u16{ 1, 2, 3, 4, 5, 7, 12, 17, 100, 4096 }) |dims| {
        for (0..dims) |dim| {
            values[dim] = if (dim == 0) 0x1p27 else 1;
            values[dims + dim] = @bitCast(@as(u32, 1));
            values[2 * @as(usize, dims) + dim] = std.math.floatMax(f32);
            query[dim] = if (dim % 3 == 1) -1 else 1;
        }
        if (dims == 12) {
            // Retain the antiparallel rounding case as a path-consistency
            // check, without inventing a scalar-bit or mathematical-tie rule.
            const t: f32 = 0x1p-26;
            const q = [_]f32{ 1, t, t, 1, 1, t, 1, 1, 1, 1, t, t };
            @memcpy(query[0..12], &q);
            for (q, 0..) |v, dim| {
                values[dim] = -v;
                values[12 + dim] = -v;
            }
            values[1] = -2 * t;
        }
        for ([_]Metric{ .cosine, .dot, .l2, .manhattan }) |metric| {
            image.clearRetainingCapacity();
            try write(&image, a, 3, &.{.{ .field_id = 0, .dimensions = dims, .metric = metric, .values = values[0 .. 3 * @as(usize, dims)], .present = &.{ true, true, true } }});
            const borrowed = try Reader.init(image.items);
            const f = borrowed.field(0).?;
            var name: [32]u8 = undefined;
            const id = try std.fmt.bufPrint(&name, "norm{d}", .{ordinal});
            ordinal += 1;
            try dir.writeSegmentFile(id, directory.ext_vector, image.items);
            var mapping = try dir.mapSegmentFile(id, directory.ext_vector);
            defer mapping.destroy();
            const mapped_reader = try Reader.init(mapping.bytes());
            // Validated mutable bytes do not acquire trust from an unrelated
            // mapping. Only its checked mapped range produces an opaque view.
            try std.testing.expectError(error.CorruptFile, ImmutableReader.init(&mapping, borrowed));
            const immutable = try ImmutableReader.init(&mapping, mapped_reader);
            const prepared = try PreparedQuery.init(query[0..dims], dims, metric);
            const bound = try immutable.prepare(0, query[0..dims]);
            for (0..3) |doc| {
                // The collection loop borrows this payload once; ordinary
                // callers dispatch through score. Both share the same policy.
                const selected_score = switch (bound) {
                    inline else => |*rows| rows.score(@intCast(doc)),
                };
                if (borrowed.scorePrepared(f, @intCast(doc), prepared)) |expected| {
                    try std.testing.expectEqual(expected, try bound.score(@intCast(doc)));
                    try std.testing.expectEqual(expected, try selected_score);
                } else |err| {
                    try std.testing.expectError(err, bound.score(@intCast(doc)));
                    try std.testing.expectError(err, selected_score);
                }
                const original = (try immutable.reader().get(a, f, @intCast(doc))).?;
                defer a.free(original);
                try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(values[doc * dims ..][0..dims]), std.mem.sliceAsBytes(original));
            }
        }
    }
}

test "vector prepared originals keep empty singleton missing rows and query validation" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var dir = try directory.Directory.create(a, std.testing.io, fixture.path());
    defer dir.close();
    try dir.dir.createDir(std.testing.io, "segments", .default_dir);
    const values = [_]f32{ 3, 4, 0, 5, 0, 0 };
    const present = [_]bool{ true, true, false };
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    for ([_]u32{ 0, 1, 3 }) |count| {
        image.clearRetainingCapacity();
        try write(&image, a, count, &.{.{ .field_id = 7, .dimensions = 2, .metric = .cosine, .values = values[0 .. count * 2], .present = present[0..count] }});
        var name: [24]u8 = undefined;
        const id = try std.fmt.bufPrint(&name, "bound{d}", .{count});
        try dir.writeSegmentFile(id, directory.ext_vector, image.items);
        var mapping = try dir.mapSegmentFile(id, directory.ext_vector);
        defer mapping.destroy();
        const reader = try Reader.init(mapping.bytes());
        const immutable = try ImmutableReader.init(&mapping, reader);
        const bound = try immutable.prepare(7, &.{ 3, 4 });
        try std.testing.expectError(error.InvalidVector, bound.score(count));
        try std.testing.expectError(error.InvalidVector, bound.score(std.math.maxInt(u32)));
        switch (bound) {
            inline else => |*rows| {
                try std.testing.expectError(error.InvalidVector, rows.score(count));
                try std.testing.expectError(error.InvalidVector, rows.score(std.math.maxInt(u32)));
                if (count == 3) try std.testing.expectError(error.InvalidVector, rows.score(2));
            },
        }
        if (count > 0) try std.testing.expectEqual(@as(f32, 1), try bound.score(0));
        if (count == 3) {
            try std.testing.expectEqual(@as(f32, 0.9), try bound.score(1));
            try std.testing.expectError(error.InvalidVector, bound.score(2));
        }
        try std.testing.expectError(error.CorruptFile, immutable.prepare(8, &.{ 3, 4 }));
        try std.testing.expectError(error.InvalidVector, immutable.prepare(7, &.{3}));
        try std.testing.expectError(error.InvalidVector, immutable.prepare(7, &.{ 0, 0 }));
        try std.testing.expectError(error.InvalidVector, immutable.prepare(7, &.{ std.math.nan(f32), 4 }));
    }
}

test "ZS-362 uint8 public score APIs clamp out-of-range queries and match u8 cosine norm" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var dir = try directory.Directory.create(a, std.testing.io, fixture.path());
    defer dir.close();
    try dir.dir.createDir(std.testing.io, "segments", .default_dir);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try write(&out, a, 1, &.{
        .{ .field_id = 0, .dimensions = 2, .metric = .cosine, .datatype = .uint8, .values = &.{ 0, 255 }, .present = &.{true} },
        .{ .field_id = 1, .dimensions = 2, .metric = .dot, .datatype = .uint8, .values = &.{ 10, 20 }, .present = &.{true} },
    });
    try dir.writeSegmentFile("u8q", directory.ext_vector, out.items);
    var mapping = try dir.mapSegmentFile("u8q", directory.ext_vector);
    defer mapping.destroy();
    const reader = try Reader.init(mapping.bytes());
    const immutable = try ImmutableReader.init(&mapping, reader);
    const f_cos = reader.field(0).?;
    const f_dot = reader.field(1).?;

    // Negative and >255 components saturate to [0, 255] without panic or norm skew,
    // while queryView() preserves raw ||values||^2 for quantized navigation scorers.
    try std.testing.expectEqual(@as(f32, 1.0), try reader.score(f_cos, 0, &.{ -50.0, 300.0 }));
    const bound_cos = try immutable.prepare(0, &.{ -50.0, 300.0 });
    try std.testing.expectEqual(@as(f64, 50.0 * 50.0 + 300.0 * 300.0), bound_cos.queryView().squared_norm);
    try std.testing.expectEqual(@as(f64, 255.0 * 255.0), bound_cos.originalQueryView().squared_norm);
    try std.testing.expectEqual(@as(f32, 1.0), try bound_cos.score(0));
    try std.testing.expectError(error.InvalidVector, reader.score(f_cos, 0, &.{ 0.5, 0.9 }));
    try std.testing.expectError(error.InvalidVector, immutable.prepare(0, &.{ 0.5, 0.9 }));

    try std.testing.expectEqual(@as(f32, 20.0 * 255.0), try reader.score(f_dot, 0, &.{ -100.0, 1e12 }));
    const bound_dot = try immutable.prepare(1, &.{ -100.0, 1e12 });
    try std.testing.expectEqual(@as(f32, 20.0 * 255.0), try bound_dot.score(0));
}
