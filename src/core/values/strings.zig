//! Immutable string docvalues: sorted UTF-8 dictionary and scalar or sorted-set ordinals.
//! Missing is distinct from the empty string. Ordinals are segment-local.
const allocation_test_mod = @import("../testing/allocations.zig");
const selection_mod = @import("selection.zig");
const byte_io = @import("../storage/io.zig");
const checksum_mod = @import("../storage/checksum.zig");
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");

const A = std.mem.Allocator;
const magic: u32 = 0x574d5643;
const header = 14;
pub const ReadOptions = struct { max_values: usize = 1_000_000, max_bytes: usize = 32 * 1024 * 1024 };
pub const Values = struct {
    allocator: A,
    items: [][]u8,
    /// Copy an already validated borrowed row without changing order or multiplicity.
    /// The caller checks its field semantics and byte/value limits before allocating.
    pub fn copyRow(allocator: A, row: anytype) !Values {
        const RowT = @TypeOf(row);
        const can_read_into = comptime (@hasDecl(RowT, "byteLen") and @hasDecl(RowT, "readInto"));
        const items = try allocator.alloc([]u8, row.len());
        errdefer allocator.free(items);
        var copied: usize = 0;
        errdefer for (items[0..copied]) |item| allocator.free(item);
        for (items, 0..) |*item, i| {
            if (can_read_into) {
                const vlen = try row.byteLen(i);
                const buf = try allocator.alloc(u8, vlen);
                errdefer allocator.free(buf);
                _ = try row.readInto(i, buf);
                item.* = buf;
            } else {
                item.* = try allocator.dupe(u8, try row.at(i));
            }
            copied += 1;
        }
        return .{ .allocator = allocator, .items = items };
    }
    pub fn deinit(self: *Values) void {
        for (self.items) |item| self.allocator.free(item);
        self.allocator.free(self.items);
        self.* = undefined;
    }
};
pub const Writer = struct {
    sink: byte_io.Sink,
    docs: u32,
    fields: u16,
    written: u16 = 0,
    previous: ?u16 = null,
    crc: checksum_mod.Crc32 = .init(),
    finished: bool = false,
    pub fn init(sink: byte_io.Sink, docs: u32, fields: u16) !Writer {
        if (sink.pos != 0) return error.CorruptFile;
        var w = Writer{ .sink = sink, .docs = docs, .fields = fields };
        try w.integer(u32, magic);
        try w.integer(u16, byte_io.format_version);
        try w.integer(u16, 2);
        try w.integer(u32, docs);
        try w.integer(u16, fields);
        return w;
    }
    fn bytes(self: *Writer, data: []const u8) !void {
        try self.sink.bytes(data);
        self.crc.update(data);
    }
    fn integer(self: *Writer, comptime T: type, value: T) !void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, value, .little);
        try self.bytes(&b);
    }
    const Rows = union(enum) {
        scalar: []const ?[]const u8,
        sets: []const []const []const u8,
        fn len(self: Rows) usize {
            return switch (self) {
                .scalar => |v| v.len,
                .sets => |v| v.len,
            };
        }
        fn count(self: Rows, doc: usize) usize {
            return switch (self) {
                .scalar => |v| @intFromBool(v[doc] != null),
                .sets => |v| v[doc].len,
            };
        }
        fn value(self: Rows, doc: usize, index: usize) []const u8 {
            return switch (self) {
                .scalar => |v| v[doc].?,
                .sets => |v| v[doc][index],
            };
        }
    };
    pub fn field(self: *Writer, a: A, fid: u16, values: []const ?[]const u8) !void {
        try self.writeRows(a, fid, .{ .scalar = values });
    }
    /// Sorted-set semantics: duplicate values within a document count once.
    /// Input slices are borrowed for this call only; empty rows represent missing.
    pub fn setField(self: *Writer, a: A, fid: u16, rows: []const []const []const u8) !void {
        try self.writeRows(a, fid, .{ .sets = rows });
    }
    pub fn FieldBuilderFor(comptime copy_terms: bool) type {
        return struct {
            const Self = @This();
            writer: *Writer,
            gpa: A,
            fid: u16,
            term_arena: if (copy_terms) std.heap.ArenaAllocator else void,
            dictionary: std.StringHashMapUnmanaged(u32) = .empty,
            temp_terms: std.ArrayList([]const u8) = .empty,
            doc_addresses: []u64,
            ords: std.ArrayList(u32) = .empty,
            large_scratch: std.ArrayList(u8) = .empty,
            docs_added: u32 = 0,

            pub fn init(writer: *Writer, a: A, fid: u16) !Self {
                if (writer.finished or writer.written == writer.fields) return error.CorruptFile;
                if (writer.previous) |prev| if (fid <= prev) return error.CorruptFile;
                const doc_addresses = try a.alloc(u64, @as(usize, writer.docs) + 1);
                return .{
                    .writer = writer,
                    .gpa = a,
                    .fid = fid,
                    .term_arena = if (copy_terms) std.heap.ArenaAllocator.init(a) else {},
                    .doc_addresses = doc_addresses,
                };
            }

            pub fn deinit(self: *Self) void {
                self.large_scratch.deinit(self.gpa);
                self.ords.deinit(self.gpa);
                self.gpa.free(self.doc_addresses);
                self.temp_terms.deinit(self.gpa);
                self.dictionary.deinit(self.gpa);
                if (copy_terms) self.term_arena.deinit();
            }

            fn internTerm(self: *Self, text: []const u8) !u32 {
                if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
                if (self.dictionary.get(text)) |temp_id| return temp_id;
                const temp_id = std.math.cast(u32, self.temp_terms.items.len) orelse return error.CorruptFile;
                try self.temp_terms.ensureUnusedCapacity(self.gpa, 1);
                try self.dictionary.ensureUnusedCapacity(self.gpa, 1);
                const stored = if (copy_terms) try self.term_arena.allocator().dupe(u8, text) else text;
                self.temp_terms.appendAssumeCapacity(stored);
                self.dictionary.putAssumeCapacityNoClobber(stored, temp_id);
                return temp_id;
            }

            fn finalizeDocRow(self: *Self, start: usize) void {
                std.mem.sort(u32, self.ords.items[start..], {}, std.sort.asc(u32));
                var end = start;
                for (self.ords.items[start..]) |ord| {
                    if (end > start and self.ords.items[end - 1] == ord) continue;
                    self.ords.items[end] = ord;
                    end += 1;
                }
                self.ords.items.len = end;
                self.docs_added += 1;
            }

            pub fn addSliceRow(self: *Self, row: []const []const u8) !void {
                if (self.docs_added >= self.writer.docs) return error.CorruptFile;
                const start = self.ords.items.len;
                self.doc_addresses[self.docs_added] = start;
                errdefer self.ords.items.len = start;
                for (row) |text| {
                    try self.ords.ensureUnusedCapacity(self.gpa, 1);
                    const temp_id = try self.internTerm(text);
                    self.ords.appendAssumeCapacity(temp_id);
                }
                self.finalizeDocRow(start);
            }

            pub fn addBytesRow(self: *Self, row: anytype) !void {
                if (self.docs_added >= self.writer.docs) return error.CorruptFile;
                const start = self.ords.items.len;
                self.doc_addresses[self.docs_added] = start;
                errdefer self.ords.items.len = start;
                var stack_buf: [512]u8 = undefined;
                for (0..row.len()) |i| {
                    try self.ords.ensureUnusedCapacity(self.gpa, 1);
                    const vlen = try row.byteLen(i);
                    const text = if (vlen <= stack_buf.len)
                        try row.readInto(i, stack_buf[0..vlen])
                    else blk: {
                        try self.large_scratch.resize(self.gpa, vlen);
                        break :blk try row.readInto(i, self.large_scratch.items);
                    };
                    const temp_id = try self.internTerm(text);
                    self.ords.appendAssumeCapacity(temp_id);
                }
                self.finalizeDocRow(start);
            }

            pub fn finish(self: *Self) !void {
                if (self.docs_added != self.writer.docs) return error.CorruptFile;
                self.doc_addresses[self.writer.docs] = self.ords.items.len;
                const unique_count = self.temp_terms.items.len;
                const sorted_ids = try self.gpa.alloc(u32, unique_count);
                defer self.gpa.free(sorted_ids);
                for (sorted_ids, 0..) |*slot, idx| slot.* = @intCast(idx);
                const SortCtx = struct {
                    terms: []const []const u8,
                    fn lt(ctx: @This(), x: u32, y: u32) bool {
                        return std.mem.lessThan(u8, ctx.terms[x], ctx.terms[y]);
                    }
                };
                std.mem.sort(u32, sorted_ids, SortCtx{ .terms = self.temp_terms.items }, SortCtx.lt);
                const remap = try self.gpa.alloc(u32, unique_count);
                defer self.gpa.free(remap);
                var total: u64 = 0;
                for (sorted_ids, 0..) |temp_id, ordinal| {
                    remap[temp_id] = @intCast(ordinal);
                    total = std.math.add(u64, total, self.temp_terms.items[temp_id].len) catch return error.CorruptFile;
                }
                try self.writer.integer(u16, self.fid);
                try self.writer.integer(u32, @intCast(unique_count));
                try self.writer.integer(u64, total);
                var offset: u64 = 0;
                for (sorted_ids) |temp_id| {
                    try self.writer.integer(u64, offset);
                    offset += self.temp_terms.items[temp_id].len;
                }
                try self.writer.integer(u64, offset);
                for (sorted_ids) |temp_id| try self.writer.bytes(self.temp_terms.items[temp_id]);
                for (0..self.writer.docs) |doc| {
                    const start: usize = @intCast(self.doc_addresses[doc]);
                    const end: usize = @intCast(self.doc_addresses[doc + 1]);
                    for (self.ords.items[start..end]) |*ord| ord.* = remap[ord.*];
                    std.mem.sort(u32, self.ords.items[start..end], {}, std.sort.asc(u32));
                }
                try self.writer.integer(u64, self.ords.items.len);
                for (self.doc_addresses) |address| try self.writer.integer(u64, address);
                for (self.ords.items) |ord| try self.writer.integer(u32, ord);
                self.writer.previous = self.fid;
                self.writer.written += 1;
            }
        };
    }

    pub const FieldBuilder = FieldBuilderFor(true);

    pub fn beginField(self: *Writer, a: A, fid: u16) !FieldBuilder {
        return FieldBuilder.init(self, a, fid);
    }

    fn writeRows(self: *Writer, a: A, fid: u16, rows: Rows) !void {
        if (rows.len() != self.docs) return error.CorruptFile;
        var builder = try FieldBuilderFor(false).init(self, a, fid);
        defer builder.deinit();
        for (0..rows.len()) |doc| {
            switch (rows) {
                .scalar => |v| if (v[doc]) |s| try builder.addSliceRow(&.{s}) else try builder.addSliceRow(&.{}),
                .sets => |v| try builder.addSliceRow(v[doc]),
            }
        }
        try builder.finish();
    }
    pub fn finish(self: *Writer) !void {
        if (self.finished or self.written != self.fields) return error.CorruptFile;
        try self.sink.u32v(self.crc.final());
        self.finished = true;
    }
};
pub const Field = struct {
    id: u16,
    docs: u32,
    count: u32,
    addresses: []const u8 = &.{},
    dictionary: []const u8 = &.{},
    ordinals: []const u8 = &.{},
    doc_addresses: []const u8 = &.{},
    paged: ?struct {
        file: byte_io.PagedFile,
        addr_off: u64,
        dict_off: u64,
        dict_len: u64,
        doc_addr_off: u64,
        ord_off: u64,
        ord_count: u64,
    } = null,
    pub const Selector = selection_mod.Selector;
    pub const Ordinals = struct {
        bytes: []const u8 = &.{},
        paged: ?struct { file: byte_io.PagedFile, off: u64, count: usize } = null,
        pub fn len(self: Ordinals) usize {
            if (self.paged) |p| return p.count;
            return self.bytes.len / 4;
        }
        pub fn at(self: Ordinals, index: usize) !u32 {
            if (index >= self.len()) return error.InvalidOrdinal;
            if (self.paged) |p| {
                var buf: [4]u8 = undefined;
                p.file.readExact(p.off + @as(u64, index) * 4, &buf) catch return error.CorruptFile;
                return std.mem.readInt(u32, &buf, .little);
            }
            return byte_io.getU32(self.bytes, index * 4);
        }
    };
    pub inline fn ordinalsFor(self: Field, doc: u32) !Ordinals {
        if (doc >= self.docs) return error.InvalidDocument;
        if (self.paged) |p| {
            var pair: [16]u8 = undefined;
            p.file.readExact(p.doc_addr_off + @as(u64, doc) * 8, &pair) catch return error.CorruptFile;
            const start = byte_io.getU64(&pair, 0);
            const end = byte_io.getU64(&pair, 8);
            if (end < start or end > p.ord_count) return error.CorruptFile;
            const n = std.math.cast(usize, end - start) orelse return error.CorruptFile;
            return .{ .paged = .{ .file = p.file, .off = p.ord_off + start * 4, .count = n } };
        }
        const start = byte_io.getU64(self.doc_addresses, @as(usize, doc) * 8);
        const end = byte_io.getU64(self.doc_addresses, (@as(usize, doc) + 1) * 8);
        if (end < start or end > self.ordinals.len / 4) return error.CorruptFile;
        return .{ .bytes = self.ordinals[@as(usize, @intCast(start)) * 4 .. @as(usize, @intCast(end)) * 4] };
    }
    pub inline fn selectOrdinal(self: Field, doc: u32, selector: Selector) !?u32 {
        const ords = try self.ordinalsFor(doc);
        const index = selector.index(ords.len()) orelse return null;
        const ord = try ords.at(index);
        if (ord >= self.count) return error.CorruptFile;
        return ord;
    }
    fn termBounds(self: Field, ord: u32) error{CorruptFile}!struct { start: u64, end: u64 } {
        if (ord >= self.count) return error.CorruptFile;
        if (self.paged) |p| {
            var pair: [16]u8 = undefined;
            p.file.readExact(p.addr_off + @as(u64, ord) * 8, &pair) catch return error.CorruptFile;
            const start = byte_io.getU64(&pair, 0);
            const end = byte_io.getU64(&pair, 8);
            if (end < start or end > p.dict_len) return error.CorruptFile;
            return .{ .start = start, .end = end };
        }
        const start = byte_io.getU64(self.addresses, @as(usize, ord) * 8);
        const end = byte_io.getU64(self.addresses, (@as(usize, ord) + 1) * 8);
        if (end < start or end > self.dictionary.len) return error.CorruptFile;
        return .{ .start = start, .end = end };
    }
    pub fn termLen(self: Field, ord: u32) error{CorruptFile}!usize {
        const b = try self.termBounds(ord);
        return std.math.cast(usize, b.end - b.start) orelse error.CorruptFile;
    }
    pub fn readTermInto(self: Field, ord: u32, dst: []u8) error{CorruptFile}![]const u8 {
        const b = try self.termBounds(ord);
        const vlen = std.math.cast(usize, b.end - b.start) orelse return error.CorruptFile;
        if (dst.len < vlen) return error.CorruptFile;
        if (self.paged) |p| {
            p.file.readExact(p.dict_off + b.start, dst[0..vlen]) catch return error.CorruptFile;
            return dst[0..vlen];
        }
        @memcpy(dst[0..vlen], self.dictionary[@intCast(b.start)..@intCast(b.end)]);
        return dst[0..vlen];
    }
    pub fn emitTermTo(self: Field, ord: u32, target: anytype) !void {
        const b = try self.termBounds(ord);
        const vlen = std.math.cast(usize, b.end - b.start) orelse return error.CorruptFile;
        try execution_mod.charge(vlen + 1);
        if (self.paged) |p| {
            const src = byte_io.ByteSource{ .file = p.file };
            try src.emitRange(p.dict_off + b.start, vlen, target);
            return;
        }
        try target.bytes(self.dictionary[@intCast(b.start)..@intCast(b.end)]);
    }
    pub fn compareTerm(self: Field, ord: u32, text: []const u8) error{CorruptFile}!std.math.Order {
        const b = try self.termBounds(ord);
        if (self.paged) |p| {
            const src = byte_io.ByteSource{ .file = p.file };
            return src.compareRange(p.dict_off + b.start, b.end - b.start, text) catch error.CorruptFile;
        }
        return std.mem.order(u8, self.dictionary[@intCast(b.start)..@intCast(b.end)], text);
    }
    pub fn term(self: Field, a: A, ord: u32) ![]const u8 {
        const b = try self.termBounds(ord);
        if (self.paged) |p| {
            const vlen = std.math.cast(usize, b.end - b.start) orelse return error.CorruptFile;
            const out = try a.alloc(u8, vlen);
            errdefer a.free(out);
            p.file.readExact(p.dict_off + b.start, out) catch return error.CorruptFile;
            return out;
        }
        return self.dictionary[@intCast(b.start)..@intCast(b.end)];
    }
    pub fn ordinal(self: Field, doc: u32) !?u32 {
        const ords = try self.ordinalsFor(doc);
        if (ords.len() > 1) return error.MultiValuedField;
        return self.selectOrdinal(doc, .min);
    }
    pub fn selectedValue(self: Field, a: A, doc: u32, selector: Selector) !?[]const u8 {
        return if (try self.selectOrdinal(doc, selector)) |ord| try self.term(a, ord) else null;
    }
    pub fn value(self: Field, a: A, doc: u32) !?[]const u8 {
        return if (try self.ordinal(doc)) |ord| try self.term(a, ord) else null;
    }
    pub fn lookup(self: Field, text: []const u8) !?u32 {
        var lo: u32 = 0;
        var hi = self.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (try self.compareTerm(mid, text)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return mid,
            }
        }
        return null;
    }
};
pub const Reader = struct {
    source: byte_io.ByteSource = .{ .slice = &.{} },
    docs: u32,
    fields: u16,
    receipt: checksum_mod.Receipt = .{ .size = 0, .crc32 = 0 },
    pub fn init(image: []const u8) !Reader {
        return initSource(.fromSlice(image));
    }
    pub fn initSource(source: byte_io.ByteSource) !Reader {
        const reader = try openSource(source);
        try reader.validateContents();
        return reader;
    }

    /// Validate the checksum and every slice boundary needed by mapped access.
    /// Full ordering and ordinal semantics belong to validateContents().
    pub fn open(image: []const u8) !Reader {
        return openSource(.fromSlice(image));
    }
    pub fn openSource(source: byte_io.ByteSource) !Reader {
        const total = std.math.cast(usize, source.len()) orelse return error.CorruptFile;
        if (total < header + 4) return error.CorruptFile;
        var hdr: [header]u8 = undefined;
        try source.readExact(0, &hdr);
        _ = byte_io.verifyHeader(&hdr, magic) catch return error.CorruptFile;
        const version = byte_io.getU16(&hdr, 6);
        var footer: [4]u8 = undefined;
        try source.readExact(total - 4, &footer);
        const body_crc = try source.crc32Range(0, total - 4);
        if (version != 2 or body_crc != byte_io.getU32(&footer, 0)) return error.CorruptFile;
        const r = Reader{
            .source = source,
            .docs = byte_io.getU32(&hdr, 8),
            .fields = byte_io.getU16(&hdr, 12),
            .receipt = .{ .size = total, .crc32 = checksum_mod.Crc32.extend(body_crc, &footer) },
        };
        var offset: usize = header;
        var previous: ?u16 = null;
        for (0..r.fields) |_| {
            const f = try r.readField(&offset);
            if (previous) |prev| if (f.id <= prev) return error.CorruptFile;
            previous = f.id;
        }
        if (offset != total - 4) return error.CorruptFile;
        return r;
    }

    /// Offline semantic validation for sorted dictionaries and per-document
    /// ordinal sets. Search open does not repeat this complete traversal.
    pub fn validateContents(r: Reader) !void {
        const total = std.math.cast(usize, r.source.len()) orelse return error.CorruptFile;
        var offset: usize = header;
        for (0..r.fields) |_| {
            const f = try r.readField(&offset);
            if (f.paged) |p| {
                if ((try r.source.readU64(p.addr_off)) != 0 or (try r.source.readU64(p.addr_off + @as(u64, f.count) * 8)) != p.dict_len) return error.CorruptFile;
                var prev_span: ?struct { off: u64, len: u64 } = null;
                for (0..f.count) |ord| {
                    const b = try f.termBounds(@intCast(ord));
                    const t_off = p.dict_off + b.start;
                    const t_len = b.end - b.start;
                    if (!try r.source.validateUtf8Range(t_off, t_len)) return error.CorruptFile;
                    if (prev_span) |ps| {
                        if ((try r.source.compareRanges(ps.off, ps.len, t_off, t_len)) != .lt) return error.CorruptFile;
                    }
                    prev_span = .{ .off = t_off, .len = t_len };
                }
                if ((try r.source.readU64(p.doc_addr_off)) != 0 or (try r.source.readU64(p.doc_addr_off + @as(u64, f.docs) * 8)) != p.ord_count) return error.CorruptFile;
                for (0..f.docs) |doc| {
                    const ords = try f.ordinalsFor(@intCast(doc));
                    var previous_ord: ?u32 = null;
                    for (0..ords.len()) |i| {
                        const ord = try ords.at(i);
                        if (ord >= f.count) return error.CorruptFile;
                        if (previous_ord) |po| if (ord <= po) return error.CorruptFile;
                        previous_ord = ord;
                    }
                }
                continue;
            }
            if (byte_io.getU64(f.addresses, 0) != 0 or byte_io.getU64(f.addresses, @as(usize, f.count) * 8) != f.dictionary.len) return error.CorruptFile;
            var prev: ?[]const u8 = null;
            for (0..f.count) |ord| {
                const b = try f.termBounds(@intCast(ord));
                const term = f.dictionary[@intCast(b.start)..@intCast(b.end)];
                if (!std.unicode.utf8ValidateSlice(term)) return error.CorruptFile;
                if (prev) |p| if (!std.mem.lessThan(u8, p, term)) return error.CorruptFile;
                prev = term;
            }
            if (byte_io.getU64(f.doc_addresses, 0) != 0 or byte_io.getU64(f.doc_addresses, @as(usize, f.docs) * 8) != f.ordinals.len / 4) return error.CorruptFile;
            for (0..f.docs) |doc| {
                const ords = try f.ordinalsFor(@intCast(doc));
                var previous_ord: ?u32 = null;
                for (0..ords.len()) |i| {
                    const ord = try ords.at(i);
                    if (ord >= f.count) return error.CorruptFile;
                    if (previous_ord) |p| if (ord <= p) return error.CorruptFile;
                    previous_ord = ord;
                }
            }
        }
        if (offset != total - 4) return error.CorruptFile;
    }
    pub fn integrityReceipt(self: Reader) checksum_mod.Receipt {
        return self.receipt;
    }
    fn readField(self: Reader, offset: *usize) !Field {
        const total = std.math.cast(usize, self.source.len()) orelse return error.CorruptFile;
        const limit = total - 4;
        if (offset.* > limit or limit - offset.* < 14) return error.CorruptFile;
        const base = offset.*;
        var fhdr: [14]u8 = undefined;
        try self.source.readExact(base, &fhdr);
        const count = byte_io.getU32(&fhdr, 2);
        const bytes = byte_io.getU64(&fhdr, 6);
        const addresses = (@as(u64, count) + 1) * 8;
        const remaining = limit - base - 14;
        if (addresses > remaining or bytes > remaining - addresses) return error.CorruptFile;
        const data = base + 14 + @as(usize, @intCast(addresses));
        const ord = data + @as(usize, @intCast(bytes));
        const doc_bytes = (@as(u64, self.docs) + 1) * 8;
        if (limit - ord < 8 or doc_bytes > limit - ord - 8) return error.CorruptFile;
        const count_ords = try self.source.readU64(ord);
        const start = ord + 8 + @as(usize, @intCast(doc_bytes));
        if (count_ords > (limit - start) / 4) return error.CorruptFile;
        offset.* = start + @as(usize, @intCast(count_ords)) * 4;
        if (self.source.sliceOrNull()) |img| {
            return .{
                .id = byte_io.getU16(&fhdr, 0),
                .docs = self.docs,
                .count = count,
                .addresses = img[base + 14 .. data],
                .dictionary = img[data..ord],
                .doc_addresses = img[ord + 8 .. start],
                .ordinals = img[start..offset.*],
            };
        }
        return .{
            .id = byte_io.getU16(&fhdr, 0),
            .docs = self.docs,
            .count = count,
            .paged = .{
                .file = self.source.file,
                .addr_off = base + 14,
                .dict_off = data,
                .dict_len = bytes,
                .doc_addr_off = ord + 8,
                .ord_off = start,
                .ord_count = count_ords,
            },
        };
    }

    pub fn field(self: Reader, fid: u16) !?Field {
        var offset: usize = header;
        for (0..self.fields) |_| {
            const f = try self.readField(&offset);
            if (f.id == fid) return f;
            if (f.id > fid) return null;
        }
        return null;
    }
};

