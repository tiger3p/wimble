//! Pure-Zig Snowball stemmers (English Porter2, German, French, Spanish) and
//! standard stop-word lists (`ZS-272` / `[LANG-1]`, 100% pure Zig, 0 C deps).
//!
//! All filters follow Lucene `TokenStream` invariants:
//! - Pre-allocate reusable scratch once in `createLang()` so `next()` performs
//!   ZERO heap/arena allocations and cannot fail with `error.OutOfMemory`.
//! - Preserve `increment`, `position_length`, `start`, and `end` byte offsets.
//! - Set `exact_byte_offsets = false` whenever stemming modifies token text.
//! - Propagate `endFn` (`EndState`) cleanly across filter chains.
const std = @import("std");
const Allocator = std.mem.Allocator;
const analysis = @import("analyzer.zig");

pub const Language = enum {
    english,
    german,
    french,
    spanish,
};

pub const english_stop_words = [_][]const u8{
    "a",     "an",    "and",   "are",  "as",   "at",   "be",   "but",
    "by",    "for",   "if",    "in",   "into", "is",   "it",   "no",
    "not",   "of",    "on",    "or",   "such", "that", "the",  "their",
    "then",  "there", "these", "they", "this", "to",   "was",  "will",
    "with",
};

pub const german_stop_words = [_][]const u8{
    "aber",  "alle",  "als",   "also", "am",    "an",    "auch",  "auf",
    "aus",   "bei",   "bin",   "bis",  "bist",  "da",    "damit", "dann",
    "das",   "dass",  "dem",   "den",  "der",   "des",   "die",   "dies",
    "diese", "doch",  "du",    "ein",  "eine",  "einem", "einen", "einer",
    "er",    "es",    "für",   "hat",  "ich",   "ihr",   "im",    "in",
    "ist",   "mit",   "nach",  "nicht","noch",  "nur",   "oder",  "sehr",
    "sein",  "sich",  "sie",   "sind", "so",    "über",  "um",    "und",
    "uns",   "unter", "vom",   "von",  "vor",   "war",   "was",   "wenn",
    "wie",   "wir",   "wird",  "zu",   "zum",   "zur",
};

pub const french_stop_words = [_][]const u8{
    "au",    "aux",   "avec",  "ce",    "ces",   "dans",  "de",    "des",
    "du",    "elle",  "en",    "et",    "eux",   "il",    "ils",   "je",
    "la",    "le",    "les",   "leur",  "lui",   "ma",    "mais",  "me",
    "même",  "mes",   "moi",   "mon",   "ne",    "nos",   "notre", "nous",
    "on",    "ou",    "par",   "pas",   "pour",  "qu",    "que",   "qui",
    "sa",    "se",    "ses",   "son",   "sur",   "ta",    "te",    "tes",
    "toi",   "ton",   "tu",    "un",    "une",   "vos",   "votre", "vous",
    "c",     "d",     "j",     "l",     "à",     "m",     "n",     "s",
    "t",     "y",     "été",   "étée",  "étées", "étés",  "est",   "sont",
};

pub const spanish_stop_words = [_][]const u8{
    "a",      "al",    "algo",    "algunas", "algunos", "ante",  "antes",  "como",
    "con",    "contra","cual",    "cuando",  "de",      "del",   "desde",  "donde",
    "durante","e",     "el",      "ella",    "ellas",   "ellos", "en",     "entre",
    "era",    "es",    "esa",     "esas",    "ese",     "eso",   "esos",   "esta",
    "estas",  "este",  "esto",    "estos",   "fue",     "ha",    "han",    "hasta",
    "hay",    "la",    "las",     "le",      "les",     "lo",    "los",    "más",
    "me",     "mi",    "mis",     "mucho",   "muy",     "nada",  "ni",     "no",
    "nos",    "o",     "otra",    "otras",   "otro",    "otros", "para",   "pero",
    "poco",   "por",   "porque",  "que",     "quien",   "se",    "sea",    "ser",
    "si",     "sin",   "sobre",   "son",     "su",      "sus",   "también","te",
    "tiene",  "todo",  "todos",   "tu",      "tus",     "un",    "una",    "uno",
    "unos",   "y",     "ya",      "yo",
};

pub fn stopWords(lang: Language) []const []const u8 {
    return switch (lang) {
        .english => &english_stop_words,
        .german => &german_stop_words,
        .french => &french_stop_words,
        .spanish => &spanish_stop_words,
    };
}

/// Reusable fixed-capacity scratch buffers so stemming never allocates in `next()`.
pub const Scratch = struct {
    out: []u8,
    cps: []u21 = &.{},
};

/// Streaming Snowball stemmer `TokenFilter` with zero allocations inside `next()`.
pub const SnowballFilter = struct {
    source: analysis.TokenStream,
    lang: Language,
    scratch: Scratch,

    pub fn factoryFor(comptime lang: Language) analysis.StreamFactory {
        const Holder = struct {
            fn create(_: ?*anyopaque, arena: Allocator, _: []const u8, source: ?analysis.TokenStream) analysis.AnalysisError!analysis.TokenStream {
                return createLang(lang, arena, source.?);
            }
        };
        return .{ .createFn = Holder.create };
    }

    pub fn createLang(lang: Language, arena: Allocator, source: analysis.TokenStream) analysis.AnalysisError!analysis.TokenStream {
        const cap = @max(source.max_token_bytes, 256);
        if (cap > 16 * 1024 * 1024) return error.NormalizationTooLarge;
        const self = try arena.create(SnowballFilter);
        errdefer arena.destroy(self);
        const out_buf = try arena.alloc(u8, cap + 8);
        errdefer arena.free(out_buf);
        const cps_buf: []u21 = if (lang == .english)
            &.{}
        else
            try arena.alloc(u21, cap + 8);
        self.* = .{
            .source = source,
            .lang = lang,
            .scratch = .{ .out = out_buf, .cps = cps_buf },
        };
        return .{
            .ctx = self,
            .nextFn = next,
            .endFn = end,
            .final_offset = source.final_offset,
            .max_token_bytes = cap,
            .unicode_lowercased = source.unicode_lowercased,
        };
    }

    fn next(ctx: *anyopaque, stream: *analysis.TokenStream) bool {
        const self: *SnowballFilter = @ptrCast(@alignCast(ctx));
        if (!self.source.next()) return false;
        var tok = self.source.token;
        const stemmed = stemIntoScratch(self.lang, self.scratch, tok.text);
        if (!std.mem.eql(u8, stemmed, tok.text)) {
            tok.exact_byte_offsets = false;
            tok.text = stemmed;
        }
        stream.token = tok;
        return true;
    }

    fn end(ctx: *anyopaque) analysis.StreamEndError!analysis.EndState {
        const self: *SnowballFilter = @ptrCast(@alignCast(ctx));
        return self.source.end() catch |err| switch (err) {
            error.StreamNotExhausted => unreachable,
            error.TooManyPositions => error.TooManyPositions,
            error.ExternalAnalyzerFailure => error.ExternalAnalyzerFailure,
            error.UnsupportedTokenGraph => error.UnsupportedTokenGraph,
        };
    }
};

/// Zero-allocation stemming into caller-provided `Scratch`. Returns either a slice of
/// `scratch.out` or borrowed `word` if untouched (or if `word` exceeds scratch capacity).
pub fn stemIntoScratch(lang: Language, scratch: Scratch, word: []const u8) []const u8 {
    if (word.len == 0 or scratch.out.len < 8 or word.len > scratch.out.len - 8) return word;
    const res = switch (lang) {
        .english => stemEnglishPorter2(scratch.out, word),
        .german => if (scratch.cps.len < word.len + 4) word else stemGerman(scratch.out, scratch.cps, word),
        .french => if (scratch.cps.len < word.len + 4) word else stemFrench(scratch.out, scratch.cps, word),
        .spanish => if (scratch.cps.len < word.len + 4) word else stemSpanish(scratch.out, scratch.cps, word),
    };
    return if (res.len == 0) word else res;
}

/// Allocate and return the stemmed form of `word`.
pub fn stemAlloc(lang: Language, a: Allocator, word: []const u8) Allocator.Error![]u8 {
    const out_buf = try a.alloc(u8, word.len + 8);
    defer a.free(out_buf);
    const cps_buf: []u21 = if (lang == .english) &.{} else try a.alloc(u21, word.len + 8);
    defer if (cps_buf.len != 0) a.free(cps_buf);
    const res = stemIntoScratch(lang, .{ .out = out_buf, .cps = cps_buf }, word);
    return a.dupe(u8, res);
}

// ===========================================================================
// 1. Canonical Snowball English (Porter2) Stemmer (Zero-Allocation)
// ===========================================================================

fn isAsciiAlphaOrApos(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '\'';
}

fn isEnglishVowel(b: u8) bool {
    return switch (b) {
        'a', 'e', 'i', 'o', 'u', 'y' => true,
        else => false,
    };
}

