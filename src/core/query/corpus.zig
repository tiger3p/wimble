//! Owned explicit lexical corpus evidence. No partition collection or publication.
const std = @import("std");
const NativeSchema = @import("../index/catalog/native_schema.zig").NativeSchema;
const stats = @import("statistics.zig");
const multiterm = @import("multiterm.zig");
const execution = @import("../runtime/execution.zig");
const max_term_len = @import("../storage/terms.zig").max_term_len;
const A = std.mem.Allocator;
pub const Field = struct { documents: u64, tokens: u64, sum_doc_freq: u64 };
pub const Term = struct { field: u16, text: []const u8, df: u64, ttf: u64 };
pub const Rewrite = struct { key: [32]u8, terms: []const []const u8 };
pub const Input = struct {
    binding: [32]u8,
    live_documents: u64,
    fields: []const Field,
    terms: []const Term,
    rewrites: []const Rewrite = &.{},
    allow_local_constant_score: bool = false,
};
pub fn rewriteKey(query: multiterm.Query) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("wimble-raw-rewrite-v1");
    hashDescriptor(&hash, query);
    return hash.finalResult();
}
fn hashDescriptor(hash: *std.crypto.hash.sha2.Sha256, value: anytype) void {
    const Normalizer = @import("../analysis/analyzer.zig").Normalizer;
    if (@TypeOf(value) == Normalizer) {
        // Callable semantics and schema-bound handles belong to Input.binding,
        // never an ASLR address; hash only deterministic context & deferred provider identity.
        hashText(hash, "context");
        hashText(hash, value.context);
        if (value.deferred_provider) |sp| {
            hashText(hash, "deferred_provider");
            hashText(hash, sp.id);
            hashNumber(hash, sp.version);
        }
        hashText(hash, "run");
        hash.update("corpus-bound-normalizer");
        return;
    }
    switch (@typeInfo(@TypeOf(value))) {
        .bool => hashNumber(hash, @intFromBool(value)),
        .int => hashNumber(hash, @intCast(value)),
        .@"enum" => hashText(hash, @tagName(value)),
        .optional => {
            hashNumber(hash, @intFromBool(value != null));
            if (value) |present| hashDescriptor(hash, present);
        },
        .@"struct" => |info| inline for (info.field_names) |name| {
            hashText(hash, name);
            hashDescriptor(hash, @field(value, name));
        },
        .pointer => |pointer| {
            if (pointer.size == .slice) {
                if (pointer.child == u8) hashText(hash, value) else {
                    hashNumber(hash, value.len);
                    for (value) |element| hashDescriptor(hash, element);
                }
            } else if (@typeInfo(pointer.child) == .@"fn") {
                // Callable semantics belong to Input.binding, never an ASLR address.
                hash.update("corpus-bound-normalizer");
            } else @compileError("rewrite descriptor requires a canonical encoding");
        },
        else => @compileError("rewrite descriptor requires a canonical encoding"),
    }
}
fn hashNumber(hash: *std.crypto.hash.sha2.Sha256, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    hash.update(&bytes);
}
fn hashText(hash: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    hashNumber(hash, bytes.len);
    hash.update(bytes);
}
fn order(field: u16, text: []const u8, entry: Term) std.math.Order {
    const by_field = std.math.order(field, entry.field);
    return if (by_field == .eq) std.mem.order(u8, text, entry.text) else by_field;
}