test "string docvalues codec missing empty sorted Unicode and corruption" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var sink = byte_io.ListSink{ .list = &bytes, .gpa = a };
    var w = try Writer.init(sink.sink(), 5, 1);
    try w.field(a, 2, &.{ "z", null, "", "검색", "z" });
    try w.finish();
    const r = try Reader.init(bytes.items);
    const f = (try r.field(2)).?;
    try std.testing.expectEqual(@as(u32, 3), f.count);
    try std.testing.expectEqual(@as(?u32, 1), try f.ordinal(0));
    try std.testing.expect(try f.value(a, 1) == null);
    try std.testing.expectEqualStrings("", (try f.value(a, 2)).?);
    try std.testing.expectEqualStrings("검색", (try f.value(a, 3)).?);
    try std.testing.expectEqual(@as(?u32, 2), try f.lookup("검색"));
    try std.testing.expect(try f.lookup("missing") == null);
    try std.testing.expectError(error.InvalidDocument, f.value(a, 5));
    for (0..bytes.items.len) |end| try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items[0..end]));
    const clean = try a.dupe(u8, bytes.items);
    defer a.free(clean);
    for ([_]usize{ 8, 12, 16, 20, 28, bytes.items.len - 8 }) |offset| {
        @memcpy(bytes.items, clean);
        bytes.items[offset] ^= 0x7f;
        std.mem.writeInt(u32, bytes.items[bytes.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes.items[0 .. bytes.items.len - 4]), .little);
        try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items));
    }
}

