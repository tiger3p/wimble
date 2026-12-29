//! Ordered UTF-8 literal replacement with composed original-byte source spans.
const allocation_test_mod = @import("../testing/allocations.zig");
const contract = @import("char_contract.zig");
const index_mod = @import("../testing/index.zig");
const char_html_mod = @import("char_html.zig");
const char_capture_mod = @import("char_capture.zig");
const char_transform_mod = @import("char_transform.zig");

// Test-only module dependencies.
const analyzer_mod = @import("analyzer.zig");
const lib_mod = @import("../root.zig");
const highlight_mod = @import("../text/snippet.zig");

const std = @import("std");
const TestIndex = index_mod.Index;
const Allocator = std.mem.Allocator;
pub const Mapping = contract.Mapping;
pub const Config = contract.Config;
pub const Span = contract.Span;
pub const Output = contract.Output;
pub const Error = contract.Error;
pub const validate = contract.validate;
pub const spanAt = contract.spanAt;
pub const clone = contract.clone;
pub const deinit = contract.deinit;

/// All temporary/output storage belongs to the supplied arena.
pub fn apply(arena: Allocator, input: []const u8, configs: []const Config) Error!Output {
    try validate(configs);
    if (input.len > std.math.maxInt(u32)) return error.NormalizationTooLarge;
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    var source = Output{ .text = input };
    for (configs) |config| {
        if (config.kind == .html_strip) {
            source = try char_html_mod.apply(arena, source, config);
            continue;
        }
        if (config.kind == .regex_capture) {
            source = try char_capture_mod.apply(arena, source, config);
            continue;
        }
        if (config.kind != .mapping) {
            source = try char_transform_mod.apply(arena, source, config);
            continue;
        }
        var text: std.ArrayList(u8) = .empty;
        var spans: std.ArrayList(Span) = .empty;
        var work: usize = 0;
        var offset: usize = 0;
        while (offset < source.text.len) {
            var selected: ?Mapping = null;
            for (config.mappings) |rule| {
                const cost = @min(rule.from.len, source.text.len - offset) + 1;
                if (cost > config.max_work -| work) return error.NormalizationTooLarge;
                work += cost;
                if (std.mem.startsWith(u8, source.text[offset..], rule.from) and (selected == null or rule.from.len > selected.?.from.len)) selected = rule;
            }
            const consumed = if (selected) |rule| rule.from.len else 1;
            const replacement = if (selected) |rule| rule.to else source.text[offset .. offset + 1];
            if (replacement.len > config.max_output_bytes -| text.items.len or replacement.len + 1 > config.max_work -| work) return error.NormalizationTooLarge;
            work += replacement.len + 1;
            try text.appendSlice(arena, replacement);
            if (selected) |rule| {
                if (std.mem.eql(u8, rule.from, rule.to)) {
                    for (0..consumed) |i| try spans.append(arena, spanAt(source, offset + i));
                } else {
                    const span = Span{ .start = spanAt(source, offset).start, .end = spanAt(source, offset + consumed - 1).end, .exact = false };
                    try spans.appendNTimes(arena, span, replacement.len);
                }
            } else try spans.append(arena, spanAt(source, offset));
            offset += consumed;
        }
        source = .{ .text = text.items, .spans = spans.items };
    }
    return source;
}

