//! Unit and contract tests for immutable per-segment HNSW (`hnsw.zig`).
const std = @import("std");
const hnsw = @import("hnsw.zig");
const allocation_test_mod = @import("../testing/allocations.zig");
const vectors = @import("column.zig");
const formats = @import("../storage/formats.zig");
const contract = @import("search.zig");
const config_mod = @import("config.zig");
const execution_mod = @import("../runtime/execution.zig");
const rotated = @import("rotated.zig");
const product = @import("product.zig");
const scalar8 = @import("scalar8.zig");
const binary = @import("binary.zig");
const kernel = @import("kernel.zig");
const tree_mod = @import("../spatial/tree.zig");

const A = std.mem.Allocator;
const Reader = hnsw.Reader;
const FieldBuild = hnsw.FieldBuild;
const BuildOptions = hnsw.BuildOptions;
const Options = hnsw.Options;
const Outcome = hnsw.Outcome;
const writeFields = hnsw.writeFields;
const searchControlledQuery = hnsw.searchControlledQuery;
const ScalarQueryDistance = hnsw.ScalarQueryDistance;
const BinaryQueryDistance = hnsw.BinaryQueryDistance;
const ProductQueryDistance = hnsw.ProductQueryDistance;
const QueryDistance = hnsw.QueryDistance;
const scoreOriginalNavigationRow = hnsw.scoreOriginalNavigationRow;
const Builder = hnsw.Builder;
const DenseBuildSource = hnsw.DenseBuildSource;
const PayloadField = hnsw.PayloadField;
const bit = hnsw.bit;
const better = hnsw.better;
const absent = hnsw.absent;
const Candidate = hnsw.Candidate;

fn testWriteAllFields(a: A, sink: *formats.Sink, vr: vectors.Reader, options: BuildOptions) !void {
    const fields = try a.alloc(FieldBuild, vr.num_fields);
    defer a.free(fields);
    var it = vr.fieldIterator();
    for (fields) |*selected| {
        const entry = it.next() orelse return error.CorruptFile;
        selected.* = .{ .fid = entry.id, .options = options };
    }
    try writeFields(a, sink, vr, fields);
}

fn testSearch(a: A, graph: Reader, field: Reader.Field, vr: anytype, vf: vectors.Reader.Field, query: []const f32, eligible: []const u8, k: usize, options: Options) !Outcome {
    var scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
    scope.enter();
    defer scope.leave();
    var execution = contract.Execution{ .options = options };
    const prepared = try vectors.PreparedQuery.init(query, vf.dimensions, vf.metric);
    return searchControlledQuery(a, graph, field, vr, vf, prepared, .{ .docs = graph.num_docs, .filter = .{ .dense = eligible } }, k, options, &execution);
}

test "ANN graph codec validates topology presence checksums and truncation" {
    const a = std.testing.allocator;
    var vector_image: std.ArrayList(u8) = .empty;
    defer vector_image.deinit(a);
    try vectors.write(&vector_image, a, 4, &.{.{ .field_id = 2, .dimensions = 2, .metric = .l2, .values = &.{ 1, 0, 0, 0, 0, 1, 1, 1 }, .present = &.{ true, false, true, true } }});
    const vr = try vectors.Reader.init(vector_image.items);
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    var output = formats.ListSink{ .list = &image, .gpa = a };
    var sink = output.sink();
    try testWriteAllFields(a, &sink, vr, .{ .m = 2, .ef_construction = 8 });
    const graph = try Reader.init(image.items);
    try graph.validateVectorSubset(vr);
    try std.testing.expectEqual(@as(u32, 3), graph.field(2).?.count);
    try std.testing.expectEqual(@as(?u8, null), graph.level(graph.field(2).?, 1));
    for (0..image.items.len) |end| try std.testing.expectError(error.CorruptFile, Reader.init(image.items[0..end]));
    const clean = try a.dupe(u8, image.items);
    defer a.free(clean);
    const field = graph.field(2).?;
    const node_offset = field.start + @as(usize, @intCast(formats.getU64(image.items, field.start)));
    // A valid checksum cannot make a self edge, missing target, or wrong layer valid.
    for ([_]u32{ 0, 1, 4 }) |target| {
        @memcpy(image.items, clean);
        std.mem.writeInt(u32, image.items[node_offset + 4 ..][0..4], target, .little);
        std.mem.writeInt(u32, image.items[image.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(image.items[0 .. image.items.len - 4]), .little);
        try std.testing.expectError(error.CorruptFile, Reader.init(image.items));
    }
    // The entry directory must contain only present nodes in level order.
    @memcpy(image.items, clean);
    std.mem.writeInt(u32, image.items[field.entry_start..][0..4], 1, .little);
    std.mem.writeInt(u32, image.items[image.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(image.items[0 .. image.items.len - 4]), .little);
    try std.testing.expectError(error.CorruptFile, Reader.init(image.items));
    @memcpy(image.items, clean);
    const filtered = try testSearch(a, graph, field, vr, vr.field(2).?, &.{ 1, 0 }, &.{0b00001100}, 2, .{ .mode = .ann, .ef_search = 8 });
    defer a.free(filtered.candidates);
    try std.testing.expectEqual(@as(usize, 2), filtered.candidates.len);
    try std.testing.expect(filtered.candidates[0].doc != filtered.candidates[1].doc);
    for (filtered.candidates) |candidate| try std.testing.expect(candidate.doc == 2 or candidate.doc == 3);
    try std.testing.expectError(error.InvalidVector, testSearch(a, graph, field, vr, vr.field(2).?, &.{1}, &.{0b00001100}, 2, .{}));
    try std.testing.expectError(error.QueryTooComplex, testSearch(a, graph, field, vr, vr.field(2).?, &.{ 1, 0 }, &.{0b00001100}, 2, .{ .max_work = 0 }));
    var parent = execution_mod.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true };
    parent.enter();
    defer parent.leave();
    var control = contract.Execution{ .options = .{} };
    const prepared_q = try vectors.PreparedQuery.init(&.{ 1, 0 }, 2, .l2);
    const reference = try searchControlledQuery(a, graph, field, vr, vr.field(2).?, prepared_q, .{ .docs = graph.num_docs, .filter = .{ .dense = &.{0b00001100} } }, 2, .{}, &control);
    defer a.free(reference.candidates);
    const required = parent.work.load(.monotonic);
    try std.testing.expect(required > 0);
    parent.work.store(0, .monotonic);
    const exact = try testSearch(a, graph, field, vr, vr.field(2).?, &.{ 1, 0 }, &.{0b00001100}, 2, .{ .max_work = required });
    defer a.free(exact.candidates);
    try std.testing.expectEqualSlices(Candidate, reference.candidates, exact.candidates);
    try std.testing.expectEqual(required, parent.work.load(.monotonic));
    try std.testing.expect(execution_mod.borrowCurrent() == &parent);
    parent.work.store(0, .monotonic);
    try std.testing.expectError(error.QueryTooComplex, testSearch(a, graph, field, vr, vr.field(2).?, &.{ 1, 0 }, &.{0b00001100}, 2, .{ .max_work = required - 1 }));
    try std.testing.expect(execution_mod.borrowCurrent() == &parent);
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, testSearch(a, graph, field, vr, vr.field(2).?, &.{ 1, 0 }, &.{0b00001100}, 2, .{ .cancelled = &cancelled }));
    try std.testing.expect(execution_mod.borrowCurrent() == &parent);
}

