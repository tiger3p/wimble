//! Snapshot-bound canonical identity. Keys own bytes independently of Reader/columns.
const std = @import("std");
const model = @import("model.zig");
const values = model.values;
const reader_mod = @import("../../index/read/reader.zig");
const bind = @import("bindings.zig").bind;
const execution = @import("../../runtime/execution.zig");
const A = std.mem.Allocator;
const Entry = struct { address: model.Address, key: []const u8 };
pub const PreparedTieOrder = opaque {
    const NativeKeys = struct {
        allocator: A,
        references: std.atomic.Value(usize) = .init(1),
        base: [32]u8,
        field: u16,
        backing: []align(@alignOf(Entry)) u8,
        key_order: []const usize,
        fn release(self: *NativeKeys) void {
            if (self.references.fetchSub(1, .acq_rel) != 1) return;
            const a = self.allocator;
            a.free(self.key_order);
            a.free(self.backing);
            a.destroy(self);
        }
    };
    const Data = struct { allocator: A, storage: union(enum) { arena: std.heap.ArenaAllocator, native: *NativeKeys }, references: std.atomic.Value(usize) = .init(1), snapshot: [32]u8, identity: [32]u8, namespace: []const u8, entries: []const Entry };
    fn data(self: *const PreparedTieOrder) *Data {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn prepare(a: A, reader: *const reader_mod.IndexReader, input: model.TieInput, columns: ?*const model.PreparedColumns) !*PreparedTieOrder {
        if (columns) |c| if (!std.mem.eql(u8, &c.snapshot(), &reader.snapshot_hash)) return error.StaleColumns;
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const storage = arena.allocator();
        const binding = try bind(storage, reader, columns, &.{}, input.key);
        if ((binding.type.kind != .string and binding.type.kind != .binary) or binding.type.multi) return error.InvalidTieOrder;
        const entries = try storage.alloc(Entry, input.domain.len);
        var unique: std.StringHashMapUnmanaged(void) = .empty;
        defer unique.deinit(a);
        var row = std.heap.ArenaAllocator.init(a);
        defer row.deinit();
        for (input.domain, entries, 0..) |address, *entry, i| {
            try execution.charge(1);
            if (address.segment >= reader.segments.len or address.doc >= reader.segments[address.segment].meta.num_docs or (i != 0 and values.addressOrder(input.domain[i - 1], address) != .lt)) return error.InvalidTieOrder;
            const selected = (try binding.select(row.allocator(), try binding.row(row.allocator(), reader, address, &.{}, model.Budget{}), model.Budget{})) orelse return error.InvalidTieOrder;
            const canonical = try storage.dupe(u8, selected.bytes);
            if ((try unique.getOrPut(a, canonical)).found_existing) return error.InvalidTieOrder;
            entry.* = .{ .address = address, .key = canonical };
            _ = row.reset(.retain_capacity);
        }
        const prefix = try storage.dupe(u8, input.namespace);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("wimble-typed-tie-v1");
        hash.update(try std.json.Stringify.valueAlloc(storage, input.key, .{}));
        hash.update(prefix);
        const owned = try a.create(Data);
        owned.* = .{ .allocator = a, .storage = .{ .arena = arena }, .snapshot = reader.snapshot_hash, .identity = hash.finalResult(), .namespace = prefix, .entries = entries };
        return @ptrCast(owned);
    }
    fn nativeBinding(field: u16) model.Binding {
        return .{ .value = .{ .native = .{ .field = field } } };
    }
    fn bindingBytes(field: u16) usize {
        var count = std.Io.Writer.Discarding.init(&.{});
        std.json.Stringify.value(nativeBinding(field), .{}, &count.writer) catch unreachable;
        return @intCast(count.fullCount());
    }
    /// Requested heap, including retained bytes, key order and the
    /// binding fingerprint. Keys cover every physical document, not only live
    /// rows. Does not include the caller's Reader, allocator or OS mappings.
    pub fn nativeKeysHeapBound(field: u16, documents: usize, key_bytes: usize, namespace_bytes: usize) !usize {
        const entries = try std.math.mul(usize, documents, @sizeOf(Entry));
        const payload = try std.math.add(usize, key_bytes, namespace_bytes);
        const order = try std.math.mul(usize, documents, @sizeOf(usize));
        return std.math.add(usize, @sizeOf(Data) + @sizeOf(NativeKeys) + bindingBytes(field), try std.math.add(usize, try std.math.add(usize, entries, payload), order));
    }
    fn checkNative(reader: *const reader_mod.IndexReader, field: u16) !values.Kind {
        if (field >= reader.schema.numFields()) return error.InvalidTieOrder;
        const definition = reader.schema.field(field);
        const kind = try model.Type.fromField(definition);
        if (kind.multi or (kind.kind != .binary and kind.kind != .string) or (kind.kind == .string and !definition.fast)) return error.InvalidTieOrder;
        for (reader.segments) |*segment| {
            try execution.charge(1);
            if (segment.values) |image| {
                var rows = image.fieldIterator(segment.ordinal, field);
                if (rows.next() != null) return error.StaleTie;
            }
        }
        return kind.kind;
    }
    fn physicalKeyRow(segment: anytype, field: u16, kind: values.Kind, doc: u32) !@import("../../values/view.zig").BytesRow {
        const row = if (kind == .string) try segment.stringRow(field, doc) else try segment.binaryRow(field, doc);
        if (row.len() != 1) return error.InvalidTieOrder;
        return row;
    }
    /// Immutable native key proof. All physical addresses are covered so the
    /// same backing can serve snapshots with different liveness. RAM overrides
    /// of this field are rejected; generic/local keys use prepare instead.
    pub fn prepareNativeKeys(a: A, reader: *const reader_mod.IndexReader, field: u16, namespace_: []const u8) !*PreparedTieOrder {
        const kind = try checkNative(reader, field);
        var documents: usize = 0;
        var key_bytes: usize = 0;
        var maximum_key: usize = 0;
        for (reader.segments) |*segment| {
            var physical = try segment.physicalView();
            defer physical.deinit(a);
            documents = try std.math.add(usize, documents, physical.meta.num_docs);
            for (0..physical.meta.num_docs) |doc| {
                const row = try physicalKeyRow(&physical, field, kind, @intCast(doc));
                const blen = try row.byteLen(0);
                try execution.charge(1 + blen);
                key_bytes = try std.math.add(usize, key_bytes, blen);
                maximum_key = @max(maximum_key, blen);
            }
        }
        const entries_bytes = try std.math.mul(usize, documents, @sizeOf(Entry));
        const length = try std.math.add(usize, entries_bytes, try std.math.add(usize, key_bytes, namespace_.len));
        const backing = try a.alignedAlloc(u8, .of(Entry), length);
        errdefer a.free(backing);
        const entries = std.mem.bytesAsSlice(Entry, backing[0..entries_bytes]);
        var index: usize = 0;
        var offset = entries_bytes;
        for (reader.segments, 0..) |*segment, ordinal| {
            var physical = try segment.physicalView();
            defer physical.deinit(a);
            for (0..physical.meta.num_docs) |doc| {
                const row = try physicalKeyRow(&physical, field, kind, @intCast(doc));
                const blen = try row.byteLen(0);
                try execution.charge(1 + blen);
                const copied = try row.readInto(0, backing[offset..][0..blen]);
                entries[index] = .{ .address = .{ .segment = std.math.cast(u32, ordinal) orelse return error.InvalidTieOrder, .doc = @intCast(doc) }, .key = copied };
                index += 1;
                offset += blen;
            }
        }
        const prefix = backing[offset..];
        @memcpy(prefix, namespace_);
        const order = try nativeKeyOrder(a, entries, maximum_key);
        errdefer a.free(order);
        const encoded = try a.alloc(u8, bindingBytes(field));
        defer a.free(encoded);
        var output = std.Io.Writer.fixed(encoded);
        std.json.Stringify.value(nativeBinding(field), .{}, &output) catch unreachable;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("wimble-typed-tie-v1");
        hash.update(encoded);
        hash.update(prefix);
        const keys = try a.create(NativeKeys);
        errdefer a.destroy(keys);
        const owned = try a.create(Data);
        keys.* = .{ .allocator = a, .base = reader.native_base.fingerprint(), .field = field, .backing = backing, .key_order = order };
        owned.* = .{ .allocator = a, .storage = .{ .native = keys }, .snapshot = reader.snapshot_hash, .identity = hash.finalResult(), .namespace = prefix, .entries = entries };
        return @ptrCast(owned);
    }
    fn nativeKeyOrder(a: A, entries: []const Entry, maximum_key: usize) ![]const usize {
        if (entries.len < 2) return &.{};
        for (entries[1..], entries[0 .. entries.len - 1]) |entry, previous| {
            try execution.charge(1 + @min(entry.key.len, previous.key.len));
            switch (std.mem.order(u8, previous.key, entry.key)) {
                .lt => continue,
                .eq => return error.InvalidTieOrder,
                .gt => break,
            }
        } else return &.{};
        const order = try a.alloc(usize, entries.len);
        errdefer a.free(order);
        for (order, 0..) |*row, i| row.* = i;
        try execution.charge(try std.math.mul(usize, try std.math.mul(usize, entries.len, 1 + std.math.log2_int(usize, entries.len)), @max(1, maximum_key)));
        std.mem.sort(usize, order, entries, struct {
            fn less(rows: []const Entry, l: usize, r: usize) bool {
                return std.mem.lessThan(u8, rows[l].key, rows[r].key);
            }
        }.less);
        for (order[1..], order[0 .. order.len - 1]) |row, previous| {
            if (std.mem.eql(u8, entries[previous].key, entries[row].key)) return error.InvalidTieOrder;
        }
        return order;
    }
    pub const KeyCursor = struct {
        entries: []const Entry,
        order: []const usize,
        index: usize = 0,
        pub fn next(self: *KeyCursor) ?model.Address {
            if (self.index == self.entries.len) return null;
            const index = self.index;
            self.index += 1;
            return self.entries[if (self.order.len == 0) index else self.order[index]].address;
        }
    };
    /// Complete physical population in canonical key order, borrowed from this
    /// proof. The consuming snapshot determines which addresses are live.
    pub fn nativeKeyCursor(self: *const PreparedTieOrder) ?KeyCursor {
        const d = self.data();
        return switch (d.storage) {
            .native => |keys| .{ .entries = d.entries, .order = keys.key_order },
            .arena => null,
        };
    }
    /// Rebind unchanged physical keys to a new local snapshot. Allocates only
    /// one handle; the original backing allocator must outlive every handle.
    pub fn rebindNativeKeys(self: *const PreparedTieOrder, a: A, reader: *const reader_mod.IndexReader) !*PreparedTieOrder {
        const d = self.data();
        if (d.storage != .native) return error.NotNativeTieOrder;
        const keys = d.storage.native;
        if (!std.mem.eql(u8, &keys.base, &reader.native_base.fingerprint())) return error.StaleTie;
        _ = try checkNative(reader, keys.field);
        try @import("../../runtime/reference.zig").retain(&keys.references);
        errdefer keys.release();
        const owned = try a.create(Data);
        owned.* = .{ .allocator = a, .storage = .{ .native = keys }, .snapshot = reader.snapshot_hash, .identity = d.identity, .namespace = d.namespace, .entries = d.entries };
        return @ptrCast(owned);
    }
    /// Logical payload count for planning a replacement native key proof.
    /// Shared handles report the same bytes; this is not a process RSS sum.
    pub fn nativeKeyBytes(self: *const PreparedTieOrder) ?usize {
        const d = self.data();
        if (d.storage != .native) return null;
        return d.storage.native.backing.len - d.entries.len * @sizeOf(Entry) - d.namespace.len;
    }
    pub fn namespace(self: *const PreparedTieOrder) []const u8 {
        return self.data().namespace;
    }
    pub fn snapshot(self: *const PreparedTieOrder) [32]u8 {
        return self.data().snapshot;
    }
    pub fn identity(self: *const PreparedTieOrder) [32]u8 {
        return self.data().identity;
    }
    /// Borrowed segment-local key proof. The preparing owner must outlive use.
    pub const SegmentKeys = struct {
        entries: []const Entry,
        dense: bool,
        pub fn key(self: SegmentKeys, doc: u32) ![]const u8 {
            if (self.dense) {
                if (doc >= self.entries.len) return error.UnpreparedTie;
                return self.entries[doc].key;
            }
            var low: usize = 0;
            var high = self.entries.len;
            while (low < high) {
                const mid = low + (high - low) / 2;
                if (self.entries[mid].address.doc < doc) low = mid + 1 else high = mid;
            }
            if (low == self.entries.len or self.entries[low].address.doc != doc) return error.UnpreparedTie;
            return self.entries[low].key;
        }
    };
    pub fn segmentKeys(self: *const PreparedTieOrder, segment: u32) SegmentKeys {
        const d = self.data();
        var low: usize = 0;
        var high = d.entries.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (d.entries[mid].address.segment < segment) low = mid + 1 else high = mid;
        }
        const first = low;
        high = d.entries.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (d.entries[mid].address.segment <= segment) low = mid + 1 else high = mid;
        }
        return .{ .entries = d.entries[first..low], .dense = d.storage == .native };
    }
    pub fn isNative(self: *const PreparedTieOrder) bool {
        return self.data().storage == .native;
    }
    /// O(log N) lookup of a single canonical key over `NativeKeys.key_order`.
    /// Returns `null` if not native or if the key is absent from this part.
    pub fn findNativeKey(self: *const PreparedTieOrder, target_key: []const u8) ?model.Address {
        const d = self.data();
        const keys = switch (d.storage) {
            .native => |k| k,
            .arena => return null,
        };
        const entries = d.entries;
        const order = keys.key_order;
        var low: usize = 0;
        var high: usize = entries.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const entry = entries[if (order.len == 0) mid else order[mid]];
            switch (std.mem.order(u8, entry.key, target_key)) {
                .lt => low = mid + 1,
                .gt => high = mid,
                .eq => return entry.address,
            }
        }
        return null;
    }
    pub fn key(self: *const PreparedTieOrder, address: model.Address) ![]const u8 {
        const d = self.data();
        const entries = d.entries;
        if (d.storage == .native and address.segment == 0 and address.doc < entries.len) {
            const direct = entries[address.doc];
            if (direct.address.segment == 0 and direct.address.doc == address.doc) return direct.key;
        }
        var low: usize = 0;
        var high = entries.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (values.addressOrder(entries[mid].address, address) == .lt) low = mid + 1 else high = mid;
        }
        if (low == entries.len or values.addressOrder(entries[low].address, address) != .eq) return error.UnpreparedTie;
        return entries[low].key;
    }
    pub fn retain(self: *const PreparedTieOrder) !*PreparedTieOrder {
        try @import("../../runtime/reference.zig").retain(&self.data().references);
        return @constCast(self);
    }
    pub fn release(self: *PreparedTieOrder) void {
        const d = self.data();
        if (d.references.fetchSub(1, .acq_rel) != 1) return;
        const a = d.allocator;
        switch (d.storage) {
            .arena => |*arena| arena.deinit(),
            .native => |keys| keys.release(),
        }
        a.destroy(d);
    }
};
