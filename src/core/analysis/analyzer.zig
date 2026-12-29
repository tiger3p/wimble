//! A계층: 텍스트 분석 — Lucene식 Tokenizer + TokenFilter 체인.
//!
//! 인터페이스는 vtable 기반(std.Io.Reader/Writer와 같은 패턴)으로 런타임 다형성을 제공한다.
//! 향후 lindera/mecab 같은 C 라이브러리 결합 분석기도 같은 인터페이스로 붙는다.
//!
//! 구성 요약:
//!   TokenStream  — { ctx, nextFn, token }. next()가 true면 token 유효.
//!                  token.text는 다음 next() 호출까지 유효 (입력 또는 필터 버퍼를 가리킴).
//!   StreamFactory— arena 위에서 체인을 조립하는 팩토리 (토크나이저/필터 공용 형태)
//!   Analyzer     — 토크나이저 + 필터 체인. 스키마가 필드별로 선택.
//!
//! 원칙(도메인 결정 3): 색인 시와 질의 시가 **같은 체인**을 공유한다.

pub const char_filter = @import("char_filter.zig");
pub const snowball = @import("snowball.zig");
pub const token_filters = @import("token_filters.zig");
const unicode_lower_mod = @import("../text/unicode_lower.zig");
const unicode_casefold_mod = @import("../text/unicode_casefold.zig");
const unicode_normalization_mod = @import("../text/unicode_normalization.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const AnalysisError = error{ OutOfMemory, InvalidUtf8, InvalidAnalyzerConfig, NormalizationTooLarge, TooManyPositions, MissingAnalyzerProvider, MissingAnalyzerNormalizer, AnalyzerProviderVersionMismatch, ExternalAnalyzerFailure, UnsupportedTokenGraph, SearchCancelled };
pub const StreamEndError = error{ TooManyPositions, ExternalAnalyzerFailure, UnsupportedTokenGraph };

pub const Token = struct {
    text: []const u8 = "",
    /// 이 토큰까지의 위치 증분(Lucene position increment). 소비자이 절대 위치를 누적:
    ///   var pos: u32 = 0; while (ts.next()) { use(ts.token); pos += ts.token.increment; }
    /// 불용어 제거는 다음 생존 토큰의 increment에 갭을 더해 위치 구멍을 유지한다.
    increment: u32 = 1,
    /// Graph edge length; a multi-token synonym can span several positions.
    position_length: u32 = 1,
    /// 원본 입력 내 바이트 오프셋 (하이라이팅 기반)
    start: u32 = 0,
    end: u32 = 0,
    exact_byte_offsets: bool = true,
};

pub const EndState = struct {
    offset: u32,
    increment: u32 = 0,
};

pub const TokenStream = struct {
    ctx: *anyopaque,
    nextFn: *const fn (*anyopaque, *TokenStream) bool,
    token: Token = .{},
    endFn: ?*const fn (*anyopaque) StreamEndError!EndState = null,
    final_offset: u32 = 0,
    exhausted: bool = false,
    max_token_bytes: usize = 0,
    unicode_lowercased: bool = false,

    /// Valid only after exhaustion; callbacks are non-consuming and repeatable.
    pub fn end(self: *TokenStream) (StreamEndError || error{StreamNotExhausted})!EndState {
        if (!self.exhausted) return error.StreamNotExhausted;
        return if (self.endFn) |f| try f(self.ctx) else .{ .offset = self.final_offset };
    }

    pub fn next(self: *TokenStream) bool {
        if (self.exhausted) return false;
        const available = self.nextFn(self.ctx, self);
        self.exhausted = !available;
        return available;
    }
};

fn finishSource(source: *TokenStream) StreamEndError!EndState {
    return source.end() catch |err| switch (err) {
        error.StreamNotExhausted => unreachable,
        error.TooManyPositions => return error.TooManyPositions,
        error.ExternalAnalyzerFailure => return error.ExternalAnalyzerFailure,
        error.UnsupportedTokenGraph => return error.UnsupportedTokenGraph,
    };
}

/// 체인 조립용 팩토리. 토크나이저는 source를 무시하고 입력에서 스트림을 만들며,
/// 필터는 source를 감싼다.
pub const StreamFactory = struct {
    ctx: ?*anyopaque = null,
    createFn: *const fn (ctx: ?*anyopaque, arena: Allocator, input: []const u8, source: ?TokenStream) AnalysisError!TokenStream,

    pub fn create(self: StreamFactory, arena: Allocator, input: []const u8, source: ?TokenStream) AnalysisError!TokenStream {
        return self.createFn(self.ctx, arena, input, source);
    }
};

/// Persisted identity. Changing tokenizer semantics requires a new version.
pub const ProviderSpec = struct { id: []const u8, version: u32 };
/// Callbacks/context must support concurrent streams. Each schema retains once;
/// release happens after its analyzers/maps are no longer used. No code is loaded from disk.
pub const Provider = struct {
    spec: ProviderSpec,
    factory: StreamFactory,
    retainFn: *const fn (?*anyopaque) void,
    releaseFn: *const fn (?*anyopaque) void,
    normalizer: ?Normalizer = null,
};
/// Pure normalization with immutable copied context. Returned bytes use the supplied allocator.
/// Code must stay loaded; no tokenizer context or dynamic plugin handle is ever borrowed by
/// arena-owned parsed regex queries (`cloneForQuery` strips `bound_handle`/`bound_run` and
/// records `deferred_provider` so `prepare.Context` binds the executing `Schema`'s live
/// provider at execution time).
pub const Normalizer = struct {
    context: []const u8 = &.{},
    /// Pure static normalizer safe to embed directly in arena-owned parsed queries.
    run: ?*const fn ([]const u8, Allocator, []const u8) AnalysisError![]u8 = null,
    /// Schema-pinned instance-bound normalizer (e.g. dynamic C ABI tokenizer plugin).
    /// NEVER embedded with a raw pointer inside arena-owned parsed queries.
    bound_handle: ?*anyopaque = null,
    bound_run: ?*const fn (?*anyopaque, []const u8, Allocator, []const u8) AnalysisError![]u8 = null,
    /// Inert provider identity stored in arena-owned parsed queries so `prepare.Context`
    /// resolves the live pinned normalizer from `reader.schema` at query preparation time.
    deferred_provider: ?ProviderSpec = null,

    pub fn clone(self: Normalizer, a: Allocator) Allocator.Error!Normalizer {
        const ctx_copy = try a.dupe(u8, self.context);
        errdefer a.free(ctx_copy);
        const def_prov: ?ProviderSpec = if (self.deferred_provider) |sp|
            .{ .id = try a.dupe(u8, sp.id), .version = sp.version }
        else
            null;
        return .{
            .context = ctx_copy,
            .run = self.run,
            .bound_handle = self.bound_handle,
            .bound_run = self.bound_run,
            .deferred_provider = def_prov,
        };
    }

    pub fn cloneForQuery(self: Normalizer, arena: Allocator, spec: ?ProviderSpec) AnalysisError!Normalizer {
        const ctx_copy = try arena.dupe(u8, self.context);
        if (self.bound_handle != null or self.bound_run != null) {
            const sp = spec orelse return error.MissingAnalyzerNormalizer;
            return .{
                .context = ctx_copy,
                .deferred_provider = .{ .id = try arena.dupe(u8, sp.id), .version = sp.version },
            };
        }
        const def_prov: ?ProviderSpec = if (self.deferred_provider) |sp|
            .{ .id = try arena.dupe(u8, sp.id), .version = sp.version }
        else
            null;
        return .{
            .context = ctx_copy,
            .run = self.run,
            .deferred_provider = def_prov,
        };
    }

    pub fn invoke(self: Normalizer, a: Allocator, input: []const u8) AnalysisError![]u8 {
        if (self.bound_run) |f| return f(self.bound_handle, self.context, a, input);
        if (self.run) |f| return f(self.context, a, input);
        return error.MissingAnalyzerNormalizer;
    }
};

fn guardedStream(arena: Allocator, factory: StreamFactory, input: []const u8) AnalysisError!TokenStream {
    return ProviderGuard.init(arena, factory, input);
}
const ProviderGuard = struct {
    source: TokenStream,
    input: []const u8,
    bound: usize,
    first: bool = true,
    failed: bool = false,
    emitted: usize = 0,
    fn init(arena: Allocator, factory: StreamFactory, input: []const u8) AnalysisError!TokenStream {
        var source = try factory.create(arena, input, null);
        if (source.max_token_bytes > 16 * 1024 * 1024) return error.NormalizationTooLarge;
        source.final_offset = @intCast(input.len);
        const self = try arena.create(ProviderGuard);
        self.* = .{ .source = source, .input = input, .bound = @max(input.len, source.max_token_bytes) };
        return .{ .ctx = self, .nextFn = next, .endFn = finish, .max_token_bytes = self.bound };
    }
    fn next(ctx: *anyopaque, stream: *TokenStream) bool {
        const self: *ProviderGuard = @ptrCast(@alignCast(ctx));
        if (!self.source.next()) return false;
        const token = self.source.token;
        if (self.emitted == 1_000_000 or (self.first and token.increment == 0) or token.position_length == 0 or token.start > token.end or token.end > self.input.len or token.text.len > self.bound or !std.unicode.utf8ValidateSlice(token.text)) {
            self.failed = true;
            return false;
        }
        self.first = false;
        self.emitted += 1;
        var guarded = token;
        guarded.exact_byte_offsets = token.exact_byte_offsets and std.mem.eql(u8, token.text, self.input[token.start..token.end]);
        stream.token = guarded;
        return true;
    }
    fn finish(ctx: *anyopaque) StreamEndError!EndState {
        const self: *ProviderGuard = @ptrCast(@alignCast(ctx));
        if (self.failed) return error.ExternalAnalyzerFailure;
        const final = try finishSource(&self.source);
        if (final.offset > self.input.len) return error.ExternalAnalyzerFailure;
        return final;
    }
};

pub const Analyzer = struct {
    name: []const u8,
    tokenizer: StreamFactory,
    filters: []const StreamFactory = &.{},
    /// Immutable schema-owned filter plan. Stream workers remain request-local.
    filter_kinds: []const FilterKind = &.{},
    stop_words: []const []const u8 = &.{},
    /// Borrows retained provider context from the owning schema.
    external_tokenizer: ?StreamFactory = null,
    char_filters: []const char_filter.Config = &.{},
    ngram: ?token_filters.NgramConfig = null,
    edge_ngram: ?token_filters.NgramConfig = null,
    word_delimiter: ?token_filters.WordDelimiterConfig = null,

    /// Builds one mutable stream worker in the request arena. This immutable
    /// plan may borrow chain/provider data from its owning schema.
    pub fn tokenStream(self: *const Analyzer, arena: Allocator, input: []const u8) AnalysisError!TokenStream {
        if (input.len > std.math.maxInt(u32)) return error.NormalizationTooLarge;
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        const mapped = try char_filter.apply(arena, input, self.char_filters);
        var stream = if (self.external_tokenizer) |factory|
            try guardedStream(arena, factory, mapped.text)
        else
            try self.tokenizer.create(arena, mapped.text, null);
        const tokenizer_bound = stream.max_token_bytes;
        stream.final_offset = @intCast(mapped.text.len);
        if (self.char_filters.len != 0) {
            const correction = try arena.create(OffsetCorrection);
            correction.* = .{ .source = stream, .spans = mapped.spans, .final_offset = @intCast(input.len) };
            stream = .{ .ctx = correction, .nextFn = OffsetCorrection.next, .endFn = OffsetCorrection.end };
        }
        stream.final_offset = @intCast(input.len);
        stream.max_token_bytes = @max(mapped.text.len, tokenizer_bound);
        for (self.filters) |f| {
            const previous_bound = stream.max_token_bytes;
            stream = try f.create(arena, input, stream);
            if (stream.max_token_bytes == 0) stream.max_token_bytes = previous_bound;
            stream.final_offset = @intCast(input.len);
        }
        for (self.filter_kinds) |kind| {
            const previous_bound = stream.max_token_bytes;
            stream = switch (kind) {
                .ascii_lowercase => try LowerCaseFilter.factory.create(arena, input, stream),
                .unicode_simple_lowercase_16 => try UnicodeLowerCaseFilter.factory.create(arena, input, stream),
                .cjk_bigram => try CjkBigramFilter.factory.create(arena, input, stream),
                .stop => try StopWordFilter.createWords(self.stop_words, arena, stream),
                .stop_english => try StopWordFilter.createWords(snowball.stopWords(.english), arena, stream),
                .stop_german => try StopWordFilter.createWords(snowball.stopWords(.german), arena, stream),
                .stop_french => try StopWordFilter.createWords(snowball.stopWords(.french), arena, stream),
                .stop_spanish => try StopWordFilter.createWords(snowball.stopWords(.spanish), arena, stream),
                .snowball_english => try snowball.SnowballFilter.createLang(.english, arena, stream),
                .snowball_german => try snowball.SnowballFilter.createLang(.german, arena, stream),
                .snowball_french => try snowball.SnowballFilter.createLang(.french, arena, stream),
                .snowball_spanish => try snowball.SnowballFilter.createLang(.spanish, arena, stream),
                .nfc_16, .nfd_16, .nfkc_16, .nfkd_16, .unicode_full_casefold_16 => try NormalizationFilter.createKind(kind, arena, input, stream),
                .ngram => try token_filters.NgramFilter.create(arena, stream, self.ngram orelse token_filters.NgramConfig.default_ngram, false),
                .edge_ngram => try token_filters.NgramFilter.create(arena, stream, self.edge_ngram orelse token_filters.NgramConfig.default_edge_ngram, true),
                .word_delimiter => try token_filters.WordDelimiterFilter.create(arena, stream, self.word_delimiter orelse token_filters.WordDelimiterConfig.default),
            };
            if (stream.max_token_bytes == 0) stream.max_token_bytes = previous_bound;
            stream.final_offset = @intCast(input.len);
        }
        return stream;
    }
};

const OffsetCorrection = struct {
    source: TokenStream,
    spans: []const char_filter.Span,
    final_offset: u32,
    fn next(ctx: *anyopaque, output: *TokenStream) bool {
        const self: *OffsetCorrection = @ptrCast(@alignCast(ctx));
        if (!self.source.next()) return false;
        output.token = self.source.token;
        const start = output.token.start;
        const finish = output.token.end;
        if (start < finish) {
            output.token.start = self.spans[start].start;
            output.token.end = self.spans[finish - 1].end;
            var previous = output.token.start;
            for (self.spans[start..finish]) |span| {
                if (!span.exact or span.start != previous) output.token.exact_byte_offsets = false;
                previous = span.end;
            }
        } else {
            output.token.start = if (start < self.spans.len) self.spans[start].start else self.final_offset;
            output.token.end = output.token.start;
            if (output.token.text.len != 0) output.token.exact_byte_offsets = false;
        }
        return true;
    }
    fn end(ctx: *anyopaque) StreamEndError!EndState {
        const self: *OffsetCorrection = @ptrCast(@alignCast(ctx));
        var state = try finishSource(&self.source);
        state.offset = self.final_offset;
        return state;
    }
};

// ---------------------------------------------------------------------------
// 토크나이저
// ---------------------------------------------------------------------------

/// Lucene StandardTokenizer류: (a) ASCII/혼합 단어, (b) CJK 런 전체를 1 토큰,
/// (c) 나머지는 구분자. 텍스트는 입력을 가리킨다(복사 없음). bigram/소문자화는 필터의 몫.
pub const StandardTokenizer = struct {
    input: []const u8 = "",
    i: usize = 0,

    pub const factory: StreamFactory = .{ .createFn = create };

    fn create(_: ?*anyopaque, arena: Allocator, input: []const u8, _: ?TokenStream) Allocator.Error!TokenStream {
        const t = try arena.create(StandardTokenizer);
        t.* = .{ .input = input };
        return .{ .ctx = t, .nextFn = next, .final_offset = @intCast(input.len) };
    }

    /// vtable 없는 원시 스캔 — DirectDefaultStream 전용. 반환 토큰은 다음 호출까지 유효.
    pub fn scanRaw(self: *StandardTokenizer) ?Token {
        while (self.i < self.input.len) {
            const b = self.input[self.i];
            if (b < 0x80) {
                if (isWordAscii(b)) {
                    return self.emitWord();
                }
                self.i += 1;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(b) catch {
                self.i += 1;
                continue;
            };
            if (self.i + len > self.input.len) {
                self.i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(self.input[self.i .. self.i + len]) catch {
                self.i += 1;
                continue;
            };
            if (isCjk(cp)) {
                return self.emitCjkRun();
            }
            return self.emitWord();
        }
        return null;
    }

    fn emitWord(self: *StandardTokenizer) Token {
        const start = self.i;
        while (self.i < self.input.len) {
            const b = self.input[self.i];
            if (b < 0x80) {
                if (!isWordAscii(b)) break;
                self.i += 1;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(b) catch break;
            if (self.i + len > self.input.len) break;
            const cp = std.unicode.utf8Decode(self.input[self.i .. self.i + len]) catch break;
            if (isCjk(cp)) break;
            self.i += len;
        }
        const end = self.i;
        return .{ .text = self.input[start..end], .start = @intCast(start), .end = @intCast(end) };
    }

    fn emitCjkRun(self: *StandardTokenizer) Token {
        const start = self.i;
        while (self.i < self.input.len) {
            const b = self.input[self.i];
            if (b < 0x80) break;
            const len = std.unicode.utf8ByteSequenceLength(b) catch break;
            if (self.i + len > self.input.len) break;
            const cp = std.unicode.utf8Decode(self.input[self.i .. self.i + len]) catch break;
            if (!isCjk(cp)) break;
            self.i += len;
        }
        return .{ .text = self.input[start..self.i], .start = @intCast(start), .end = @intCast(self.i) };
    }

    fn next(ctx: *anyopaque, stream: *TokenStream) bool {
        const self: *StandardTokenizer = @ptrCast(@alignCast(ctx));
        stream.token = self.scanRaw() orelse return false;
        return true;
    }
};

/// 입력 전체를 1 토큰으로 (string 필드, 정확 일치용).
pub const KeywordTokenizer = struct {
    input: []const u8 = "",
    done: bool = false,

    pub const factory: StreamFactory = .{ .createFn = create };

    fn create(_: ?*anyopaque, arena: Allocator, input: []const u8, _: ?TokenStream) Allocator.Error!TokenStream {
        const t = try arena.create(KeywordTokenizer);
        t.* = .{ .input = input };
        return .{ .ctx = t, .nextFn = next, .final_offset = @intCast(input.len) };
    }

    fn next(ctx: *anyopaque, stream: *TokenStream) bool {
        const self: *KeywordTokenizer = @ptrCast(@alignCast(ctx));
        if (self.done or self.input.len == 0) return false;
        self.done = true;
        stream.token = .{ .text = self.input, .start = 0, .end = @intCast(self.input.len) };
        return true;
    }
};

// ---------------------------------------------------------------------------
// 토큰 필터
// ---------------------------------------------------------------------------

/// ASCII 소문자화. 수정이 필요한 토큰만 자체 버퍼로 복사한다.
pub const LowerCaseFilter = struct {
    source: TokenStream,
    arena: Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub const factory: StreamFactory = .{ .createFn = create };

    fn create(_: ?*anyopaque, arena: Allocator, input: []const u8, source: ?TokenStream) Allocator.Error!TokenStream {
        const f = try arena.create(LowerCaseFilter);
        f.* = .{ .source = source.?, .arena = arena };
        try f.buf.ensureTotalCapacity(arena, @max(input.len, source.?.max_token_bytes));
        return .{ .ctx = f, .nextFn = next, .endFn = finish, .unicode_lowercased = source.?.unicode_lowercased };
    }

    fn next(ctx: *anyopaque, stream: *TokenStream) bool {
        const self: *LowerCaseFilter = @ptrCast(@alignCast(ctx));
        if (!self.source.next()) return false;
        var t = self.source.token;
        var needs = false;
        for (t.text) |c| {
            if (c >= 'A' and c <= 'Z') needs = true;
        }
        if (needs) {
            self.buf.clearRetainingCapacity();
            for (t.text) |c| self.buf.appendAssumeCapacity(std.ascii.toLower(c));
            t.text = self.buf.items;
        }
        stream.token = t;
        return true;
    }
    fn finish(ctx: *anyopaque) StreamEndError!EndState {
        const self: *LowerCaseFilter = @ptrCast(@alignCast(ctx));
        return finishSource(&self.source);
    }
};

pub const UnicodeLowerCaseFilter = struct {
    source: TokenStream,
    buffer: []u8,
    pub const factory: StreamFactory = .{ .createFn = create };
    fn create(_: ?*anyopaque, arena: Allocator, input: []const u8, source: ?TokenStream) AnalysisError!TokenStream {
        const upstream = source.?;
        // Unicode simple lowercase is strictly idempotent (`scalar(scalar(cp)) == scalar(cp)`).
        // Returning the already-lowercased stream prevents repeated filters from multiplying
        // buffer sizes and `max_token_bytes` exponentially.
        if (upstream.unicode_lowercased) return upstream;
        const source_bound = if (upstream.max_token_bytes != 0) upstream.max_token_bytes else input.len;
        const capacity = unicode_lower_mod.maxEncodedLen(source_bound) catch return error.NormalizationTooLarge;
        if (capacity > token_filters.max_token_bytes_cap) return error.NormalizationTooLarge;
        const self = try arena.create(UnicodeLowerCaseFilter);
        errdefer arena.destroy(self);
        self.* = .{ .source = upstream, .buffer = try arena.alloc(u8, capacity) };
        return .{ .ctx = self, .nextFn = next, .endFn = finish, .max_token_bytes = capacity, .unicode_lowercased = true };
    }
    fn next(ctx: *anyopaque, stream: *TokenStream) bool {
        const self: *UnicodeLowerCaseFilter = @ptrCast(@alignCast(ctx));
        if (!self.source.next()) return false;
        const t = self.source.token;
        var needs = false;
        for (t.text) |c| {
            if (c >= 0x80 or (c >= 'A' and c <= 'Z')) {
                needs = true;
                break;
            }
        }
        stream.token = t;
        if (needs) {
            stream.token.text = unicode_lower_mod.into(t.text, self.buffer, true);
            stream.token.exact_byte_offsets = t.exact_byte_offsets and std.mem.eql(u8, stream.token.text, t.text);
        }
        return true;
    }
    fn finish(ctx: *anyopaque) StreamEndError!EndState {
        const self: *UnicodeLowerCaseFilter = @ptrCast(@alignCast(ctx));
        return finishSource(&self.source);
    }
};

/// Eager, bounded token materialization keeps next() allocation-free and errors explicit.
pub const NormalizationFilter = struct {
    tokens: []const Token,
    cursor: usize = 0,
    final: EndState,
    fn createKind(kind: FilterKind, arena: Allocator, input: []const u8, source: TokenStream) AnalysisError!TokenStream {
        const limit: usize = 16 * 1024 * 1024;
        if (input.len > limit) return error.NormalizationTooLarge;
        var tail = source;
        var tokens: std.ArrayList(Token) = .empty;
        var bytes: usize = 0;
        var bound: usize = 0;
        while (tail.next()) {
            if (tokens.items.len >= limit / @sizeOf(Token)) return error.NormalizationTooLarge;
            var token = tail.token;
            token.text = if (kind == .unicode_full_casefold_16)
                try unicode_casefold_mod.fold(arena, token.text, limit - bytes)
            else
                try unicode_normalization_mod.normalize(arena, token.text, normalizationForm(kind).?, .{ .max_bytes = limit - bytes });
            bytes += token.text.len;
            bound = @max(bound, token.text.len);
            token.exact_byte_offsets = token.exact_byte_offsets and std.mem.eql(u8, token.text, tail.token.text);
            try tokens.append(arena, token);
        }
        const final = try finishSource(&tail);
        const self = try arena.create(NormalizationFilter);
        self.* = .{ .tokens = tokens.items, .final = final };
        return .{ .ctx = self, .nextFn = next, .endFn = finish, .max_token_bytes = bound };
    }
    fn next(ctx: *anyopaque, stream: *TokenStream) bool {
        const self: *NormalizationFilter = @ptrCast(@alignCast(ctx));
        if (self.cursor == self.tokens.len) return false;
        stream.token = self.tokens[self.cursor];
        self.cursor += 1;
        return true;
    }
    fn finish(ctx: *anyopaque) error{TooManyPositions}!EndState {
        const self: *NormalizationFilter = @ptrCast(@alignCast(ctx));
        return self.final;
    }
};

/// CJK 런 토큰을 겹침 빅그램으로 전개 (1 rune이면 단일 그램). 비CJK 토큰은 통과.
/// 런 내 k번째 빅그램의 위치는 base+k — 색인/질의가 같은 필터를 쓰므로 대칭 유지.
pub const CjkBigramFilter = struct {
    source: TokenStream,
    /// 진행 중인 런 (소스 토큰 텍스트 — 전진 전까지 유효)
    run: []const u8 = &.{},
    run_start: u32 = 0,
    run_end: u32 = 0,
    exact_byte_offsets: bool = true,
    run_increment: u32 = 1,
    run_position_length: u32 = 1,
    prev_expanded: bool = false,
    remaining_cover: u32 = 0,
    unsupported_graph: bool = false,
    rune_offsets: []u32,
    run_runes: usize = 0,
    run_next: usize = 0,

    pub const factory: StreamFactory = .{ .createFn = create };

    fn create(_: ?*anyopaque, arena: Allocator, input: []const u8, source: ?TokenStream) Allocator.Error!TokenStream {
        const f = try arena.create(CjkBigramFilter);
        errdefer arena.destroy(f);
        f.* = .{ .source = source.?, .rune_offsets = try arena.alloc(u32, @max(input.len, source.?.max_token_bytes) / 3 + 1) };
        return .{ .ctx = f, .nextFn = next, .endFn = finish, .unicode_lowercased = source.?.unicode_lowercased };
    }

    fn next(ctx: *anyopaque, stream: *TokenStream) bool {
        const self: *CjkBigramFilter = @ptrCast(@alignCast(ctx));
        while (true) {
            if (self.run_runes > 0) {
                if (self.run_runes == 1) {
                    if (self.run_next == 0) {
                        self.run_next = 1;
                        stream.token = .{
                            .text = self.run,
                            .increment = self.run_increment,
                            .position_length = self.run_position_length,
                            .start = self.run_start,
                            .end = self.run_end,
                            .exact_byte_offsets = self.exact_byte_offsets,
                        };
                        return true;
                    }
                } else if (self.run_next <= self.run_runes - 2) {
                    const k = self.run_next;
                    self.run_next += 1;
                    const start_b = self.rune_offsets[k];
                    const end_b = self.rune_offsets[k + 2];
                    stream.token = .{
                        .text = self.run[start_b..end_b],
                        .increment = if (k == 0) self.run_increment else 1,
                        .position_length = self.run_position_length,
                        .start = if (self.exact_byte_offsets) self.run_start + start_b else self.run_start,
                        .end = if (self.exact_byte_offsets) self.run_start + end_b else self.run_end,
                        .exact_byte_offsets = self.exact_byte_offsets,
                    };
                    return true;
                }
                self.run_runes = 0;
                self.run_next = 0;
                continue;
            }
            if (!self.source.next()) return false;
            const t = self.source.token;
            if (self.prev_expanded and t.increment == 0) {
                self.unsupported_graph = true;
                return false;
            }
            self.remaining_cover -|= t.increment;
            if (isCjkRun(t.text)) {
                self.loadRun(t);
                // A one/two-rune token stays one edge. Splitting a longer
                // graph edge or a token inside an active covering edge would
                // change topology without a graph rewrite.
                if (self.run_runes > 2 and (t.position_length != 1 or t.increment == 0 or self.remaining_cover > 0)) {
                    self.unsupported_graph = true;
                    return false;
                }
                if (self.run_runes > 2) {
                    self.prev_expanded = true;
                } else if (t.increment > 0) {
                    self.prev_expanded = false;
                }
                if (self.run_runes > 0) self.remaining_cover = @max(self.remaining_cover, t.position_length);
                continue;
            }
            if (t.increment > 0) self.prev_expanded = false;
            self.remaining_cover = @max(self.remaining_cover, t.position_length);
            stream.token = t;
            return true;
        }
    }

    fn loadRun(self: *CjkBigramFilter, t: Token) void {
        self.run = t.text;
        self.run_start = t.start;
        self.run_end = t.end;
        self.exact_byte_offsets = t.exact_byte_offsets and t.end >= t.start and (t.end - t.start) == t.text.len;
        self.run_increment = t.increment;
        self.run_position_length = t.position_length;
        self.run_runes = 0;
        self.run_next = 0;
        var off: u32 = 0;
        var i: usize = 0;
        while (i < t.text.len) {
            const len = std.unicode.utf8ByteSequenceLength(t.text[i]) catch break;
            if (i + len > t.text.len) break;
            if (self.run_runes + 1 >= self.rune_offsets.len) break;
            self.rune_offsets[self.run_runes] = off;
            off += @intCast(len);
            self.run_runes += 1;
            i += len;
        }
        self.rune_offsets[self.run_runes] = off;
    }
    fn finish(ctx: *anyopaque) StreamEndError!EndState {
        const self: *CjkBigramFilter = @ptrCast(@alignCast(ctx));
        if (self.unsupported_graph) return error.UnsupportedTokenGraph;
        return finishSource(&self.source);
    }
};

/// 불용어 제거. 토크나이저 위치가 절대값이므로 제거된 자리는 자연히 갭이 된다
/// (Lucene의 position increment 유지와 동일 효과).
/// 팩토리는 슬라이스 값 자체가 아니라 그 저장소를 가리킨다 — 호출자가 수명을 보관.
pub const StopWordFilter = struct {
    source: TokenStream,
    words: []const []const u8,
    trailing: u32 = 0,
    overflow: bool = false,

    pub fn factory(words: *const []const []const u8) StreamFactory {
        return .{ .ctx = @ptrCast(@constCast(words)), .createFn = create };
    }

    pub fn staticFactory(comptime words: []const []const u8) StreamFactory {
        const Holder = struct {
            fn createStatic(_: ?*anyopaque, arena: Allocator, _: []const u8, source: ?TokenStream) AnalysisError!TokenStream {
                return createWords(words, arena, source.?);
            }
        };
        return .{ .createFn = Holder.createStatic };
    }

    fn create(ctx: ?*anyopaque, arena: Allocator, _: []const u8, source: ?TokenStream) Allocator.Error!TokenStream {
        const words: *const []const []const u8 = @ptrCast(@alignCast(ctx.?));
        return createWords(words.*, arena, source.?);
    }
    fn createWords(words: []const []const u8, arena: Allocator, source: TokenStream) Allocator.Error!TokenStream {
        const f = try arena.create(StopWordFilter);
        f.* = .{ .source = source, .words = words };
        return .{ .ctx = f, .nextFn = next, .endFn = finish, .unicode_lowercased = source.unicode_lowercased };
    }

    fn next(ctx: *anyopaque, stream: *TokenStream) bool {
        const self: *StopWordFilter = @ptrCast(@alignCast(ctx));
        var gap: u32 = 0;
        while (self.source.next()) {
            var is_stop = false;
            for (self.words) |w| {
                if (std.mem.eql(u8, w, self.source.token.text)) {
                    is_stop = true;
                    break;
                }
            }
            if (is_stop) {
                gap = std.math.add(u32, gap, self.source.token.increment) catch {
                    self.overflow = true;
                    return false;
                };
                continue;
            }
            stream.token = self.source.token;
            stream.token.increment = std.math.add(u32, stream.token.increment, gap) catch {
                self.overflow = true;
                return false;
            };
            return true;
        }
        self.trailing = gap;
        return false;
    }
    fn finish(ctx: *anyopaque) StreamEndError!EndState {
        const self: *StopWordFilter = @ptrCast(@alignCast(ctx));
        if (self.overflow) return error.TooManyPositions;
        var result = try finishSource(&self.source);
        result.increment = std.math.add(u32, result.increment, self.trailing) catch return error.TooManyPositions;
        return result;
    }
};

// ---------------------------------------------------------------------------
// 문자 분류
// ---------------------------------------------------------------------------

fn isWordAscii(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub fn isCjk(cp: u21) bool {
    return (cp >= 0x1100 and cp <= 0x11FF) or // 한글 자모
        (cp >= 0x3130 and cp <= 0x318F) or // 호환 자모
        (cp >= 0xA960 and cp <= 0xA97F) or // 자모 확장-A
        (cp >= 0xAC00 and cp <= 0xD7FF) or // 한글 음절 (+ 자모 확장-B)
        (cp >= 0x3040 and cp <= 0x30FF) or // 히라가나/가타카나
        (cp >= 0x3400 and cp <= 0x4DBF) or // 한자 확장-A
        (cp >= 0x4E00 and cp <= 0x9FFF) or // 한자
        (cp >= 0xF900 and cp <= 0xFAFF) or // 한자 호환
        (cp >= 0x20000 and cp <= 0x2A6DF); // 한자 확장-B
}

/// 텍스트 전체가 유효한 UTF-8 CJK 런인지 판정한다.
/// 모든 CJK 코드포인트(>= U+1100)는 3~4바이트 UTF-8이므로 `rune_offsets` 용량(`len / 3 + 1`)이 항상 보장된다.
fn isCjkRun(text: []const u8) bool {
    if (text.len == 0) return false;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return false;
        if (len < 3 or i + len > text.len) return false;
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch return false;
        if (!isCjk(cp)) return false;
        i += len;
    }
    return true;
}

// ---------------------------------------------------------------------------
// 내장 애널라이저 레지스트리
// ---------------------------------------------------------------------------

pub const default_analyzer: Analyzer = .{
    .name = "default",
    .tokenizer = StandardTokenizer.factory,
    .filters = &.{ CjkBigramFilter.factory, LowerCaseFilter.factory },
};

pub const simple_analyzer: Analyzer = .{
    .name = "simple",
    .tokenizer = StandardTokenizer.factory,
    .filters = &.{LowerCaseFilter.factory},
};

/// Portable comparison analyzer: ASCII whitespace, ASCII lowercase; all other bytes unchanged.
pub const WhitespaceTokenizer = struct {
    input: []const u8,
    i: usize = 0,
    pub const factory: StreamFactory = .{ .createFn = create };
    fn create(_: ?*anyopaque, arena: Allocator, input: []const u8, _: ?TokenStream) Allocator.Error!TokenStream {
        const t = try arena.create(WhitespaceTokenizer);
        t.* = .{ .input = input };
        return .{ .ctx = t, .nextFn = next, .final_offset = @intCast(input.len) };
    }
    fn next(ctx: *anyopaque, stream: *TokenStream) bool {
        const self: *WhitespaceTokenizer = @ptrCast(@alignCast(ctx));
        while (self.i < self.input.len and std.ascii.isWhitespace(self.input[self.i])) self.i += 1;
        const start = self.i;
        while (self.i < self.input.len and !std.ascii.isWhitespace(self.input[self.i])) self.i += 1;
        if (start == self.i) return false;
        stream.token = .{ .text = self.input[start..self.i], .start = @intCast(start), .end = @intCast(self.i) };
        return true;
    }
};
pub const whitespace_analyzer: Analyzer = .{
    .name = "whitespace",
    .tokenizer = WhitespaceTokenizer.factory,
    .filters = &.{LowerCaseFilter.factory},
};

/// Built-in whitespace analyzer without per-token virtual dispatch. The
/// returned token text remains valid until the next call.
pub const DirectWhitespaceStream = struct {
    input: []const u8,
    lowercase: []u8,
    scanned: usize = 0,
    base: usize = 0,
    boundaries: u64 = 0,
    preceding_space: u1 = 1,

    /// ASCII lowercasing preserves byte length. Each separator proves the
    /// preceding span fits, even when it contains several shorter terms.
    pub fn termsFit(input: []const u8, limit: usize) bool {
        var remaining = input;
        while (remaining.len > limit) {
            var end = limit + 1;
            while (end != 0 and !std.ascii.isWhitespace(remaining[end - 1])) end -= 1;
            if (end == 0) return false;
            remaining = remaining[end..];
        }
        return true;
    }

    pub fn init(arena: Allocator, input: []const u8) Allocator.Error!DirectWhitespaceStream {
        return .{ .input = input, .lowercase = try arena.alloc(u8, input.len) };
    }

    // Each set bit identifies an ASCII separator. Normalize the same bytes
    // while they are in registers; non-ASCII bytes pass through unchanged.
    fn classify(input: *const [16]u8, output: *[16]u8) u16 {
        const V = @Vector(16, u8);
        const v: V = input.*;
        const controls = v -% @as(V, @splat('\t'));
        const spaces = @as(u16, @bitCast(controls <= @as(V, @splat('\r' - '\t')))) | @as(u16, @bitCast(v == @as(V, @splat(' '))));
        const upper = (v -% @as(V, @splat('A'))) <= @as(V, @splat('Z' - 'A'));
        output.* = v | @select(u8, upper, @as(V, @splat('a' - 'A')), @as(V, @splat(0)));
        return if (@import("builtin").cpu.arch.endian() == .little) spaces else @bitReverse(spaces);
    }

    // A transition from the preceding byte marks either token start or end.
    // Carry its class across blocks, including blocks with no transitions.
    fn boundary(self: *DirectWhitespaceStream) usize {
        while (self.boundaries == 0) {
            if (self.scanned == self.input.len) return self.input.len;
            self.base = self.scanned;
            const n = @min(@bitSizeOf(@TypeOf(self.boundaries)), self.input.len - self.base);
            var spaces: u64 = 0;
            var i: usize = 0;
            while (i + 16 <= n) : (i += 16) {
                spaces |= @as(u64, classify(self.input[self.base + i ..][0..16], self.lowercase[self.base + i ..][0..16])) << @intCast(i);
            }
            while (i < n) : (i += 1) {
                const ch = self.input[self.base + i];
                spaces |= @as(u64, @intFromBool(std.ascii.isWhitespace(ch))) << @intCast(i);
                self.lowercase[self.base + i] = std.ascii.toLower(ch);
            }
            self.boundaries = spaces ^ ((spaces << 1) | self.preceding_space);
            if (n < @bitSizeOf(@TypeOf(self.boundaries))) self.boundaries &= (@as(u64, 1) << @intCast(n)) - 1;
            self.preceding_space = @truncate(spaces >> @intCast(n - 1));
            self.scanned += n;
        }
        const idx = self.base + @ctz(self.boundaries);
        self.boundaries &= self.boundaries - 1;
        return idx;
    }
    pub fn next(self: *DirectWhitespaceStream) ?Token {
        const start = self.boundary();
        if (start == self.input.len) return null;
        const end = self.boundary();
        return .{ .text = self.lowercase[start..end], .start = @intCast(start), .end = @intCast(end) };
    }
};

test "whitespace term length proof covers separators at the limit" {
    const fits = DirectWhitespaceStream.termsFit;
    try std.testing.expect(fits("abc\x0bdef", 3));
    try std.testing.expect(fits("a bc de", 2));
    try std.testing.expect(!fits("a\tabcd", 3));
    try std.testing.expect(!fits("abcd ", 3));
    try std.testing.expect(fits("  ", 0));
    try std.testing.expect(!fits("x", 0));
}

pub const english_analyzer: Analyzer = .{
    .name = "english",
    .tokenizer = StandardTokenizer.factory,
    .filters = &.{
        LowerCaseFilter.factory,
        StopWordFilter.staticFactory(&snowball.english_stop_words),
        snowball.SnowballFilter.factoryFor(.english),
    },
};

pub const german_analyzer: Analyzer = .{
    .name = "german",
    .tokenizer = StandardTokenizer.factory,
    .filters = &.{
        UnicodeLowerCaseFilter.factory,
        StopWordFilter.staticFactory(&snowball.german_stop_words),
        snowball.SnowballFilter.factoryFor(.german),
    },
};

pub const french_analyzer: Analyzer = .{
    .name = "french",
    .tokenizer = StandardTokenizer.factory,
    .filters = &.{
        UnicodeLowerCaseFilter.factory,
        StopWordFilter.staticFactory(&snowball.french_stop_words),
        snowball.SnowballFilter.factoryFor(.french),
    },
};

pub const spanish_analyzer: Analyzer = .{
    .name = "spanish",
    .tokenizer = StandardTokenizer.factory,
    .filters = &.{
        UnicodeLowerCaseFilter.factory,
        StopWordFilter.staticFactory(&snowball.spanish_stop_words),
        snowball.SnowballFilter.factoryFor(.spanish),
    },
};

pub fn isKnownAnalyzer(name: []const u8) bool {
    return std.mem.eql(u8, name, "default") or std.mem.eql(u8, name, "simple") or
        std.mem.eql(u8, name, "keyword") or std.mem.eql(u8, name, "whitespace") or
        std.mem.eql(u8, name, "english") or std.mem.eql(u8, name, "german") or
        std.mem.eql(u8, name, "french") or std.mem.eql(u8, name, "spanish");
}

pub const keyword_analyzer: Analyzer = .{
    .name = "keyword",
    .tokenizer = KeywordTokenizer.factory,
    .filters = &.{},
};

/// 기본 체인(Standard→CjkBigram→Lower)의 직접 구성 스트림.
/// vtable 호출이 토큰마다 3번 발생하는 것을 정적 디스패치로 대체한다 —
/// 색인 핫루프(문서당 수백 토큰)의 프로파일 18%.
pub const DirectDefaultStream = struct {
    tok: StandardTokenizer,
    // CJK 런 상태
    run: []const u8 = &.{},
    rune_offsets: []u32,
    run_runes: usize = 0,
    run_next: usize = 0,
    buf: []u8,
    run_start: u32 = 0,

    pub fn init(arena: Allocator, input: []const u8) Allocator.Error!*DirectDefaultStream {
        const self = try arena.create(DirectDefaultStream);
        errdefer arena.destroy(self);
        const buf = try arena.alloc(u8, input.len);
        errdefer arena.free(buf);
        self.* = .{ .tok = .{ .input = input }, .buf = buf, .rune_offsets = try arena.alloc(u32, input.len / 3 + 1) };
        return self;
    }

    /// 다음 토큰. token.text는 다음 호출까지 유효.
    pub fn next(self: *DirectDefaultStream) ?Token {
        while (true) {
            // 1) 진행 중 CJK 런 — bigram 방출이 원시 스캔에 우선한다
            if (self.run_runes > 0) {
                if (self.run_runes == 1) {
                    if (self.run_next == 0) {
                        self.run_next = 1;
                        return .{ .text = self.run, .increment = 1, .start = self.run_start, .end = self.run_start + @as(u32, @intCast(self.run.len)) };
                    }
                } else if (self.run_next <= self.run_runes - 2) {
                    const k = self.run_next;
                    self.run_next += 1;
                    const sb = self.rune_offsets[k];
                    const eb = self.rune_offsets[k + 2];
                    return .{ .text = self.run[sb..eb], .increment = 1, .start = self.run_start + sb, .end = self.run_start + eb };
                }
                self.run_runes = 0;
                self.run_next = 0;
            }
            // 2) 토크나이저에서 다음 원시 토큰
            const raw = self.tok.scanRaw() orelse return null;
            if (isCjkRun(raw.text)) {
                self.loadRun(raw.text, raw.start);
                continue; // 루프 상단에서 bigram 방출
            }
            // ASCII 소문자화 + 반환
            var needs = false;
            for (raw.text) |c| {
                if (c >= 'A' and c <= 'Z') needs = true;
            }
            if (needs) {
                for (raw.text, 0..) |c, i| self.buf[i] = std.ascii.toLower(c);
                return .{ .text = self.buf[0..raw.text.len], .increment = 1, .start = raw.start, .end = raw.end };
            }
            return raw;
        }
    }

    fn loadRun(self: *DirectDefaultStream, text: []const u8, start: u32) void {
        self.run = text;
        self.run_start = start;
        self.run_runes = 0;
        self.run_next = 0;
        var off: u32 = 0;
        var i: usize = 0;
        while (i < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
            if (i + len > text.len) break;
            if (self.run_runes + 1 >= self.rune_offsets.len) break;
            self.rune_offsets[self.run_runes] = off;
            off += @intCast(len);
            self.run_runes += 1;
            i += len;
        }
        self.rune_offsets[self.run_runes] = off;
    }
};

/// 필드 정의에서 애널라이저 조회. string 필드는 항상 keyword.
pub fn forFieldDef(analyzer_name: []const u8, is_string: bool) *const Analyzer {
    if (is_string) return &keyword_analyzer;
    if (std.mem.eql(u8, analyzer_name, "whitespace")) return &whitespace_analyzer;
    if (std.mem.eql(u8, analyzer_name, "simple")) return &simple_analyzer;
    if (std.mem.eql(u8, analyzer_name, "keyword")) return &keyword_analyzer;
    if (std.mem.eql(u8, analyzer_name, "english")) return &english_analyzer;
    if (std.mem.eql(u8, analyzer_name, "german")) return &german_analyzer;
    if (std.mem.eql(u8, analyzer_name, "french")) return &french_analyzer;
    if (std.mem.eql(u8, analyzer_name, "spanish")) return &spanish_analyzer;
    return &default_analyzer;
}

pub const TokenizerKind = enum { standard, whitespace, keyword, external };
pub const FilterKind = enum {
    ascii_lowercase,
    cjk_bigram,
    stop,
    unicode_simple_lowercase_16,
    nfc_16,
    nfd_16,
    nfkc_16,
    nfkd_16,
    unicode_full_casefold_16,
    stop_english,
    stop_german,
    stop_french,
    stop_spanish,
    snowball_english,
    snowball_german,
    snowball_french,
    snowball_spanish,
    ngram,
    edge_ngram,
    word_delimiter,
};
/// Persisted ordered built-in components; not an arbitrary native plugin registry.
pub const Chain = struct {
    tokenizer: TokenizerKind,
    filters: []const FilterKind = &.{},
    char_filters: []const char_filter.Config = &.{},
    external_tokenizer: ?ProviderSpec = null,
    ngram: ?token_filters.NgramConfig = null,
    edge_ngram: ?token_filters.NgramConfig = null,
    word_delimiter: ?token_filters.WordDelimiterConfig = null,

    pub fn clone(self: Chain, a: Allocator) Allocator.Error!Chain {
        const filters = try a.dupe(FilterKind, self.filters);
        errdefer a.free(filters);
        const chars = try char_filter.clone(a, self.char_filters);
        errdefer char_filter.deinit(a, chars);
        return .{
            .tokenizer = self.tokenizer,
            .filters = filters,
            .char_filters = chars,
            .external_tokenizer = if (self.external_tokenizer) |spec| .{ .id = try a.dupe(u8, spec.id), .version = spec.version } else null,
            .ngram = self.ngram,
            .edge_ngram = self.edge_ngram,
            .word_delimiter = self.word_delimiter,
        };
    }
    pub fn deinit(self: Chain, a: Allocator) void {
        a.free(self.filters);
        char_filter.deinit(a, self.char_filters);
        if (self.external_tokenizer) |spec| a.free(spec.id);
    }
};

pub fn normalizationForm(kind: FilterKind) ?unicode_normalization_mod.Form {
    return switch (kind) {
        .nfc_16 => .nfc,
        .nfd_16 => .nfd,
        .nfkc_16 => .nfkc,
        .nfkd_16 => .nfkd,
        else => null,
    };
}
pub fn hasNormalization(chain: ?Chain) bool {
    if (chain) |c| if (c.char_filters.len != 0) return true;
    if (chain) |c| for (c.filters) |kind| {
        if (normalizationForm(kind) != null or kind == .unicode_full_casefold_16) return true;
    };
    return false;
}
/// Multi-term literals use only normalization/case filters, in their configured order.
pub fn normalizeWithProvider(a: Allocator, input: []const u8, chain: ?Chain, normalizer: ?Normalizer) AnalysisError![]u8 {
    if (input.len > 16 * 1024 * 1024) return error.NormalizationTooLarge;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const mapped = try char_filter.apply(scratch.allocator(), input, if (chain) |c| c.char_filters else &.{});
    var result = if (normalizer) |n| try n.invoke(a, mapped.text) else try a.dupe(u8, mapped.text);
    errdefer a.free(result);
    if (result.len > 16 * 1024 * 1024) return error.NormalizationTooLarge;
    if (!std.unicode.utf8ValidateSlice(result)) return error.ExternalAnalyzerFailure;
    if (chain) |c| for (c.filters) |kind| {
        if (normalizationForm(kind)) |form| {
            const next = try unicode_normalization_mod.normalize(a, result, form, .{});
            a.free(result);
            result = next;
        } else if (kind == .unicode_full_casefold_16) {
            const next = try unicode_casefold_mod.fold(a, result, 16 * 1024 * 1024);
            a.free(result);
            result = next;
        } else if (kind == .unicode_simple_lowercase_16) {
            const next = try unicode_lower_mod.alloc(a, result, true);
            a.free(result);
            result = next;
        } else if (kind == .ascii_lowercase) {
            for (result) |*byte| byte.* = std.ascii.toLower(byte.*);
        }
    };
    return result;
}

pub fn hasUnicodeLowercase(chain: ?Chain) bool {
    return if (chain) |c| std.mem.indexOfScalar(FilterKind, c.filters, .unicode_simple_lowercase_16) != null else false;
}

pub fn usesUnicodeLowercase(name: []const u8, is_string: bool, chain: ?Chain) bool {
    if (is_string) return false;
    if (chain != null) return hasUnicodeLowercase(chain);
    return std.mem.eql(u8, name, "german") or
        std.mem.eql(u8, name, "french") or
        std.mem.eql(u8, name, "spanish");
}

pub fn normalizeNonAsciiForField(a: Allocator, input: []const u8, name: []const u8, is_string: bool, chain: ?Chain) Allocator.Error![]u8 {
    return if (usesUnicodeLowercase(name, is_string, chain)) unicode_lower_mod.alloc(a, input, false) else a.dupe(u8, input);
}

pub fn normalizesLowercase(name: []const u8, is_string: bool, chain: ?Chain) bool {
    if (is_string) return false;
    if (chain) |c| return std.mem.indexOfScalar(FilterKind, c.filters, .ascii_lowercase) != null or hasUnicodeLowercase(chain);
    return !std.mem.eql(u8, name, "keyword");
}

/// Immutable plan borrowing schema-owned slices and provider context. The returned
/// Analyzer must not outlive that schema; the allocator is not retained.
pub fn configured(_: Allocator, name: []const u8, is_string: bool, stops: []const []const u8, chain: ?Chain) AnalysisError!Analyzer {
    if (chain) |c| {
        return .{
            .name = name,
            .tokenizer = switch (c.tokenizer) {
                .standard => StandardTokenizer.factory,
                .whitespace => WhitespaceTokenizer.factory,
                .keyword => KeywordTokenizer.factory,
                .external => return error.MissingAnalyzerProvider,
            },
            .filter_kinds = c.filters,
            .stop_words = stops,
            .char_filters = c.char_filters,
            .ngram = c.ngram,
            .edge_ngram = c.edge_ngram,
            .word_delimiter = c.word_delimiter,
        };
    }
    const base = forFieldDef(name, is_string);
    if (stops.len == 0) return base.*;
    var result = base.*;
    result.filter_kinds = &.{.stop};
    result.stop_words = stops;
    return result;
}

/// 절대 위치가 붙은 토큰 (increment 누적 결과).
pub const PositionedToken = struct {
    text: []const u8,
    pos: u32,
    position_length: u32 = 1,
    start: u32,
    end: u32,
};

/// 편의: 모든 토큰을 arena에 복사하고 increment를 누적해 절대 위치를 붙인다.
pub fn tokenizeAll(arena: Allocator, analyzer: *const Analyzer, input: []const u8) AnalysisError![]PositionedToken {
    var list: std.ArrayList(PositionedToken) = .empty;
    errdefer list.deinit(arena);
    var ts = try analyzer.tokenStream(arena, input);
    var acc: u32 = 0;
    while (ts.next()) {
        acc = std.math.add(u32, acc, ts.token.increment) catch return error.TooManyPositions;
        if (acc == 0 or ts.token.position_length == 0) return error.TooManyPositions;
        _ = std.math.add(u32, acc - 1, ts.token.position_length) catch return error.TooManyPositions;
        try list.append(arena, .{
            .text = try arena.dupe(u8, ts.token.text),
            .pos = acc - 1, // Lucene 규약: pos = -1 + Σincrements
            .position_length = ts.token.position_length,
            .start = ts.token.start,
            .end = ts.token.end,
        });
    }
    const final = ts.end() catch |err| switch (err) {
        error.TooManyPositions => return error.TooManyPositions,
        error.StreamNotExhausted => unreachable,
        error.ExternalAnalyzerFailure => return error.ExternalAnalyzerFailure,
        error.UnsupportedTokenGraph => return error.UnsupportedTokenGraph,
    };
    _ = std.math.add(u32, acc, final.increment) catch return error.TooManyPositions;
    return list.toOwnedSlice(arena);
}

// ---------------------------------------------------------------------------
// 테스트
// ---------------------------------------------------------------------------

test "standard tokenizer: words, cjk runs, offsets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const toks = try tokenizeAll(arena, &.{
        .name = "t",
        .tokenizer = StandardTokenizer.factory,
    }, "Hello, World! 한국어 cafés");
    // Hello / World / 한국어(런 통째) / cafés
    try std.testing.expectEqual(@as(usize, 4), toks.len);
    try std.testing.expectEqualStrings("Hello", toks[0].text);
    try std.testing.expectEqual(@as(u32, 0), toks[0].start);
    try std.testing.expectEqual(@as(u32, 5), toks[0].end);
    try std.testing.expectEqualStrings("World", toks[1].text);
    try std.testing.expectEqualStrings("한국어", toks[2].text);
    try std.testing.expectEqual(@as(u32, 14), toks[2].start); // 원본 오프셋
    try std.testing.expectEqualStrings("cafés", toks[3].text);
    try std.testing.expectEqual(@as(u32, 3), toks[3].pos);
}

test "default analyzer: bigram + lowercase (기존 토크나이저와 동일 결과)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const toks = try tokenizeAll(arena, &default_analyzer, "Zig로 한국어 검색엔진");
    const expected = [_][]const u8{ "zig", "로", "한국", "국어", "검색", "색엔", "엔진" };
    try std.testing.expectEqual(expected.len, toks.len);
    for (expected, 0..) |e, i| {
        try std.testing.expectEqualStrings(e, toks[i].text);
        try std.testing.expectEqual(@as(u32, @intCast(i)), toks[i].pos);
    }
}