test "char mapping composed spans longest match deletion expansion and limits" {
    const analysis = analyzer_mod;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const configs = [_]Config{
        .{ .mappings = &.{ .{ .from = "&", .to = "wrong" }, .{ .from = "&amp;", .to = "and" }, .{ .from = "<b>", .to = "" }, .{ .from = "</b>", .to = "" }, .{ .from = "æ", .to = "a e" } } },
        .{ .mappings = &.{.{ .from = "and", .to = "plus" }} },
    };
    const analyzer = try analysis.configured(a, "default", false, &.{}, .{ .tokenizer = .whitespace, .char_filters = &configs });
    const input = "<b>A</b> &amp; æ";
    var stream = try analyzer.tokenStream(a, input);
    for ([_]struct { term: []const u8, start: u32, end: u32, exact: bool }{
        .{ .term = "A", .start = 3, .end = 4, .exact = true },
        .{ .term = "plus", .start = 9, .end = 14, .exact = false },
        .{ .term = "a", .start = 15, .end = 17, .exact = false },
        .{ .term = "e", .start = 15, .end = 17, .exact = false },
    }) |expected| {
        try std.testing.expect(stream.next());
        try std.testing.expectEqualStrings(expected.term, stream.token.text);
        try std.testing.expectEqual(expected.start, stream.token.start);
        try std.testing.expectEqual(expected.end, stream.token.end);
        try std.testing.expectEqual(expected.exact, stream.token.exact_byte_offsets);
    }
    try std.testing.expect(!stream.next());
    try std.testing.expectEqual(@as(u32, input.len), (try stream.end()).offset);
    var empty = try analyzer.tokenStream(a, "<b></b>");
    try std.testing.expect(!empty.next());
    try std.testing.expectEqual(@as(u32, 7), (try empty.end()).offset);
    try std.testing.expectError(error.InvalidAnalyzerConfig, validate(&.{.{ .mappings = &.{.{ .from = "", .to = "x" }} }}));
    try std.testing.expectError(error.InvalidAnalyzerConfig, validate(&.{.{ .mappings = &.{ .{ .from = "a", .to = "x" }, .{ .from = "a", .to = "y" } } }}));
    try std.testing.expectError(error.InvalidUtf8, apply(a, "\xff", &configs));
    try std.testing.expectError(error.NormalizationTooLarge, apply(a, "a", &.{.{ .mappings = &.{.{ .from = "a", .to = "xxxx" }}, .max_output_bytes = 3 }}));
    try std.testing.expectError(error.NormalizationTooLarge, apply(a, "a", &.{.{ .mappings = &.{.{ .from = "a", .to = "x" }}, .max_work = 1 }}));
    // Replacement CJK subtokens retain the complete source span, never fabricated offsets.
    const cjk = try analysis.configured(a, "default", false, &.{}, .{ .tokenizer = .standard, .filters = &.{.cjk_bigram}, .char_filters = &.{.{ .mappings = &.{.{ .from = "x", .to = "한국어" }} }} });
    var cjk_stream = try cjk.tokenStream(a, "x");
    var n: usize = 0;
    while (cjk_stream.next()) : (n += 1) {
        try std.testing.expectEqual(@as(u32, 0), cjk_stream.token.start);
        try std.testing.expectEqual(@as(u32, 1), cjk_stream.token.end);
    }
    try std.testing.expectEqual(@as(usize, 2), n);
}

test "structural char transforms persist offsets and bounded regex replacement" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    const filters = [_]Config{ .{ .kind = .html }, .{ .kind = .regex, .mappings = &.{.{ .from = "[0-9]+", .to = "number" }} } };
    try schema.registerAnalyzer(.{ .name = "transformed", .chain = .{ .tokenizer = .whitespace, .char_filters = &filters } });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "transformed", .offsets = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "<b x='>'>123</b> &amp; <!--x-->hi" }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const query = try zs.query_parser.parse(alloc, &reader.schema, "body:999");
    try std.testing.expectEqual(@as(usize, 1), (try reader.search(alloc, query, 10)).len);
    var highlighted = try reader.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlighted.deinit();
    try std.testing.expectEqual(@as(u32, 9), highlighted.ranges[0].start);
    try std.testing.expectEqual(@as(u32, 12), highlighted.ranges[0].end);
    try std.testing.expectError(error.InvalidAnalyzerConfig, apply(alloc, "x", &.{.{ .kind = .regex, .mappings = &.{.{ .from = "a*", .to = "x" }} }}));
    try std.testing.expectError(error.NormalizationTooLarge, apply(alloc, "<long>", &.{.{ .kind = .html, .max_work = 2 }}));
    const encoded = try apply(alloc, "&#xD55C;&#44544;", &.{.{ .kind = .html }});
    try std.testing.expectEqualStrings("한글", encoded.text);
}

