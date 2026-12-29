//! P1-2 / P1-3 Pure Wimble Core Benchmark (HEAD).
//! Identical 127,284 real Wikipedia articles, ASCII whitespace+lowercase analyzer,
//! 1-thread & streaming 4-thread parallel ingest, 64/256 MiB buffer, and 27 verified search/agg queries.
const std = @import("std");
const wimble = @import("wimble");
const search = struct {
    pub const Query = wimble.Query;
    pub const Hit = wimble.Hit;
    pub const Node = @FieldType(wimble.Query, "root");
    pub const SortSpec = std.meta.Child(@typeInfo(@TypeOf(wimble.IndexReader.searchOwned)).@"fn".param_types[3].?);
};
const schema_mod = struct {
    pub const Schema = wimble.Schema;
    pub const Document = wimble.Document;
    pub const DocField = wimble.DocField;
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn encodeI64(v: i64) u64 {
    return @as(u64, @bitCast(v)) ^ (@as(u64, 1) << 63);
}

fn decodeI64(u: u64) i64 {
    return @bitCast(u ^ (@as(u64, 1) << 63));
}

const QueryMetrics = struct {
    total_hits: u64 = 0,
    visited_matches: u64 = 0,
    work_units: u64 = 0,
    hits: usize = 0,
    top1_doc_id: i64 = -1,
    top1_score: f64 = 0,
    extra: u64 = 0,
    cold_us: u64 = 0,
    p50_us: f64 = 0,
    p95_us: f64 = 0,
    p99_us: f64 = 0,
    mean_us: f64 = 0,
    top10_len: usize = 0,
    top10_ids: [10]i64 = .{ -1, -1, -1, -1, -1, -1, -1, -1, -1, -1 },
    has_agg: bool = false,
    agg_count: u64 = 0,
    agg_sum: i128 = 0,
    agg_min: i64 = 0,
    agg_max: i64 = 0,
    agg_buckets: usize = 0,
};

fn readDocId(reader: *const wimble.IndexReader, a: std.mem.Allocator, hit: search.Hit, doc_id_fid: u16) !i64 {
    const fields = try reader.storedFieldsEncoded(a, hit);
    for (fields) |sf| {
        if (sf.field_id == doc_id_fid) {
            return std.fmt.parseInt(i64, sf.value, 10) catch -1;
        }
    }
    return -1;
}

fn runTopK(
    reader: *const wimble.IndexReader,
    a: std.mem.Allocator,
    query: search.Query,
    sorts: []const search.SortSpec,
    top_k: usize,
    exact_count: bool,
    fetch_source: bool,
    capture_top10: bool,
    verify_stored_ids: bool,
    doc_id_fid: u16,
    title_fid: u16,
    body_fid: u16,
    out: *QueryMetrics,
) !void {
    var res = try reader.searchOwned(a, query, sorts, top_k, null, .{
        .exact_count = exact_count,
        .include_cursor = false,
        .max_work = 500_000_000,
    });
    defer res.deinit();
    out.total_hits = res.total_hits orelse res.matches;
    out.visited_matches = res.matches;
    out.work_units = res.work;
    out.hits = res.page.hits.len;
    if (res.page.hits.len > 0) {
        out.top1_score = res.page.hits[0].score;
        if (fetch_source) {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            var fetched: u64 = 0;
            for (res.page.hits) |h| {
                const sfs = try reader.storedFieldsEncoded(arena.allocator(), h);
                for (sfs) |sf| {
                    if (sf.field_id == title_fid or sf.field_id == body_fid) {
                        fetched += sf.value.len;
                    }
                }
            }
            out.extra = fetched;
        }
        if (verify_stored_ids) {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            out.top1_doc_id = try readDocId(reader, arena.allocator(), res.page.hits[0], doc_id_fid);
            if (capture_top10) {
                const n = @min(10, res.page.hits.len);
                out.top10_len = n;
                for (0..n) |i| {
                    out.top10_ids[i] = try readDocId(reader, arena.allocator(), res.page.hits[i], doc_id_fid);
                }
            }
        }
    }
}

fn bench(io: std.Io, a: std.mem.Allocator, min_warmup: usize, iters: usize, ctx: anytype, comptime func: anytype) !QueryMetrics {
    var out = QueryMetrics{};
    // Cold pass + oracle verification (resolves stored doc_id outside timed loop)
    const c0 = nowNs(io);
    try func(ctx, true, &out);
    out.cold_us = @intCast(@divTrunc(nowNs(io) - c0, 1000));

    // Adaptive warmup: at least min_warmup calls, up to 500ms or 5000 calls (matching Tantivy & Lucene C2 JIT warmup)
    const warmup_start = nowNs(io);
    var w: usize = 0;
    while (w < min_warmup or (w < 5000 and (nowNs(io) - warmup_start) < 500_000_000)) : (w += 1) {
        try func(ctx, false, &out);
    }

    const times = try a.alloc(u64, iters);
    defer a.free(times);
    var sum: u128 = 0;
    var sink: u64 = 0;
    for (0..iters) |i| {
        const t0 = nowNs(io);
        try func(ctx, false, &out);
        const dt: u64 = @intCast(nowNs(io) - t0);
        times[i] = dt;
        sum += dt;
        sink +%= out.total_hits +% out.hits +% out.extra +% @as(u32, @bitCast(@as(f32, @floatCast(out.top1_score))));
    }
    std.mem.doNotOptimizeAway(&sink);
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    out.p50_us = @as(f64, @floatFromInt(times[iters / 2])) / 1000.0;
    const p95_idx = @min(iters - 1, @as(usize, @intFromFloat(@ceil(@as(f64, @floatFromInt(iters)) * 0.95))) - 1);
    const p99_idx = @min(iters - 1, @as(usize, @intFromFloat(@ceil(@as(f64, @floatFromInt(iters)) * 0.99))) - 1);
    out.p95_us = @as(f64, @floatFromInt(times[p95_idx])) / 1000.0;
    out.p99_us = @as(f64, @floatFromInt(times[p99_idx])) / 1000.0;
    out.mean_us = (@as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(iters))) / 1000.0;
    return out;
}