test "simple analyzer: bigram 없음" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const toks = try tokenizeAll(arena, &simple_analyzer, "한국어 Zig");
    // 한국어(통째) zig
    try std.testing.expectEqual(@as(usize, 2), toks.len);
    try std.testing.expectEqualStrings("한국어", toks[0].text);
    try std.testing.expectEqualStrings("zig", toks[1].text);
}

test "keyword analyzer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const toks = try tokenizeAll(arena, &keyword_analyzer, "Hello, World");
    try std.testing.expectEqual(@as(usize, 1), toks.len);
    try std.testing.expectEqualStrings("Hello, World", toks[0].text);
}

test "stopword filter: 갭 유지" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const words: []const []const u8 = &.{ "the", "is" };
    const a = Analyzer{
        .name = "stop",
        .tokenizer = StandardTokenizer.factory,
        .filters = &.{ LowerCaseFilter.factory, StopWordFilter.factory(&words) },
    };
    const toks = try tokenizeAll(arena, &a, "The quick brown fox is gone");
    // quick(1) brown(2) fox(3) gone(5+) — The(0)와 is(4) 자리는 갭
    try std.testing.expectEqual(@as(usize, 4), toks.len);
    try std.testing.expectEqualStrings("quick", toks[0].text);
    try std.testing.expectEqual(@as(u32, 1), toks[0].pos);
    try std.testing.expectEqualStrings("gone", toks[3].text);
    // The(증분1)+quick → quick.pos=1; is 제거로 gone의 increment=2 → gone.pos = 3+2 = 5
    try std.testing.expectEqual(@as(u32, 5), toks[3].pos);
}