test "ANN construction and navigation release every failed allocation" {
    const a = std.testing.allocator;
    var vector_image: std.ArrayList(u8) = .empty;
    defer vector_image.deinit(a);
    try vectors.write(&vector_image, a, 5, &.{.{ .field_id = 0, .dimensions = 2, .metric = .dot, .values = &.{ 1, 0, 0, 1, 1, 1, -1, -1, 2, 3 }, .present = &.{ true, true, true, true, true } }});
    const vr = try vectors.Reader.init(vector_image.items);
    const Operation = struct {
        fn run(allocator: A, reader: vectors.Reader) !void {
            var image: std.ArrayList(u8) = .empty;
            defer image.deinit(allocator);
            var output = formats.ListSink{ .list = &image, .gpa = allocator };
            var sink = output.sink();
            try testWriteAllFields(allocator, &sink, reader, .{ .m = 2, .ef_construction = 8 });
            const graph = try Reader.init(image.items);
            const found = try testSearch(allocator, graph, graph.field(0).?, reader, reader.field(0).?, &.{ 1, 0 }, &.{0b00011111}, 3, .{ .mode = .ann, .ef_search = 8 });
            defer allocator.free(found.candidates);
            try std.testing.expect(found.candidates.len >= 3);
        }
    };
    try allocation_test_mod.checkAllFailures(a, Operation.run, .{vr});
}

test "ANN stored norms and incremental pruning preserve reference scores and ordered graph edges" {
    const a = std.testing.allocator;
    const docs = 96;
    const dimensions = 8;
    var values: [docs * dimensions]f32 = undefined;
    var present: [docs]bool = undefined;
    for (0..docs) |doc| {
        present[doc] = doc % 11 != 0;
        for (0..dimensions) |dim| values[doc * dimensions + dim] = @floatFromInt(@as(i32, @intCast((doc % 7 + dim) % 9)) - 4);
    }
    const Reference = struct {
        fn select(distance: anytype, candidates: []const Candidate, selected: []Candidate) !Builder.Selection {
            var count: usize = 0;
            for (candidates) |candidate| {
                var diverse = true;
                for (selected[0..count]) |prior| {
                    if (try distance.between(candidate.doc, prior.doc) > candidate.score) {
                        diverse = false;
                        break;
                    }
                }
                if (diverse) {
                    selected[count] = candidate;
                    count += 1;
                    if (count == selected.len) return .{ .count = count, .processed = @intCast(count) };
                }
            }
            const processed: u8 = @intCast(count);
            for (candidates) |candidate| {
                var already = false;
                for (selected[0..count]) |s| if (s.doc == candidate.doc) {
                    already = true;
                    break;
                };
                if (already) continue;
                selected[count] = candidate;
                count += 1;
                if (count == selected.len) break;
            }
            return .{ .count = count, .processed = processed };
        }
    };
    for ([_]vectors.Metric{ .dot, .cosine, .l2, .manhattan }) |metric| {
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        try vectors.write(&image, a, docs, &.{.{ .field_id = 0, .dimensions = dimensions, .metric = metric, .values = &values, .present = &present }});
        const vr = try vectors.Reader.init(image.items);
        const field = vr.field(0).?;
        var optimized = try Builder.init(a, docs, .{ .m = 4, .ef_construction = 24 }, false);
        defer optimized.deinit();
        var src = try DenseBuildSource(false).init(a, vr, field);
        defer src.deinit(a);
        try optimized.build(src, 0);
        // Verify diversity selection with known-processed prefix matches reference selection
        // with strictly fewer pairwise distance evaluations.
        var cands: [12]Candidate = undefined;
        var ccount: usize = 0;
        const dist0 = src.distance(1);
        for (2..docs) |d| if (present[d] and ccount < cands.len) {
            cands[ccount] = .{ .doc = @intCast(d), .score = try dist0.score(@intCast(d)) };
            ccount += 1;
        };
        std.mem.sort(Candidate, cands[0..ccount], {}, struct {
            fn less(_: void, lhs: Candidate, rhs: Candidate) bool {
                return better(lhs, rhs);
            }
        }.less);
        var ref_sel: [8]Candidate = undefined;
        var opt_sel: [8]Candidate = undefined;
        const first_sel = try Reference.select(dist0, cands[0 .. ccount - 1], ref_sel[0..8]);
        var known_docs: [8]u32 = undefined;
        for (0..first_sel.processed) |ki| known_docs[ki] = ref_sel[ki].doc;
        var full_work = execution_mod.Scope{ .max_work = std.math.maxInt(usize), .cancelled = null };
        const ref_full = blk: {
            full_work.enter();
            defer full_work.leave();
            break :blk try Reference.select(dist0, cands[0..ccount], ref_sel[0..8]);
        };
        var reused_work = execution_mod.Scope{ .max_work = std.math.maxInt(usize), .cancelled = null };
        const opt_full = blk: {
            reused_work.enter();
            defer reused_work.leave();
            break :blk try Builder.select(dist0, cands[0..ccount], opt_sel[0..8], known_docs[0..first_sel.processed]);
        };
        try std.testing.expectEqual(ref_full.count, opt_full.count);
        try std.testing.expectEqualSlices(Candidate, ref_sel[0..ref_full.count], opt_sel[0..opt_full.count]);
        if (first_sel.processed >= 2) try std.testing.expect(reused_work.work.load(.monotonic) < full_work.work.load(.monotonic));
        var integrity_only_edges: usize = 0;
        for (optimized.nodes, 0..) |right, doc_idx| {
            if (!right.isPresent()) continue;
            const r = optimized.levelDocs(@intCast(doc_idx), 0);
            integrity_only_edges += r.len - right.base_navigation_degree;
        }
        try std.testing.expect(integrity_only_edges > 0);
        for (0..docs) |left| if (present[left]) {
            for (0..docs) |right| if (present[right]) {
                var dot: f64 = 0;
                var an: f64 = 0;
                var bn: f64 = 0;
                var squared: f64 = 0;
                var absolute: f64 = 0;
                for (0..dimensions) |dim| {
                    const x: f64 = values[left * dimensions + dim];
                    const y: f64 = values[right * dimensions + dim];
                    dot += x * y;
                    an += x * x;
                    bn += y * y;
                    squared += (x - y) * (x - y);
                    absolute += @abs(x - y);
                }
                const wanted = switch (metric) {
                    .dot => dot,
                    .l2 => -squared,
                    .manhattan => -absolute,
                    .cosine => std.math.clamp(dot / @sqrt(an * bn), -1, 1),
                };
                try std.testing.expectApproxEqAbs(wanted, try src.distance(@intCast(left)).score(@intCast(right)), 1e-6);
                const got_q = switch (field.datatype) {
                    inline else => |dt| switch (field.metric) {
                        inline else => |m| try (QueryDistance(vectors.Reader, dt, m){ .reader = vr, .field = field, .query = values[left * dimensions ..][0..dimensions], .query_norm = an }).scoreQuery(@intCast(right)),
                    },
                };
                try std.testing.expectEqual(wanted, got_q);
            };
        };
    }
}

