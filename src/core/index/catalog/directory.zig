//! 인덱스 디렉토리 추상화: 파일 I/O + 원자적 매니페스트 교체.
//!
//! 레이아웃:
//!   <root>/meta.json              현재 매니페스트 (atomic rename으로 교체)
//!   <root>/segments/<segid>.<ext> 세그먼트 파일들 (term/idx/pos/fieldnorm/store/del)
//!   <root>/tmp/                   원자 쓰기 스테이징

const formats_mod = @import("../../storage/formats.zig");
const io_codec = @import("../../storage/io.zig");
const checksum_mod = @import("../../storage/checksum.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
const ReadSize = union(enum) { unbounded, exact: usize, max: usize };

pub const ext_term = "term";
pub const ext_idx = "idx";
pub const ext_pos = "pos";
pub const ext_fieldnorm = "fieldnorm";
pub const ext_store = "store";
pub const ext_column = "column";
pub const ext_numeric_lists = "numlist";
pub const ext_vector = "vector";
pub const ext_graph = "hnsw";
pub const ext_term_stats = "tstats";
pub const ext_offsets = "offsets";
pub const ext_binary = "bincol";
pub const ext_strings = "strcol";
pub const ext_presence = "presence";
const manifest_max_bytes: usize = 512 * 1024 * 1024;

/// Stable advisory lock inode: never rename/delete this file while the index is in use.
pub const SnapshotGuard = struct {
    file: ?std.Io.File = null,
    io: std.Io,
    pub fn deinit(self: *SnapshotGuard) void {
        if (self.file) |f| {
            f.unlock(self.io);
            f.close(self.io);
        }
        self.* = undefined;
    }
};

/// Ref-counted 1-byte-aligned immutable byte buffer for pure-Zig `.ram` directories.
pub const RamBlob = struct {
    allocator: Allocator,
    references: std.atomic.Value(usize) = .init(1),
    bytes: []u8,

    pub fn createOwned(a: Allocator, owned_bytes: []u8) !*RamBlob {
        const self = try a.create(RamBlob);
        self.* = .{ .allocator = a, .bytes = owned_bytes };
        return self;
    }

    pub fn createCopy(a: Allocator, src: []const u8) !*RamBlob {
        const dup = try a.dupe(u8, src);
        errdefer a.free(dup);
        return createOwned(a, dup);
    }

    pub fn retain(self: *RamBlob) error{TooManyReaders}!*RamBlob {
        var count = self.references.load(.monotonic);
        while (true) {
            if (count == std.math.maxInt(usize)) return error.TooManyReaders;
            if (self.references.cmpxchgWeak(count, count + 1, .monotonic, .monotonic)) |actual| count = actual else return self;
        }
    }

    pub fn release(self: *RamBlob) void {
        const old = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(old != 0);
        if (old != 1) return;
        const a = self.allocator;
        a.free(self.bytes);
        self.* = undefined;
        a.destroy(self);
    }
};

/// Pure-Zig thread-safe in-memory directory store (exact 1-byte aligned slices,
/// zero 4 KiB page padding and zero OS syscalls).
pub const RamStore = struct {
    allocator: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    references: std.atomic.Value(usize) = .init(1),
    total_bytes: std.atomic.Value(usize) = .init(0),
    files: std.StringHashMapUnmanaged(*RamBlob) = .empty,

    pub fn create(a: Allocator, io: std.Io) !*RamStore {
        const self = try a.create(RamStore);
        self.* = .{ .allocator = a, .io = io };
        return self;
    }

    pub fn retain(self: *RamStore) error{TooManyReaders}!*RamStore {
        var count = self.references.load(.monotonic);
        while (true) {
            if (count == std.math.maxInt(usize)) return error.TooManyReaders;
            if (self.references.cmpxchgWeak(count, count + 1, .monotonic, .monotonic)) |actual| count = actual else return self;
        }
    }

    pub fn release(self: *RamStore) void {
        const old = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(old != 0);
        if (old != 1) return;
        const a = self.allocator;
        var it = self.files.iterator();
        while (it.next()) |entry| {
            a.free(entry.key_ptr.*);
            entry.value_ptr.*.release();
        }
        self.files.deinit(a);
        self.* = undefined;
        a.destroy(self);
    }

    pub fn totalBytes(self: *const RamStore) usize {
        return self.total_bytes.load(.acquire);
    }

    /// Transfers ownership of `blob` on success; caller retains it on error.
    pub fn putOwned(self: *RamStore, name: []const u8, blob: *RamBlob, exclusive: bool) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (exclusive and self.files.contains(name)) return error.PathAlreadyExists;
        const gop = try self.files.getOrPut(self.allocator, name);
        if (gop.found_existing) {
            const old = gop.value_ptr.*;
            gop.value_ptr.* = blob;
            _ = self.total_bytes.fetchSub(old.bytes.len, .acq_rel);
            _ = self.total_bytes.fetchAdd(blob.bytes.len, .acq_rel);
            old.release();
        } else {
            const owned_name = self.allocator.dupe(u8, name) catch |err| {
                _ = self.files.remove(name);
                return err;
            };
            gop.key_ptr.* = owned_name;
            gop.value_ptr.* = blob;
            _ = self.total_bytes.fetchAdd(blob.bytes.len, .acq_rel);
        }
    }

    pub fn get(self: *RamStore, name: []const u8) error{TooManyReaders}!?*RamBlob {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const blob = self.files.get(name) orelse return null;
        return try blob.retain();
    }

    pub fn contains(self: *RamStore, name: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.files.contains(name);
    }

    pub fn size(self: *RamStore, name: []const u8) ?u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const blob = self.files.get(name) orelse return null;
        return blob.bytes.len;
    }

    pub fn delete(self: *RamStore, name: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const kv = self.files.fetchRemove(name) orelse return false;
        _ = self.total_bytes.fetchSub(kv.value.bytes.len, .acq_rel);
        self.allocator.free(kv.key);
        kv.value.release();
        return true;
    }

    pub fn rename(self: *RamStore, from: []const u8, to: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const src_kv = self.files.fetchRemove(from) orelse return error.FileNotFound;
        errdefer {
            self.files.putAssumeCapacity(src_kv.key, src_kv.value);
        }
        const gop = try self.files.getOrPut(self.allocator, to);
        if (gop.found_existing) {
            const old = gop.value_ptr.*;
            gop.value_ptr.* = src_kv.value;
            _ = self.total_bytes.fetchSub(old.bytes.len, .acq_rel);
            old.release();
            self.allocator.free(src_kv.key);
        } else {
            const owned_to = self.allocator.dupe(u8, to) catch |err| {
                _ = self.files.remove(to);
                return err;
            };
            gop.key_ptr.* = owned_to;
            gop.value_ptr.* = src_kv.value;
            self.allocator.free(src_kv.key);
        }
    }

    pub fn isSegmentsEmpty(self: *RamStore) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var it = self.files.keyIterator();
        while (it.next()) |key| {
            if (std.mem.startsWith(u8, key.*, "segments/")) return false;
        }
        return true;
    }

    pub fn clearSegments(self: *RamStore) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Remove in-place without allocating so OOM rollback (`output.cleanupExclusive`)
        // can never leak unpublished segment blobs. Safe under Zig 0.18's
        // HashMapUnmanaged tombstone-in-place `removeByPtr` + pre-incremented Iterator.
        var it = self.files.iterator();
        while (it.next()) |entry| {
            if (!std.mem.startsWith(u8, entry.key_ptr.*, "segments/")) continue;
            const key = entry.key_ptr.*;
            const value = entry.value_ptr.*;
            self.files.removeByPtr(entry.key_ptr);
            _ = self.total_bytes.fetchSub(value.bytes.len, .acq_rel);
            self.allocator.free(key);
            value.release();
        }
    }

    pub fn listSegmentFiles(self: *RamStore, gpa: Allocator) ![][]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |n| gpa.free(n);
            list.deinit(gpa);
        }
        var it = self.files.keyIterator();
        while (it.next()) |key| {
            if (!std.mem.startsWith(u8, key.*, "segments/")) continue;
            const name = try gpa.dupe(u8, key.*["segments/".len..]);
            errdefer gpa.free(name);
            try list.append(gpa, name);
        }
        return list.toOwnedSlice(gpa);
    }
};

/// Read-only `(segid, ext)` resolver so callers can back a Core `Directory`
/// directly with content-addressed storage without building hardlink alias trees.
pub const SegmentResolver = struct {
    pub const LinkSource = struct {
        dir: std.Io.Dir,
        sub_path: []const u8,
    };
    context: *anyopaque,
    retain: *const fn (*anyopaque) error{TooManyReaders}!void,
    release: *const fn (*anyopaque) void,
    open_file: *const fn (*anyopaque, segid: []const u8, ext: []const u8) anyerror!std.Io.File,
    file_size: *const fn (*anyopaque, segid: []const u8, ext: []const u8) anyerror!u64,
    link_source: ?*const fn (*anyopaque, segid: []const u8, ext: []const u8, path_buf: []u8) ?LinkSource = null,
};