test "analysis end state preserves trailing stops and propagates through filter chains" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const words: []const []const u8 = &.{"the"};
    const analyzer = Analyzer{ .name = "end-test", .tokenizer = StandardTokenizer.factory, .filters = &.{ StopWordFilter.factory(&words), CjkBigramFilter.factory, LowerCaseFilter.factory } };
    var stream = try analyzer.tokenStream(arena.allocator(), "the 한국어 the the  ");
    try std.testing.expectError(error.StreamNotExhausted, stream.end());
    try std.testing.expect(stream.next());
    try std.testing.expectEqualStrings("한국", stream.token.text);
    try std.testing.expectEqual(@as(u32, 2), stream.token.increment);
    try std.testing.expect(stream.next());
    try std.testing.expectEqual(@as(u32, 1), stream.token.increment);
    try std.testing.expect(!stream.next());
    const final = try stream.end();
    try std.testing.expectEqual(@as(u32, "the 한국어 the the  ".len), final.offset);
    try std.testing.expectEqual(@as(u32, 2), final.increment);
    try std.testing.expect(!stream.next());
    try std.testing.expectEqualDeep(final, try stream.end());
    var empty = try analyzer.tokenStream(arena.allocator(), "the the ");
    try std.testing.expect(!empty.next());
    try std.testing.expectEqual(@as(u32, 2), (try empty.end()).increment);
    try std.testing.expectEqual(@as(u32, 8), (try empty.end()).offset);
}

