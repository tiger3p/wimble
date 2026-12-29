//! Immutable snapshot-wide query statistics; segment cursors never mutate these.
const allocation_test_mod = @import("../testing/allocations.zig");
const similarity_mod = @import("score/similarity.zig");
const norm_table_mod = @import("score/norm_table.zig");
const formats_mod = @import("../storage/formats.zig");
pub const TermSources = @import("prepare/term_sources.zig");

const std = @import("std");

const NormTable = norm_table_mod.NormTable;
pub const WeightedTerm = struct { term: []const u8, boost: f32 = 1 };

pub const Scoring = struct {
    idf: f32,
    avgdl: f32,
    similarity: similarity_mod.BM25 = .{},
    field: u16 = 0,
    documents: u64 = 0,
    max_doc: u64 = 0,
    sum_doc_freq: ?u64 = null,
    total_tokens: u64 = 0,
    terms: []const similarity_mod.Term = &.{},
    physical_terms: ?[]const similarity_mod.Term = null,
    kind: @FieldType(similarity_mod.Inputs, "kind") = .term,
    pub fn inputs(self: Scoring, frequency: f32, length: u32) similarity_mod.Inputs {
        return .{
            .kind = self.kind,
            .field = self.field,
            .documents = self.documents,
            .max_doc = self.max_doc,
            .sum_doc_freq = self.sum_doc_freq,
            .total_tokens = self.total_tokens,
            .terms = self.terms,
            .physical_terms = self.physical_terms orelse self.terms,
            .idf = self.idf,
            .average_length = self.avgdl,
            .frequency = frequency,
            .length = length,
            .handle = if (self.similarity.provider) |p| p.handle else null,
        };
    }
    pub fn score(self: Scoring, frequency: f32, length: u32) f32 {
        if (self.similarity.provider) |provider| {
            const value = provider.score(provider.context, self.inputs(frequency, length));
            return if (std.math.isFinite(value) and value >= 0) value else std.math.nan(f32);
        }
        return self.idf * self.similarity.tf(frequency, length, self.avgdl);
    }
};
/// Provider-free BM25 for validated positive posting frequencies. This is an
/// execution kernel with optional request/field-owned normalization preparation.
/// Keep the historical f32 operations and their overflow fallback in the same
/// order so terminal collectors and the general scorer return identical bits.
pub const BM25Kernel = struct {
    idf: f32,
    k1: f32,
    b: f32,
    average: f32,
    numerator: f32,
    one_minus_b: f32,
    /// Non-null only after bindNormTable proves every positive-u32 input safe.
    norm_table: ?*const NormTable,

    pub fn init(scoring: *const Scoring) ?BM25Kernel {
        if (scoring.similarity.provider != null) return null;
        return .{
            .idf = scoring.idf,
            .k1 = scoring.similarity.k1,
            .b = scoring.similarity.b,
            .average = if (scoring.avgdl > 0) scoring.avgdl else 1,
            .numerator = scoring.similarity.k1 + 1,
            .one_minus_b = 1 - scoring.similarity.b,
            .norm_table = null,
        };
    }

    pub fn bindNormTable(self: *BM25Kernel, table: ?*const NormTable) void {
        self.norm_table = null;
        const candidate = table orelse return;
        const maximum_frequency: f32 = @floatFromInt(std.math.maxInt(u32));
        if (candidate.finite_denominator and self.numerator >= 0 and
            self.numerator <= std.math.floatMax(f32) / maximum_frequency)
            self.norm_table = candidate;
    }

    /// frequency must come from a validated posting, which is always positive.
    pub inline fn score(self: *const BM25Kernel, frequency: u32, length: u32) f32 {
        if (self.k1 == 0) return self.idf;
        const f: f32 = @floatFromInt(frequency);
        const len: f32 = @floatFromInt(length);
        const denominator = f + self.k1 * (self.one_minus_b + self.b * len / self.average);
        const product = f * self.numerator;
        if (std.math.isFinite(product) and std.math.isFinite(denominator)) return self.idf * (product / denominator);
        const wide_f: f64 = f;
        const wide_k: f64 = self.k1;
        const wide_b: f64 = self.b;
        const tf: f32 = @floatCast(wide_f * (wide_k + 1) / (wide_f + wide_k * (1 - wide_b + wide_b * @as(f64, len) / @as(f64, self.average))));
        return self.idf * tf;
    }

    pub inline fn scoreNorm(self: *const BM25Kernel, frequency: u32, norm: u8) f32 {
        if (self.norm_table) |table| {
            const f: f32 = @floatFromInt(frequency);
            const denominator = f + table.values[norm];
            const product = f * self.numerator;
            return self.idf * (product / denominator);
        }
        return self.score(frequency, formats_mod.dequantizeLen(norm));
    }

    /// Reuse the existing batch destination. The table proves denominator
    /// bounds once; the numerator proof covers every validated u32 frequency.
    /// Unsupported/extreme parameters retain the scalar overflow fallback.
    pub fn scoreNormBatch(self: *const BM25Kernel, docs: []const u32, frequencies: []const u32, norms: []const u8, out: []f32) bool {
        const table = self.norm_table orelse return false;
        std.debug.assert(docs.len == frequencies.len and docs.len == out.len);
        const V = @Vector(8, f32);
        var i: usize = 0;
        while (i + 8 <= docs.len) : (i += 8) {
            var normalization: [8]f32 = undefined;
            inline for (0..8) |lane| {
                const doc = docs[i + lane];
                const norm = if (doc < norms.len) norms[doc] else formats_mod.quantizeLen(1);
                normalization[lane] = table.values[norm];
            }
            const frequency: V = @floatFromInt(@as(@Vector(8, u32), frequencies[i..][0..8].*));
            const denominator = frequency + @as(V, normalization);
            const product = frequency * @as(V, @splat(self.numerator));
            out[i..][0..8].* = @as(V, @splat(self.idf)) * (product / denominator);
        }
        for (i..docs.len) |slot| {
            const doc = docs[slot];
            const norm = if (doc < norms.len) norms[doc] else formats_mod.quantizeLen(1);
            out[slot] = self.scoreNorm(frequencies[slot], norm);
        }
        return true;
    }
};