/// Read-only handle to a single immutable segment file across `.disk`, `.ram`,
/// and `.resolver` backends.
pub const SegmentFile = union(enum) {
    ram: *RamBlob,
    file: struct { io: std.Io, file: std.Io.File },

    pub fn close(self: *SegmentFile) void {
        switch (self.*) {
            .ram => |blob| blob.release(),
            .file => |f| f.file.close(f.io),
        }
        self.* = undefined;
    }

    pub fn length(self: *const SegmentFile) !u64 {
        return switch (self.*) {
            .ram => |blob| blob.bytes.len,
            .file => |f| try f.file.length(f.io),
        };
    }

    pub fn slice(self: *const SegmentFile) ?[]const u8 {
        return switch (self.*) {
            .ram => |blob| blob.bytes,
            .file => null,
        };
    }

    pub fn readPositionalAll(self: *const SegmentFile, buf: []u8, offset: u64) !usize {
        switch (self.*) {
            .ram => |blob| {
                if (offset >= blob.bytes.len) return 0;
                const off: usize = @intCast(offset);
                const n = @min(buf.len, blob.bytes.len - off);
                @memcpy(buf[0..n], blob.bytes[off .. off + n]);
                return n;
            },
            .file => |f| return f.file.readPositionalAll(f.io, buf, offset),
        }
    }
};

/// Random-access block reader over an immutable segment file. Uses zero-copy
/// slices on `.ram` and memory-mapped `.disk`, or positional file reads when
/// `Directory.paged_blocks` is set so large block-structured files never need
/// whole-file memory maps.
pub const BlockReader = struct {
    backing: union(enum) {
        empty,
        mapped: MappedFile,
        file: struct { io: std.Io, file: std.Io.File, size: u64 },
    } = .empty,

    pub fn len(self: *const BlockReader) u64 {
        return switch (self.backing) {
            .empty => 0,
            .mapped => |*m| m.bytes().len,
            .file => |f| f.size,
        };
    }

    pub fn slice(self: *const BlockReader) ?[]const u8 {
        return switch (self.backing) {
            .empty => &.{},
            .mapped => |*m| m.bytes(),
            .file => null,
        };
    }

    pub fn byteSource(self: *const BlockReader) io_codec.ByteSource {
        return switch (self.backing) {
            .empty => .{ .slice = &.{} },
            .mapped => |*m| .{ .slice = m.bytes() },
            .file => |f| .{ .file = .{ .io = f.io, .file = f.file, .size = f.size } },
        };
    }

    pub fn isMapped(self: *const BlockReader) bool {
        return switch (self.backing) {
            .mapped => |m| m.map != null,
            else => false,
        };
    }

    pub fn supportsPageAdvice(self: *const BlockReader) bool {
        return switch (self.backing) {
            .mapped => |*m| m.supportsPageAdvice(),
            else => false,
        };
    }

    pub fn advisePage(self: *const BlockReader, offset: u64) void {
        switch (self.backing) {
            .mapped => |*m| m.advisePage(offset),
            else => {},
        }
    }

    pub fn readExactAt(self: *const BlockReader, buf: []u8, offset: u64) !void {
        switch (self.backing) {
            .empty => if (buf.len != 0 or offset != 0) return error.CorruptFile,
            .mapped => |*m| {
                const data = m.bytes();
                const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
                if (start > data.len or buf.len > data.len - start) return error.CorruptFile;
                @memcpy(buf, data[start .. start + buf.len]);
            },
            .file => |f| {
                if (offset > f.size or buf.len > f.size - offset) return error.CorruptFile;
                if (buf.len == 0) return;
                if (try f.file.readPositionalAll(f.io, buf, offset) != buf.len) return error.CorruptFile;
            },
        }
    }

    pub fn close(self: *BlockReader) void {
        switch (self.backing) {
            .empty => {},
            .mapped => |*m| m.destroy(),
            .file => |f| f.file.close(f.io),
        }
        self.backing = .empty;
    }
};

/// Borrowed resource admission for an exclusive output namespace. Disk credit
/// belongs to the namespace owner through actual deletion; mapping credit ends
/// only after unmap. Context outlives every derived reader/mapping and callback
/// is thread-safe. No execution or publication policy is implied.
pub const Admission = struct {
    pub const Kind = enum { disk, mapping };
    context: *anyopaque,
    acquire: *const fn (*anyopaque, Kind, u64) anyerror!void,
    release_mapping: *const fn (*anyopaque, u64) void,
};

/// Segment completion only. Manifest/WAL publication always keeps its stable
/// contract. Rebuildable output must not be used as a durable recovery receipt.
pub const OutputPersistence = enum { stable, rebuildable };