test "capture char filter persists query original offsets merge and schema guards" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    const filters = [_]Config{.{ .kind = .regex_capture, .mappings = &.{.{ .from = "(?<word>[a-z]+)([0-9]+)", .to = "${word} $2" }} }};
    try schema.registerAnalyzer(.{ .name = "capture", .chain = .{ .tokenizer = .whitespace, .char_filters = &filters } });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "capture", .offsets = true, .multi_valued = true });
    // Inline definitions must be guarded as well as the named registry.
    _ = try schema.addField(.{ .name = "other", .type = .text, .analysis_chain = .{ .tokenizer = .whitespace, .char_filters = &filters } });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "aa12" }, .{ .field_id = 0, .value = "bb34" } } });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "cc56" }} });
    try writer.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const query = try zs.query_parser.parse(arena.allocator(), &old.schema, "body:\"aa12\"");
    try std.testing.expectEqual(@as(usize, 1), (try old.search(arena.allocator(), query, 10)).len);
    var highlighted = try old.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlighted.deinit();
    try std.testing.expectEqual(@as(u32, 0), highlighted.ranges[0].start);
    try std.testing.expectEqual(@as(u32, 4), highlighted.ranges[0].end);
    var offsets = try old.termOffsets(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer offsets.deinit();
    try writer.optimize();
    try writer.commit();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    var merged = try current.termOffsets(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer merged.deinit();
    try std.testing.expectEqualDeep(offsets.entries, merged.entries);
    try std.testing.expectEqual(@as(usize, 1), (try old.search(arena.allocator(), query, 10)).len);
    const manifest = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(arena.allocator(), "{s}/meta.json", .{path}), a, .limited(1024 * 1024));
    defer a.free(manifest);
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    const parsed_manifest = try std.json.parseFromSlice(std.json.Value, a, manifest, .{});
    defer parsed_manifest.deinit();
    var document = parsed_manifest.value;
    const registry = document.object.getPtr("analyzers").?;
    const registry_chain = registry.array.items[0].object.getPtr("chain").?;
    const registry_filters = registry_chain.object.getPtr("char_filters").?;
    // A literal mapping is valid even when its source contains regex syntax.
    // Use an unsupported serialized kind to actually exercise manifest rejection.
    registry_filters.array.items[0].object.getPtr("kind").?.* = .{ .string = "unknown_filter" };
    const invalid_kind = try std.json.Stringify.valueAlloc(a, document, .{});
    defer a.free(invalid_kind);
    try dir.writeFile(io, .{ .sub_path = "meta.json", .data = invalid_kind });
    const opened = zs.IndexReader.open(a, io, path);
    defer if (opened) |value| {
        var unexpected = value;
        unexpected.deinit();
    } else |_| {};
    try std.testing.expectError(error.CorruptManifest, opened);
}

test "HTML strip persists profile query original highlight merge and schema guards" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try schema.registerAnalyzer(.{ .name = "stripped", .chain = .{ .tokenizer = .whitespace, .char_filters = &.{.{ .kind = .html_strip }} } });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "stripped", .offsets = true });
    _ = try schema.addField(.{ .name = "other", .type = .text, .offsets = true, .analysis_chain = .{ .tokenizer = .whitespace, .char_filters = &.{.{ .kind = .html_strip, .escaped_tags = &.{"code"} }} } });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "hello<b>world</b>" }, .{ .field_id = 1, .value = "<code>kept</code>" } } });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "<p>hello</p>" }} });
    try writer.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const query = try zs.query_parser.parse(alloc, &old.schema, "body:helloworld");
    try std.testing.expectEqual(@as(usize, 1), (try old.search(alloc, query, 10)).len);
    const kept = try zs.query_parser.parse(alloc, &old.schema, "other:\"<code>kept</code>\"");
    try std.testing.expectEqual(@as(usize, 1), (try old.search(alloc, kept, 10)).len);
    var highlighted = try old.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlighted.deinit();
    try std.testing.expectEqualDeep(highlight_mod.Range{ .start = 0, .end = 13 }, highlighted.ranges[0]);
    var offsets = try old.termOffsets(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer offsets.deinit();
    try writer.optimize();
    try writer.commit();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    var merged = try current.termOffsets(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer merged.deinit();
    try std.testing.expectEqualDeep(offsets.entries, merged.entries);
    try std.testing.expectEqual(@as(usize, 1), (try old.search(alloc, query, 10)).len);
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    const manifest = try dir.readFileAlloc(io, "meta.json", a, .limited(1024 * 1024));
    defer a.free(manifest);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, manifest, .{});
    defer parsed.deinit();
    var document = parsed.value;
    const registry = document.object.getPtr("analyzers").?;
    const chain = registry.array.items[0].object.getPtr("chain").?;
    const filters = chain.object.getPtr("char_filters").?;
    filters.array.items[0].object.getPtr("kind").?.* = .{ .string = "unknown_filter" };
    const unknown_kind = try std.json.Stringify.valueAlloc(a, document, .{});
    defer a.free(unknown_kind);
    try dir.writeFile(io, .{ .sub_path = "meta.json", .data = unknown_kind });
    const opened = zs.IndexReader.open(a, io, path);
    // Keep the failing assertion leak-free if a future decoder accepts it.
    defer if (opened) |value| {
        var unexpected = value;
        unexpected.deinit();
    } else |_| {};
    try std.testing.expectError(error.CorruptManifest, opened);
}