fn isDouble(s: []const u8) bool {
    if (s.len < 2) return false;
    const a = s[s.len - 2];
    const b = s[s.len - 1];
    if (a != b) return false;
    return switch (a) {
        'b', 'd', 'f', 'g', 'm', 'n', 'p', 'r', 't' => true,
        else => false,
    };
}

fn isLiEnding(b: u8) bool {
    return switch (b) {
        'c', 'd', 'e', 'g', 'h', 'k', 'm', 'n', 'r', 't' => true,
        else => false,
    };
}

fn endsShortSyllable(s: []const u8) bool {
    if (s.len == 2) return isEnglishVowel(s[0]) and !isEnglishVowel(s[1]);
    if (s.len >= 3) {
        const c1 = s[s.len - 3];
        const v = s[s.len - 2];
        const c2 = s[s.len - 1];
        return !isEnglishVowel(c1) and isEnglishVowel(v) and !isEnglishVowel(c2) and c2 != 'w' and c2 != 'x' and c2 != 'Y';
    }
    return false;
}

fn isShortWord(s: []const u8, r1: usize) bool {
    return r1 >= s.len and endsShortSyllable(s);
}

fn hasEnglishVowel(s: []const u8) bool {
    for (s) |b| if (isEnglishVowel(b)) return true;
    return false;
}

fn englishR1(s: []const u8) usize {
    for ([_][]const u8{ "gener", "commun", "arsen" }) |pref| {
        if (std.mem.startsWith(u8, s, pref)) return pref.len;
    }
    var i: usize = 0;
    while (i < s.len and !isEnglishVowel(s[i])) : (i += 1) {}
    while (i < s.len and isEnglishVowel(s[i])) : (i += 1) {}
    return if (i < s.len) i + 1 else s.len;
}

fn englishR2(s: []const u8, r1: usize) usize {
    var i = r1;
    while (i < s.len and !isEnglishVowel(s[i])) : (i += 1) {}
    while (i < s.len and isEnglishVowel(s[i])) : (i += 1) {}
    return if (i < s.len) i + 1 else s.len;
}

fn replaceBytes(buf: []u8, len: *usize, suffix_len: usize, repl: []const u8) void {
    const base = len.* - suffix_len;
    @memcpy(buf[base .. base + repl.len], repl);
    len.* = base + repl.len;
}

fn stemEnglishPorter2(out: []u8, raw: []const u8) []const u8 {
    for (raw) |b| {
        if (!isAsciiAlphaOrApos(b)) return raw;
    }
    var len: usize = raw.len;
    for (raw, 0..) |b, i| out[i] = std.ascii.toLower(b);
    if (len <= 2) return out[0..len];

    // Porter2 special words (exact exception table).
    const special = [_]struct { k: []const u8, v: []const u8 }{
        .{ .k = "skis", .v = "ski" },       .{ .k = "skies", .v = "sky" },
        .{ .k = "dying", .v = "die" },      .{ .k = "lying", .v = "lie" },
        .{ .k = "tying", .v = "tie" },      .{ .k = "idly", .v = "idl" },
        .{ .k = "gently", .v = "gentl" },   .{ .k = "ugly", .v = "ugli" },
        .{ .k = "early", .v = "earli" },    .{ .k = "only", .v = "onli" },
        .{ .k = "singly", .v = "singl" },   .{ .k = "sky", .v = "sky" },
        .{ .k = "news", .v = "news" },      .{ .k = "howe", .v = "howe" },
        .{ .k = "atlas", .v = "atlas" },    .{ .k = "cosmos", .v = "cosmos" },
        .{ .k = "bias", .v = "bias" },      .{ .k = "andes", .v = "andes" },
    };
    for (special) |sp| {
        if (std.mem.eql(u8, out[0..len], sp.k)) {
            @memcpy(out[0..sp.v.len], sp.v);
            return out[0..sp.v.len];
        }
    }

    // Strip leading apostrophe if present.
    if (len > 0 and out[0] == '\'') {
        std.mem.copyForwards(u8, out[0 .. len - 1], out[1..len]);
        len -= 1;
        if (len <= 2) return out[0..len];
    }

    // Mark consonantal `y` as `Y` (initial or following a vowel).
    if (out[0] == 'y') out[0] = 'Y';
    for (1..len) |i| {
        if (out[i] == 'y' and isEnglishVowel(out[i - 1])) out[i] = 'Y';
    }

    const r1 = englishR1(out[0..len]);
    const r2 = englishR2(out[0..len], r1);

    // Step 0: strip `'s'`, `'s`, `'`
    if (std.mem.endsWith(u8, out[0..len], "'s'")) {
        len -= 3;
    } else if (std.mem.endsWith(u8, out[0..len], "'s")) {
        len -= 2;
    } else if (std.mem.endsWith(u8, out[0..len], "'")) {
        len -= 1;
    }
    if (len == 0) {
        for (raw, 0..) |b, i| out[i] = std.ascii.toLower(b);
        return out[0..raw.len];
    }
    if (len <= 2) {
        for (out[0..len]) |*b| if (b.* == 'Y') {
            b.* = 'y';
        };
        return out[0..len];
    }

    // Step 1a
    if (std.mem.endsWith(u8, out[0..len], "sses")) {
        len -= 2;
    } else if (std.mem.endsWith(u8, out[0..len], "ied") or std.mem.endsWith(u8, out[0..len], "ies")) {
        if (len > 4) len -= 2 else len -= 1;
    } else if (std.mem.endsWith(u8, out[0..len], "us") or std.mem.endsWith(u8, out[0..len], "ss")) {
        // leave untouched
    } else if (len > 2 and out[len - 1] == 's') {
        if (hasEnglishVowel(out[0 .. len - 2])) len -= 1;
    }

    // Post-Step-1a invariants
    for ([_][]const u8{ "inning", "outing", "canning", "herring", "earring", "proceed", "exceed", "succeed" }) |inv| {
        if (std.mem.eql(u8, out[0..len], inv)) {
            for (out[0..len]) |*b| if (b.* == 'Y') {
                b.* = 'y';
            };
            return out[0..len];
        }
    }

    // Step 1b
    if (std.mem.endsWith(u8, out[0..len], "eedly")) {
        if (len - 5 >= r1) len -= 3;
    } else if (std.mem.endsWith(u8, out[0..len], "eed")) {
        if (len - 3 >= r1) len -= 1;
    } else {
        const s1b_len: usize = if (std.mem.endsWith(u8, out[0..len], "ingly"))
            5
        else if (std.mem.endsWith(u8, out[0..len], "edly"))
            4
        else if (std.mem.endsWith(u8, out[0..len], "ing"))
            3
        else if (std.mem.endsWith(u8, out[0..len], "ed"))
            2
        else
            0;
        if (s1b_len != 0 and hasEnglishVowel(out[0 .. len - s1b_len])) {
            len -= s1b_len;
            if (std.mem.endsWith(u8, out[0..len], "at") or std.mem.endsWith(u8, out[0..len], "bl") or std.mem.endsWith(u8, out[0..len], "iz")) {
                out[len] = 'e';
                len += 1;
            } else if (isDouble(out[0..len])) {
                len -= 1;
            } else if (isShortWord(out[0..len], r1)) {
                out[len] = 'e';
                len += 1;
            }
        }
    }

    // Step 1c: replace suffix y/Y by i if preceded by a non-vowel which is not the first letter
    if (len > 2) {
        const last = out[len - 1];
        if ((last == 'y' or last == 'Y') and !isEnglishVowel(out[len - 2])) {
            out[len - 1] = 'i';
        }
    }

    // Step 2 (longest matching suffix)
    const step2_rules = [_]struct { suf: []const u8, rep: []const u8 }{
        .{ .suf = "ational", .rep = "ate" },
        .{ .suf = "tional", .rep = "tion" },
        .{ .suf = "enci", .rep = "ence" },
        .{ .suf = "anci", .rep = "ance" },
        .{ .suf = "abli", .rep = "able" },
        .{ .suf = "entli", .rep = "ent" },
        .{ .suf = "izer", .rep = "ize" },
        .{ .suf = "ization", .rep = "ize" },
        .{ .suf = "ation", .rep = "ate" },
        .{ .suf = "ator", .rep = "ate" },
        .{ .suf = "alism", .rep = "al" },
        .{ .suf = "aliti", .rep = "al" },
        .{ .suf = "alli", .rep = "al" },
        .{ .suf = "fulness", .rep = "ful" },
        .{ .suf = "ousli", .rep = "ous" },
        .{ .suf = "ousness", .rep = "ous" },
        .{ .suf = "iveness", .rep = "ive" },
        .{ .suf = "iviti", .rep = "ive" },
        .{ .suf = "biliti", .rep = "ble" },
        .{ .suf = "bli", .rep = "ble" },
        .{ .suf = "fulli", .rep = "ful" },
        .{ .suf = "lessli", .rep = "less" },
    };
    {
        var best_len: usize = 0;
        var best_rep: []const u8 = "";
        var matched_ogi = false;
        var matched_li = false;
        for (step2_rules) |rule| {
            if (rule.suf.len > best_len and std.mem.endsWith(u8, out[0..len], rule.suf)) {
                best_len = rule.suf.len;
                best_rep = rule.rep;
                matched_ogi = false;
                matched_li = false;
            }
        }
        if (3 > best_len and std.mem.endsWith(u8, out[0..len], "ogi")) {
            best_len = 3;
            matched_ogi = true;
            matched_li = false;
        }
        if (2 > best_len and std.mem.endsWith(u8, out[0..len], "li")) {
            best_len = 2;
            matched_li = true;
            matched_ogi = false;
        }
        if (best_len != 0 and len - best_len >= r1) {
            if (matched_ogi) {
                if (len > 3 and out[len - 4] == 'l') len -= 1;
            } else if (matched_li) {
                if (len > 2 and isLiEnding(out[len - 3])) len -= 2;
            } else {
                replaceBytes(out, &len, best_len, best_rep);
            }
        }
    }

    // Step 3 (longest matching suffix)
    const step3_rules = [_]struct { suf: []const u8, rep: []const u8, need_r2: bool }{
        .{ .suf = "ational", .rep = "ate", .need_r2 = false },
        .{ .suf = "tional", .rep = "tion", .need_r2 = false },
        .{ .suf = "alize", .rep = "al", .need_r2 = false },
        .{ .suf = "icate", .rep = "ic", .need_r2 = false },
        .{ .suf = "iciti", .rep = "ic", .need_r2 = false },
        .{ .suf = "ative", .rep = "", .need_r2 = true },
        .{ .suf = "ical", .rep = "ic", .need_r2 = false },
        .{ .suf = "ness", .rep = "", .need_r2 = false },
        .{ .suf = "ful", .rep = "", .need_r2 = false },
    };
    for (step3_rules) |rule| {
        if (std.mem.endsWith(u8, out[0..len], rule.suf)) {
            const stem_end = len - rule.suf.len;
            const req = if (rule.need_r2) r2 else r1;
            if (stem_end >= req) replaceBytes(out, &len, rule.suf.len, rule.rep);
            break;
        }
    }

    // Step 4 (longest suffix in R2)
    const step4_rules = [_][]const u8{
        "ement", "ance", "ence", "able", "ible", "ment",
        "ant",   "ent",  "ism",  "ate",  "iti",  "ous",
        "ive",   "ize",  "ion",  "al",   "er",   "ic",
    };
    for (step4_rules) |suf| {
        if (std.mem.endsWith(u8, out[0..len], suf)) {
            const stem_end = len - suf.len;
            if (stem_end >= r2) {
                if (std.mem.eql(u8, suf, "ion")) {
                    if (stem_end > 0 and (out[stem_end - 1] == 's' or out[stem_end - 1] == 't')) {
                        len = stem_end;
                    }
                } else {
                    len = stem_end;
                }
            }
            break;
        }
    }

    // Step 5
    if (len > 0 and out[len - 1] == 'e') {
        const stem = out[0 .. len - 1];
        if (stem.len >= r2 or (stem.len >= r1 and !endsShortSyllable(stem))) {
            len -= 1;
        }
    } else if (len > 1 and out[len - 1] == 'l' and len - 1 >= r2 and out[len - 2] == 'l') {
        len -= 1;
    }

    // Restore `Y -> y`
    for (out[0..len]) |*b| {
        if (b.* == 'Y') b.* = 'y';
    }
    return out[0..len];
}

