//! Request-owned sorted count runs. Two-way compaction bounds open files and
//! key buffers independently of run count. Inputs survive until output closes.
const std = @import("std");
const checksum = @import("../storage/checksum.zig");
const cardinality = @import("cardinality.zig");
const A = std.mem.Allocator;

pub const Options = struct {
    /// Borrowed for the aggregation call. Only our exclusive child is removed.
    directory: std.Io.Dir,
    chunk_bytes: usize = 4 * 1024 * 1024,
    max_disk_bytes: u64 = 1024 * 1024 * 1024,
    /// Native directory handles must come from the caller, never JSON integers.
    pub fn jsonParse(_: A, _: anytype, _: std.json.ParseOptions) !Options {
        return error.UnexpectedToken;
    }
    pub fn jsonParseFromValue(_: A, _: std.json.Value, _: std.json.ParseOptions) !Options {
        return error.UnexpectedToken;
    }
};
pub const Record = struct {
    root: u32,
    key: []const u8,
    docs: u64,
    values: u64,
    /// Borrowed collector registers; the reader/chunk remains their owner.
    child: ?Child = null,
    pub fn order(a: Record, b: Record) std.math.Order {
        if (a.root != b.root) return std.math.order(a.root, b.root);
        return std.mem.order(u8, a.key, b.key);
    }
};
pub const Child = struct { matched: u64, missing: u64, registers: []u8 };
pub const Run = struct { id: u64, bytes: u64 = 0, records: u64 = 0, max_key: usize = 0 };
pub const Runs = struct {
    allocator: A,
    io: std.Io,
    parent: std.Io.Dir,
    directory: std.Io.Dir,
    name: [64]u8,
    name_len: usize,
    max_disk: u64,
    disk: u64 = 0,
    next_id: u64 = 0,
    levels: [64]?Run = @splat(null),
    /// Prepared root layouts, borrowed until every run reader is closed.
    children: []const ?cardinality.Options = &.{},

    pub fn init(a: A, io: std.Io, options: Options) !Runs {
        var nonce: [16]u8 = undefined;
        std.Io.random(io, &nonce);
        var name: [64]u8 = undefined;
        const child_path = try std.fmt.bufPrint(&name, ".wimble-spill-{x}", .{nonce});
        try options.directory.createDir(io, child_path, .default_dir);
        errdefer options.directory.deleteTree(io, child_path) catch {};
        const directory = try options.directory.openDir(io, child_path, .{});
        return .{ .allocator = a, .io = io, .parent = options.directory, .directory = directory, .name = name, .name_len = child_path.len, .max_disk = options.max_disk_bytes };
    }
    /// Surface cleanup errors on success; error paths retain the original error.
    pub fn close(self: *Runs) !void {
        self.directory.close(self.io);
        try self.parent.deleteTree(self.io, self.name[0..self.name_len]);
    }
    fn path(id: u64, buffer: *[32]u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{d}.run", .{id}) catch unreachable;
    }
    fn create(self: *Runs) !struct { file: std.Io.File, run: Run } {
        const id = self.next_id;
        self.next_id = std.math.add(u64, id, 1) catch return error.QueryTooComplex;
        var buffer: [32]u8 = undefined;
        const file = try self.directory.createFile(self.io, path(id, &buffer), .{ .exclusive = true });
        return .{ .file = file, .run = .{ .id = id } };
    }
    fn write(self: *Runs, writer: *std.Io.File.Writer, run: *Run, record: Record, budget: anytype) !void {
        if (record.key.len > std.math.maxInt(u32) or record.docs == 0 or record.values < record.docs) return error.CorruptFile;
        const bytes = 28 + @as(u64, @intCast(record.key.len)) + if (record.child) |child| 20 + @as(u64, @intCast(child.registers.len)) else @as(u64, 0);
        if (bytes > self.max_disk -| self.disk) return error.QueryTooComplex;
        try budget.charge(@intCast(bytes));
        var header: [24]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], @intCast(record.key.len), .little);
        std.mem.writeInt(u32, header[4..8], record.root, .little);
        std.mem.writeInt(u64, header[8..16], record.docs, .little);
        std.mem.writeInt(u64, header[16..24], record.values, .little);
        var crc = checksum.Crc32.init();
        crc.update(&header);
        crc.update(record.key);
        try writer.interface.writeAll(&header);
        try writer.interface.writeAll(record.key);
        if (record.child) |child| {
            var child_header: [20]u8 = undefined;
            std.mem.writeInt(u64, child_header[0..8], child.matched, .little);
            std.mem.writeInt(u64, child_header[8..16], child.missing, .little);
            std.mem.writeInt(u32, child_header[16..20], @intCast(child.registers.len), .little);
            crc.update(&child_header);
            crc.update(child.registers);
            try writer.interface.writeAll(&child_header);
            try writer.interface.writeAll(child.registers);
        }
        var tail: [4]u8 = undefined;
        std.mem.writeInt(u32, &tail, crc.final(), .little);
        try writer.interface.writeAll(&tail);
        self.disk += bytes;
        run.bytes += bytes;
        run.records += 1;
        run.max_key = @max(run.max_key, record.key.len);
    }
    fn remove(self: *Runs, run: Run) !void {
        var buffer: [32]u8 = undefined;
        try self.directory.deleteFile(self.io, path(run.id, &buffer));
        self.disk -= run.bytes;
    }
    pub fn add(self: *Runs, records: []const Record, budget: anytype) !void {
        if (records.len == 0) return;
        var output = try self.create();
        {
            defer output.file.close(self.io);
            const buffer = try self.allocator.alloc(u8, 16 * 1024);
            defer self.allocator.free(buffer);
            var writer = output.file.writer(self.io, buffer);
            for (records, 0..) |record, i| {
                if (i > 0 and Record.order(records[i - 1], record) != .lt) return error.CorruptFile;
                try self.write(&writer, &output.run, record, budget);
            }
            try writer.interface.flush();
        }
        var run = output.run;
        for (&self.levels) |*level| {
            if (level.*) |previous| {
                run = try self.merge(previous, run, budget);
                level.* = null;
            } else {
                level.* = run;
                return;
            }
        }
        return error.QueryTooComplex;
    }
    pub fn finish(self: *Runs, budget: anytype) !?Run {
        var result: ?Run = null;
        for (&self.levels) |*level| if (level.*) |run| {
            result = if (result) |previous| try self.merge(previous, run, budget) else run;
            level.* = null;
        };
        return result;
    }
    pub fn reader(self: *Runs, run: Run) !Reader {
        var name: [32]u8 = undefined;
        const file = try self.directory.openFile(self.io, path(run.id, &name), .{});
        errdefer file.close(self.io);
        if ((try file.stat(self.io)).size != run.bytes) return error.CorruptFile;
        const buffer = try self.allocator.alloc(u8, 16 * 1024);
        return .{ .allocator = self.allocator, .stream = file.reader(self.io, buffer), .buffer = buffer, .run = run, .children = self.children };
    }
    fn merge(self: *Runs, left: Run, right: Run, budget: anytype) !Run {
        const merged = blk: {
            var first = try self.reader(left);
            defer first.deinit();
            var second = try self.reader(right);
            defer second.deinit();
            const buffer = try self.allocator.alloc(u8, 16 * 1024);
            defer self.allocator.free(buffer);
            var output = try self.create();
            {
                defer output.file.close(self.io);
                var writer = output.file.writer(self.io, buffer);
                var a = try first.next(budget);
                var b = try second.next(budget);
                while (a != null or b != null) {
                    const order = if (a == null) std.math.Order.gt else if (b == null) std.math.Order.lt else Record.order(a.?, b.?);
                    switch (order) {
                        .lt => {
                            try self.write(&writer, &output.run, a.?, budget);
                            a = try first.next(budget);
                        },
                        .gt => {
                            try self.write(&writer, &output.run, b.?, budget);
                            b = try second.next(budget);
                        },
                        .eq => {
                            var sum = a.?;
                            sum.docs = std.math.add(u64, sum.docs, b.?.docs) catch return error.NumericOverflow;
                            sum.values = std.math.add(u64, sum.values, b.?.values) catch return error.NumericOverflow;
                            if (sum.child) |*child| {
                                const other = b.?.child orelse return error.CorruptFile;
                                child.matched = std.math.add(u64, child.matched, other.matched) catch return error.NumericOverflow;
                                child.missing = std.math.add(u64, child.missing, other.missing) catch return error.NumericOverflow;
                                if (child.registers.len == 0) {
                                    child.registers = other.registers;
                                } else {
                                    // Both are views into live reader scratch. A nonempty
                                    // target makes the existing HLL merge allocation-free.
                                    const options = self.children[sum.root].?;
                                    var target = cardinality.Collector{ .options = options, .registers = child.registers };
                                    const source = cardinality.Collector{ .options = options, .registers = other.registers };
                                    try target.merge(self.allocator, &source, budget);
                                }
                            } else if (b.?.child != null) return error.CorruptFile;
                            try self.write(&writer, &output.run, sum, budget);
                            a = try first.next(budget);
                            b = try second.next(budget);
                        },
                    }
                }
                try writer.interface.flush();
            }
            break :blk output.run;
        };
        // Close input readers before removal, including on platforms that do
        // not permit unlinking an open file. The replacement is already closed.
        try self.remove(left);
        try self.remove(right);
        return merged;
    }
};

