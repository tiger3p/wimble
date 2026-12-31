//! Wimble C ABI v1 shared library (`libwimble.{dylib,so}`, `include/wimble.h`).
//!
//! Zero-copy binary C ABI modeled after `bmo.h`:
//! - Lock-free concurrent `WimbleReader` (immutable snapshots).
//! - Reusable per-thread `WimbleWorkspace` (`arena.reset(.retain_capacity)` — zero
//!   steady-state malloc/free per query, flat output slices borrowing from `ws`).
//! - Pre-compiled `WimblePreparedQuery` skipping repeated query parsing.
//! - Direct binary `WimbleFieldInput` / `WimbleDocInput` ingest (including
//!   multi-threaded `addDocumentsParallel` for large batches) with zero JSON on
//!   the hot path.
const std = @import("std");
const wimble = @import("wimble");
const embedded = @import("embedded");

const Allocator = std.mem.Allocator;

pub const WIMBLE_ABI_VERSION: u32 = 1;

pub const Status = enum(i32) {
    ok = 0,
    invalid_arg = -1,
    invalid_schema = -2,
    invalid_document = -3,
    invalid_query = -4,
    unknown_field = -5,
    field_type_mismatch = -6,
    io = -7,
    corrupt = -8,
    out_of_memory = -9,
    internal = -10,
};

pub const ValueKind = enum(u8) {
    string = 0,
    u64 = 1,
    i64 = 2,
    f64 = 3,
    f32 = 4,
    boolean = 5,
    date_micros = 6,
    binary = 7,
    json = 8,
    dense_f32 = 9,
    sparse_f32 = 10,
    multi_dense_f32 = 11,
};

pub const WimbleHit = extern struct {
    segment: u32,
    doc_id: u32,
    score: f32,
};

pub const WimbleFieldInfo = extern struct {
    field_id: u16,
    field_type: u8,
    flags: u8,
    dimensions: u16,
    vector_kind: u8,
    _reserved: u8 = 0,
    name_ptr: [*]const u8,
    name_len: usize,
};

pub const WimbleFieldInput = extern struct {
    field_id: u16,
    kind: u8,
    _reserved: [5]u8 = @splat(0),
    bytes_ptr: ?[*]const u8 = null,
    bytes_len: usize = 0,
    f32_ptr: ?[*]const f32 = null,
    u32_ptr: ?[*]const u32 = null,
    vec_len: usize = 0,
    u64_val: u64 = 0,
    i64_val: i64 = 0,
    f64_val: f64 = 0,
};

pub const WimbleDocInput = extern struct {
    fields: ?[*]const WimbleFieldInput,
    field_count: usize,
};

pub const WimbleStoredField = extern struct {
    field_id: u16,
    kind: u8,
    _reserved: [5]u8 = @splat(0),
    bytes_ptr: ?[*]const u8 = null,
    bytes_len: usize = 0,
    f32_ptr: ?[*]const f32 = null,
    u32_ptr: ?[*]const u32 = null,
    vec_len: usize = 0,
    u64_val: u64 = 0,
    i64_val: i64 = 0,
    f64_val: f64 = 0,
};

pub const WimbleTermBucket = extern struct {
    key_ptr: [*]const u8,
    key_len: usize,
    count: u64,
};

pub const WimbleNumericStats = extern struct {
    count: u64 = 0,
    matched_docs: u64 = 0,
    missing_docs: u64 = 0,
    has_min_max: u8 = 0,
    sum_kind: u8 = 0,
    _reserved: [6]u8 = @splat(0),
    min_f64: f64 = 0,
    max_f64: f64 = 0,
    sum_f64: f64 = 0,
    avg_f64: f64 = 0,
    min_i64: i64 = 0,
    max_i64: i64 = 0,
    sum_i64: i64 = 0,
    min_u64: u64 = 0,
    max_u64: u64 = 0,
    sum_u64: u64 = 0,
};

pub const WimbleWriter = opaque {};
pub const WimbleReader = opaque {};
pub const WimbleWorkspace = opaque {};
pub const WimblePreparedQuery = opaque {};

const WriterHandle = struct {
    allocator: Allocator,
    threaded: std.Io.Threaded,
    writer: wimble.IndexWriter,
};

const ReaderHandle = struct {
    allocator: Allocator,
    threaded: std.Io.Threaded,
    reader: wimble.IndexReader,
};

const WorkspaceHandle = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    stored_arena: std.heap.ArenaAllocator,
    hits: std.ArrayList(WimbleHit) = .empty,
    stored: std.ArrayList(WimbleStoredField) = .empty,
    buckets: std.ArrayList(WimbleTermBucket) = .empty,
    typed_fields: std.ArrayList(wimble.TypedField) = .empty,
    typed_docs: std.ArrayList(wimble.TypedDocument) = .empty,

    fn resetScratch(self: *WorkspaceHandle) Allocator {
        _ = self.arena.reset(.retain_capacity);
        self.hits.clearRetainingCapacity();
        self.buckets.clearRetainingCapacity();
        self.typed_fields.clearRetainingCapacity();
        self.typed_docs.clearRetainingCapacity();
        return self.arena.allocator();
    }

    /// Separate scratch arena for `wimble_doc_stored` so callers can iterate
    /// `WimbleHit*` returned by search while fetching stored fields per hit
    /// without invalidating `ws.hits`.
    fn resetStoredScratch(self: *WorkspaceHandle) Allocator {
        _ = self.stored_arena.reset(.retain_capacity);
        self.stored.clearRetainingCapacity();
        return self.stored_arena.allocator();
    }
};

const PreparedQueryHandle = struct {
    allocator: Allocator,
    prepared: wimble.PreparedQuery,
};

threadlocal var last_error_buf: [256]u8 = @splat(0);

fn clearLastError() void {
    last_error_buf[0] = 0;
}

fn setLastError(msg: []const u8) void {
    const n = @min(msg.len, last_error_buf.len - 1);
    @memcpy(last_error_buf[0..n], msg[0..n]);
    last_error_buf[n] = 0;
}

fn mapError(err: anyerror) i32 {
    setLastError(@errorName(err));
    return @intFromEnum(switch (err) {
        error.OutOfMemory => Status.out_of_memory,
        error.InvalidSchema, error.DuplicateField, error.TooManyFields, error.InvalidAnnOptions, error.UnknownAnalyzer, error.InvalidDimensions => Status.invalid_schema,
        error.InvalidDocument, error.InvalidVector, error.InvalidUtf8 => Status.invalid_document,
        error.InvalidQuery => Status.invalid_query,
        error.UnknownField => Status.unknown_field,
        error.FieldTypeMismatch => Status.field_type_mismatch,
        error.CorruptFile, error.CorruptIndex => Status.corrupt,
        error.FileNotFound, error.AccessDenied, error.NotDir, error.IsDir, error.PathAlreadyExists, error.IndexNotFound => Status.io,
        else => Status.internal,
    });
}

fn dupCString(bytes: []const u8) ?[*:0]u8 {
    const raw = std.c.malloc(bytes.len + 1) orelse return null;
    const dst: [*]u8 = @ptrCast(raw);
    if (bytes.len != 0) @memcpy(dst[0..bytes.len], bytes);
    dst[bytes.len] = 0;
    return @ptrCast(dst);
}

fn cStrSlice(ptr: ?[*:0]const u8) ?[]const u8 {
    const p = ptr orelse return null;
    return std.mem.span(p);
}

fn cBufSlice(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (len == 0) return "";
    const p = ptr orelse return null;
    return p[0..len];
}