test "normalization filter composition expansion offsets and explicit errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const analyzer = try configured(a, "default", false, &.{}, .{ .tokenizer = .whitespace, .filters = &.{ .nfkc_16, .ascii_lowercase, .cjk_bigram } });
    const tokens = try tokenizeAll(a, &analyzer, "Ａ ㍿ ﬃ");
    try std.testing.expectEqual(@as(usize, 5), tokens.len);
    const expected = [_][]const u8{ "a", "株式", "式会", "会社", "ffi" };
    for (tokens, expected) |token, text| try std.testing.expectEqualStrings(text, token.text);
    for (tokens[1..4]) |token| {
        try std.testing.expectEqual(@as(u32, 4), token.start);
        try std.testing.expectEqual(@as(u32, 7), token.end);
    }
    const nfd = try configured(a, "default", false, &.{}, .{ .tokenizer = .keyword, .filters = &.{ .nfd_16, .unicode_simple_lowercase_16 } });
    var stream = try nfd.tokenStream(a, "É");
    try std.testing.expect(stream.next());
    try std.testing.expectEqualStrings("e\u{301}", stream.token.text);
    try std.testing.expectEqual(@as(u32, 2), stream.token.end);
    try std.testing.expect(!stream.next());
    try std.testing.expectEqual(@as(u32, 2), (try stream.end()).offset);
    try std.testing.expectError(error.InvalidUtf8, nfd.tokenStream(a, "\xff"));
}

