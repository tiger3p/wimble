//! Wimble External Tokenizer Plugin (C ABI v1) backed by `tiger3p/bmo-ko`.
//!
//! Built optionally via `zig build bmo-ko-plugin -Dbmo-ko=true` for hosts (such as
//! Burnish) that load external tokenizers dynamically using `include/wimble_tokenizer_plugin.h`.
const std = @import("std");
const bmo = @import("bmo");
const eng = @import("engine.zig");

pub const WIMBLE_TOKENIZER_PLUGIN_ABI_VERSION: u32 = 1;

pub const WIMBLE_TOK_OK: i32 = 0;
pub const WIMBLE_TOK_ERR_FAILED: i32 = 1;
pub const WIMBLE_TOK_ERR_INVALID_INPUT: i32 = 2;
pub const WIMBLE_TOK_ERR_OOM: i32 = 3;
pub const WIMBLE_TOK_ERR_TOO_MANY_POSITIONS: i32 = 4;
pub const WIMBLE_TOK_ERR_INVALID_UTF8: i32 = 5;
pub const WIMBLE_TOK_ERR_TOO_LARGE: i32 = 6;

pub const CTokenSinkV1 = extern struct {
    ctx: ?*anyopaque,
    emit: ?*const fn (
        ctx: ?*anyopaque,
        text_ptr: ?[*]const u8,
        text_len: usize,
        increment: u32,
        position_length: u32,
        start: u32,
        end: u32,
        exact_byte_offsets: u8,
    ) callconv(.c) i32,
    set_end: ?*const fn (
        ctx: ?*anyopaque,
        final_offset: u32,
        end_increment: u32,
    ) callconv(.c) i32,
};

pub const CNormalizeSinkV1 = extern struct {
    ctx: ?*anyopaque,
    set_output: ?*const fn (
        ctx: ?*anyopaque,
        out_ptr: ?[*]const u8,
        out_len: usize,
    ) callconv(.c) i32,
};

pub const CTokenizerV1 = extern struct {
    struct_size: u32,
    version: u32,
    identity_normalizer: u8,
    _reserved: [7]u8 = .{ 0, 0, 0, 0, 0, 0, 0 },
    id: ?[*:0]const u8,
    default_normalizer_context_ptr: ?[*]const u8 = null,
    default_normalizer_context_len: usize = 0,
    create_instance: ?*const fn () callconv(.c) ?*anyopaque,
    destroy_instance: ?*const fn (?*anyopaque) callconv(.c) void,
    tokenize: ?*const fn (?*anyopaque, ?[*]const u8, usize, *const CTokenSinkV1) callconv(.c) i32,
    normalize: ?*const fn (?*anyopaque, ?[*]const u8, usize, ?[*]const u8, usize, *const CNormalizeSinkV1) callconv(.c) i32 = null,
};

pub const CTokenizerPluginDescriptorV1 = extern struct {
    abi_version: u32,
    struct_size: u32,
    plugin_name: ?[*:0]const u8,
    tokenizer_count: u32,
    _reserved: u32 = 0,
    tokenizers: ?[*]const CTokenizerV1,
};

var g_engine_lock: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var g_engine: ?*eng.SharedEngine = null;
var g_engine_refs: usize = 0;

