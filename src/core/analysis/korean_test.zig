const std = @import("std");
const korean = @import("korean.zig");
const analysis = @import("analyzer.zig");
const fixtures = @import("../testing/korean.zig");
const allocations = @import("../testing/allocations.zig");
const index = @import("../testing/index.zig");
const zs = @import("../root.zig");
const prepared_dictionary = @import("../../vendor/mecab_ko/src/lexicon/prepared_dictionary.zig");
const dictionary = @import("../../vendor/mecab_ko/src/lexicon/dictionary.zig");
const assets = @import("korean_assets.zig");

fn images(f: *const fixtures.Fixture) korean.Images {
    return .{ .system = f.system, .unknown = f.unknown, .characters = f.characters, .matrix = &f.matrix };
}
fn token(stream: *analysis.TokenStream, text: []const u8, increment: u32, length: u32, start: u32, end: u32, exact: bool) !void {
    try std.testing.expect(stream.next());
    try std.testing.expectEqualStrings(text, stream.token.text);
    try std.testing.expectEqual(increment, stream.token.increment);
    try std.testing.expectEqual(length, stream.token.position_length);
    try std.testing.expectEqual(start, stream.token.start);
    try std.testing.expectEqual(end, stream.token.end);
    try std.testing.expectEqual(exact, stream.token.exact_byte_offsets);
}
test "korean provider graphs offsets trailing gaps immutable policy and independent streams" {
    const a = std.testing.allocator;
    var fixture = try fixtures.Fixture.init(a);
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]korean.Mode{ .none, .discard, .mixed }) |mode| {
        var handle = try korean.Handle.init(a, images(&fixture), .{ .decompound = mode });
        defer handle.deinit();
        const provider = handle.provider();
        var first = try provider.factory.create(arena.allocator(), "사과나무는", null);
        // Opening/consuming another stream cannot reset the first stream.
        var second = try provider.factory.create(arena.allocator(), "했는", null);
        if (mode != .discard) try token(&first, "사과나무", 1, if (mode == .mixed) 2 else 1, 0, 12, true);
        if (mode != .none) {
            try token(&first, "사과", if (mode == .mixed) 0 else 1, 1, 0, 6, true);
            try token(&first, "나무", 1, 1, 6, 12, true);
        }
        try std.testing.expect(!first.next());
        const ending = try first.end();
        try std.testing.expectEqual(@as(u32, 15), ending.offset);
        try std.testing.expectEqual(@as(u32, 1), ending.increment);
        try std.testing.expectEqualDeep(ending, try first.end());
        if (mode != .none) try token(&second, "하", 1, 1, 0, 3, false);
        try std.testing.expect(!second.next());
        try std.testing.expectEqual(@as(u32, 2), (try second.end()).increment);
        try std.testing.expectError(error.InvalidUtf8, provider.factory.create(arena.allocator(), "\xff", null));
        try std.testing.expectError(error.ExternalAnalyzerFailure, provider.factory.create(arena.allocator(), "\xef\xbf\xbf", null));
        try std.testing.expect(!first.next());
    }
    var tag = [_]u8{ 'J', 'X' };
    var tags = [_][]const u8{&tag};
    var configured = try korean.Handle.init(a, images(&fixture), .{ .filters = .{ .pos_stop = &tags, .reading = .dictionary } });
    defer configured.deinit();
    tag[0] = 'N';
    var reading = try configured.provider().factory.create(arena.allocator(), "漢는", null);
    try token(&reading, "한", 1, 1, 0, 3, false);
    try std.testing.expect(!reading.next());
    try std.testing.expectEqual(@as(u32, 1), (try reading.end()).increment);
    var empty = try configured.provider().factory.create(arena.allocator(), "", null);
    try std.testing.expect(!empty.next());
    try std.testing.expectEqualDeep(analysis.EndState{ .offset = 0 }, try empty.end());
}
test "korean provider owns images validates identity prepared assets and allocation failures" {
    const a = std.testing.allocator;
    var fixture = try fixtures.Fixture.init(a);
    defer fixture.deinit();
    var first = try korean.Handle.init(a, images(&fixture), .{});
    defer first.deinit();
    var same = try korean.Handle.init(a, images(&fixture), .{});
    defer same.deinit();
    try std.testing.expectEqualStrings(first.provider().spec.id, same.provider().spec.id);
    var changed = try korean.Handle.init(a, images(&fixture), .{ .decompound = .none });
    defer changed.deinit();
    try std.testing.expect(!std.mem.eql(u8, first.provider().spec.id, changed.provider().spec.id));
    var source = try dictionary.Dictionary.init(a, fixture.system);
    defer source.deinit();
    const visit_bound = std.mem.readInt(u32, fixture.system[24..28], .little) / 4;
    const encoded = try prepared_dictionary.encode(a, &source, visit_bound);
    defer a.free(encoded);
    var prepared_images = images(&fixture);
    prepared_images.system = encoded;
    var prepared = try korean.Handle.init(a, prepared_images, .{});
    defer prepared.deinit();
    const user_bytes = try fixtures.dictionary(a, 1, &.{.{ .text = "사과나무", .feature = "NNG,*,F,사과나무,*,*,*,*", .cost = -2000 }});
    defer a.free(user_bytes);
    var user_images = images(&fixture);
    user_images.users = &.{user_bytes};
    var with_user = try korean.Handle.init(a, user_images, .{});
    defer with_user.deinit();
    try std.testing.expect(!std.mem.eql(u8, first.provider().spec.id, with_user.provider().spec.id));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    @memset(fixture.system, 0);
    var stream = try first.provider().factory.create(arena.allocator(), "사과나무는", null);
    try token(&stream, "사과", 1, 1, 0, 6, true);
    var prepared_stream = try prepared.provider().factory.create(arena.allocator(), "사과나무는", null);
    try token(&prepared_stream, "사과", 1, 1, 0, 6, true);
    var user_stream = try with_user.provider().factory.create(arena.allocator(), "사과나무는", null);
    try token(&user_stream, "사과나무", 1, 1, 0, 12, true);
    try std.testing.expectError(error.InvalidHeader, korean.Handle.init(a, images(&fixture), .{}));
    const Trial = struct {
        fn run(alloc: std.mem.Allocator, input: korean.Images) !void {
            var handle = try korean.Handle.init(alloc, input, .{});
            defer handle.deinit();
            var scratch = std.heap.ArenaAllocator.init(alloc);
            defer scratch.deinit();
            var result = try handle.provider().factory.create(scratch.allocator(), "사과나무는", null);
            while (result.next()) {}
            _ = try result.end();
        }
    };
    // Prepared input remains valid independently of the destroyed raw image.
    try allocations.checkAllFailures(a, Trial.run, .{prepared_images});
}
fn schemaFor(a: std.mem.Allocator, handle: *const korean.Handle) !zs.schema.Schema {
    var schema = zs.schema.Schema.init(a);
    errdefer schema.deinit();
    try schema.registerProvider(handle.provider());
    try schema.registerAnalyzer(.{ .name = "korean", .chain = handle.chain() });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "korean", .offsets = true });
    return schema;
}
test "korean provider public indexing phrase highlight reopen parallel rollback and graph rejection" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try fixtures.Fixture.init(a);
    defer fixture.deinit();
    var handle = try korean.Handle.init(a, images(&fixture), .{});
    var owner_alive = true;
    defer if (owner_alive) handle.deinit();
    var schema = try schemaFor(a, &handle);
    defer schema.deinit();
    // The schema, then writer/readers, keep the immutable provider owner alive.
    handle.deinit();
    owner_alive = false;
    var location = try index.Index.init();
    defer location.deinit();
    var writer = try zs.IndexWriter.create(a, io, location.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "사과나무는" }} });
    try writer.addEncodedDocumentsParallel(&.{
        .{ .fields = &.{.{ .field_id = 0, .value = "사과는" }} },
        .{ .fields = &.{.{ .field_id = 0, .value = "나무는" }} },
    }, .{});
    try writer.commit();
    try std.testing.expectError(error.MissingAnalyzerProvider, zs.IndexReader.open(a, io, location.path()));
    var wrong = schema.providers.items[0];
    wrong.spec.version += 1;
    try std.testing.expectError(error.AnalyzerProviderVersionMismatch, zs.IndexReader.openWithProviders(a, io, location.path(), &.{wrong}));
    var reader = try zs.IndexReader.openWithProviders(a, io, location.path(), schema.providers.items);
    defer reader.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const Case = struct { query: []const u8, count: u64 };
    for ([_]Case{
        .{ .query = "body:사과", .count = 2 },
        .{ .query = "body:\"사과 나무\"", .count = 1 },
        .{ .query = "body:는", .count = 0 },
        .{ .query = "body:사과*", .count = 2 },
    }) |case| {
        const query = try zs.query_parser.parse(scratch.allocator(), &reader.schema, case.query);
        try std.testing.expectEqual(case.count, try reader.count(scratch.allocator(), query));
        try std.testing.expectEqualDeep(try reader.searchExhaustive(scratch.allocator(), query, 10), try reader.search(scratch.allocator(), query, 10));
    }
    const query = try zs.query_parser.parse(scratch.allocator(), &reader.schema, "body:사과");
    const hit = (try reader.search(scratch.allocator(), query, 10))[0];
    var highlight = try reader.highlight(a, query, .{ .segment_ord = hit.segment_ord, .doc_id = hit.doc_id }, 0, .{});
    defer highlight.deinit();
    try std.testing.expectEqual(@as(u32, 0), highlight.ranges[0].start);
    try std.testing.expectEqual(@as(u32, 6), highlight.ranges[0].end);
    try zs.integrity.checkIndexWithProviders(a, io, location.path(), schema.providers.items);
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "나무" }} });
    try writer.rollback();
    try std.testing.expectEqual(@as(u64, 3), try reader.count(scratch.allocator(), .{ .root = .match_all }));
    var mixed = try korean.Handle.init(a, images(&fixture), .{ .decompound = .mixed });
    defer mixed.deinit();
    var mixed_schema = try schemaFor(a, &mixed);
    defer mixed_schema.deinit();
    const analyzer = try mixed_schema.configureAnalyzer(scratch.allocator(), mixed_schema.field(0));
    try std.testing.expectError(error.UnsupportedIndexTokenGraph, zs.index_analysis.collect(scratch.allocator(), &analyzer, "사과나무는", null, true, .{}));
}

