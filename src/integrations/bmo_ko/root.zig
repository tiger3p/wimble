//! Optional `bmo-ko` Korean morphological analyzer provider for embedded Wimble (`-Dbmo-ko=true`).
//!
//! Keeps Wimble's core (`wimble`) 100% pure Zig and zero-C by living in an opt-in
//! integration module (`wimble_bmo_ko`).
//!
//! Exposed presets (sharing one immutable `bmo.Analyzer` and lock-free workspace pool):
//! - `.search`     (`"bmo-ko"`, v1): compound noun `mixed` decompound + stop-POS filter
//! - `.colloquial` (`"bmo-ko-colloquial"`, v1): search + colloquial/basic typo recovery
//! - `.full`       (`"bmo-ko-full"`, v1): search + full typo/colloquial/lengthening recovery
//! - `.raw`        (`"bmo-ko-raw"`, v1): raw morphemes (`decompound = none`, no stop-POS filter)
const std = @import("std");
const wimble = @import("wimble");
const eng = @import("engine.zig");

pub const Preset = eng.PresetKind;
pub const InitOptions = eng.InitOptions;
pub const provider_version = eng.provider_version;

const ProviderCtx = struct {
    refs: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
    shared: *eng.SharedEngine,
    preset: Preset,

    fn create(shared: *eng.SharedEngine, preset: Preset) !*ProviderCtx {
        const ctx = try std.heap.c_allocator.create(ProviderCtx);
        shared.retain();
        ctx.* = .{
            .refs = std.atomic.Value(usize).init(1),
            .shared = shared,
            .preset = preset,
        };
        return ctx;
    }

    fn retain(raw: ?*anyopaque) void {
        const ctx: *ProviderCtx = @ptrCast(@alignCast(raw orelse return));
        _ = ctx.refs.fetchAdd(1, .monotonic);
    }

    fn release(raw: ?*anyopaque) void {
        const ctx: *ProviderCtx = @ptrCast(@alignCast(raw orelse return));
        if (ctx.refs.fetchSub(1, .acq_rel) == 1) {
            ctx.shared.release();
            std.heap.c_allocator.destroy(ctx);
        }
    }
};

/// Owns a loaded `bmo-ko` engine and its 4 preset provider handles.
/// Schemas/readers retain the underlying providers, so `Engine.deinit()` is safe
/// even if a schema or reader outlives the `Engine` handle.
pub const Engine = struct {
    shared: *eng.SharedEngine,
    ctxs: [eng.all_presets.len]*ProviderCtx,

    pub fn init(opts: InitOptions) !Engine {
        const shared = try eng.SharedEngine.create(opts);
        errdefer shared.release();

        var ctxs: [eng.all_presets.len]*ProviderCtx = undefined;
        var built: usize = 0;
        errdefer for (ctxs[0..built]) |c| ProviderCtx.release(c);

        for (eng.all_presets, 0..) |preset, i| {
            ctxs[i] = try ProviderCtx.create(shared, preset);
            built += 1;
        }
        return .{ .shared = shared, .ctxs = ctxs };
    }

    pub fn deinit(self: *Engine) void {
        for (self.ctxs) |c| ProviderCtx.release(c);
        self.shared.release();
        self.* = undefined;
    }

    /// Returns a `wimble.analysis.Provider` for one preset.
    pub fn provider(self: *const Engine, preset: Preset) wimble.analysis.Provider {
        const ctx = self.ctxs[@intFromEnum(preset)];
        return .{
            .spec = .{ .id = preset.id(), .version = provider_version },
            .factory = .{ .ctx = ctx, .createFn = createStream },
            .retainFn = ProviderCtx.retain,
            .releaseFn = ProviderCtx.release,
            .normalizer = .{ .run = identityNormalizer },
        };
    }

    /// Returns all 4 `bmo-ko` providers (ready for `IndexReader.openWithProviders`).
    pub fn providers(self: *const Engine) [eng.all_presets.len]wimble.analysis.Provider {
        var out: [eng.all_presets.len]wimble.analysis.Provider = undefined;
        for (eng.all_presets, 0..) |preset, i| {
            out[i] = self.provider(preset);
        }
        return out;
    }

    /// Registers one `bmo-ko` preset on a Wimble `Schema`.
    pub fn register(self: *const Engine, schema: *wimble.Schema, preset: Preset) !void {
        try schema.registerProvider(self.provider(preset));
    }

    /// Registers all 4 `bmo-ko` presets (`bmo-ko`, `bmo-ko-colloquial`, `bmo-ko-full`, `bmo-ko-raw`).
    pub fn registerAll(self: *const Engine, schema: *wimble.Schema) !void {
        for (eng.all_presets) |preset| {
            try self.register(schema, preset);
        }
    }
};

/// Returns an `analysis_chain` configured for the chosen `bmo-ko` preset.
pub fn analysisChain(preset: Preset) wimble.analysis.Chain {
    return .{
        .tokenizer = .external,
        .external_tokenizer = .{ .id = preset.id(), .version = provider_version },
    };
}