// ===========================================================================
// 2. Zero-Allocation Unicode Codepoint Helpers (DE / FR / ES)
// ===========================================================================

fn encodeCodepoints(out: []u8, cps: []const u21) []const u8 {
    var pos: usize = 0;
    for (cps) |cp| {
        const n = std.unicode.utf8Encode(cp, out[pos..]) catch continue;
        pos += n;
    }
    return out[0..pos];
}

fn litToCodepoints(comptime lit: []const u8) [cpLen(lit)]u21 {
    comptime {
        var arr: [cpLen(lit)]u21 = undefined;
        var count: usize = 0;
        var idx: usize = 0;
        while (idx < lit.len) {
            const clen = std.unicode.utf8ByteSequenceLength(lit[idx]) catch unreachable;
            arr[count] = std.unicode.utf8Decode(lit[idx .. idx + clen]) catch unreachable;
            count += 1;
            idx += clen;
        }
        return arr;
    }
}

fn cpLen(comptime lit: []const u8) usize {
    return comptime blk: {
        var count: usize = 0;
        var idx: usize = 0;
        while (idx < lit.len) {
            const clen = std.unicode.utf8ByteSequenceLength(lit[idx]) catch unreachable;
            count += 1;
            idx += clen;
        }
        break :blk count;
    };
}

fn cpEndsWith(cps: []const u21, comptime lit: []const u8) bool {
    const target = comptime litToCodepoints(lit);
    if (cps.len < target.len) return false;
    return std.mem.eql(u21, cps[cps.len - target.len ..], &target);
}

fn cpReplaceSuffix(cps_buf: []u21, len: *usize, suffix_len: usize, comptime repl: []const u8) void {
    const target = comptime litToCodepoints(repl);
    const base = len.* - suffix_len;
    @memcpy(cps_buf[base .. base + target.len], &target);
    len.* = base + target.len;
}

fn findRegion(cps: []const u21, start: usize, comptime isVowelFn: fn (u21) bool) usize {
    var i = start;
    while (i < cps.len and !isVowelFn(cps[i])) : (i += 1) {}
    while (i < cps.len and isVowelFn(cps[i])) : (i += 1) {}
    return if (i < cps.len) i + 1 else cps.len;
}

// ===========================================================================
// 3. Canonical Snowball German Stemmer
// ===========================================================================

fn isGermanVowel(cp: u21) bool {
    return switch (cp) {
        'a', 'e', 'i', 'o', 'u', 'y', 'ä', 'ö', 'ü' => true,
        else => false,
    };
}

fn isGermanSEnding(cp: u21) bool {
    return switch (cp) {
        'b', 'd', 'f', 'g', 'h', 'k', 'l', 'm', 'n', 'r', 't' => true,
        else => false,
    };
}

fn isGermanStEnding(cp: u21) bool {
    return switch (cp) {
        'b', 'd', 'f', 'g', 'h', 'k', 'l', 'm', 'n', 't' => true,
        else => false,
    };
}