test "string docvalues sorted sets selectors and malformed ranges" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var sink = byte_io.ListSink{ .list = &bytes, .gpa = a };
    var w = try Writer.init(sink.sink(), 5, 2);
    try w.setField(a, 1, &.{ &.{ "z", "a", "z", "검색", "" }, &.{}, &.{ "b", "a" }, &.{""}, &.{ "z", "z" } });
    try w.field(a, 3, &.{ null, "scalar", "", null, "scalar" });
    try w.finish();
    const r = try Reader.init(bytes.items);
    const f = (try r.field(1)).?;
    try std.testing.expectEqual(@as(u16, 2), byte_io.getU16(bytes.items, 6));
    try std.testing.expectEqual(@as(u32, 5), f.count);
    const expected = [_][]const u32{ &.{ 0, 1, 3, 4 }, &.{}, &.{ 1, 2 }, &.{0}, &.{3} };
    for (expected, 0..) |ords, doc| {
        const actual = try f.ordinalsFor(@intCast(doc));
        try std.testing.expectEqual(ords.len, actual.len());
        for (ords, 0..) |ord, i| try std.testing.expectEqual(ord, try actual.at(i));
    }
    try std.testing.expectEqual(@as(?u32, 0), try f.selectOrdinal(0, .min));
    try std.testing.expectEqual(@as(?u32, 4), try f.selectOrdinal(0, .max));
    try std.testing.expectEqual(@as(?u32, 1), try f.selectOrdinal(0, .middle_min));
    try std.testing.expectEqual(@as(?u32, 3), try f.selectOrdinal(0, .middle_max));
    try std.testing.expect(try f.selectOrdinal(1, .max) == null);
    try std.testing.expectError(error.MultiValuedField, f.value(a, 0));
    try std.testing.expectEqualStrings("z", (try f.value(a, 4)).?);
    try std.testing.expectError(error.InvalidDocument, f.ordinalsFor(5));
    const scalar = (try r.field(3)).?;
    try std.testing.expectEqualStrings("scalar", (try scalar.value(a, 1)).?);
    for (0..bytes.items.len) |end| try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items[0..end]));
    const clean = try a.dupe(u8, bytes.items);
    defer a.free(clean);
    const address_offset = @intFromPtr(f.doc_addresses.ptr) - @intFromPtr(bytes.items.ptr);
    const ordinal_offset = @intFromPtr(f.ordinals.ptr) - @intFromPtr(bytes.items.ptr);
    const corruptions = [_]struct { offset: usize, width: u8, value: u64 }{
        .{ .offset = address_offset, .width = 8, .value = 1 }, // nonzero first address
        .{ .offset = address_offset + 16, .width = 8, .value = 3 }, // backwards row
        .{ .offset = address_offset + 40, .width = 8, .value = 500 }, // invalid sentinel
        .{ .offset = address_offset - 8, .width = 8, .value = std.math.maxInt(u64) },
        .{ .offset = ordinal_offset + 4, .width = 4, .value = 0 }, // duplicate within row
        .{ .offset = ordinal_offset, .width = 4, .value = 5 }, // invalid dictionary ordinal
    };
    for (corruptions) |corrupt| {
        @memcpy(bytes.items, clean);
        if (corrupt.width == 8) std.mem.writeInt(u64, bytes.items[corrupt.offset..][0..8], corrupt.value, .little) else std.mem.writeInt(u32, bytes.items[corrupt.offset..][0..4], @intCast(corrupt.value), .little);
        std.mem.writeInt(u32, bytes.items[bytes.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes.items[0 .. bytes.items.len - 4]), .little);
        try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items));
    }
}

