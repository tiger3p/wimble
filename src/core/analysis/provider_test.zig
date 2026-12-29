const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const zs = @import("../root.zig");

// Test-only module dependencies.
const snapshot_mod = @import("../index/catalog/snapshot.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const analysis = zs.analysis;
const Context = struct {
    refs: std.atomic.Value(usize) = .init(0),
    streams: std.atomic.Value(usize) = .init(0),
    fail_end: bool = false,
    invalid: bool = false,
    fn retain(ctx: ?*anyopaque) void {
        const self: *Context = @ptrCast(@alignCast(ctx.?));
        _ = self.refs.fetchAdd(1, .monotonic);
    }
    fn release(ctx: ?*anyopaque) void {
        const self: *Context = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(self.refs.fetchSub(1, .acq_rel) > 0);
    }
    fn provider(self: *Context) analysis.Provider {
        return .{ .spec = .{ .id = "semicolon", .version = 1 }, .factory = .{ .ctx = self, .createFn = Stream.create }, .retainFn = retain, .releaseFn = release };
    }
};
const Stream = struct {
    owner: *Context,
    input: []const u8,
    cursor: usize = 0,
    fn create(ctx: ?*anyopaque, arena: std.mem.Allocator, input: []const u8, _: ?analysis.TokenStream) analysis.AnalysisError!analysis.TokenStream {
        const self = try arena.create(Stream);
        self.* = .{ .owner = @ptrCast(@alignCast(ctx.?)), .input = input };
        _ = self.owner.streams.fetchAdd(1, .monotonic);
        return .{ .ctx = self, .nextFn = next, .endFn = end };
    }
    fn next(ctx: *anyopaque, out: *analysis.TokenStream) bool {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        while (self.cursor < self.input.len and self.input[self.cursor] == ';') self.cursor += 1;
        if (self.cursor == self.input.len) return false;
        const start = self.cursor;
        while (self.cursor < self.input.len and self.input[self.cursor] != ';') self.cursor += 1;
        out.token = .{ .text = self.input[start..self.cursor], .start = @intCast(start), .end = @intCast(if (self.owner.invalid) self.input.len + 1 else self.cursor) };
        return true;
    }
    fn end(ctx: *anyopaque) analysis.StreamEndError!analysis.EndState {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        if (self.owner.fail_end) return error.ExternalAnalyzerFailure;
        return .{ .offset = @intCast(self.input.len) };
    }
};
fn setup(a: std.mem.Allocator, ctx: *Context) !zs.schema.Schema {
    var schema = zs.schema.Schema.init(a);
    errdefer schema.deinit();
    try schema.registerProvider(ctx.provider());
    try schema.registerAnalyzer(.{ .name = "external", .chain = .{ .tokenizer = .external, .external_tokenizer = .{ .id = "semicolon", .version = 1 }, .filters = &.{.ascii_lowercase} } });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "external", .offsets = true });
    return schema;
}

test "long linear field validates and indexes a single provider stream" {
    const a = std.testing.allocator;
    var ctx = Context{};
    var schema = try setup(a, &ctx);
    defer schema.deinit();
    var location = try TestIndex.init();
    defer location.deinit();
    var writer = try zs.IndexWriter.create(a, std.testing.io, location.path(), &schema);
    defer writer.deinit();
    const value = try a.alloc(u8, zs.formats.max_term_len + 1);
    defer a.free(value);
    @memset(value, ';');
    @memcpy(value[0..10], "Alpha;Beta");
    const doc = zs.schema.Document{ .fields = &.{.{ .field_id = 0, .value = value }} };
    ctx.fail_end = true;
    try std.testing.expectError(error.ExternalAnalyzerFailure, writer.addEncodedDocument(doc));
    try std.testing.expect(!writer.failed);
    ctx.fail_end = false;
    const before = ctx.streams.load(.monotonic);
    try writer.addEncodedDocument(doc);
    try std.testing.expectEqual(before + 1, ctx.streams.load(.monotonic));
    try writer.commit();
    var reader = try zs.IndexReader.openWithProviders(a, std.testing.io, location.path(), &.{ctx.provider()});
    defer reader.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const query = try zs.query_parser.parse(scratch.allocator(), &reader.schema, "body:\"Alpha;Beta\"");
    try std.testing.expectEqual(@as(u64, 1), try reader.count(scratch.allocator(), query));
    var highlight = try reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlight.deinit();
    try std.testing.expectEqual(@as(u32, 10), highlight.ranges[highlight.ranges.len - 1].end);
}