fn stemGerman(out: []u8, cps_buf: []u21, raw: []const u8) []const u8 {
    // Decode UTF-8 directly into `cps_buf`, expanding `ß`/`ẞ -> ss` and lowercasing.
    var len: usize = 0;
    var bi: usize = 0;
    while (bi < raw.len) {
        const clen = std.unicode.utf8ByteSequenceLength(raw[bi]) catch return raw;
        if (bi + clen > raw.len) return raw;
        const cp = std.unicode.utf8Decode(raw[bi .. bi + clen]) catch return raw;
        bi += clen;
        if (cp == 'ß' or cp == 0x1E9E) { // ß or uppercase ẞ
            cps_buf[len] = 's';
            cps_buf[len + 1] = 's';
            len += 2;
        } else {
            const lo: u21 = switch (cp) {
                'A'...'Z' => cp + ('a' - 'A'),
                'Ä' => 'ä',
                'Ö' => 'ö',
                'Ü' => 'ü',
                'a'...'z', 'ä', 'ö', 'ü' => cp,
                else => return raw,
            };
            cps_buf[len] = lo;
            len += 1;
        }
    }
    if (len == 0) return raw;

    if (len > 2) {
        // Mark `u` and `y` between vowels as `U` / `Y`.
        for (1..len - 1) |i| {
            if ((cps_buf[i] == 'u' or cps_buf[i] == 'y') and isGermanVowel(cps_buf[i - 1]) and isGermanVowel(cps_buf[i + 1])) {
                cps_buf[i] = if (cps_buf[i] == 'u') 'U' else 'Y';
            }
        }

        const raw_r1 = findRegion(cps_buf[0..len], 0, isGermanVowel);
        const r2 = findRegion(cps_buf[0..len], raw_r1, isGermanVowel);
        const r1 = if (raw_r1 < 3) @min(3, len) else raw_r1;

        // Step 1: longest match among (a) em/ern/er, (b) e/en/es (+ niss->nis), (c) s after s-ending.
        if (cpEndsWith(cps_buf[0..len], "ern")) {
            if (len - 3 >= r1) len -= 3;
        } else if (cpEndsWith(cps_buf[0..len], "em") or cpEndsWith(cps_buf[0..len], "er")) {
            if (len - 2 >= r1) len -= 2;
        } else if (cpEndsWith(cps_buf[0..len], "en") or cpEndsWith(cps_buf[0..len], "es")) {
            if (len - 2 >= r1) {
                len -= 2;
                if (cpEndsWith(cps_buf[0..len], "niss")) len -= 1;
            }
        } else if (cpEndsWith(cps_buf[0..len], "e")) {
            if (len - 1 >= r1) {
                len -= 1;
                if (cpEndsWith(cps_buf[0..len], "niss")) len -= 1;
            }
        } else if (cpEndsWith(cps_buf[0..len], "s")) {
            if (len - 1 >= r1 and len >= 2 and isGermanSEnding(cps_buf[len - 2])) len -= 1;
        }

        // Step 2: longest match among est, en, er, st (st after st-ending preceded by >= 3 chars).
        if (cpEndsWith(cps_buf[0..len], "est")) {
            if (len - 3 >= r1) len -= 3;
        } else if (cpEndsWith(cps_buf[0..len], "er") or cpEndsWith(cps_buf[0..len], "en")) {
            if (len - 2 >= r1) len -= 2;
        } else if (cpEndsWith(cps_buf[0..len], "st")) {
            if (len - 2 >= r1 and len >= 6 and isGermanStEnding(cps_buf[len - 3])) len -= 2;
        }

        // Step 3 (d-suffixes in R2, longest match).
        if (cpEndsWith(cps_buf[0..len], "isch")) {
            if (len - 4 >= r2 and !(len >= 5 and cps_buf[len - 5] == 'e')) len -= 4;
        } else if (cpEndsWith(cps_buf[0..len], "lich") or cpEndsWith(cps_buf[0..len], "heit")) {
            if (len - 4 >= r2) {
                len -= 4;
                if ((cpEndsWith(cps_buf[0..len], "er") or cpEndsWith(cps_buf[0..len], "en")) and len - 2 >= r1) len -= 2;
            }
        } else if (cpEndsWith(cps_buf[0..len], "keit")) {
            if (len - 4 >= r2) {
                len -= 4;
                if (cpEndsWith(cps_buf[0..len], "lich") and len - 4 >= r2) {
                    len -= 4;
                } else if (cpEndsWith(cps_buf[0..len], "ig") and len - 2 >= r2) {
                    len -= 2;
                }
            }
        } else if (cpEndsWith(cps_buf[0..len], "end") or cpEndsWith(cps_buf[0..len], "ung")) {
            if (len - 3 >= r2) {
                len -= 3;
                if (cpEndsWith(cps_buf[0..len], "ig") and len - 2 >= r2 and !(len >= 3 and cps_buf[len - 3] == 'e')) len -= 2;
            }
        } else if (cpEndsWith(cps_buf[0..len], "ig") or cpEndsWith(cps_buf[0..len], "ik")) {
            if (len - 2 >= r2 and !(len >= 3 and cps_buf[len - 3] == 'e')) len -= 2;
        }
    }

    // Final: always fold umlauts (`ä/ö/ü -> a/o/u`) and restore `U/Y -> u/y` even for short words.
    for (cps_buf[0..len]) |*cp| {
        cp.* = switch (cp.*) {
            'U' => 'u',
            'Y' => 'y',
            'ä' => 'a',
            'ö' => 'o',
            'ü' => 'u',
            else => cp.*,
        };
    }
    return encodeCodepoints(out, cps_buf[0..len]);
}

// ===========================================================================
// 4. Canonical Snowball French Stemmer (Steps 1, 2a, 2b, 3, 4, 5, 6)
// ===========================================================================

fn isFrenchVowel(cp: u21) bool {
    return switch (cp) {
        'a', 'e', 'i', 'o', 'u', 'y', 'â', 'à', 'ë', 'é', 'ê', 'è', 'ï', 'î', 'ô', 'û', 'ù' => true,
        else => false,
    };
}

fn isFrenchLetter(cp: u21) bool {
    return (cp >= 'a' and cp <= 'z') or isFrenchVowel(cp) or cp == 'ç';
}

fn frenchRV(cps: []const u21) usize {
    if (cps.len >= 3) {
        if ((cps[0] == 'p' and cps[1] == 'a' and cps[2] == 'r') or
            (cps[0] == 'c' and cps[1] == 'o' and cps[2] == 'l') or
            (cps[0] == 't' and cps[1] == 'a' and cps[2] == 'p')) return 3;
    }
    if (cps.len >= 2 and isFrenchVowel(cps[0]) and isFrenchVowel(cps[1])) {
        return @min(3, cps.len);
    }
    var i: usize = 1;
    while (i < cps.len and !isFrenchVowel(cps[i])) : (i += 1) {}
    return if (i < cps.len) i + 1 else cps.len;
}

const FrenchStep1Action = enum {
    del_r2,
    ic_r2_or_iqu,
    rep_log_r2,
    rep_u_r2,
    rep_ent_r2,
    ement_rv,
    ite_r2,
    if_ive_r2,
    eaux_to_eau,
    aux_to_al_r1,
    euse_r2_r1,
    issement_r1,
    amment_rv,
    emment_rv,
    ment_rv,
};