test "BM25 shared norm preparation preserves score bits and immutable statistics" {
    const formats = formats_mod;
    for ([_][3]f32{ .{ 1.2, 0.75, 17 }, .{ 2, 0, 1 }, .{ 2, 1, 250 }, .{ 0, 0.75, 17 }, .{ std.math.floatMax(f32) / 0x1p32, 0, 1 }, .{ std.math.floatMax(f32) / 0x1p31, 0, 1 }, .{ std.math.floatMax(f32), 1, 0.001 } }) |p| {
        var table: NormTable = undefined;
        table.init(p[0], p[1], p[2]);
        const original = Scoring{ .idf = 2, .avgdl = p[2], .similarity = .{ .k1 = p[0], .b = p[1] } };
        const plain = BM25Kernel.init(&original).?;
        var prepared = plain;
        prepared.bindNormTable(&table);
        for (0..256) |i| for ([_]u32{ 1, 2, 127, std.math.maxInt(u32) }) |freq| {
            const norm: u8 = @intCast(i);
            try std.testing.expectEqual(@as(u32, @bitCast(plain.score(freq, formats.dequantizeLen(norm)))), @as(u32, @bitCast(prepared.scoreNorm(freq, norm))));
        };
        var docs: [129]u32 = undefined;
        var frequencies: [129]u32 = undefined;
        var norms: [128]u8 = undefined;
        var output: [129]f32 = undefined;
        for (&docs, &frequencies, 0..) |*doc, *frequency, i| {
            doc.* = @intCast(i * 7 % 193);
            frequency.* = ([_]u32{ 1, 2, 127, std.math.maxInt(u32) })[i % 4];
        }
        for (&norms, 0..) |*norm, i| norm.* = @intCast(i * 73 % 256);
        for (0..130) |n| {
            const used = prepared.scoreNormBatch(docs[0..n], frequencies[0..n], &norms, output[0..n]);
            if (!used) {
                try std.testing.expect(!table.finite_denominator or prepared.numerator > std.math.floatMax(f32) / @as(f32, @floatFromInt(std.math.maxInt(u32))));
                continue;
            }
            for (0..n) |i| {
                const norm = if (docs[i] < norms.len) norms[docs[i]] else formats.quantizeLen(1);
                try std.testing.expectEqual(@as(u32, @bitCast(plain.score(frequencies[i], formats.dequantizeLen(norm)))), @as(u32, @bitCast(output[i])));
            }
        }
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fields = [_]Field{.{ .avgdl = 17 }};
    var original = Statistics{ .fields = &fields };
    try original.terms.put(a, .{ .field = 0, .term = "alpha" }, .{ .doc_freq = 200, .scoring = .{ .idf = 2, .avgdl = 17 } });
    try original.terms.put(a, .{ .field = 0, .term = "beta" }, .{ .doc_freq = 200, .scoring = .{ .idf = 3, .avgdl = 17 } });
    var table: NormTable = undefined;
    table.init(1.2, 0.75, 17);
    const tables = [_]?*const NormTable{&table};
    var prepared = original;
    prepared.norm_tables = &tables;
    try std.testing.expect(prepared.normTable(0) == &table);
    try std.testing.expectEqual((try original.get(0, "alpha")).idf, (try prepared.get(0, "alpha")).idf);
    try std.testing.expectEqual(@as(usize, 0), original.norm_tables.len);
}

pub const Field = struct { documents: u64 = 0, tokens: u64 = 0, avgdl: f32 = 1, max_doc: u64 = 0, sum_doc_freq: ?u64 = 0 };
pub const Term = struct { doc_freq: u64, scoring: Scoring };
pub const Key = struct { field: u16, term: []const u8 };
pub const Context = struct {
    pub fn hash(_: @This(), key: Key) u64 {
        return std.hash.Wyhash.hash(key.field, key.term);
    }
    pub fn eql(_: @This(), a: Key, b: Key) bool {
        return a.field == b.field and std.mem.eql(u8, a.term, b.term);
    }
};
/// Own only populated statistics records; hash-table spare capacity contains
/// pointers rather than copies of the large scoring context. Keys stay borrowed.
pub const TermTable = struct {
    const Record = struct {
        value: Term,
        sources: ?TermSources.View = null,
        physical: [1]similarity_mod.Term = undefined,
        fn assign(self: *@This(), value: Term, physical: ?similarity_mod.Term, sources: ?TermSources.View) void {
            self.value = value;
            self.sources = sources;
            if (physical) |descriptor| {
                self.physical[0] = descriptor;
                self.value.scoring.terms = &self.physical;
            }
        }
    };
    entries: std.HashMapUnmanaged(Key, *Record, Context, 80) = .empty,
    pub const empty: TermTable = .{};

    pub fn count(self: *const TermTable) usize {
        return self.entries.count();
    }
    pub fn contains(self: *const TermTable, key: Key) bool {
        return self.entries.contains(key);
    }
    pub fn get(self: *const TermTable, key: Key) ?Term {
        return (self.entries.get(key) orelse return null).value;
    }
    pub fn getPtr(self: *const TermTable, key: Key) ?*Term {
        return &(self.entries.get(key) orelse return null).value;
    }
    /// Null means no saved lookup; a present empty view proves absence.
    pub fn sourceView(self: *const TermTable, key: Key) ?*const TermSources.View {
        const record = self.entries.get(key) orelse return null;
        return if (record.sources) |*view| view else null;
    }
    /// Generic callers retain their supplied descriptor-view contract.
    pub fn put(self: *TermTable, allocator: std.mem.Allocator, key: Key, value: Term) !void {
        return self.store(allocator, key, value, null, null);
    }
    /// Own the single physical descriptor in the stable record allocation.
    /// Text and later-segment locations stay borrowed from the prepared-query
    /// arena, just like the table key; table cleanup only owns each Record.
    pub fn putPhysical(self: *TermTable, allocator: std.mem.Allocator, key: Key, value: Term, physical: similarity_mod.Term, sources: ?TermSources.View) !void {
        std.debug.assert(value.scoring.terms.len == 0 and value.scoring.physical_terms == null);
        return self.store(allocator, key, value, physical, sources);
    }
    fn store(self: *TermTable, allocator: std.mem.Allocator, key: Key, value: Term, physical: ?similarity_mod.Term, sources: ?TermSources.View) !void {
        if (self.entries.get(key)) |record| {
            record.assign(value, physical, sources);
            return;
        }
        const record = try allocator.create(Record);
        errdefer allocator.destroy(record);
        record.assign(value, physical, sources);
        try self.entries.put(allocator, key, record);
    }
    pub fn deinit(self: *TermTable, allocator: std.mem.Allocator) void {
        var values = self.entries.valueIterator();
        while (values.next()) |record| allocator.destroy(record.*);
        self.entries.deinit(allocator);
        self.* = .empty;
    }
};

pub const Statistics = struct {
    fields: []Field,
    corpus_fingerprint: ?[32]u8 = null,
    norm_tables: []const ?*const NormTable = &.{},
    similarity: similarity_mod.BM25 = .{},
    terms: TermTable = .empty,
    term_bytes: usize = 0,
    ttf_cache_hits: u64 = 0,

    pub fn groupFields(self: *const Statistics, allocator: std.mem.Allocator, field: u16, keys: []const Key) !Scoring {
        var result = try self.group(allocator, field, &.{}, .span);
        const entries = try allocator.alloc(similarity_mod.Term, keys.len);
        for (keys, entries) |key, *entry| {
            const stats = try self.get(key.field, key.term);
            result.idf += stats.idf;
            entry.* = stats.terms[0];
            entry.field = key.field;
        }
        result.terms = entries;
        return result;
    }
    pub fn group(self: *const Statistics, allocator: std.mem.Allocator, field: u16, terms: []const []const u8, kind: @FieldType(similarity_mod.Inputs, "kind")) !Scoring {
        var result = Scoring{ .idf = 0, .avgdl = self.fields[field].avgdl, .similarity = self.similarity, .field = field, .documents = self.fields[field].documents, .max_doc = self.fields[field].max_doc, .sum_doc_freq = self.fields[field].sum_doc_freq, .total_tokens = self.fields[field].tokens, .kind = kind };
        const entries = try allocator.alloc(similarity_mod.Term, terms.len);
        for (terms, entries) |text, *entry| {
            const stats = try self.get(field, text);
            result.idf += stats.idf;
            entry.* = stats.terms[0];
        }
        result.terms = entries;
        return result;
    }
    /// Lucene BlendedTermQuery: maximum DF and sum of TTF for every occurrence,
    /// including duplicate clauses. Unknown TTF remains unknown, never fabricated.
    pub fn blended(self: *const Statistics, allocator: std.mem.Allocator, field: u16, terms: []const WeightedTerm) ![]Scoring {
        const scores = try allocator.alloc(Scoring, terms.len);
        errdefer allocator.free(scores);
        var df: u64 = 0;
        var ttf: ?u64 = 0;
        for (terms, scores) |term, *scoring| {
            scoring.* = try self.get(field, term.term);
            const physical = scoring.terms[0];
            df = @max(df, physical.doc_freq);
            if (ttf != null) {
                if (physical.total_term_freq) |count| {
                    ttf = std.math.add(u64, ttf.?, count) catch return error.CorruptFile;
                } else ttf = null;
            }
        }
        const effective = try allocator.alloc(similarity_mod.Term, terms.len);
        for (scores, effective, 0..) |*scoring, *entry, i| {
            scoring.physical_terms = scoring.physical_terms orelse scoring.terms;
            entry.* = .{ .text = scoring.terms[0].text, .doc_freq = df, .total_term_freq = ttf };
            scoring.terms = effective[i .. i + 1];
            scoring.idf = similarity_mod.bm25Idf(scoring.documents, df);
        }
        return scores;
    }
    pub fn get(self: *const Statistics, field: u16, term: []const u8) !Scoring {
        return (self.terms.getPtr(.{ .field = field, .term = term }) orelse return error.CorruptFile).scoring;
    }
    pub fn normTable(self: *const Statistics, field: u16) ?*const NormTable {
        return if (field < self.norm_tables.len) self.norm_tables[field] else null;
    }
};

test "blended statistics retain physical inputs and handle duplicate unknown and overflow TTF" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fields = [_]Field{.{ .documents = 4 }};
    var stats = Statistics{ .fields = &fields };
    defer stats.terms.deinit(a);
    const alpha = [_]similarity_mod.Term{.{ .text = "alpha", .doc_freq = 2, .total_term_freq = 3 }};
    const beta = [_]similarity_mod.Term{.{ .text = "beta", .doc_freq = 3, .total_term_freq = 3 }};
    try stats.terms.put(a, .{ .field = 0, .term = "alpha" }, .{ .doc_freq = 2, .scoring = .{ .idf = 0, .avgdl = 2, .documents = 4, .terms = &alpha } });
    try stats.terms.put(a, .{ .field = 0, .term = "beta" }, .{ .doc_freq = 3, .scoring = .{ .idf = 0, .avgdl = 2, .documents = 4, .terms = &beta } });
    const terms = [_]WeightedTerm{ .{ .term = "alpha" }, .{ .term = "beta" }, .{ .term = "alpha" } };
    const result = try stats.blended(alloc, 0, &terms);
    for (result) |scoring| {
        try std.testing.expectEqual(@as(u64, 3), scoring.terms[0].doc_freq);
        try std.testing.expectEqual(@as(?u64, 9), scoring.terms[0].total_term_freq);
    }
    try std.testing.expectEqual(@as(u64, 2), result[0].physical_terms.?[0].doc_freq);
    try std.testing.expectEqual(@as(?u64, 3), result[0].physical_terms.?[0].total_term_freq);
    try std.testing.expectEqual(@as(u64, 2), (try stats.get(0, "alpha")).terms[0].doc_freq);
    var missing = alpha;
    missing[0].total_term_freq = null;
    stats.terms.getPtr(.{ .field = 0, .term = "alpha" }).?.scoring.terms = &missing;
    const unknown = try stats.blended(alloc, 0, &terms);
    try std.testing.expectEqual(terms.len, unknown.len);
    for (unknown) |scoring| try std.testing.expectEqual(@as(?u64, null), scoring.terms[0].total_term_freq);
    missing[0].total_term_freq = std.math.maxInt(u64);
    try std.testing.expectError(error.CorruptFile, stats.blended(alloc, 0, &terms));
}

