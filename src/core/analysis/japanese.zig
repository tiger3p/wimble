//! Pure-Zig Japanese MeCab morphological analyzer reusing bundled `vendor/mecab_ko`
//! lattice/Viterbi and binary dictionary loader (`ZS-272` / `[LANG-1]`, 0 C deps).
//!
//! Supports BOTH IPADIC (9-column CSV features) and UniDic (17+-column CSV features)
//! with base-form lemmatization, hierarchical POS stop/keep filtering, exact UTF-8
//! byte offsets, Lucene position-gap preservation, and deterministic content-addressed
//! `ProviderSpec.id` (`mecab-ja/<sha256>`).
const std = @import("std");
const analysis = @import("analyzer.zig");
const assets = @import("korean_assets.zig");
const candidates = @import("../../vendor/mecab_ko/src/analysis/candidates.zig");
const one_best = @import("../../vendor/mecab_ko/src/analysis/one_best.zig");
const A = std.mem.Allocator;

pub const Images = assets.Images;
pub const upstream_commit = assets.upstream_commit;

pub const DictionaryFormat = enum {
    /// Detect per token feature column count (>= 11 columns -> UniDic, else IPADIC).
    auto,
    /// Standard MeCab IPADIC (9 columns: pos1..pos4, cType, cForm, base_form, reading, pron).
    ipadic,
    /// Standard MeCab UniDic (17+ columns: pos1..pos4, cType, cForm, lForm, lemma, orth, pron, orthBase, ...).
    unidic,
};

pub const default_pos_stop = [_][]const u8{
    "助詞",
    "助動詞",
    "記号",
    "補助記号",
    "フィラー",
    "空白",
};

pub const Options = struct {
    format: DictionaryFormat = .auto,
    /// Replace inflected surface forms with dictionary base form / lemma when available.
    use_base_form: bool = true,
    /// POS prefixes to filter out (exact `pos1` or `pos1-pos2`, e.g. `"助詞"`, `"名詞-非自立"`).
    pos_stop: []const []const u8 = &default_pos_stop,
    /// Optional allow-list of POS prefixes; when non-null, only matching POS are kept.
    pos_keep: ?[]const []const u8 = null,
    /// Discard punctuation-only surface tokens (without advancing position gaps for whitespace).
    discard_punctuation: bool = true,
    max_grouping_size: usize = 0,
};

pub const OpenOptions = assets.OpenOptions(Options);

fn prepareOptions(policy: A, options: Options) !Options {
    for (options.pos_stop) |tag| {
        if (tag.len == 0 or !std.unicode.utf8ValidateSlice(tag)) return error.InvalidAnalyzerConfig;
    }
    if (options.pos_keep) |tags| {
        for (tags) |tag| {
            if (tag.len == 0 or !std.unicode.utf8ValidateSlice(tag)) return error.InvalidAnalyzerConfig;
        }
    }
    var cloned = options;
    cloned.pos_stop = try assets.cloneTags(policy, options.pos_stop);
    if (options.pos_keep) |tags| cloned.pos_keep = try assets.cloneTags(policy, tags);
    return cloned;
}

pub const Handle = assets.ProviderHandle(
    Options,
    "wimble-mecab-ja-provider-v1",
    "mecab-ja",
    prepareOptions,
    Stream.create,
);

const ParsedFeature = struct {
    pos: [4][]const u8 = .{ "", "", "", "" },
    base_form: ?[]const u8 = null,
};