test "full case folding filter composes with normalization and stop end state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const chain: Chain = .{ .tokenizer = .whitespace, .filters = &.{ .nfkc_16, .unicode_full_casefold_16, .stop } };
    const analyzer = try configured(a, "default", false, &.{"strasse"}, chain);
    var stream = try analyzer.tokenStream(a, "İ Straße");
    try std.testing.expect(stream.next());
    try std.testing.expectEqualStrings("i\u{307}", stream.token.text);
    try std.testing.expectEqual(@as(u32, 2), stream.token.end);
    try std.testing.expect(!stream.token.exact_byte_offsets);
    try std.testing.expect(!stream.next());
    const final = try stream.end();
    try std.testing.expectEqual(@as(u32, 1), final.increment);
    try std.testing.expectEqual(@as(u32, "İ Straße".len), final.offset);
    try std.testing.expectEqualStrings("strasse", try normalizeWithProvider(a, "ＳＴＲＡẞＥ", chain, null));
    try std.testing.expectError(error.InvalidUtf8, analyzer.tokenStream(a, "\xff"));
}

test "analysis position failures propagate through filters and token collection" {
    const Source = struct {
        items: []const Token,
        cursor: usize = 0,
        terminal: u32 = 0,
        fn create(ctx: ?*anyopaque, _: Allocator, _: []const u8, _: ?TokenStream) AnalysisError!TokenStream {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.cursor = 0;
            return .{ .ctx = self, .nextFn = next, .endFn = finish };
        }
        fn next(ctx: *anyopaque, stream: *TokenStream) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.cursor == self.items.len) return false;
            stream.token = self.items[self.cursor];
            self.cursor += 1;
            return true;
        }
        fn finish(ctx: *anyopaque) error{TooManyPositions}!EndState {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return .{ .offset = 0, .increment = self.terminal };
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source = Source{ .items = &.{ .{ .text = "stop", .increment = std.math.maxInt(u32) }, .{ .text = "stop" } } };
    const words: []const []const u8 = &.{"stop"};
    const filters = [_]StreamFactory{ StopWordFilter.factory(&words), LowerCaseFilter.factory };
    const analyzer: Analyzer = .{ .name = "synthetic", .tokenizer = .{ .ctx = &source, .createFn = Source.create }, .filters = &filters };
    var stream = try analyzer.tokenStream(a, "");
    try std.testing.expect(!stream.next());
    try std.testing.expectError(error.TooManyPositions, stream.end());
    try std.testing.expectError(error.TooManyPositions, stream.end());
    try std.testing.expectError(error.TooManyPositions, tokenizeAll(a, &analyzer, ""));
    source.items = &.{ .{ .text = "stop", .increment = std.math.maxInt(u32) }, .{ .text = "keep" } };
    try std.testing.expectError(error.TooManyPositions, tokenizeAll(a, &analyzer, ""));
    const direct: Analyzer = .{ .name = "synthetic", .tokenizer = .{ .ctx = &source, .createFn = Source.create } };
    try std.testing.expectError(error.TooManyPositions, tokenizeAll(a, &direct, ""));
    source.items = &.{.{ .text = "keep", .increment = 0 }};
    try std.testing.expectError(error.TooManyPositions, tokenizeAll(a, &direct, ""));
    source.items = &.{.{ .text = "keep", .increment = std.math.maxInt(u32) }};
    source.terminal = 1;
    try std.testing.expectError(error.TooManyPositions, tokenizeAll(a, &direct, ""));
    source.items = &.{ .{ .text = "a" }, .{ .text = "b", .increment = 0 } };
    source.terminal = 0;
    const stacked = try tokenizeAll(a, &direct, "");
    try std.testing.expectEqual(@as(u32, 0), stacked[0].pos);
    try std.testing.expectEqual(@as(u32, 0), stacked[1].pos);
    try std.testing.expectError(error.InvalidUtf8, default_analyzer.tokenStream(a, "\xff"));
}

