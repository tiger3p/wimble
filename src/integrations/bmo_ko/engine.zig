//! Shared `bmo-ko` runtime engine, presets, UTF-8 chunking, and Sejong stop-POS filter.
//!
//! Used by both the embedded Zig provider (`root.zig`) and the C ABI v1 dynamic
//! tokenizer plugin (`c_plugin.zig`) so both share identical tokenization semantics.
const std = @import("std");
const bmo = @import("bmo");

pub const max_chunk_codepoints: usize = 256;
pub const min_preferred_break_codepoints: usize = 64;
pub const max_pooled_workspaces: usize = 32;
pub const max_user_dict_bytes: usize = 4 * 1024 * 1024;
pub const provider_version: u32 = 1;

pub const PresetKind = enum(usize) {
    search = 0,
    colloquial = 1,
    full = 2,
    raw = 3,

    pub fn id(self: PresetKind) []const u8 {
        return switch (self) {
            .search => "bmo-ko",
            .colloquial => "bmo-ko-colloquial",
            .full => "bmo-ko-full",
            .raw => "bmo-ko-raw",
        };
    }

    pub fn idZ(self: PresetKind) [*:0]const u8 {
        return switch (self) {
            .search => "bmo-ko",
            .colloquial => "bmo-ko-colloquial",
            .full => "bmo-ko-full",
            .raw => "bmo-ko-raw",
        };
    }

    pub fn config(self: PresetKind) PresetConfig {
        return switch (self) {
            .search => .{ .decompound = .mixed, .typo_mode = bmo.TypoFlag.none, .filter_stop_pos = true },
            .colloquial => .{ .decompound = .mixed, .typo_mode = bmo.TypoFlag.preset_colloquial, .filter_stop_pos = true },
            .full => .{ .decompound = .mixed, .typo_mode = bmo.TypoFlag.preset_full, .filter_stop_pos = true },
            .raw => .{ .decompound = .none, .typo_mode = bmo.TypoFlag.none, .filter_stop_pos = false },
        };
    }
};

pub const all_presets = [_]PresetKind{ .search, .colloquial, .full, .raw };

pub const PresetConfig = struct {
    decompound: bmo.DecompoundMode,
    typo_mode: u8,
    filter_stop_pos: bool,
};

pub const InitOptions = struct {
    /// Optional UTF-8 TSV user dictionary contents (takes precedence over `user_dict_path`).
    user_dict_tsv: ?[]const u8 = null,
    /// Optional filesystem path to a UTF-8 TSV user dictionary.
    user_dict_path: ?[:0]const u8 = null,
    /// When true and neither `user_dict_tsv` nor `user_dict_path` is provided,
    /// checks the `BMO_KO_USER_DICT` environment variable.
    check_env_user_dict: bool = false,
};

const WorkspaceSlot = struct {
    busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ws: ?bmo.Workspace = null,
};