pub const PreparedCorpus = opaque {
    const Data = struct { allocator: A, storage: std.heap.ArenaAllocator, schema: [32]u8, fingerprint: [32]u8, fields: []const stats.Field, terms: []const Term, rewrites: []const Rewrite, allow_local_constant_score: bool = false };
    fn data(self: *const PreparedCorpus) *const Data {
        return @ptrCast(@alignCast(self));
    }
    /// Input is borrowed for this call. The complete result owns every byte.
    pub fn create(allocator: A, schema: *NativeSchema, input: Input) !*PreparedCorpus {
        if (input.fields.len != schema.borrow().numFields()) return error.InvalidCorpus;
        const owned = try allocator.create(Data);
        errdefer allocator.destroy(owned);
        var storage = std.heap.ArenaAllocator.init(allocator);
        errdefer storage.deinit();
        const a = storage.allocator();
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("wimble-explicit-corpus-v1");
        hash.update(&schema.fingerprint());
        hash.update(&input.binding);
        hashNumber(&hash, input.live_documents);
        const fields = try a.alloc(stats.Field, input.fields.len);
        for (input.fields, fields) |field, *out| {
            try execution.charge(1);
            if (field.documents > input.live_documents or field.tokens < field.documents or field.sum_doc_freq < field.documents or field.sum_doc_freq > field.tokens or (field.documents == 0 and field.tokens != 0)) return error.InvalidCorpus;
            out.* = .{ .documents = field.documents, .tokens = field.tokens, .max_doc = input.live_documents, .sum_doc_freq = field.sum_doc_freq, .avgdl = if (field.documents == 0) 1 else @as(f32, @floatFromInt(field.tokens)) / @as(f32, @floatFromInt(field.documents)) };
            hashNumber(&hash, field.documents);
            hashNumber(&hash, field.tokens);
            hashNumber(&hash, field.sum_doc_freq);
        }
        const terms = try a.alloc(Term, input.terms.len);
        var selected_df: u64 = 0;
        var selected_ttf: u64 = 0;
        for (input.terms, terms, 0..) |entry, *out, i| {
            try execution.charge(1 + entry.text.len);
            if (entry.field >= fields.len or entry.text.len > max_term_len) return error.InvalidCorpus;
            const def = schema.borrow().field(entry.field);
            if (!def.isLexical() or entry.df > fields[entry.field].documents or entry.ttf < entry.df or entry.ttf > fields[entry.field].tokens or (entry.df == 0 and entry.ttf != 0)) return error.InvalidCorpus;
            if (i != 0 and order(entry.field, entry.text, input.terms[i - 1]) != .gt) return error.InvalidCorpus;
            if (i == 0 or entry.field != input.terms[i - 1].field) {
                selected_df = 0;
                selected_ttf = 0;
            }
            selected_df = std.math.add(u64, selected_df, entry.df) catch return error.InvalidCorpus;
            selected_ttf = std.math.add(u64, selected_ttf, entry.ttf) catch return error.InvalidCorpus;
            if (selected_df > input.fields[entry.field].sum_doc_freq or selected_ttf > input.fields[entry.field].tokens) return error.InvalidCorpus;
            out.* = entry;
            out.text = try a.dupe(u8, entry.text);
            hashNumber(&hash, entry.field);
            hashText(&hash, entry.text);
            hashNumber(&hash, entry.df);
            hashNumber(&hash, entry.ttf);
        }
        const rewrites = try a.alloc(Rewrite, input.rewrites.len);
        for (input.rewrites, rewrites, 0..) |entry, *out, i| {
            try execution.charge(1);
            if (i != 0 and std.mem.order(u8, &input.rewrites[i - 1].key, &entry.key) != .lt) return error.InvalidCorpus;
            const names = try a.alloc([]const u8, entry.terms.len);
            hash.update(&entry.key);
            hashNumber(&hash, names.len);
            for (entry.terms, names, 0..) |text, *name, j| {
                try execution.charge(1 + text.len);
                if (text.len > max_term_len or (j != 0 and std.mem.order(u8, entry.terms[j - 1], text) != .lt)) return error.InvalidCorpus;
                name.* = try a.dupe(u8, text);
                hashText(&hash, text);
            }
            out.* = .{ .key = entry.key, .terms = names };
        }
        if (input.allow_local_constant_score) hash.update("wimble-local-constant-score-v1");
        owned.* = .{ .allocator = allocator, .storage = storage, .schema = schema.fingerprint(), .fingerprint = hash.finalResult(), .fields = fields, .terms = terms, .rewrites = rewrites, .allow_local_constant_score = input.allow_local_constant_score };
        return @ptrCast(owned);
    }
    pub fn allowsLocalConstantScore(self: *const PreparedCorpus) bool {
        return self.data().allow_local_constant_score;
    }
    pub fn destroy(self: *PreparedCorpus) void {
        const owned = @constCast(self.data());
        const a = owned.allocator;
        owned.storage.deinit();
        a.destroy(owned);
    }
    pub fn schemaFingerprint(self: *const PreparedCorpus) [32]u8 {
        return self.data().schema;
    }
    pub fn fingerprint(self: *const PreparedCorpus) [32]u8 {
        return self.data().fingerprint;
    }
    pub fn fieldStats(self: *const PreparedCorpus) []const stats.Field {
        return self.data().fields;
    }
    pub fn term(self: *const PreparedCorpus, field: u16, text: []const u8) ?Term {
        const terms = self.data().terms;
        var low: usize = 0;
        var high = terms.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (order(field, text, terms[mid]) == .gt) low = mid + 1 else high = mid;
        }
        return if (low < terms.len and order(field, text, terms[low]) == .eq) terms[low] else null;
    }
    pub fn rewrite(self: *const PreparedCorpus, key: [32]u8) ?[]const []const u8 {
        const rewrites = self.data().rewrites;
        var low: usize = 0;
        var high = rewrites.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (std.mem.order(u8, &rewrites[mid].key, &key) == .lt) low = mid + 1 else high = mid;
        }
        return if (low < rewrites.len and std.mem.eql(u8, &rewrites[low].key, &key)) rewrites[low].terms else null;
    }
};

test "explicit corpus owner validates counters and owns source bytes across allocation failures" {
    const a = std.testing.allocator;
    const Schema = @import("../model/schema.zig").Schema;
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    const binding = try NativeSchema.copy(a, &schema);
    defer binding.release();
    var text = [_]u8{ 'a', 'l', 'p', 'h', 'a' };
    const input = Input{ .binding = @splat(1), .live_documents = 1, .fields = &.{.{ .documents = 1, .tokens = 1, .sum_doc_freq = 1 }}, .terms = &.{.{ .field = 0, .text = &text, .df = 1, .ttf = 1 }} };
    const owned = try PreparedCorpus.create(a, binding, input);
    defer owned.destroy();
    text[0] = 'z';
    try std.testing.expectEqual(@as(u64, 1), owned.term(0, "alpha").?.df);
    var invalid = input;
    invalid.terms = &.{.{ .field = 0, .text = "alpha", .df = 2, .ttf = 2 }};
    try std.testing.expectError(error.InvalidCorpus, PreparedCorpus.create(a, binding, invalid));
    invalid.terms = &.{ .{ .field = 0, .text = "alpha", .df = 1, .ttf = 1 }, .{ .field = 0, .text = "beta", .df = 1, .ttf = 1 } };
    try std.testing.expectError(error.InvalidCorpus, PreparedCorpus.create(a, binding, invalid));
    const Case = struct {
        fn run(allocator: A, native: *NativeSchema, source: Input) !void {
            const corpus = try PreparedCorpus.create(allocator, native, source);
            defer corpus.destroy();
        }
    };
    try @import("../testing/allocations.zig").checkAllFailures(a, Case.run, .{ binding, input });
}