fn stemFrench(out: []u8, cps_buf: []u21, raw: []const u8) []const u8 {
    var len: usize = 0;
    var bi: usize = 0;
    while (bi < raw.len) {
        const clen = std.unicode.utf8ByteSequenceLength(raw[bi]) catch return raw;
        if (bi + clen > raw.len) return raw;
        const cp = std.unicode.utf8Decode(raw[bi .. bi + clen]) catch return raw;
        bi += clen;
        const lo: u21 = switch (cp) {
            'A'...'Z' => cp + ('a' - 'A'),
            'À' => 'à',
            'Â' => 'â',
            'É' => 'é',
            'È' => 'è',
            'Ê' => 'ê',
            'Ë' => 'ë',
            'Î' => 'î',
            'Ï' => 'ï',
            'Ô' => 'ô',
            'Ù' => 'ù',
            'Û' => 'û',
            'Ç' => 'ç',
            else => cp,
        };
        if (!isFrenchLetter(lo)) return raw;
        cps_buf[len] = lo;
        len += 1;
    }
    if (len <= 2) return encodeCodepoints(out, cps_buf[0..len]);

    // Mark consonantal u/i/y per Snowball French spec.
    for (0..len) |i| {
        if (cps_buf[i] == 'u' and i > 0 and cps_buf[i - 1] == 'q') {
            cps_buf[i] = 'U';
        } else if (i > 0 and i + 1 < len and isFrenchVowel(cps_buf[i - 1]) and isFrenchVowel(cps_buf[i + 1])) {
            if (cps_buf[i] == 'u') cps_buf[i] = 'U';
            if (cps_buf[i] == 'i') cps_buf[i] = 'I';
        } else if (cps_buf[i] == 'y' and ((i > 0 and isFrenchVowel(cps_buf[i - 1])) or (i + 1 < len and isFrenchVowel(cps_buf[i + 1])))) {
            cps_buf[i] = 'Y';
        }
    }

    const r1 = findRegion(cps_buf[0..len], 0, isFrenchVowel);
    const r2 = findRegion(cps_buf[0..len], r1, isFrenchVowel);
    const rv = frenchRV(cps_buf[0..len]);

    // Step 1: find LONGEST matching standard suffix.
    const step1_rules = [_]struct { suf: []const u8, act: FrenchStep1Action }{
        .{ .suf = "issements", .act = .issement_r1 },
        .{ .suf = "issement", .act = .issement_r1 },
        .{ .suf = "atrices", .act = .ic_r2_or_iqu },
        .{ .suf = "ateurs", .act = .ic_r2_or_iqu },
        .{ .suf = "ations", .act = .ic_r2_or_iqu },
        .{ .suf = "atrice", .act = .ic_r2_or_iqu },
        .{ .suf = "ateur", .act = .ic_r2_or_iqu },
        .{ .suf = "ation", .act = .ic_r2_or_iqu },
        .{ .suf = "logies", .act = .rep_log_r2 },
        .{ .suf = "logie", .act = .rep_log_r2 },
        .{ .suf = "usions", .act = .rep_u_r2 },
        .{ .suf = "utions", .act = .rep_u_r2 },
        .{ .suf = "usion", .act = .rep_u_r2 },
        .{ .suf = "ution", .act = .rep_u_r2 },
        .{ .suf = "ences", .act = .rep_ent_r2 },
        .{ .suf = "ence", .act = .rep_ent_r2 },
        .{ .suf = "ements", .act = .ement_rv },
        .{ .suf = "ement", .act = .ement_rv },
        .{ .suf = "amment", .act = .amment_rv },
        .{ .suf = "emment", .act = .emment_rv },
        .{ .suf = "ments", .act = .ment_rv },
        .{ .suf = "ment", .act = .ment_rv },
        .{ .suf = "ances", .act = .del_r2 },
        .{ .suf = "iqUes", .act = .del_r2 },
        .{ .suf = "ismes", .act = .del_r2 },
        .{ .suf = "ables", .act = .del_r2 },
        .{ .suf = "istes", .act = .del_r2 },
        .{ .suf = "ance", .act = .del_r2 },
        .{ .suf = "iqUe", .act = .del_r2 },
        .{ .suf = "isme", .act = .del_r2 },
        .{ .suf = "able", .act = .del_r2 },
        .{ .suf = "iste", .act = .del_r2 },
        .{ .suf = "euses", .act = .euse_r2_r1 },
        .{ .suf = "euse", .act = .euse_r2_r1 },
        .{ .suf = "ités", .act = .ite_r2 },
        .{ .suf = "ité", .act = .ite_r2 },
        .{ .suf = "ives", .act = .if_ive_r2 },
        .{ .suf = "ive", .act = .if_ive_r2 },
        .{ .suf = "ifs", .act = .if_ive_r2 },
        .{ .suf = "if", .act = .if_ive_r2 },
        .{ .suf = "eaux", .act = .eaux_to_eau },
        .{ .suf = "aux", .act = .aux_to_al_r1 },
        .{ .suf = "eux", .act = .del_r2 },
    };

    var step1_altered = false;
    var allow_step2 = true;
    {
        var best_len: usize = 0;
        var best_act: ?FrenchStep1Action = null;
        inline for (step1_rules) |rule| {
            const sl = cpLen(rule.suf);
            if (sl > best_len and cpEndsWith(cps_buf[0..len], rule.suf)) {
                best_len = sl;
                best_act = rule.act;
            }
        }
        if (best_act) |act| {
            const stem_end = len - best_len;
            switch (act) {
                .del_r2 => if (stem_end >= r2) {
                    len = stem_end;
                    step1_altered = true;
                    allow_step2 = false;
                },
                .ic_r2_or_iqu => if (stem_end >= r2) {
                    len = stem_end;
                    step1_altered = true;
                    allow_step2 = false;
                    if (cpEndsWith(cps_buf[0..len], "ic")) {
                        if (len - 2 >= r2) len -= 2 else cpReplaceSuffix(cps_buf, &len, 2, "iqU");
                    }
                },
                .rep_log_r2 => if (stem_end >= r2) {
                    cpReplaceSuffix(cps_buf, &len, best_len, "log");
                    step1_altered = true;
                    allow_step2 = false;
                },
                .rep_u_r2 => if (stem_end >= r2) {
                    cpReplaceSuffix(cps_buf, &len, best_len, "u");
                    step1_altered = true;
                    allow_step2 = false;
                },
                .rep_ent_r2 => if (stem_end >= r2) {
                    cpReplaceSuffix(cps_buf, &len, best_len, "ent");
                    step1_altered = true;
                    allow_step2 = false;
                },
                .ement_rv => if (stem_end >= rv) {
                    len = stem_end;
                    step1_altered = true;
                    allow_step2 = false;
                    if (cpEndsWith(cps_buf[0..len], "iv") and len - 2 >= r2) {
                        len -= 2;
                        if (cpEndsWith(cps_buf[0..len], "at") and len - 2 >= r2) len -= 2;
                    } else if (cpEndsWith(cps_buf[0..len], "eus")) {
                        if (len - 3 >= r2) len -= 3 else if (len - 3 >= r1) cpReplaceSuffix(cps_buf, &len, 3, "eux");
                    } else if ((cpEndsWith(cps_buf[0..len], "abl") or cpEndsWith(cps_buf[0..len], "iqU")) and len - 3 >= r2) {
                        len -= 3;
                    } else if ((cpEndsWith(cps_buf[0..len], "ièr") or cpEndsWith(cps_buf[0..len], "Ièr")) and len - 3 >= rv) {
                        cpReplaceSuffix(cps_buf, &len, 3, "i");
                    }
                },
                .ite_r2 => if (stem_end >= r2) {
                    len = stem_end;
                    step1_altered = true;
                    allow_step2 = false;
                    if (cpEndsWith(cps_buf[0..len], "abil")) {
                        if (len - 4 >= r2) len -= 4 else cpReplaceSuffix(cps_buf, &len, 4, "abl");
                    } else if (cpEndsWith(cps_buf[0..len], "ic")) {
                        if (len - 2 >= r2) len -= 2 else cpReplaceSuffix(cps_buf, &len, 2, "iqU");
                    } else if (cpEndsWith(cps_buf[0..len], "iv") and len - 2 >= r2) {
                        len -= 2;
                    }
                },
                .if_ive_r2 => if (stem_end >= r2) {
                    len = stem_end;
                    step1_altered = true;
                    allow_step2 = false;
                    if (cpEndsWith(cps_buf[0..len], "at") and len - 2 >= r2) {
                        len -= 2;
                        if (cpEndsWith(cps_buf[0..len], "ic")) {
                            if (len - 2 >= r2) len -= 2 else cpReplaceSuffix(cps_buf, &len, 2, "iqU");
                        }
                    }
                },
                .eaux_to_eau => {
                    len -= 1;
                    step1_altered = true;
                    allow_step2 = false;
                },
                .aux_to_al_r1 => if (stem_end >= r1) {
                    cpReplaceSuffix(cps_buf, &len, 3, "al");
                    step1_altered = true;
                    allow_step2 = false;
                },
                .euse_r2_r1 => {
                    if (stem_end >= r2) {
                        len = stem_end;
                        step1_altered = true;
                        allow_step2 = false;
                    } else if (stem_end >= r1) {
                        cpReplaceSuffix(cps_buf, &len, best_len, "eux");
                        step1_altered = true;
                        allow_step2 = false;
                    }
                },
                .issement_r1 => if (stem_end >= r1 and stem_end > 0 and !isFrenchVowel(cps_buf[stem_end - 1])) {
                    len = stem_end;
                    step1_altered = true;
                    allow_step2 = false;
                },
                // Canonical Snowball French: `amment`/`emment`/`ment`/`ments` STILL allow Step 2!
                .amment_rv => if (stem_end >= rv) {
                    cpReplaceSuffix(cps_buf, &len, best_len, "ant");
                    step1_altered = true;
                },
                .emment_rv => if (stem_end >= rv) {
                    cpReplaceSuffix(cps_buf, &len, best_len, "ent");
                    step1_altered = true;
                },
                .ment_rv => if (stem_end > rv and isFrenchVowel(cps_buf[stem_end - 1])) {
                    len = stem_end;
                    step1_altered = true;
                },
            }
        }
    }

    // Step 2a: verb suffixes beginning with `i` in RV preceded by a non-vowel in RV.
    var step2_altered = false;
    if (allow_step2) {
        const step2a_sufs = [_][]const u8{
            "issaIent", "issantes", "iraIent", "issante", "issants", "issions",
            "issais",   "issait",   "issant",  "issent",  "issiez",  "issons",
            "irions",   "isses",    "issez",   "irais",   "irait",   "irent",
            "iriez",    "irons",    "iront",   "isse",    "îmes",    "îtes",
            "irai",     "iras",     "irez",    "ira",     "ies",     "ît",
            "ie",       "ir",       "is",      "it",      "i",
        };
        var best2a: usize = 0;
        inline for (step2a_sufs) |suf| {
            const sl = cpLen(suf);
            if (sl > best2a and cpEndsWith(cps_buf[0..len], suf)) best2a = sl;
        }
        if (best2a != 0 and len - best2a > rv and !isFrenchVowel(cps_buf[len - best2a - 1])) {
            len -= best2a;
            step2_altered = true;
        }
    }

    // Step 2b: other verb suffixes in RV when Step 2a did not fire.
    if (allow_step2 and !step2_altered) {
        const Step2bKind = enum { ions_r2, simple_rv, strip_e_rv };
        const step2b_rules = [_]struct { suf: []const u8, kind: Step2bKind }{
            .{ .suf = "eraIent", .kind = .simple_rv },
            .{ .suf = "assions", .kind = .strip_e_rv },
            .{ .suf = "erions", .kind = .simple_rv },
            .{ .suf = "assent", .kind = .strip_e_rv },
            .{ .suf = "assiez", .kind = .strip_e_rv },
            .{ .suf = "aIent", .kind = .strip_e_rv },
            .{ .suf = "antes", .kind = .strip_e_rv },
            .{ .suf = "asses", .kind = .strip_e_rv },
            .{ .suf = "erais", .kind = .simple_rv },
            .{ .suf = "erait", .kind = .simple_rv },
            .{ .suf = "èrent", .kind = .simple_rv },
            .{ .suf = "eriez", .kind = .simple_rv },
            .{ .suf = "erons", .kind = .simple_rv },
            .{ .suf = "eront", .kind = .simple_rv },
            .{ .suf = "ions", .kind = .ions_r2 },
            .{ .suf = "âmes", .kind = .strip_e_rv },
            .{ .suf = "âtes", .kind = .strip_e_rv },
            .{ .suf = "ante", .kind = .strip_e_rv },
            .{ .suf = "ants", .kind = .strip_e_rv },
            .{ .suf = "asse", .kind = .strip_e_rv },
            .{ .suf = "erai", .kind = .simple_rv },
            .{ .suf = "eras", .kind = .simple_rv },
            .{ .suf = "erez", .kind = .simple_rv },
            .{ .suf = "ais", .kind = .strip_e_rv },
            .{ .suf = "ait", .kind = .strip_e_rv },
            .{ .suf = "ant", .kind = .strip_e_rv },
            .{ .suf = "ées", .kind = .simple_rv },
            .{ .suf = "era", .kind = .simple_rv },
            .{ .suf = "iez", .kind = .simple_rv },
            .{ .suf = "ât", .kind = .strip_e_rv },
            .{ .suf = "ai", .kind = .strip_e_rv },
            .{ .suf = "as", .kind = .strip_e_rv },
            .{ .suf = "ée", .kind = .simple_rv },
            .{ .suf = "er", .kind = .simple_rv },
            .{ .suf = "és", .kind = .simple_rv },
            .{ .suf = "ez", .kind = .simple_rv },
            .{ .suf = "a", .kind = .strip_e_rv },
            .{ .suf = "é", .kind = .simple_rv },
        };
        var best_len: usize = 0;
        var best_kind: ?Step2bKind = null;
        inline for (step2b_rules) |rule| {
            const sl = cpLen(rule.suf);
            if (sl > best_len and cpEndsWith(cps_buf[0..len], rule.suf)) {
                best_len = sl;
                best_kind = rule.kind;
            }
        }
        if (best_kind) |kind| {
            const stem_end = len - best_len;
            switch (kind) {
                .ions_r2 => if (stem_end >= r2) {
                    len = stem_end;
                    step2_altered = true;
                },
                .simple_rv => if (stem_end >= rv) {
                    len = stem_end;
                    step2_altered = true;
                },
                .strip_e_rv => if (stem_end >= rv) {
                    len = stem_end;
                    if (len > rv and cps_buf[len - 1] == 'e') len -= 1;
                    step2_altered = true;
                },
            }
        }
    }

    if (step1_altered or step2_altered) {
        // Step 3: final `Y -> i`, final `ç -> c`.
        if (len > 0) {
            if (cps_buf[len - 1] == 'Y') cps_buf[len - 1] = 'i';
            if (cps_buf[len - 1] == 'ç') cps_buf[len - 1] = 'c';
        }
    } else {
        // Step 4: residual suffixes (plurals `-s`, `-ion`, `-ier`/`-ière`, `-e`, `guë`).
        if (len >= 2 and cps_buf[len - 1] == 's') {
            const prev = cps_buf[len - 2];
            if (prev != 'a' and prev != 'i' and prev != 'o' and prev != 'u' and prev != 'è' and prev != 's') {
                len -= 1;
            }
        }
        if (cpEndsWith(cps_buf[0..len], "ière") or cpEndsWith(cps_buf[0..len], "Ière")) {
            if (len - 4 >= rv) cpReplaceSuffix(cps_buf, &len, 4, "i");
        } else if (cpEndsWith(cps_buf[0..len], "ier") or cpEndsWith(cps_buf[0..len], "Ier")) {
            if (len - 3 >= rv) cpReplaceSuffix(cps_buf, &len, 3, "i");
        } else if (cpEndsWith(cps_buf[0..len], "ion")) {
            const stem_end = len - 3;
            if (stem_end >= r2 and stem_end > rv and (cps_buf[stem_end - 1] == 's' or cps_buf[stem_end - 1] == 't')) {
                len = stem_end;
            }
        } else if (cpEndsWith(cps_buf[0..len], "e")) {
            if (len - 1 >= rv) len -= 1;
        } else if (cpEndsWith(cps_buf[0..len], "ë")) {
            if (len - 1 >= rv and len >= 3 and cps_buf[len - 3] == 'g' and cps_buf[len - 2] == 'u') len -= 1;
        }
    }

    // Step 5: un-double `enn`, `onn`, `ett`, `ell`, `eill`.
    if (cpEndsWith(cps_buf[0..len], "enn") or cpEndsWith(cps_buf[0..len], "onn") or
        cpEndsWith(cps_buf[0..len], "ett") or cpEndsWith(cps_buf[0..len], "ell") or
        cpEndsWith(cps_buf[0..len], "eill"))
    {
        len -= 1;
    }

    // Step 6: un-accent trailing `é` or `è` followed by at least one non-vowel.
    if (len >= 2) {
        var idx = len;
        while (idx > 0 and !isFrenchVowel(cps_buf[idx - 1])) : (idx -= 1) {}
        if (idx < len and idx > 0 and (cps_buf[idx - 1] == 'é' or cps_buf[idx - 1] == 'è')) {
            cps_buf[idx - 1] = 'e';
        }
    }

    // Restore U/I/Y -> u/i/y.
    for (cps_buf[0..len]) |*cp| {
        cp.* = switch (cp.*) {
            'U' => 'u',
            'I' => 'i',
            'Y' => 'y',
            else => cp.*,
        };
    }
    return encodeCodepoints(out, cps_buf[0..len]);
}

