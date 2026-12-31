//! Lightweight pure-Zig CLI for Wimble embedded search & vector indices.
//!
//! Uses `src/embedded/root.zig` as its single JSON & index engine (`Replace, Never Sidecar`),
//! keeping 100% pure Zig with zero C dependencies.
const std = @import("std");
const builtin = @import("builtin");
const embedded = @import("embedded");

const Allocator = std.mem.Allocator;

const usage =
    \\Usage: wimble <command> [args...]
    \\
    \\Commands:
    \\  init <dir> [--schema <file|json> | --default]
    \\      Create an embedded index directory (defaults to id/title/body/tags schema).
    \\  add <dir> [file.ndjson | file.json | -]
    \\      Index JSON object, JSON array, or NDJSON lines from file or stdin, and commit.
    \\  search <dir> <query> [--limit N] [--filter EXPR] [--sort field[:asc|:desc]]
    \\  search <dir> --json <file|json|->
    \\      Run full-text, filtered, sorted, or aggregated search and print JSON.
    \\  knn <dir> --field <vec_field> --vector "[0.9,0.1,...]" [--limit N] [--filter EXPR] [--mode exact|automatic|ann]
    \\      Run dense HNSW/flat or multi-vector MUVERA ("[[...],[...]]") nearest-neighbor search.
    \\  hybrid <dir> <query> --field <vec_field> --vector "[0.9,0.1,...]" [--limit N] [--rrf-k 60] [--filter EXPR]
    \\      Run BM25 + vector (dense or multi-vector MUVERA) RRF hybrid search.
    \\  delete <dir> (--field <name> --term <value> | --query <expr>)
    \\      Delete matching documents and commit.
    \\  optimize <dir>
    \\      Force-merge segments and reclaim deleted documents.
    \\  stats <dir>
    \\      Print live document count, segment count, and field count as JSON.
    \\  schema <dir>
    \\      Print the persisted index schema as JSON.
    \\  check <dir>
    \\      Verify all segment checksums and index structure.
    \\  version
    \\      Print Wimble CLI version and build metadata as JSON.
    \\
;

fn readAllFileOrStdin(a: Allocator, io: std.Io, path_or_dash: []const u8) ![]u8 {
    if (std.mem.eql(u8, path_or_dash, "-")) {
        return readAllFromFile(a, io, std.Io.File.stdin());
    }
    const f = try std.Io.Dir.cwd().openFile(io, path_or_dash, .{});
    defer f.close(io);
    return readAllFromFile(a, io, f);
}

fn readAllFromFile(a: Allocator, io: std.Io, file: std.Io.File) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [64 * 1024]u8 = undefined;
    var r = file.readerStreaming(io, &buf);
    while (true) {
        var chunk: [16 * 1024]u8 = undefined;
        const n = r.interface.readSliceShort(&chunk) catch |err| switch (err) {
            error.ReadFailed => return r.err orelse error.ReadFailed,
        };
        if (n == 0) break;
        try out.appendSlice(a, chunk[0..n]);
    }
    return out.toOwnedSlice(a);
}

fn loadJsonArg(a: Allocator, io: std.Io, spec: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, spec, " \t\r\n");
    if (std.mem.eql(u8, trimmed, "-")) {
        return readAllFileOrStdin(a, io, "-");
    }
    if (trimmed.len > 0 and (trimmed[0] == '{' or trimmed[0] == '[')) {
        return a.dupe(u8, trimmed);
    }
    return readAllFileOrStdin(a, io, trimmed);
}

fn writeStdout(io: std.Io, data: []const u8) !void {
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(io, data);
    if (data.len == 0 or data[data.len - 1] != '\n') {
        try stdout.writeStreamingAll(io, "\n");
    }
}

fn writeStderr(io: std.Io, msg: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
}

fn appendJsonStr(out: *std.ArrayList(u8), a: Allocator, s: []const u8) !void {
    try out.append(a, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(a, "\\\""),
            '\\' => try out.appendSlice(a, "\\\\"),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            '\t' => try out.appendSlice(a, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try out.print(a, "\\u{x:0>4}", .{ch}),
            else => try out.append(a, ch),
        }
    }
    try out.append(a, '"');
}