test "CJK bigram preserves graph edges or rejects topology-changing splits through filters" {
    const Source = struct {
        token: Token,
        done: bool = false,
        fn create(ctx: ?*anyopaque, _: Allocator, _: []const u8, _: ?TokenStream) AnalysisError!TokenStream {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.done = false;
            return .{ .ctx = self, .nextFn = next, .final_offset = self.token.end };
        }
        fn next(ctx: *anyopaque, stream: *TokenStream) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.done) return false;
            self.done = true;
            stream.token = self.token;
            return true;
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const words: []const []const u8 = &.{};
    const filters = [_]StreamFactory{ CjkBigramFilter.factory, LowerCaseFilter.factory, StopWordFilter.factory(&words) };
    var source = Source{ .token = .{} };
    const analyzer = Analyzer{ .name = "graph-cjk", .tokenizer = .{ .ctx = &source, .createFn = Source.create }, .filters = &filters };
    for ([_][]const u8{ "中", "中文", "ASCII" }) |text| {
        source.token = .{ .text = text, .position_length = 3, .increment = 2, .start = 0, .end = @intCast(text.len) };
        const tokens = try tokenizeAll(a, &analyzer, text);
        try std.testing.expectEqual(@as(usize, 1), tokens.len);
        try std.testing.expectEqual(@as(u32, 3), tokens[0].position_length);
        try std.testing.expectEqual(@as(u32, 1), tokens[0].pos);
        try std.testing.expectEqual(@as(u32, @intCast(text.len)), tokens[0].end);
    }
    source.token = .{ .text = "中文語", .position_length = 3, .end = 9 };
    var stream = try analyzer.tokenStream(a, "中文語");
    try std.testing.expect(!stream.next());
    try std.testing.expectError(error.UnsupportedTokenGraph, stream.end());
    try std.testing.expectError(error.UnsupportedTokenGraph, stream.end());
    try std.testing.expectError(error.UnsupportedTokenGraph, tokenizeAll(a, &analyzer, "中文語"));
    source.token.position_length = 1;
    const linear = try tokenizeAll(a, &analyzer, "中文語");
    try std.testing.expectEqual(@as(usize, 2), linear.len);
    try std.testing.expectEqualStrings("中文", linear[0].text);
    try std.testing.expectEqualStrings("文語", linear[1].text);
    try std.testing.expectEqual(@as(u32, 1), linear[1].pos);
}