// ===========================================================================
// 5. Canonical Snowball Spanish Stemmer (Steps 0, 1, 2a, 2b, 3)
// ===========================================================================

fn isSpanishVowel(cp: u21) bool {
    return switch (cp) {
        'a', 'e', 'i', 'o', 'u', 'á', 'é', 'í', 'ó', 'ú', 'ü' => true,
        else => false,
    };
}

fn isSpanishLetter(cp: u21) bool {
    return (cp >= 'a' and cp <= 'z') or isSpanishVowel(cp) or cp == 'ñ';
}

fn spanishRV(cps: []const u21) usize {
    if (cps.len < 3) return cps.len;
    if (!isSpanishVowel(cps[1])) {
        var i: usize = 2;
        while (i < cps.len and !isSpanishVowel(cps[i])) : (i += 1) {}
        return if (i < cps.len) i + 1 else cps.len;
    }
    if (isSpanishVowel(cps[0]) and isSpanishVowel(cps[1])) {
        var i: usize = 2;
        while (i < cps.len and isSpanishVowel(cps[i])) : (i += 1) {}
        return if (i < cps.len) i + 1 else cps.len;
    }
    return 3;
}

const SpanishStep1Action = enum {
    del_r2,
    del_r2_ic,
    rep_log_r2,
    rep_u_r2,
    rep_ente_r2,
    amente_r1,
    mente_r2,
    idad_r2,
    iva_ivo_r2,
};