/// RFC-4180 CSV feature decoder handling IPADIC (9 cols) and UniDic (17+ cols).
/// Uses zero-allocation slicing when `raw` contains no quoted escapes.
fn parseFeature(a: A, raw: []const u8, format: DictionaryFormat) !ParsedFeature {
    if (raw.len == 0) return .{};
    var cols: [32][]const u8 = undefined;
    var col_count: usize = 0;

    if (std.mem.indexOfScalar(u8, raw, '"') == null) {
        var i: usize = 0;
        while (col_count < cols.len) {
            const start = i;
            while (i < raw.len and raw[i] != ',') : (i += 1) {}
            cols[col_count] = raw[start..i];
            col_count += 1;
            if (i == raw.len) break;
            i += 1;
        }
    } else {
        const decoded = try a.alloc(u8, raw.len);
        var i: usize = 0;
        var out_i: usize = 0;
        while (col_count < cols.len) {
            const start = out_i;
            if (i < raw.len and raw[i] == '"') {
                i += 1;
                var closed = false;
                while (i < raw.len) {
                    const b = raw[i];
                    i += 1;
                    if (b == '"') {
                        if (i < raw.len and raw[i] == '"') {
                            decoded[out_i] = '"';
                            out_i += 1;
                            i += 1;
                        } else {
                            closed = true;
                            break;
                        }
                    } else {
                        decoded[out_i] = b;
                        out_i += 1;
                    }
                }
                if (!closed) return error.InvalidFeatureCsv;
            } else {
                while (i < raw.len and raw[i] != ',') : (i += 1) {
                    if (raw[i] == '"') return error.InvalidFeatureCsv;
                    decoded[out_i] = raw[i];
                    out_i += 1;
                }
            }
            cols[col_count] = decoded[start..out_i];
            col_count += 1;
            if (i == raw.len) break;
            if (raw[i] != ',') return error.InvalidFeatureCsv;
            i += 1;
        }
    }

    var pos: [4][]const u8 = .{ "", "", "", "" };
    for (0..@min(col_count, 4)) |k| pos[k] = cols[k];
    const is_unidic = switch (format) {
        .unidic => true,
        .ipadic => false,
        .auto => col_count >= 11,
    };

    var base: ?[]const u8 = null;
    if (is_unidic) {
        // UniDic: col[10] = orthBase (preferred written base form), col[7] = lemma (may have "-reading" suffix).
        if (col_count > 10 and isUsableField(cols[10])) {
            base = cols[10];
        } else if (col_count > 7 and isUsableField(cols[7])) {
            const lemma = cols[7];
            base = if (std.mem.indexOfScalar(u8, lemma, '-')) |dash|
                (if (dash > 0) lemma[0..dash] else lemma)
            else
                lemma;
        }
    } else {
        // IPADIC: col[6] = 原形 (base form).
        if (col_count > 6 and isUsableField(cols[6])) {
            base = cols[6];
        }
    }
    return .{ .pos = pos, .base_form = base };
}

fn isUsableField(s: []const u8) bool {
    return s.len != 0 and !std.mem.eql(u8, s, "*") and std.unicode.utf8ValidateSlice(s);
}

/// Matches 1- to 4-level hierarchical POS prefix patterns (e.g. `"助詞"`, `"名詞-非自立"`,
/// `"名詞-非自立-一般"`, `"名詞-固有名詞-地域-一般"`).
fn matchesPosList(pos: [4][]const u8, list: []const []const u8) bool {
    for (list) |pat| {
        if (pat.len == 0) continue;
        var rest = pat;
        var level: usize = 0;
        var matched = true;
        while (level < 4) : (level += 1) {
            const seg = pos[level];
            if (seg.len == 0 or std.mem.eql(u8, seg, "*")) {
                matched = false;
                break;
            }
            if (!std.mem.startsWith(u8, rest, seg)) {
                matched = false;
                break;
            }
            rest = rest[seg.len..];
            if (rest.len == 0) break;
            if (rest[0] != '-') {
                matched = false;
                break;
            }
            rest = rest[1..];
            if (rest.len == 0) {
                matched = false;
                break;
            }
        }
        if (matched and rest.len == 0) return true;
    }
    return false;
}