test "configured analyzer plan outlives preparation arena and creates isolated streams" {
    const a = std.testing.allocator;
    var ctx = Context{};
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try schema.registerProvider(ctx.provider());
    try schema.registerAnalyzer(.{
        .name = "prepared-external",
        .chain = .{
            .tokenizer = .external,
            .external_tokenizer = .{ .id = "semicolon", .version = 1 },
            .filters = &.{ .ascii_lowercase, .stop },
            .char_filters = &.{.{ .mappings = &.{.{ .from = "A", .to = "ALPHA" }} }},
        },
        .stop_words = &.{"skip"},
    });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "prepared-external", .offsets = true });

    var preparation = std.heap.ArenaAllocator.init(a);
    const analyzer = try schema.configureAnalyzer(preparation.allocator(), schema.field(0));
    preparation.deinit();

    var first_request = std.heap.ArenaAllocator.init(a);
    defer first_request.deinit();
    const first = try analysis.tokenizeAll(first_request.allocator(), &analyzer, "A;SKIP;Beta");
    try std.testing.expectEqual(@as(usize, 2), first.len);
    try std.testing.expectEqualStrings("alpha", first[0].text);
    try std.testing.expectEqual(@as(u32, 0), first[0].pos);
    try std.testing.expectEqual(@as(u32, 0), first[0].start);
    try std.testing.expectEqual(@as(u32, 1), first[0].end);
    try std.testing.expectEqualStrings("beta", first[1].text);
    try std.testing.expectEqual(@as(u32, 2), first[1].pos);
    try std.testing.expectEqual(@as(u32, 7), first[1].start);
    try std.testing.expectEqual(@as(u32, 11), first[1].end);

    var second_request = std.heap.ArenaAllocator.init(a);
    defer second_request.deinit();
    const second = try analysis.tokenizeAll(second_request.allocator(), &analyzer, "Gamma;Delta");
    try std.testing.expectEqual(@as(usize, 2), second.len);
    try std.testing.expectEqualStrings("gamma", second[0].text);
    try std.testing.expectEqual(@as(u32, 0), second[0].pos);
    try std.testing.expectEqualStrings("delta", second[1].text);
    try std.testing.expectEqual(@as(u32, 1), second[1].pos);
}

test "external analyzer provider reopen version lifetime refresh parallel and rollback" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var ctx = Context{};
    var retained: ?zs.IndexReader = null;
    defer if (retained) |*r| r.deinit();
    {
        var schema = try setup(a, &ctx);
        defer schema.deinit();
        var writer = try zs.IndexWriter.create(a, io, path, &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "Alpha;Beta" }} });
        try writer.commit();
        try std.testing.expectError(error.MissingAnalyzerProvider, zs.IndexReader.open(a, io, path));
        var wrong = ctx.provider();
        wrong.spec.version = 2;
        const refs = ctx.refs.load(.acquire);
        try std.testing.expectError(error.AnalyzerProviderVersionMismatch, zs.IndexReader.openWithProviders(a, io, path, &.{wrong}));
        try std.testing.expectEqual(refs, ctx.refs.load(.acquire));
        var reader = try zs.IndexReader.openWithProviders(a, io, path, &.{ctx.provider()});
        defer reader.deinit();
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const query = try zs.query_parser.parse(scratch.allocator(), &reader.schema, "body:\"Alpha;Beta\"");
        try std.testing.expectEqual(@as(usize, 1), (try reader.search(scratch.allocator(), query, 10)).len);
        var highlighted = try reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
        defer highlighted.deinit();
        try std.testing.expectEqual(@as(u32, 10), highlighted.ranges[highlighted.ranges.len - 1].end);
        try writer.addEncodedDocumentsParallel(&.{
            .{ .fields = &.{.{ .field_id = 0, .value = "Gamma;Delta" }} },
            .{ .fields = &.{.{ .field_id = 0, .value = "Gamma;Epsilon" }} },
        }, .{});
        try writer.commit();
        try std.testing.expect(try reader.refresh());
        try std.testing.expectEqual(@as(u64, 3), try reader.count(scratch.allocator(), .{ .root = .match_all }));
        retained = try writer.reader();
        try writer.rollback();
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "Zeta" }} });
        try writer.commit();
        try std.testing.expect(try reader.refresh());
        try std.testing.expect(!try reader.refresh());
        try std.testing.expectEqual(@as(u64, 4), try reader.count(scratch.allocator(), .{ .root = .match_all }));
        try zs.integrity.checkIndexWithProviders(a, io, path, &.{ctx.provider()});
    }
    try std.testing.expectEqual(@as(usize, 1), ctx.refs.load(.acquire));
    {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const query = try zs.query_parser.parse(scratch.allocator(), &retained.?.schema, "body:ALPHA");
        try std.testing.expectEqual(@as(u64, 1), try retained.?.count(scratch.allocator(), query));
        retained.?.deinit();
        retained = null;
    }
    try std.testing.expectEqual(@as(usize, 0), ctx.refs.load(.acquire));
    {
        var reopened = try zs.IndexWriter.openWithProviders(a, io, path, &.{ctx.provider()});
        defer reopened.deinit();
        try reopened.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "Eta" }} });
        try reopened.commit();
    }
    try std.testing.expectEqual(@as(usize, 0), ctx.refs.load(.acquire));
}