fn stemSpanish(out: []u8, cps_buf: []u21, raw: []const u8) []const u8 {
    var len: usize = 0;
    var bi: usize = 0;
    while (bi < raw.len) {
        const clen = std.unicode.utf8ByteSequenceLength(raw[bi]) catch return raw;
        if (bi + clen > raw.len) return raw;
        const cp = std.unicode.utf8Decode(raw[bi .. bi + clen]) catch return raw;
        bi += clen;
        const lo: u21 = switch (cp) {
            'A'...'Z' => cp + ('a' - 'A'),
            'Á' => 'á',
            'É' => 'é',
            'Í' => 'í',
            'Ó' => 'ó',
            'Ú' => 'ú',
            'Ü' => 'ü',
            'Ñ' => 'ñ',
            else => cp,
        };
        if (!isSpanishLetter(lo)) return raw;
        cps_buf[len] = lo;
        len += 1;
    }
    if (len <= 2) return encodeCodepoints(out, cps_buf[0..len]);

    const r1 = findRegion(cps_buf[0..len], 0, isSpanishVowel);
    const r2 = findRegion(cps_buf[0..len], r1, isSpanishVowel);
    const rv = spanishRV(cps_buf[0..len]);

    // Step 0: Attached pronouns in RV.
    {
        const pronouns = [_][]const u8{
            "selas", "selos", "sela", "selo", "las", "les", "los", "nos", "me", "se", "la", "le", "lo",
        };
        var p_len: usize = 0;
        inline for (pronouns) |p| {
            const pl = cpLen(p);
            if (pl > p_len and cpEndsWith(cps_buf[0..len], p)) p_len = pl;
        }
        if (p_len != 0 and len - p_len >= rv) {
            const stem = cps_buf[0 .. len - p_len];
            // Group (a): accented verb stems -> delete pronoun and strip accent.
            if (cpEndsWith(stem, "iéndo") and stem.len - 5 >= rv) {
                len -= p_len;
                cps_buf[len - 4] = 'e';
            } else if (cpEndsWith(stem, "ándo") and stem.len - 4 >= rv) {
                len -= p_len;
                cps_buf[len - 4] = 'a';
            } else if ((cpEndsWith(stem, "ár") or cpEndsWith(stem, "ér") or cpEndsWith(stem, "ír")) and stem.len - 2 >= rv) {
                len -= p_len;
                cps_buf[len - 2] = switch (cps_buf[len - 2]) {
                    'á' => 'a',
                    'é' => 'e',
                    'í' => 'i',
                    else => cps_buf[len - 2],
                };
            } else if ((cpEndsWith(stem, "iendo") and stem.len - 5 >= rv) or
                (cpEndsWith(stem, "ando") and stem.len - 4 >= rv) or
                ((cpEndsWith(stem, "ar") or cpEndsWith(stem, "er") or cpEndsWith(stem, "ir")) and stem.len - 2 >= rv))
            {
                len -= p_len;
            } else if (cpEndsWith(stem, "yendo") and stem.len - 5 >= rv and stem.len >= 6 and stem[stem.len - 6] == 'u') {
                len -= p_len;
            }
        }
    }

    // Step 1: Standard suffix removal (longest match).
    const step1_rules = [_]struct { suf: []const u8, act: SpanishStep1Action }{
        .{ .suf = "amientos", .act = .del_r2 },
        .{ .suf = "imientos", .act = .del_r2 },
        .{ .suf = "amiento", .act = .del_r2 },
        .{ .suf = "imiento", .act = .del_r2 },
        .{ .suf = "aciones", .act = .del_r2_ic },
        .{ .suf = "adoras", .act = .del_r2_ic },
        .{ .suf = "adores", .act = .del_r2_ic },
        .{ .suf = "ancias", .act = .del_r2_ic },
        .{ .suf = "uciones", .act = .rep_u_r2 },
        .{ .suf = "encias", .act = .rep_ente_r2 },
        .{ .suf = "idades", .act = .idad_r2 },
        .{ .suf = "amente", .act = .amente_r1 },
        .{ .suf = "logías", .act = .rep_log_r2 },
        .{ .suf = "logía", .act = .rep_log_r2 },
        .{ .suf = "ución", .act = .rep_u_r2 },
        .{ .suf = "encia", .act = .rep_ente_r2 },
        .{ .suf = "ación", .act = .del_r2_ic },
        .{ .suf = "adora", .act = .del_r2_ic },
        .{ .suf = "ancia", .act = .del_r2_ic },
        .{ .suf = "antes", .act = .del_r2_ic },
        .{ .suf = "anzas", .act = .del_r2 },
        .{ .suf = "ismos", .act = .del_r2 },
        .{ .suf = "ables", .act = .del_r2 },
        .{ .suf = "ibles", .act = .del_r2 },
        .{ .suf = "istas", .act = .del_r2 },
        .{ .suf = "mente", .act = .mente_r2 },
        .{ .suf = "ante", .act = .del_r2_ic },
        .{ .suf = "ador", .act = .del_r2_ic },
        .{ .suf = "anza", .act = .del_r2 },
        .{ .suf = "icos", .act = .del_r2 },
        .{ .suf = "icas", .act = .del_r2 },
        .{ .suf = "ismo", .act = .del_r2 },
        .{ .suf = "able", .act = .del_r2 },
        .{ .suf = "ible", .act = .del_r2 },
        .{ .suf = "ista", .act = .del_r2 },
        .{ .suf = "osos", .act = .del_r2 },
        .{ .suf = "osas", .act = .del_r2 },
        .{ .suf = "idad", .act = .idad_r2 },
        .{ .suf = "ivos", .act = .iva_ivo_r2 },
        .{ .suf = "ivas", .act = .iva_ivo_r2 },
        .{ .suf = "ico", .act = .del_r2 },
        .{ .suf = "ica", .act = .del_r2 },
        .{ .suf = "oso", .act = .del_r2 },
        .{ .suf = "osa", .act = .del_r2 },
        .{ .suf = "ivo", .act = .iva_ivo_r2 },
        .{ .suf = "iva", .act = .iva_ivo_r2 },
    };

    var step1_altered = false;
    {
        var best_len: usize = 0;
        var best_act: ?SpanishStep1Action = null;
        inline for (step1_rules) |rule| {
            const sl = cpLen(rule.suf);
            if (sl > best_len and cpEndsWith(cps_buf[0..len], rule.suf)) {
                best_len = sl;
                best_act = rule.act;
            }
        }
        if (best_act) |act| {
            const stem_end = len - best_len;
            switch (act) {
                .del_r2 => if (stem_end >= r2) {
                    len = stem_end;
                    step1_altered = true;
                },
                .del_r2_ic => if (stem_end >= r2) {
                    len = stem_end;
                    if (cpEndsWith(cps_buf[0..len], "ic") and len - 2 >= r2) len -= 2;
                    step1_altered = true;
                },
                .rep_log_r2 => if (stem_end >= r2) {
                    cpReplaceSuffix(cps_buf, &len, best_len, "log");
                    step1_altered = true;
                },
                .rep_u_r2 => if (stem_end >= r2) {
                    cpReplaceSuffix(cps_buf, &len, best_len, "u");
                    step1_altered = true;
                },
                .rep_ente_r2 => if (stem_end >= r2) {
                    cpReplaceSuffix(cps_buf, &len, best_len, "ente");
                    step1_altered = true;
                },
                .amente_r1 => if (stem_end >= r1) {
                    len = stem_end;
                    if (cpEndsWith(cps_buf[0..len], "iv") and len - 2 >= r2) {
                        len -= 2;
                        if (cpEndsWith(cps_buf[0..len], "at") and len - 2 >= r2) len -= 2;
                    } else if ((cpEndsWith(cps_buf[0..len], "os") or cpEndsWith(cps_buf[0..len], "ic") or cpEndsWith(cps_buf[0..len], "ad")) and len - 2 >= r2) {
                        len -= 2;
                    }
                    step1_altered = true;
                },
                .mente_r2 => if (stem_end >= r2) {
                    len = stem_end;
                    if ((cpEndsWith(cps_buf[0..len], "ante") or cpEndsWith(cps_buf[0..len], "able") or cpEndsWith(cps_buf[0..len], "ible")) and len - 4 >= r2) {
                        len -= 4;
                    }
                    step1_altered = true;
                },
                .idad_r2 => if (stem_end >= r2) {
                    len = stem_end;
                    if (cpEndsWith(cps_buf[0..len], "abil") and len - 4 >= r2) {
                        len -= 4;
                    } else if ((cpEndsWith(cps_buf[0..len], "ic") or cpEndsWith(cps_buf[0..len], "iv")) and len - 2 >= r2) {
                        len -= 2;
                    }
                    step1_altered = true;
                },
                .iva_ivo_r2 => if (stem_end >= r2) {
                    len = stem_end;
                    if (cpEndsWith(cps_buf[0..len], "at") and len - 2 >= r2) len -= 2;
                    step1_altered = true;
                },
            }
        }
    }

    // Step 2a: `y` verb suffixes in RV preceded by `u`.
    var step2a_altered = false;
    if (!step1_altered) {
        const y_sufs = [_][]const u8{
            "yeron", "yendo", "yamos", "yais", "yan", "yen", "yas", "yes", "ya", "ye", "yo", "yó",
        };
        var best2a: usize = 0;
        inline for (y_sufs) |suf| {
            const sl = cpLen(suf);
            if (sl > best2a and cpEndsWith(cps_buf[0..len], suf)) best2a = sl;
        }
        if (best2a != 0 and len - best2a >= rv and len > best2a and cps_buf[len - best2a - 1] == 'u') {
            len -= best2a;
            step2a_altered = true;
        }
    }

    // Step 2b: other verb suffixes in RV (longest match).
    if (!step1_altered and !step2a_altered) {
        const verb_gu = [_][]const u8{ "emos", "éis", "en", "es" };
        const verb_plain = [_][]const u8{
            "aríamos", "eríamos", "iríamos", "iéramos", "iésemos", "áramos",  "ásemos",
            "ábamos",  "aremos",  "eremos",  "iremos",  "aríais",  "eríais",  "iríais",
            "ierais",  "ieseis",  "asteis",  "isteis",  "abais",   "arais",   "aseis",
            "íamos",   "arían",   "arías",   "erían",   "erías",   "irían",   "irías",
            "aréis",   "eréis",   "iréis",   "iendo",   "ieran",   "ieron",   "iesen",
            "ieses",   "aban",    "adas",    "ados",    "amos",    "ando",    "aran",
            "aron",    "asen",    "ases",    "aste",    "idas",    "idos",    "imos",
            "iste",    "íais",    "arán",    "arás",    "erán",    "erás",    "irán",
            "irás",    "aría",    "ería",    "iría",    "iera",    "iese",    "aba",
            "ada",     "ado",     "ara",     "aré",     "ará",     "ase",     "eré",
            "erá",     "ida",     "ido",     "iré",     "irá",     "áis",     "ían",
            "ías",     "ad",      "an",      "ar",      "as",      "ed",      "er",
            "id",      "ir",      "is",      "ía",      "ió",      "ís",
        };
        var best_len: usize = 0;
        var is_gu = false;
        inline for (verb_plain) |suf| {
            const sl = cpLen(suf);
            if (sl > best_len and cpEndsWith(cps_buf[0..len], suf)) {
                best_len = sl;
                is_gu = false;
            }
        }
        inline for (verb_gu) |suf| {
            const sl = cpLen(suf);
            if (sl > best_len and cpEndsWith(cps_buf[0..len], suf)) {
                best_len = sl;
                is_gu = true;
            }
        }
        if (best_len != 0 and len - best_len >= rv) {
            len -= best_len;
            if (is_gu and cpEndsWith(cps_buf[0..len], "gu")) len -= 1;
        }
    }

    // Step 3: residual suffix in RV.
    if (cpEndsWith(cps_buf[0..len], "os") and len - 2 >= rv) {
        len -= 2;
    } else if ((cpEndsWith(cps_buf[0..len], "a") or cpEndsWith(cps_buf[0..len], "o") or
        cpEndsWith(cps_buf[0..len], "á") or cpEndsWith(cps_buf[0..len], "í") or
        cpEndsWith(cps_buf[0..len], "ó")) and len - 1 >= rv)
    {
        len -= 1;
    } else if ((cpEndsWith(cps_buf[0..len], "e") or cpEndsWith(cps_buf[0..len], "é")) and len - 1 >= rv) {
        len -= 1;
        if (cpEndsWith(cps_buf[0..len], "gu") and len - 1 >= rv) len -= 1;
    }

    // Remove acute accents.
    for (cps_buf[0..len]) |*cp| {
        cp.* = switch (cp.*) {
            'á' => 'a',
            'é' => 'e',
            'í' => 'i',
            'ó' => 'o',
            'ú' => 'u',
            else => cp.*,
        };
    }
    return encodeCodepoints(out, cps_buf[0..len]);
}