test "term statistics table retains records through growth replacement and allocation failure" {
    const Case = struct {
        fn run(a: std.mem.Allocator) !void {
            var table: TermTable = .empty;
            defer table.deinit(a);
            try table.put(a, .{ .field = 0, .term = "alpha" }, .{ .doc_freq = 7, .scoring = .{ .idf = 2, .avgdl = 3 } });
            const held = table.getPtr(.{ .field = 0, .term = "alpha" }).?;
            for (1..100) |i| try table.put(a, .{ .field = @intCast(i), .term = "alpha" }, .{ .doc_freq = i, .scoring = .{ .idf = 1, .avgdl = 2 } });
            try std.testing.expectEqual(@as(usize, 100), table.count());
            try std.testing.expectEqual(held, table.getPtr(.{ .field = 0, .term = "alpha" }).?);
            try std.testing.expectEqual(@as(u64, 7), held.doc_freq);
            try table.put(a, .{ .field = 0, .term = "alpha" }, .{ .doc_freq = 9, .scoring = .{ .idf = 5, .avgdl = 3 } });
            try std.testing.expectEqual(@as(u64, 9), held.doc_freq);
            try std.testing.expectEqual(@as(f32, 5), table.get(.{ .field = 0, .term = "alpha" }).?.scoring.idf);
            try std.testing.expect(!table.contains(.{ .field = 101, .term = "alpha" }));
            try std.testing.expect(table.get(.{ .field = 0, .term = "missing" }) == null);
        }
    };
    try Case.run(std.testing.allocator);
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Case.run, .{});
}