pub const SharedEngine = struct {
    refs: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
    base_analyzer: bmo.Analyzer,
    user_dict: ?bmo.UserDict = null,
    active_analyzer: bmo.Analyzer,
    has_derived_analyzer: bool = false,
    slots: [max_pooled_workspaces]WorkspaceSlot = undefined,

    pub fn create(opts: InitOptions) !*SharedEngine {
        const eng = try std.heap.c_allocator.create(SharedEngine);
        errdefer std.heap.c_allocator.destroy(eng);

        var base = try bmo.openBundled();
        errdefer base.deinit();

        var ud: ?bmo.UserDict = null;
        errdefer if (ud) |*d| d.deinit();

        var active = base;
        var has_derived = false;

        if (opts.user_dict_tsv) |tsv| {
            if (tsv.len != 0) {
                var loaded_ud = try bmo.UserDict.initFromTsv(tsv);
                errdefer loaded_ud.deinit();
                active = try base.withUserDict(&loaded_ud);
                ud = loaded_ud;
                has_derived = true;
            }
        } else {
            const path_opt: ?[:0]const u8 = opts.user_dict_path orelse if (opts.check_env_user_dict) blk_env: {
                const raw = std.c.getenv("BMO_KO_USER_DICT") orelse break :blk_env null;
                const slice = std.mem.sliceTo(raw, 0);
                break :blk_env if (slice.len != 0) slice else null;
            } else null;

            if (path_opt) |path| {
                if (readFileCAlloc(path, max_user_dict_bytes)) |tsv| {
                    defer std.heap.c_allocator.free(tsv);
                    if (tsv.len != 0) {
                        var loaded_ud = try bmo.UserDict.initFromTsv(tsv);
                        errdefer loaded_ud.deinit();
                        active = try base.withUserDict(&loaded_ud);
                        ud = loaded_ud;
                        has_derived = true;
                    }
                } else |err| {
                    if (opts.user_dict_path != null) return err;
                }
            }
        }

        eng.* = .{
            .refs = std.atomic.Value(usize).init(1),
            .base_analyzer = base,
            .user_dict = ud,
            .active_analyzer = active,
            .has_derived_analyzer = has_derived,
            .slots = undefined,
        };
        for (&eng.slots) |*slot| slot.* = .{};
        return eng;
    }

    pub fn retain(self: *SharedEngine) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *SharedEngine) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.destroy();
        }
    }

    fn destroy(self: *SharedEngine) void {
        for (&self.slots) |*slot| {
            if (slot.ws) |*ws| {
                ws.deinit();
                slot.ws = null;
            }
        }
        if (self.has_derived_analyzer) {
            self.active_analyzer.deinit();
        }
        if (self.user_dict) |*ud| {
            ud.deinit();
        }
        self.base_analyzer.deinit();
        std.heap.c_allocator.destroy(self);
    }

    pub const WorkspaceLease = struct {
        engine: *SharedEngine,
        slot_idx: ?usize,
        ephemeral: ?bmo.Workspace = null,

        pub fn ptr(self: *WorkspaceLease) *bmo.Workspace {
            if (self.slot_idx) |idx| {
                return &self.engine.slots[idx].ws.?;
            }
            return &self.ephemeral.?;
        }

        pub fn release(self: *WorkspaceLease) void {
            if (self.slot_idx) |idx| {
                self.engine.slots[idx].busy.store(false, .release);
            } else if (self.ephemeral) |*ws| {
                ws.deinit();
                self.ephemeral = null;
            }
        }
    };

    pub fn acquireWorkspace(self: *SharedEngine) bmo.Error!WorkspaceLease {
        for (&self.slots, 0..) |*slot, idx| {
            if (slot.busy.cmpxchgWeak(false, true, .acquire, .monotonic) == null) {
                if (slot.ws == null) {
                    slot.ws = bmo.Workspace.init() catch |err| {
                        slot.busy.store(false, .release);
                        return err;
                    };
                }
                return .{ .engine = self, .slot_idx = idx };
            }
        }
        return .{
            .engine = self,
            .slot_idx = null,
            .ephemeral = try bmo.Workspace.init(),
        };
    }
};

fn readFileCAlloc(path: [:0]const u8, limit: usize) ![]u8 {
    const f = std.c.fopen(path.ptr, "rb") orelse return error.OpenFailed;
    defer _ = std.c.fclose(f);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(std.heap.c_allocator);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = std.c.fread(&buf, 1, buf.len, f);
        if (n == 0) break;
        if (out.items.len + n > limit) return error.FileTooBig;
        try out.appendSlice(std.heap.c_allocator, buf[0..n]);
    }
    return out.toOwnedSlice(std.heap.c_allocator);
}

/// Korean search stop POS tags (Sejong tagset):
/// - Particles (조사): JKS, JKC, JKG, JKO, JKB, JKV, JKQ, JX, JC
/// - Endings (어미): EP, EF, EC, ETN, ETM
/// - Punctuation/Symbols (기호): SF, SE, SSO, SSC, SC, SY, SP
pub fn isKoreanSearchStopPos(pos: []const u8) bool {
    if (pos.len < 2) return false;
    return switch (pos[0]) {
        'J' => std.mem.eql(u8, pos, "JKS") or
            std.mem.eql(u8, pos, "JKC") or
            std.mem.eql(u8, pos, "JKG") or
            std.mem.eql(u8, pos, "JKO") or
            std.mem.eql(u8, pos, "JKB") or
            std.mem.eql(u8, pos, "JKV") or
            std.mem.eql(u8, pos, "JKQ") or
            std.mem.eql(u8, pos, "JX") or
            std.mem.eql(u8, pos, "JC"),
        'E' => std.mem.eql(u8, pos, "EP") or
            std.mem.eql(u8, pos, "EF") or
            std.mem.eql(u8, pos, "EC") or
            std.mem.eql(u8, pos, "ETN") or
            std.mem.eql(u8, pos, "ETM"),
        'S' => std.mem.eql(u8, pos, "SF") or
            std.mem.eql(u8, pos, "SE") or
            std.mem.eql(u8, pos, "SSO") or
            std.mem.eql(u8, pos, "SSC") or
            std.mem.eql(u8, pos, "SC") or
            std.mem.eql(u8, pos, "SY") or
            std.mem.eql(u8, pos, "SP"),
        else => false,
    };
}

