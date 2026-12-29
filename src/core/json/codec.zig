//! JSON object-scope events. Checked raw decoding is distinct from snapshot-owned
//! immutable decoding; trusted constructors are engine-private, not facade APIs.
const std = @import("std");
const options_mod = @import("options.zig");
const execution = @import("../runtime/execution.zig");

/// Each image owns search events and either inline source or a reference to its
/// original stored JSON value. The snapshot resolves stored references.
/// Search iterators borrow only the event region; source decoding is a separate consumer.
pub const header_len = 16;
fn eventEnd(bytes: []const u8, options: options_mod.Options) !usize {
    if (bytes.len < header_len or !std.mem.eql(u8, bytes[0..4], "ZJS3")) return error.CorruptFile;
    const end = std.mem.readInt(u32, bytes[8..12], .little);
    if (end < header_len or end > bytes.len or end - 8 > options.max_bytes) return error.CorruptFile;
    if (std.mem.readInt(u32, bytes[4..8], .little) > options.max_values) return error.CorruptFile;
    return end;
}
/// Null references the original stored JSON value at the same row ordinal.
pub fn source(bytes: []const u8, options: options_mod.Options) !?[]const u8 {
    const end = try eventEnd(bytes, options);
    const length = std.mem.readInt(u32, bytes[12..16], .little);
    if (length != bytes.len - end or (length != 0 and length < 2) or length > options.max_bytes) return error.CorruptFile;
    return if (length == 0) null else bytes[end..];
}
pub const Value =
    union(enum(u8)) { i64: i64, u64: u64, f64: f64, boolean: bool, string: []const u8 };
pub const Entry = struct { path: []const u8, value: Value };
pub const Tag = enum(u8) { object = 1, end = 2, leaf = 3 };
pub const Event = union(Tag) { object: []const u8, end: void, leaf: Entry };
pub const Events = EventsFor(true);
pub const Iterator = LeavesFor(Events);
pub const MappedEvents = EventsFor(false);
/// Only a snapshot overlay owner may create .mapped. Base/raw bytes stay checked.
pub const RowEvents = union(enum) {
    checked: Events,
    mapped: MappedEvents,
    pub fn byteLen(self: @This()) usize {
        return switch (self) {
            .checked => |events| events.bytes.len,
            .mapped => |events| events.bytes.len,
        };
    }
    pub fn bytesSlice(self: @This()) []const u8 {
        return switch (self) {
            .checked => |events| events.bytes,
            .mapped => |events| events.bytes,
        };
    }
    pub fn next(self: *@This()) !?Event {
        return switch (self.*) {
            .checked => |*events| events.next(),
            .mapped => |*events| events.next(),
        };
    }
};

inline fn decodeLeafValue(comptime checked_bounds: bool, comptime checked_utf8: bool, kind: u8, data: []const u8) !Value {
    return switch (kind) {
        0 => blk: {
            if (checked_bounds) if (data.len != 8) return error.CorruptFile;
            break :blk .{ .i64 = std.mem.readInt(i64, data[0..8], .little) };
        },
        1 => blk: {
            if (checked_bounds) if (data.len != 8) return error.CorruptFile;
            break :blk .{ .u64 = std.mem.readInt(u64, data[0..8], .little) };
        },
        2 => blk: {
            if (checked_bounds) if (data.len != 8) return error.CorruptFile;
            const n: f64 = @bitCast(std.mem.readInt(u64, data[0..8], .little));
            if (checked_bounds) if (!std.math.isFinite(n)) return error.CorruptFile;
            break :blk .{ .f64 = n };
        },
        3 => blk: {
            if (checked_bounds) if (data.len != 1 or data[0] > 1) return error.CorruptFile;
            break :blk .{ .boolean = data[0] == 1 };
        },
        4 => blk: {
            if (checked_utf8) if (!std.unicode.utf8ValidateSlice(data)) return error.CorruptFile;
            break :blk .{ .string = data };
        },
        else => error.CorruptFile,
    };
}

/// Iterates events inside an already-validated ZJS3 byte sub-slice `[start..end)`.
/// Retains bounds validation and execution work charging without requiring the
/// 16-byte row header or root-object proof.
pub const SliceEvents = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn init(bytes: []const u8) SliceEvents {
        return .{ .bytes = bytes };
    }
    fn take(self: *SliceEvents, n: usize) ![]const u8 {
        if (n > self.bytes.len -| self.offset) return error.CorruptFile;
        const begin = self.offset;
        self.offset += n;
        return self.bytes[begin..self.offset];
    }
    fn size(self: *SliceEvents) !u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }
    pub fn next(self: *SliceEvents) !?Event {
        if (self.offset == self.bytes.len) return null;
        const scope = execution.borrowCurrent();
        try execution.chargeScope(scope, 1);
        const tag = (try self.take(1))[0];
        switch (tag) {
            @backingInt(Tag.object) => {
                const key = try self.take(try self.size());
                try execution.chargeScope(scope, key.len);
                return .{ .object = key };
            },
            @backingInt(Tag.end) => return .end,
            @backingInt(Tag.leaf) => {
                const key = try self.take(try self.size());
                try execution.chargeScope(scope, key.len);
                const kind = (try self.take(1))[0];
                const data = try self.take(try self.size());
                const value = try decodeLeafValue(true, false, kind, data);
                try execution.chargeScope(scope, data.len);
                return .{ .leaf = .{ .path = key, .value = value } };
            },
            else => return error.CorruptFile,
        }
    }
};

pub const SliceLeafIterator = LeavesFor(SliceEvents);
pub const RowIterator = LeavesFor(RowEvents);