fn writeAssets(dir: std.Io.Dir, fixture: *const fixtures.Fixture, system: []const u8, unknown: []const u8) !void {
    const io = std.testing.io;
    try dir.writeFile(io, .{ .sub_path = "sys.dic", .data = system });
    try dir.writeFile(io, .{ .sub_path = "unk.dic", .data = unknown });
    try dir.writeFile(io, .{ .sub_path = "char.bin", .data = fixture.characters });
    try dir.writeFile(io, .{ .sub_path = "matrix.bin", .data = &fixture.matrix });
    try dir.writeFile(io, .{ .sub_path = "dicrc", .data = "max-grouping-size = 0\n" });
}

test "korean multivalue phrase barriers include filtered end gaps and original highlight coordinates" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try fixtures.Fixture.init(a);
    defer fixture.deinit();
    var handle = try korean.Handle.init(a, images(&fixture), .{});
    defer handle.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try schema.registerProvider(handle.provider());
    try schema.registerAnalyzer(.{ .name = "korean", .chain = handle.chain() });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "korean", .offsets = true, .multi_valued = true, .position_gap = 5, .offset_gap = 2 });
    var location = try index.Index.init();
    defer location.deinit();
    var writer = try zs.IndexWriter.create(a, io, location.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "사과" }, .{ .field_id = 0, .value = "나무" } } });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "사과는" }, .{ .field_id = 0, .value = "나무" } } });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "사과 나무" }} });
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]struct { text: []const u8, count: u64 }{
        .{ .text = "body:\"사과 나무\"", .count = 1 },
        .{ .text = "body:\"사과 나무\"~5", .count = 2 },
        .{ .text = "body:\"사과 나무\"~6", .count = 3 },
        .{ .text = "body:나무", .count = 3 },
    }) |case| {
        const query = try zs.query_parser.parse(alloc, &reader.schema, case.text);
        try std.testing.expectEqual(case.count, try reader.count(alloc, query));
        try std.testing.expectEqualDeep(try reader.searchExhaustive(alloc, query, 10), try reader.search(alloc, query, 10));
    }
    const query = try zs.query_parser.parse(alloc, &reader.schema, "body:나무");
    var highlighted = try reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 1 }, 0, .{});
    defer highlighted.deinit();
    try std.testing.expectEqual(@as(usize, 2), highlighted.values.len);
    try std.testing.expectEqual(zs.highlight.Range{ .start = 0, .end = 9 }, highlighted.values[0]);
    try std.testing.expectEqual(zs.highlight.Range{ .start = 11, .end = 17 }, highlighted.values[1]);
    try std.testing.expectEqualSlices(zs.highlight.Range, &.{.{ .start = 11, .end = 17 }}, highlighted.ranges);
    try writer.optimize();
    try writer.commit();
    var reopened = try zs.IndexReader.openWithProviders(a, io, location.path(), schema.providers.items);
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reopened.count(alloc, try zs.query_parser.parse(alloc, &reopened.schema, "body:\"사과 나무\"")));
    try zs.integrity.checkIndexWithProviders(a, io, location.path(), schema.providers.items);
}