test "char mapping schema ownership failures reopen query offsets and merge" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    const Failure = struct {
        fn run(allocator: Allocator) !void {
            var schema = zs.schema.Schema.init(allocator);
            defer schema.deinit();
            try schema.registerAnalyzer(.{ .name = "mapped", .chain = .{ .tokenizer = .whitespace, .filters = &.{.ascii_lowercase}, .char_filters = &.{.{ .mappings = &.{ .{ .from = "&amp;", .to = "and" }, .{ .from = "æ", .to = "ae" } } }} } });
            _ = try schema.addField(.{ .name = "body", .type = .text, .offsets = true, .multi_valued = true, .analyzer = "mapped" });
            var copy = try schema.clone(allocator);
            defer copy.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failure.run, .{});
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try schema.registerAnalyzer(.{ .name = "mapped", .chain = .{ .tokenizer = .whitespace, .filters = &.{.ascii_lowercase}, .char_filters = &.{.{ .mappings = &.{ .{ .from = "&amp;", .to = "and" }, .{ .from = "æ", .to = "ae" } } }} } });
    _ = try schema.addField(.{ .name = "body", .type = .text, .offsets = true, .multi_valued = true, .analyzer = "mapped" });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "A &amp; B" }, .{ .field_id = 0, .value = "æ" } } });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "C" }} });
    try writer.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    for ([_][]const u8{ "body:&amp;", "body:and", "body:æ", "body:æ*", "body:/æ/", "body:\"a &amp; b\"" }) |input| {
        const query = try zs.query_parser.parse(scratch.allocator(), &old.schema, input);
        const hits = try old.search(scratch.allocator(), query, 10);
        if (hits.len != 1) std.debug.print("char mapping query failed: {s}\n", .{input});
        try std.testing.expectEqual(@as(usize, 1), hits.len);
    }
    const query = try zs.query_parser.parse(scratch.allocator(), &old.schema, "body:and");
    var highlighted = try old.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlighted.deinit();
    try std.testing.expectEqual(@as(u32, 2), highlighted.ranges[0].start);
    try std.testing.expectEqual(@as(u32, 7), highlighted.ranges[0].end);
    var offsets = try old.termOffsets(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer offsets.deinit();
    try std.testing.expectEqual(@as(u32, 10), offsets.entries[3].start);
    try std.testing.expectEqual(@as(u32, 12), offsets.entries[3].end);
    try writer.optimize();
    try writer.commit();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    var merged = try current.termOffsets(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer merged.deinit();
    try std.testing.expectEqualDeep(offsets.entries, merged.entries);
}

test "char mapping regex query and engine deeply own rules" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const query = blk: {
        var schema = zs.schema.Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "body", .type = .text, .analysis_chain = .{ .tokenizer = .keyword, .char_filters = &.{.{ .mappings = &.{.{ .from = "æ", .to = "ae" }} }} } });
        const parsed = try zs.query_parser.parse(arena.allocator(), &schema, "body:/æ/");
        try std.testing.expect(parsed.root.multi_term.regex_options.normalization_chain.?.char_filters[0].mappings[0].from.ptr != schema.field(0).analysis_chain.?.char_filters[0].mappings[0].from.ptr);
        break :blk parsed;
    };
    var engine = try zs.regex.Engine.init(a, query.root.multi_term.text, query.root.multi_term.regex_options, 100000);
    defer engine.deinit();
    const rules = engine.options.normalization_chain.?.char_filters[0].mappings;
    try std.testing.expect(rules[0].to.ptr != query.root.multi_term.regex_options.normalization_chain.?.char_filters[0].mappings[0].to.ptr);
    var state = try engine.advance(engine.root, 'a');
    state = try engine.advance(state, 'e');
    try std.testing.expect(engine.accept(state));
}

test "ZS-363 char_transform and char_capture propagate SearchCancelled instead of InvalidAnalyzerConfig" {
    const execution_mod = @import("../runtime/execution.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.SearchCancelled, apply(arena.allocator(), "123", &.{.{ .kind = .regex, .mappings = &.{.{ .from = "[0-9]+", .to = "n" }} }}));
    try std.testing.expectError(error.SearchCancelled, apply(arena.allocator(), "aa12", &.{.{ .kind = .regex_capture, .mappings = &.{.{ .from = "([a-z]+)([0-9]+)", .to = "$1 $2" }} }}));
    try std.testing.expectError(error.SearchCancelled, apply(arena.allocator(), "<b>hi</b>", &.{.{ .kind = .html }}));
}