test "external analyzer provider stream failures and schema allocation cleanup" {
    const a = std.testing.allocator;
    const Failure = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var ctx = Context{};
            defer std.debug.assert(ctx.refs.load(.acquire) == 0);
            var schema = try setup(allocator, &ctx);
            defer schema.deinit();
            var clone = try schema.clone(allocator);
            defer clone.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failure.run, .{});
    for ([_]bool{ false, true }) |invalid| {
        var ctx = Context{ .fail_end = !invalid, .invalid = invalid };
        var schema = try setup(a, &ctx);
        defer schema.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const analyzer = try schema.configureAnalyzer(arena.allocator(), schema.field(0));
        try std.testing.expectError(error.ExternalAnalyzerFailure, analysis.tokenizeAll(arena.allocator(), &analyzer, "Alpha;Beta"));
        try std.testing.expectError(error.ExternalAnalyzerFailure, zs.query_parser.parse(arena.allocator(), &schema, "body:Alpha"));
        for ([_][]const analysis.FilterKind{ &.{}, &.{.ascii_lowercase}, &.{.unicode_simple_lowercase_16}, &.{.cjk_bigram}, &.{.stop}, &.{.nfkc_16} }) |filters| {
            var def = schema.field(0);
            def.analysis_chain.?.filters = filters;
            def.analysis_chain.?.char_filters = &.{.{ .mappings = &.{.{ .from = "Alpha", .to = "ALPHA" }} }};
            const filtered = try schema.configureAnalyzer(arena.allocator(), def);
            try std.testing.expectError(error.ExternalAnalyzerFailure, analysis.tokenizeAll(arena.allocator(), &filtered, "Alpha;Beta"));
        }
    }
}

test "external analyzer provider failure prevents publication and rolls back" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var ctx = Context{ .fail_end = true };
    var schema = try setup(a, &ctx);
    defer schema.deinit();
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try std.testing.expectError(error.ExternalAnalyzerFailure, writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "A;B" }} }));
    try std.testing.expectError(error.WriterFailed, writer.commit());
    try writer.rollback();
    try writer.commit();
    var reader = try zs.IndexReader.openWithProviders(a, io, path, &.{ctx.provider()});
    defer reader.deinit();
    try std.testing.expectEqual(@as(usize, 0), reader.segments.len);
}

test "external analyzer provider version participates in snapshot identity" {
    const a = std.testing.allocator;
    var ctx = Context{};
    var schema = try setup(a, &ctx);
    defer schema.deinit();
    var clone = try schema.clone(a);
    defer clone.deinit();
    const before = snapshot_mod.snapshot(&schema, &.{});
    const same = snapshot_mod.snapshot(&clone, &.{});
    try std.testing.expectEqualSlices(u8, &before, &same);
    // Synthetic changed persisted semantics, without relying on pointer identities.
    clone.fields.items[0].analysis_chain.?.external_tokenizer.?.version = 2;
    const after = snapshot_mod.snapshot(&clone, &.{});
    try std.testing.expect(!std.mem.eql(u8, &before, &after));
}

