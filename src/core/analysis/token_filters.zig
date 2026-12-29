//! Pure-Zig Core Token Filters: `ngram`, `edge_ngram`, and `word_delimiter` (`ZS-323`).
//!
//! Architectural & TokenStream invariants:
//! - 100% pure Zig, zero C dependencies (`AGENTS.md §1`).
//! - Pre-allocates reusable scratch once in `create*()` so `next()` performs
//!   ZERO heap/arena allocations and never fails with `error.OutOfMemory`.
//! - UTF-8 codepoint-safe slicing with exact byte offsets (`exact_byte_offsets`
//!   preserved on true slices, set `false` on synthesized catenations).
//! - Preserves position gaps (`pending_gap`) when tokens emit zero sub-tokens and
//!   propagates trailing gaps and errors cleanly through `end()`.
//! - Enforces explicit per-token DoS bounds (`max_tokens_per_token`) failing closed
//!   with `error.TooManyPositions`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const analysis = @import("analyzer.zig");
const unicode_data = @import("../text/data/unicode_core_data.zig");
const unicode_lower = @import("../text/unicode_lower.zig");

pub const max_gram_limit: u16 = 64;
pub const max_tokens_per_token_limit: u32 = 4096;
pub const max_token_bytes_cap: usize = 16 * 1024 * 1024;

pub const NgramConfig = struct {
    min_gram: u16 = 1,
    max_gram: u16 = 2,
    preserve_original: bool = false,
    /// Per-input-token DoS guard against n-gram explosion.
    max_tokens_per_token: u32 = 256,

    pub const default_ngram: NgramConfig = .{ .min_gram = 1, .max_gram = 2, .preserve_original = false, .max_tokens_per_token = 256 };
    pub const default_edge_ngram: NgramConfig = .{ .min_gram = 1, .max_gram = 10, .preserve_original = false, .max_tokens_per_token = 256 };

    pub fn validate(self: NgramConfig) analysis.AnalysisError!void {
        if (self.min_gram == 0 or self.max_gram < self.min_gram or self.max_gram > max_gram_limit) {
            return error.InvalidAnalyzerConfig;
        }
        if (self.max_tokens_per_token == 0 or self.max_tokens_per_token > max_tokens_per_token_limit) {
            return error.InvalidAnalyzerConfig;
        }
    }
};

pub const WordDelimiterConfig = struct {
    generate_word_parts: bool = true,
    generate_number_parts: bool = true,
    catenate_words: bool = false,
    catenate_numbers: bool = false,
    catenate_all: bool = false,
    split_on_case_change: bool = true,
    split_on_numerics: bool = true,
    stem_english_possessive: bool = true,
    preserve_original: bool = false,
    /// Per-input-token DoS guard against pathological delimiter/case alternations.
    max_tokens_per_token: u32 = 256,

    pub const default: WordDelimiterConfig = .{};

    pub fn validate(self: WordDelimiterConfig) analysis.AnalysisError!void {
        if (self.max_tokens_per_token == 0 or self.max_tokens_per_token > max_tokens_per_token_limit) {
            return error.InvalidAnalyzerConfig;
        }
    }
};

fn finishSource(source: *analysis.TokenStream) analysis.StreamEndError!analysis.EndState {
    return source.end() catch |err| switch (err) {
        error.StreamNotExhausted => unreachable,
        error.TooManyPositions => return error.TooManyPositions,
        error.ExternalAnalyzerFailure => return error.ExternalAnalyzerFailure,
        error.UnsupportedTokenGraph => return error.UnsupportedTokenGraph,
    };
}

// ===========================================================================
// 1. UTF-8 Codepoint `ngram` & `edge_ngram` Filter (Zero-Alloc `next()`)
// ===========================================================================