test "BM25 posting kernel preserves general score bits and overflow fallback" {
    for ([_]f32{ 0, 1.2, 2, std.math.floatMax(f32) }) |k| {
        for ([_]f32{ 0, 0.75, 1 }) |b| {
            for ([_]f32{ -1, 0, 0x1p-126, 1, 12.375, std.math.floatMax(f32) }) |average| {
                const scoring = Scoring{ .idf = 1.75, .avgdl = average, .similarity = .{ .k1 = k, .b = b } };
                const kernel = BM25Kernel.init(&scoring).?;
                for ([_]u32{ 1, 2, 31, 128, std.math.maxInt(u32) }) |frequency| {
                    for ([_]u32{ 0, 1, 7, 255, 12345678, std.math.maxInt(u32) }) |length| {
                        const expected = scoring.score(@floatFromInt(frequency), length);
                        const actual = kernel.score(frequency, length);
                        try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(actual)));
                    }
                }
            }
        }
    }
}

test "BM25 posting kernel matches independent formulas and rejects providers" {
    // With k1=2 and b=0, idf=2, independent expected scores are 2, 3, 4.
    const scoring = Scoring{ .idf = 2, .avgdl = 7, .similarity = .{ .k1 = 2, .b = 0 } };
    const kernel = BM25Kernel.init(&scoring).?;
    for ([_]u32{ 1, 2, 4 }, [_]f32{ 2, 3, 4 }) |frequency, expected| {
        try std.testing.expectEqual(expected, kernel.score(frequency, 200));
    }
    // Length-sensitive case: 2 * ((3 * 3) / (3 + 2 * 8 / 4)) = 18/7.
    const normalized = Scoring{ .idf = 2, .avgdl = 4, .similarity = .{ .k1 = 2, .b = 1 } };
    const normalized_kernel = BM25Kernel.init(&normalized).?;
    try std.testing.expectApproxEqAbs(@as(f32, 18.0 / 7.0), normalized_kernel.score(3, 8), 0.000001);
    const saturated = Scoring{ .idf = 2, .avgdl = 4, .similarity = .{ .k1 = 0, .b = 1 } };
    const saturated_kernel = BM25Kernel.init(&saturated).?;
    try std.testing.expectEqual(@as(f32, 2), saturated_kernel.score(31, 800));
    const Provider = struct {
        fn score(_: []const u8, input: similarity_mod.Inputs) f32 {
            return input.frequency * 7;
        }
    };
    var custom = scoring;
    custom.similarity.provider = .{ .name = "kernel-must-not-replace-provider", .score = Provider.score };
    try std.testing.expect(BM25Kernel.init(&custom) == null);
    try std.testing.expectEqual(@as(f32, 14), custom.score(2, 200));
}