test "external analyzer normalization literal wildcard fuzzy range regex ownership and failures" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    const Normalize = struct {
        fn run(bytes: []const u8, alloc: std.mem.Allocator, text: []const u8) analysis.AnalysisError![]u8 {
            const result = try alloc.dupe(u8, text);
            for (result) |*ch| if (ch.* == bytes[0]) {
                ch.* = 'A';
            };
            return result;
        }
        fn invalid(_: []const u8, alloc: std.mem.Allocator, _: []const u8) analysis.AnalysisError![]u8 {
            return alloc.dupe(u8, &.{0xff});
        }
    };
    var ctx = Context{};
    var bytes = [_]u8{'$'};
    var provider = ctx.provider();
    provider.normalizer = .{ .context = &bytes, .run = Normalize.run };
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try schema.registerProvider(provider);
    bytes[0] = '!';
    try schema.registerAnalyzer(.{ .name = "external", .chain = .{ .tokenizer = .external, .external_tokenizer = provider.spec, .filters = &.{.ascii_lowercase} } });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "external" });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "Alpha;Beta" }} });
    try writer.commit();
    bytes[0] = '$';
    var reader = try zs.IndexReader.openWithProviders(a, io, path, &.{provider});
    defer reader.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    for ([_][]const u8{ "body:$LPH$~0", "body:$lp*", "body:[$LPH$ TO $LPH$]", "body:/\\$LPH\\$/" }) |input| {
        const query = query: {
            var parsing_schema = try reader.schema.clone(a);
            defer parsing_schema.deinit();
            break :query try zs.query_parser.parse(scratch.allocator(), &parsing_schema, input);
        };
        try std.testing.expectEqual(@as(u64, 1), try reader.count(scratch.allocator(), query));
        try std.testing.expectEqualSlices(zs.search.Hit, try reader.searchExhaustive(scratch.allocator(), query, 10), try reader.search(scratch.allocator(), query, 10));
    }
    var missing = try setup(a, &ctx);
    defer missing.deinit();
    try std.testing.expectError(error.MissingAnalyzerNormalizer, zs.query_parser.parse(scratch.allocator(), &missing, "body:alp*"));
    var invalid = try reader.schema.clone(a);
    defer invalid.deinit();
    invalid.providers.items[0].normalizer.?.run = Normalize.invalid;
    try std.testing.expectError(error.ExternalAnalyzerFailure, zs.query_parser.parse(scratch.allocator(), &invalid, "body:alp*"));
    const Fail = struct {
        fn run(alloc: std.mem.Allocator, p: analysis.Provider) !void {
            var owned = zs.schema.Schema.init(alloc);
            defer owned.deinit();
            try owned.registerProvider(p);
            var clone = try owned.clone(alloc);
            defer clone.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Fail.run, .{provider});
}

test "external CJK graph keeps index rejection and query filter errors explicit" {
    const Graph = struct {
        text: []const u8,
        done: bool = false,
        fn retain(_: ?*anyopaque) void {}
        fn create(ctx: ?*anyopaque, _: std.mem.Allocator, input: []const u8, _: ?analysis.TokenStream) analysis.AnalysisError!analysis.TokenStream {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.text = input;
            self.done = false;
            return .{ .ctx = self, .nextFn = next, .final_offset = @intCast(input.len) };
        }
        fn next(ctx: *anyopaque, out: *analysis.TokenStream) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.done) return false;
            self.done = true;
            out.token = .{ .text = self.text, .position_length = 3, .end = @intCast(self.text.len) };
            return true;
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var source = Graph{ .text = "" };
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try schema.registerProvider(.{ .spec = .{ .id = "graph-cjk", .version = 1 }, .factory = .{ .ctx = &source, .createFn = Graph.create }, .retainFn = Graph.retain, .releaseFn = Graph.retain });
    try schema.registerAnalyzer(.{ .name = "graph", .chain = .{ .tokenizer = .external, .external_tokenizer = .{ .id = "graph-cjk", .version = 1 }, .filters = &.{ .cjk_bigram, .ascii_lowercase } } });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "graph" });
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const analyzer = try schema.configureAnalyzer(scratch.allocator(), schema.field(0));
    const tokens = try analysis.tokenizeAll(scratch.allocator(), &analyzer, "中");
    try std.testing.expectEqual(@as(u32, 3), tokens[0].position_length);
    try std.testing.expectError(error.UnsupportedTokenGraph, zs.query_parser.parse(scratch.allocator(), &schema, "body:中文語"));
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try std.testing.expectError(error.UnsupportedIndexTokenGraph, writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "中" }} }));
    try writer.rollback();
    try std.testing.expectError(error.UnsupportedTokenGraph, writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "中文語" }} }));
    try writer.rollback();
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    try std.testing.expectEqual(@as(u64, 0), try reader.count(scratch.allocator(), .{ .root = .match_all }));
}

// Exercise public error boundaries with a real provider.
test "provider boundary integrity preserves provider end failure and permits healthy retry" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var ctx = Context{};
    defer std.debug.assert(ctx.refs.load(.acquire) == 0);
    var schema = try setup(a, &ctx);
    defer schema.deinit();
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "Alpha;Beta" }} });
    try writer.commit();
    try zs.integrity.checkIndexWithProviders(a, io, fixture.path(), &.{ctx.provider()});
    const refs = ctx.refs.load(.acquire);
    ctx.fail_end = true;
    const failed = zs.integrity.checkIndexWithProviders(a, io, fixture.path(), &.{ctx.provider()});
    ctx.fail_end = false;
    try std.testing.expectEqual(refs, ctx.refs.load(.acquire));
    try zs.integrity.checkIndexWithProviders(a, io, fixture.path(), &.{ctx.provider()});
    try std.testing.expectEqual(refs, ctx.refs.load(.acquire));
    try std.testing.expectError(error.ExternalAnalyzerFailure, failed);
}