/// Finds a safe UTF-8 chunk boundary within `max_chunk_codepoints` codepoints,
/// preferring newline -> sentence punctuation -> whitespace -> codepoint boundary.
pub fn nextChunkEnd(input: []const u8, start: usize) usize {
    var i: usize = start;
    var cp_count: usize = 0;
    var last_nl: ?usize = null;
    var last_punct: ?usize = null;
    var last_ws: ?usize = null;

    while (i < input.len and cp_count < max_chunk_codepoints) {
        const b0 = input[i];
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(b0) catch 1;
        const next_i = @min(i + seq_len, input.len);
        cp_count += 1;

        if (cp_count >= min_preferred_break_codepoints) {
            if (b0 == '\n') {
                last_nl = next_i;
            } else if (b0 == '.' or b0 == '!' or b0 == '?') {
                last_punct = next_i;
            } else if (b0 == ' ' or b0 == '\t' or b0 == '\r') {
                last_ws = next_i;
            }
        }
        i = next_i;
    }

    if (i >= input.len) return input.len;
    if (last_nl) |p| return p;
    if (last_punct) |p| return p;
    if (last_ws) |p| return p;
    return i;
}

pub const EmittedToken = struct {
    text: []const u8,
    increment: u32,
    position_length: u32,
    start: u32,
    end: u32,
    exact_byte_offsets: bool,
};

pub fn tokenizeChunked(
    engine: *SharedEngine,
    preset: PresetConfig,
    input: []const u8,
    emitter: anytype,
) !struct { final_offset: u32, end_increment: u32 } {
    if (input.len == 0) return .{ .final_offset = 0, .end_increment = 0 };

    var lease = try engine.acquireWorkspace();
    defer lease.release();

    var opt = bmo.defaultOptions();
    opt.decompound_mode = @intFromEnum(preset.decompound);
    opt.typo_mode = preset.typo_mode;

    var chunk_start: usize = 0;
    var emitted_any = false;
    var pending_gap: u32 = 0;

    while (chunk_start < input.len) {
        const chunk_end = nextChunkEnd(input, chunk_start);
        const chunk = input[chunk_start..chunk_end];
        const tokens = try engine.active_analyzer.analyzeWithOptions(lease.ptr(), chunk, opt);

        for (tokens) |tok| {
            const form = tok.form();
            const tok_inc: u32 = tok.position_increment;
            if (form.len == 0 or (preset.filter_stop_pos and isKoreanSearchStopPos(tok.posName()))) {
                pending_gap +|= tok_inc;
                continue;
            }

            var inc: u32 = tok_inc +| pending_gap;
            if (!emitted_any and inc == 0) inc = 1;
            pending_gap = 0;
            emitted_any = true;

            const pos_len: u32 = @max(@as(u32, 1), @as(u32, tok.position_length));
            const abs_start_u64: u64 = @as(u64, chunk_start) + @as(u64, tok.byte_start);
            const abs_end_u64: u64 = @as(u64, chunk_start) + @as(u64, tok.byte_end);
            const start_off: u32 = @intCast(@min(abs_start_u64, input.len));
            const end_off: u32 = @intCast(@max(@as(u64, start_off), @min(abs_end_u64, input.len)));
            const exact = tok.hasExactOffset() and std.mem.eql(u8, form, input[start_off..end_off]);

            try emitter.emit(.{
                .text = form,
                .increment = inc,
                .position_length = pos_len,
                .start = start_off,
                .end = end_off,
                .exact_byte_offsets = exact,
            });
        }

        chunk_start = chunk_end;
    }

    return .{
        .final_offset = @intCast(input.len),
        .end_increment = pending_gap,
    };
}