test "string docvalues sorted set writer allocation failures" {
    const Failure = struct {
        fn run(a: A) !void {
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(a);
            var sink = byte_io.ListSink{ .list = &bytes, .gpa = a };
            var w = try Writer.init(sink.sink(), 3, 1);
            try w.setField(a, 0, &.{ &.{ "same", "same", "other" }, &.{}, &.{ "검색", "" } });
            try w.finish();
            _ = try Reader.init(bytes.items);

            var streamed: std.ArrayList(u8) = .empty;
            defer streamed.deinit(a);
            var stream_sink = byte_io.ListSink{ .list = &streamed, .gpa = a };
            var sw = try Writer.init(stream_sink.sink(), 3, 1);
            var builder = try sw.beginField(a, 0);
            defer builder.deinit();
            const MockRow = struct {
                items: []const []const u8,
                pub fn len(self: @This()) usize {
                    return self.items.len;
                }
                pub fn byteLen(self: @This(), i: usize) !usize {
                    return self.items[i].len;
                }
                pub fn readInto(self: @This(), i: usize, dst: []u8) ![]const u8 {
                    @memcpy(dst[0..self.items[i].len], self.items[i]);
                    return dst[0..self.items[i].len];
                }
            };
            const long_buf: [600]u8 = @splat('x');
            const long_str: []const u8 = &long_buf;
            try builder.addBytesRow(MockRow{ .items = &.{ "same", "same", "other", long_str } });
            try builder.addBytesRow(MockRow{ .items = &.{} });
            try builder.addBytesRow(MockRow{ .items = &.{ "검색", "", long_str } });
            try builder.finish();
            try sw.finish();
            const sr = try Reader.init(streamed.items);
            const sf = (try sr.field(0)).?;
            try std.testing.expectEqualStrings(long_str, (try sf.selectedValue(a, 2, .middle_min)).?);
            try std.testing.expectEqualStrings("검색", (try sf.selectedValue(a, 2, .max)).?);
        }
    };
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Failure.run, .{});
}