test "LANG-1 Snowball Porter2 English and canonical German/French/Spanish stemmers, zero-alloc next, and OOM safety" {
    const a = std.testing.allocator;
    const allocations = @import("../testing/allocations.zig");
    const indexing = @import("indexing.zig");

    const eng_cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = "running", .out = "run" },
        .{ .in = "consigned", .out = "consign" },
        .{ .in = "consigning", .out = "consign" },
        .{ .in = "consignment", .out = "consign" },
        .{ .in = "knackeries", .out = "knackeri" },
        .{ .in = "relational", .out = "relat" },
        .{ .in = "conditional", .out = "condit" },
        .{ .in = "rational", .out = "ration" },
        .{ .in = "generalizations", .out = "general" },
        .{ .in = "generalization", .out = "general" },
        .{ .in = "generously", .out = "generous" },
        .{ .in = "communication", .out = "communic" },
        .{ .in = "communicate", .out = "communic" },
        .{ .in = "communicating", .out = "communic" },
        .{ .in = "skis", .out = "ski" },
        .{ .in = "dying", .out = "die" },
        .{ .in = "news", .out = "news" },
        .{ .in = "happily", .out = "happili" },
        .{ .in = "cries", .out = "cri" },
        .{ .in = "caresses", .out = "caress" },
        .{ .in = "dogs", .out = "dog" },
        .{ .in = "cats'", .out = "cat" },
    };
    for (eng_cases) |tc| {
        const got = try stemAlloc(.english, a, tc.in);
        defer a.free(got);
        try std.testing.expectEqualStrings(tc.out, got);
    }

    // German canonical stemmer (umlauts, ß/ẞ, short words, group (b) `niss -> nis` scoping)
    const de_cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = "Häuser", .out = "haus" },
        .{ .in = "HÄUSER", .out = "haus" },
        .{ .in = "Straße", .out = "strass" },
        .{ .in = "STRAẞE", .out = "strass" },
        .{ .in = "öl", .out = "ol" },
        .{ .in = "ÖL", .out = "ol" },
        .{ .in = "aß", .out = "ass" },
        .{ .in = "Ergebnisse", .out = "ergebnis" },
        .{ .in = "Ergebnisses", .out = "ergebnis" },
        .{ .in = "Ereignissen", .out = "ereignis" },
        .{ .in = "Geheimnisser", .out = "geheimniss" }, // group (a) `-er` MUST NOT trigger `niss->nis`!
    };
    for (de_cases) |tc| {
        const got = try stemAlloc(.german, a, tc.in);
        defer a.free(got);
        try std.testing.expectEqualStrings(tc.out, got);
    }

    // French canonical stemmer (Steps 1, 2a, 2b, 3, 4 plurals/residual `-e`, 5, 6 un-accent)
    const fr_cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = "chats", .out = "chat" },
        .{ .in = "maisons", .out = "maison" },
        .{ .in = "livres", .out = "livr" },
        .{ .in = "livre", .out = "livr" },
        .{ .in = "parler", .out = "parl" },
        .{ .in = "parle", .out = "parl" },
        .{ .in = "parles", .out = "parl" },
        .{ .in = "parlais", .out = "parl" },
        .{ .in = "parlait", .out = "parl" },
        .{ .in = "parleront", .out = "parl" },
        .{ .in = "finir", .out = "fin" },
        .{ .in = "finis", .out = "fin" },
        .{ .in = "finit", .out = "fin" },
        .{ .in = "finissent", .out = "fin" },
        .{ .in = "rapide", .out = "rapid" },
        .{ .in = "rapidement", .out = "rapid" },
        .{ .in = "chevaux", .out = "cheval" },
        .{ .in = "NATIONALITÉ", .out = "national" },
        .{ .in = "complètes", .out = "complet" },
    };
    for (fr_cases) |tc| {
        const got = try stemAlloc(.french, a, tc.in);
        defer a.free(got);
        try std.testing.expectEqualStrings(tc.out, got);
    }

    // Spanish canonical stemmer (Step 0 pronouns, Step 1, Step 2a/2b verbs, Step 3 residual)
    const es_cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = "hablar", .out = "habl" },
        .{ .in = "hablamos", .out = "habl" },
        .{ .in = "hablaba", .out = "habl" },
        .{ .in = "hablaste", .out = "habl" },
        .{ .in = "hablará", .out = "habl" },
        .{ .in = "correr", .out = "corr" },
        .{ .in = "corremos", .out = "corr" },
        .{ .in = "corrió", .out = "corr" },
        .{ .in = "comiéndolo", .out = "com" },
        .{ .in = "conocimiento", .out = "conoc" },
        .{ .in = "RÁPIDAMENTE", .out = "rapid" },
        .{ .in = "ESPAÑOL", .out = "español" },
    };
    for (es_cases) |tc| {
        const got = try stemAlloc(.spanish, a, tc.in);
        defer a.free(got);
        try std.testing.expectEqualStrings(tc.out, got);
    }

    // Built-in English analyzer: stop-word position gap + Snowball stemming + byte offsets!
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const toks = try analysis.tokenizeAll(arena.allocator(), &analysis.english_analyzer, "The running foxes jumped!");
    try std.testing.expectEqual(@as(usize, 3), toks.len);
    try std.testing.expectEqualStrings("run", toks[0].text);
    try std.testing.expectEqual(@as(u32, 1), toks[0].pos);
    try std.testing.expectEqual(@as(u32, 4), toks[0].start);
    try std.testing.expectEqual(@as(u32, 11), toks[0].end);
    try std.testing.expectEqualStrings("fox", toks[1].text);
    try std.testing.expectEqual(@as(u32, 2), toks[1].pos);
    try std.testing.expectEqualStrings("jump", toks[2].text);
    try std.testing.expectEqual(@as(u32, 3), toks[2].pos);

    // Built-in German/French/Spanish analyzers apply Unicode lowercasing on query normalization too.
    const schema_mod = @import("../model/schema.zig");
    var sch = schema_mod.Schema.init(a);
    defer sch.deinit();
    const de_fid = try sch.addField(.{ .name = "de", .type = .text, .analyzer = "german" });
    const fr_fid = try sch.addField(.{ .name = "fr", .type = .text, .analyzer = "french" });
    const de_norm = try sch.normalizeField(a, sch.fields.items[de_fid], "HÄUS");
    defer a.free(de_norm);
    try std.testing.expectEqualStrings("häus", de_norm);
    const fr_norm = try sch.normalizeField(a, sch.fields.items[fr_fid], "ÉCOL");
    defer a.free(fr_norm);
    try std.testing.expectEqualStrings("écol", fr_norm);

    // OOM sweep across ALL four Snowball built-in analyzers + indexing budget translation!
    const Trial = struct {
        fn run(alloc: Allocator) !void {
            var ar = std.heap.ArenaAllocator.init(alloc);
            defer ar.deinit();
            _ = try analysis.tokenizeAll(ar.allocator(), &analysis.english_analyzer, "The running generalizations");
            _ = try analysis.tokenizeAll(ar.allocator(), &analysis.german_analyzer, "Die Häuser an der Straße");
            _ = try analysis.tokenizeAll(ar.allocator(), &analysis.french_analyzer, "Les chats parlent rapidement");
            _ = try analysis.tokenizeAll(ar.allocator(), &analysis.spanish_analyzer, "Nosotros hablamos rápidamente");
        }
    };
    try allocations.checkAllFailures(a, Trial.run, .{});

    // Tight `indexing.Options.max_bytes` MUST translate to `error.QueryTooComplex` (NEVER ExternalAnalyzerFailure)!
    {
        var tight_arena = std.heap.ArenaAllocator.init(a);
        defer tight_arena.deinit();
        try std.testing.expectError(
            error.QueryTooComplex,
            indexing.collect(tight_arena.allocator(), &analysis.german_analyzer, "Die Häuser an der Straße", null, true, .{ .max_bytes = 32 }),
        );
    }

    // ZS-364: apostrophe-only/possessive inputs like "''s'" never stem to an empty token.
    for ([_][]const u8{ "''s'", "''S'", "'s'" }) |edge| {
        const stemmed = try stemAlloc(.english, a, edge);
        defer a.free(stemmed);
        try std.testing.expect(stemmed.len > 0);
    }
}