test "ANN borrowed cosine rows recompute norms after caller mutation" {
    const a = std.testing.allocator;
    const dimensions = 5;
    const docs = 3;
    const query = [_]f32{ 1, 2, -3, 4, -5 };
    var values = [_]f32{ 1, 2, 3, 4, 5, 2, -1, 3, -4, 5, 3, 0, 1, -2, 4 };
    var vector_image: std.ArrayList(u8) = .empty;
    defer vector_image.deinit(a);
    try vectors.write(&vector_image, a, docs, &.{.{ .field_id = 0, .dimensions = dimensions, .metric = .cosine, .values = &values, .present = &.{ true, true, true } }});
    const vr = try vectors.Reader.init(vector_image.items);
    const vf = vr.field(0).?;
    var graph_image: std.ArrayList(u8) = .empty;
    defer graph_image.deinit(a);
    var output = formats.ListSink{ .list = &graph_image, .gpa = a };
    var sink = output.sink();
    try testWriteAllFields(a, &sink, vr, .{ .m = 2, .ef_construction = 8 });
    const graph = try Reader.init(graph_image.items);

    // Reader borrows caller storage. Existing persisted norms no longer match
    // these valid changed rows, so public search must score current components.
    values[dimensions] = 11;
    values[2 * dimensions + 1] = -7;
    std.mem.writeInt(u32, vector_image.items[vf.start + vf.stride + 1 ..][0..4], @bitCast(values[dimensions]), .little);
    std.mem.writeInt(u32, vector_image.items[vf.start + 2 * vf.stride + 5 ..][0..4], @bitCast(values[2 * dimensions + 1]), .little);
    const result = try testSearch(a, graph, graph.field(0).?, vr, vf, &query, &.{0b00000111}, docs, .{ .mode = .ann, .ef_search = 8 });
    defer a.free(result.candidates);
    try std.testing.expectEqual(@as(usize, docs), result.candidates.len);
    for (result.candidates) |candidate| {
        var dot: f64 = 0;
        var an: f64 = 0;
        var bn: f64 = 0;
        for (query, values[@as(usize, candidate.doc) * dimensions ..][0..dimensions]) |component, value| {
            const x: f64 = component;
            const y: f64 = value;
            dot += x * y;
            an += x * x;
            bn += y * y;
        }
        try std.testing.expectEqual(std.math.clamp(dot / @sqrt(an * bn), -1, 1), candidate.score);
    }
    // The same checked borrow may change to invalid components after init.
    // Every visited row must propagate the existing kernel proof to search.
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32) }) |invalid| {
        for (0..docs) |doc| std.mem.writeInt(u32, vector_image.items[vf.start + doc * vf.stride + 1 ..][0..4], @bitCast(invalid), .little);
        try std.testing.expectError(error.CorruptFile, testSearch(a, graph, graph.field(0).?, vr, vf, &query, &.{0b00000111}, docs, .{ .mode = .ann, .ef_search = 8 }));
    }
}

test "ANN query row kernels preserve scalar8 arithmetic with packed and indirect rows" {
    const a = std.testing.allocator;
    const dims = 5;
    const docs = 3;
    const query = [_]f32{ 0.75, -1.125, 2.25, -0.5, 1.0625 };
    const values = [_]f32{ 1, -2, 3, -4, 5, -2, 4, -6, 8, -10, 3, 6, -9, -12, 15 };
    const codes = [_][dims]i8{ .{ 7, -3, 11, -127, 53 }, .{ 0, 125, -17, 3, -1 }, .{ -42, 51, 67, -89, 95 } };
    const scales = [_]f64{ 0.125, 1.25, 0.5 };
    for ([_]vectors.Metric{ .dot, .cosine, .l2, .manhattan }) |metric| {
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        try vectors.write(&image, a, docs, &.{.{ .field_id = 0, .dimensions = dims, .metric = metric, .values = &values, .present = &.{ true, true, true } }});
        const vr = try vectors.Reader.init(image.items);
        const prepared = try vectors.PreparedQuery.init(&query, dims, metric);
        for ([_]bool{ false, true }) |indirect| {
            var data: [docs * (8 + dims)]u8 = undefined;
            var offsets: [docs * 8]u8 = undefined;
            for (0..docs) |doc| {
                const start = (if (indirect) docs - 1 - doc else doc) * (8 + dims);
                std.mem.writeInt(u64, offsets[doc * 8 ..][0..8], start, .little);
                std.mem.writeInt(u64, data[start..][0..8], @bitCast(scales[doc]), .little);
                for (codes[doc], 0..) |code, dim| data[start + 8 + dim] = @bitCast(code);
            }
            var field = vr.field(0).?;
            field.quantized = .{ .scalar8 = .{ .offsets = if (indirect) .fromSlice(&offsets) else null, .data = .fromSlice(&data), .stride = 8 + dims } };
            const distance = ScalarQueryDistance{ .storage = field.quantized.?.scalar8, .dimensions = field.dimensions, .metric = field.metric, .query = &query, .query_norm = prepared.squared_norm };
            for (0..docs) |doc| {
                var dot: f64 = 0;
                var an: f64 = 0;
                var bn: f64 = 0;
                var squared: f64 = 0;
                var absolute: f64 = 0;
                for (query, codes[doc]) |component, code| {
                    const x: f64 = component;
                    const y: f64 = @as(f64, @floatFromInt(code)) * scales[doc];
                    dot += x * y;
                    an += x * x;
                    bn += y * y;
                    squared += (x - y) * (x - y);
                    absolute += @abs(x - y);
                }
                const expected = switch (metric) {
                    .dot => dot,
                    .l2 => -squared,
                    .manhattan => -absolute,
                    .cosine => std.math.clamp(dot / @sqrt(an * bn), -1, 1),
                };
                try std.testing.expectEqual(expected, try distance.scoreQuery(@intCast(doc)));
            }
        }
    }
}