test "ZS-361 CjkBigramFilter safely passes through mixed 1/2/3/4-byte UTF-8 and malformed tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const filters = [_]StreamFactory{CjkBigramFilter.factory};
    const ws_cjk = Analyzer{ .name = "ws-cjk", .tokenizer = WhitespaceTokenizer.factory, .filters = &filters };
    const kw_cjk = Analyzer{ .name = "kw-cjk", .tokenizer = KeywordTokenizer.factory, .filters = &filters };

    // Mixed tokens starting with CJK previously overflowed `rune_offsets` (len / 3 + 1).
    const mixed_cases = [_][]const u8{
        "한a",
        "한abcde",
        "한éa\xf0\xa0\x80\x80", // 3B + 2B + 1B + 4B CJK Ext-B
        "中1234567890",
    };
    for (mixed_cases) |text| {
        try std.testing.expect(!isCjkRun(text));
        const t1 = try tokenizeAll(a, &ws_cjk, text);
        try std.testing.expectEqual(@as(usize, 1), t1.len);
        try std.testing.expectEqualStrings(text, t1[0].text);
        const t2 = try tokenizeAll(a, &kw_cjk, text);
        try std.testing.expectEqual(@as(usize, 1), t2.len);
        try std.testing.expectEqualStrings(text, t2[0].text);
    }
    try std.testing.expect(!isCjkRun("한\xff\xfe"));
    try std.testing.expectError(error.InvalidUtf8, tokenizeAll(a, &ws_cjk, "한\xff\xfe"));

    // Pure CJK runs (including 4-byte Ext-B) still produce exact overlapping bigrams.
    const pure = try tokenizeAll(a, &ws_cjk, "한국어 \xf0\xa0\x80\x80\xf0\xa0\x80\x81\xf0\xa0\x80\x82");
    try std.testing.expectEqual(@as(usize, 4), pure.len);
    try std.testing.expectEqualStrings("한국", pure[0].text);
    try std.testing.expectEqualStrings("국어", pure[1].text);
    try std.testing.expectEqualStrings("\xf0\xa0\x80\x80\xf0\xa0\x80\x81", pure[2].text);
    try std.testing.expectEqualStrings("\xf0\xa0\x80\x81\xf0\xa0\x80\x82", pure[3].text);
}