pub const Directory = struct {
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir = .{ .handle = undefined },
    shared: ?*Shared = null,
    ram: ?*RamStore = null,
    resolver: ?SegmentResolver = null,
    paged_blocks: bool = false,
    resources: ?Admission = null,
    output_persistence: OutputPersistence = .stable,
    /// Optional borrowed failure harness. Must be thread-safe when used by workers.
    fault: ?Fault = null,
    const Shared = struct {
        allocator: Allocator,
        io: std.Io,
        handle: std.Io.Dir,
        references: std.atomic.Value(usize) = .init(1),
        fn retain(self: *Shared) error{TooManyReaders}!void {
            var count = self.references.load(.monotonic);
            while (true) {
                if (count == std.math.maxInt(usize)) return error.TooManyReaders;
                if (self.references.cmpxchgWeak(count, count + 1, .monotonic, .monotonic)) |actual| count = actual else return;
            }
        }
        fn release(self: *Shared) void {
            const old = self.references.fetchSub(1, .acq_rel);
            std.debug.assert(old != 0);
            if (old != 1) return;
            self.handle.close(self.io);
            self.allocator.destroy(self);
        }
    };
    pub fn sharedHeapBytes() usize {
        return @sizeOf(Shared);
    }
    pub fn isRam(self: *const Directory) bool {
        return self.ram != null;
    }
    pub fn ramStore(self: *const Directory) ?*RamStore {
        return self.ram;
    }
    /// Exclusive owning Directory, before publishing any borrowed views.
    /// Allocation failure leaves the original raw handle owned by the caller.
    /// The allocator and IO contexts outlive the last shared reference.
    pub fn ensureShared(self: *Directory, a: Allocator) !void {
        if (self.ram != null or self.resolver != null) return;
        if (self.shared != null) return;
        const owner = try a.create(Shared);
        owner.* = .{ .allocator = a, .io = self.io, .handle = self.dir };
        self.shared = owner;
    }
    /// Independent owned access. Shared handles retain only their directory
    /// owner, never a reader/base or its segment set. A raw borrow first needs
    /// its own handle; the explicit allocator must survive the returned owner.
    pub fn share(self: *const Directory, a: Allocator) !Directory {
        var result = self.*;
        result.gpa = a;
        if (self.ram) |store| {
            _ = try store.retain();
            return result;
        }
        if (self.resolver) |res| {
            try res.retain(res.context);
            return result;
        }
        if (self.shared) |owner| {
            try owner.retain();
        } else {
            result.dir = try self.dir.openDir(self.io, ".", .{});
            errdefer result.dir.close(self.io);
            try result.ensureShared(a);
        }
        return result;
    }
    pub const Phase = enum { segment_created, segment_written, segment_synced, manifest_staged, manifest_published, reclaim };
    pub const Fault = struct { ctx: *anyopaque, check: *const fn (*anyopaque, Phase) anyerror!void };

    fn checkpoint(self: *Directory, phase: Phase) !void {
        if (self.fault) |fault| try fault.check(fault.ctx, phase);
    }

    /// Open an existing directory. The manifest consumer decides whether a
    /// missing index is an error, so it reads `meta.json` exactly once.
    pub fn open(gpa: Allocator, io: std.Io, path: []const u8) !Directory {
        var cwd = std.Io.Dir.cwd();
        const dir = try cwd.openDir(io, path, .{});
        return .{ .gpa = gpa, .io = io, .dir = dir };
    }

    /// 새 인덱스 디렉토리 생성 (부모 포함).
    pub fn create(gpa: Allocator, io: std.Io, path: []const u8) !Directory {
        var cwd = std.Io.Dir.cwd();
        const dir = try cwd.createDirPathOpen(io, path, .{});
        return .{ .gpa = gpa, .io = io, .dir = dir };
    }

    /// Pure-Zig in-memory directory with its own ref-counted `RamStore`.
    pub fn createRam(gpa: Allocator, io: std.Io) !Directory {
        const store = try RamStore.create(gpa, io);
        return .{ .gpa = gpa, .io = io, .ram = store };
    }

    /// Borrow/retain an existing `RamStore` as a Core `Directory`.
    pub fn fromRam(gpa: Allocator, io: std.Io, store: *RamStore) !Directory {
        _ = try store.retain();
        return .{ .gpa = gpa, .io = io, .ram = store };
    }

    /// Read-only virtual `Directory` backed by a caller-supplied `(segid, ext)` resolver.
    pub fn fromResolver(gpa: Allocator, io: std.Io, resolver: SegmentResolver) !Directory {
        try resolver.retain(resolver.context);
        return .{ .gpa = gpa, .io = io, .resolver = resolver };
    }

    pub fn close(self: *Directory) void {
        if (self.ram) |store| {
            store.release();
            self.ram = null;
        } else if (self.resolver) |res| {
            res.release(res.context);
            self.resolver = null;
        } else if (self.shared) |owner| {
            owner.release();
            self.shared = null;
        } else {
            self.dir.close(self.io);
        }
    }

    pub fn linkSource(self: *const Directory, segid: []const u8, ext: []const u8, path_buf: []u8) ?SegmentResolver.LinkSource {
        if (self.ram != null) return null;
        if (self.resolver) |res| {
            if (res.link_source) |fn_ptr| return fn_ptr(res.context, segid, ext, path_buf);
            return null;
        }
        const path = std.fmt.bufPrint(path_buf, "segments/{s}.{s}", .{ segid, ext }) catch return null;
        return .{ .dir = self.dir, .sub_path = path };
    }

    fn openRawSegmentFile(self: *const Directory, segid: []const u8, ext: []const u8) !std.Io.File {
        if (self.resolver) |res| return res.open_file(res.context, segid, ext);
        var name_buf: [272]u8 = undefined;
        const name = try segmentFileName(&name_buf, segid, ext);
        return self.dir.openFile(self.io, name, .{ .mode = .read_only });
    }

    pub fn openSegmentFile(self: *const Directory, segid: []const u8, ext: []const u8) !SegmentFile {
        if (self.ram) |store| {
            var name_buf: [272]u8 = undefined;
            const name = try segmentFileName(&name_buf, segid, ext);
            const blob = (try store.get(name)) orelse return error.FileNotFound;
            return .{ .ram = blob };
        }
        return .{ .file = .{ .io = self.io, .file = try self.openRawSegmentFile(segid, ext) } };
    }

    pub fn segmentFileSize(self: *const Directory, segid: []const u8, ext: []const u8) !u64 {
        if (self.ram) |store| {
            var name_buf: [272]u8 = undefined;
            const name = try segmentFileName(&name_buf, segid, ext);
            return store.size(name) orelse error.FileNotFound;
        }
        if (self.resolver) |res| return res.file_size(res.context, segid, ext);
        var name_buf: [272]u8 = undefined;
        const name = try segmentFileName(&name_buf, segid, ext);
        return (try self.dir.statFile(self.io, name, .{})).size;
    }

    pub const FileCrc = struct { bytes: u64, crc32: u32 };

    /// Compute `(bytes, crc32)` for an immutable segment file without whole-file `mmap`.
    pub fn segmentFileCrc32(self: *const Directory, segid: []const u8, ext: []const u8) !FileCrc {
        if (self.ram) |store| {
            var name_buf: [272]u8 = undefined;
            const name = try segmentFileName(&name_buf, segid, ext);
            const blob = (try store.get(name)) orelse return error.FileNotFound;
            defer blob.release();
            return .{ .bytes = blob.bytes.len, .crc32 = checksum_mod.Crc32.hash(blob.bytes) };
        }
        const file = try self.openRawSegmentFile(segid, ext);
        defer file.close(self.io);
        const total = try file.length(self.io);
        var hash = checksum_mod.Crc32.init();
        var buf: [64 * 1024]u8 = undefined;
        var off: u64 = 0;
        while (off < total) {
            const want: usize = @intCast(@min(@as(u64, buf.len), total - off));
            const got = try file.readPositionalAll(self.io, buf[0..want], off);
            if (got != want) return error.CorruptFile;
            hash.update(buf[0..got]);
            off += got;
        }
        return .{ .bytes = total, .crc32 = hash.final() };
    }

    /// Open a block-oriented random-access reader. Uses zero-copy `MappedFile`
    /// on `.ram` and plaintext disk, or positional file reads when `paged_blocks` is set.
    pub fn openBlockReader(self: *const Directory, segid: []const u8, ext: []const u8) !BlockReader {
        return self.openBlockReaderMode(segid, ext, false);
    }

    /// Like `openBlockReader`, with `force_paged = true` opting disk files into
    /// zero-`mmap` positional reads even when `Directory.paged_blocks` is false
    /// (e.g. `vector_index.on_disk = true` original vectors).
    pub fn openBlockReaderMode(self: *const Directory, segid: []const u8, ext: []const u8, force_paged: bool) !BlockReader {
        if (self.ram != null or (!self.paged_blocks and !force_paged)) {
            const mapped = try self.mapSegmentFile(segid, ext);
            return .{ .backing = .{ .mapped = mapped } };
        }
        const file = try self.openRawSegmentFile(segid, ext);
        errdefer file.close(self.io);
        const size = try file.length(self.io);
        if (size == 0) {
            file.close(self.io);
            return .{ .backing = .empty };
        }
        return .{ .backing = .{ .file = .{ .io = self.io, .file = file, .size = size } } };
    }

    pub fn isSegmentsEmpty(self: *Directory) !bool {
        if (self.ram) |store| return store.isSegmentsEmpty();
        if (self.resolver != null) return error.ReadOnlyFileSystem;
        var segments = try self.dir.openDir(self.io, "segments", .{ .iterate = true });
        defer segments.close(self.io);
        var entries = segments.iterate();
        return (try entries.next(self.io)) == null;
    }

    pub fn clearSegments(self: *Directory) void {
        if (self.ram) |store| {
            store.clearSegments();
            return;
        }
        if (self.resolver != null) return;
        var seg_dir = self.dir.openDir(self.io, "segments", .{ .iterate = true }) catch return;
        defer seg_dir.close(self.io);
        var it = seg_dir.iterate();
        while (it.next(self.io) catch return) |entry| seg_dir.deleteFile(self.io, entry.name) catch {};
    }

    pub const Staging = enum { linked, copied };
    /// Stage one immutable file under a new name without replacing caller data.
    /// A completed file is owned by the caller; failure removes only this output.
    /// This does not establish a directory/source durability receipt.
    pub fn stageImmutableFile(self: *Directory, source: *const Directory, source_id: []const u8, target_id: []const u8, ext: []const u8) !Staging {
        if (self.resolver != null) return error.ReadOnlyFileSystem;
        var src_buffer: [272]u8 = undefined;
        var dst_buffer: [272]u8 = undefined;
        const dst = try segmentFileName(&dst_buffer, target_id, ext);
        const file_size = try source.segmentFileSize(source_id, ext);
        if (self.resources) |resources| {
            try resources.acquire(resources.context, .disk, file_size);
        }
        if (self.ram) |dst_store| {
            const staged: Staging = if (source.ram) |src_store| blk_r: {
                const src = try segmentFileName(&src_buffer, source_id, ext);
                const blob = (try src_store.get(src)) orelse return error.FileNotFound;
                errdefer blob.release();
                try dst_store.putOwned(dst, blob, true);
                break :blk_r .linked;
            } else blk_f: {
                var sf = try source.openSegmentFile(source_id, ext);
                defer sf.close();
                const len = std.math.cast(usize, file_size) orelse return error.FileTooLarge;
                const copy = try dst_store.allocator.alloc(u8, len);
                var copy_owned = true;
                errdefer if (copy_owned) dst_store.allocator.free(copy);
                if (try sf.readPositionalAll(copy, 0) != len) return error.CorruptIndex;
                const blob = try RamBlob.createOwned(dst_store.allocator, copy);
                copy_owned = false;
                errdefer blob.release();
                try dst_store.putOwned(dst, blob, true);
                break :blk_f .copied;
            };
            errdefer _ = dst_store.delete(dst);
            try self.checkpoint(.segment_created);
            try self.checkpoint(.segment_written);
            if (self.output_persistence == .stable) try self.checkpoint(.segment_synced);
            return staged;
        }
        const staged: Staging = result: {
            if (source.ram) |src_store| {
                const src = try segmentFileName(&src_buffer, source_id, ext);
                const blob = (try src_store.get(src)) orelse return error.FileNotFound;
                defer blob.release();
                const df = try self.dir.createFile(self.io, dst, .{ .exclusive = true });
                errdefer self.dir.deleteFile(self.io, dst) catch {};
                defer df.close(self.io);
                try df.writeStreamingAll(self.io, blob.bytes);
                if (self.output_persistence == .stable) try df.sync(self.io);
                break :result .copied;
            }
            if (source.io.vtable == self.io.vtable) {
                if (source.linkSource(source_id, ext, &src_buffer)) |ls| {
                    var link_ok = true;
                    ls.dir.hardLink(ls.sub_path, self.dir, dst, self.io, .{}) catch |err| switch (err) {
                        error.CrossDevice, error.OperationUnsupported, error.LinkQuotaExceeded => link_ok = false,
                        else => return err,
                    };
                    if (link_ok) break :result .linked;
                }
            }
            var sf = try source.openSegmentFile(source_id, ext);
            defer sf.close();
            const df = try self.dir.createFile(self.io, dst, .{ .exclusive = true });
            errdefer self.dir.deleteFile(self.io, dst) catch {};
            defer df.close(self.io);
            var copy_buf: [16 * 1024]u8 = undefined;
            var off: u64 = 0;
            while (true) {
                const n = try sf.readPositionalAll(&copy_buf, off);
                if (n == 0) break;
                try df.writeStreamingAll(self.io, copy_buf[0..n]);
                off += n;
            }
            if (self.output_persistence == .stable) try df.sync(self.io);
            break :result .copied;
        };
        errdefer self.dir.deleteFile(self.io, dst) catch {};
        try self.checkpoint(.segment_created);
        try self.checkpoint(.segment_written);
        if (staged == .copied and self.output_persistence == .stable) try self.checkpoint(.segment_synced);
        return staged;
    }

    /// Shared from manifest read through all file opens; exclusive only while GC removes files.
    /// Initial creation may acquire the persistent sentinel lazily; published snapshots
    /// retain it for coordinated opens and GC. Unsupported locks return an error.
    pub fn snapshotGuard(self: *Directory, mode: std.Io.File.Lock) !SnapshotGuard {
        if (self.ram != null or self.resolver != null) return .{ .file = null, .io = self.io };
        const file = self.dir.openFile(self.io, "snapshot.lock", .{ .mode = .read_only }) catch |err| switch (err) {
            error.FileNotFound => try self.dir.createFile(self.io, "snapshot.lock", .{ .read = true, .truncate = false }),
            else => return err,
        };
        errdefer file.close(self.io);
        try file.lock(self.io, mode);
        return .{ .file = file, .io = self.io };
    }

    /// 스토리지 하위 디렉토리 보장 (segments/, tmp/)
    pub fn ensureLayout(self: *Directory) !void {
        if (self.ram != null) return;
        if (self.resolver != null) return error.ReadOnlyFileSystem;
        try self.dir.createDirPath(self.io, "segments");
        try self.dir.createDirPath(self.io, "tmp");
    }

    fn segmentFileName(buf: *[272]u8, segid: []const u8, ext: []const u8) error{NameTooLong}![]const u8 {
        return std.fmt.bufPrint(buf, "segments/{s}.{s}", .{ segid, ext }) catch return error.NameTooLong;
    }

    /// Create an immutable segment/generation file; never truncate an existing name.
    pub fn writeSegmentFile(self: *Directory, segid: []const u8, ext: []const u8, bytes: []const u8) !void {
        if (self.resolver != null) return error.ReadOnlyFileSystem;
        if (self.resources) |resources| try resources.acquire(resources.context, .disk, bytes.len);
        var name_buf: [272]u8 = undefined;
        const name = try segmentFileName(&name_buf, segid, ext);
        if (self.ram) |store| {
            if (store.contains(name)) return error.PathAlreadyExists;
            const blob = try RamBlob.createCopy(store.allocator, bytes);
            var blob_owned = true;
            errdefer if (blob_owned) blob.release();
            try self.checkpoint(.segment_created);
            try store.putOwned(name, blob, true);
            blob_owned = false;
            try self.checkpoint(.segment_written);
            if (self.output_persistence == .stable) try self.checkpoint(.segment_synced);
            return;
        }
        const file = try self.dir.createFile(self.io, name, .{ .exclusive = true });
        errdefer file.close(self.io);
        try self.checkpoint(.segment_created);
        try file.writeStreamingAll(self.io, bytes);
        try self.checkpoint(.segment_written);
        if (self.output_persistence == .stable) {
            try file.sync(self.io);
            try self.checkpoint(.segment_synced);
        }
        file.close(self.io);
    }

    /// Persist names of already-synced immutable segment files before a
    /// manifest or WAL view makes those names recoverable.
    pub fn syncSegmentDirectory(self: *Directory) !void {
        if (self.ram != null or self.resolver != null) return;
        const segments_file = try self.dir.openFile(self.io, "segments", .{ .mode = .read_only, .allow_directory = true });
        defer segments_file.close(self.io);
        try segments_file.sync(self.io);
    }

    /// False means only FileNotFound. Other read failures must not skip integrity checks.
    pub fn segmentFileExists(self: *Directory, segid: []const u8, ext: []const u8) !bool {
        if (self.ram) |store| {
            var name_buf: [272]u8 = undefined;
            return store.contains(try segmentFileName(&name_buf, segid, ext));
        }
        if (self.resolver) |res| {
            _ = res.file_size(res.context, segid, ext) catch |err| switch (err) {
                error.FileNotFound => return false,
                else => return err,
            };
            return true;
        }
        var name_buf: [272]u8 = undefined;
        const name = try segmentFileName(&name_buf, segid, ext);
        const file = self.dir.openFile(self.io, name, .{ .mode = .read_only }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        file.close(self.io);
        return true;
    }

    pub fn deleteSegmentFile(self: *Directory, segid: []const u8, ext: []const u8) void {
        self.deleteSegmentFileChecked(segid, ext) catch {};
    }

    pub fn deleteSegmentFileChecked(self: *Directory, segid: []const u8, ext: []const u8) !void {
        if (self.resolver != null) return error.ReadOnlyFileSystem;
        try self.checkpoint(.reclaim);
        var name_buf: [272]u8 = undefined;
        const name = try segmentFileName(&name_buf, segid, ext);
        if (self.ram) |store| {
            _ = store.delete(name);
            return;
        }
        self.dir.deleteFile(self.io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    fn readSegmentFileAllocBounded(self: *const Directory, gpa: Allocator, segid: []const u8, ext: []const u8, size: ReadSize) ![]u8 {
        if (self.ram) |store| {
            var name_buf: [272]u8 = undefined;
            const name = try segmentFileName(&name_buf, segid, ext);
            const blob = (try store.get(name)) orelse return error.FileNotFound;
            defer blob.release();
            switch (size) {
                .unbounded => {},
                .exact => |expected| if (blob.bytes.len != expected) return error.CorruptFile,
                .max => |maximum| if (blob.bytes.len > maximum) return error.CorruptFile,
            }
            return gpa.dupe(u8, blob.bytes);
        }
        const file = try self.openRawSegmentFile(segid, ext);
        defer file.close(self.io);
        const file_len = try file.length(self.io);
        switch (size) {
            .unbounded => {},
            .exact => |expected| if (file_len != expected) return error.CorruptFile,
            .max => |maximum| if (file_len > maximum) return error.CorruptFile,
        }
        const len = std.math.cast(usize, file_len) orelse return error.FileTooLarge;
        const buf = try gpa.alloc(u8, len);
        errdefer gpa.free(buf);
        if (try file.readPositionalAll(self.io, buf, 0) != buf.len) return error.CorruptIndex;
        return buf;
    }

    /// 파일 전체를 읽어 할당 반환.
    pub fn readSegmentFileAlloc(self: *const Directory, gpa: Allocator, segid: []const u8, ext: []const u8) ![]u8 {
        return self.readSegmentFileAllocBounded(gpa, segid, ext, .unbounded);
    }

    /// Read a fixed-size format only after its metadata-derived length matches.
    pub fn readSegmentFileAllocExact(self: *const Directory, gpa: Allocator, segid: []const u8, ext: []const u8, exact_len: usize) ![]u8 {
        return self.readSegmentFileAllocBounded(gpa, segid, ext, .{ .exact = exact_len });
    }

    /// Read a variable-size control format only after its derived limit matches.
    pub fn readSegmentFileAllocMax(self: *const Directory, gpa: Allocator, segid: []const u8, ext: []const u8, max_len: usize) ![]u8 {
        return self.readSegmentFileAllocBounded(gpa, segid, ext, .{ .max = max_len });
    }

    /// 읽기 전용 mmap. 호출자가 MappedFile.destroy로 해제.
    pub fn mapSegmentFile(self: *const Directory, segid: []const u8, ext: []const u8) !MappedFile {
        if (self.ram) |store| {
            var name_buf: [272]u8 = undefined;
            const name = try segmentFileName(&name_buf, segid, ext);
            const blob = (try store.get(name)) orelse return error.FileNotFound;
            if (blob.bytes.len == 0) {
                blob.release();
                return .{ .map = null, .ram = null, .io = self.io };
            }
            errdefer blob.release();
            if (self.resources) |resources| try resources.acquire(resources.context, .mapping, blob.bytes.len);
            return .{ .map = null, .ram = blob, .io = self.io, .resources = self.resources };
        }
        const file = try self.openRawSegmentFile(segid, ext);
        defer file.close(self.io);
        const len = std.math.cast(usize, try file.length(self.io)) orelse return error.FileTooLarge;
        if (len == 0) return .{ .map = null, .ram = null, .io = self.io };
        if (self.resources) |resources| try resources.acquire(resources.context, .mapping, len);
        errdefer if (self.resources) |resources| resources.release_mapping(resources.context, len);
        const map = try file.createMemoryMap(self.io, .{
            .len = len,
            .protection = .{ .read = true, .write = false },
        });
        return .{ .map = map, .ram = null, .io = self.io, .resources = self.resources };
    }

    /// 매니페스트 원자 교체: tmp에 쓰고 fsync 후 rename, 디렉토리 fsync.
    pub fn writeManifestAtomic(self: *Directory, bytes: []const u8) !void {
        // Persist new segment directory entries before publishing references.
        try self.syncImmutableNames();
        try self.publishManifestPrepared(bytes);
    }

    /// Persist names of immutable files before an authority root can reference them.
    pub fn syncImmutableNames(self: *Directory) !void {
        try self.syncSegmentDirectory();
    }

    /// Publish an already encoded root after its immutable file names are durable.
    pub fn publishManifestPrepared(self: *Directory, bytes: []const u8) !void {
        if (self.resolver != null) return error.ReadOnlyFileSystem;
        if (self.ram) |store| {
            const tmp_name = "tmp/meta.json.tmp";
            const blob = try RamBlob.createCopy(store.allocator, bytes);
            var blob_owned = true;
            errdefer if (blob_owned) blob.release();
            try store.putOwned(tmp_name, blob, false);
            blob_owned = false;
            try self.checkpoint(.manifest_staged);
            try store.rename(tmp_name, "meta.json");
            self.finishManifestPublication() catch return error.ManifestPublicationUncertain;
            return;
        }
        const tmp_name = "tmp/meta.json.tmp";
        const file = try self.dir.createFile(self.io, tmp_name, .{ .truncate = true });
        {
            errdefer file.close(self.io);
            try file.writeStreamingAll(self.io, bytes);
            try file.sync(self.io);
        }
        file.close(self.io);
        try self.checkpoint(.manifest_staged);
        try self.dir.rename(tmp_name, self.dir, "meta.json", self.io);
        self.finishManifestPublication() catch return error.ManifestPublicationUncertain;
    }

    /// The rename is the visibility point. A later failure cannot prove whether
    /// the new manifest is durable, so callers must reconcile by reopening it.
    fn finishManifestPublication(self: *Directory) !void {
        try self.checkpoint(.manifest_published);
        try self.syncManifestNamespace();
    }

    /// Persist a visible manifest rename before recovery adopts its state.
    /// The manifest consumer still owns descriptor validation and selection.
    pub fn syncManifestNamespace(self: *Directory) !void {
        if (self.ram != null or self.resolver != null) return;
        // The rename crosses tmp/ and the index root. Persist both directory
        // entries before reporting a durable publication.
        const tmp_dir = try self.dir.openFile(self.io, "tmp", .{ .mode = .read_only, .allow_directory = true });
        defer tmp_dir.close(self.io);
        try tmp_dir.sync(self.io);
        const dir_file = try self.dir.openFile(self.io, ".", .{ .mode = .read_only, .allow_directory = true });
        defer dir_file.close(self.io);
        try dir_file.sync(self.io);
    }

    /// 현재 매니페스트 읽기. 없으면 null.
    pub fn readManifestAlloc(self: *const Directory, gpa: Allocator) !?[]u8 {
        if (self.ram) |store| {
            const blob = (try store.get("meta.json")) orelse return null;
            defer blob.release();
            if (blob.bytes.len > manifest_max_bytes) return error.ManifestTooLarge;
            return try gpa.dupe(u8, blob.bytes);
        }
        if (self.resolver != null) return null;
        const file = self.dir.openFile(self.io, "meta.json", .{ .mode = .read_only }) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        defer file.close(self.io);
        const file_len = try file.length(self.io);
        if (file_len > manifest_max_bytes) return error.ManifestTooLarge;
        const len: usize = @intCast(file_len);
        const buf = try gpa.alloc(u8, len);
        errdefer gpa.free(buf);
        if (try file.readPositionalAll(self.io, buf, 0) != buf.len) return error.CorruptManifest;
        return buf;
    }

    /// segments/ 디렉토리의 파일 이름 목록 (GC용). 각 이름은 할당됨.
    pub fn listSegmentFiles(self: *Directory, gpa: Allocator) ![][]u8 {
        if (self.ram) |store| return store.listSegmentFiles(gpa);
        if (self.resolver != null) return &.{};
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |n| gpa.free(n);
            list.deinit(gpa);
        }
        // Linux opens non-iterable directories with O_PATH. Enumeration needs
        // a readable descriptor; otherwise the first iterator read fails BADF.
        var seg_dir = try self.dir.openDir(self.io, "segments", .{ .iterate = true });
        defer seg_dir.close(self.io);
        var it = seg_dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            const name = try gpa.dupe(u8, entry.name);
            errdefer gpa.free(name);
            try list.append(gpa, name);
        }
        return list.toOwnedSlice(gpa);
    }
};

test "manifest read rejects oversized control files before allocation" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const handle = try temporary.dir.openDir(io, ".", .{});
    var dir = Directory{ .gpa = std.testing.allocator, .io = io, .dir = handle };
    defer dir.close();
    const file = try dir.dir.createFile(io, "meta.json", .{});
    defer file.close(io);
    try file.setLength(io, manifest_max_bytes + 1);
    try std.testing.expectError(error.ManifestTooLarge, dir.readManifestAlloc(std.testing.allocator));
}