/// Convenience helper for adding a Korean `bmo-ko` text field with `.index_graph = .{ .mode = .flatten }`
/// (required when compound nouns emit overlapping lattice tokens in `mixed` mode).
pub fn textField(name: []const u8, preset: Preset) wimble.FieldDef {
    return .{
        .name = name,
        .type = .text,
        .indexed = true,
        .stored = true,
        .analysis_chain = analysisChain(preset),
        .index_graph = .{ .mode = .flatten },
    };
}

fn identityNormalizer(_: []const u8, a: std.mem.Allocator, input: []const u8) wimble.analysis.AnalysisError![]u8 {
    return a.dupe(u8, input);
}

const BufferedStream = struct {
    tokens: []const wimble.analysis.Token,
    index: usize = 0,
    end_state: wimble.analysis.EndState,

    fn next(raw: *anyopaque, out: *wimble.analysis.TokenStream) bool {
        const self: *BufferedStream = @ptrCast(@alignCast(raw));
        if (self.index >= self.tokens.len) return false;
        out.token = self.tokens[self.index];
        self.index += 1;
        return true;
    }

    fn end(raw: *anyopaque) wimble.analysis.StreamEndError!wimble.analysis.EndState {
        const self: *BufferedStream = @ptrCast(@alignCast(raw));
        return self.end_state;
    }
};

fn createStream(
    raw_ctx: ?*anyopaque,
    arena: std.mem.Allocator,
    input: []const u8,
    _: ?wimble.analysis.TokenStream,
) wimble.analysis.AnalysisError!wimble.analysis.TokenStream {
    const ctx: *const ProviderCtx = @ptrCast(@alignCast(raw_ctx orelse return error.ExternalAnalyzerFailure));
    if (input.len > std.math.maxInt(u32)) return error.NormalizationTooLarge;
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;

    const Emitter = struct {
        arena: std.mem.Allocator,
        list: std.ArrayList(wimble.analysis.Token) = .empty,
        max_token_bytes: usize = 0,

        pub fn emit(self: *@This(), tok: eng.EmittedToken) !void {
            const copy = try self.arena.dupe(u8, tok.text);
            if (copy.len > self.max_token_bytes) self.max_token_bytes = copy.len;
            try self.list.append(self.arena, .{
                .text = copy,
                .increment = tok.increment,
                .position_length = tok.position_length,
                .start = tok.start,
                .end = tok.end,
                .exact_byte_offsets = tok.exact_byte_offsets,
            });
        }
    };

    var emitter = Emitter{ .arena = arena };
    const end_info = eng.tokenizeChunked(ctx.shared, ctx.preset.config(), input, &emitter) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InputTooLarge => return error.NormalizationTooLarge,
        else => return error.ExternalAnalyzerFailure,
    };

    const state = try arena.create(BufferedStream);
    state.* = .{
        .tokens = emitter.list.items,
        .end_state = .{
            .offset = end_info.final_offset,
            .increment = end_info.end_increment,
        },
    };
    return .{
        .ctx = state,
        .nextFn = BufferedStream.next,
        .endFn = BufferedStream.end,
        .final_offset = end_info.final_offset,
        .max_token_bytes = emitter.max_token_bytes,
    };
}

test "wimble_bmo_ko: embedded Korean index, compound noun search, colloquial typo recovery, and reopen" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var bmo_engine = try Engine.init(.{});
    defer bmo_engine.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "bmo-ko-idx" });
    defer gpa.free(path);

    var schema = wimble.Schema.init(gpa);
    defer schema.deinit();
    try bmo_engine.registerAll(&schema);
    const body = try schema.addField(textField("body", .search));
    const chat = try schema.addField(textField("chat", .colloquial));

    {
        var writer = try wimble.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = body, .value = "순수 지그로 만든 한국어 형태소 검색엔진입니다." },
            .{ .field_id = chat, .value = "오늘 검색엔진 성능이 진짜 좋네요" },
        } });
        try writer.commit();
    }

    const provs = bmo_engine.providers();
    var reader = try wimble.IndexReader.openWithProviders(gpa, io, path, &provs);
    defer reader.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Compound noun decomposition ("검색엔진" -> matches "검색" and "엔진")
    const q1 = try wimble.query_parser.parse(arena, &reader.schema, "body:형태소");
    const hits1 = try reader.search(arena, q1, 10);
    try std.testing.expectEqual(@as(usize, 1), hits1.len);

    const q2 = try wimble.query_parser.parse(arena, &reader.schema, "body:검색");
    const hits2 = try reader.search(arena, q2, 10);
    try std.testing.expectEqual(@as(usize, 1), hits2.len);

    const q3 = try wimble.query_parser.parse(arena, &reader.schema, "chat:엔진");
    const hits3 = try reader.search(arena, q3, 10);
    try std.testing.expectEqual(@as(usize, 1), hits3.len);
}