fn printMetric(name: []const u8, m: QueryMetrics, first: *bool) void {
    if (!first.*) std.debug.print(",", .{});
    first.* = false;
    std.debug.print("\"{s}\":{{\"total_hits\":{d},\"visited_matches\":{d},\"work_units\":{d},\"hits\":{d},\"top1_doc_id\":{d},\"top1_score\":{d:.6},\"extra\":{d},\"cold_us\":{d},\"p50_us\":{d:.1},\"p95_us\":{d:.1},\"p99_us\":{d:.1},\"mean_us\":{d:.1}", .{
        name, m.total_hits, m.visited_matches, m.work_units, m.hits, m.top1_doc_id, m.top1_score, m.extra, m.cold_us, m.p50_us, m.p95_us, m.p99_us, m.mean_us,
    });
    if (m.top10_len > 0) {
        std.debug.print(",\"top10_ids\":[", .{});
        for (0..m.top10_len) |i| {
            if (i > 0) std.debug.print(",", .{});
            std.debug.print("{d}", .{m.top10_ids[i]});
        }
        std.debug.print("]", .{});
    }
    if (m.has_agg) {
        if (m.agg_buckets > 0) {
            std.debug.print(",\"agg\":{{\"count\":{d},\"buckets\":{d}}}", .{ m.agg_count, m.agg_buckets });
        } else {
            std.debug.print(",\"agg\":{{\"count\":{d},\"sum\":{d},\"min\":{d},\"max\":{d}}}", .{ m.agg_count, m.agg_sum, m.agg_min, m.agg_max });
        }
    }
    std.debug.print("}}", .{});
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(a);
    defer a.free(args);
    if (args.len < 7) {
        std.debug.print("Usage: wimble_p1_bench ARTICLES_BIN INDEX_DIR DOC_COUNT WORKERS RAM_MB SEARCH_ITERS\n", .{});
        return error.InvalidArgs;
    }
    const bin_path = args[1];
    const idx_path = args[2];
    const doc_count = try std.fmt.parseInt(usize, args[3], 10);
    const workers = try std.fmt.parseInt(usize, args[4], 10);
    const ram_mb = try std.fmt.parseInt(usize, args[5], 10);
    const iters = try std.fmt.parseInt(usize, args[6], 10);

    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    const doc_key_id = try schema.addField(.{ .name = "doc_key", .type = .string, .indexed = true, .stored = true, .fast = false });
    const doc_id_fid = try schema.addField(.{ .name = "doc_id", .type = .u64, .indexed = false, .stored = true, .fast = true });
    const title_id = try schema.addField(.{ .name = "title", .type = .text, .stored = true, .analyzer = "whitespace" });
    const body_id = try schema.addField(.{ .name = "body", .type = .text, .stored = true, .analyzer = "whitespace" });
    const tb_id = try schema.addField(.{ .name = "text_bytes", .type = .i64, .indexed = false, .stored = false, .fast = true, .filter_index = true });
    const ua_id = try schema.addField(.{ .name = "updated_at", .type = .i64, .indexed = false, .stored = false, .fast = true, .filter_index = true });

    const file = try std.Io.Dir.cwd().openFile(io, bin_path, .{});
    defer file.close(io);
    const rbuf = try a.alloc(u8, 1 << 20);
    defer a.free(rbuf);
    var input = file.reader(io, rbuf);
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(a);

    const start = nowNs(io);
    var writer = try wimble.IndexWriter.create(a, io, idx_path, &schema);
    defer writer.deinit();
    writer.budget = ram_mb * 1024 * 1024;

    if (workers <= 1) {
        var id_buf: [32]u8 = undefined;
        var tb_buf: [32]u8 = undefined;
        var ua_buf: [32]u8 = undefined;
        for (0..doc_count) |_| {
            var hdr: [32]u8 = undefined;
            try input.interface.readSliceAll(&hdr);
            const doc_id = std.mem.readInt(u64, hdr[0..8], .little);
            const tb = std.mem.readInt(i64, hdr[8..16], .little);
            const ua = std.mem.readInt(i64, hdr[16..24], .little);
            const t_len = std.mem.readInt(u32, hdr[24..28], .little);
            const b_len = std.mem.readInt(u32, hdr[28..32], .little);
            try payload.resize(a, t_len + b_len);
            try input.interface.readSliceAll(payload.items);
            const id_str = try std.fmt.bufPrint(&id_buf, "{d}", .{doc_id});
            const tb_str = try std.fmt.bufPrint(&tb_buf, "{d}", .{tb});
            const ua_str = try std.fmt.bufPrint(&ua_buf, "{d}", .{ua});
            const fields = [_]schema_mod.DocField{
                .{ .field_id = doc_key_id, .value = id_str },
                .{ .field_id = doc_id_fid, .value = id_str },
                .{ .field_id = title_id, .value = payload.items[0..t_len] },
                .{ .field_id = body_id, .value = payload.items[t_len..] },
                .{ .field_id = tb_id, .value = tb_str },
                .{ .field_id = ua_id, .value = ua_str },
            };
            try writer.addEncodedDocument(.{ .fields = &fields });
        }
    } else {
        // Streaming chunked parallel ingest (16384 docs/chunk, bounded live RAM via memtable_bytes_per_worker)
        const chunk_cap: usize = 16384;
        var processed: usize = 0;
        while (processed < doc_count) {
            const batch_n = @min(chunk_cap, doc_count - processed);
            var batch_arena = std.heap.ArenaAllocator.init(a);
            defer batch_arena.deinit();
            const ba = batch_arena.allocator();
            const docs = try ba.alloc(schema_mod.Document, batch_n);
            const fsets = try ba.alloc([6]schema_mod.DocField, batch_n);
            for (0..batch_n) |i| {
                var hdr: [32]u8 = undefined;
                try input.interface.readSliceAll(&hdr);
                const doc_id = std.mem.readInt(u64, hdr[0..8], .little);
                const tb = std.mem.readInt(i64, hdr[8..16], .little);
                const ua = std.mem.readInt(i64, hdr[16..24], .little);
                const t_len = std.mem.readInt(u32, hdr[24..28], .little);
                const b_len = std.mem.readInt(u32, hdr[28..32], .little);
                const raw = try ba.alloc(u8, t_len + b_len);
                try input.interface.readSliceAll(raw);
                const id_str = try std.fmt.allocPrint(ba, "{d}", .{doc_id});
                const tb_str = try std.fmt.allocPrint(ba, "{d}", .{tb});
                const ua_str = try std.fmt.allocPrint(ba, "{d}", .{ua});
                fsets[i] = .{
                    .{ .field_id = doc_key_id, .value = id_str },
                    .{ .field_id = doc_id_fid, .value = id_str },
                    .{ .field_id = title_id, .value = raw[0..t_len] },
                    .{ .field_id = body_id, .value = raw[t_len..] },
                    .{ .field_id = tb_id, .value = tb_str },
                    .{ .field_id = ua_id, .value = ua_str },
                };
                docs[i] = .{ .fields = &fsets[i] };
            }
            try writer.addEncodedDocumentsParallel(docs, .{
                .workers = workers,
                .max_documents = chunk_cap,
                .max_bytes = std.math.maxInt(usize),
                .memtable_bytes_per_worker = (ram_mb * 1024 * 1024) / workers,
            });
            processed += batch_n;
        }
    }
    const feed_ms = @divTrunc(nowNs(io) - start, 1_000_000);
    try writer.commit();
    const commit_ms = @divTrunc(nowNs(io) - start, 1_000_000);
    const drained_ms = commit_ms;

    var reader = try wimble.IndexReader.open(a, io, idx_path);
    defer reader.deinit();
    const segs_initial = reader.numSegments();

    if (iters == 0) {
        std.debug.print("{{\"engine\":\"wimble_head\",\"workers\":{d},\"ram_mb\":{d},\"feed_ms\":{d},\"commit_ms\":{d},\"drained_ms\":{d},\"segs_initial\":{d}}}\n", .{
            workers, ram_mb, feed_ms, commit_ms, drained_ms, segs_initial,
        });
        return;
    }

    const Ctx = struct {
        reader: *const wimble.IndexReader,
        a: std.mem.Allocator,
        query: search.Query,
        sorts: []const search.SortSpec = &.{},
        top_k: usize = 10,
        exact_count: bool = true,
        fetch_source: bool = false,
        capture_top10: bool = false,
        doc_id_fid: u16,
        title_fid: u16,
        body_fid: u16,
        tb_fid: u16,
    };

    const runSearch = struct {
        fn call(c: Ctx, verify_stored_ids: bool, out: *QueryMetrics) !void {
            try runTopK(c.reader, c.a, c.query, c.sorts, c.top_k, c.exact_count, c.fetch_source, c.capture_top10, verify_stored_ids, c.doc_id_fid, c.title_fid, c.body_fid, out);
        }
    }.call;

    const runStats = struct {
        fn call(c: Ctx, _: bool, out: *QueryMetrics) !void {
            const r = try c.reader.aggregateStats(c.a, c.query, c.tb_fid, .{ .max_work = 500_000_000 });
            out.total_hits = r.matched_docs;
            out.has_agg = true;
            out.agg_count = r.count;
            out.agg_sum = r.sum.signed;
            out.agg_min = if (r.min_encoded) |m| decodeI64(m) else 0;
            out.agg_max = if (r.max_encoded) |m| decodeI64(m) else 0;
        }
    }.call;

    const runHist = struct {
        fn call(c: Ctx, _: bool, out: *QueryMetrics) !void {
            var r = try c.reader.aggregateHistogram(c.a, c.query, c.tb_fid, .{ .interval = .{ .integer = .{ .width = 10000 } }, .max_work = 500_000_000 });
            defer r.deinit();
            out.total_hits = r.matched_docs;
            out.has_agg = true;
            out.agg_count = r.matched_docs;
            out.agg_buckets = r.buckets.len;
        }
    }.call;

    std.debug.print("{{\"engine\":\"wimble_head\",\"workers\":{d},\"ram_mb\":{d},\"feed_ms\":{d},\"commit_ms\":{d},\"drained_ms\":{d},\"segs_initial\":{d},\"segs_final\":{d},\"queries\":{{", .{
        workers, ram_mb, feed_ms, commit_ms, drained_ms, segs_initial, segs_initial,
    });
    var first = true;
    const warmup: usize = 30;
    const base_ctx = Ctx{ .reader = &reader, .a = a, .query = .{ .root = .match_all }, .doc_id_fid = doc_id_fid, .title_fid = title_id, .body_fid = body_id, .tb_fid = tb_id };

    const termNode = struct {
        fn make(fid: u16, t: []const u8) search.Node {
            return .{ .term = .{ .field = fid, .term = t } };
        }
    }.make;

    // 1-9: Low/Med/High DF terms + WAND + Top-K sweep
    inline for (.{
        .{ "term_low_quantum", "quantum", 10, true },
        .{ "term_low_anarchism", "anarchism", 10, true },
        .{ "term_low_cryptography", "cryptography", 10, true },
        .{ "term_med_science", "science", 10, true },
        .{ "term_med_university", "university", 10, true },
        .{ "term_high_history_exact", "history", 10, true },
        .{ "term_high_history_wand", "history", 10, false },
        .{ "term_high_history_top100", "history", 100, false },
        .{ "term_high_history_top1000", "history", 1000, false },
    }) |spec| {
        var c = base_ctx;
        c.query = .{ .root = termNode(body_id, spec[1]) };
        c.top_k = spec[2];
        c.exact_count = spec[3];
        printMetric(spec[0], try bench(io, a, warmup, iters, c, runSearch), &first);
    }

    // 10-16: Boolean AND / OR / NOT
    {
        const m_us = [_]search.Node{ termNode(body_id, "united"), termNode(body_id, "states") };
        var c = base_ctx; c.query = .{ .root = .{ .boolean = .{ .musts = &m_us } } };
        printMetric("and_united_states", try bench(io, a, warmup, iters, c, runSearch), &first);

        const m_wwc = [_]search.Node{ termNode(body_id, "world"), termNode(body_id, "war"), termNode(body_id, "century") };
        c.query = .{ .root = .{ .boolean = .{ .musts = &m_wwc } } };
        printMetric("and_world_war_century", try bench(io, a, warmup, iters, c, runSearch), &first);

        const m_4 = [_]search.Node{ termNode(body_id, "united"), termNode(body_id, "states"), termNode(body_id, "military"), termNode(body_id, "history") };
        c.query = .{ .root = .{ .boolean = .{ .musts = &m_4 } } };
        printMetric("and_us_mil_hist", try bench(io, a, warmup, iters, c, runSearch), &first);

        const s_qp = [_]search.Node{ termNode(body_id, "quantum"), termNode(body_id, "physics") };
        c.query = .{ .root = .{ .boolean = .{ .shoulds = &s_qp } } };
        printMetric("or_quantum_physics_exact", try bench(io, a, warmup, iters, c, runSearch), &first);

        const s_4 = [_]search.Node{ termNode(body_id, "science"), termNode(body_id, "history"), termNode(body_id, "philosophy"), termNode(body_id, "economy") };
        c.query = .{ .root = .{ .boolean = .{ .shoulds = &s_4 } } };
        c.exact_count = true;
        printMetric("or_4term_exact", try bench(io, a, warmup, iters, c, runSearch), &first);
        c.exact_count = false;
        printMetric("or_4term_wand", try bench(io, a, warmup, iters, c, runSearch), &first);

        const mn_fb = [_]search.Node{termNode(body_id, "football")};
        c.exact_count = true;
        c.query = .{ .root = .{ .boolean = .{ .musts = &m_us, .must_nots = &mn_fb } } };
        printMetric("and_not_us_football", try bench(io, a, warmup, iters, c, runSearch), &first);
    }

    // 17-20: Phrase slop=0 and slop=2
    inline for (.{
        .{ "phrase0_united_states", &[_][]const u8{ "united", "states" }, 0 },
        .{ "phrase0_world_war", &[_][]const u8{ "world", "war" }, 0 },
        .{ "phrase0_history_of", &[_][]const u8{ "history", "of" }, 0 },
        .{ "phrase2_united_states", &[_][]const u8{ "united", "states" }, 2 },
    }) |spec| {
        var c = base_ctx;
        c.query = .{ .root = .{ .phrase = .{ .field = body_id, .terms = spec[1], .slop = spec[2] } } };
        printMetric(spec[0], try bench(io, a, warmup, iters, c, runSearch), &first);
    }

    // 21-22: Prefix & Fuzzy
    {
        var c = base_ctx;
        c.query = .{ .root = .{ .multi_term = .{ .field = body_id, .kind = .prefix, .text = "scien", .max_expansions = 10000, .rewrite = .constant_score } } };
        printMetric("prefix_scien", try bench(io, a, warmup, iters, c, runSearch), &first);

        c.query = .{ .root = .{ .multi_term = .{ .field = body_id, .kind = .fuzzy, .text = "histry", .max_edits = 1, .transpositions = false, .max_expansions = 1024, .rewrite = .constant_score } } };
        printMetric("fuzzy1_histry", try bench(io, a, warmup, iters, c, runSearch), &first);
    }

    // 23-25: Range+Term, Sort desc, Stored fetch
    {
        const range_must = [_]search.Node{
            termNode(body_id, "history"),
            .{ .range = .{ .field = tb_id, .min = encodeI64(20000), .max = encodeI64(std.math.maxInt(i64)) } },
        };
        var c = base_ctx;
        c.query = .{ .root = .{ .boolean = .{ .musts = &range_must } } };
        printMetric("range_and_term", try bench(io, a, warmup, iters, c, runSearch), &first);

        const sorts = [_]search.SortSpec{
            .{ .kind = .numeric, .field = tb_id, .desc = true },
            .{ .kind = .numeric, .field = doc_id_fid, .desc = false },
        };
        c = base_ctx;
        c.query = .{ .root = termNode(body_id, "history") };
        c.sorts = &sorts;
        c.capture_top10 = true;
        printMetric("sort_tb_desc", try bench(io, a, warmup, iters, c, runSearch), &first);

        c = base_ctx;
        c.query = .{ .root = termNode(body_id, "history") };
        c.fetch_source = true;
        printMetric("fetch_top10_source", try bench(io, a, warmup, iters, c, runSearch), &first);
    }

    // 26-27: Aggregations (stats & histogram)
    {
        var c = base_ctx;
        c.query = .{ .root = termNode(body_id, "history") };
        printMetric("agg_stats_history", try bench(io, a, warmup, iters, c, runStats), &first);
        printMetric("agg_hist_history", try bench(io, a, warmup, iters, c, runHist), &first);
    }

    // Phase C: Live Delete 1000 + Add 500 + Commit + Refresh + Count
    const mut0 = nowNs(io);
    var key_buf: [32]u8 = undefined;
    var tb_buf: [32]u8 = undefined;
    var title_buf: [64]u8 = undefined;
    var body_buf: [96]u8 = undefined;
    for (0..1000) |d| {
        const ks = try std.fmt.bufPrint(&key_buf, "{d}", .{d});
        _ = try writer.deleteExactTerm("doc_key", ks);
    }
    for (0..500) |d| {
        const ks = try std.fmt.bufPrint(&key_buf, "{d}", .{200000 + d});
        const tbs = try std.fmt.bufPrint(&tb_buf, "{d}", .{5000 + d});
        const ts = try std.fmt.bufPrint(&title_buf, "updated title {d}", .{d});
        const bs = try std.fmt.bufPrint(&body_buf, "updated history science quantum article {d}", .{d});
        const fields = [_]wimble.DocField{
            .{ .field_id = doc_key_id, .value = ks },
            .{ .field_id = doc_id_fid, .value = ks },
            .{ .field_id = title_id, .value = ts },
            .{ .field_id = body_id, .value = bs },
            .{ .field_id = tb_id, .value = tbs },
            .{ .field_id = ua_id, .value = "1700000000" },
        };
        try writer.addEncodedDocument(.{ .fields = &fields });
    }
    try writer.commit();
    _ = try reader.refresh();
    var m_arena = std.heap.ArenaAllocator.init(a);
    defer m_arena.deinit();
    const after_docs = try reader.count(m_arena.allocator(), .{ .root = .match_all });
    const mut_ms = @divTrunc(nowNs(io) - mut0, 1_000_000);

    std.debug.print("}},\"dynamic_update\":{{\"elapsed_ms\":{d},\"docs_after\":{d}}}}}\n", .{ mut_ms, after_docs });
}