/// 버퍼드 파일 싱크 — 스트리밍 flush/머지용.
/// patch(스킵 테이블 백패치)는 지연됐다가 finish()에서 버퍼 플러시 후 적용된다 —
/// 버퍼의 낡은 내용이 pwrite 결과를 덮어쓰는 것을 원천 차단한다.
pub const FileSink = struct {
    pub const buffer_bytes: usize = 256 * 1024;
    pub const Resources = struct { retained_bytes: usize, growth_peak_bytes: usize };
    /// One fresh sink's heap requests, excluding codec scratch, IO backend and
    /// allocator backing overhead. Patch bytes include every queued copy.
    pub fn resourceBound(patch_bytes: u64, patch_calls: usize) !Resources {
        const copies = std.math.cast(usize, patch_bytes) orelse return error.Overflow;
        const capacity = if (patch_calls != 0) std.ArrayList(Patch).growCapacity(patch_calls) else 0;
        const metadata = try std.math.mul(usize, capacity, @sizeOf(Patch));
        const fixed = try std.math.add(usize, @sizeOf(FileSink) + buffer_bytes, copies);
        return .{ .retained_bytes = try std.math.add(usize, fixed, metadata), .growth_peak_bytes = try std.math.add(usize, fixed, try std.math.mul(usize, metadata, 2)) };
    }
    gpa: Allocator,
    io: std.Io,
    file: std.Io.File = undefined,
    writer: std.Io.File.Writer = undefined,
    buf: []u8 = &.{},
    ram_store: ?*RamStore = null,
    ram_name: []u8 = &.{},
    ram_buf: std.ArrayList(u8) = .empty,
    patches: std.ArrayList(Patch) = .empty,
    callback_error: ?anyerror = null,

    fault: ?Directory.Fault = null,
    resources: ?Admission = null,
    output_persistence: OutputPersistence = .stable,
    appended: u64 = 0,
    extent: u64 = 0,

    const Patch = struct { pos: u64, data: []u8 };

    fn checkpoint(self: *FileSink, phase: Directory.Phase) !void {
        if (self.fault) |fault| try fault.check(fault.ctx, phase);
    }

    pub fn create(gpa: Allocator, io: std.Io, dir: *Directory, segid: []const u8, ext: []const u8) !*FileSink {
        if (dir.resolver != null) return error.ReadOnlyFileSystem;
        var name_buf: [272]u8 = undefined;
        const name = try Directory.segmentFileName(&name_buf, segid, ext);
        if (dir.ram) |store| {
            if (store.contains(name)) return error.PathAlreadyExists;
            try dir.checkpoint(.segment_created);
            const owned_name = try gpa.dupe(u8, name);
            errdefer gpa.free(owned_name);
            const fs = try gpa.create(FileSink);
            fs.* = .{
                .gpa = gpa,
                .io = io,
                .ram_store = store,
                .ram_name = owned_name,
                .fault = dir.fault,
                .resources = dir.resources,
                .output_persistence = dir.output_persistence,
            };
            return fs;
        }
        const file = try dir.dir.createFile(io, name, .{ .exclusive = true });
        errdefer file.close(io);
        try dir.checkpoint(.segment_created);
        const buf = try gpa.alloc(u8, buffer_bytes);
        errdefer gpa.free(buf);
        const fs = try gpa.create(FileSink);
        fs.* = .{
            .gpa = gpa,
            .io = io,
            .file = file,
            .writer = .init(file, io, buf),
            .buf = buf,
            .fault = dir.fault,
            .resources = dir.resources,
            .output_persistence = dir.output_persistence,
        };
        return fs;
    }

    pub fn sink(self: *FileSink) formats_mod.Sink {
        return .{ .ctx = self, .writeFn = writeImpl, .patchFn = patchImpl };
    }

    fn extend(self: *FileSink, end: u64) !void {
        if (end <= self.extent) return;
        if (self.resources) |resources| try resources.acquire(resources.context, .disk, end - self.extent);
        self.extent = end;
    }
    fn writeImpl(ctx: *anyopaque, b: []const u8) anyerror!void {
        const self: *FileSink = @ptrCast(@alignCast(ctx));
        const end = std.math.add(u64, self.appended, b.len) catch |err| return self.captureError(err);
        self.extend(end) catch |err| return self.captureError(err);
        if (self.ram_store) |store| {
            self.ram_buf.appendSlice(store.allocator, b) catch |err| return self.captureError(err);
            self.appended = end;
            return;
        }
        self.appended = end;
        self.writer.interface.writeAll(b) catch |err| return self.captureError(self.bufferedError(err));
    }

    fn patchImpl(ctx: *anyopaque, pos: u64, b: []const u8) anyerror!void {
        const self: *FileSink = @ptrCast(@alignCast(ctx));
        const end = std.math.add(u64, pos, b.len) catch |err| return self.captureError(err);
        self.extend(end) catch |err| return self.captureError(err);
        const copy = self.gpa.dupe(u8, b) catch |err| return self.captureError(err);
        errdefer self.gpa.free(copy);
        self.patches.append(self.gpa, .{ .pos = pos, .data = copy }) catch |err| return self.captureError(err);
    }

    /// Resolve only the error just returned by a codec borrowing this live owner.
    /// After any output failure, do not retry, write, patch, flush or finish:
    /// resolve immediately, perform non-writing codec cleanup, then abort once.
    pub fn resolveError(self: *const FileSink, err: anyerror) anyerror {
        return if (err == error.WriteFailed) self.callback_error orelse err else err;
    }

    fn captureError(self: *FileSink, err: anyerror) anyerror {
        if (self.callback_error == null) self.callback_error = err;
        return err;
    }

    fn bufferedError(self: *const FileSink, err: anyerror) anyerror {
        if (err != error.WriteFailed) return err;
        if (self.writer.err) |cause| return cause;
        if (self.writer.seek_err) |cause| return cause;
        return err;
    }

    /// Flush only buffered bytes; does not pace, patch, sync or consume the owner.
    pub fn flush(self: *FileSink) !void {
        if (self.ram_store != null) return;
        self.writer.interface.flush() catch |err| return self.bufferedError(err);
    }

    /// Flush, patch, and establish the selected segment completion guarantee.
    /// Success consumes and destroys this sink.
    /// Failure leaves it owned by the caller, which must abort exactly once.
    /// Codec deinit may follow success only when it releases its own memory
    /// without writing through the borrowed sink.
    pub fn finish(self: *FileSink) !void {
        if (self.ram_store) |store| {
            var max_end: usize = self.ram_buf.items.len;
            for (self.patches.items) |p| {
                const pos = std.math.cast(usize, p.pos) orelse return error.Overflow;
                const end = try std.math.add(usize, pos, p.data.len);
                if (end > max_end) max_end = end;
            }
            if (max_end > self.ram_buf.items.len) {
                const prev = self.ram_buf.items.len;
                try self.ram_buf.resize(store.allocator, max_end);
                @memset(self.ram_buf.items[prev..max_end], 0);
            }
            for (self.patches.items) |p| {
                const pos: usize = @intCast(p.pos);
                @memcpy(self.ram_buf.items[pos .. pos + p.data.len], p.data);
            }
            const owned_slice = try self.ram_buf.toOwnedSlice(store.allocator);
            const blob = RamBlob.createOwned(store.allocator, owned_slice) catch |err| {
                self.ram_buf = std.ArrayList(u8).fromOwnedSlice(owned_slice);
                return err;
            };
            store.putOwned(self.ram_name, blob, true) catch |err| {
                self.ram_buf = std.ArrayList(u8).fromOwnedSlice(blob.bytes);
                store.allocator.destroy(blob);
                return err;
            };
            try self.checkpoint(.segment_written);
            if (self.output_persistence == .stable) try self.checkpoint(.segment_synced);
            for (self.patches.items) |p| self.gpa.free(p.data);
            self.patches.deinit(self.gpa);
            self.gpa.free(self.ram_name);
            self.gpa.destroy(self);
            return;
        }
        try self.flush();
        for (self.patches.items) |p| {
            try self.file.writePositionalAll(self.io, p.data, p.pos);
        }
        try self.checkpoint(.segment_written);
        if (self.output_persistence == .stable) {
            try self.file.sync(self.io);
            try self.checkpoint(.segment_synced);
        }
        self.file.close(self.io);
        for (self.patches.items) |p| self.gpa.free(p.data);
        self.patches.deinit(self.gpa);
        self.gpa.free(self.buf);
        self.gpa.destroy(self);
    }

    /// Consume an unfinished sink. Never call after successful finish.
    /// Partial files remain unpublished; directory cleanup owns their removal.
    pub fn abort(self: *FileSink) void {
        if (self.ram_store) |store| {
            self.ram_buf.deinit(store.allocator);
            self.gpa.free(self.ram_name);
        } else {
            self.file.close(self.io);
            self.gpa.free(self.buf);
        }
        for (self.patches.items) |p| self.gpa.free(p.data);
        self.patches.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};

test "directory shared ownership keeps one handle through independent snapshots" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: ?Directory = .{ .gpa = a, .io = io, .dir = try tmp.dir.openDir(io, ".", .{}) };
    defer if (root) |*dir| dir.close();
    try root.?.ensureShared(a);
    var first: ?Directory = try root.?.share(a);
    defer if (first) |*dir| dir.close();
    var second = try first.?.share(a);
    defer second.close();
    try std.testing.expectEqual(root.?.dir.handle, first.?.dir.handle);
    try std.testing.expectEqual(first.?.dir.handle, second.dir.handle);
    try std.testing.expectEqual(@as(usize, 3), second.shared.?.references.load(.acquire));
    root.?.close();
    root = null;
    first.?.close();
    first = null;
    try std.testing.expectEqual(@as(usize, 1), second.shared.?.references.load(.acquire));
    const file = try second.dir.createFile(io, "live", .{});
    file.close(io);
}