pub const Reader = struct {
    allocator: A,
    stream: std.Io.File.Reader,
    buffer: []u8,
    run: Run,
    children: []const ?cardinality.Options,
    offset: u64 = 0,
    seen: u64 = 0,
    root: u32 = 0,
    key: std.ArrayList(u8) = .empty,
    previous: std.ArrayList(u8) = .empty,
    registers: std.ArrayList(u8) = .empty,
    pub fn deinit(self: *Reader) void {
        self.stream.file.close(self.stream.io);
        self.allocator.free(self.buffer);
        self.key.deinit(self.allocator);
        self.previous.deinit(self.allocator);
        self.registers.deinit(self.allocator);
    }
    fn readAll(self: *Reader, bytes: []u8) !void {
        self.stream.interface.readSliceAll(bytes) catch |err| return switch (err) {
            error.EndOfStream => error.CorruptFile,
            error.ReadFailed => self.stream.err orelse error.ReadFailed,
        };
    }
    /// Record.key is borrowed until next/deinit.
    pub fn next(self: *Reader, budget: anytype) !?Record {
        if (self.seen == self.run.records) {
            if (self.offset != self.run.bytes) return error.CorruptFile;
            return null;
        }
        if (self.run.bytes -| self.offset < 28) return error.CorruptFile;
        var header: [24]u8 = undefined;
        try self.readAll(&header);
        const length = std.mem.readInt(u32, header[0..4], .little);
        if (length > self.run.max_key or length > self.run.bytes - self.offset - 28) return error.CorruptFile;
        const root = std.mem.readInt(u32, header[4..8], .little);
        const layout = if (self.children.len == 0) null else if (root < self.children.len) self.children[root] else return error.CorruptFile;
        try budget.charge(28 + @as(usize, length));
        std.mem.swap(std.ArrayList(u8), &self.key, &self.previous);
        try self.key.resize(self.allocator, length);
        try self.readAll(self.key.items);
        var crc = checksum.Crc32.init();
        crc.update(&header);
        crc.update(self.key.items);
        var child: ?Child = null;
        var bytes = 28 + @as(u64, length);
        if (layout) |options| {
            if (self.run.bytes - self.offset - bytes < 20) return error.CorruptFile;
            var child_header: [20]u8 = undefined;
            try self.readAll(&child_header);
            crc.update(&child_header);
            const size = std.mem.readInt(u32, child_header[16..20], .little);
            if ((size != 0 and size != @as(usize, 1) << options.precision) or size > self.run.bytes - self.offset - bytes - 20) return error.CorruptFile;
            try budget.charge(20 + @as(usize, size));
            try self.registers.resize(self.allocator, size);
            try self.readAll(self.registers.items);
            crc.update(self.registers.items);
            for (self.registers.items) |rank| if (rank > 65 - @as(u8, options.precision)) return error.CorruptFile;
            child = .{ .matched = std.mem.readInt(u64, child_header[0..8], .little), .missing = std.mem.readInt(u64, child_header[8..16], .little), .registers = self.registers.items };
            if (child.?.missing > child.?.matched) return error.CorruptFile;
            bytes += 20 + @as(u64, size);
        }
        var tail: [4]u8 = undefined;
        try self.readAll(&tail);
        if (crc.final() != std.mem.readInt(u32, &tail, .little)) return error.CorruptFile;
        const record = Record{ .root = root, .key = self.key.items, .docs = std.mem.readInt(u64, header[8..16], .little), .values = std.mem.readInt(u64, header[16..24], .little), .child = child };
        if (record.docs == 0 or record.values < record.docs) return error.CorruptFile;
        if (child) |value| if (value.matched != record.docs) return error.CorruptFile;
        if (self.seen != 0 and (record.root < self.root or (record.root == self.root and !std.mem.lessThan(u8, self.previous.items, record.key)))) return error.CorruptFile;
        self.root = record.root;
        self.offset += bytes;
        self.seen += 1;
        return record;
    }
};

