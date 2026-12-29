//! Bundled MeCab-ko analysis behind the existing external-tokenizer contract.
//! The handle owns immutable assets and policy; each stream has arena-local workers.
const std = @import("std");
const analysis = @import("analyzer.zig");
const assets = @import("korean_assets.zig");
const candidates = @import("../../vendor/mecab_ko/src/analysis/candidates.zig");
const one_best = @import("../../vendor/mecab_ko/src/analysis/one_best.zig");
const structured = @import("../../vendor/mecab_ko/src/search/structured.zig");
const filters = @import("../../vendor/mecab_ko/src/search/filters.zig");
const A = std.mem.Allocator;

pub const Mode = structured.Mode;
pub const FilterOptions = filters.Options;
pub const upstream_commit = assets.upstream_commit;
pub const Options = struct {
    decompound: Mode = .discard,
    filters: FilterOptions = .{
        .pos_stop = &.{ "JKS", "JKC", "JKG", "JKO", "JKB", "JKV", "JKQ", "JX", "JC", "EP", "EF", "EC", "ETN", "ETM" },
        .pos_match = .any_component,
        .punctuation = .discard,
    },
    max_grouping_size: usize = 0,
};
/// Constructor inputs are borrowed for init only. Both raw and prepared MeCab
/// dictionary images are validated; no caller-provided identity grants trust.
pub const Images = assets.Images;
pub const OpenOptions = assets.OpenOptions(Options);

fn prepareOptions(policy: A, options: Options) !Options {
    try options.filters.validate();
    var cloned = options;
    cloned.filters.pos_stop = try assets.cloneTags(policy, options.filters.pos_stop);
    if (options.filters.pos_keep) |tags| cloned.filters.pos_keep = try assets.cloneTags(policy, tags);
    return cloned;
}

/// Owns one reference. Do not copy; schema/reader clones retain independently.
/// Releasing the caller handle does not invalidate registered providers.
pub const Handle = assets.ProviderHandle(
    Options,
    "wimble-mecab-ko-provider-v1",
    "mecab-ko",
    prepareOptions,
    Stream.create,
);

const Stream = struct {
    input: []const u8,
    terms: []const structured.Term,
    ending: analysis.EndState,
    cursor: usize = 0,
    fn create(model: *const candidates.Model, options: *const Options, arena: A, input: []const u8) analysis.AnalysisError!analysis.TokenStream {
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        if (input.len > std.math.maxInt(u32)) return error.NormalizationTooLarge;
        // These workers allocate only in the supplied request arena. Their
        // borrowed output remains alive until that arena is reclaimed. Early
        // deinit would invalidate the terms; TokenStream has no destructor.
        var decoder = one_best.Worker.init(arena);
        var graph = structured.Worker.init(arena);
        var policy = filters.Worker.init(arena);
        const decoded = decoder.analyze(model, input) catch |err| return analysisFailure(err);
        const expanded = graph.build(decoded, options.decompound) catch |err| return analysisFailure(err);
        const result = policy.apply(expanded, options.filters) catch |err| return analysisFailure(err);
        const ending = analysis.EndState{
            .offset = std.math.cast(u32, result.final_offset) orelse return error.NormalizationTooLarge,
            .increment = std.math.cast(u32, result.end_position_increment) orelse return error.TooManyPositions,
        };
        var maximum: usize = input.len;
        for (result.analysis.terms) |term| {
            if (term.position_increment > std.math.maxInt(u32) or term.position_length > std.math.maxInt(u32)) return error.TooManyPositions;
            maximum = @max(maximum, term.text.len);
        }
        const self = try arena.create(Stream);
        self.* = .{ .input = input, .terms = result.analysis.terms, .ending = ending };
        return .{ .ctx = self, .nextFn = next, .endFn = end, .max_token_bytes = maximum };
    }
    fn next(ctx: *anyopaque, stream: *analysis.TokenStream) bool {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        if (self.cursor == self.terms.len) return false;
        const term = self.terms[self.cursor];
        self.cursor += 1;
        const span = term.span orelse term.parent_span;
        stream.token = .{
            .text = term.text,
            .increment = @intCast(term.position_increment),
            .position_length = @intCast(term.position_length),
            .start = @intCast(span.start),
            .end = @intCast(span.end),
            .exact_byte_offsets = term.span != null and std.mem.eql(u8, term.text, self.input[span.start..span.end]),
        };
        return true;
    }
    fn end(ctx: *anyopaque) analysis.StreamEndError!analysis.EndState {
        const self: *const Stream = @ptrCast(@alignCast(ctx));
        return self.ending;
    }
};
fn analysisFailure(err: anyerror) analysis.AnalysisError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidUtf8 => error.InvalidUtf8,
        error.PositionOverflow => error.TooManyPositions,
        else => error.ExternalAnalyzerFailure,
    };
}