pub const NgramFilter = struct {
    source: analysis.TokenStream,
    config: NgramConfig,
    edge_only: bool,
    /// Pre-allocated codepoint byte offset table (`rune_offsets.len >= cap + 1`).
    rune_offsets: []u32,
    cur_text: []const u8 = &.{},
    cur_start: u32 = 0,
    cur_end: u32 = 0,
    cur_exact: bool = true,
    cur_increment: u32 = 0,
    cur_pos_len: u32 = 1,
    cur_runes: usize = 0,
    /// Next gram start codepoint index (always 0 when `edge_only == true`).
    gram_start: usize = 0,
    /// Next gram length in codepoints.
    gram_len: usize = 0,
    /// True while emitting grams for `cur_text`.
    active: bool = false,
    /// True once at least one gram has been emitted for `cur_text`.
    emitted_any: bool = false,
    /// True if `preserve_original` still needs to be emitted after grams finish.
    emit_original_after: bool = false,
    /// Accumulated increment gap from source tokens that produced zero grams.
    pending_gap: u32 = 0,
    overflow: bool = false,

    pub fn create(
        arena: Allocator,
        source: analysis.TokenStream,
        config: NgramConfig,
        edge_only: bool,
    ) analysis.AnalysisError!analysis.TokenStream {
        try config.validate();
        const max_bytes = @max(source.max_token_bytes, 64);
        if (max_bytes > max_token_bytes_cap) return error.NormalizationTooLarge;

        // `edge_ngram` only ever slices up to `max_gram` leading codepoints.
        // For full `ngram`, a token with `N` codepoints emits at least `N - min_gram + 1`
        // grams (when `N >= min_gram`), so `N > max_tokens_per_token + max_gram` is
        // mathematically guaranteed to exceed `max_tokens_per_token`.
        const max_tracked_runes: usize = if (edge_only)
            @as(usize, config.max_gram) + 1
        else
            @as(usize, config.max_tokens_per_token) + @as(usize, config.max_gram) + 1;

        const self = try arena.create(NgramFilter);
        errdefer arena.destroy(self);
        const offsets = try arena.alloc(u32, max_tracked_runes + 1);
        errdefer arena.free(offsets);

        self.* = .{
            .source = source,
            .config = config,
            .edge_only = edge_only,
            .rune_offsets = offsets,
        };
        return .{
            .ctx = self,
            .nextFn = next,
            .endFn = finish,
            .final_offset = source.final_offset,
            .max_token_bytes = max_bytes,
            .unicode_lowercased = source.unicode_lowercased,
        };
    }

    fn totalGramsForRunes(self: *const NgramFilter, num_runes: usize, exact_count_known: bool) u64 {
        const min_g: usize = self.config.min_gram;
        const max_g: usize = self.config.max_gram;
        if (self.edge_only) {
            const hi = @min(max_g, num_runes);
            var total: u64 = if (hi >= min_g) @intCast(hi - min_g + 1) else 0;
            if (self.config.preserve_original and (!exact_count_known or num_runes < min_g or num_runes > max_g)) {
                total += 1;
            }
            return total;
        }
        var total: u64 = 0;
        if (num_runes >= min_g) {
            const hi = @min(max_g, num_runes);
            var l: usize = min_g;
            while (l <= hi) : (l += 1) {
                total += @intCast(num_runes - l + 1);
            }
        }
        if (self.config.preserve_original and (num_runes < min_g or num_runes > max_g)) {
            total += 1;
        }
        return total;
    }

    fn loadToken(self: *NgramFilter, tok: analysis.Token) bool {
        if (tok.text.len == 0) {
            self.pending_gap = std.math.add(u32, self.pending_gap, tok.increment) catch {
                self.overflow = true;
                return false;
            };
            return true;
        }

        const cap_runes = self.rune_offsets.len - 1;
        var runes: usize = 0;
        var off: usize = 0;
        var truncated = false;
        while (off < tok.text.len) {
            if (runes == cap_runes) {
                truncated = true;
                break;
            }
            const len = std.unicode.utf8ByteSequenceLength(tok.text[off]) catch break;
            if (off + len > tok.text.len) break;
            self.rune_offsets[runes] = @intCast(off);
            off += len;
            runes += 1;
        }
        self.rune_offsets[runes] = @intCast(off);

        if (!self.edge_only and truncated) {
            // Token exceeds the maximum codepoints that could stay within `max_tokens_per_token`.
            self.overflow = true;
            return false;
        }

        const total = self.totalGramsForRunes(runes, !truncated);
        if (total > self.config.max_tokens_per_token) {
            self.overflow = true;
            return false;
        }

        if (total == 0) {
            self.pending_gap = std.math.add(u32, self.pending_gap, tok.increment) catch {
                self.overflow = true;
                return false;
            };
            return true;
        }

        const inc = std.math.add(u32, tok.increment, self.pending_gap) catch {
            self.overflow = true;
            return false;
        };
        self.pending_gap = 0;
        self.cur_text = tok.text;
        self.cur_start = tok.start;
        self.cur_end = tok.end;
        self.cur_exact = tok.exact_byte_offsets and tok.end >= tok.start and (tok.end - tok.start) == tok.text.len;
        self.cur_increment = inc;
        self.cur_pos_len = tok.position_length;
        self.cur_runes = runes;
        self.gram_start = 0;
        self.gram_len = self.config.min_gram;
        self.emitted_any = false;
        self.emit_original_after = self.config.preserve_original and
            (truncated or runes < self.config.min_gram or runes > self.config.max_gram);
        self.active = true;
        return true;
    }

    fn next(ctx: *anyopaque, stream: *analysis.TokenStream) bool {
        const self: *NgramFilter = @ptrCast(@alignCast(ctx));
        if (self.overflow) return false;

        while (true) {
            if (self.active) {
                const max_g: usize = self.config.max_gram;
                if (self.edge_only) {
                    const hi = @min(max_g, self.cur_runes);
                    if (self.gram_len <= hi) {
                        const end_b = self.rune_offsets[self.gram_len];
                        self.gram_len += 1;
                        const inc: u32 = if (!self.emitted_any) self.cur_increment else 0;
                        self.emitted_any = true;
                        stream.token = .{
                            .text = self.cur_text[0..end_b],
                            .increment = inc,
                            .position_length = self.cur_pos_len,
                            .start = self.cur_start,
                            .end = if (self.cur_exact) self.cur_start + end_b else self.cur_end,
                            .exact_byte_offsets = self.cur_exact,
                        };
                        return true;
                    }
                } else {
                    while (self.gram_start + self.config.min_gram <= self.cur_runes) {
                        if (self.gram_len <= max_g and self.gram_start + self.gram_len <= self.cur_runes) {
                            const start_b = self.rune_offsets[self.gram_start];
                            const end_b = self.rune_offsets[self.gram_start + self.gram_len];
                            self.gram_len += 1;
                            const inc: u32 = if (!self.emitted_any) self.cur_increment else 0;
                            self.emitted_any = true;
                            stream.token = .{
                                .text = self.cur_text[start_b..end_b],
                                .increment = inc,
                                .position_length = self.cur_pos_len,
                                .start = if (self.cur_exact) self.cur_start + start_b else self.cur_start,
                                .end = if (self.cur_exact) self.cur_start + end_b else self.cur_end,
                                .exact_byte_offsets = self.cur_exact,
                            };
                            return true;
                        }
                        self.gram_start += 1;
                        self.gram_len = self.config.min_gram;
                    }
                }

                if (self.emit_original_after) {
                    self.emit_original_after = false;
                    self.active = false;
                    const inc: u32 = if (!self.emitted_any) self.cur_increment else 0;
                    self.emitted_any = true;
                    stream.token = .{
                        .text = self.cur_text,
                        .increment = inc,
                        .position_length = self.cur_pos_len,
                        .start = self.cur_start,
                        .end = self.cur_end,
                        .exact_byte_offsets = self.cur_exact,
                    };
                    return true;
                }
                self.active = false;
            }

            if (!self.source.next()) return false;
            if (!self.loadToken(self.source.token)) return false;
        }
    }

    fn finish(ctx: *anyopaque) analysis.StreamEndError!analysis.EndState {
        const self: *NgramFilter = @ptrCast(@alignCast(ctx));
        if (self.overflow) return error.TooManyPositions;
        var result = try finishSource(&self.source);
        result.increment = std.math.add(u32, result.increment, self.pending_gap) catch return error.TooManyPositions;
        return result;
    }
};