fn isOnlyWhitespace(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const clen = std.unicode.utf8ByteSequenceLength(s[i]) catch return false;
        if (i + clen > s.len) return false;
        const cp = std.unicode.utf8Decode(s[i .. i + clen]) catch return false;
        if (!(cp == ' ' or cp == '\t' or cp == '\n' or cp == '\r' or cp == 0x3000)) return false;
        i += clen;
    }
    return true;
}

fn isOnlyPunctuationOrSpace(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const clen = std.unicode.utf8ByteSequenceLength(s[i]) catch return false;
        if (i + clen > s.len) return false;
        const cp = std.unicode.utf8Decode(s[i .. i + clen]) catch return false;
        const is_punct = switch (cp) {
            ' ', '\t', '\n', '\r', 0x3000 => true,
            '!'...'/', ':'...'@', '['...'`', '{'...'~' => true,
            0x2000...0x206F, 0x3001...0x303F, 0x30FB, 0xFF01...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65 => true,
            else => false,
        };
        if (!is_punct) return false;
        i += clen;
    }
    return true;
}

const Emitted = struct {
    text: []const u8,
    increment: u32,
    start: u32,
    end: u32,
    exact: bool,
};

const Stream = struct {
    terms: []const Emitted,
    ending: analysis.EndState,
    cursor: usize = 0,

    fn create(model: *const candidates.Model, options: *const Options, arena: A, input: []const u8) analysis.AnalysisError!analysis.TokenStream {
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        if (input.len > std.math.maxInt(u32)) return error.NormalizationTooLarge;

        var decoder = one_best.Worker.init(arena);
        const decoded = decoder.analyze(model, input) catch |err| return mapError(err);

        var list: std.ArrayList(Emitted) = .empty;
        try list.ensureTotalCapacity(arena, decoded.tokens.len);

        var gap: u32 = 0;
        var max_bytes: usize = 0;

        for (decoded.tokens) |tok| {
            const span = tok.span;
            if (span.start > span.end or span.end > input.len) return error.ExternalAnalyzerFailure;
            const surface = input[span.start..span.end];
            if (surface.len == 0) continue;

            const feat = parseFeature(arena, tok.entry.feature, options.format) catch |err| return mapError(err);

            // Pure whitespace / SP tokens are separators, not lexical position gaps.
            if (isOnlyWhitespace(surface) or std.mem.eql(u8, feat.pos[0], "SP") or std.mem.eql(u8, feat.pos[0], "空白")) {
                continue;
            }

            // Punctuation discard (no lexical gap for punctuation symbols).
            // Discard IPADIC/UniDic symbol-POS tokens too unless explicitly retained by `pos_keep`.
            const is_symbol_pos = std.mem.eql(u8, feat.pos[0], "記号") or std.mem.eql(u8, feat.pos[0], "補助記号");
            const keep_symbol = is_symbol_pos and if (options.pos_keep) |keep| matchesPosList(feat.pos, keep) else false;
            if (options.discard_punctuation and !keep_symbol and (isOnlyPunctuationOrSpace(surface) or is_symbol_pos)) {
                continue;
            }

            // POS keep / stop filters preserve Lucene position gaps!
            const allowed = if (options.pos_keep) |keep|
                matchesPosList(feat.pos, keep)
            else
                true;
            const stopped = matchesPosList(feat.pos, options.pos_stop);
            if (!allowed or stopped) {
                gap = std.math.add(u32, gap, 1) catch return error.TooManyPositions;
                continue;
            }

            const text: []const u8 = if (options.use_base_form)
                (feat.base_form orelse surface)
            else
                surface;
            if (text.len == 0) continue;
            max_bytes = @max(max_bytes, text.len);
            const inc = std.math.add(u32, 1, gap) catch return error.TooManyPositions;
            gap = 0;
            try list.append(arena, .{
                .text = text,
                .increment = inc,
                .start = @intCast(span.start),
                .end = @intCast(span.end),
                .exact = std.mem.eql(u8, text, surface),
            });
        }

        const self = try arena.create(Stream);
        self.* = .{
            .terms = list.items,
            .ending = .{ .offset = @intCast(input.len), .increment = gap },
        };
        return .{
            .ctx = self,
            .nextFn = next,
            .endFn = end,
            .final_offset = @intCast(input.len),
            .max_token_bytes = max_bytes,
        };
    }

    fn next(ctx: *anyopaque, stream: *analysis.TokenStream) bool {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        if (self.cursor == self.terms.len) return false;
        const item = self.terms[self.cursor];
        self.cursor += 1;
        stream.token = .{
            .text = item.text,
            .increment = item.increment,
            .position_length = 1,
            .start = item.start,
            .end = item.end,
            .exact_byte_offsets = item.exact,
        };
        return true;
    }

    fn end(ctx: *anyopaque) analysis.StreamEndError!analysis.EndState {
        const self: *const Stream = @ptrCast(@alignCast(ctx));
        return self.ending;
    }
};

