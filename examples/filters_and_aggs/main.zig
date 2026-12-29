//! Numeric range filter, descending sort, and terms/stats aggregations example.
const std = @import("std");
const wimble = @import("wimble");

pub fn main() !void {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const path = "/tmp/wimble-example-filters-aggs";
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, path) catch {};

    var schema = wimble.Schema.init(gpa);
    defer schema.deinit();
    const name = try schema.addField(.{ .name = "name", .type = .text, .stored = true });
    const category = try schema.addField(.{ .name = "category", .type = .string, .fast = true, .stored = true });
    const price = try schema.addField(.{ .name = "price", .type = .u64, .fast = true, .filter_index = true, .stored = true });

    {
        var writer = try wimble.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();

        const items = [_]struct { name: []const u8, category: []const u8, price: u64 }{
            .{ .name = "Mechanical Keyboard", .category = "peripherals", .price = 140 },
            .{ .name = "Wireless Mouse", .category = "peripherals", .price = 80 },
            .{ .name = "27-inch 4K Monitor", .category = "displays", .price = 420 },
            .{ .name = "USB-C Dock", .category = "accessories", .price = 190 },
        };

        for (items) |it| {
            try writer.addDocument(.{ .fields = &.{
                .{ .field = name, .value = .{ .string = it.name } },
                .{ .field = category, .value = .{ .string = it.category } },
                .{ .field = price, .value = .{ .u64 = it.price } },
            } });
        }
        try writer.commit();
    }

    var reader = try wimble.IndexReader.open(gpa, io, path);
    defer reader.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Range filter + descending numeric sort
    const range_q = try wimble.query_parser.parse(arena, &reader.schema, "price:[100 TO 450]");
    const sorted = try reader.searchSorted(arena, range_q, .{
        .kind = .numeric,
        .field = price,
        .desc = true,
    }, 10);
    std.debug.print("price:[100..450] matched {d} item(s)\n", .{sorted.len});

    // Exact terms aggregation over category
    var cat_agg = try reader.aggregateTerms(gpa, range_q, category, .{ .limit = 10 });
    defer cat_agg.deinit();
    for (cat_agg.buckets) |b| {
        std.debug.print("  category={s}: {d}\n", .{ b.key, b.count });
    }

    // Exact numeric stats over price
    const price_stats = try reader.aggregateStats(gpa, range_q, price, .{});
    std.debug.print("price stats: count={d}, min={d}, max={d}, sum={d}, avg={d:.1}\n", .{
        price_stats.count,
        price_stats.min_encoded.?,
        price_stats.max_encoded.?,
        price_stats.sum.unsigned,
        price_stats.average.?,
    });
}