// ===========================================================================
// 2. Pure-Zig Unicode `word_delimiter` Graph Filter (Zero-Alloc `next()`)
// ===========================================================================

const CharClass = enum(u8) {
    delim,
    lower,
    upper,
    digit,
};

fn inRanges(ranges: []const unicode_data.Range, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (cp < r.lo) {
            hi = mid;
        } else if (cp > r.hi) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

fn classifyCodepoint(cp: u21) CharClass {
    if (cp < 0x80) {
        if (cp >= 'A' and cp <= 'Z') return .upper;
        if (cp >= 'a' and cp <= 'z') return .lower;
        if (cp >= '0' and cp <= '9') return .digit;
        return .delim;
    }
    if (inRanges(&unicode_data.digit, cp)) return .digit;
    if (unicode_lower.scalar(cp) != cp) return .upper;
    if (inRanges(&unicode_data.id_start, cp) or inRanges(&unicode_data.id_continue, cp)) return .lower;
    return .delim;
}

const PartKind = enum(u8) { word, number };

const SubPart = struct {
    start_b: u32,
    end_b: u32,
    kind: PartKind,
    emitted: bool = false,
    pos_offset: u32 = 0,
};

const EmittedToken = struct {
    text: []const u8,
    pos_offset: u32,
    position_length: u32,
    start: u32,
    end: u32,
    exact: bool,
};

pub const WordDelimiterFilter = struct {
    source: analysis.TokenStream,
    config: WordDelimiterConfig,
    /// Pre-allocated per-token buffers (zero heap allocation during `next()`).
    parts_buf: []SubPart,
    out_buf: []EmittedToken,
    cat_buf: []u8,
    out_len: usize = 0,
    out_idx: usize = 0,
    base_increment: u32 = 0,
    last_pos_offset: u32 = 0,
    pending_gap: u32 = 0,
    prev_expanded: bool = false,
    remaining_cover: u32 = 0,
    overflow: bool = false,
    unsupported_graph: bool = false,

    pub fn create(
        arena: Allocator,
        source: analysis.TokenStream,
        config: WordDelimiterConfig,
    ) analysis.AnalysisError!analysis.TokenStream {
        try config.validate();
        const max_bytes = @max(source.max_token_bytes, 64);
        if (max_bytes > max_token_bytes_cap) return error.NormalizationTooLarge;

        const max_out: usize = config.max_tokens_per_token;
        // At most `max_out` emitted tokens; intermediate parts capped at `max_out + 1`.
        const self = try arena.create(WordDelimiterFilter);
        errdefer arena.destroy(self);
        const parts_buf = try arena.alloc(SubPart, max_out + 1);
        errdefer arena.free(parts_buf);
        const out_buf = try arena.alloc(EmittedToken, max_out);
        errdefer arena.free(out_buf);
        // Catenation buffer holds up to 2x max_token_bytes (word/num runs + catenate_all).
        const cat_cap = @min(max_token_bytes_cap, std.math.mul(usize, max_bytes, 2) catch max_token_bytes_cap);
        const cat_buf = try arena.alloc(u8, cat_cap);
        errdefer arena.free(cat_buf);

        self.* = .{
            .source = source,
            .config = config,
            .parts_buf = parts_buf,
            .out_buf = out_buf,
            .cat_buf = cat_buf,
        };
        return .{
            .ctx = self,
            .nextFn = next,
            .endFn = finish,
            .final_offset = source.final_offset,
            .max_token_bytes = max_bytes,
            .unicode_lowercased = source.unicode_lowercased,
        };
    }

    fn emitToken(self: *WordDelimiterFilter, tok: EmittedToken) bool {
        // Deduplicate identical (pos_offset, position_length, text) emissions.
        for (self.out_buf[0..self.out_len]) |existing| {
            if (existing.pos_offset == tok.pos_offset and
                existing.position_length == tok.position_length and
                std.mem.eql(u8, existing.text, tok.text))
            {
                return true;
            }
        }
        if (self.out_len >= self.out_buf.len) {
            self.overflow = true;
            return false;
        }
        self.out_buf[self.out_len] = tok;
        self.out_len += 1;
        return true;
    }

    fn sortEmitted(items: []EmittedToken) void {
        // Stable insertion sort by (pos_offset ASC, position_length DESC) so
        // stacked tokens at pos 0 come out cleanly with deterministic order.
        var i: usize = 1;
        while (i < items.len) : (i += 1) {
            const key = items[i];
            var j = i;
            while (j > 0) : (j -= 1) {
                const prev = items[j - 1];
                const swap = if (prev.pos_offset != key.pos_offset)
                    prev.pos_offset > key.pos_offset
                else
                    prev.position_length < key.position_length;
                if (!swap) break;
                items[j] = prev;
            }
            items[j] = key;
        }
    }

    fn loadToken(self: *WordDelimiterFilter, tok: analysis.Token) bool {
        self.out_len = 0;
        self.out_idx = 0;

        if (self.prev_expanded and tok.increment == 0) {
            self.unsupported_graph = true;
            return false;
        }
        self.remaining_cover -|= tok.increment;

        if (tok.text.len == 0) {
            if (tok.increment > 0) self.prev_expanded = false;
            self.pending_gap = std.math.add(u32, self.pending_gap, tok.increment) catch {
                self.overflow = true;
                return false;
            };
            return true;
        }

        // 1. Segment `tok.text` into subparts (word / number runs).
        var num_parts: usize = 0;
        var i: usize = 0;
        const text = tok.text;

        while (i < text.len) {
            const cp_len = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
            if (i + cp_len > text.len) break;
            const cp = std.unicode.utf8Decode(text[i .. i + cp_len]) catch break;
            const cls = classifyCodepoint(cp);
            if (cls == .delim) {
                i += cp_len;
                continue;
            }

            // English possessive stemming: skip trailing `'s` / `'S` immediately following a word part
            // and followed by delimiter or end of token.
            if (self.config.stem_english_possessive and
                num_parts > 0 and
                self.parts_buf[num_parts - 1].kind == .word and
                i == self.parts_buf[num_parts - 1].end_b + 1 and
                text[i - 1] == '\'' and
                (cp == 's' or cp == 'S'))
            {
                const after_s = i + cp_len;
                const is_boundary = if (after_s >= text.len)
                    true
                else blk: {
                    const nl = std.unicode.utf8ByteSequenceLength(text[after_s]) catch break :blk true;
                    if (after_s + nl > text.len) break :blk true;
                    const ncp = std.unicode.utf8Decode(text[after_s .. after_s + nl]) catch break :blk true;
                    break :blk classifyCodepoint(ncp) == .delim;
                };
                if (is_boundary) {
                    i = after_s;
                    continue;
                }
            }

            const start_b: u32 = @intCast(i);
            var end_b: u32 = @intCast(i + cp_len);
            var prev_cls = cls;
            var upper_run_len: usize = if (cls == .upper) 1 else 0;
            var last_upper_start: usize = i;
            var has_letter = (cls == .upper or cls == .lower);
            var has_digit = (cls == .digit);
            i += cp_len;

            while (i < text.len) {
                const nlen = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
                if (i + nlen > text.len) break;
                const ncp = std.unicode.utf8Decode(text[i .. i + nlen]) catch break;
                const ncls = classifyCodepoint(ncp);
                if (ncls == .delim) break;

                // Alpha <-> Digit transition
                if (self.config.split_on_numerics and ((prev_cls == .digit) != (ncls == .digit))) {
                    break;
                }

                // Case transitions (only between alpha classes)
                if (self.config.split_on_case_change and prev_cls != .digit and ncls != .digit) {
                    if (prev_cls == .lower and ncls == .upper) {
                        // camelCase -> camel | Case
                        break;
                    }
                    if (prev_cls == .upper and ncls == .lower and upper_run_len > 1) {
                        // Acronym boundary: XMLHttp -> XML | Http
                        end_b = @intCast(last_upper_start);
                        i = last_upper_start;
                        break;
                    }
                }

                if (ncls == .upper) {
                    upper_run_len += 1;
                    last_upper_start = i;
                } else {
                    upper_run_len = 0;
                }
                if (ncls == .digit) has_digit = true else has_letter = true;
                prev_cls = ncls;
                i += nlen;
                end_b = @intCast(i);
            }

            if (num_parts >= self.parts_buf.len) {
                self.overflow = true;
                return false;
            }
            const kind: PartKind = if (has_digit and !has_letter) .number else .word;
            self.parts_buf[num_parts] = .{
                .start_b = start_b,
                .end_b = end_b,
                .kind = kind,
            };
            num_parts += 1;
        }

        const parts = self.parts_buf[0..num_parts];

        // 2. Assign relative positions to directly emitted subparts.
        var next_pos: u32 = 0;
        for (parts) |*p| {
            const want = switch (p.kind) {
                .word => self.config.generate_word_parts,
                .number => self.config.generate_number_parts,
            };
            if (want) {
                p.emitted = true;
                p.pos_offset = next_pos;
                next_pos += 1;
            }
        }

        const total_positions: u32 = next_pos;
        if (total_positions > 1 and (tok.position_length != 1 or tok.increment == 0 or self.remaining_cover > 0)) {
            self.unsupported_graph = true;
            return false;
        }

        // 3. Emit individual subparts.
        const exact_slice = tok.exact_byte_offsets and tok.end >= tok.start and (tok.end - tok.start) == tok.text.len;
        const single_pos_len: u32 = if (total_positions <= 1) tok.position_length else 1;
        for (parts) |p| {
            if (!p.emitted) continue;
            const ok = self.emitToken(.{
                .text = text[p.start_b..p.end_b],
                .pos_offset = p.pos_offset,
                .position_length = single_pos_len,
                .start = if (exact_slice) tok.start + p.start_b else tok.start,
                .end = if (exact_slice) tok.start + p.end_b else tok.end,
                .exact = exact_slice,
            });
            if (!ok) return false;
        }

        // 4. Emit catenated runs (`catenate_words`, `catenate_numbers`, `catenate_all`).
        var cat_used: usize = 0;
        if (self.config.catenate_words or self.config.catenate_numbers) {
            var idx: usize = 0;
            while (idx < parts.len) {
                const k = parts[idx].kind;
                var end_idx = idx + 1;
                while (end_idx < parts.len and parts[end_idx].kind == k) : (end_idx += 1) {}
                const want_cat = (k == .word and self.config.catenate_words) or
                    (k == .number and self.config.catenate_numbers);
                if (want_cat and (end_idx - idx >= 2 or !parts[idx].emitted)) {
                    const run = parts[idx..end_idx];
                    if (!self.emitCatenatedRun(tok, text, run, total_positions, &cat_used)) return false;
                }
                idx = end_idx;
            }
        }
        if (self.config.catenate_all and parts.len > 0) {
            if (parts.len >= 2 or !parts[0].emitted) {
                if (!self.emitCatenatedRun(tok, text, parts, total_positions, &cat_used)) return false;
            }
        }

        // 5. Emit `preserve_original` spanning the full generated sub-graph.
        if (self.config.preserve_original) {
            const orig_len: u32 = if (total_positions > 1) total_positions else tok.position_length;
            const ok = self.emitToken(.{
                .text = text,
                .pos_offset = 0,
                .position_length = orig_len,
                .start = tok.start,
                .end = tok.end,
                .exact = tok.exact_byte_offsets,
            });
            if (!ok) return false;
        }

        if (self.out_len == 0) {
            if (tok.increment > 0) self.prev_expanded = false;
            self.pending_gap = std.math.add(u32, self.pending_gap, tok.increment) catch {
                self.overflow = true;
                return false;
            };
            return true;
        }

        const inc = std.math.add(u32, tok.increment, self.pending_gap) catch {
            self.overflow = true;
            return false;
        };
        self.pending_gap = 0;
        self.prev_expanded = total_positions > 1;
        self.remaining_cover = @max(self.remaining_cover, tok.position_length);
        self.base_increment = inc;
        self.last_pos_offset = 0;
        sortEmitted(self.out_buf[0..self.out_len]);
        return true;
    }

    fn emitCatenatedRun(
        self: *WordDelimiterFilter,
        tok: analysis.Token,
        text: []const u8,
        run: []const SubPart,
        total_positions: u32,
        cat_used: *usize,
    ) bool {
        var need: usize = 0;
        for (run) |p| need += p.end_b - p.start_b;
        if (need == 0) return true;
        if (cat_used.* + need > self.cat_buf.len) {
            self.overflow = true;
            return false;
        }
        const dst_start = cat_used.*;
        for (run) |p| {
            const slice = text[p.start_b..p.end_b];
            @memcpy(self.cat_buf[cat_used.* .. cat_used.* + slice.len], slice);
            cat_used.* += slice.len;
        }
        const joined = self.cat_buf[dst_start..cat_used.*];

        // Compute exact graph start position and span across emitted subparts in this run.
        var first_pos: ?u32 = null;
        var last_pos: u32 = 0;
        for (run) |p| {
            if (p.emitted) {
                if (first_pos == null) first_pos = p.pos_offset;
                last_pos = p.pos_offset;
            }
        }
        const pos_offset: u32 = if (total_positions <= 1) 0 else (first_pos orelse 0);
        const pos_len: u32 = if (total_positions <= 1)
            tok.position_length
        else if (first_pos) |fp|
            (last_pos - fp + 1)
        else
            total_positions;

        const exact_slice = tok.exact_byte_offsets and tok.end >= tok.start and (tok.end - tok.start) == tok.text.len;
        const first_b = run[0].start_b;
        const last_b = run[run.len - 1].end_b;
        return self.emitToken(.{
            .text = joined,
            .pos_offset = pos_offset,
            .position_length = pos_len,
            .start = if (exact_slice) tok.start + first_b else tok.start,
            .end = if (exact_slice) tok.start + last_b else tok.end,
            .exact = false,
        });
    }

    fn next(ctx: *anyopaque, stream: *analysis.TokenStream) bool {
        const self: *WordDelimiterFilter = @ptrCast(@alignCast(ctx));
        if (self.overflow or self.unsupported_graph) return false;

        while (true) {
            if (self.out_idx < self.out_len) {
                const em = self.out_buf[self.out_idx];
                const inc: u32 = if (self.out_idx == 0)
                    self.base_increment
                else
                    em.pos_offset - self.last_pos_offset;
                self.last_pos_offset = em.pos_offset;
                self.out_idx += 1;
                stream.token = .{
                    .text = em.text,
                    .increment = inc,
                    .position_length = em.position_length,
                    .start = em.start,
                    .end = em.end,
                    .exact_byte_offsets = em.exact,
                };
                return true;
            }
            if (!self.source.next()) return false;
            if (!self.loadToken(self.source.token)) return false;
        }
    }

    fn finish(ctx: *anyopaque) analysis.StreamEndError!analysis.EndState {
        const self: *WordDelimiterFilter = @ptrCast(@alignCast(ctx));
        if (self.unsupported_graph) return error.UnsupportedTokenGraph;
        if (self.overflow) return error.TooManyPositions;
        var result = try finishSource(&self.source);
        result.increment = std.math.add(u32, result.increment, self.pending_gap) catch return error.TooManyPositions;
        return result;
    }
};

// ===========================================================================
// Unit Tests
// ===========================================================================

test "ZS-323 ngram and edge_ngram UTF-8 codepoints, exact offsets, gaps, preserve_original, and DoS limits" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. UTF-8 edge_ngram (Korean + ASCII): never splits multibyte codepoints!
    {
        const an = try analysis.configured(aa, "default", false, &.{}, .{
            .tokenizer = .whitespace,
            .filters = &.{ .ascii_lowercase, .edge_ngram },
            .edge_ngram = .{ .min_gram = 2, .max_gram = 4 },
        });
        const toks = try analysis.tokenizeAll(aa, &an, "a 검색엔진 Zig");
        // "a" (< min_gram=2) skipped -> gap carried to "검색엔진" (pos=1)!
        // "검색엔진" (bytes 2..14): "검색" (2..8), "검색엔" (2..11), "검색엔진" (2..14) all at pos=1
        // "Zig" (bytes 15..18): "zi" (15..17), "zig" (15..18) all at pos=2
        try std.testing.expectEqual(@as(usize, 5), toks.len);
        try std.testing.expectEqualStrings("검색", toks[0].text);
        try std.testing.expectEqual(@as(u32, 1), toks[0].pos);
        try std.testing.expectEqual(@as(u32, 2), toks[0].start);
        try std.testing.expectEqual(@as(u32, 8), toks[0].end);
        try std.testing.expectEqualStrings("검색엔", toks[1].text);
        try std.testing.expectEqual(@as(u32, 1), toks[1].pos);
        try std.testing.expectEqual(@as(u32, 11), toks[1].end);
        try std.testing.expectEqualStrings("검색엔진", toks[2].text);
        try std.testing.expectEqual(@as(u32, 1), toks[2].pos);
        try std.testing.expectEqual(@as(u32, 14), toks[2].end);
        try std.testing.expectEqualStrings("zi", toks[3].text);
        try std.testing.expectEqual(@as(u32, 2), toks[3].pos);
        try std.testing.expectEqual(@as(u32, 15), toks[3].start);
        try std.testing.expectEqual(@as(u32, 17), toks[3].end);
        try std.testing.expectEqualStrings("zig", toks[4].text);
        try std.testing.expectEqual(@as(u32, 2), toks[4].pos);
        try std.testing.expectEqual(@as(u32, 18), toks[4].end);
    }

    // 2. Full ngram + preserve_original + trailing gap EndState
    {
        const an = try analysis.configured(aa, "default", false, &.{}, .{
            .tokenizer = .whitespace,
            .filters = &.{.ngram},
            .ngram = .{ .min_gram = 2, .max_gram = 3, .preserve_original = true },
        });
        const toks = try analysis.tokenizeAll(aa, &an, "x abcd");
        // "x" preserved at pos=0; "abcd" -> ab, abc, bc, bcd, cd, abcd all at pos=1
        try std.testing.expectEqual(@as(usize, 7), toks.len);
        try std.testing.expectEqualStrings("x", toks[0].text);
        try std.testing.expectEqual(@as(u32, 0), toks[0].pos);
        const expected = [_][]const u8{ "ab", "abc", "bc", "bcd", "cd", "abcd" };
        for (expected, toks[1..]) |e, got| {
            try std.testing.expectEqualStrings(e, got.text);
            try std.testing.expectEqual(@as(u32, 1), got.pos);
        }
        try std.testing.expectEqual(@as(u32, 3), toks[3].start); // "bc" starts at index 3 of "x abcd"
        try std.testing.expectEqual(@as(u32, 5), toks[3].end);

        // Trailing skipped short token preserves EndState.increment
        const no_orig = try analysis.configured(aa, "default", false, &.{}, .{
            .tokenizer = .whitespace,
            .filters = &.{.ngram},
            .ngram = .{ .min_gram = 3, .max_gram = 4, .preserve_original = false },
        });
        var st = try no_orig.tokenStream(aa, "abc x y");
        try std.testing.expect(st.next());
        try std.testing.expectEqualStrings("abc", st.token.text);
        try std.testing.expect(!st.next());
        const end_state = try st.end();
        try std.testing.expectEqual(@as(u32, 2), end_state.increment);
        try std.testing.expectEqual(@as(u32, 7), end_state.offset);
    }

    // 3. DoS guard: exceeding `max_tokens_per_token` fails closed with `error.TooManyPositions`
    {
        const an = try analysis.configured(aa, "default", false, &.{}, .{
            .tokenizer = .keyword,
            .filters = &.{.ngram},
            .ngram = .{ .min_gram = 1, .max_gram = 4, .max_tokens_per_token = 8 },
        });
        try std.testing.expectError(error.TooManyPositions, analysis.tokenizeAll(aa, &an, "abcdefghij"));
        try std.testing.expectError(error.InvalidAnalyzerConfig, (NgramConfig{ .min_gram = 0, .max_gram = 2 }).validate());
        try std.testing.expectError(error.InvalidAnalyzerConfig, (NgramConfig{ .min_gram = 4, .max_gram = 2 }).validate());
        try std.testing.expectError(error.InvalidAnalyzerConfig, (NgramConfig{ .min_gram = 1, .max_gram = 65 }).validate());
    }
}