fn mapError(err: anyerror) analysis.AnalysisError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidUtf8 => error.InvalidUtf8,
        else => error.ExternalAnalyzerFailure,
    };
}

test "LANG-1 Japanese MeCab IPADIC and UniDic lemmatization, POS gaps, offsets, highlighting, and OOM safety" {
    const a = std.testing.allocator;
    const fixtures = @import("../testing/korean.zig");
    const binary = @import("../../vendor/mecab_ko/src/tests/candidate_test_support.zig");
    const allocations = @import("../testing/allocations.zig");
    const test_index = @import("../testing/index.zig");
    const zs = @import("../root.zig");

    // 1. Build a real binary MeCab IPADIC dictionary (9 columns: pos1,pos2,pos3,pos4,cType,cForm,base,read,pron)
    const ipadic_sys = try fixtures.dictionary(a, 0, &.{
        .{ .text = "東京", .feature = "名詞,固有名詞,地域,一般,*,*,東京,トウキョウ,トーキョー", .cost = -1000 },
        .{ .text = "で", .feature = "助詞,格助詞,一般,*,*,*,で,デ,デ", .cost = -500 },
        .{ .text = "寿司", .feature = "名詞,一般,*,*,*,*,寿司,スシ,スシ", .cost = -1000 },
        .{ .text = "を", .feature = "助詞,格助詞,一般,*,*,*,を,ヲ,ヲ", .cost = -500 },
        .{ .text = "食べ", .feature = "動詞,自立,*,*,一段,連用形,食べる,タベ,タベ", .cost = -1000 },
        .{ .text = "た", .feature = "助動詞,*,*,*,特殊・タ,基本形,た,タ,タ", .cost = -500 },
    });
    defer a.free(ipadic_sys);
    const unk = try fixtures.dictionary(a, 2, &.{
        .{ .text = "DEFAULT", .feature = "名詞,一般,*,*,*,*,*,*,*", .cost = 10000 },
        .{ .text = "SPACE", .feature = "空白,*,*,*,*,*,*,*,*", .cost = 10000 },
        .{ .text = "ALPHA", .feature = "名詞,固有名詞,*,*,*,*,*,*,*", .cost = 10000 },
        .{ .text = "BETA", .feature = "記号,一般,*,*,*,*,*,*,*", .cost = 10000 },
    });
    defer a.free(unk);
    const chars = try binary.chars(a);
    defer a.free(chars);
    const matrix = binary.matrix();

    const ipadic_imgs = Images{ .system = ipadic_sys, .unknown = unk, .characters = chars, .matrix = &matrix };
    var ja_ipadic = try Handle.init(a, ipadic_imgs, .{ .format = .ipadic });
    defer ja_ipadic.deinit();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    // "東京で寿司を食べた" -> 東京 (inc=1, 0..6, exact=true), [で skipped -> gap+1], 寿司 (inc=2, 9..15, exact=true),
    //                       [を skipped -> gap+1], 食べる (lemmatized from 食べ!, inc=2, 18..24, exact=false),
    //                       [た skipped -> EndState.increment=1, offset=27]!
    const sample = "東京で寿司を食べた";
    var s1 = try ja_ipadic.provider().factory.create(arena.allocator(), sample, null);
    var s2 = try ja_ipadic.provider().factory.create(arena.allocator(), "寿司", null); // independent concurrent stream!

    try std.testing.expect(s1.next());
    try std.testing.expectEqualStrings("東京", s1.token.text);
    try std.testing.expectEqual(@as(u32, 1), s1.token.increment);
    try std.testing.expectEqual(@as(u32, 0), s1.token.start);
    try std.testing.expectEqual(@as(u32, 6), s1.token.end);
    try std.testing.expect(s1.token.exact_byte_offsets);

    try std.testing.expect(s1.next());
    try std.testing.expectEqualStrings("寿司", s1.token.text);
    try std.testing.expectEqual(@as(u32, 2), s1.token.increment);
    try std.testing.expectEqual(@as(u32, 9), s1.token.start);
    try std.testing.expectEqual(@as(u32, 15), s1.token.end);

    try std.testing.expect(s1.next());
    try std.testing.expectEqualStrings("食べる", s1.token.text);
    try std.testing.expectEqual(@as(u32, 2), s1.token.increment);
    try std.testing.expectEqual(@as(u32, 18), s1.token.start);
    try std.testing.expectEqual(@as(u32, 24), s1.token.end);
    try std.testing.expect(!s1.token.exact_byte_offsets);

    try std.testing.expect(!s1.next());
    const end1 = try s1.end();
    try std.testing.expectEqual(@as(u32, @intCast(sample.len)), end1.offset);
    try std.testing.expectEqual(@as(u32, 1), end1.increment);

    try std.testing.expect(s2.next());
    try std.testing.expectEqualStrings("寿司", s2.token.text);
    try std.testing.expect(!s2.next());

    // 2. Verify 3/4-level hierarchical POS matching, actual max_token_bytes (< input.len),
    //    and real binary MeCab UniDic dictionary (17 columns; col[10]=orthBase, col[7]=lemma)
    try std.testing.expect(s1.max_token_bytes < sample.len);
    try std.testing.expect(matchesPosList(.{ "名詞", "非自立", "一般", "*" }, &.{"名詞-非自立-一般"}));
    try std.testing.expect(!matchesPosList(.{ "名詞", "非自立", "助動詞語幹", "*" }, &.{"名詞-非自立-一般"}));
    const unidic_sys = try fixtures.dictionary(a, 0, &.{
        .{ .text = "走っ", .feature = "動詞,一般,*,*,五段-ラ行,連用形-促音便,ハシル,走る,走っ,ハシッ,走る,ハシル,和,*,*,*,*", .cost = -1000 },
        .{ .text = "て", .feature = "助詞,接続助詞,*,*,*,*,テ,て,て,テ,て,テ,和,*,*,*,*", .cost = -500 },
    });
    defer a.free(unidic_sys);
    const unidic_imgs = Images{ .system = unidic_sys, .unknown = unk, .characters = chars, .matrix = &matrix };
    var ja_unidic = try Handle.init(a, unidic_imgs, .{ .format = .auto });
    defer ja_unidic.deinit();

    var su = try ja_unidic.provider().factory.create(arena.allocator(), "走って", null);
    try std.testing.expect(su.next());
    try std.testing.expectEqualStrings("走る", su.token.text);
    try std.testing.expect(!su.token.exact_byte_offsets);
    try std.testing.expect(!su.next());
    try std.testing.expectEqual(@as(u32, 1), (try su.end()).increment);

    // 3. Full IndexWriter + IndexReader + Highlighting E2E behind ProviderGuard!
    var loc = try test_index.Index.init();
    defer loc.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try schema.registerProvider(ja_ipadic.provider());
    try schema.registerAnalyzer(.{ .name = "ja", .chain = ja_ipadic.chain() });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "ja", .offsets = true });
    var writer = try zs.IndexWriter.create(a, std.testing.io, loc.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = sample }} });
    try writer.commit();

    var reader = try zs.IndexReader.openWithProviders(a, std.testing.io, loc.path(), &.{ja_ipadic.provider()});
    defer reader.deinit();
    // Searching for dictionary base form "食べる" matches inflected document "食べた" and highlights exact surface bytes 18..24!
    const q = try zs.query_parser.parse(arena.allocator(), &reader.schema, "body:食べる");
    try std.testing.expectEqual(@as(u64, 1), try reader.count(arena.allocator(), q));
    var hl = try reader.highlight(a, q, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer hl.deinit();
    try std.testing.expectEqual(@as(u32, 18), hl.ranges[0].start);
    try std.testing.expectEqual(@as(u32, 24), hl.ranges[0].end);

    // 4. OOM sweep verifying zero leaks on every allocation failure path!
    const Trial = struct {
        fn run(alloc: A, imgs: Images) !void {
            var h = try Handle.init(alloc, imgs, .{});
            defer h.deinit();
            var sc = std.heap.ArenaAllocator.init(alloc);
            defer sc.deinit();
            var st = try h.provider().factory.create(sc.allocator(), "東京で寿司を食べた", null);
            while (st.next()) {}
            _ = try st.end();
        }
    };
    try allocations.checkAllFailures(a, Trial.run, .{ipadic_imgs});
}