test "directory shared ownership failure keeps raw input and uses the explicit allocator" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root = Directory{ .gpa = a, .io = io, .dir = try tmp.dir.openDir(io, ".", .{}) };
    defer root.close();
    var denied = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, root.ensureShared(denied.allocator()));
    try std.testing.expect(root.shared == null);
    try std.testing.expectError(error.OutOfMemory, root.share(denied.allocator()));
    var owned = try root.share(a);
    defer owned.close();
    var another = try owned.share(a);
    defer another.close();
    try std.testing.expectEqual(owned.dir.handle, another.dir.handle);
    const file = try root.dir.createFile(io, "raw-still-live", .{});
    file.close(io);
}

pub const MappedFile = struct {
    map: ?std.Io.File.MemoryMap = null,
    ram: ?*RamBlob = null,
    io: std.Io,
    resources: ?Admission = null,

    pub fn bytes(self: *const MappedFile) []const u8 {
        if (self.ram) |blob| return blob.bytes;
        return if (self.map) |map| map.memory else &.{};
    }

    pub fn supportsPageAdvice(self: *const MappedFile) bool {
        const os = @import("builtin").os.tag;
        return (os == .macos or os == .linux) and self.ram == null and self.map != null and self.map.?.section != null;
    }

    pub fn advisePage(self: *const MappedFile, offset: u64) void {
        if (comptime @import("builtin").os.tag == .macos or @import("builtin").os.tag == .linux) {
            if (!self.supportsPageAdvice()) return;
            const memory = self.map.?.memory;
            if (offset >= memory.len) return;
            const page = std.heap.pageSize();
            const start = std.mem.alignBackward(usize, @intCast(offset), page);
            std.posix.madvise(@alignCast(memory.ptr + start), @min(page, memory.len - start), std.posix.MADV.WILLNEED) catch {};
        }
    }

    pub fn destroy(self: *MappedFile) void {
        if (self.ram) |blob| {
            const len = blob.bytes.len;
            blob.release();
            if (self.resources) |resources| resources.release_mapping(resources.context, len);
            self.ram = null;
            return;
        }
        if (self.map) |*map| {
            const len = map.memory.len;
            map.destroy(self.io);
            if (self.resources) |resources| resources.release_mapping(resources.context, len);
        }
        self.map = null;
    }
};
// A writer-only Io capability: every callback used by File.Writer is explicitly
// implemented. File creation, owner close/sync and allocator cleanup retain the
// real Io, never this adapter's userdata. No vtable is copied with new userdata.
const BufferedWriterIo = struct {
    base: std.Io,
    table: std.Io.VTable = undefined,
    failure: ?std.Io.File.WritePositionalError = null,
    seek_failure: bool = false,
    streaming_failure: bool = false,
    writes: usize = 0,
    seeks: usize = 0,
    streamed: usize = 0,
    fn io(self: *@This()) std.Io {
        self.table.fileWritePositional = positional;
        self.table.fileSeekTo = seek;
        self.table.operate = operate;
        return .{ .userdata = self, .vtable = &self.table };
    }
    fn positional(ctx: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.writes += 1;
        if (self.failure) |err| return err;
        return self.base.vtable.fileWritePositional(self.base.userdata, file, header, data, splat, offset);
    }
    fn seek(ctx: ?*anyopaque, file: std.Io.File, offset: u64) std.Io.File.SeekError!void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.seeks += 1;
        if (self.seek_failure) return error.AccessDenied;
        return self.base.vtable.fileSeekTo(self.base.userdata, file, offset);
    }
    fn operate(ctx: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        if (op == .file_write_streaming) {
            self.streamed += 1;
            if (self.streaming_failure) return .{ .file_write_streaming = error.NoSpaceLeft };
        }
        return self.base.vtable.operate(self.base.userdata, op);
    }
};

