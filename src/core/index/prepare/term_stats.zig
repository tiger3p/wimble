//! Lightweight single-document lexical term frequency analyzer.
//! Used exclusively when subtracting prior document statistics on UPDATE/DELETE
//! (pure inserts stream straight through `IndexWriter` and emit `SegmentStats`
//! directly with zero separate analysis pass).
const std = @import("std");
const Allocator = std.mem.Allocator;
const schema_mod = @import("../../model/schema.zig");
const public = @import("../../model/document.zig");
const NativeSchema = @import("../catalog/native_schema.zig").NativeSchema;
const Prepared = @import("document.zig").Prepared;
const inversion = @import("inversion.zig");
const term_dict = @import("../../storage/terms.zig");
const term_order = @import("../term_order.zig");

pub const Term = struct {
    text: []const u8,
    frequency: u32,
};

pub const Field = struct {
    tokens: u32 = 0,
    terms: []const Term = &.{},
};

pub const DocumentStats = struct {
    storage: std.heap.ArenaAllocator,
    schema_fingerprint: [32]u8,
    fields_data: []Field,

    pub fn analyze(a: Allocator, schema: *NativeSchema, doc: public.Document) !DocumentStats {
        const def = schema.borrow();
        var prepared = try Prepared.forAnalysis(a, def, doc);
        defer prepared.deinit();
        return analyzePrepared(a, schema, &prepared);
    }

    pub fn analyzeEncoded(a: Allocator, schema: *NativeSchema, doc: schema_mod.Document) !DocumentStats {
        const def = schema.borrow();
        var prepared = try Prepared.init(a, def, doc);
        defer prepared.deinit();
        return analyzePrepared(a, schema, &prepared);
    }

    fn analyzePrepared(a: Allocator, schema: *NativeSchema, prepared: *Prepared) !DocumentStats {
        var storage = std.heap.ArenaAllocator.init(a);
        errdefer storage.deinit();
        const arena = storage.allocator();

        const def = schema.borrow();
        const nf = def.numFields();
        const maps = try a.alloc(std.StringArrayHashMapUnmanaged(u32), nf);
        defer {
            for (maps) |*m| m.deinit(a);
            a.free(maps);
        }
        @memset(maps, .empty);

        const Sink = struct {
            gpa: Allocator,
            arena: Allocator,
            maps: []std.StringArrayHashMapUnmanaged(u32),

            pub fn field(_: *@This(), _: u16) !void {}
            pub fn offset(_: *@This(), _: @import("../../storage/token_offsets.zig").Entry) !void {}
            pub fn token(self: *@This(), fid: u16, text: []const u8, _: u32) !void {
                if (text.len > term_dict.max_term_len) return error.TermTooLong;
                const gop = try self.maps[fid].getOrPut(self.gpa, text);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try self.arena.dupe(u8, text);
                    gop.value_ptr.* = 1;
                } else {
                    gop.value_ptr.* = try std.math.add(u32, gop.value_ptr.*, 1);
                }
            }
        };

        var sink = Sink{ .gpa = a, .arena = arena, .maps = maps };
        const lengths = try inversion.invert(def, prepared, &sink);

        const fields_out = try arena.alloc(Field, nf);
        for (0..nf) |fid| {
            const count = maps[fid].count();
            if (count == 0) {
                fields_out[fid] = .{ .tokens = lengths[fid], .terms = &.{} };
                continue;
            }
            const keys = maps[fid].keys();
            const vals = maps[fid].values();
            const order = try term_order.create(a, keys);
            defer a.free(order);
            const sorted = try arena.alloc(Term, count);
            for (order, sorted) |ref, *out| {
                out.* = .{ .text = keys[ref.index], .frequency = vals[ref.index] };
            }
            fields_out[fid] = .{ .tokens = lengths[fid], .terms = sorted };
        }

        return .{
            .storage = storage,
            .schema_fingerprint = schema.fingerprint(),
            .fields_data = fields_out,
        };
    }

    pub fn fields(self: *const DocumentStats) []const Field {
        return self.fields_data;
    }

    pub fn schemaFingerprint(self: *const DocumentStats) [32]u8 {
        return self.schema_fingerprint;
    }

    pub fn deinit(self: *DocumentStats) void {
        self.storage.deinit();
        self.* = undefined;
    }
};

test "DocumentStats produces sorted per-field term frequencies" {
    const a = std.testing.allocator;
    var s = schema_mod.Schema.init(a);
    defer s.deinit();
    _ = try s.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    const ns = try NativeSchema.copy(a, &s);
    defer ns.release();

    var stats = try DocumentStats.analyze(a, ns, .{
        .fields = &.{.{ .field = 0, .value = .{ .string = "zebra apple zebra banana" } }},
    });
    defer stats.deinit();

    try std.testing.expectEqual(@as(u32, 4), stats.fields()[0].tokens);
    try std.testing.expectEqual(@as(usize, 3), stats.fields()[0].terms.len);
    try std.testing.expectEqualStrings("apple", stats.fields()[0].terms[0].text);
    try std.testing.expectEqual(@as(u32, 1), stats.fields()[0].terms[0].frequency);
    try std.testing.expectEqualStrings("banana", stats.fields()[0].terms[1].text);
    try std.testing.expectEqualStrings("zebra", stats.fields()[0].terms[2].text);
    try std.testing.expectEqual(@as(u32, 2), stats.fields()[0].terms[2].frequency);
}