test "external spill rejects damaged runs and serialized native handles" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var runs = try Runs.init(a, io, .{ .directory = temporary.dir });
    defer runs.close() catch @panic("spill cleanup failed");
    var budget = struct {
        pub fn charge(_: *@This(), _: usize) !void {}
    }{};
    try runs.add(&.{.{ .root = 0, .key = "x", .docs = 1, .values = 1 }}, &budget);
    const run = (try runs.finish(&budget)).?;
    var buffer: [32]u8 = undefined;
    const path = Runs.path(run.id, &buffer);
    var bytes: [29]u8 = undefined;
    {
        const file = try runs.directory.openFile(io, path, .{});
        defer file.close(io);
        try std.testing.expectEqual(bytes.len, try file.readPositionalAll(io, &bytes, 0));
    }
    bytes[24] ^= 1;
    {
        const file = try runs.directory.createFile(io, path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, &bytes);
    }
    var reader = try runs.reader(run);
    defer reader.deinit();
    try std.testing.expectError(error.CorruptFile, reader.next(&budget));
    try std.testing.expectError(error.UnexpectedToken, std.json.parseFromSlice(Options, a, "{\"directory\":0}", .{}));
}

test "external spill rejects invalid HLL ranks and child document counts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var runs = try Runs.init(a, io, .{ .directory = temporary.dir });
    defer runs.close() catch @panic("spill cleanup failed");
    runs.children = &.{.{ .mode = .hll, .precision = 4 }};
    var budget = struct {
        pub fn charge(_: *@This(), _: usize) !void {}
    }{};
    var registers: [16]u8 = @splat(0);
    for (0..2) |case| {
        registers[0] = if (case == 0) 62 else 1;
        try runs.add(&.{.{ .root = 0, .key = "x", .docs = 1, .values = 1, .child = .{ .matched = if (case == 0) 1 else 2, .missing = 0, .registers = &registers } }}, &budget);
        const run = (try runs.finish(&budget)).?;
        var reader = try runs.reader(run);
        defer reader.deinit();
        try std.testing.expectError(error.CorruptFile, reader.next(&budget));
    }
}

test "external spill cancellation keeps source runs until owner cleanup" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    var runs = try Runs.init(a, io, .{ .directory = temporary.dir });
    var closed = false;
    defer if (!closed) runs.close() catch @panic("spill cleanup failed");
    var budget = struct {
        cancelled: bool = false,
        pub fn charge(self: *@This(), _: usize) !void {
            if (self.cancelled) return error.SearchCancelled;
        }
    }{};
    const records = [_]Record{.{ .root = 0, .key = "x", .docs = 1, .values = 1 }};
    try runs.add(&records, &budget);
    const source = runs.levels[0].?;
    budget.cancelled = true;
    try std.testing.expectError(error.SearchCancelled, runs.add(&records, &budget));
    // The replacement failed after creation. The prior complete run survives.
    {
        var reader = try runs.reader(source);
        defer reader.deinit();
        budget.cancelled = false;
        try std.testing.expectEqualStrings("x", (try reader.next(&budget)).?.key);
    }
    closed = true;
    try runs.close();
    var files = temporary.dir.iterate();
    try std.testing.expectEqual(null, try files.next(io));
}