test "term statistics owned physical descriptor survives stack reuse growth and replacement" {
    const Case = struct {
        fn run(a: std.mem.Allocator) !void {
            var table: TermTable = .empty;
            defer table.deinit(a);
            const key = Key{ .field = 0, .term = "alpha" };
            var physical = similarity_mod.Term{ .text = "alpha", .doc_freq = 7, .total_term_freq = 11 };
            const later = [_]TermSources.Source{.{ .segment = 2, .offset = 99, .doc_freq = 4 }};
            try table.putPhysical(a, key, .{ .doc_freq = 7, .scoring = .{ .idf = 2, .avgdl = 3 } }, physical, .{ .first = .{ .segment = 0, .offset = 17, .doc_freq = 3 }, .more = &later });
            try std.testing.expectEqual(@as(u64, 17), table.sourceView(key).?.find(0).?.offset);
            try std.testing.expect(table.sourceView(key).?.find(1) == null);
            try std.testing.expectEqual(@as(u64, 99), table.sourceView(key).?.find(2).?.offset);
            const held = table.getPtr(key).?;
            const address = held.scoring.terms.ptr;
            physical.doc_freq = 999;
            for (1..40) |i| try table.putPhysical(a, .{ .field = @intCast(i), .term = "alpha" }, .{ .doc_freq = i, .scoring = .{ .idf = 1, .avgdl = 2 } }, .{ .text = "alpha", .doc_freq = i }, null);
            try std.testing.expectEqual(address, table.getPtr(key).?.scoring.terms.ptr);
            try std.testing.expectEqual(@as(u64, 7), held.scoring.terms[0].doc_freq);
            try std.testing.expectEqual(@as(?u64, 11), held.scoring.terms[0].total_term_freq);
            try table.putPhysical(a, key, .{ .doc_freq = 9, .scoring = .{ .idf = 3, .avgdl = 3 } }, .{ .text = "alpha", .doc_freq = 9 }, null);
            try std.testing.expect(table.sourceView(key) == null);
            try std.testing.expectEqual(held, table.getPtr(key).?);
            try std.testing.expectEqual(address, held.scoring.terms.ptr);
            try std.testing.expectEqual(@as(u64, 9), held.scoring.terms[0].doc_freq);
            const retained = held.*;
            // Generic replacement must keep a borrowed view, including a view
            // into this record, without overwriting the owned physical slot.
            try table.put(a, key, retained);
            try std.testing.expectEqual(@as(u64, 9), held.scoring.terms[0].doc_freq);
        }
    };
    try Case.run(std.testing.allocator);
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Case.run, .{});
}