test "korean configured normalization shares literal policy and original source byte spans" {
    const a = std.testing.allocator;
    var fixture = try fixtures.Fixture.init(a);
    defer fixture.deinit();
    var handle = try korean.Handle.init(a, images(&fixture), .{});
    defer handle.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try schema.registerProvider(handle.provider());
    var chain = handle.chain();
    chain.filters = &.{ .nfc_16, .unicode_full_casefold_16 };
    // Literal mapping happens before native morphology and preserves original
    // byte coordinates. Post-token normalization alone is not resegmentation.
    chain.char_filters = &.{.{ .mappings = &.{.{ .from = "사과", .to = "사과" }} }};
    try schema.registerAnalyzer(.{ .name = "normalized-korean", .chain = chain });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "normalized-korean", .offsets = true });
    var location = try index.Index.init();
    defer location.deinit();
    var writer = try zs.IndexWriter.create(a, std.testing.io, location.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "사과나무는" }} });
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][]const u8{ "body:사과", "body:사과*", "body:\"사과 나무\"" }) |text| {
        const query = try zs.query_parser.parse(alloc, &reader.schema, text);
        try std.testing.expectEqual(@as(u64, 1), try reader.count(alloc, query));
    }
    const analyzer = try schema.configureAnalyzer(alloc, schema.field(0));
    var stream = try analyzer.tokenStream(alloc, "사과나무는");
    try token(&stream, "사과", 1, 1, 0, 12, false);
    try token(&stream, "나무", 1, 1, 12, 18, true);
    try std.testing.expect(!stream.next());
    try std.testing.expectEqualDeep(analysis.EndState{ .offset = 21, .increment = 1 }, try stream.end());
    const query = try zs.query_parser.parse(alloc, &reader.schema, "body:사과");
    var highlighted = try reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlighted.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, &.{.{ .start = 0, .end = 12 }}, highlighted.ranges);
    const normalized = try analysis.normalizeWithProvider(a, "STRAẞE", chain, handle.provider().normalizer);
    defer a.free(normalized);
    try std.testing.expectEqualStrings("strasse", normalized);
    const Trial = struct {
        fn run(backing: std.mem.Allocator, definition: *zs.schema.Schema) !void {
            var scratch = std.heap.ArenaAllocator.init(backing);
            defer scratch.deinit();
            const analyzer_local = try definition.configureAnalyzer(scratch.allocator(), definition.field(0));
            var result = try analyzer_local.tokenStream(scratch.allocator(), "사과나무는");
            while (result.next()) {}
            _ = try result.end();
        }
    };
    try allocations.checkAllFailures(a, Trial.run, .{&schema});
}
test "korean file assets raw prepared mapped identity lifetime IO fallback and allocation failures" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try fixtures.Fixture.init(a);
    defer fixture.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var raw_system = try dictionary.Dictionary.init(a, fixture.system);
    defer raw_system.deinit();
    var raw_unknown = try dictionary.Dictionary.init(a, fixture.unknown);
    defer raw_unknown.deinit();
    const system_bound = std.mem.readInt(u32, fixture.system[24..28], .little) / 4;
    const unknown_bound = std.mem.readInt(u32, fixture.unknown[24..28], .little) / 4;
    for (0..3) |representation| {
        const system = switch (representation) {
            0 => try a.dupe(u8, fixture.system),
            1 => try prepared_dictionary.encode(a, &raw_system, system_bound),
            else => try prepared_dictionary.encodeMapped(a, &raw_system, system_bound),
        };
        defer a.free(system);
        const unknown = switch (representation) {
            0 => try a.dupe(u8, fixture.unknown),
            1 => try prepared_dictionary.encode(a, &raw_unknown, unknown_bound),
            else => try prepared_dictionary.encodeMapped(a, &raw_unknown, unknown_bound),
        };
        defer a.free(unknown);
        try writeAssets(tmp.dir, &fixture, system, unknown);
        var copied = images(&fixture);
        copied.system = system;
        copied.unknown = unknown;
        var image_handle = try korean.Handle.init(a, copied, .{});
        defer image_handle.deinit();
        var loaded = try korean.Handle.open(a, io, path, .{});
        var loaded_alive = true;
        defer if (loaded_alive) loaded.deinit();
        try std.testing.expectEqualStrings(image_handle.provider().spec.id, loaded.provider().spec.id);
        if (representation == 2) {
            try std.testing.expect(loaded.storage.system.value.mapped_records.len > 0);
            try std.testing.expectEqual(@as(usize, 0), loaded.storage.system.value.entries.len);
            try std.testing.expect(!loaded.storage.system.value.owns_cache);
        }
        var schema = try schemaFor(a, &loaded);
        defer schema.deinit();
        loaded.deinit();
        loaded_alive = false;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const analyzer = try schema.configureAnalyzer(arena.allocator(), schema.field(0));
        var stream = try analyzer.tokenStream(arena.allocator(), "사과나무는");
        try token(&stream, "사과", 1, 1, 0, 6, true);
        try token(&stream, "나무", 1, 1, 6, 12, true);
        try std.testing.expect(!stream.next());
        try std.testing.expectEqual(@as(u32, 1), (try stream.end()).increment);
    }
    // The last iteration publishes v2. Allocated IO fallback uses the same
    // validation/borrow lifetime without assuming that every map is POSIX mmap.
    var threaded = std.Io.Threaded.init(a, .{ .disable_memory_mapping = true });
    defer threaded.deinit();
    var fallback = try korean.Handle.open(a, threaded.io(), path, .{});
    defer fallback.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var stream = try fallback.provider().factory.create(arena.allocator(), "사과나무는", null);
    try token(&stream, "사과", 1, 1, 0, 6, true);
    const Trial = struct {
        fn run(alloc: std.mem.Allocator, filesystem: std.Io, directory_path: []const u8) !void {
            var owner = try korean.Handle.open(alloc, filesystem, directory_path, .{});
            defer owner.deinit();
        }
    };
    try allocations.checkAllFailures(a, Trial.run, .{ io, path });
    try std.testing.expectError(error.StreamTooLong, korean.Handle.open(a, io, path, .{ .max_asset_bytes = 100 }));
    try tmp.dir.writeFile(io, .{ .sub_path = "dicrc", .data = "unk-feature = custom\n" });
    try std.testing.expectError(error.UnsupportedUnknownFeatureOverride, korean.Handle.open(a, io, path, .{}));
    try std.testing.expectEqualStrings("first", assets.configValue("key=first\nkey=second", "key"));
}