test "ZS-363 Japanese MeCab discards middle dot and general punctuation without position gaps" {
    const a = std.testing.allocator;
    const fixtures = @import("../testing/korean.zig");
    const binary = @import("../../vendor/mecab_ko/src/tests/candidate_test_support.zig");
    const sys = try fixtures.dictionary(a, 0, &.{
        .{ .text = "東京", .feature = "名詞,固有名詞,地域,一般,*,*,東京,トウキョウ,トーキョー", .cost = -1000 },
        .{ .text = "大阪", .feature = "名詞,固有名詞,地域,一般,*,*,大阪,オオサカ,オーサカ", .cost = -1000 },
        .{ .text = "・", .feature = "記号,一般,*,*,*,*,・,・,・", .cost = -500 },
        .{ .text = "…", .feature = "記号,一般,*,*,*,*,…,…,…", .cost = -500 },
    });
    defer a.free(sys);
    const unk = try fixtures.dictionary(a, 2, &.{
        .{ .text = "DEFAULT", .feature = "名詞,一般,*,*,*,*,*,*,*", .cost = 10000 },
        .{ .text = "SPACE", .feature = "空白,*,*,*,*,*,*,*,*", .cost = 10000 },
        .{ .text = "ALPHA", .feature = "名詞,固有名詞,*,*,*,*,*,*,*", .cost = 10000 },
        .{ .text = "BETA", .feature = "記号,一般,*,*,*,*,*,*,*", .cost = 10000 },
    });
    defer a.free(unk);
    const chars = try binary.chars(a);
    defer a.free(chars);
    const matrix = binary.matrix();
    var ja = try Handle.init(a, .{ .system = sys, .unknown = unk, .characters = chars, .matrix = &matrix }, .{ .format = .ipadic });
    defer ja.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_][]const u8{ "東京・大阪", "東京…大阪" }) |sample| {
        var st = try ja.provider().factory.create(arena.allocator(), sample, null);
        try std.testing.expect(st.next());
        try std.testing.expectEqualStrings("東京", st.token.text);
        try std.testing.expectEqual(@as(u32, 1), st.token.increment);
        try std.testing.expect(st.next());
        try std.testing.expectEqualStrings("大阪", st.token.text);
        try std.testing.expectEqual(@as(u32, 1), st.token.increment);
        try std.testing.expect(!st.next());
        try std.testing.expectEqual(@as(u32, 0), (try st.end()).increment);
    }
}