const ProviderFailureNormalizer = struct {
    fn healthy(_: []const u8, a: std.mem.Allocator, input: []const u8) analysis.AnalysisError![]u8 {
        return a.dupe(u8, input);
    }
    fn failed(_: []const u8, _: std.mem.Allocator, _: []const u8) analysis.AnalysisError![]u8 {
        return error.ExternalAnalyzerFailure;
    }
    fn invalid(_: []const u8, a: std.mem.Allocator, _: []const u8) analysis.AnalysisError![]u8 {
        return a.dupe(u8, &.{0xff});
    }
};

fn regexProviderFailure(comptime invalid_utf8: bool, comptime use_search: bool) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var ctx = Context{};
    defer std.debug.assert(ctx.refs.load(.acquire) == 0);
    var provider = ctx.provider();
    provider.normalizer = .{ .run = ProviderFailureNormalizer.healthy };
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try schema.registerProvider(provider);
    try schema.registerAnalyzer(.{ .name = "external", .chain = .{ .tokenizer = .external, .external_tokenizer = provider.spec, .filters = &.{.ascii_lowercase} } });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "external", .stored = true, .offsets = true });
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "Alpha;Beta" }} });
    try writer.commit();
    var reader = try zs.IndexReader.openWithProviders(a, io, fixture.path(), &.{provider});
    defer reader.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    // Mutate only a test-owned schema's callback before parsing; the resulting
    // query owns its normalizer metadata after this schema has been destroyed.
    const query = blk: {
        var parsing_schema = try reader.schema.clone(a);
        defer parsing_schema.deinit();
        parsing_schema.providers.items[0].normalizer.?.run = if (invalid_utf8) ProviderFailureNormalizer.invalid else ProviderFailureNormalizer.failed;
        break :blk try zs.query_parser.parse(scratch.allocator(), &parsing_schema, "body:/alpha/");
    };
    const refs = ctx.refs.load(.acquire);
    const failed = if (use_search) reader.search(scratch.allocator(), query, 10) else reader.count(scratch.allocator(), query);
    try std.testing.expectEqual(refs, ctx.refs.load(.acquire));
    // Healthy retry on the same reader/index with separately owned query options.
    const healthy = try zs.query_parser.parse(scratch.allocator(), &reader.schema, "body:/alpha/");
    try std.testing.expectEqual(@as(u64, 1), try reader.count(scratch.allocator(), healthy));
    try std.testing.expectEqual(@as(usize, 1), (try reader.search(scratch.allocator(), healthy, 10)).len);
    try std.testing.expectEqual(refs, ctx.refs.load(.acquire));
    try std.testing.expectError(error.ExternalAnalyzerFailure, failed);
}

test "provider boundary regex count preserves callback failure" {
    try regexProviderFailure(false, false);
}
test "provider boundary regex search preserves callback failure" {
    try regexProviderFailure(false, true);
}
test "provider boundary regex count preserves invalid provider UTF8 failure" {
    try regexProviderFailure(true, false);
}
test "provider boundary regex search preserves invalid provider UTF8 failure" {
    try regexProviderFailure(true, true);
}

test "native analysis external stream end failure and provider lifetime" {
    const a = std.testing.allocator;
    var ctx = Context{};
    var schema = try setup(a, &ctx);
    const native = try zs.NativeSchema.copy(a, &schema);
    schema.deinit();
    const input = zs.schema.Document{ .fields = &.{.{ .field_id = 0, .value = "ALPHA;alpha;Beta" }} };
    var result = try zs.DocumentStats.analyzeEncoded(a, native, input);
    defer result.deinit();
    try std.testing.expectEqual(@as(u32, 3), result.fields()[0].tokens);
    try std.testing.expectEqualStrings("alpha", result.fields()[0].terms[0].text);
    try std.testing.expectEqual(@as(u32, 2), result.fields()[0].terms[0].frequency);
    ctx.fail_end = true;
    try std.testing.expectError(error.ExternalAnalyzerFailure, zs.DocumentStats.analyzeEncoded(a, native, input));
    native.release();
    try std.testing.expectEqual(@as(usize, 0), ctx.refs.load(.monotonic));
    try std.testing.expectEqualStrings("beta", result.fields()[0].terms[1].text);
}