test "korean mapped external loader validates records features FST cache and unaligned fallback" {
    const a = std.testing.allocator;
    var fixture = try fixtures.Fixture.init(a);
    defer fixture.deinit();
    var source = try dictionary.Dictionary.init(a, fixture.system);
    defer source.deinit();
    const bound = std.mem.readInt(u32, fixture.system[24..28], .little) / 4;
    const encoded = try prepared_dictionary.encodeMapped(a, &source, bound);
    defer a.free(encoded);
    var mapped = try prepared_dictionary.initMappedBorrowed(a, encoded);
    defer mapped.deinit();
    try std.testing.expectEqual(@as(usize, 0), mapped.entries.len);
    try std.testing.expectEqual(source.entryCount(), mapped.entryCount());
    const offset_bytes = try a.alloc(u8, encoded.len + 1);
    defer a.free(offset_bytes);
    @memcpy(offset_bytes[1..], encoded);
    var unaligned = try prepared_dictionary.initMappedBorrowed(a, offset_bytes[1..]);
    defer unaligned.deinit();
    try std.testing.expectEqual(source.entryCount(), unaligned.entries.len);
    const damaged = try a.dupe(u8, encoded);
    defer a.free(damaged);
    @memcpy(damaged, encoded);
    std.mem.writeInt(u16, damaged[64..66], 65535, .little);
    try std.testing.expectError(error.InvalidContextId, prepared_dictionary.initMappedBorrowed(a, damaged));
    @memcpy(damaged, encoded);
    damaged[damaged.len - 1] = 0xff;
    try std.testing.expectError(error.InvalidFeature, prepared_dictionary.initMappedBorrowed(a, damaged));
    const token_end = 64 + source.entryCount() * 16;
    const cache_count = std.mem.readInt(u32, encoded[48..52], .little);
    try std.testing.expect(cache_count > 0);
    @memcpy(damaged, encoded);
    damaged[token_end] ^= 1;
    try std.testing.expectError(error.InvalidPreparedCache, prepared_dictionary.initMappedBorrowed(a, damaged));
    @memcpy(damaged, encoded);
    damaged[token_end + cache_count * 8] |= 0x80;
    try std.testing.expectError(error.InvalidPreparedTrie, prepared_dictionary.initMappedBorrowed(a, damaged));
}