fn EventsFor(comptime checked: bool) type {
    return struct {
        const Self = @This();
        bytes: []const u8,
        offset: usize = header_len,
        left: u32,
        options: if (checked) options_mod.Options else void,
        proof: if (checked) struct {
            /// Byte offsets into this one borrowed image, not copied paths.
            paths: [129]u32 = undefined,
            segments: [129]u8 = undefined,
            depth: usize = 0,
            nodes: usize = 0,
            started: bool = false,
            ended: bool = false,
        } else void = if (checked) .{} else {},

        pub fn init(bytes: []const u8, options: options_mod.Options) !Self {
            const end = if (checked) try eventEnd(bytes, options) else std.mem.readInt(u32, bytes[8..12], .little);
            return .{ .bytes = bytes[0..end], .left = std.mem.readInt(u32, bytes[4..8], .little), .options = if (checked) options else {} };
        }
        fn take(self: *Self, n: usize) ![]const u8 {
            if (checked) if (n > self.bytes.len -| self.offset) return error.CorruptFile;
            const begin = self.offset;
            self.offset += n;
            return self.bytes[begin..self.offset];
        }
        fn size(self: *Self) !u32 {
            return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
        }
        const Path = struct { bytes: []const u8, segments: if (checked) u8 else void };
        fn path(self: *Self, root: bool, scope: ?*execution.Scope) !Path {
            const bytes = try self.take(try self.size());
            var segments: usize = 0;
            if (checked) {
                if (bytes.len > 16 * 1024 or (bytes.len == 0) != root) return error.CorruptFile;
                var at: usize = 0;
                if (!root) {
                    if (self.proof.depth == 0) return error.CorruptFile;
                    const parent_index = self.proof.depth - 1;
                    const start = self.proof.paths[parent_index];
                    const length = std.mem.readInt(u32, self.bytes[start - 4 ..][0..4], .little);
                    const parent = self.bytes[start..][0..length];
                    if (bytes.len <= parent.len or !std.mem.startsWith(u8, bytes, parent)) return error.CorruptFile;
                    // This immutable prefix was checked at object entry. Only
                    // the child's new components need framing and UTF-8 checks.
                    at = parent.len;
                    segments = self.proof.segments[parent_index];
                }
                while (at < bytes.len) {
                    if (bytes.len - at < 4) return error.CorruptFile;
                    const n = std.mem.readInt(u32, bytes[at..][0..4], .little);
                    at += 4;
                    if (n > bytes.len - at or !std.unicode.utf8ValidateSlice(bytes[at..][0..n])) return error.CorruptFile;
                    at += n;
                    segments += 1;
                    if (segments > 128) return error.CorruptFile;
                }
            }
            try execution.chargeScope(scope, bytes.len);
            return .{ .bytes = bytes, .segments = if (checked) @intCast(segments) else {} };
        }
        pub fn next(self: *Self) !?Event {
            if (self.offset == self.bytes.len) {
                if (checked) if (!self.proof.ended or self.proof.depth != 0 or self.left != 0) return error.CorruptFile;
                return null;
            }
            // One event has no allocations or callbacks. Reacquire on every next()
            // so callers can change execution scopes between returned events.
            const scope = execution.borrowCurrent();
            try execution.chargeScope(scope, 1);
            if (checked) if (self.proof.ended) return error.CorruptFile;
            const tag = (try self.take(1))[0];
            switch (tag) {
                @backingInt(Tag.object) => {
                    const root = if (checked) !self.proof.started else false;
                    const key = try self.path(root, scope);
                    if (checked) {
                        self.proof.nodes += 1;
                        if (self.proof.nodes > self.options.max_nodes or self.proof.depth >= self.options.max_depth or self.proof.depth == self.proof.paths.len) return error.CorruptFile;
                        self.proof.paths[self.proof.depth] = @intCast(@intFromPtr(key.bytes.ptr) - @intFromPtr(self.bytes.ptr));
                        self.proof.segments[self.proof.depth] = key.segments;
                        self.proof.depth += 1;
                        self.proof.started = true;
                    }
                    return .{ .object = key.bytes };
                },
                @backingInt(Tag.end) => {
                    if (checked) {
                        if (self.proof.depth == 0) return error.CorruptFile;
                        self.proof.depth -= 1;
                        self.proof.ended = self.proof.depth == 0;
                    }
                    return .end;
                },
                @backingInt(Tag.leaf) => {
                    if (checked) {
                        if (self.left == 0) return error.CorruptFile;
                        self.proof.nodes += 1;
                        if (self.proof.nodes > self.options.max_nodes) return error.CorruptFile;
                    }
                    const key = try self.path(false, scope);
                    const kind = (try self.take(1))[0];
                    const data = try self.take(try self.size());
                    const value = try decodeLeafValue(checked, checked, kind, data);
                    try execution.chargeScope(scope, data.len);
                    self.left -= 1;
                    return .{ .leaf = .{ .path = key.bytes, .value = value } };
                },
                else => return error.CorruptFile,
            }
        }
    };
}
fn LeavesFor(comptime EventsType: type) type {
    return struct {
        const Self = @This();
        events: EventsType,
        pub const init = if (EventsType == SliceEvents)
            struct {
                fn f(bytes: []const u8) Self {
                    return .{ .events = SliceEvents.init(bytes) };
                }
            }.f
        else if (EventsType == Events)
            struct {
                fn f(bytes: []const u8, options: options_mod.Options) !Self {
                    return .{ .events = try Events.init(bytes, options) };
                }
            }.f
        else
            void;
        pub fn next(self: *Self) !?Entry {
            while (try self.events.next()) |event| if (event == .leaf) return event.leaf;
            return null;
        }
    };
}