fn bufferedTestSink(a: Allocator, dir: std.Io.Dir, adapter: *BufferedWriterIo) !*FileSink {
    const file = try dir.createFile(adapter.base, "output", .{ .read = true });
    errdefer file.close(adapter.base);
    const buffer = try a.alloc(u8, 16);
    errdefer a.free(buffer);
    const fs = try a.create(FileSink);
    fs.* = .{ .gpa = a, .io = adapter.base, .file = file, .writer = .init(file, adapter.io(), buffer), .buf = buffer };
    return fs;
}

test "FileSink physical buffered write and finish preserve original errors" {
    for ([_]std.Io.File.WritePositionalError{ error.NoSpaceLeft, error.SystemResources }) |cause| {
        for ([_]bool{ false, true }) |finish_only| {
            var temporary = std.testing.tmpDir(.{});
            defer temporary.cleanup();
            var adapter = BufferedWriterIo{ .base = std.testing.io, .failure = cause };
            const fs = try bufferedTestSink(std.testing.allocator, temporary.dir, &adapter);
            defer fs.abort(); // failure leaves the owner alive, exactly one abort
            var sink = fs.sink();
            if (finish_only) {
                try sink.bytes("small");
                try std.testing.expectEqual(@as(usize, 0), adapter.writes);
                try std.testing.expectError(cause, fs.finish());
            } else {
                const before = sink.pos;
                const actual = sink.bytes("large enough to exceed the physical buffer") catch |err| {
                    try std.testing.expectEqual(cause, fs.resolveError(err));
                    try std.testing.expectEqual(before, sink.pos);
                    try std.testing.expectEqual(@as(usize, 1), adapter.writes);
                    continue;
                };
                _ = actual;
                return error.ExpectedPhysicalWriteFailure;
            }
            try std.testing.expectEqual(@as(usize, 1), adapter.writes);
        }
    }
}