test "ZS-323 word_delimiter camelCase, acronyms, numerics, delimiters, possessive, catenate graph, and offsets" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. Standard pipeline: word_delimiter BEFORE ascii_lowercase preserves camelCase + acronym + numeric splits!
    {
        const an = try analysis.configured(aa, "default", false, &.{}, .{
            .tokenizer = .whitespace,
            .filters = &.{ .word_delimiter, .ascii_lowercase },
            .word_delimiter = .{},
        });
        const toks = try analysis.tokenizeAll(aa, &an, "XMLHttpRequest-v2.0 PowerShot2000 Alice's ---");
        const expected = [_]struct { text: []const u8, pos: u32, start: u32, end: u32 }{
            .{ .text = "xml", .pos = 0, .start = 0, .end = 3 },
            .{ .text = "http", .pos = 1, .start = 3, .end = 7 },
            .{ .text = "request", .pos = 2, .start = 7, .end = 14 },
            .{ .text = "v", .pos = 3, .start = 15, .end = 16 },
            .{ .text = "2", .pos = 4, .start = 16, .end = 17 },
            .{ .text = "0", .pos = 5, .start = 18, .end = 19 },
            .{ .text = "power", .pos = 6, .start = 20, .end = 25 },
            .{ .text = "shot", .pos = 7, .start = 25, .end = 29 },
            .{ .text = "2000", .pos = 8, .start = 29, .end = 33 },
            .{ .text = "alice", .pos = 9, .start = 34, .end = 39 },
        };
        try std.testing.expectEqual(expected.len, toks.len);
        for (expected, toks) |e, got| {
            try std.testing.expectEqualStrings(e.text, got.text);
            try std.testing.expectEqual(e.pos, got.pos);
            try std.testing.expectEqual(e.start, got.start);
            try std.testing.expectEqual(e.end, got.end);
            try std.testing.expectEqual(@as(u32, 1), got.position_length);
        }
    }

    // 2. Graph emissions (`catenate_words` + `preserve_original`) produce valid `position_length` accepted by `graph.flatten`!
    {
        const an = try analysis.configured(aa, "default", false, &.{}, .{
            .tokenizer = .whitespace,
            .filters = &.{ .word_delimiter, .ascii_lowercase },
            .word_delimiter = .{
                .catenate_words = true,
                .preserve_original = true,
            },
        });
        const toks = try analysis.tokenizeAll(aa, &an, "Wi-Fi-2026");
        // Subparts: Wi (pos 0, len 1), Fi (pos 1, len 1), 2026 (pos 2, len 1)
        // Stacked at pos 0: "wi-fi-2026" (len 3), "wifi" (len 2), "wi" (len 1)
        try std.testing.expectEqual(@as(usize, 5), toks.len);
        try std.testing.expectEqualStrings("wi-fi-2026", toks[0].text);
        try std.testing.expectEqual(@as(u32, 0), toks[0].pos);
        try std.testing.expectEqual(@as(u32, 3), toks[0].position_length);
        try std.testing.expectEqualStrings("wifi", toks[1].text);
        try std.testing.expectEqual(@as(u32, 0), toks[1].pos);
        try std.testing.expectEqual(@as(u32, 2), toks[1].position_length);
        try std.testing.expectEqualStrings("wi", toks[2].text);
        try std.testing.expectEqual(@as(u32, 0), toks[2].pos);
        try std.testing.expectEqual(@as(u32, 1), toks[2].position_length);
        try std.testing.expectEqualStrings("fi", toks[3].text);
        try std.testing.expectEqual(@as(u32, 1), toks[3].pos);
        try std.testing.expectEqualStrings("2026", toks[4].text);
        try std.testing.expectEqual(@as(u32, 2), toks[4].pos);

        // Must pass `graph.flatten` cleanly with zero InvalidTokenGraph errors!
        const flat = try @import("graph.zig").flatten(aa, toks, .{});
        try std.testing.expectEqual(@as(u32, 3), flat.terminal);
    }

    // 3. DoS guard on pathological alternating input
    {
        const an = try analysis.configured(aa, "default", false, &.{}, .{
            .tokenizer = .keyword,
            .filters = &.{.word_delimiter},
            .word_delimiter = .{ .max_tokens_per_token = 4 },
        });
        try std.testing.expectError(error.TooManyPositions, analysis.tokenizeAll(aa, &an, "a1b2c3d4e5"));
    }

    // 4. Regressions for ZS-323 review findings:
    //    (a) Stacked upstream token (increment == 0) immediately after an expanded token
    //        MUST fail closed with `error.UnsupportedTokenGraph` instead of misplacing positions.
    {
        const an = try analysis.configured(aa, "default", false, &.{}, .{
            .tokenizer = .whitespace,
            .filters = &.{ .ngram, .word_delimiter },
            .ngram = .{ .min_gram = 3, .max_gram = 3 },
            .word_delimiter = .{},
        });
        try std.testing.expectError(error.UnsupportedTokenGraph, analysis.tokenizeAll(aa, &an, "a-bc"));
    }
    //    (b) Upstream graph token with `position_length > 1` and `total_positions == 1` preserves
    //        `position_length` on BOTH individual parts and `catenate_all` emissions.
    {
        const Source = struct {
            done: bool = false,
            fn create(ctx: ?*anyopaque, _: Allocator, _: []const u8, _: ?analysis.TokenStream) analysis.AnalysisError!analysis.TokenStream {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.done = false;
                return .{ .ctx = self, .nextFn = next, .final_offset = 7, .max_token_bytes = 16 };
            }
            fn next(ctx: *anyopaque, stream: *analysis.TokenStream) bool {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (self.done) return false;
                self.done = true;
                stream.token = .{ .text = "Wi-2026", .increment = 1, .position_length = 2, .start = 0, .end = 7 };
                return true;
            }
        };
        var src = Source{};
        const an = analysis.Analyzer{
            .name = "wd-graph-preserve",
            .tokenizer = .{ .ctx = &src, .createFn = Source.create },
            .filter_kinds = &.{.word_delimiter},
            .word_delimiter = .{ .generate_word_parts = true, .generate_number_parts = false, .catenate_all = true },
        };
        const toks = try analysis.tokenizeAll(aa, &an, "Wi-2026");
        try std.testing.expectEqual(@as(usize, 2), toks.len);
        for (toks) |t| {
            try std.testing.expectEqual(@as(u32, 0), t.pos);
            try std.testing.expectEqual(@as(u32, 2), t.position_length);
        }
    }
    //    (c) Possessive stemming only strips `'s` immediately adjacent to the preceding word part (`Alice's` yes, `Alice-'s` no).
    {
        const an = try analysis.configured(aa, "default", false, &.{}, .{
            .tokenizer = .whitespace,
            .filters = &.{ .word_delimiter, .ascii_lowercase },
            .word_delimiter = .{},
        });
        const toks = try analysis.tokenizeAll(aa, &an, "Alice's Alice-'s");
        try std.testing.expectEqual(@as(usize, 3), toks.len);
        try std.testing.expectEqualStrings("alice", toks[0].text);
        try std.testing.expectEqualStrings("alice", toks[1].text);
        try std.testing.expectEqualStrings("s", toks[2].text);
    }
    //    (d) ZS-394: expanding a token inside an active covering edge must fail closed with
    //        UnsupportedTokenGraph; dropped covering edges must not spuriously extend coverage.
    {
        const SeqSource = struct {
            tokens: []const analysis.Token,
            idx: usize = 0,
            fn create(ctx: ?*anyopaque, _: Allocator, _: []const u8, _: ?analysis.TokenStream) analysis.AnalysisError!analysis.TokenStream {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.idx = 0;
                return .{ .ctx = self, .nextFn = next, .final_offset = 10, .max_token_bytes = 32 };
            }
            fn next(ctx: *anyopaque, stream: *analysis.TokenStream) bool {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (self.idx >= self.tokens.len) return false;
                stream.token = self.tokens[self.idx];
                self.idx += 1;
                return true;
            }
        };
        var covered = SeqSource{ .tokens = &.{
            .{ .text = "ab", .increment = 1, .position_length = 2, .start = 0, .end = 2 },
            .{ .text = "a", .increment = 0, .position_length = 1, .start = 0, .end = 1 },
            .{ .text = "b-c", .increment = 1, .position_length = 1, .start = 1, .end = 4 },
        } };
        const an_covered = analysis.Analyzer{
            .name = "wd-covered-expand",
            .tokenizer = .{ .ctx = &covered, .createFn = SeqSource.create },
            .filter_kinds = &.{.word_delimiter},
            .word_delimiter = .{},
        };
        try std.testing.expectError(error.UnsupportedTokenGraph, analysis.tokenizeAll(aa, &an_covered, "ab b-c"));

        // A dropped covering edge ("---" with position_length=2) emits nothing, so a later
        // expandable token at vertex 1 is not covered and expands cleanly.
        var dropped_cover = SeqSource{ .tokens = &.{
            .{ .text = "---", .increment = 1, .position_length = 2, .start = 0, .end = 3 },
            .{ .text = "b-c", .increment = 1, .position_length = 1, .start = 4, .end = 7 },
        } };
        const an_dropped = analysis.Analyzer{
            .name = "wd-dropped-cover",
            .tokenizer = .{ .ctx = &dropped_cover, .createFn = SeqSource.create },
            .filter_kinds = &.{.word_delimiter},
            .word_delimiter = .{},
        };
        const toks = try analysis.tokenizeAll(aa, &an_dropped, "--- b-c");
        try std.testing.expectEqual(@as(usize, 2), toks.len);
        try std.testing.expectEqualStrings("b", toks[0].text);
        try std.testing.expectEqual(@as(u32, 1), toks[0].pos);
        try std.testing.expectEqualStrings("c", toks[1].text);
        try std.testing.expectEqual(@as(u32, 2), toks[1].pos);
    }
}