fn runCli(a: Allocator, io: std.Io, args: []const []const u8) !void {
    if (args.len < 2 or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "help")) {
        try std.Io.File.stdout().writeStreamingAll(io, usage);
        return;
    }

    const cmd = args[1];

    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version")) {
        var buf: [256]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "{{\"version\":\"{s}\",\"zig_version\":\"{s}\",\"arch\":\"{s}\",\"os\":\"{s}\"}}\n", .{
            embedded.version,
            builtin.zig_version_string,
            @tagName(builtin.cpu.arch),
            @tagName(builtin.os.tag),
        });
        try writeStdout(io, line);
        return;
    }

    if (std.mem.eql(u8, cmd, "init")) {
        if (args.len < 3) return error.Usage;
        const dir_path = args[2];
        var schema_spec: ?[]const u8 = null;
        var i: usize = 3;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--schema")) {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                schema_spec = args[i];
            } else if (std.mem.eql(u8, args[i], "--default")) {
                schema_spec = null;
            } else return error.Usage;
        }
        const schema_buf = if (schema_spec) |sp| try loadJsonArg(a, io, sp) else try a.dupe(u8, embedded.defaultSchemaJson());
        defer a.free(schema_buf);

        var idx = try embedded.Index.create(a, io, dir_path, schema_buf);
        defer idx.deinit();
        const stats = try idx.statsJson();
        defer a.free(stats);
        try writeStdout(io, stats);
        return;
    }

    if (std.mem.eql(u8, cmd, "add")) {
        if (args.len < 3) return error.Usage;
        const dir_path = args[2];
        const src = if (args.len >= 4) args[3] else "-";
        const raw = try readAllFileOrStdin(a, io, src);
        defer a.free(raw);

        var idx = try embedded.Index.open(a, io, dir_path);
        defer idx.deinit();

        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        var total_added: u64 = 0;
        if (trimmed.len > 0) {
            if (trimmed[0] == '[') {
                total_added += try idx.addJson(trimmed);
            } else {
                // Try single JSON document first; if multi-line NDJSON, parse line-by-line.
                if (idx.addJson(trimmed)) |n| {
                    total_added += n;
                } else |_| {
                    var lines = std.mem.splitScalar(u8, raw, '\n');
                    while (lines.next()) |line| {
                        const lt = std.mem.trim(u8, line, " \t\r\n");
                        if (lt.len == 0) continue;
                        total_added += try idx.addJson(lt);
                    }
                }
            }
        }
        try idx.commit();

        var buf: [128]u8 = undefined;
        const out = try std.fmt.bufPrint(&buf, "{{\"added\":{d},\"committed\":true}}", .{total_added});
        try writeStdout(io, out);
        return;
    }

    if (std.mem.eql(u8, cmd, "search")) {
        if (args.len < 4) return error.Usage;
        const dir_path = args[2];

        var req_json_owned: []u8 = undefined;
        if (std.mem.eql(u8, args[3], "--json")) {
            if (args.len < 5) return error.Usage;
            req_json_owned = try loadJsonArg(a, io, args[4]);
        } else {
            const query_str = args[3];
            var limit: usize = 10;
            var filter_opt: ?[]const u8 = null;
            var sort_field: ?[]const u8 = null;
            var sort_desc = false;

            var i: usize = 4;
            while (i < args.len) : (i += 1) {
                if (std.mem.eql(u8, args[i], "--limit")) {
                    if (i + 1 >= args.len) return error.Usage;
                    i += 1;
                    limit = std.fmt.parseInt(usize, args[i], 10) catch return error.Usage;
                } else if (std.mem.eql(u8, args[i], "--filter")) {
                    if (i + 1 >= args.len) return error.Usage;
                    i += 1;
                    filter_opt = args[i];
                } else if (std.mem.eql(u8, args[i], "--sort")) {
                    if (i + 1 >= args.len) return error.Usage;
                    i += 1;
                    if (std.mem.lastIndexOfScalar(u8, args[i], ':')) |colon| {
                        sort_field = args[i][0..colon];
                        const dir = args[i][colon + 1 ..];
                        if (std.mem.eql(u8, dir, "desc")) {
                            sort_desc = true;
                        } else if (std.mem.eql(u8, dir, "asc")) {
                            sort_desc = false;
                        } else return error.Usage;
                    } else {
                        sort_field = args[i];
                    }
                } else return error.Usage;
            }

            var req: std.ArrayList(u8) = .empty;
            errdefer req.deinit(a);
            try req.appendSlice(a, "{\"query\":");
            try appendJsonStr(&req, a, query_str);
            try req.print(a, ",\"limit\":{d}", .{limit});
            if (filter_opt) |fl| {
                try req.appendSlice(a, ",\"filter\":");
                try appendJsonStr(&req, a, fl);
            }
            if (sort_field) |sf| {
                try req.appendSlice(a, ",\"sort\":{\"field\":");
                try appendJsonStr(&req, a, sf);
                try req.print(a, ",\"desc\":{s}}}", .{if (sort_desc) "true" else "false"});
            }
            try req.append(a, '}');
            req_json_owned = try req.toOwnedSlice(a);
        }
        defer a.free(req_json_owned);

        var idx = try embedded.Index.openReadOnly(a, io, dir_path);
        defer idx.deinit();
        const res = try idx.searchJson(req_json_owned);
        defer a.free(res);
        try writeStdout(io, res);
        return;
    }

    if (std.mem.eql(u8, cmd, "knn") or std.mem.eql(u8, cmd, "hybrid")) {
        const is_hybrid = std.mem.eql(u8, cmd, "hybrid");
        if (args.len < (if (is_hybrid) @as(usize, 5) else @as(usize, 4))) return error.Usage;
        const dir_path = args[2];
        const query_opt: ?[]const u8 = if (is_hybrid) args[3] else null;

        var field_opt: ?[]const u8 = null;
        var vec_opt: ?[]const u8 = null;
        var filter_opt: ?[]const u8 = null;
        var mode_str: []const u8 = "automatic";
        var limit: usize = 10;
        var rrf_k: f32 = 60.0;

        var i: usize = if (is_hybrid) 4 else 3;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--field")) {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                field_opt = args[i];
            } else if (std.mem.eql(u8, args[i], "--vector")) {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                vec_opt = args[i];
            } else if (std.mem.eql(u8, args[i], "--limit")) {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                limit = std.fmt.parseInt(usize, args[i], 10) catch return error.Usage;
            } else if (std.mem.eql(u8, args[i], "--filter")) {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                filter_opt = args[i];
            } else if (std.mem.eql(u8, args[i], "--mode")) {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                mode_str = args[i];
            } else if (std.mem.eql(u8, args[i], "--rrf-k")) {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                rrf_k = std.fmt.parseFloat(f32, args[i]) catch return error.Usage;
            } else return error.Usage;
        }
        const field_name = field_opt orelse return error.Usage;
        const vec_json = vec_opt orelse return error.Usage;

        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(a);
        try req.append(a, '{');
        if (query_opt) |q| {
            try req.appendSlice(a, "\"query\":");
            try appendJsonStr(&req, a, q);
            try req.append(a, ',');
        }
        if (filter_opt) |fl| {
            try req.appendSlice(a, "\"filter\":");
            try appendJsonStr(&req, a, fl);
            try req.append(a, ',');
        }
        try req.print(a, "\"limit\":{d},\"vector\":{{\"field\":", .{limit});
        try appendJsonStr(&req, a, field_name);
        try req.appendSlice(a, ",\"values\":");
        try req.appendSlice(a, vec_json);
        try req.appendSlice(a, ",\"mode\":");
        try appendJsonStr(&req, a, mode_str);
        if (is_hybrid) {
            try req.print(a, ",\"hybrid\":{{\"rrf_k\":{d}}}", .{rrf_k});
        }
        try req.appendSlice(a, "}}");

        var idx = try embedded.Index.openReadOnly(a, io, dir_path);
        defer idx.deinit();
        const res = try idx.searchJson(req.items);
        defer a.free(res);
        try writeStdout(io, res);
        return;
    }

    if (std.mem.eql(u8, cmd, "delete")) {
        if (args.len < 5) return error.Usage;
        const dir_path = args[2];
        var field_opt: ?[]const u8 = null;
        var term_opt: ?[]const u8 = null;
        var query_opt: ?[]const u8 = null;
        var i: usize = 3;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--field")) {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                field_opt = args[i];
            } else if (std.mem.eql(u8, args[i], "--term")) {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                term_opt = args[i];
            } else if (std.mem.eql(u8, args[i], "--query")) {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                query_opt = args[i];
            } else return error.Usage;
        }

        var idx = try embedded.Index.open(a, io, dir_path);
        defer idx.deinit();

        const deleted = if (query_opt) |q|
            try idx.deleteQuery(q)
        else if (field_opt != null and term_opt != null)
            try idx.deleteTerm(field_opt.?, term_opt.?)
        else
            return error.Usage;
        try idx.commit();

        var buf: [128]u8 = undefined;
        const out = try std.fmt.bufPrint(&buf, "{{\"deleted\":{d},\"committed\":true}}", .{deleted});
        try writeStdout(io, out);
        return;
    }

    if (std.mem.eql(u8, cmd, "optimize")) {
        if (args.len != 3) return error.Usage;
        var idx = try embedded.Index.open(a, io, args[2]);
        defer idx.deinit();
        try idx.optimize();
        const stats = try idx.statsJson();
        defer a.free(stats);
        try writeStdout(io, stats);
        return;
    }

    if (std.mem.eql(u8, cmd, "stats")) {
        if (args.len != 3) return error.Usage;
        var idx = try embedded.Index.openReadOnly(a, io, args[2]);
        defer idx.deinit();
        const stats = try idx.statsJson();
        defer a.free(stats);
        try writeStdout(io, stats);
        return;
    }

    if (std.mem.eql(u8, cmd, "schema")) {
        if (args.len != 3) return error.Usage;
        var idx = try embedded.Index.openReadOnly(a, io, args[2]);
        defer idx.deinit();
        const schema_out = try idx.schemaJson();
        defer a.free(schema_out);
        try writeStdout(io, schema_out);
        return;
    }

    if (std.mem.eql(u8, cmd, "check")) {
        if (args.len != 3) return error.Usage;
        try embedded.Index.checkPath(a, io, args[2]);
        try writeStdout(io, "{\"ok\":true}");
        return;
    }

    return error.Usage;
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    defer a.free(args);

    runCli(a, io, args) catch |err| {
        if (err == error.Usage) {
            writeStderr(io, usage);
        } else {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "wimble error: {s}\n", .{@errorName(err)}) catch "wimble error\n";
            writeStderr(io, msg);
        }
        std.process.exit(1);
    };
}