test "ANN binary navigation packs and zero pads the query once" {
    const a = std.testing.allocator;
    const dims = 9;
    const docs = 3;
    const query = [_]f32{ 1, -1, 2, -2, 3, -3, 4, -4, 5 };
    const values = [_]f32{
        1,  -1, 1,  -1, 1,  -1, 1,  -1, 1,
        -1, 1,  -1, 1,  -1, 1,  -1, 1,  -1,
        1,  -1, -1, 1,  1,  -1, -1, 1,  1,
    };
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try vectors.write(&image, a, docs, &.{.{ .field_id = 0, .dimensions = dims, .metric = .dot, .values = &values, .present = &.{ true, true, true } }});
    const vr = try vectors.Reader.init(image.items);
    var rows: [docs * 16]u8 = @splat(0);
    rows[0] = 0b01010101;
    rows[1] = 0b00000001;
    rows[16] = 0b10101010;
    rows[17] = 0;
    rows[32] = 0b00110011;
    rows[33] = 0b00000001;
    var field = vr.field(0).?;
    field.quantized = .{ .binary = .{ .offsets = null, .data = .fromSlice(&rows), .stride = 16 } };
    const distance = try BinaryQueryDistance.init(a, field, &query, 0);
    defer distance.deinit(a);
    try std.testing.expectEqual(@as(i16, 9), try distance.scoreQuery(0));
    try std.testing.expectEqual(@as(i16, -9), try distance.scoreQuery(1));
    try std.testing.expectEqual(@as(i16, 1), try distance.scoreQuery(2));
}