test "FileSink positional fallback preserves actual seek failure after physical progress" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var adapter = BufferedWriterIo{ .base = std.testing.io };
    const fs = try bufferedTestSink(std.testing.allocator, temporary.dir, &adapter);
    defer fs.abort();
    var sink = fs.sink();
    try sink.bytes("first");
    try fs.flush();
    try std.testing.expectEqual(@as(u64, 5), fs.writer.pos);
    try std.testing.expectEqual(@as(u64, 5), try fs.file.length(std.testing.io));
    adapter.failure = error.Unseekable;
    adapter.seek_failure = true;
    // Drain directly from unbuffered input: fallback's inner flush has no old
    // buffered bytes, so the actual fileSeekTo callback must be reached.
    const before = sink.pos;
    sink.bytes("second write exceeds the physical buffer") catch |err| {
        try std.testing.expectEqual(error.AccessDenied, fs.resolveError(err));
        try std.testing.expectEqual(before, sink.pos);
        try std.testing.expectEqual(@as(usize, 2), adapter.writes);
        try std.testing.expectEqual(@as(usize, 1), adapter.seeks);
        try std.testing.expect(fs.writer.err == null);
        try std.testing.expectEqual(error.AccessDenied, fs.writer.seek_err.?);
        return;
    };
    return error.ExpectedSeekFailure;
}

test "FileSink healthy owner preserves sentinel and input errors and patches successfully" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var adapter = BufferedWriterIo{ .base = std.testing.io };
    const fs = try bufferedTestSink(std.testing.allocator, temporary.dir, &adapter);
    var finished = false;
    defer if (!finished) fs.abort();
    try std.testing.expectEqual(error.WriteFailed, fs.resolveError(error.WriteFailed));
    try std.testing.expectEqual(error.CorruptFile, fs.resolveError(error.CorruptFile));
    try std.testing.expectEqual(error.OutOfMemory, fs.resolveError(error.OutOfMemory));
    var sink = fs.sink();
    try sink.bytes("first");
    try sink.patch(0, "F");
    try fs.finish();
    finished = true;
    const bytes = try temporary.dir.readFileAlloc(std.testing.io, "output", std.testing.allocator, .limited(100));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("First", bytes);
}

test "FileSink patch allocation failure retains OOM without advancing position" {
    for ([_]usize{ 0, 1 }) |after| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var adapter = BufferedWriterIo{ .base = std.testing.io };
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const fs = try bufferedTestSink(failing.allocator(), temporary.dir, &adapter);
        defer fs.abort();
        var sink = fs.sink();
        try sink.bytes("first");
        failing.fail_index = failing.alloc_index + after;
        const before = sink.pos;
        try std.testing.expectError(error.OutOfMemory, sink.patch(0, "F"));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(error.OutOfMemory, fs.resolveError(error.OutOfMemory));
        try std.testing.expectEqual(before, sink.pos);
    }
}

test "FileSink actual streaming fallback preserves failure and successful bytes" {
    for ([_]bool{ true, false }) |fail| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var adapter = BufferedWriterIo{ .base = std.testing.io, .failure = error.Unseekable, .streaming_failure = fail };
        const fs = try bufferedTestSink(std.testing.allocator, temporary.dir, &adapter);
        var finished = false;
        defer if (!finished) fs.abort();
        var sink = fs.sink();
        const bytes = "streamed bytes exceeding the buffer";
        if (fail) {
            sink.bytes(bytes) catch |err| {
                try std.testing.expectEqual(error.NoSpaceLeft, fs.resolveError(err));
                try std.testing.expectEqual(@as(u64, 0), sink.pos);
                try std.testing.expectEqual(@as(usize, 1), adapter.writes);
                try std.testing.expectEqual(@as(usize, 1), adapter.streamed);
                continue;
            };
            return error.ExpectedStreamingFailure;
        }
        try sink.bytes(bytes);
        try fs.finish();
        finished = true;
        try std.testing.expectEqual(@as(usize, 1), adapter.writes);
        try std.testing.expect(adapter.streamed > 0);
        const actual = try temporary.dir.readFileAlloc(std.testing.io, "output", std.testing.allocator, .limited(100));
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(bytes, actual);
    }
}

test "exclusive output admission rejects growth before IO and returns mapping after close" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const Meter = struct {
        disk: u64 = 0,
        mapped: u64 = 0,
        limit: u64 = 8,
        fn acquire(pointer: *anyopaque, kind: Admission.Kind, bytes: u64) !void {
            const self: *@This() = @ptrCast(@alignCast(pointer));
            const used = if (kind == .disk) &self.disk else &self.mapped;
            if (bytes > self.limit -| used.*) return error.OutputCapacity;
            used.* += bytes;
        }
        fn release(pointer: *anyopaque, bytes: u64) void {
            const self: *@This() = @ptrCast(@alignCast(pointer));
            self.mapped -= bytes;
        }
    };
    var meter: Meter = .{};
    var directory = Directory{ .gpa = std.testing.allocator, .io = io, .dir = tmp.dir, .resources = .{ .context = &meter, .acquire = Meter.acquire, .release_mapping = Meter.release } };
    try directory.ensureLayout();
    try std.testing.expectError(error.OutputCapacity, directory.writeSegmentFile("x", "column", "123456789"));
    try std.testing.expect(!try directory.segmentFileExists("x", "column"));
    const sink = try FileSink.create(std.testing.allocator, io, &directory, "x", "column");
    var output = sink.sink();
    try output.bytes("1234");
    try output.patch(0, "abcd");
    try std.testing.expectEqual(@as(u64, 4), meter.disk);
    try output.patch(6, "78");
    try std.testing.expectEqual(@as(u64, 8), meter.disk);
    try sink.finish();
    var mapping = try directory.mapSegmentFile("x", "column");
    try std.testing.expectEqual(@as(u64, 8), meter.mapped);
    try std.testing.expectEqualStrings("abcd", mapping.bytes()[0..4]);
    try std.testing.expectEqualStrings("78", mapping.bytes()[6..8]);
    try std.testing.expectError(error.OutputCapacity, directory.mapSegmentFile("x", "column"));
    mapping.destroy();
    try std.testing.expectEqual(@as(u64, 0), meter.mapped);
    try std.testing.expectEqual(@as(u64, 8), meter.disk);
    const denied = try FileSink.create(std.testing.allocator, io, &directory, "y", "column");
    defer denied.abort();
    var refused = denied.sink();
    try std.testing.expectError(error.WriteFailed, refused.bytes("x"));
    try std.testing.expectEqual(error.OutputCapacity, denied.resolveError(error.WriteFailed));
    try std.testing.expectEqual(@as(u64, 0), try denied.file.length(io));
}