fn lockEngine() void {
    while (g_engine_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn unlockEngine() void {
    g_engine_lock.store(false, .release);
}

fn acquireSharedEngine() ?*eng.SharedEngine {
    lockEngine();
    defer unlockEngine();
    if (g_engine) |shared| {
        g_engine_refs += 1;
        return shared;
    }
    const shared = eng.SharedEngine.create(.{ .check_env_user_dict = true }) catch return null;
    g_engine = shared;
    g_engine_refs = 1;
    return shared;
}

fn releaseSharedEngine() void {
    lockEngine();
    var to_free: ?*eng.SharedEngine = null;
    if (g_engine_refs > 0) {
        g_engine_refs -= 1;
        if (g_engine_refs == 0) {
            to_free = g_engine;
            g_engine = null;
        }
    }
    unlockEngine();
    if (to_free) |shared| shared.release();
}

const Instance = struct {
    shared: *eng.SharedEngine,
    preset: eng.PresetConfig,
};

fn createInstanceWithPreset(preset: eng.PresetKind) ?*anyopaque {
    const shared = acquireSharedEngine() orelse return null;
    const inst = std.heap.c_allocator.create(Instance) catch {
        releaseSharedEngine();
        return null;
    };
    inst.* = .{ .shared = shared, .preset = preset.config() };
    return inst;
}

fn createSearch() callconv(.c) ?*anyopaque {
    return createInstanceWithPreset(.search);
}

fn createColloquial() callconv(.c) ?*anyopaque {
    return createInstanceWithPreset(.colloquial);
}

fn createFull() callconv(.c) ?*anyopaque {
    return createInstanceWithPreset(.full);
}

fn createRaw() callconv(.c) ?*anyopaque {
    return createInstanceWithPreset(.raw);
}

fn destroyInstance(ptr: ?*anyopaque) callconv(.c) void {
    const raw = ptr orelse return;
    const inst: *Instance = @ptrCast(@alignCast(raw));
    std.heap.c_allocator.destroy(inst);
    releaseSharedEngine();
}

fn mapBmoErr(err: anytype) i32 {
    return switch (err) {
        error.OutOfMemory => WIMBLE_TOK_ERR_OOM,
        error.InputTooLarge => WIMBLE_TOK_ERR_TOO_LARGE,
        error.InvalidArg => WIMBLE_TOK_ERR_INVALID_INPUT,
        else => WIMBLE_TOK_ERR_FAILED,
    };
}

fn tokenizeImpl(
    raw_instance: ?*anyopaque,
    input_ptr: ?[*]const u8,
    input_len: usize,
    sink: *const CTokenSinkV1,
) callconv(.c) i32 {
    const inst_ptr = raw_instance orelse return WIMBLE_TOK_ERR_FAILED;
    const emit_fn = sink.emit orelse return WIMBLE_TOK_ERR_FAILED;
    const set_end_fn = sink.set_end orelse return WIMBLE_TOK_ERR_FAILED;
    if (input_len > std.math.maxInt(u32)) return WIMBLE_TOK_ERR_TOO_LARGE;

    const input: []const u8 = if (input_len == 0)
        ""
    else if (input_ptr) |p|
        p[0..input_len]
    else
        return WIMBLE_TOK_ERR_INVALID_INPUT;

    if (!std.unicode.utf8ValidateSlice(input)) return WIMBLE_TOK_ERR_INVALID_UTF8;

    const inst: *const Instance = @ptrCast(@alignCast(inst_ptr));
    const SinkEmitter = struct {
        sink: *const CTokenSinkV1,
        emit_fn: @TypeOf(emit_fn),
        last_rc: i32 = WIMBLE_TOK_OK,

        pub fn emit(self: *@This(), tok: eng.EmittedToken) error{SinkFailed}!void {
            const rc = self.emit_fn(
                self.sink.ctx,
                tok.text.ptr,
                tok.text.len,
                tok.increment,
                tok.position_length,
                tok.start,
                tok.end,
                if (tok.exact_byte_offsets) 1 else 0,
            );
            if (rc != WIMBLE_TOK_OK) {
                self.last_rc = rc;
                return error.SinkFailed;
            }
        }
    };

    var emitter = SinkEmitter{ .sink = sink, .emit_fn = emit_fn };
    const end_info = eng.tokenizeChunked(inst.shared, inst.preset, input, &emitter) catch |err| {
        if (err == error.SinkFailed) return emitter.last_rc;
        return mapBmoErr(err);
    };
    return set_end_fn(sink.ctx, end_info.final_offset, end_info.end_increment);
}

const k_tokenizers = [_]CTokenizerV1{
    .{
        .struct_size = @sizeOf(CTokenizerV1),
        .version = eng.provider_version,
        .identity_normalizer = 1,
        .id = eng.PresetKind.search.idZ(),
        .create_instance = createSearch,
        .destroy_instance = destroyInstance,
        .tokenize = tokenizeImpl,
    },
    .{
        .struct_size = @sizeOf(CTokenizerV1),
        .version = eng.provider_version,
        .identity_normalizer = 1,
        .id = eng.PresetKind.colloquial.idZ(),
        .create_instance = createColloquial,
        .destroy_instance = destroyInstance,
        .tokenize = tokenizeImpl,
    },
    .{
        .struct_size = @sizeOf(CTokenizerV1),
        .version = eng.provider_version,
        .identity_normalizer = 1,
        .id = eng.PresetKind.full.idZ(),
        .create_instance = createFull,
        .destroy_instance = destroyInstance,
        .tokenize = tokenizeImpl,
    },
    .{
        .struct_size = @sizeOf(CTokenizerV1),
        .version = eng.provider_version,
        .identity_normalizer = 1,
        .id = eng.PresetKind.raw.idZ(),
        .create_instance = createRaw,
        .destroy_instance = destroyInstance,
        .tokenize = tokenizeImpl,
    },
};

const k_descriptor = CTokenizerPluginDescriptorV1{
    .abi_version = WIMBLE_TOKENIZER_PLUGIN_ABI_VERSION,
    .struct_size = @sizeOf(CTokenizerPluginDescriptorV1),
    .plugin_name = "wimble-bmo-ko",
    .tokenizer_count = k_tokenizers.len,
    .tokenizers = &k_tokenizers,
};

export fn wimble_tokenizer_plugin_describe_v1() callconv(.c) *const CTokenizerPluginDescriptorV1 {
    return &k_descriptor;
}