fn asWriter(ptr: ?*WimbleWriter) ?*WriterHandle {
    const p = ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

fn asConstWriter(ptr: ?*const WimbleWriter) ?*const WriterHandle {
    const p = ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

fn asReader(ptr: ?*WimbleReader) ?*ReaderHandle {
    const p = ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

fn asConstReader(ptr: ?*const WimbleReader) ?*const ReaderHandle {
    const p = ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

fn asWorkspace(ptr: ?*WimbleWorkspace) ?*WorkspaceHandle {
    const p = ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

fn asPrepared(ptr: ?*const WimblePreparedQuery) ?*const PreparedQueryHandle {
    const p = ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

fn asMutPrepared(ptr: ?*WimblePreparedQuery) ?*PreparedQueryHandle {
    const p = ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

fn parseVecMode(mode: u8) !wimble.vector.SearchMode {
    return switch (mode) {
        0 => .automatic,
        1 => .exact,
        2 => .ann,
        else => error.InvalidQuery,
    };
}

fn abiFieldType(ft: wimble.FieldType) u8 {
    return switch (ft) {
        .text => 0,
        .string => 1,
        .u64 => 2,
        .i64 => 3,
        .f64 => 4,
        .vector => 5,
        .binary => 6,
        .date => 7,
        .f32 => 8,
        .boolean => 9,
        .json => 10,
        else => 255,
    };
}

fn abiVectorKind(vk: @FieldType(wimble.FieldDef, "vector_kind")) u8 {
    return switch (vk) {
        .dense => 0,
        .sparse => 1,
        .multi_dense => 2,
    };
}

fn fillFieldInfo(schema: *const wimble.Schema, field_id: u16, out_info: *WimbleFieldInfo) i32 {
    if (field_id >= schema.fields.items.len) return @intFromEnum(Status.unknown_field);
    const f = schema.fields.items[field_id];
    var flags: u8 = 0;
    if (f.indexed) flags |= 1;
    if (f.stored) flags |= 2;
    if (f.fast) flags |= 4;
    if (f.multi_valued) flags |= 8;
    out_info.* = .{
        .field_id = field_id,
        .field_type = abiFieldType(f.type),
        .flags = flags,
        .dimensions = f.dimensions,
        .vector_kind = abiVectorKind(f.vector_kind),
        .name_ptr = f.name.ptr,
        .name_len = f.name.len,
    };
    return @intFromEnum(Status.ok);
}

fn parseQueryAndFilter(arena: Allocator, schema: *const wimble.Schema, query_raw: []const u8, filter_raw: []const u8) !wimble.Query {
    const qt = std.mem.trim(u8, query_raw, " \t\r\n");
    const base: wimble.Query = if (qt.len == 0 or std.mem.eql(u8, qt, "*"))
        .{ .root = .match_all }
    else
        try wimble.query_parser.parse(arena, schema, qt);

    const ft = std.mem.trim(u8, filter_raw, " \t\r\n");
    if (ft.len == 0) return base;
    const filt = try wimble.query_parser.parse(arena, schema, ft);
    if (base.root == .match_all) return filt;

    const musts = try arena.alloc(@FieldType(wimble.Query, "root"), 2);
    musts[0] = base.root;
    musts[1] = filt.root;
    return .{ .root = .{ .boolean = .{ .musts = musts, .shoulds = &.{}, .must_nots = &.{} } } };
}

fn parseOptionalFilter(arena: Allocator, schema: *const wimble.Schema, filter_raw: []const u8) !?wimble.Query {
    const ft = std.mem.trim(u8, filter_raw, " \t\r\n");
    if (ft.len == 0) return null;
    return try wimble.query_parser.parse(arena, schema, ft);
}

fn copyHitsToWorkspace(ws: *WorkspaceHandle, src: []const wimble.Hit) !void {
    try ws.hits.ensureTotalCapacity(ws.allocator, src.len);
    ws.hits.items.len = src.len;
    for (src, ws.hits.items) |h, *dst| {
        dst.* = .{
            .segment = h.segment_ord,
            .doc_id = h.doc_id,
            .score = h.score,
        };
    }
}

fn convertFieldInput(schema: *const wimble.Schema, inp: WimbleFieldInput) !wimble.TypedField {
    if (inp.field_id >= schema.fields.items.len) return error.UnknownField;
    const kind = std.enums.fromInt(ValueKind, inp.kind) orelse return error.InvalidDocument;
    const val: wimble.Value = switch (kind) {
        .string => .{ .string = cBufSlice(inp.bytes_ptr, inp.bytes_len) orelse return error.InvalidDocument },
        .binary => .{ .binary = cBufSlice(inp.bytes_ptr, inp.bytes_len) orelse return error.InvalidDocument },
        .json => .{ .json = cBufSlice(inp.bytes_ptr, inp.bytes_len) orelse return error.InvalidDocument },
        .u64 => .{ .u64 = inp.u64_val },
        .i64 => .{ .i64 = inp.i64_val },
        .date_micros => .{ .date = .{ .unix_micros = inp.i64_val } },
        .f64 => .{ .f64 = inp.f64_val },
        .f32 => .{ .f32 = @floatCast(inp.f64_val) },
        .boolean => .{ .boolean = inp.u64_val != 0 },
        .dense_f32 => blk: {
            if (inp.vec_len == 0) return error.InvalidVector;
            const p = inp.f32_ptr orelse return error.InvalidVector;
            break :blk .{ .vector = .{ .dense = p[0..inp.vec_len] } };
        },
        .sparse_f32 => blk: {
            if (inp.vec_len == 0) {
                break :blk .{ .vector = .{ .sparse = .{ .indices = &.{}, .values = &.{} } } };
            }
            const ip = inp.u32_ptr orelse return error.InvalidVector;
            const vp = inp.f32_ptr orelse return error.InvalidVector;
            break :blk .{ .vector = .{ .sparse = .{
                .indices = ip[0..inp.vec_len],
                .values = vp[0..inp.vec_len],
            } } };
        },
        .multi_dense_f32 => blk: {
            if (inp.vec_len == 0 or inp.u64_val == 0 or inp.u64_val > std.math.maxInt(u32)) return error.InvalidVector;
            const rows: u32 = @intCast(inp.u64_val);
            if (inp.vec_len % rows != 0) return error.InvalidVector;
            const p = inp.f32_ptr orelse return error.InvalidVector;
            break :blk .{ .vector = .{ .multi_dense = .{
                .values = p[0..inp.vec_len],
                .rows = rows,
            } } };
        },
    };
    try val.validateType(schema.fields.items[inp.field_id]);
    return .{ .field = inp.field_id, .value = val };
}

// ---------------------------------------------------------------------------
// Exported C ABI functions
// ---------------------------------------------------------------------------

export fn wimble_abi_version() callconv(.c) u32 {
    return WIMBLE_ABI_VERSION;
}

export fn wimble_version() callconv(.c) [*:0]const u8 {
    return embedded.version ++ "";
}

export fn wimble_status_message(code: i32) callconv(.c) [*:0]const u8 {
    return switch (code) {
        0 => "ok",
        -1 => "invalid_arg",
        -2 => "invalid_schema",
        -3 => "invalid_document",
        -4 => "invalid_query",
        -5 => "unknown_field",
        -6 => "field_type_mismatch",
        -7 => "io_error",
        -8 => "corrupt_index",
        -9 => "out_of_memory",
        else => "internal_error",
    };
}

export fn wimble_last_error() callconv(.c) [*:0]const u8 {
    return @ptrCast(&last_error_buf[0]);
}

export fn wimble_string_free(ptr: ?[*:0]u8) callconv(.c) void {
    if (ptr) |p| std.c.free(p);
}

export fn wimble_workspace_create(out_ws: ?*?*WimbleWorkspace) callconv(.c) i32 {
    clearLastError();
    const out = out_ws orelse return @intFromEnum(Status.invalid_arg);
    out.* = null;
    const a = std.heap.c_allocator;
    const ws = a.create(WorkspaceHandle) catch |err| return mapError(err);
    ws.* = .{
        .allocator = a,
        .arena = std.heap.ArenaAllocator.init(a),
        .stored_arena = std.heap.ArenaAllocator.init(a),
    };
    out.* = @ptrCast(ws);
    return @intFromEnum(Status.ok);
}

export fn wimble_workspace_destroy(ptr: ?*WimbleWorkspace) callconv(.c) void {
    const ws = asWorkspace(ptr) orelse return;
    const a = ws.allocator;
    ws.hits.deinit(a);
    ws.stored.deinit(a);
    ws.buckets.deinit(a);
    ws.typed_fields.deinit(a);
    ws.typed_docs.deinit(a);
    ws.stored_arena.deinit();
    ws.arena.deinit();
    a.destroy(ws);
}

fn createWriterHandle(a: Allocator, path: []const u8, schema_json: []const u8) !*WriterHandle {
    var schema = try embedded.parseSchemaJson(a, schema_json);
    defer schema.deinit();

    const h = try a.create(WriterHandle);
    errdefer a.destroy(h);
    h.allocator = a;
    h.threaded = std.Io.Threaded.init(a, .{});
    errdefer h.threaded.deinit();
    h.writer = try wimble.IndexWriter.create(a, h.threaded.io(), path, &schema);
    errdefer h.writer.deinit();
    try h.writer.commit();
    return h;
}

fn openWriterHandle(a: Allocator, path: []const u8) !*WriterHandle {
    const h = try a.create(WriterHandle);
    errdefer a.destroy(h);
    h.allocator = a;
    h.threaded = std.Io.Threaded.init(a, .{});
    errdefer h.threaded.deinit();
    h.writer = try wimble.IndexWriter.open(a, h.threaded.io(), path);
    return h;
}

fn openReaderHandle(a: Allocator, path: []const u8) !*ReaderHandle {
    const h = try a.create(ReaderHandle);
    errdefer a.destroy(h);
    h.allocator = a;
    h.threaded = std.Io.Threaded.init(a, .{});
    errdefer h.threaded.deinit();
    h.reader = try wimble.IndexReader.open(a, h.threaded.io(), path);
    return h;
}

export fn wimble_writer_create_json(
    path_c: ?[*:0]const u8,
    schema_ptr: ?[*]const u8,
    schema_len: usize,
    out_writer: ?*?*WimbleWriter,
) callconv(.c) i32 {
    clearLastError();
    const out = out_writer orelse return @intFromEnum(Status.invalid_arg);
    out.* = null;
    const path = cStrSlice(path_c) orelse return @intFromEnum(Status.invalid_arg);
    if (path.len == 0) return @intFromEnum(Status.invalid_arg);
    const schema_json = cBufSlice(schema_ptr, schema_len) orelse return @intFromEnum(Status.invalid_arg);
    if (schema_json.len == 0) return @intFromEnum(Status.invalid_schema);

    const h = createWriterHandle(std.heap.c_allocator, path, schema_json) catch |err| return mapError(err);
    out.* = @ptrCast(h);
    return @intFromEnum(Status.ok);
}

export fn wimble_writer_open(
    path_c: ?[*:0]const u8,
    out_writer: ?*?*WimbleWriter,
) callconv(.c) i32 {
    clearLastError();
    const out = out_writer orelse return @intFromEnum(Status.invalid_arg);
    out.* = null;
    const path = cStrSlice(path_c) orelse return @intFromEnum(Status.invalid_arg);
    if (path.len == 0) return @intFromEnum(Status.invalid_arg);

    const h = openWriterHandle(std.heap.c_allocator, path) catch |err| return mapError(err);
    out.* = @ptrCast(h);
    return @intFromEnum(Status.ok);
}

export fn wimble_writer_destroy(ptr: ?*WimbleWriter) callconv(.c) void {
    const h = asWriter(ptr) orelse return;
    const a = h.allocator;
    h.writer.deinit();
    h.threaded.deinit();
    a.destroy(h);
}

export fn wimble_writer_field_count(ptr: ?*const WimbleWriter) callconv(.c) u16 {
    const h = asConstWriter(ptr) orelse return 0;
    return @intCast(h.writer.mn.schema.fields.items.len);
}

export fn wimble_writer_field_id(ptr: ?*const WimbleWriter, name_ptr: ?[*]const u8, name_len: usize) callconv(.c) i32 {
    clearLastError();
    const h = asConstWriter(ptr) orelse return @intFromEnum(Status.invalid_arg);
    const name = cBufSlice(name_ptr, name_len) orelse return @intFromEnum(Status.invalid_arg);
    if (h.writer.mn.schema.fieldByName(name)) |fid| return @intCast(fid);
    return @intFromEnum(Status.unknown_field);
}

export fn wimble_writer_field_info(ptr: ?*const WimbleWriter, field_id: u16, out_info: ?*WimbleFieldInfo) callconv(.c) i32 {
    clearLastError();
    const h = asConstWriter(ptr) orelse return @intFromEnum(Status.invalid_arg);
    const out = out_info orelse return @intFromEnum(Status.invalid_arg);
    return fillFieldInfo(&h.writer.mn.schema, field_id, out);
}

export fn wimble_writer_schema_json(ptr: ?*const WimbleWriter, out_json: ?*?[*:0]u8) callconv(.c) i32 {
    clearLastError();
    const out = out_json orelse return @intFromEnum(Status.invalid_arg);
    out.* = null;
    const h = asConstWriter(ptr) orelse return @intFromEnum(Status.invalid_arg);
    const raw = embedded.serializeSchemaJson(h.allocator, &h.writer.mn.schema) catch |err| return mapError(err);
    defer h.allocator.free(raw);
    out.* = dupCString(raw) orelse return @intFromEnum(Status.out_of_memory);
    return @intFromEnum(Status.ok);
}

export fn wimble_writer_add_doc(
    writer_ptr: ?*WimbleWriter,
    ws_ptr: ?*WimbleWorkspace,
    fields_ptr: ?[*]const WimbleFieldInput,
    field_count: usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asWriter(writer_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    if (field_count > 0 and fields_ptr == null) return @intFromEnum(Status.invalid_arg);

    _ = ws.resetScratch();
    ws.typed_fields.ensureTotalCapacity(ws.allocator, field_count) catch |err| return mapError(err);
    if (field_count > 0) {
        const inputs = fields_ptr.?[0..field_count];
        for (inputs) |inp| {
            const tf = convertFieldInput(&h.writer.mn.schema, inp) catch |err| return mapError(err);
            ws.typed_fields.appendAssumeCapacity(tf);
        }
    }
    h.writer.addDocument(.{ .fields = ws.typed_fields.items }) catch |err| return mapError(err);
    return @intFromEnum(Status.ok);
}

export fn wimble_writer_add_batch(
    writer_ptr: ?*WimbleWriter,
    ws_ptr: ?*WimbleWorkspace,
    docs_ptr: ?[*]const WimbleDocInput,
    doc_count: usize,
    threads: u32,
) callconv(.c) i32 {
    clearLastError();
    const h = asWriter(writer_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    if (doc_count == 0) return @intFromEnum(Status.ok);
    const docs_in = (docs_ptr orelse return @intFromEnum(Status.invalid_arg))[0..doc_count];

    _ = ws.resetScratch();
    var total_fields: usize = 0;
    for (docs_in) |d| {
        if (d.field_count > 0 and d.fields == null) return @intFromEnum(Status.invalid_arg);
        total_fields = std.math.add(usize, total_fields, d.field_count) catch return @intFromEnum(Status.out_of_memory);
    }

    ws.typed_fields.ensureTotalCapacity(ws.allocator, total_fields) catch |err| return mapError(err);
    ws.typed_docs.ensureTotalCapacity(ws.allocator, doc_count) catch |err| return mapError(err);

    for (docs_in) |d| {
        const start = ws.typed_fields.items.len;
        if (d.field_count > 0) {
            for (d.fields.?[0..d.field_count]) |inp| {
                const tf = convertFieldInput(&h.writer.mn.schema, inp) catch |err| return mapError(err);
                ws.typed_fields.appendAssumeCapacity(tf);
            }
        }
        ws.typed_docs.appendAssumeCapacity(.{ .fields = ws.typed_fields.items[start..] });
    }

    if (threads > 1 and doc_count >= 64) {
        h.writer.addDocumentsParallel(ws.typed_docs.items, .{ .workers = threads }) catch |err| return mapError(err);
    } else {
        for (ws.typed_docs.items) |doc| {
            h.writer.addDocument(doc) catch |err| return mapError(err);
        }
    }
    return @intFromEnum(Status.ok);
}

export fn wimble_writer_update_doc(
    writer_ptr: ?*WimbleWriter,
    ws_ptr: ?*WimbleWorkspace,
    key_field_ptr: ?[*]const u8,
    key_field_len: usize,
    key_val_ptr: ?[*]const u8,
    key_val_len: usize,
    fields_ptr: ?[*]const WimbleFieldInput,
    field_count: usize,
    out_deleted: ?*u64,
) callconv(.c) i32 {
    clearLastError();
    const h = asWriter(writer_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const key_field = cBufSlice(key_field_ptr, key_field_len) orelse return @intFromEnum(Status.invalid_arg);
    const key_val = cBufSlice(key_val_ptr, key_val_len) orelse return @intFromEnum(Status.invalid_arg);
    if (key_field.len == 0 or (field_count > 0 and fields_ptr == null)) return @intFromEnum(Status.invalid_arg);

    _ = ws.resetScratch();
    ws.typed_fields.ensureTotalCapacity(ws.allocator, field_count) catch |err| return mapError(err);
    if (field_count > 0) {
        for (fields_ptr.?[0..field_count]) |inp| {
            const tf = convertFieldInput(&h.writer.mn.schema, inp) catch |err| return mapError(err);
            ws.typed_fields.appendAssumeCapacity(tf);
        }
    }
    const deleted = h.writer.updateDocument(key_field, key_val, .{ .fields = ws.typed_fields.items }) catch |err| return mapError(err);
    if (out_deleted) |od| od.* = @intCast(deleted);
    return @intFromEnum(Status.ok);
}

export fn wimble_writer_delete_term(
    writer_ptr: ?*WimbleWriter,
    field_ptr: ?[*]const u8,
    field_len: usize,
    term_ptr: ?[*]const u8,
    term_len: usize,
    out_deleted: ?*u64,
) callconv(.c) i32 {
    clearLastError();
    const h = asWriter(writer_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const field = cBufSlice(field_ptr, field_len) orelse return @intFromEnum(Status.invalid_arg);
    const term = cBufSlice(term_ptr, term_len) orelse return @intFromEnum(Status.invalid_arg);
    if (field.len == 0) return @intFromEnum(Status.invalid_arg);

    const fid = h.writer.mn.schema.fieldByName(field) orelse return @intFromEnum(Status.unknown_field);
    const def = h.writer.mn.schema.field(fid);
    const deleted = (if (def.type == .string)
        h.writer.deleteExactTerm(field, term)
    else
        h.writer.deleteTerm(field, term)) catch |err| return mapError(err);
    if (out_deleted) |od| od.* = @intCast(deleted);
    return @intFromEnum(Status.ok);
}

export fn wimble_writer_delete_query(
    writer_ptr: ?*WimbleWriter,
    ws_ptr: ?*WimbleWorkspace,
    query_ptr: ?[*]const u8,
    query_len: usize,
    out_deleted: ?*u64,
) callconv(.c) i32 {
    clearLastError();
    const h = asWriter(writer_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const q_raw = cBufSlice(query_ptr, query_len) orelse return @intFromEnum(Status.invalid_arg);
    const arena = ws.resetScratch();
    const q = parseQueryAndFilter(arena, &h.writer.mn.schema, q_raw, "") catch |err| return mapError(err);
    const deleted = h.writer.deleteQuery(q) catch |err| return mapError(err);
    if (out_deleted) |od| od.* = @intCast(deleted);
    return @intFromEnum(Status.ok);
}

export fn wimble_writer_commit(writer_ptr: ?*WimbleWriter) callconv(.c) i32 {
    clearLastError();
    const h = asWriter(writer_ptr) orelse return @intFromEnum(Status.invalid_arg);
    h.writer.commit() catch |err| return mapError(err);
    return @intFromEnum(Status.ok);
}

export fn wimble_writer_rollback(writer_ptr: ?*WimbleWriter) callconv(.c) i32 {
    clearLastError();
    const h = asWriter(writer_ptr) orelse return @intFromEnum(Status.invalid_arg);
    h.writer.rollback() catch |err| return mapError(err);
    return @intFromEnum(Status.ok);
}

export fn wimble_writer_optimize(writer_ptr: ?*WimbleWriter) callconv(.c) i32 {
    clearLastError();
    const h = asWriter(writer_ptr) orelse return @intFromEnum(Status.invalid_arg);
    h.writer.optimize() catch |err| return mapError(err);
    return @intFromEnum(Status.ok);
}

// ---------------------------------------------------------------------------
// Lock-free concurrent Reader
// ---------------------------------------------------------------------------

export fn wimble_reader_open(path_c: ?[*:0]const u8, out_reader: ?*?*WimbleReader) callconv(.c) i32 {
    clearLastError();
    const out = out_reader orelse return @intFromEnum(Status.invalid_arg);
    out.* = null;
    const path = cStrSlice(path_c) orelse return @intFromEnum(Status.invalid_arg);
    if (path.len == 0) return @intFromEnum(Status.invalid_arg);

    const h = openReaderHandle(std.heap.c_allocator, path) catch |err| return mapError(err);
    out.* = @ptrCast(h);
    return @intFromEnum(Status.ok);
}

export fn wimble_reader_refresh(reader_ptr: ?*WimbleReader, out_changed: ?*u8) callconv(.c) i32 {
    clearLastError();
    const h = asReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const changed = h.reader.refresh() catch |err| return mapError(err);
    if (out_changed) |oc| oc.* = @intFromBool(changed);
    return @intFromEnum(Status.ok);
}

export fn wimble_reader_destroy(reader_ptr: ?*WimbleReader) callconv(.c) void {
    const h = asReader(reader_ptr) orelse return;
    const a = h.allocator;
    h.reader.deinit();
    h.threaded.deinit();
    a.destroy(h);
}

export fn wimble_reader_num_docs(reader_ptr: ?*const WimbleReader) callconv(.c) u64 {
    const h = asConstReader(reader_ptr) orelse return 0;
    return h.reader.numDocs();
}

export fn wimble_reader_num_segments(reader_ptr: ?*const WimbleReader) callconv(.c) u64 {
    const h = asConstReader(reader_ptr) orelse return 0;
    return @intCast(h.reader.numSegments());
}

export fn wimble_reader_field_count(reader_ptr: ?*const WimbleReader) callconv(.c) u16 {
    const h = asConstReader(reader_ptr) orelse return 0;
    return @intCast(h.reader.schema.fields.items.len);
}

export fn wimble_reader_field_id(reader_ptr: ?*const WimbleReader, name_ptr: ?[*]const u8, name_len: usize) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const name = cBufSlice(name_ptr, name_len) orelse return @intFromEnum(Status.invalid_arg);
    if (h.reader.schema.fieldByName(name)) |fid| return @intCast(fid);
    return @intFromEnum(Status.unknown_field);
}

export fn wimble_reader_field_info(reader_ptr: ?*const WimbleReader, field_id: u16, out_info: ?*WimbleFieldInfo) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const out = out_info orelse return @intFromEnum(Status.invalid_arg);
    return fillFieldInfo(&h.reader.schema, field_id, out);
}

export fn wimble_reader_schema_json(reader_ptr: ?*const WimbleReader, out_json: ?*?[*:0]u8) callconv(.c) i32 {
    clearLastError();
    const out = out_json orelse return @intFromEnum(Status.invalid_arg);
    out.* = null;
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const raw = embedded.serializeSchemaJson(h.allocator, &h.reader.schema) catch |err| return mapError(err);
    defer h.allocator.free(raw);
    out.* = dupCString(raw) orelse return @intFromEnum(Status.out_of_memory);
    return @intFromEnum(Status.ok);
}

// ---------------------------------------------------------------------------
// Prepared Queries
// ---------------------------------------------------------------------------

export fn wimble_query_prepare(
    reader_ptr: ?*const WimbleReader,
    query_ptr: ?[*]const u8,
    query_len: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    out_query: ?*?*WimblePreparedQuery,
) callconv(.c) i32 {
    clearLastError();
    const out = out_query orelse return @intFromEnum(Status.invalid_arg);
    out.* = null;
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const q_raw = cBufSlice(query_ptr, query_len) orelse return @intFromEnum(Status.invalid_arg);
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);

    const a = std.heap.c_allocator;
    var parse_arena = std.heap.ArenaAllocator.init(a);
    defer parse_arena.deinit();

    const parsed = parseQueryAndFilter(parse_arena.allocator(), &h.reader.schema, q_raw, f_raw) catch |err| return mapError(err);
    const pq = h.reader.prepare(a, parsed) catch |err| return mapError(err);

    const pqh = a.create(PreparedQueryHandle) catch |err| {
        var tmp = pq;
        tmp.deinit();
        return mapError(err);
    };
    pqh.* = .{ .allocator = a, .prepared = pq };
    out.* = @ptrCast(pqh);
    return @intFromEnum(Status.ok);
}

export fn wimble_query_destroy(ptr: ?*WimblePreparedQuery) callconv(.c) void {
    const pqh = asMutPrepared(ptr) orelse return;
    const a = pqh.allocator;
    pqh.prepared.deinit();
    a.destroy(pqh);
}

// ---------------------------------------------------------------------------
// Hot-path Search / KNN / Hybrid / Stored Fields / Aggregations (zero JSON!)
// ---------------------------------------------------------------------------

export fn wimble_search(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    query_ptr: ?[*]const u8,
    query_len: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    top_k: u32,
    out_hits: ?*?[*]const WimbleHit,
    out_count: ?*usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const oh = out_hits orelse return @intFromEnum(Status.invalid_arg);
    const oc = out_count orelse return @intFromEnum(Status.invalid_arg);
    oh.* = null;
    oc.* = 0;

    const q_raw = cBufSlice(query_ptr, query_len) orelse return @intFromEnum(Status.invalid_arg);
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);

    const arena = ws.resetScratch();
    const q = parseQueryAndFilter(arena, &h.reader.schema, q_raw, f_raw) catch |err| return mapError(err);
    const hits = h.reader.search(arena, q, top_k) catch |err| return mapError(err);
    copyHitsToWorkspace(ws, hits) catch |err| return mapError(err);

    oh.* = if (ws.hits.items.len > 0) ws.hits.items.ptr else null;
    oc.* = ws.hits.items.len;
    return @intFromEnum(Status.ok);
}

export fn wimble_search_prepared(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    pq_ptr: ?*const WimblePreparedQuery,
    top_k: u32,
    out_hits: ?*?[*]const WimbleHit,
    out_count: ?*usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const pq = asPrepared(pq_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const oh = out_hits orelse return @intFromEnum(Status.invalid_arg);
    const oc = out_count orelse return @intFromEnum(Status.invalid_arg);
    oh.* = null;
    oc.* = 0;

    const arena = ws.resetScratch();
    const hits = h.reader.searchPrepared(arena, &pq.prepared, top_k) catch |err| return mapError(err);
    copyHitsToWorkspace(ws, hits) catch |err| return mapError(err);

    oh.* = if (ws.hits.items.len > 0) ws.hits.items.ptr else null;
    oc.* = ws.hits.items.len;
    return @intFromEnum(Status.ok);
}

export fn wimble_search_sorted(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    query_ptr: ?[*]const u8,
    query_len: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    sort_field_id: u16,
    desc: u8,
    top_k: u32,
    out_hits: ?*?[*]const WimbleHit,
    out_count: ?*usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const oh = out_hits orelse return @intFromEnum(Status.invalid_arg);
    const oc = out_count orelse return @intFromEnum(Status.invalid_arg);
    oh.* = null;
    oc.* = 0;

    if (sort_field_id >= h.reader.schema.fields.items.len) return @intFromEnum(Status.unknown_field);
    const fdef = h.reader.schema.fields.items[sort_field_id];
    const sort_spec: wimble.SortSpec = if (fdef.type.isNumeric())
        .{ .kind = .numeric, .field = sort_field_id, .desc = desc != 0 }
    else if (fdef.type == .string or fdef.type == .text)
        .{ .kind = .string, .field = sort_field_id, .desc = desc != 0 }
    else
        return @intFromEnum(Status.invalid_query);

    const q_raw = cBufSlice(query_ptr, query_len) orelse return @intFromEnum(Status.invalid_arg);
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);

    const arena = ws.resetScratch();
    const q = parseQueryAndFilter(arena, &h.reader.schema, q_raw, f_raw) catch |err| return mapError(err);
    const hits = h.reader.searchSorted(arena, q, sort_spec, top_k) catch |err| return mapError(err);
    copyHitsToWorkspace(ws, hits) catch |err| return mapError(err);

    oh.* = if (ws.hits.items.len > 0) ws.hits.items.ptr else null;
    oc.* = ws.hits.items.len;
    return @intFromEnum(Status.ok);
}

export fn wimble_count(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    query_ptr: ?[*]const u8,
    query_len: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    out_total: ?*u64,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ot = out_total orelse return @intFromEnum(Status.invalid_arg);
    ot.* = 0;

    const q_raw = cBufSlice(query_ptr, query_len) orelse return @intFromEnum(Status.invalid_arg);
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);

    const arena = ws.resetScratch();
    const q = parseQueryAndFilter(arena, &h.reader.schema, q_raw, f_raw) catch |err| return mapError(err);
    ot.* = h.reader.count(arena, q) catch |err| return mapError(err);
    return @intFromEnum(Status.ok);
}

export fn wimble_count_prepared(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    pq_ptr: ?*const WimblePreparedQuery,
    out_total: ?*u64,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const pq = asPrepared(pq_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ot = out_total orelse return @intFromEnum(Status.invalid_arg);
    ot.* = 0;

    const arena = ws.resetScratch();
    ot.* = h.reader.countPrepared(arena, &pq.prepared) catch |err| return mapError(err);
    return @intFromEnum(Status.ok);
}

export fn wimble_knn_f32(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    field_id: u16,
    vec_ptr: ?[*]const f32,
    dim: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    top_k: u32,
    mode: u8,
    out_hits: ?*?[*]const WimbleHit,
    out_count: ?*usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const oh = out_hits orelse return @intFromEnum(Status.invalid_arg);
    const oc = out_count orelse return @intFromEnum(Status.invalid_arg);
    oh.* = null;
    oc.* = 0;

    if (field_id >= h.reader.schema.fields.items.len) return @intFromEnum(Status.unknown_field);
    if (h.reader.schema.fields.items[field_id].type != .vector) return @intFromEnum(Status.field_type_mismatch);
    if (dim == 0) return @intFromEnum(Status.invalid_arg);
    const vec = (vec_ptr orelse return @intFromEnum(Status.invalid_arg))[0..dim];
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);
    const vec_mode = parseVecMode(mode) catch |err| return mapError(err);

    const arena = ws.resetScratch();
    const filt = parseOptionalFilter(arena, &h.reader.schema, f_raw) catch |err| return mapError(err);
    const res = h.reader.knnSearch(arena, field_id, vec, top_k, filt, .{ .mode = vec_mode }) catch |err| return mapError(err);
    copyHitsToWorkspace(ws, res.hits) catch |err| return mapError(err);

    oh.* = if (ws.hits.items.len > 0) ws.hits.items.ptr else null;
    oc.* = ws.hits.items.len;
    return @intFromEnum(Status.ok);
}

export fn wimble_sparse_search(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    field_id: u16,
    indices_ptr: ?[*]const u32,
    values_ptr: ?[*]const f32,
    len: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    top_k: u32,
    mode: u8,
    out_hits: ?*?[*]const WimbleHit,
    out_count: ?*usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const oh = out_hits orelse return @intFromEnum(Status.invalid_arg);
    const oc = out_count orelse return @intFromEnum(Status.invalid_arg);
    oh.* = null;
    oc.* = 0;

    if (field_id >= h.reader.schema.fields.items.len) return @intFromEnum(Status.unknown_field);
    if (h.reader.schema.fields.items[field_id].type != .vector) return @intFromEnum(Status.field_type_mismatch);
    const indices: []const u32 = if (len == 0) &.{} else (indices_ptr orelse return @intFromEnum(Status.invalid_arg))[0..len];
    const values: []const f32 = if (len == 0) &.{} else (values_ptr orelse return @intFromEnum(Status.invalid_arg))[0..len];
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);
    const vec_mode = parseVecMode(mode) catch |err| return mapError(err);

    const arena = ws.resetScratch();
    const filt = parseOptionalFilter(arena, &h.reader.schema, f_raw) catch |err| return mapError(err);
    const res = h.reader.vectorSearch(arena, field_id, .{ .sparse = .{ .indices = indices, .values = values } }, top_k, filt, .{ .mode = vec_mode }) catch |err| return mapError(err);
    copyHitsToWorkspace(ws, res.hits) catch |err| return mapError(err);

    oh.* = if (ws.hits.items.len > 0) ws.hits.items.ptr else null;
    oc.* = ws.hits.items.len;
    return @intFromEnum(Status.ok);
}

export fn wimble_multi_vector_search_ex(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    field_id: u16,
    vec_ptr: ?[*]const f32,
    rows: usize,
    dim: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    top_k: u32,
    mode: u8,
    ef_search: u32,
    rescore_multiplier: u16,
    out_hits: ?*?[*]const WimbleHit,
    out_count: ?*usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const oh = out_hits orelse return @intFromEnum(Status.invalid_arg);
    const oc = out_count orelse return @intFromEnum(Status.invalid_arg);
    oh.* = null;
    oc.* = 0;

    if (field_id >= h.reader.schema.fields.items.len) return @intFromEnum(Status.unknown_field);
    if (h.reader.schema.fields.items[field_id].type != .vector) return @intFromEnum(Status.field_type_mismatch);
    if (rows == 0 or rows > std.math.maxInt(u32) or dim == 0) return @intFromEnum(Status.invalid_arg);
    const total = std.math.mul(usize, rows, dim) catch return @intFromEnum(Status.invalid_arg);
    const vec = (vec_ptr orelse return @intFromEnum(Status.invalid_arg))[0..total];
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);
    const vec_mode = parseVecMode(mode) catch |err| return mapError(err);

    var opts: wimble.vector.SearchOptions = .{ .mode = vec_mode };
    if (ef_search > 0) opts.ef_search = ef_search;
    if (rescore_multiplier > 0) opts.rescore_multiplier = rescore_multiplier;

    const arena = ws.resetScratch();
    const filt = parseOptionalFilter(arena, &h.reader.schema, f_raw) catch |err| return mapError(err);
    const res = h.reader.vectorSearch(arena, field_id, .{ .multi_dense = .{ .values = vec, .rows = @intCast(rows) } }, top_k, filt, opts) catch |err| return mapError(err);
    copyHitsToWorkspace(ws, res.hits) catch |err| return mapError(err);

    oh.* = if (ws.hits.items.len > 0) ws.hits.items.ptr else null;
    oc.* = ws.hits.items.len;
    return @intFromEnum(Status.ok);
}

export fn wimble_multi_vector_search(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    field_id: u16,
    vec_ptr: ?[*]const f32,
    rows: usize,
    dim: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    top_k: u32,
    mode: u8,
    out_hits: ?*?[*]const WimbleHit,
    out_count: ?*usize,
) callconv(.c) i32 {
    return wimble_multi_vector_search_ex(reader_ptr, ws_ptr, field_id, vec_ptr, rows, dim, filter_ptr, filter_len, top_k, mode, 0, 0, out_hits, out_count);
}

export fn wimble_hybrid_f32(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    query_ptr: ?[*]const u8,
    query_len: usize,
    field_id: u16,
    vec_ptr: ?[*]const f32,
    dim: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    top_k: u32,
    rrf_k: f32,
    lexical_weight: f32,
    vector_weight: f32,
    mode: u8,
    out_hits: ?*?[*]const WimbleHit,
    out_count: ?*usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const oh = out_hits orelse return @intFromEnum(Status.invalid_arg);
    const oc = out_count orelse return @intFromEnum(Status.invalid_arg);
    oh.* = null;
    oc.* = 0;

    if (field_id >= h.reader.schema.fields.items.len) return @intFromEnum(Status.unknown_field);
    if (h.reader.schema.fields.items[field_id].type != .vector) return @intFromEnum(Status.field_type_mismatch);
    if (dim == 0) return @intFromEnum(Status.invalid_arg);
    const vec = (vec_ptr orelse return @intFromEnum(Status.invalid_arg))[0..dim];
    const q_raw = cBufSlice(query_ptr, query_len) orelse return @intFromEnum(Status.invalid_arg);
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);
    const vec_mode = parseVecMode(mode) catch |err| return mapError(err);

    const arena = ws.resetScratch();
    const lex_q = parseQueryAndFilter(arena, &h.reader.schema, q_raw, "") catch |err| return mapError(err);
    const filt = parseOptionalFilter(arena, &h.reader.schema, f_raw) catch |err| return mapError(err);
    const hits = h.reader.hybrid(arena, lex_q, field_id, vec, top_k, filt, .{
        .rrf_k = rrf_k,
        .lexical_weight = lexical_weight,
        .vector_weight = vector_weight,
        .vector_search = .{ .mode = vec_mode },
    }) catch |err| return mapError(err);
    copyHitsToWorkspace(ws, hits) catch |err| return mapError(err);

    oh.* = if (ws.hits.items.len > 0) ws.hits.items.ptr else null;
    oc.* = ws.hits.items.len;
    return @intFromEnum(Status.ok);
}

export fn wimble_hybrid_sparse_f32(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    query_ptr: ?[*]const u8,
    query_len: usize,
    field_id: u16,
    indices_ptr: ?[*]const u32,
    values_ptr: ?[*]const f32,
    len: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    top_k: u32,
    rrf_k: f32,
    lexical_weight: f32,
    vector_weight: f32,
    mode: u8,
    out_hits: ?*?[*]const WimbleHit,
    out_count: ?*usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const oh = out_hits orelse return @intFromEnum(Status.invalid_arg);
    const oc = out_count orelse return @intFromEnum(Status.invalid_arg);
    oh.* = null;
    oc.* = 0;

    if (field_id >= h.reader.schema.fields.items.len) return @intFromEnum(Status.unknown_field);
    if (h.reader.schema.fields.items[field_id].type != .vector) return @intFromEnum(Status.field_type_mismatch);
    const indices: []const u32 = if (len == 0) &.{} else (indices_ptr orelse return @intFromEnum(Status.invalid_arg))[0..len];
    const values: []const f32 = if (len == 0) &.{} else (values_ptr orelse return @intFromEnum(Status.invalid_arg))[0..len];
    const q_raw = cBufSlice(query_ptr, query_len) orelse return @intFromEnum(Status.invalid_arg);
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);
    const vec_mode = parseVecMode(mode) catch |err| return mapError(err);

    const arena = ws.resetScratch();
    const lex_q = parseQueryAndFilter(arena, &h.reader.schema, q_raw, "") catch |err| return mapError(err);
    const filt = parseOptionalFilter(arena, &h.reader.schema, f_raw) catch |err| return mapError(err);
    const hits = h.reader.hybridInput(arena, lex_q, field_id, .{ .sparse = .{ .indices = indices, .values = values } }, top_k, filt, .{
        .rrf_k = rrf_k,
        .lexical_weight = lexical_weight,
        .vector_weight = vector_weight,
        .vector_search = .{ .mode = vec_mode },
    }) catch |err| return mapError(err);
    copyHitsToWorkspace(ws, hits) catch |err| return mapError(err);

    oh.* = if (ws.hits.items.len > 0) ws.hits.items.ptr else null;
    oc.* = ws.hits.items.len;
    return @intFromEnum(Status.ok);
}

export fn wimble_hybrid_multi_f32(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    query_ptr: ?[*]const u8,
    query_len: usize,
    field_id: u16,
    vec_ptr: ?[*]const f32,
    rows: usize,
    dim: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    top_k: u32,
    rrf_k: f32,
    lexical_weight: f32,
    vector_weight: f32,
    mode: u8,
    out_hits: ?*?[*]const WimbleHit,
    out_count: ?*usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const oh = out_hits orelse return @intFromEnum(Status.invalid_arg);
    const oc = out_count orelse return @intFromEnum(Status.invalid_arg);
    oh.* = null;
    oc.* = 0;

    if (field_id >= h.reader.schema.fields.items.len) return @intFromEnum(Status.unknown_field);
    if (h.reader.schema.fields.items[field_id].type != .vector) return @intFromEnum(Status.field_type_mismatch);
    if (rows == 0 or rows > std.math.maxInt(u32) or dim == 0) return @intFromEnum(Status.invalid_arg);
    const total = std.math.mul(usize, rows, dim) catch return @intFromEnum(Status.invalid_arg);
    const vec = (vec_ptr orelse return @intFromEnum(Status.invalid_arg))[0..total];
    const q_raw = cBufSlice(query_ptr, query_len) orelse return @intFromEnum(Status.invalid_arg);
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);
    const vec_mode = parseVecMode(mode) catch |err| return mapError(err);

    const arena = ws.resetScratch();
    const lex_q = parseQueryAndFilter(arena, &h.reader.schema, q_raw, "") catch |err| return mapError(err);
    const filt = parseOptionalFilter(arena, &h.reader.schema, f_raw) catch |err| return mapError(err);
    const hits = h.reader.hybridInput(arena, lex_q, field_id, .{ .multi_dense = .{ .values = vec, .rows = @intCast(rows) } }, top_k, filt, .{
        .rrf_k = rrf_k,
        .lexical_weight = lexical_weight,
        .vector_weight = vector_weight,
        .vector_search = .{ .mode = vec_mode },
    }) catch |err| return mapError(err);
    copyHitsToWorkspace(ws, hits) catch |err| return mapError(err);

    oh.* = if (ws.hits.items.len > 0) ws.hits.items.ptr else null;
    oc.* = ws.hits.items.len;
    return @intFromEnum(Status.ok);
}

export fn wimble_doc_stored(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    segment: u32,
    doc_id: u32,
    out_fields: ?*?[*]const WimbleStoredField,
    out_count: ?*usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const of = out_fields orelse return @intFromEnum(Status.invalid_arg);
    const oc = out_count orelse return @intFromEnum(Status.invalid_arg);
    of.* = null;
    oc.* = 0;

    const arena = ws.resetStoredScratch();
    const stored = h.reader.storedFields(arena, .{ .segment_ord = segment, .doc_id = doc_id, .score = 0 }) catch |err| return mapError(err);
    ws.stored.ensureTotalCapacity(ws.allocator, stored.len) catch |err| return mapError(err);

    for (stored) |sf| {
        var out_sf: WimbleStoredField = .{ .field_id = sf.field, .kind = 0 };
        switch (sf.value) {
            .string => |s| {
                out_sf.kind = @intFromEnum(ValueKind.string);
                out_sf.bytes_ptr = if (s.len > 0) s.ptr else null;
                out_sf.bytes_len = s.len;
            },
            .binary => |b| {
                out_sf.kind = @intFromEnum(ValueKind.binary);
                out_sf.bytes_ptr = if (b.len > 0) b.ptr else null;
                out_sf.bytes_len = b.len;
            },
            .json => |j| {
                out_sf.kind = @intFromEnum(ValueKind.json);
                out_sf.bytes_ptr = if (j.len > 0) j.ptr else null;
                out_sf.bytes_len = j.len;
            },
            .u64 => |u| {
                out_sf.kind = @intFromEnum(ValueKind.u64);
                out_sf.u64_val = u;
            },
            .i64 => |iv| {
                out_sf.kind = @intFromEnum(ValueKind.i64);
                out_sf.i64_val = iv;
            },
            .date => |d| {
                out_sf.kind = @intFromEnum(ValueKind.date_micros);
                out_sf.i64_val = d.unix_micros;
            },
            .f64 => |f| {
                out_sf.kind = @intFromEnum(ValueKind.f64);
                out_sf.f64_val = f;
            },
            .f32 => |f| {
                out_sf.kind = @intFromEnum(ValueKind.f32);
                out_sf.f64_val = @floatCast(f);
            },
            .boolean => |b| {
                out_sf.kind = @intFromEnum(ValueKind.boolean);
                out_sf.u64_val = @intFromBool(b);
            },
            .vector => |v| switch (v) {
                .dense => |slice| {
                    out_sf.kind = @intFromEnum(ValueKind.dense_f32);
                    out_sf.f32_ptr = if (slice.len > 0) slice.ptr else null;
                    out_sf.vec_len = slice.len;
                },
                .sparse => |sp| {
                    out_sf.kind = @intFromEnum(ValueKind.sparse_f32);
                    out_sf.u32_ptr = if (sp.indices.len > 0) sp.indices.ptr else null;
                    out_sf.f32_ptr = if (sp.values.len > 0) sp.values.ptr else null;
                    out_sf.vec_len = sp.indices.len;
                },
                .multi_dense => |md| {
                    out_sf.kind = @intFromEnum(ValueKind.multi_dense_f32);
                    out_sf.f32_ptr = if (md.values.len > 0) md.values.ptr else null;
                    out_sf.vec_len = md.values.len;
                    out_sf.u64_val = md.rows;
                },
            },
            else => continue,
        }
        ws.stored.appendAssumeCapacity(out_sf);
    }

    of.* = if (ws.stored.items.len > 0) ws.stored.items.ptr else null;
    oc.* = ws.stored.items.len;
    return @intFromEnum(Status.ok);
}

export fn wimble_agg_terms(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    query_ptr: ?[*]const u8,
    query_len: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    field_id: u16,
    limit: u32,
    out_buckets: ?*?[*]const WimbleTermBucket,
    out_count: ?*usize,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ob = out_buckets orelse return @intFromEnum(Status.invalid_arg);
    const oc = out_count orelse return @intFromEnum(Status.invalid_arg);
    ob.* = null;
    oc.* = 0;

    if (field_id >= h.reader.schema.fields.items.len) return @intFromEnum(Status.unknown_field);
    const q_raw = cBufSlice(query_ptr, query_len) orelse return @intFromEnum(Status.invalid_arg);
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);

    const arena = ws.resetScratch();
    const q = parseQueryAndFilter(arena, &h.reader.schema, q_raw, f_raw) catch |err| return mapError(err);
    var res = h.reader.aggregateTerms(ws.allocator, q, field_id, .{ .limit = if (limit == 0) 10 else limit }) catch |err| return mapError(err);
    defer res.deinit();

    ws.buckets.ensureTotalCapacity(ws.allocator, res.buckets.len) catch |err| return mapError(err);
    for (res.buckets) |b| {
        const key_copy = arena.dupe(u8, b.key) catch |err| return mapError(err);
        ws.buckets.appendAssumeCapacity(.{
            .key_ptr = key_copy.ptr,
            .key_len = key_copy.len,
            .count = b.count,
        });
    }

    ob.* = if (ws.buckets.items.len > 0) ws.buckets.items.ptr else null;
    oc.* = ws.buckets.items.len;
    return @intFromEnum(Status.ok);
}

export fn wimble_agg_stats(
    reader_ptr: ?*const WimbleReader,
    ws_ptr: ?*WimbleWorkspace,
    query_ptr: ?[*]const u8,
    query_len: usize,
    filter_ptr: ?[*]const u8,
    filter_len: usize,
    field_id: u16,
    out_stats: ?*WimbleNumericStats,
) callconv(.c) i32 {
    clearLastError();
    const h = asConstReader(reader_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const ws = asWorkspace(ws_ptr) orelse return @intFromEnum(Status.invalid_arg);
    const os = out_stats orelse return @intFromEnum(Status.invalid_arg);
    os.* = .{};

    if (field_id >= h.reader.schema.fields.items.len) return @intFromEnum(Status.unknown_field);
    const fdef = h.reader.schema.fields.items[field_id];
    const q_raw = cBufSlice(query_ptr, query_len) orelse return @intFromEnum(Status.invalid_arg);
    const f_raw = cBufSlice(filter_ptr, filter_len) orelse return @intFromEnum(Status.invalid_arg);

    const arena = ws.resetScratch();
    const q = parseQueryAndFilter(arena, &h.reader.schema, q_raw, f_raw) catch |err| return mapError(err);
    const st = h.reader.aggregateStats(ws.allocator, q, field_id, .{}) catch |err| return mapError(err);

    os.count = st.count;
    os.matched_docs = st.matched_docs;
    os.missing_docs = st.missing_docs;
    os.avg_f64 = st.average orelse 0;
    if (st.min_encoded != null and st.max_encoded != null) {
        os.has_min_max = 1;
        const min_e = st.min_encoded.?;
        const max_e = st.max_encoded.?;
        switch (fdef.type) {
            .u64, .boolean => {
                os.min_u64 = min_e;
                os.max_u64 = max_e;
                os.min_f64 = @floatFromInt(min_e);
                os.max_f64 = @floatFromInt(max_e);
            },
            .i64, .date => {
                const min_s: i64 = @bitCast(min_e ^ (@as(u64, 1) << 63));
                const max_s: i64 = @bitCast(max_e ^ (@as(u64, 1) << 63));
                os.min_i64 = min_s;
                os.max_i64 = max_s;
                os.min_f64 = @floatFromInt(min_s);
                os.max_f64 = @floatFromInt(max_s);
            },
            .f64, .f32 => {
                const sign = @as(u64, 1) << 63;
                os.min_f64 = @bitCast(if (min_e & sign != 0) min_e ^ sign else ~min_e);
                os.max_f64 = @bitCast(if (max_e & sign != 0) max_e ^ sign else ~max_e);
            },
            else => {},
        }
    }
    switch (st.sum) {
        .unsigned => |u| {
            os.sum_kind = 0;
            os.sum_u64 = @intCast(@min(u, std.math.maxInt(u64)));
            os.sum_f64 = @floatFromInt(u);
        },
        .signed => |s| {
            os.sum_kind = 1;
            os.sum_i64 = @intCast(std.math.clamp(s, std.math.minInt(i64), std.math.maxInt(i64)));
            os.sum_f64 = @floatFromInt(s);
        },
        .float => |f| {
            os.sum_kind = 2;
            os.sum_f64 = f;
        },
    }
    return @intFromEnum(Status.ok);
}

export fn wimble_check(path_c: ?[*:0]const u8) callconv(.c) i32 {
    clearLastError();
    const path = cStrSlice(path_c) orelse return @intFromEnum(Status.invalid_arg);
    if (path.len == 0) return @intFromEnum(Status.invalid_arg);

    const a = std.heap.c_allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();

    embedded.Index.checkPath(a, threaded.io(), path) catch |err| return mapError(err);
    return @intFromEnum(Status.ok);
}

test "zero-copy binary C ABI lifecycle: writer, batch, lock-free reader, workspace, prepared query, knn, hybrid, stored, aggs" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir_abs);
    const idx_path = try std.fs.path.joinZ(a, &.{ dir_abs, "c_abi_bin" });
    defer a.free(idx_path);

    try std.testing.expectEqual(@as(u32, 1), wimble_abi_version());

    const schema_json =
        \\{"fields":[
        \\  {"name":"id","type":"string","indexed":true,"stored":true,"fast":true},
        \\  {"name":"title","type":"text","stored":true},
        \\  {"name":"price","type":"u64","fast":true,"filter_index":true,"stored":true},
        \\  {"name":"embedding","type":"vector","dimensions":3,"metric":"cosine","algorithm":"hnsw"},
        \\  {"name":"colbert","type":"vector","vector_kind":"multi_dense","dimensions":3,"metric":"cosine","algorithm":"muvera","on_disk":true,"muvera":{"num_repetitions":4,"simhash_projections":2,"projection_dimensions":3}}
        \\]}
    ;

    var ws: ?*WimbleWorkspace = null;
    try std.testing.expectEqual(@as(i32, 0), wimble_workspace_create(&ws));
    defer wimble_workspace_destroy(ws);

    var writer: ?*WimbleWriter = null;
    try std.testing.expectEqual(@as(i32, 0), wimble_writer_create_json(idx_path.ptr, schema_json.ptr, schema_json.len, &writer));
    defer wimble_writer_destroy(writer);

    const id_fid: u16 = @intCast(wimble_writer_field_id(writer, "id", 2));
    const title_fid: u16 = @intCast(wimble_writer_field_id(writer, "title", 5));
    const price_fid: u16 = @intCast(wimble_writer_field_id(writer, "price", 5));
    const emb_fid: u16 = @intCast(wimble_writer_field_id(writer, "embedding", 9));
    const colbert_fid: u16 = @intCast(wimble_writer_field_id(writer, "colbert", 7));

    const v1 = [_]f32{ 0.95, 0.05, 0.0 };
    const v2 = [_]f32{ 0.10, 0.95, 0.0 };
    const mv1 = [_]f32{ 0.95, 0.05, 0.0, 0.80, 0.20, 0.10 };
    const mv2 = [_]f32{ 0.05, 0.98, 0.0, 0.10, 0.85, 0.30 };
    const d1_fields = [_]WimbleFieldInput{
        .{ .field_id = id_fid, .kind = @intFromEnum(ValueKind.string), .bytes_ptr = "d1", .bytes_len = 2 },
        .{ .field_id = title_fid, .kind = @intFromEnum(ValueKind.string), .bytes_ptr = "zig zero copy kernel", .bytes_len = 20 },
        .{ .field_id = price_fid, .kind = @intFromEnum(ValueKind.u64), .u64_val = 120 },
        .{ .field_id = emb_fid, .kind = @intFromEnum(ValueKind.dense_f32), .f32_ptr = &v1, .vec_len = 3 },
        .{ .field_id = colbert_fid, .kind = @intFromEnum(ValueKind.multi_dense_f32), .f32_ptr = &mv1, .vec_len = 6, .u64_val = 2 },
    };
    const d2_fields = [_]WimbleFieldInput{
        .{ .field_id = id_fid, .kind = @intFromEnum(ValueKind.string), .bytes_ptr = "d2", .bytes_len = 2 },
        .{ .field_id = title_fid, .kind = @intFromEnum(ValueKind.string), .bytes_ptr = "hnsw vector index", .bytes_len = 17 },
        .{ .field_id = price_fid, .kind = @intFromEnum(ValueKind.u64), .u64_val = 280 },
        .{ .field_id = emb_fid, .kind = @intFromEnum(ValueKind.dense_f32), .f32_ptr = &v2, .vec_len = 3 },
        .{ .field_id = colbert_fid, .kind = @intFromEnum(ValueKind.multi_dense_f32), .f32_ptr = &mv2, .vec_len = 6, .u64_val = 2 },
    };
    const batch = [_]WimbleDocInput{
        .{ .fields = &d1_fields, .field_count = d1_fields.len },
        .{ .fields = &d2_fields, .field_count = d2_fields.len },
    };
    try std.testing.expectEqual(@as(i32, 0), wimble_writer_add_batch(writer, ws, &batch, batch.len, 1));
    try std.testing.expectEqual(@as(i32, 0), wimble_writer_commit(writer));

    var reader: ?*WimbleReader = null;
    try std.testing.expectEqual(@as(i32, 0), wimble_reader_open(idx_path.ptr, &reader));
    defer wimble_reader_destroy(reader);
    try std.testing.expectEqual(@as(u64, 2), wimble_reader_num_docs(reader));

    // Prepared query search
    var pq: ?*WimblePreparedQuery = null;
    try std.testing.expectEqual(@as(i32, 0), wimble_query_prepare(reader, "zig", 3, "", 0, &pq));
    defer wimble_query_destroy(pq);

    var hits_ptr: ?[*]const WimbleHit = null;
    var hit_count: usize = 0;
    try std.testing.expectEqual(@as(i32, 0), wimble_search_prepared(reader, ws, pq, 5, &hits_ptr, &hit_count));
    try std.testing.expectEqual(@as(usize, 1), hit_count);

    // Direct stored fields lookup (zero JSON!)
    var sf_ptr: ?[*]const WimbleStoredField = null;
    var sf_count: usize = 0;
    const hit0 = hits_ptr.?[0];
    try std.testing.expectEqual(@as(i32, 0), wimble_doc_stored(reader, ws, hit0.segment, hit0.doc_id, &sf_ptr, &sf_count));
    try std.testing.expect(sf_count >= 3);

    // Direct float32 KNN
    const qv = [_]f32{ 0.05, 0.99, 0.0 };
    try std.testing.expectEqual(@as(i32, 0), wimble_knn_f32(reader, ws, emb_fid, &qv, 3, "", 0, 1, 0, &hits_ptr, &hit_count));
    try std.testing.expectEqual(@as(usize, 1), hit_count);

    // Direct 2D multi-vector MUVERA search + hybrid multi-vector search
    const qmv = [_]f32{ 0.05, 0.99, 0.0, 0.12, 0.88, 0.25 };
    try std.testing.expectEqual(@as(i32, 0), wimble_multi_vector_search(reader, ws, colbert_fid, &qmv, 2, 3, "", 0, 2, 2, &hits_ptr, &hit_count));
    try std.testing.expectEqual(@as(usize, 2), hit_count);
    try std.testing.expectEqual(@as(i32, 0), wimble_multi_vector_search_ex(reader, ws, colbert_fid, &qmv, 2, 3, "", 0, 2, 2, 64, 16, &hits_ptr, &hit_count));
    try std.testing.expectEqual(@as(usize, 2), hit_count);
    try std.testing.expectEqual(@as(u32, 1), hits_ptr.?[0].doc_id);

    try std.testing.expectEqual(@as(i32, 0), wimble_hybrid_multi_f32(reader, ws, "zig", 3, colbert_fid, &qmv, 2, 3, "", 0, 2, 60.0, 1.0, 1.0, 2, &hits_ptr, &hit_count));
    try std.testing.expectEqual(@as(usize, 2), hit_count);

    // Direct binary stats agg
    var stats: WimbleNumericStats = .{};
    try std.testing.expectEqual(@as(i32, 0), wimble_agg_stats(reader, ws, "*", 1, "", 0, price_fid, &stats));
    try std.testing.expectEqual(@as(u64, 2), stats.count);
    try std.testing.expectEqual(@as(u64, 400), stats.sum_u64);

    try std.testing.expectEqual(@as(i32, 0), wimble_check(idx_path.ptr));
}