test "pure-Zig RamStore Directory supports FileSink backpatch, zero-copy mapping, unlink-while-mapped, and disk staging" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var ram_dir = try Directory.createRam(a, io);
    defer ram_dir.close();
    try ram_dir.ensureLayout();
    try std.testing.expect(try ram_dir.isSegmentsEmpty());

    const sink = try FileSink.create(a, io, &ram_dir, "seg0", "term");
    var s = sink.sink();
    try s.bytes("hello_world_payload");
    try s.patch(0, "HELLO");
    try s.patch(20, "!!");
    try sink.finish();
    try std.testing.expect(!try ram_dir.isSegmentsEmpty());
    try std.testing.expectEqual(@as(usize, 22), ram_dir.ramStore().?.totalBytes());
    try std.testing.expectEqual(@as(u64, 22), try ram_dir.segmentFileSize("seg0", "term"));

    var mapped = try ram_dir.mapSegmentFile("seg0", "term");
    defer mapped.destroy();
    try std.testing.expect(!mapped.supportsPageAdvice());
    try std.testing.expectEqualStrings("HELLO_world_payload\x00!!", mapped.bytes());
    const crc = try ram_dir.segmentFileCrc32("seg0", "term");
    try std.testing.expectEqual(@as(u64, 22), crc.bytes);
    try std.testing.expectEqual(checksum_mod.Crc32.hash(mapped.bytes()), crc.crc32);

    // Unlink while mapped must keep mapped slice alive and readable.
    try ram_dir.deleteSegmentFileChecked("seg0", "term");
    try std.testing.expect(!try ram_dir.segmentFileExists("seg0", "term"));
    try std.testing.expectEqualStrings("HELLO_world_payload\x00!!", mapped.bytes());

    // Stage from RAM -> disk and verify bytes + paged BlockReader.
    try ram_dir.writeSegmentFile("seg1", "store", "0123456789abcdef");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var disk_dir = Directory{ .gpa = a, .io = io, .dir = try tmp.dir.openDir(io, ".", .{}), .paged_blocks = true };
    defer disk_dir.close();
    try disk_dir.ensureLayout();
    try std.testing.expectEqual(Directory.Staging.copied, try disk_dir.stageImmutableFile(&ram_dir, "seg1", "seg1", "store"));
    var br = try disk_dir.openBlockReader("seg1", "store");
    defer br.close();
    try std.testing.expect(br.slice() == null);
    try std.testing.expectEqual(@as(u64, 16), br.len());
    var slice_buf: [6]u8 = undefined;
    try br.readExactAt(&slice_buf, 10);
    try std.testing.expectEqualStrings("abcdef", &slice_buf);
}

test "SegmentResolver Directory resolves files without hardlink trees and supports zero-copy staging" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var src_tmp = std.testing.tmpDir(.{});
    defer src_tmp.cleanup();
    const payload = "content-addressed-segment-body";
    try src_tmp.dir.writeFile(io, .{ .sub_path = "body-aabb", .data = payload });

    const Ctx = struct {
        io: std.Io,
        dir: std.Io.Dir,
        refs: usize = 1,
        fn retain(ptr: *anyopaque) error{TooManyReaders}!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.refs += 1;
        }
        fn release(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.refs -= 1;
        }
        fn openFile(ptr: *anyopaque, segid: []const u8, ext: []const u8) anyerror!std.Io.File {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, segid, "s1") and std.mem.eql(u8, ext, "term")) {
                return self.dir.openFile(self.io, "body-aabb", .{ .mode = .read_only });
            }
            return error.FileNotFound;
        }
        fn fileSize(_: *anyopaque, segid: []const u8, ext: []const u8) anyerror!u64 {
            if (std.mem.eql(u8, segid, "s1") and std.mem.eql(u8, ext, "term")) return payload.len;
            return error.FileNotFound;
        }
        fn linkSrc(ptr: *anyopaque, segid: []const u8, ext: []const u8, buf: []u8) ?SegmentResolver.LinkSource {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, segid, "s1") and std.mem.eql(u8, ext, "term")) {
                @memcpy(buf[0.."body-aabb".len], "body-aabb");
                return .{ .dir = self.dir, .sub_path = buf[0.."body-aabb".len] };
            }
            return null;
        }
    };
    var ctx = Ctx{ .io = io, .dir = src_tmp.dir };
    var vdir = try Directory.fromResolver(a, io, .{
        .context = &ctx,
        .retain = Ctx.retain,
        .release = Ctx.release,
        .open_file = Ctx.openFile,
        .file_size = Ctx.fileSize,
        .link_source = Ctx.linkSrc,
    });
    defer vdir.close();
    try std.testing.expectEqual(@as(usize, 2), ctx.refs);
    var shared = try vdir.share(a);
    try std.testing.expectEqual(@as(usize, 3), ctx.refs);
    shared.close();
    try std.testing.expectEqual(@as(usize, 2), ctx.refs);

    try std.testing.expect(try vdir.segmentFileExists("s1", "term"));
    try std.testing.expect(!try vdir.segmentFileExists("s1", "missing"));
    try std.testing.expectEqual(@as(u64, payload.len), try vdir.segmentFileSize("s1", "term"));
    const crc = try vdir.segmentFileCrc32("s1", "term");
    try std.testing.expectEqual(checksum_mod.Crc32.hash(payload), crc.crc32);
    var mapped = try vdir.mapSegmentFile("s1", "term");
    defer mapped.destroy();
    try std.testing.expectEqualStrings(payload, mapped.bytes());

    var dst_tmp = std.testing.tmpDir(.{});
    defer dst_tmp.cleanup();
    var dst_dir = Directory{ .gpa = a, .io = io, .dir = try dst_tmp.dir.openDir(io, ".", .{}) };
    defer dst_dir.close();
    try dst_dir.ensureLayout();
    const staged = try dst_dir.stageImmutableFile(&vdir, "s1", "s2", "term");
    try std.testing.expect(staged == .linked or staged == .copied);
    const read_back = try dst_dir.readSegmentFileAlloc(a, "s2", "term");
    defer a.free(read_back);
    try std.testing.expectEqualStrings(payload, read_back);
}

test "ZS-362 stageImmutableFile syncs copied files, RamStore.clearSegments allocates zero, and long segment names never panic" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // 1. RAM -> disk stageImmutableFile emits .segment_synced when output_persistence == .stable.
    var ram_dir = try Directory.createRam(a, io);
    defer ram_dir.close();
    try ram_dir.writeSegmentFile("src0", "term", "durable-payload");
    var dst_tmp = std.testing.tmpDir(.{});
    defer dst_tmp.cleanup();
    var dst_dir = Directory{ .gpa = a, .io = io, .dir = try dst_tmp.dir.openDir(io, ".", .{}) };
    defer dst_dir.close();
    try dst_dir.ensureLayout();
    const SyncObserver = struct {
        synced: usize = 0,
        fn check(ctx: *anyopaque, phase: Directory.Phase) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (phase == .segment_synced) self.synced += 1;
        }
    };
    var obs: SyncObserver = .{};
    dst_dir.fault = .{ .ctx = &obs, .check = SyncObserver.check };
    const staged = try dst_dir.stageImmutableFile(&ram_dir, "src0", "dst0", "term");
    dst_dir.fault = null;
    try std.testing.expectEqual(Directory.Staging.copied, staged);
    try std.testing.expectEqual(@as(usize, 1), obs.synced);

    // 2. RamStore.clearSegments removes all segments/* with zero heap allocations.
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = std.math.maxInt(usize) });
    var store = try RamStore.create(failing.allocator(), io);
    defer store.release();
    const b1 = try RamBlob.createCopy(a, "seg-a");
    try store.putOwned("segments/a.term", b1, true);
    const b2 = try RamBlob.createCopy(a, "seg-b");
    try store.putOwned("segments/b.term", b2, true);
    const bm = try RamBlob.createCopy(a, "meta");
    try store.putOwned("meta.json", bm, true);
    failing.fail_index = failing.alloc_index; // disallow any further allocations
    store.clearSegments();
    try std.testing.expect(store.isSegmentsEmpty());
    try std.testing.expect(store.contains("meta.json"));

    // 3. Long (>=120B) segment names do not panic; oversized (>260B) return NameTooLong.
    const long_seg: [140]u8 = @splat('s');
    try dst_dir.writeSegmentFile(&long_seg, "tmp", "ok");
    try std.testing.expect(try dst_dir.segmentFileExists(&long_seg, "tmp"));
    try dst_dir.deleteSegmentFileChecked(&long_seg, "tmp");
    try std.testing.expect(!try dst_dir.segmentFileExists(&long_seg, "tmp"));
    const too_long: [270]u8 = @splat('x');
    try std.testing.expectError(error.NameTooLong, dst_dir.segmentFileExists(&too_long, "tmp"));
    try std.testing.expectError(error.NameTooLong, dst_dir.deleteSegmentFileChecked(&too_long, "tmp"));
}