test "ANN scalar8 f32 underflow falls back to exact f64 arithmetic" {
    const query = [_]f32{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    var row: [16]u8 = @splat(0);
    row[0] = 127; // orthogonal to query
    // scale * 127 ≈ 1e-23: normal in f32, but (b*b) ≈ 1e-46 underflows f32 to 0.0.
    const tiny_scale: f64 = 1e-23 / 127.0;
    const cos_orth = scalar8.scoreFloat(.cosine, &query, 1.0, &row, tiny_scale);
    try std.testing.expectEqual(@as(f64, 0.0), cos_orth);
    // Subnormal f64 scale that underflows scale_f32 to 0.0 must also fall back to f64.
    const sub_scale: f64 = 1e-46;
    const dot_same = scalar8.scoreFloat(.dot, &[_]f32{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, 1.0, &row, sub_scale);
    try std.testing.expectApproxEqAbs(@as(f64, 127.0) * sub_scale, dot_same, 1e-55);
}

test "ANN prefetched runGraph triggers VisitLimit before trailing neighbor check exhaustion" {
    const a = std.testing.allocator;
    const docs = 20;
    const dims = 4;
    var values: [docs * dims]f32 = undefined;
    var present: [docs]bool = undefined;
    for (0..docs) |doc| {
        present[doc] = true;
        for (0..dims) |dim| values[doc * dims + dim] = @floatFromInt(@as(i32, @intCast((doc + dim * 3) % 11)) - 5);
    }
    var vec_img: std.ArrayList(u8) = .empty;
    defer vec_img.deinit(a);
    try vectors.write(&vec_img, a, docs, &.{.{ .field_id = 0, .dimensions = dims, .metric = .l2, .values = &values, .present = &present }});
    const vr = try vectors.Reader.init(vec_img.items);
    var g_img: std.ArrayList(u8) = .empty;
    defer g_img.deinit(a);
    var ls = formats.ListSink{ .list = &g_img, .gpa = a };
    var sink = ls.sink();
    try testWriteAllFields(a, &sink, vr, .{ .m = 8, .ef_construction = 20 });
    const graph = try Reader.init(g_img.items);
    const mask = [_]u8{ 0xff, 0xff, 0x0f };
    // Tight visit_limit=2 with max_work just enough for entry + 2 visits must return limit_reached
    // rather than aborting with QueryTooComplex from eager pre-scan neighbor checks.
    const outcome = try testSearch(a, graph, graph.field(0).?, vr, vr.field(0).?, &.{ 1, 0, 0, 0 }, &mask, 2, .{
        .mode = .ann,
        .ef_search = 8,
        .visit_limit = 2,
        .max_work = 25,
    });
    defer a.free(outcome.candidates);
    try std.testing.expect(outcome.limit_reached);
}

test "ANN ScalarQueryDistance scoreInt8Simd matches exact integer arithmetic across edge dimensions" {
    const a = std.testing.allocator;
    const test_dims = [_]usize{ 1, 15, 16, 63, 64, 65, 129, 768 };
    for (test_dims) |dims| {
        const q_i8 = try a.alloc(i8, dims);
        defer a.free(q_i8);
        const doc_u8 = try a.alloc(u8, dims);
        defer a.free(doc_u8);
        var ref_dot: i64 = 0;
        var ref_qn: i64 = 0;
        var ref_dn: i64 = 0;
        for (0..dims) |j| {
            const qv: i8 = if (j == 0) -128 else if (j == 1) 127 else @intCast(@as(i32, @intCast((j * 37) % 255)) - 127);
            const dv: i8 = if (j == 0) -128 else if (j == 1) -127 else @intCast(@as(i32, @intCast((j * 53 + 11) % 255)) - 127);
            q_i8[j] = qv;
            doc_u8[j] = @bitCast(dv);
            ref_dot += @as(i64, qv) * @as(i64, dv);
            ref_qn += @as(i64, qv) * @as(i64, qv);
            ref_dn += @as(i64, dv) * @as(i64, dv);
        }
        const q_scale: f64 = 0.0125;
        const d_scale: f64 = 0.025;
        const exp_cos = std.math.clamp(@as(f64, @floatFromInt(ref_dot)) / @sqrt(@as(f64, @floatFromInt(ref_qn)) * @as(f64, @floatFromInt(ref_dn))), -1, 1);
        const exp_dot = @as(f64, @floatFromInt(ref_dot)) * q_scale * d_scale;
        try std.testing.expectEqual(exp_cos, scalar8.scoreInt8Simd(.cosine, q_i8, q_scale, ref_qn, doc_u8, d_scale).?);
        try std.testing.expectEqual(exp_dot, scalar8.scoreInt8Simd(.dot, q_i8, q_scale, ref_qn, doc_u8, d_scale).?);
    }
}

test "ZS-354 Scalar8BuildSource builds accurate quantized HNSW graphs across metrics, edge dimensions, zero rows, and OOM" {
    const a = std.testing.allocator;
    // 1. Edge dimensions + zero/degenerate vectors + dot & cosine + binary shortcuts
    for ([_]vectors.Metric{ .cosine, .dot }) |metric| {
        for ([_]u16{ 1, 17, 64, 65, 128 }) |dims| {
            const docs: u32 = 24;
            const values = try a.alloc(f32, @as(usize, docs) * dims);
            defer a.free(values);
            const present = try a.alloc(bool, docs);
            defer a.free(present);
            for (0..docs) |doc| {
                present[doc] = (doc != 5);
                for (0..dims) |d| {
                    if (doc == 2 and metric == .dot) {
                        // Zero vector exercises exact degenerate fallback in Scalar8Distance.
                        values[doc * dims + d] = 0;
                    } else {
                        const raw: f32 = @floatFromInt(@as(i32, @intCast(((doc + 1) * 19 + d * 7) % 23)) - 11);
                        values[doc * dims + d] = if (raw == 0) 0.5 else raw * 0.1;
                    }
                }
            }
            var vec_img: std.ArrayList(u8) = .empty;
            defer vec_img.deinit(a);
            try vectors.write(&vec_img, a, docs, &.{.{ .field_id = 0, .dimensions = dims, .metric = metric, .values = values, .present = present }});
            const vr = try vectors.Reader.init(vec_img.items);

            for ([_]config_mod.Quantization{ .scalar8, .binary, .product8, .rotated4 }) |quant| {
                var g_img: std.ArrayList(u8) = .empty;
                defer g_img.deinit(a);
                var ls = formats.ListSink{ .list = &g_img, .gpa = a };
                var sink = ls.sink();
                try writeFields(a, &sink, vr, &.{.{
                    .fid = 0,
                    .options = .{ .m = 8, .ef_construction = 32 },
                    .binary_shortcuts = quant == .binary,
                    .quantization = quant,
                }});
                const graph = try Reader.init(g_img.items);
                const gf = graph.field(0).?;
                try std.testing.expectEqual(@as(u32, docs - 1), gf.count);
                try std.testing.expectEqual(quant == .binary, gf.binary_shortcuts);
            }
            // Verify bit-for-bit distance symmetry (including degenerate zero row).
            var src = try DenseBuildSource(true).init(a, vr, vr.field(0).?);
            defer src.deinit(a);
            try std.testing.expectEqual(
                src.distance(0).scoreUncharged(2),
                src.distance(2).scoreUncharged(0),
            );
            try std.testing.expectEqual(
                src.distance(1).scoreUncharged(7),
                src.distance(7).scoreUncharged(1),
            );
        }
    }

    // 2. OOM injection during Scalar8BuildSource.init must leak zero bytes.
    {
        const docs: u32 = 16;
        const dims: u16 = 64;
        var values: [docs * dims]f32 = undefined;
        var present: [docs]bool = @splat(true);
        for (&values, 0..) |*v, i| v.* = @floatFromInt(@as(i32, @intCast((i * 13) % 19)) - 9);
        var vec_img: std.ArrayList(u8) = .empty;
        defer vec_img.deinit(a);
        try vectors.write(&vec_img, a, docs, &.{.{ .field_id = 0, .dimensions = dims, .metric = .cosine, .values = &values, .present = &present }});
        const vr = try vectors.Reader.init(vec_img.items);
        const vf = vr.field(0).?;
        for (0..4) |fail_idx| {
            var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
            if (DenseBuildSource(true).init(fa.allocator(), vr, vf)) |src_ok| {
                var s = src_ok;
                s.deinit(fa.allocator());
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
    }

    // 3. Clustered 128d cosine Recall@10 parity check (>= 90% with scalar8 build + ef=64).
    {
        const docs: u32 = 400;
        const dims: u16 = 128;
        var prng = std.Random.DefaultPrng.init(2026);
        const rand = prng.random();
        var centers: [8][dims]f32 = undefined;
        for (&centers) |*c| {
            var n: f64 = 0;
            for (c) |*x| {
                const v: f32 = rand.floatNorm(f32);
                x.* = v;
                n += @as(f64, v) * v;
            }
            const inv: f32 = @floatCast(1.0 / @sqrt(n));
            for (c) |*x| x.* *= inv;
        }
        const values = try a.alloc(f32, @as(usize, docs) * dims);
        defer a.free(values);
        const present = try a.alloc(bool, docs);
        defer a.free(present);
        @memset(present, true);
        for (0..docs) |doc| {
            const c = &centers[doc % centers.len];
            var n: f64 = 0;
            for (0..dims) |d| {
                const v = c[d] + rand.floatNorm(f32) * 0.35;
                values[doc * dims + d] = v;
                n += @as(f64, v) * v;
            }
            const inv: f32 = @floatCast(1.0 / @sqrt(n));
            for (0..dims) |d| values[doc * dims + d] *= inv;
        }
        var vec_img: std.ArrayList(u8) = .empty;
        defer vec_img.deinit(a);
        try vectors.write(&vec_img, a, docs, &.{.{ .field_id = 0, .dimensions = dims, .metric = .cosine, .values = values, .present = present }});
        const vr = try vectors.Reader.init(vec_img.items);
        var g_img: std.ArrayList(u8) = .empty;
        defer g_img.deinit(a);
        var ls = formats.ListSink{ .list = &g_img, .gpa = a };
        var sink = ls.sink();
        try writeFields(a, &sink, vr, &.{.{
            .fid = 0,
            .options = .{ .m = 16, .ef_construction = 128 },
            .quantization = .scalar8,
        }});
        const graph = try Reader.init(g_img.items);
        const vf = vr.field(0).?;
        const gf = graph.field(0).?;
        const mask_bytes = try a.alloc(u8, (docs + 7) / 8);
        defer a.free(mask_bytes);
        @memset(mask_bytes, 0xff);
        var total_hits: usize = 0;
        const n_q: usize = 16;
        for (0..n_q) |qi| {
            var q: [dims]f32 = undefined;
            const c = &centers[qi % centers.len];
            var n: f64 = 0;
            for (0..dims) |d| {
                q[d] = c[d] + rand.floatNorm(f32) * 0.25;
                n += @as(f64, q[d]) * q[d];
            }
            const inv: f32 = @floatCast(1.0 / @sqrt(n));
            for (&q) |*x| x.* *= inv;
            var exact_scores: [docs]Candidate = undefined;
            for (0..docs) |doc| {
                var dot: f64 = 0;
                for (0..dims) |d| dot += @as(f64, q[d]) * @as(f64, values[doc * dims + d]);
                exact_scores[doc] = .{ .doc = @intCast(doc), .score = dot };
            }
            std.mem.sort(Candidate, &exact_scores, {}, struct {
                fn less(_: void, l: Candidate, r: Candidate) bool {
                    return l.score > r.score or (l.score == r.score and l.doc < r.doc);
                }
            }.less);
            const outcome = try testSearch(a, graph, gf, vr, vf, &q, mask_bytes, 10, .{ .mode = .ann, .ef_search = 64 });
            defer a.free(outcome.candidates);
            std.mem.sort(Candidate, outcome.candidates, {}, struct {
                fn less(_: void, l: Candidate, r: Candidate) bool {
                    return l.score > r.score or (l.score == r.score and l.doc < r.doc);
                }
            }.less);
            const top = outcome.candidates[0..@min(10, outcome.candidates.len)];
            for (top) |cand| {
                for (exact_scores[0..10]) |gt| {
                    if (cand.doc == gt.doc) {
                        total_hits += 1;
                        break;
                    }
                }
            }
        }
        try std.testing.expect(total_hits * 10 >= n_q * 90); // >= 90% Recall@10
    }
}

test "ZS-361 writeWithQuantization builds valid HNSW across multiple vector fields and datatypes" {
    const a = std.testing.allocator;
    const docs: u32 = 16;
    var vals0: [docs * 4]f32 = undefined;
    var vals1: [docs * 8]f32 = undefined;
    const present: [docs]bool = @splat(true);
    for (0..docs) |d| {
        const f: f32 = @floatFromInt(d + 1);
        vals0[d * 4 + 0] = f;
        vals0[d * 4 + 1] = 1.0;
        vals0[d * 4 + 2] = 0.5;
        vals0[d * 4 + 3] = 0.25;
        for (0..8) |k| vals1[d * 8 + k] = @floatFromInt((d + k) % 20 + 1);
    }
    var vec_bytes: std.ArrayList(u8) = .empty;
    defer vec_bytes.deinit(a);
    try vectors.write(&vec_bytes, a, docs, &.{
        .{ .field_id = 0, .dimensions = 4, .metric = .cosine, .datatype = .float32, .values = &vals0, .present = &present },
        .{ .field_id = 2, .dimensions = 8, .metric = .dot, .datatype = .float16, .values = &vals1, .present = &present },
    });
    const vr = try vectors.Reader.init(vec_bytes.items);

    var hnsw_bytes: std.ArrayList(u8) = .empty;
    defer hnsw_bytes.deinit(a);
    var list_sink = formats.ListSink{ .list = &hnsw_bytes, .gpa = a };
    var sink = list_sink.sink();
    try testWriteAllFields(a, &sink, vr, .{ .m = 8, .ef_construction = 32 });
    const hr = try Reader.init(hnsw_bytes.items);
    try std.testing.expectEqual(@as(u16, 2), hr.num_fields);
    try std.testing.expect(hr.field(0) != null);
    try std.testing.expect(hr.field(2) != null);
    try std.testing.expectEqual(@as(u16, 4), hr.field(0).?.dimensions);
    try std.testing.expectEqual(@as(u16, 8), hr.field(2).?.dimensions);
}

test "ZS-362 HNSW f32 underflow vectors, zero-norm scalar8, short PQ book, and duplicate payload_links" {
    const a = std.testing.allocator;
    // 1. Sub-1e-23 vectors where f32 dot/norm underflows to 0 must preserve exact f64 cosine/L2 scores.
    const tiny: f32 = 1e-23;
    const vals = [_]f32{
        tiny,  0,     0,    0,
        0,     tiny,  0,    0,
        -tiny, 0,     0,    0,
        tiny,  tiny,  0,    0,
    };
    const present = [_]bool{ true, true, true, true };
    for ([_]vectors.Metric{ .cosine, .l2 }) |metric| {
        var vec_bytes: std.ArrayList(u8) = .empty;
        defer vec_bytes.deinit(a);
        try vectors.write(&vec_bytes, a, 4, &.{.{
            .field_id = 0,
            .dimensions = 4,
            .metric = metric,
            .datatype = .float32,
            .values = &vals,
            .present = &present,
        }});
        const vr = try vectors.Reader.init(vec_bytes.items);
        const vf = vr.field(0).?;

        // Direct checked/unchecked scoreOriginalNavigationRow on orthogonal tiny vectors must be ~0, not +1.
        if (metric == .cosine) {
            const q = vals[0..4];
            const q_norm = vr.squaredNorm(vf, 0);
            const s_same = try scoreOriginalNavigationRow(.cosine, .float32, true, vr.rowBytes(vf, 0), q, q_norm, 0);
            const s_orth = try scoreOriginalNavigationRow(.cosine, .float32, true, vr.rowBytes(vf, 1), q, q_norm, 0);
            const s_opp = try scoreOriginalNavigationRow(.cosine, .float32, true, vr.rowBytes(vf, 2), q, q_norm, 0);
            try std.testing.expectApproxEqAbs(@as(f64, 1.0), s_same, 1e-6);
            try std.testing.expectApproxEqAbs(@as(f64, 0.0), s_orth, 1e-6);
            try std.testing.expectApproxEqAbs(@as(f64, -1.0), s_opp, 1e-6);
        }

        // Full HNSW build + search over tiny vectors ranks doc 0 first.
        var graph_bytes: std.ArrayList(u8) = .empty;
        defer graph_bytes.deinit(a);
        var ls = formats.ListSink{ .list = &graph_bytes, .gpa = a };
        var sink = ls.sink();
        try testWriteAllFields(a, &sink, vr, .{ .m = 4, .ef_construction = 16 });
        const hr = try Reader.init(graph_bytes.items);
        const hf = hr.field(0).?;
        var exec = contract.Execution{ .options = .{ .ef_search = 16 } };
        const prepared = try vectors.PreparedQuery.init(vals[0..4], 4, metric);
        const outcome = try searchControlledQuery(a, hr, hf, vr, vf, prepared, .{ .docs = 4 }, 4, .{ .ef_search = 16 }, &exec);
        defer a.free(outcome.candidates);
        try std.testing.expectEqual(@as(usize, 4), outcome.candidates.len);
        std.mem.sort(Candidate, outcome.candidates, {}, struct {
            fn less(_: void, x: Candidate, y: Candidate) bool {
                return better(x, y);
            }
        }.less);
        try std.testing.expectEqual(@as(u32, 0), outcome.candidates[0].doc);
        if (metric == .cosine) {
            try std.testing.expectEqual(@as(u32, 3), outcome.candidates[1].doc);
            try std.testing.expectEqual(@as(u32, 1), outcome.candidates[2].doc);
            try std.testing.expectEqual(@as(u32, 2), outcome.candidates[3].doc);
            try std.testing.expectApproxEqAbs(@as(f64, 1.0), outcome.candidates[0].score, 1e-6);
            try std.testing.expectApproxEqAbs(@as(f64, 0.0), outcome.candidates[2].score, 1e-6);
            try std.testing.expectApproxEqAbs(@as(f64, -1.0), outcome.candidates[3].score, 1e-6);
        } else {
            try std.testing.expectEqual(@as(f64, 0.0), outcome.candidates[0].score);
            try std.testing.expect(outcome.candidates[1].score < 0 and outcome.candidates[3].score < outcome.candidates[1].score);
        }
    }

    // 2. queryQuantizedMetric cosine with all-zero quantized row returns 0 instead of NaN/+1.
    const zero_row = [_]u8{ 0, 0, 0, 0 };
    const q4 = [_]f32{ 1, 2, 3, 4 };
    try std.testing.expectEqual(@as(f64, 0.0), scalar8.scoreFloat(.cosine, &q4, 30.0, &zero_row, 1.0));

    // 3. ProductQueryDistance.init rejects truncated book without slice underflow panic.
    const short_field = vectors.Reader.Field{
        .dimensions = 8,
        .metric = .dot,
        .datatype = .float32,
        .start = 0,
        .stride = 0,
        .quantized = .{ .product8 = .{ .offsets = null, .stride = 1, .data = .fromSlice(&.{}), .book = .fromSlice(&.{ 1, 2, 3 }) } },
    };
    const ones8: [8]f32 = @splat(1);
    try std.testing.expectError(error.CorruptFile, ProductQueryDistance.init(a, short_field, &ones8, 8.0));

    // 4. Reader.init rejects crafted .hnsw where payload_links duplicates a level-0 filtered neighbor.
    const n_pdocs = 24;
    var pvals: [n_pdocs * 4]f32 = undefined;
    const ppres: [n_pdocs]bool = @splat(true);
    for (0..n_pdocs) |i| {
        const f: f32 = @floatFromInt(i + 1);
        pvals[i * 4 + 0] = if (i % 2 == 0) f else -f;
        pvals[i * 4 + 1] = if (i % 3 == 0) 2.0 else -1.5;
        pvals[i * 4 + 2] = @floatFromInt((i * 7) % 11);
        pvals[i * 4 + 3] = if (i % 2 == 0) 1.0 else -2.0;
    }
    var pvec: std.ArrayList(u8) = .empty;
    defer pvec.deinit(a);
    try vectors.write(&pvec, a, n_pdocs, &.{.{ .field_id = 0, .dimensions = 4, .metric = .dot, .values = &pvals, .present = &ppres }});
    const pvr = try vectors.Reader.init(pvec.items);
    var ptuples: [n_pdocs][8]u8 = undefined;
    var pinputs: [n_pdocs]tree_mod.Point = undefined;
    for (0..n_pdocs) |i| {
        std.mem.writeInt(u64, &ptuples[i], @intCast(i % 2), .big);
        pinputs[i] = .{ .doc = @intCast(i), .value = &ptuples[i] };
    }
    const ptree = try tree_mod.buildPoints(a, .{ .dimensions = 1, .bytes_per_axis = 8 }, n_pdocs, &pinputs, .{});
    defer a.free(ptree);
    const pr = try tree_mod.Reader.init(ptree);
    var pgraph: std.ArrayList(u8) = .empty;
    defer pgraph.deinit(a);
    var pgs = formats.ListSink{ .list = &pgraph, .gpa = a };
    var pgsink = pgs.sink();
    const pfields = [_]PayloadField{.{ .fid = 9, .tree = pr }};
    try writeFields(a, &pgsink, pvr, &.{.{ .fid = 0, .options = .{ .m = 4, .ef_construction = 16 }, .binary_shortcuts = true, .payload_fields = &pfields }});
    const valid_hr = try Reader.init(pgraph.items);
    const valid_hf = valid_hr.field(0).?;
    // Find a node with >=1 l0 filtered neighbor and >=1 payload link, overwrite payload link with l0 neighbor, re-CRC.
    var mutated = false;
    for (0..n_pdocs) |doc| {
        const rel = formats.getU64(pgraph.items, valid_hf.start + doc * 8);
        if (rel == absent) continue;
        var cur = valid_hf.start + @as(usize, @intCast(rel));
        const nlevel = pgraph.items[cur];
        cur += 1;
        const c0 = try Reader.decodeDegree(pgraph.items[cur], pgraph.items[cur + 1], pgraph.items[cur + 2]);
        if (c0.filtered == 0) continue;
        const dup_neighbor = formats.getU32(pgraph.items, cur + 3);
        cur += 3 + @as(usize, c0.total) * 4;
        for (1..@as(usize, nlevel) + 1) |_| {
            const cu = try Reader.decodeDegree(pgraph.items[cur], pgraph.items[cur + 1], pgraph.items[cur + 2]);
            cur += 3 + @as(usize, cu.total) * 4;
        }
        const pl_count = pgraph.items[cur];
        if (pl_count > 0) {
            std.mem.writeInt(u32, pgraph.items[cur + 1 ..][0..4], dup_neighbor, .little);
            const end = pgraph.items.len - 4;
            std.mem.writeInt(u32, pgraph.items[end..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(pgraph.items[0..end]), .little);
            mutated = true;
            break;
        }
    }
    try std.testing.expect(mutated);
    try std.testing.expectError(error.CorruptFile, Reader.init(pgraph.items));
}

test "ZS-395 rotated4 L2 ANN preserves query squared_norm for N > ef_search recall" {
    const a = std.testing.allocator;
    const docs: u32 = 256;
    const dims: u16 = 32;
    var prng = std.Random.DefaultPrng.init(0x5a53_0395);
    const rand = prng.random();
    const values = try a.alloc(f32, docs * dims);
    defer a.free(values);
    const present = try a.alloc(bool, docs);
    defer a.free(present);
    @memset(present, true);
    // Zero-mean clustered Gaussian vectors (8 centers) so true neighbors lie tightly inside
    // B(q, ||q||) where ||d||^2 <= 2 * q·d; previously squared_norm=0 collapsed all scores to 0.0.
    var centers: [8][dims]f32 = undefined;
    for (&centers) |*c| for (c) |*x| {
        x.* = rand.floatNorm(f32) * 3.0;
    };
    for (0..docs) |doc| {
        const c = &centers[doc % centers.len];
        for (0..dims) |d| {
            values[doc * dims + d] = c[d] + rand.floatNorm(f32) * 0.5;
        }
    }
    var vec_img: std.ArrayList(u8) = .empty;
    defer vec_img.deinit(a);
    try vectors.write(&vec_img, a, docs, &.{.{
        .field_id = 0,
        .dimensions = dims,
        .metric = .l2,
        .values = values,
        .present = present,
    }});
    const vr = try vectors.Reader.init(vec_img.items);
    var rot_img: std.ArrayList(u8) = .empty;
    defer rot_img.deinit(a);
    var rot_ls = formats.ListSink{ .list = &rot_img, .gpa = a };
    var rot_sink = rot_ls.sink();
    const SliceRow = struct {
        vals: []const f32,
        pub fn component(self: @This(), idx: usize) f32 {
            return self.vals[idx];
        }
    };
    for (0..docs) |doc| {
        try rotated.encode(&rot_sink, dims, .l2, .float32, SliceRow{ .vals = values[doc * dims ..][0..dims] }, 0);
    }
    var vf = vr.field(0).?;
    vf.quantized = .{ .rotated4 = .{ .offsets = null, .data = .fromSlice(rot_img.items), .stride = rotated.rowBytes(dims) } };
    var graph_img: std.ArrayList(u8) = .empty;
    defer graph_img.deinit(a);
    var ls = formats.ListSink{ .list = &graph_img, .gpa = a };
    var sink = ls.sink();
    try writeFields(a, &sink, vr, &.{.{
        .fid = 0,
        .options = .{ .m = 16, .ef_construction = 64 },
        .quantization = .rotated4,
    }});
    const graph = try Reader.init(graph_img.items);
    const gf = graph.field(0).?;
    const mask_bytes = try a.alloc(u8, (docs + 7) / 8);
    defer a.free(mask_bytes);
    @memset(mask_bytes, 0xff);
    var hits: usize = 0;
    const n_queries: usize = 20;
    for (0..n_queries) |qi| {
        var q: [dims]f32 = undefined;
        const c = &centers[qi % centers.len];
        for (0..dims) |d| q[d] = c[d] + rand.floatNorm(f32) * 0.5;
        const prepared = try vectors.PreparedQuery.init(&q, dims, .l2);
        try std.testing.expect(prepared.squared_norm > 50.0);
        var exact_scores: [docs]Candidate = undefined;
        for (0..docs) |doc| {
            var sq: f64 = 0;
            for (0..dims) |d| {
                const diff = @as(f64, q[d]) - @as(f64, values[doc * dims + d]);
                sq += diff * diff;
            }
            exact_scores[doc] = .{ .doc = @intCast(doc), .score = -sq };
        }
        std.mem.sort(Candidate, &exact_scores, {}, struct {
            fn less(_: void, l: Candidate, r: Candidate) bool {
                return better(l, r);
            }
        }.less);
        var exec = contract.Execution{ .options = .{ .mode = .ann, .ef_search = 64 } };
        const outcome = try searchControlledQuery(a, graph, gf, vr, vf, prepared, .{ .docs = docs, .filter = .{ .dense = mask_bytes } }, 40, .{ .mode = .ann, .ef_search = 64 }, &exec);
        defer a.free(outcome.candidates);
        // Verify rotated4 L2 navigation scores are non-degenerate (not collapsed to 0.0).
        var non_zero_scores: usize = 0;
        for (outcome.candidates) |*cand| {
            if (cand.score < -0.01) non_zero_scores += 1;
            var sq: f64 = 0;
            for (0..dims) |d| {
                const diff = @as(f64, q[d]) - @as(f64, values[@as(usize, cand.doc) * dims + d]);
                sq += diff * diff;
            }
            cand.score = -sq;
        }
        try std.testing.expect(non_zero_scores >= 35);
        std.mem.sort(Candidate, outcome.candidates, {}, struct {
            fn less(_: void, l: Candidate, r: Candidate) bool {
                return better(l, r);
            }
        }.less);
        for (outcome.candidates[0..@min(10, outcome.candidates.len)]) |cand| {
            for (exact_scores[0..10]) |gt| {
                if (cand.doc == gt.doc) {
                    hits += 1;
                    break;
                }
            }
        }
    }
    try std.testing.expect(hits * 100 >= n_queries * 10 * 90);
}