test "ZS-363 repeated UnicodeLowerCaseFilter avoids exponential buffer amplification" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const repeated = [_]FilterKind{
        .unicode_simple_lowercase_16, .unicode_simple_lowercase_16, .unicode_simple_lowercase_16, .unicode_simple_lowercase_16,
        .unicode_simple_lowercase_16, .unicode_simple_lowercase_16, .unicode_simple_lowercase_16, .unicode_simple_lowercase_16,
        .unicode_simple_lowercase_16, .unicode_simple_lowercase_16, .unicode_simple_lowercase_16, .unicode_simple_lowercase_16,
        .unicode_simple_lowercase_16, .unicode_simple_lowercase_16, .unicode_simple_lowercase_16, .unicode_simple_lowercase_16,
    };
    const analyzer = try configured(a, "rep", false, &.{}, .{ .tokenizer = .whitespace, .filters = &repeated });
    var stream = try analyzer.tokenStream(a, "Hello Ⱥ");
    try std.testing.expect(stream.max_token_bytes < 64);
    try std.testing.expect(stream.next());
    try std.testing.expectEqualStrings("hello", stream.token.text);
    try std.testing.expect(stream.next());
    try std.testing.expectEqualStrings("ⱥ", stream.token.text);
    try std.testing.expect(!stream.next());

    const interleaved = [_]FilterKind{
        .unicode_simple_lowercase_16, .snowball_english, .unicode_simple_lowercase_16, .snowball_english,
        .unicode_simple_lowercase_16, .nfc_16,           .unicode_simple_lowercase_16, .nfkc_16,
    };
    const analyzer2 = try configured(a, "mix", false, &.{}, .{ .tokenizer = .whitespace, .filters = &interleaved });
    const toks = try tokenizeAll(a, &analyzer2, "Running Ⱥ");
    try std.testing.expectEqual(@as(usize, 2), toks.len);
    try std.testing.expectEqualStrings("run", toks[0].text);
    try std.testing.expectEqualStrings("ⱥ", toks[1].text);
}

test "ZS-381 CjkBigramFilter rejects stacked tokens after expansion and clamps exact_byte_offsets across ProviderGuard" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Stacked token (inc == 0) immediately after expanded 3+ rune CJK run must fail closed.
    const SeqSource = struct {
        tokens: []const Token,
        idx: usize = 0,
        fn factory(self: *@This()) StreamFactory {
            return .{ .ctx = self, .createFn = create };
        }
        fn create(ctx: ?*anyopaque, _: Allocator, _: []const u8, _: ?TokenStream) AnalysisError!TokenStream {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.idx = 0;
            return .{ .ctx = s, .nextFn = next, .max_token_bytes = 64 };
        }
        fn next(ctx: *anyopaque, out: *TokenStream) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (s.idx >= s.tokens.len) return false;
            out.token = s.tokens[s.idx];
            s.idx += 1;
            return true;
        }
    };

    const filters = [_]StreamFactory{CjkBigramFilter.factory};
    var stacked_cjk = SeqSource{ .tokens = &.{
        .{ .text = "北京大学", .increment = 1, .position_length = 1, .start = 0, .end = 12 },
        .{ .text = "北京", .increment = 0, .position_length = 1, .start = 0, .end = 6 },
    } };
    const an_stacked = Analyzer{ .name = "stacked-cjk", .tokenizer = stacked_cjk.factory(), .filters = &filters };
    try std.testing.expectError(error.UnsupportedTokenGraph, tokenizeAll(a, &an_stacked, "北京大学"));

    var stacked_ascii = SeqSource{ .tokens = &.{
        .{ .text = "北京大学", .increment = 1, .position_length = 1, .start = 0, .end = 12 },
        .{ .text = "pku", .increment = 0, .position_length = 1, .start = 0, .end = 12 },
    } };
    const an_ascii = Analyzer{ .name = "stacked-ascii", .tokenizer = stacked_ascii.factory(), .filters = &filters };
    try std.testing.expectError(error.UnsupportedTokenGraph, tokenizeAll(a, &an_ascii, "北京大学"));

    // Following non-stacked token resets prev_expanded so later stacked tokens remain valid.
    var reset_ok = SeqSource{ .tokens = &.{
        .{ .text = "北京大学", .increment = 1, .position_length = 1, .start = 0, .end = 12 },
        .{ .text = "foo", .increment = 1, .position_length = 1, .start = 12, .end = 15 },
        .{ .text = "bar", .increment = 0, .position_length = 1, .start = 12, .end = 15 },
    } };
    const an_reset = Analyzer{ .name = "reset-ok", .tokenizer = reset_ok.factory(), .filters = &filters };
    const reset_toks = try tokenizeAll(a, &an_reset, "北京大学foo");
    try std.testing.expectEqual(@as(usize, 5), reset_toks.len);
    try std.testing.expectEqual(@as(u32, 3), reset_toks[3].pos);
    try std.testing.expectEqual(@as(u32, 3), reset_toks[4].pos);

    // 2. External provider claiming exact_byte_offsets=true on normalized/expanded CJK text must be clamped
    // by ProviderGuard and CjkBigramFilter so bigram offsets stay within the original input span.
    var ext_src = SeqSource{ .tokens = &.{
        .{ .text = "한국어", .increment = 1, .position_length = 1, .start = 1, .end = 4, .exact_byte_offsets = true },
    } };
    const an_ext = Analyzer{
        .name = "ext-cjk",
        .tokenizer = WhitespaceTokenizer.factory,
        .external_tokenizer = ext_src.factory(),
        .filters = &filters,
    };
    const ext_toks = try tokenizeAll(a, &an_ext, "a한");
    try std.testing.expectEqual(@as(usize, 2), ext_toks.len);
    for (ext_toks) |tok| {
        try std.testing.expectEqual(@as(u32, 1), tok.start);
        try std.testing.expectEqual(@as(u32, 4), tok.end);
    }

    // 3. OffsetCorrection clears exact_byte_offsets when collapsing non-empty token onto zero-width span.
    var zero_span = SeqSource{ .tokens = &.{
        .{ .text = "한국어", .increment = 1, .position_length = 1, .start = 0, .end = 0, .exact_byte_offsets = true },
    } };
    const char_maps = [_]char_filter.Mapping{.{ .from = "x", .to = "y" }};
    const cfilters = [_]char_filter.Config{.{ .mappings = &char_maps }};
    const an_cf_direct = Analyzer{
        .name = "cf-zero-span-direct",
        .tokenizer = zero_span.factory(),
        .char_filters = &cfilters,
    };
    var cf_direct_stream = try an_cf_direct.tokenStream(a, "x");
    try std.testing.expect(cf_direct_stream.next());
    try std.testing.expect(!cf_direct_stream.token.exact_byte_offsets);
    try std.testing.expect(!cf_direct_stream.next());
    const an_cf = Analyzer{
        .name = "cf-zero-span",
        .tokenizer = zero_span.factory(),
        .char_filters = &cfilters,
        .filters = &filters,
    };
    const cf_toks = try tokenizeAll(a, &an_cf, "x");
    try std.testing.expectEqual(@as(usize, 2), cf_toks.len);
    for (cf_toks) |tok| {
        try std.testing.expectEqual(@as(u32, 0), tok.start);
        try std.testing.expectEqual(@as(u32, 0), tok.end);
    }

    // 4. ZS-394: expanding a token inside an active covering edge (position_length > 1)
    // must fail closed with UnsupportedTokenGraph instead of splicing the covering edge.
    const wd_cjk = try configured(a, "default", false, &.{}, .{
        .tokenizer = .whitespace,
        .filters = &.{ .word_delimiter, .cjk_bigram },
        .word_delimiter = .{ .preserve_original = true },
    });
    try std.testing.expectError(error.UnsupportedTokenGraph, tokenizeAll(a, &wd_cjk, "a-한국어 b"));
    // Once the covering edge finishes (next token starts at/after end vertex), expansion succeeds.
    const wd_cjk_ok = try tokenizeAll(a, &wd_cjk, "a-한 한국어");
    try std.testing.expectEqual(@as(usize, 5), wd_cjk_ok.len);
    try std.testing.expectEqualStrings("한국", wd_cjk_ok[3].text);
    try std.testing.expectEqual(@as(u32, 2), wd_cjk_ok[3].pos);
    try std.testing.expectEqualStrings("국어", wd_cjk_ok[4].text);
    try std.testing.expectEqual(@as(u32, 3), wd_cjk_ok[4].pos);
}
