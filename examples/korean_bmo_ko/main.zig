//! Optional Korean morphological analysis example using `wimble_bmo_ko` (`-Dbmo_ko=true`).
const std = @import("std");
const wimble = @import("wimble");
const bmo_ko = @import("wimble_bmo_ko");

pub fn main() !void {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const path = "/tmp/wimble-example-korean-bmo-ko";
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, path) catch {};

    var ko = try bmo_ko.Engine.init(.{});
    defer ko.deinit();

    var schema = wimble.Schema.init(gpa);
    defer schema.deinit();
    try ko.registerAll(&schema);

    const body = try schema.addField(bmo_ko.textField("body", .search));
    const chat = try schema.addField(bmo_ko.textField("chat", .colloquial));

    {
        var writer = try wimble.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = body, .value = "순수 지그로 작성한 임베디드 검색엔진 커널입니다." },
            .{ .field_id = chat, .value = "오늘 검색엔진 속도가 진짜 빠르네요" },
        } });
        try writer.commit();
    }

    const providers = ko.providers();
    var reader = try wimble.IndexReader.openWithProviders(gpa, io, path, &providers);
    defer reader.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Compound noun decomposition ("검색엔진" matches "검색" and "엔진")
    for ([_][]const u8{ "body:검색", "body:엔진", "chat:속도" }) |q_str| {
        const q = try wimble.query_parser.parse(arena, &reader.schema, q_str);
        const hits = try reader.search(arena, q, 10);
        std.debug.print("query \"{s}\" -> {d} hit(s)\n", .{ q_str, hits.len });
    }
}
