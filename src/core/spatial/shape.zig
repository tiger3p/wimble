//! Planar geometry on the same quantized latitude/longitude grid as geo_point.
//! Stored bounding boxes only prune candidates; relations use original edges.
const std = @import("std");
const geo = @import("geo.zig");
const geotile = @import("geotile.zig");
const execution = @import("../runtime/execution.zig");
const byte_io = @import("../storage/io.zig");
const A = std.mem.Allocator;
const header = 28;
const Kind = enum(u8) { point, line, polygon };
pub const Relation = enum { intersects, disjoint, covers, covered_by };
pub const Limits = struct { max_vertices: usize = 4096, max_work: usize = 10_000_000 };
pub const Shape = union(Kind) {
    point: geo.Point,
    line: []const geo.Point,
    polygon: geo.Polygon,

    /// Intersected tiles in deterministic Morton order. Unlike point geotile
    /// assignment, shared boundaries include both neighbors. Tile boundaries
    /// are quantized to this geometry grid; polar caps outside Mercator clip.
    pub fn coverageOwned(self: Shape, a: A, precision: u8, options: CoverageOptions) !Coverage {
        try geotile.validate(precision);
        var scope = execution.Scope{ .cancelled = options.cancelled, .max_work = options.max_work };
        scope.enter();
        defer scope.leave();
        const bytes = try encode(a, self, .{ .max_work = options.max_work });
        defer a.free(bytes);
        var tiles: std.ArrayList(geotile.Tile) = .empty;
        errdefer tiles.deinit(a);
        try coverTile(try View.read(bytes), .{ .zoom = 0, .x = 0, .y = 0 }, precision, a, &tiles, options);
        return .{ .allocator = a, .tiles = try tiles.toOwnedSlice(a) };
    }
};
pub const CoverageOptions = struct {
    max_tiles: usize = 65_536,
    max_work: usize = 10_000_000,
    cancelled: ?*const std.atomic.Value(bool) = null,
};
pub const Coverage = struct {
    allocator: A,
    tiles: []const geotile.Tile,
    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.tiles);
        self.* = undefined;
    }
};
fn coverTile(value: View, tile: geotile.Tile, precision: u8, a: A, tiles: *std.ArrayList(geotile.Tile), options: CoverageOptions) anyerror!void {
    try execution.charge(1);
    const image = tileImage(tile);
    if (!try value.intersects(try View.read(&image), .{ .max_work = options.max_work })) return;
    if (tile.zoom == precision) {
        if (tiles.items.len == options.max_tiles) return error.QueryTooComplex;
        try tiles.append(a, tile);
        return;
    }
    // Each tile is reached once; no visited set or full bounding-grid buffer.
    for (0..4) |child| try coverTile(value, .{ .zoom = tile.zoom + 1, .x = tile.x * 2 + @as(u32, @intCast(child & 1)), .y = tile.y * 2 + @as(u32, @intCast(child >> 1)) }, precision, a, tiles, options);
}
fn tileLatitude(row: u32, count: f64) f64 {
    return std.math.atan(std.math.sinh(std.math.pi * (1 - 2 * @as(f64, @floatFromInt(row)) / count))) * (180.0 / std.math.pi);
}
/// This constructor proves framing, bbox and a closed simple rectangle itself.
/// A whole-world tile deliberately has no user-geometry dateline restriction.
/// At zoom<=29 longitude spans >=8 grid cells (7 at +180), and the smallest
/// Mercator latitude span exceeds 1.38 grid cells, so quantization cannot fold it.
fn tileImage(tile: geotile.Tile) [72]u8 {
    std.debug.assert(tile.zoom <= geotile.max_precision);
    const count = @as(u32, 1) << @as(u5, @intCast(tile.zoom));
    std.debug.assert(tile.x < count and tile.y < count);
    const n: f64 = @floatFromInt(count);
    const west = @as(f64, @floatFromInt(tile.x)) * 360 / n - 180;
    const east = @as(f64, @floatFromInt(tile.x + 1)) * 360 / n - 180;
    const south = tileLatitude(tile.y + 1, n);
    const north = tileLatitude(tile.y, n);
    const sw = geo.encode(.{ .lat = south, .lon = west }) catch unreachable;
    const ne = geo.encode(.{ .lat = north, .lon = east }) catch unreachable;
    var image: [72]u8 = @splat(0);
    @memcpy(image[0..8], &sw);
    @memcpy(image[8..16], &ne);
    @memcpy(image[16..20], "ZGS1");
    image[20] = @backingInt(Kind.polygon);
    std.mem.writeInt(u16, image[22..24], 1, .little);
    std.mem.writeInt(u32, image[24..28], 5, .little);
    std.mem.writeInt(u32, image[28..32], 5, .little);
    @memcpy(image[32..40], &sw);
    @memcpy(image[40..44], sw[0..4]);
    @memcpy(image[44..48], ne[4..8]);
    @memcpy(image[48..56], &ne);
    @memcpy(image[56..60], ne[0..4]);
    @memcpy(image[60..64], sw[4..8]);
    @memcpy(image[64..72], &sw);
    return image;
}
const Work = struct {
    used: usize = 0,
    limit: usize,
    fn charge(self: *@This(), n: usize) !void {
        try execution.charge(n);
        if (n > self.limit -| self.used) return error.QueryTooComplex;
        self.used += n;
    }
};
const Point = struct { x: i64, y: i64 };
// Coordinates have 32 signed bits; edge determinants need at most 66 bits.
// A midpoint of two intersection parameters needs at most 133 bits, its
// coordinate numerator 166, and orientation 200. One i256 denominator shared
// by x/y avoids multiplying rational coordinate denominators again.
const RationalPoint = struct { x: i256, y: i256, denominator: i256 };
const Fraction = struct {
    numerator: i128,
    denominator: i128,
    fn init(n: i128, d: i128) Fraction {
        std.debug.assert(d != 0);
        return if (d < 0) .{ .numerator = -n, .denominator = -d } else .{ .numerator = n, .denominator = d };
    }
    fn less(_: void, a: Fraction, b: Fraction) bool {
        return @as(i256, a.numerator) * b.denominator < @as(i256, b.numerator) * a.denominator;
    }
};
/// One bounded edge workspace reused across all candidate documents.
/// No per-document allocations are retained in the request arena.
pub const Scratch = struct {
    allocator: A,
    cuts: std.ArrayList(Fraction) = .empty,
    pub fn deinit(self: *@This()) void {
        self.cuts.deinit(self.allocator);
    }
    fn append(self: *@This(), value: Fraction) !void {
        try self.cuts.append(self.allocator, value);
    }
    fn sort(self: *@This(), work: *Work) !void {
        const count = self.cuts.items.len;
        try work.charge(count * (1 + std.math.log2_int(usize, @max(count, 1))));
        std.mem.sort(Fraction, self.cuts.items, {}, Fraction.less);
    }
};
fn sideOf(a: Point, b: Point, p: anytype) if (@TypeOf(p) == Point) i128 else i256 {
    if (@TypeOf(p) == Point) return orient(a, b, p);
    return @as(i256, b.x - a.x) * (p.y - @as(i256, a.y) * p.denominator) - @as(i256, b.y - a.y) * (p.x - @as(i256, a.x) * p.denominator);
}
fn above(y: i64, p: anytype) bool {
    if (@TypeOf(p) == Point) return y > p.y;
    return @as(i256, y) * p.denominator > p.y;
}
fn equal(a: Point, b: Point) bool {
    return a.x == b.x and a.y == b.y;
}
fn orient(a: Point, b: Point, c: Point) i128 {
    return @as(i128, b.x - a.x) * (c.y - a.y) - @as(i128, b.y - a.y) * (c.x - a.x);
}
fn onSegment(a: Point, b: Point, p: anytype) bool {
    if (@TypeOf(p) == Point) return orient(a, b, p) == 0 and p.x >= @min(a.x, b.x) and p.x <= @max(a.x, b.x) and p.y >= @min(a.y, b.y) and p.y <= @max(a.y, b.y);
    return sideOf(a, b, p) == 0 and p.x >= @as(i256, @min(a.x, b.x)) * p.denominator and p.x <= @as(i256, @max(a.x, b.x)) * p.denominator and p.y >= @as(i256, @min(a.y, b.y)) * p.denominator and p.y <= @as(i256, @max(a.y, b.y)) * p.denominator;
}
fn crosses(a: Point, b: Point, c: Point, d: Point) bool {
    const ab_c = orient(a, b, c);
    const ab_d = orient(a, b, d);
    const cd_a = orient(c, d, a);
    const cd_b = orient(c, d, b);
    if ((ab_c < 0 and ab_d > 0 or ab_c > 0 and ab_d < 0) and (cd_a < 0 and cd_b > 0 or cd_a > 0 and cd_b < 0)) return true;
    return (ab_c == 0 and onSegment(a, b, c)) or (ab_d == 0 and onSegment(a, b, d)) or (cd_a == 0 and onSegment(c, d, a)) or (cd_b == 0 and onSegment(c, d, b));
}
const Location = enum { outside, inside, boundary };

/// Borrows an encoded row. read checks framing; validate also proves topology.
/// Column readers validate once before publishing rows to query execution.
pub const View = struct {
    bytes: []const u8,
    kind: Kind,
    rings: usize,
    vertices: usize,
    coordinates: usize,
    pub fn read(bytes: []const u8) !View {
        if (bytes.len < header or !std.mem.eql(u8, bytes[16..20], "ZGS1") or bytes[21] != 0) return error.CorruptFile;
        const kind: Kind = switch (bytes[20]) {
            0...2 => @fromBackingInt(@intCast(bytes[20])),
            else => return error.CorruptFile,
        };
        const rings = std.mem.readInt(u16, bytes[22..24], .little);
        const vertices = std.mem.readInt(u32, bytes[24..28], .little);
        const coordinates = header + @as(usize, rings) * 4;
        if (rings == 0 or vertices > (std.math.maxInt(usize) - coordinates) / 8 or bytes.len != coordinates + @as(usize, vertices) * 8) return error.CorruptFile;
        if (kind != .polygon and rings != 1) return error.CorruptFile;
        var previous: u32 = 0;
        for (0..rings) |i| {
            const terminal = std.mem.readInt(u32, bytes[header + i * 4 ..][0..4], .little);
            if (terminal <= previous or terminal > vertices) return error.CorruptFile;
            const count = terminal - previous;
            if ((kind == .point and count != 1) or (kind == .line and count < 2) or (kind == .polygon and count < 4)) return error.CorruptFile;
            previous = terminal;
        }
        if (previous != vertices) return error.CorruptFile;
        return .{ .bytes = bytes, .kind = kind, .rings = rings, .vertices = vertices, .coordinates = coordinates };
    }
    fn end(self: View, ring: usize) usize {
        return std.mem.readInt(u32, self.bytes[header + ring * 4 ..][0..4], .little);
    }
    fn start(self: View, ring: usize) usize {
        return if (ring == 0) 0 else self.end(ring - 1);
    }
    fn point(self: View, i: usize) Point {
        const b = self.bytes[self.coordinates + i * 8 ..][0..8];
        return .{ .y = @as(i32, @bitCast(std.mem.readInt(u32, b[0..4], .big) ^ 0x80000000)), .x = @as(i32, @bitCast(std.mem.readInt(u32, b[4..8], .big) ^ 0x80000000)) };
    }
    fn ringLocation(self: View, ring: usize, p: anytype, work: *Work) !Location {
        var inside = false;
        for (self.start(ring)..self.end(ring) - 1) |i| {
            try work.charge(1);
            const a = self.point(i);
            const b = self.point(i + 1);
            if (onSegment(a, b, p)) return .boundary;
            if (above(a.y, p) != above(b.y, p)) {
                const side = sideOf(a, b, p);
                if ((b.y > a.y and side > 0) or (b.y < a.y and side < 0)) inside = !inside;
            }
        }
        return if (inside) .inside else .outside;
    }
    fn coversPoint(self: View, p: anytype, work: *Work) !bool {
        if (self.kind == .point) {
            try work.charge(1);
            return onSegment(self.point(0), self.point(0), p);
        }
        if (self.kind == .line) {
            for (0..self.vertices - 1) |i| {
                try work.charge(1);
                if (onSegment(self.point(i), self.point(i + 1), p)) return true;
            }
            return false;
        }
        const shell = try self.ringLocation(0, p, work);
        if (shell != .inside) return shell == .boundary;
        for (1..self.rings) |r| switch (try self.ringLocation(r, p, work)) {
            .inside => return false,
            .boundary => return true,
            .outside => {},
        };
        return true;
    }
    pub fn intersects(self: View, other: View, limits: Limits) !bool {
        var work = Work{ .limit = limits.max_work };
        try work.charge(1);
        if (!boxesIntersect(self.bytes[0..16], other.bytes[0..16])) return false;
        if (self.kind == .point) return other.coversPoint(self.point(0), &work);
        if (other.kind == .point) return self.coversPoint(other.point(0), &work);
        for (0..self.rings) |r| for (self.start(r)..self.end(r) - 1) |i| {
            for (0..other.rings) |s| for (other.start(s)..other.end(s) - 1) |j| {
                try work.charge(1);
                if (crosses(self.point(i), self.point(i + 1), other.point(j), other.point(j + 1))) return true;
            };
        };
        // With disjoint boundaries, either an entire component lies inside or
        // outside. Every supported value is connected, even with polygon holes.
        return try self.coversPoint(other.point(0), &work) or try other.coversPoint(self.point(0), &work);
    }

    /// Boundary-inclusive coverage by this single value, not a field-value union.
    pub fn covers(self: View, other: View, scratch: *Scratch, limits: Limits) !bool {
        var work = Work{ .limit = limits.max_work };
        try work.charge(1);
        for (0..2) |axis| {
            const p = axis * 4;
            if (std.mem.order(u8, self.bytes[p..][0..4], other.bytes[p..][0..4]) == .gt or std.mem.order(u8, self.bytes[p + 8 ..][0..4], other.bytes[p + 8 ..][0..4]) == .lt) return false;
        }
        if (other.kind == .point) return self.coversPoint(other.point(0), &work);
        if (self.kind == .point or (self.kind == .line and other.kind == .polygon)) return false;
        for (0..other.rings) |r| for (other.start(r)..other.end(r) - 1) |i| {
            if (!try self.coversEdge(other.point(i), other.point(i + 1), scratch, &work)) return false;
        };
        if (other.kind == .polygon) {
            // Covered boundaries can surround a container hole without crossing
            // it. An interior point of each such hole detects the missing area.
            for (1..self.rings) |r| {
                const p = try self.ringInterior(r, scratch, &work);
                if (try other.coversPoint(p, &work)) return false;
            }
        }
        return true;
    }
    fn coversEdge(self: View, a: Point, b: Point, scratch: *Scratch, work: *Work) !bool {
        if (!try self.coversPoint(a, work) or !try self.coversPoint(b, work)) return false;
        scratch.cuts.clearRetainingCapacity();
        try scratch.append(Fraction.init(0, 1));
        try scratch.append(Fraction.init(1, 1));
        for (0..self.rings) |r| for (self.start(r)..self.end(r) - 1) |i| {
            try work.charge(1);
            const c = self.point(i);
            const d = self.point(i + 1);
            if (!crosses(a, b, c, d)) continue;
            const n = orient(c, d, a);
            const denominator = n - orient(c, d, b);
            if (denominator != 0) {
                try scratch.append(Fraction.init(n, denominator));
            } else {
                // Collinear overlap changes coverage at each endpoint on AB.
                for ([_]Point{ c, d }) |p| if (onSegment(a, b, p)) {
                    try scratch.append(if (a.x != b.x) Fraction.init(p.x - a.x, b.x - a.x) else Fraction.init(p.y - a.y, b.y - a.y));
                };
            }
        };
        try scratch.sort(work);
        const cuts = scratch.cuts.items;
        for (cuts[0 .. cuts.len - 1], cuts[1..]) |left, right| {
            try work.charge(1);
            if (!Fraction.less({}, left, right)) continue;
            const n = @as(i256, left.numerator) * right.denominator + @as(i256, right.numerator) * left.denominator;
            const d = 2 * @as(i256, left.denominator) * right.denominator;
            const p = RationalPoint{ .x = @as(i256, a.x) * d + @as(i256, b.x - a.x) * n, .y = @as(i256, a.y) * d + @as(i256, b.y - a.y) * n, .denominator = d };
            if (!try self.coversPoint(p, work)) return false;
        }
        return true;
    }
    fn ringInterior(self: View, r: usize, scratch: *Scratch, work: *Work) !RationalPoint {
        var low: i64 = std.math.maxInt(i64);
        var high: i64 = std.math.maxInt(i64);
        for (self.start(r)..self.end(r) - 1) |i| {
            try work.charge(1);
            const y = self.point(i).y;
            if (y < low) {
                high = low;
                low = y;
            } else if (y > low and y < high) high = y;
        }
        // A validated nonzero-area ring has two distinct y coordinates.
        std.debug.assert(high != std.math.maxInt(i64));
        const y_sum = low + high;
        scratch.cuts.clearRetainingCapacity();
        for (self.start(r)..self.end(r) - 1) |i| {
            try work.charge(1);
            const a = self.point(i);
            const b = self.point(i + 1);
            if ((2 * a.y > y_sum) == (2 * b.y > y_sum)) continue;
            const dy = b.y - a.y;
            try scratch.append(Fraction.init(2 * @as(i128, a.x) * dy + @as(i128, b.x - a.x) * (y_sum - 2 * a.y), 2 * @as(i128, dy)));
        }
        try scratch.sort(work);
        // The scanline avoids vertices; a simple ring's first crossing pair
        // bounds an open interior interval, independent of ring orientation.
        std.debug.assert(scratch.cuts.items.len >= 2);
        const left = scratch.cuts.items[0];
        const right = scratch.cuts.items[1];
        const product = @as(i256, left.denominator) * right.denominator;
        return .{ .x = @as(i256, left.numerator) * right.denominator + @as(i256, right.numerator) * left.denominator, .y = y_sum * product, .denominator = 2 * product };
    }
};
fn boxesIntersect(a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a[0..4], b[8..12]) != .gt and std.mem.order(u8, b[0..4], a[8..12]) != .gt and std.mem.order(u8, a[4..8], b[12..16]) != .gt and std.mem.order(u8, b[4..8], a[12..16]) != .gt;
}
fn bounds(bytes: []u8, coordinates: usize, n: usize) void {
    @memcpy(bytes[0..8], bytes[coordinates..][0..8]);
    @memcpy(bytes[8..16], bytes[0..8]);
    for (1..n) |i| for (0..2) |axis| {
        const value = bytes[coordinates + i * 8 + axis * 4 ..][0..4];
        const low = bytes[axis * 4 ..][0..4];
        const high = bytes[8 + axis * 4 ..][0..4];
        if (std.mem.order(u8, value, low) == .lt) @memcpy(low, value);
        if (std.mem.order(u8, value, high) == .gt) @memcpy(high, value);
    };
}
noinline fn validateSourceLarge(source: byte_io.ByteSource, offset: u64, len: usize, limits: Limits) !void {
    @setRuntimeSafety(true);
    const max_shape_bytes = header + 1024 * 4 + 4096 * 8;
    std.debug.assert(len <= max_shape_bytes);
    var buf: [max_shape_bytes]u8 = undefined;
    try source.readExact(offset, buf[0..len]);
    try validate(buf[0..len], limits);
}

/// Validate a ZGS1 geometry row directly from a ByteSource without heap allocation.
pub fn validateSource(source: byte_io.ByteSource, offset: u64, len: u64, limits: Limits) !void {
    if (source.sliceOrNull()) |img| {
        const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
        const n = std.math.cast(usize, len) orelse return error.CorruptFile;
        if (start > img.len or n > img.len - start) return error.CorruptFile;
        return validate(img[start .. start + n], limits);
    }
    if (len <= 2048) {
        const n: usize = @intCast(len);
        var fast: [2048]u8 = undefined;
        try source.readExact(offset, fast[0..n]);
        return validate(fast[0..n], limits);
    }
    if (len < header) return error.CorruptFile;
    var hdr: [header]u8 = undefined;
    try source.readExact(offset, &hdr);
    if (!std.mem.eql(u8, hdr[16..20], "ZGS1") or hdr[21] != 0) return error.CorruptFile;
    const kind: Kind = switch (hdr[20]) {
        0...2 => @fromBackingInt(@intCast(hdr[20])),
        else => return error.CorruptFile,
    };
    const rings = std.mem.readInt(u16, hdr[22..24], .little);
    const vertices = std.mem.readInt(u32, hdr[24..28], .little);
    const coordinates = @as(u64, header) + @as(u64, rings) * 4;
    if (rings == 0 or len != coordinates + @as(u64, vertices) * 8) return error.CorruptFile;
    if (kind != .polygon and rings != 1) return error.CorruptFile;
    var previous: u32 = 0;
    var ring_idx: usize = 0;
    var ring_buf: [256 * 4]u8 = undefined;
    while (ring_idx < rings) {
        const batch: usize = @min(@as(usize, 256), @as(usize, rings) - ring_idx);
        try source.readExact(offset + header + @as(u64, ring_idx) * 4, ring_buf[0 .. batch * 4]);
        for (0..batch) |b| {
            const terminal = std.mem.readInt(u32, ring_buf[b * 4 ..][0..4], .little);
            if (terminal <= previous or terminal > vertices) return error.CorruptFile;
            const count = terminal - previous;
            if ((kind == .point and count != 1) or (kind == .line and count < 2) or (kind == .polygon and count < 4)) return error.CorruptFile;
            previous = terminal;
        }
        ring_idx += batch;
    }
    if (previous != vertices) return error.CorruptFile;
    if (vertices > limits.max_vertices) return error.QueryTooComplex;
    return @call(.never_inline, validateSourceLarge, .{ source, offset, @as(usize, @intCast(len)), limits });
}

pub fn validate(bytes: []const u8, limits: Limits) !void {
    const v = try View.read(bytes);
    if (v.vertices > limits.max_vertices) return error.QueryTooComplex;
    var work = Work{ .limit = limits.max_work };
    var box: [16]u8 = undefined;
    @memcpy(box[0..8], bytes[v.coordinates..][0..8]);
    @memcpy(box[8..16], box[0..8]);
    for (0..v.vertices) |i| {
        try work.charge(1);
        for (0..2) |axis| {
            const p = bytes[v.coordinates + i * 8 + axis * 4 ..][0..4];
            if (std.mem.order(u8, p, box[axis * 4 ..][0..4]) == .lt) @memcpy(box[axis * 4 ..][0..4], p);
            if (std.mem.order(u8, p, box[8 + axis * 4 ..][0..4]) == .gt) @memcpy(box[8 + axis * 4 ..][0..4], p);
        }
    }
    if (!std.mem.eql(u8, &box, bytes[0..16])) return error.CorruptFile;
    if (v.kind == .point) return;
    for (0..v.rings) |r| {
        const first = v.start(r);
        const last = v.end(r) - 1;
        if (v.kind == .polygon and !equal(v.point(first), v.point(last))) return error.CorruptFile;
        var area: i128 = 0;
        for (first..last) |i| {
            try work.charge(1);
            const a = v.point(i);
            const b = v.point(i + 1);
            if (equal(a, b) or @abs(a.x - b.x) > 2147483648) return error.CorruptFile;
            area += @as(i128, a.x) * b.y - @as(i128, b.x) * a.y;
            if (v.kind == .polygon) {
                // Adjacent edges may share only their common endpoint.
                if (i + 2 <= last and orient(a, b, v.point(i + 2)) == 0 and (onSegment(a, b, v.point(i + 2)) or onSegment(b, v.point(i + 2), a))) return error.CorruptFile;
                if (i + 2 < last) for (i + 2..last) |j| {
                    if (i == first and j == last - 1) continue;
                    try work.charge(1);
                    if (crosses(a, b, v.point(j), v.point(j + 1))) return error.CorruptFile;
                };
            }
        }
        if (v.kind == .polygon) {
            if (area == 0) return error.CorruptFile;
            const a = v.point(last - 1);
            const b = v.point(first);
            const c = v.point(first + 1);
            if (orient(a, b, c) == 0 and (onSegment(a, b, c) or onSegment(b, c, a))) return error.CorruptFile;
        }
    }
    if (v.kind != .polygon) return;
    for (1..v.rings) |r| {
        if (try v.ringLocation(0, v.point(v.start(r)), &work) != .inside) return error.CorruptFile;
        for (0..r) |s| {
            for (v.start(r)..v.end(r) - 1) |i| for (v.start(s)..v.end(s) - 1) |j| {
                try work.charge(1);
                if (crosses(v.point(i), v.point(i + 1), v.point(j), v.point(j + 1))) return error.CorruptFile;
            };
            if (s != 0 and (try v.ringLocation(s, v.point(v.start(r)), &work) != .outside or try v.ringLocation(r, v.point(v.start(s)), &work) != .outside)) return error.CorruptFile;
        }
    }
}
/// Returns one owned encoded row. The input coordinates remain borrowed.
pub fn encode(a: A, shape: Shape, limits: Limits) ![]u8 {
    const rings: usize = if (shape == .polygon) 1 + shape.polygon.holes.len else 1;
    if (rings > std.math.maxInt(u16)) return error.InvalidGeometry;
    var count: usize = 0;
    for (0..rings) |r| count = std.math.add(usize, count, sourceRing(&shape, r).len) catch return error.InvalidGeometry;
    if (count == 0) return error.InvalidGeometry;
    if (count > limits.max_vertices or count > std.math.maxInt(u32)) return error.QueryTooComplex;
    const coordinates = header + rings * 4;
    const size = std.math.add(usize, coordinates, std.math.mul(usize, count, 8) catch return error.QueryTooComplex) catch return error.QueryTooComplex;
    const bytes = try a.alloc(u8, size);
    errdefer a.free(bytes);
    @memcpy(bytes[16..20], "ZGS1");
    bytes[20] = @backingInt(shape);
    bytes[21] = 0;
    std.mem.writeInt(u16, bytes[22..24], @intCast(rings), .little);
    std.mem.writeInt(u32, bytes[24..28], @intCast(count), .little);
    var at: usize = 0;
    for (0..rings) |r| {
        const points = sourceRing(&shape, r);
        for (points, 0..) |p, i| {
            try execution.charge(1);
            if (i > 0 and @abs(p.lon - points[i - 1].lon) > 180) return error.InvalidGeometry;
            @memcpy(bytes[coordinates + at * 8 ..][0..8], &(geo.encode(p) catch return error.InvalidGeometry));
            at += 1;
        }
        std.mem.writeInt(u32, bytes[header + r * 4 ..][0..4], @intCast(at), .little);
    }
    bounds(bytes, coordinates, count);
    validate(bytes, limits) catch |err| return if (err == error.CorruptFile) error.InvalidGeometry else err;
    return bytes;
}
fn sourceRing(shape: *const Shape, r: usize) []const geo.Point {
    return switch (shape.*) {
        .point => |*p| @as(*const [1]geo.Point, @ptrCast(p))[0..],
        .line => |p| p,
        .polygon => |p| if (r == 0) p.shell else p.holes[r - 1],
    };
}

test "geometry exact edges holes containment and overlapping bounds" {
    const a = std.testing.allocator;
    const shell = [_]geo.Point{ .{ .lat = 0, .lon = 0 }, .{ .lat = 0, .lon = 10 }, .{ .lat = 10, .lon = 10 }, .{ .lat = 10, .lon = 0 }, .{ .lat = 0, .lon = 0 } };
    const hole = [_]geo.Point{ .{ .lat = 3, .lon = 3 }, .{ .lat = 3, .lon = 7 }, .{ .lat = 7, .lon = 7 }, .{ .lat = 7, .lon = 3 }, .{ .lat = 3, .lon = 3 } };
    const bytes = try encode(a, .{ .polygon = .{ .shell = &shell, .holes = &.{&hole} } }, .{});
    defer a.free(bytes);
    const polygon = try View.read(bytes);
    const cases = [_]struct { shape: Shape, expected: bool }{
        .{ .shape = .{ .point = .{ .lat = 1, .lon = 1 } }, .expected = true },
        .{ .shape = .{ .point = .{ .lat = 5, .lon = 5 } }, .expected = false },
        .{ .shape = .{ .point = .{ .lat = 3, .lon = 5 } }, .expected = true },
        .{ .shape = .{ .point = .{ .lat = 12, .lon = 5 } }, .expected = false },
        .{ .shape = .{ .line = &.{ .{ .lat = 4, .lon = 4 }, .{ .lat = 6, .lon = 6 } } }, .expected = false },
        .{ .shape = .{ .line = &.{ .{ .lat = 5, .lon = -1 }, .{ .lat = 5, .lon = 11 } } }, .expected = true },
        .{ .shape = .{ .line = &.{ .{ .lat = 10, .lon = 10 }, .{ .lat = 11, .lon = 11 } } }, .expected = true },
    };
    for (cases) |case| {
        const encoded = try encode(a, case.shape, .{});
        defer a.free(encoded);
        const other = try View.read(encoded);
        try std.testing.expectEqual(case.expected, try polygon.intersects(other, .{}));
        try std.testing.expectEqual(case.expected, try other.intersects(polygon, .{}));
    }
    const triangle = try encode(a, .{ .polygon = .{ .shell = &.{ .{ .lat = 0, .lon = 0 }, .{ .lat = 0, .lon = 10 }, .{ .lat = 10, .lon = 0 }, .{ .lat = 0, .lon = 0 } } } }, .{});
    defer a.free(triangle);
    const outside = try encode(a, .{ .point = .{ .lat = 8, .lon = 8 } }, .{});
    defer a.free(outside);
    try std.testing.expect(!try (try View.read(triangle)).intersects(try View.read(outside), .{}));
    try std.testing.expectError(error.QueryTooComplex, polygon.intersects(polygon, .{ .max_work = 1 }));
}

test "geometry rejects invalid quantized topology corruption and date line edges" {
    const a = std.testing.allocator;
    const bad = [_]Shape{
        .{ .line = &.{ .{ .lat = 0, .lon = 170 }, .{ .lat = 0, .lon = -170 } } },
        .{ .line = &.{ .{ .lat = 0, .lon = 0 }, .{ .lat = 0.000000000000001, .lon = 0 } } },
        .{ .polygon = .{ .shell = &.{ .{ .lat = 0, .lon = 0 }, .{ .lat = 10, .lon = 10 }, .{ .lat = 0, .lon = 10 }, .{ .lat = 10, .lon = 0 }, .{ .lat = 0, .lon = 0 } } } },
        .{ .polygon = .{ .shell = &.{ .{ .lat = 0, .lon = 0 }, .{ .lat = 0, .lon = 10 }, .{ .lat = 10, .lon = 0 } } } },
        .{ .polygon = .{ .shell = &.{ .{ .lat = 0, .lon = 0 }, .{ .lat = 0, .lon = 10 }, .{ .lat = 10, .lon = 0 }, .{ .lat = 0, .lon = 0 } }, .holes = &.{&.{ .{ .lat = 20, .lon = 20 }, .{ .lat = 20, .lon = 21 }, .{ .lat = 21, .lon = 20 }, .{ .lat = 20, .lon = 20 } }} } },
    };
    for (bad) |shape| try std.testing.expectError(error.InvalidGeometry, encode(a, shape, .{}));
    const bytes = try encode(a, .{ .point = .{ .lat = 1, .lon = 2 } }, .{});
    defer a.free(bytes);
    bytes[0] ^= 1;
    try std.testing.expectError(error.CorruptFile, validate(bytes, .{}));
    bytes[0] ^= 1;
    bytes[24] = 255;
    try std.testing.expectError(error.CorruptFile, View.read(bytes));
}

/// Allocate a decoded shape in the caller's result arena.
pub fn decode(a: A, bytes: []const u8) !Shape {
    const v = try View.read(bytes);
    if (v.kind == .point) return .{ .point = geo.decode(bytes[v.coordinates..][0..8]) };
    const points = try a.alloc(geo.Point, v.vertices);
    errdefer a.free(points);
    for (points, 0..) |*p, i| p.* = geo.decode(bytes[v.coordinates + i * 8 ..][0..8]);
    return switch (v.kind) {
        .point => unreachable,
        .line => .{ .line = points },
        .polygon => blk: {
            const holes = try a.alloc(geo.Ring, v.rings - 1);
            for (holes, 1..) |*hole, r| hole.* = points[v.start(r)..v.end(r)];
            break :blk .{ .polygon = .{ .shell = points[0..v.end(0)], .holes = holes } };
        },
    };
}
fn jsonPoint(value: std.json.Value) !geo.Point {
    if (value != .array or value.array.items.len != 2) return error.InvalidGeometry;
    var coords: [2]f64 = undefined;
    for (value.array.items, &coords) |part, *out| {
        if (part != .number_string) return error.InvalidGeometry;
        out.* = std.fmt.parseFloat(f64, part.number_string) catch return error.InvalidGeometry;
    }
    const p = geo.Point{ .lon = coords[0], .lat = coords[1] };
    geo.check(p) catch return error.InvalidGeometry;
    return p;
}
fn jsonRing(a: A, value: std.json.Value) ![]const geo.Point {
    if (value != .array or value.array.items.len > 4096) return error.InvalidGeometry;
    const points = try a.alloc(geo.Point, value.array.items.len);
    errdefer a.free(points);
    for (points, value.array.items) |*out, item| out.* = try jsonPoint(item);
    return points;
}
/// GeoJSON coordinates use longitude, latitude. Returned slices belong to a.
pub fn parse(a: A, text: []const u8) !Shape {
    const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{ .parse_numbers = false }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidGeometry;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidGeometry;
    const kind = parsed.value.object.get("type") orelse return error.InvalidGeometry;
    const coordinates = parsed.value.object.get("coordinates") orelse return error.InvalidGeometry;
    if (kind != .string) return error.InvalidGeometry;
    if (std.mem.eql(u8, kind.string, "Point")) return .{ .point = try jsonPoint(coordinates) };
    if (std.mem.eql(u8, kind.string, "LineString")) return .{ .line = try jsonRing(a, coordinates) };
    if (!std.mem.eql(u8, kind.string, "Polygon") or coordinates != .array or coordinates.array.items.len == 0 or coordinates.array.items.len > 1024) return error.InvalidGeometry;
    var vertices: usize = 0;
    for (coordinates.array.items) |ring| {
        if (ring != .array or ring.array.items.len > 4096 - vertices) return error.InvalidGeometry;
        vertices += ring.array.items.len;
    }
    const shell = try jsonRing(a, coordinates.array.items[0]);
    errdefer a.free(shell);
    const holes = try a.alloc(geo.Ring, coordinates.array.items.len - 1);
    errdefer a.free(holes);
    var initialized: usize = 0;
    errdefer for (holes[0..initialized]) |hole| a.free(hole);
    for (holes, coordinates.array.items[1..]) |*hole, item| {
        hole.* = try jsonRing(a, item);
        initialized += 1;
    }
    return .{ .polygon = .{ .shell = shell, .holes = holes } };
}
pub fn encodeText(a: A, text: []const u8) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    return encode(a, try parse(scratch.allocator(), text), .{});
}
const JsonShape = struct {
    value: Shape,
    fn writeRing(writer: anytype, points: []const geo.Point) !void {
        try writer.beginArray();
        for (points) |p| try writer.write([2]f64{ p.lon, p.lat });
        try writer.endArray();
    }
    pub fn jsonStringify(self: @This(), writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("type");
        try writer.write(switch (self.value) {
            .point => "Point",
            .line => "LineString",
            .polygon => "Polygon",
        });
        try writer.objectField("coordinates");
        switch (self.value) {
            .point => |p| try writer.write([2]f64{ p.lon, p.lat }),
            .line => |points| try writeRing(writer, points),
            .polygon => |p| {
                try writer.beginArray();
                try writeRing(writer, p.shell);
                for (p.holes) |hole| try writeRing(writer, hole);
                try writer.endArray();
            },
        }
        try writer.endObject();
    }
};
pub fn stored(a: A, shape: Shape) ![]u8 {
    return std.json.Stringify.valueAlloc(a, JsonShape{ .value = shape }, .{});
}
pub fn inputBytes(shape: Shape) usize {
    var total: usize = 0;
    const n = if (shape == .polygon) 1 + shape.polygon.holes.len else 1;
    for (0..n) |r| total +|= sourceRing(&shape, r).len *| @sizeOf(geo.Point);
    return total;
}

test "geometry GeoJSON encoding round trip invalid input and cancellation" {
    const a = std.testing.allocator;
    const text = "{\"type\":\"Polygon\",\"coordinates\":[[[0,0],[10,0],[10,10],[0,0]],[[2,1],[3,1],[3,2],[2,1]]]}";
    const bytes = try encodeText(a, text);
    defer a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const value = try decode(arena.allocator(), bytes);
    try std.testing.expectEqual(@as(usize, 1), value.polygon.holes.len);
    const json = try stored(a, value);
    defer a.free(json);
    const again = try encodeText(a, json);
    defer a.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);
    // Failure after partially allocating the shell/holes must release each slice.
    try std.testing.expectError(error.InvalidGeometry, parse(a, "{\"type\":\"Polygon\",\"coordinates\":[[[0,0],[1,0],[0,1],[0,0]],[[0,0],[false,1]]] }"));
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 100 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.SearchCancelled, encodeText(a, text));
}

test "geometry coverage checks full edges holes and lower dimensional boundaries" {
    const a = std.testing.allocator;
    var scratch = Scratch{ .allocator = a };
    defer scratch.deinit();
    const shell = [_]geo.Point{ .{ .lat = 0, .lon = 0 }, .{ .lat = 0, .lon = 10 }, .{ .lat = 10, .lon = 10 }, .{ .lat = 10, .lon = 0 }, .{ .lat = 0, .lon = 0 } };
    const hole = [_]geo.Point{ .{ .lat = 3, .lon = 3 }, .{ .lat = 3, .lon = 7 }, .{ .lat = 7, .lon = 7 }, .{ .lat = 7, .lon = 3 }, .{ .lat = 3, .lon = 3 } };
    const outer_bytes = try encode(a, .{ .polygon = .{ .shell = &shell } }, .{});
    defer a.free(outer_bytes);
    const hole_bytes = try encode(a, .{ .polygon = .{ .shell = &shell, .holes = &.{&hole} } }, .{});
    defer a.free(hole_bytes);
    const outer = try View.read(outer_bytes);
    const holed = try View.read(hole_bytes);
    try std.testing.expect(try outer.covers(holed, &scratch, .{}));
    try std.testing.expect(!try holed.covers(outer, &scratch, .{}));
    try std.testing.expect(try holed.covers(holed, &scratch, .{}));
    const cases = [_]struct { shape: Shape, covered: bool }{
        .{ .shape = .{ .line = &.{ .{ .lat = 5, .lon = 1 }, .{ .lat = 5, .lon = 9 } } }, .covered = false },
        .{ .shape = .{ .line = &.{ .{ .lat = 3, .lon = 1 }, .{ .lat = 3, .lon = 9 } } }, .covered = true },
        .{ .shape = .{ .point = .{ .lat = 3, .lon = 5 } }, .covered = true },
        .{ .shape = .{ .point = .{ .lat = 5, .lon = 5 } }, .covered = false },
        .{ .shape = .{ .polygon = .{ .shell = &hole } }, .covered = false },
    };
    for (cases) |case| {
        const bytes = try encode(a, case.shape, .{});
        defer a.free(bytes);
        try std.testing.expectEqual(case.covered, try holed.covers(try View.read(bytes), &scratch, .{}));
    }
    const concave = try encode(a, .{ .polygon = .{ .shell = &.{
        .{ .lat = 0, .lon = 0 }, .{ .lat = 0, .lon = 10 }, .{ .lat = 10, .lon = 10 }, .{ .lat = 10, .lon = 7 }, .{ .lat = 3, .lon = 7 }, .{ .lat = 3, .lon = 3 }, .{ .lat = 10, .lon = 3 }, .{ .lat = 10, .lon = 0 }, .{ .lat = 0, .lon = 0 },
    } } }, .{});
    defer a.free(concave);
    const across = try encode(a, .{ .line = &.{ .{ .lat = 8, .lon = 2 }, .{ .lat = 8, .lon = 8 } } }, .{});
    defer a.free(across);
    try std.testing.expect(!try (try View.read(concave)).covers(try View.read(across), &scratch, .{}));
    const bent = try encode(a, .{ .line = &.{ .{ .lat = 0, .lon = 0 }, .{ .lat = 0, .lon = 2 }, .{ .lat = 1, .lon = 2 }, .{ .lat = 1, .lon = 4 }, .{ .lat = 0, .lon = 4 }, .{ .lat = 0, .lon = 6 } } }, .{});
    defer a.free(bent);
    const straight = try encode(a, .{ .line = &.{ .{ .lat = 0, .lon = 0 }, .{ .lat = 0, .lon = 6 } } }, .{});
    defer a.free(straight);
    try std.testing.expect(!try (try View.read(bent)).covers(try View.read(straight), &scratch, .{}));
    try std.testing.expectError(error.QueryTooComplex, holed.covers(outer, &scratch, .{ .max_work = 1 }));
}

test "geometry tile coverage includes shared boundaries clips caps and bounds total work" {
    const a = std.testing.allocator;
    const origin = Shape{ .point = .{ .lat = 0, .lon = 0 } };
    var quadrants = try origin.coverageOwned(a, 1, .{});
    defer quadrants.deinit();
    try std.testing.expectEqual(@as(usize, 4), quadrants.tiles.len);
    for (quadrants.tiles, 0..) |tile, i| {
        try std.testing.expectEqual(@as(u8, 1), tile.zoom);
        try std.testing.expectEqual(@as(u32, @intCast(i & 1)), tile.x);
        try std.testing.expectEqual(@as(u32, @intCast(i >> 1)), tile.y);
    }
    var northeast = try (Shape{ .point = .{ .lat = 45, .lon = 45 } }).coverageOwned(a, 1, .{});
    defer northeast.deinit();
    try std.testing.expectEqualSlices(geotile.Tile, &.{.{ .zoom = 1, .x = 1, .y = 0 }}, northeast.tiles);
    var polar = try (Shape{ .point = .{ .lat = 89, .lon = 0 } }).coverageOwned(a, 4, .{});
    defer polar.deinit();
    try std.testing.expectEqual(@as(usize, 0), polar.tiles.len);
    var holed = try (Shape{ .polygon = .{
        .shell = &.{ .{ .lat = -70, .lon = -10 }, .{ .lat = -70, .lon = 170 }, .{ .lat = 80, .lon = 170 }, .{ .lat = 80, .lon = -10 }, .{ .lat = -70, .lon = -10 } },
        .holes = &.{&.{ .{ .lat = -1, .lon = -1 }, .{ .lat = -1, .lon = 91 }, .{ .lat = 67, .lon = 91 }, .{ .lat = 67, .lon = -1 }, .{ .lat = -1, .lon = -1 } }},
    } }).coverageOwned(a, 2, .{});
    defer holed.deinit();
    var adjacent = false;
    for (holed.tiles) |tile| {
        try std.testing.expect(!(tile.x == 2 and tile.y == 1));
        adjacent = adjacent or (tile.x == 3 and tile.y == 1);
    }
    try std.testing.expect(adjacent);
    try std.testing.expectError(error.QueryTooComplex, origin.coverageOwned(a, 1, .{ .max_tiles = 3 }));
    try std.testing.expectError(error.QueryTooComplex, origin.coverageOwned(a, 1, .{ .max_work = 5 }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, origin.coverageOwned(a, 1, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.InvalidSpatialSource, origin.coverageOwned(a, 30, .{}));
    // Extremal high-zoom rectangles retain nonzero area after quantization.
    for ([_]u32{ 0, (1 << 29) - 1 }) |x| for ([_]u32{ 0, (1 << 29) - 1 }) |y| {
        const image = tileImage(.{ .zoom = 29, .x = x, .y = y });
        const rectangle = try View.read(&image);
        try std.testing.expect(orient(rectangle.point(0), rectangle.point(1), rectangle.point(2)) > 0);
    };
}

pub const Query = struct {
    field: u16,
    input: union(enum) { geometry: Shape, encoded: []const u8 },
    relation: Relation = .intersects,
    limits: Limits = .{},
};
/// Preparation keeps only the canonical image, not a second coordinate tree.
pub fn prepare(a: A, query: Query) !Query {
    var result = query;
    result.input = .{ .encoded = switch (query.input) {
        .geometry => |value| try encode(a, value, query.limits),
        .encoded => |bytes| blk: {
            try validate(bytes, query.limits);
            break :blk try a.dupe(u8, bytes);
        },
    } };
    return result;
}
/// A four-axis tuple stores [min_lat,min_lon,max_lat,max_lon].
pub fn intersectionBounds(encoded: []const u8, low: *[16]u8, high: *[16]u8) !void {
    _ = try View.read(encoded);
    @memset(low[0..8], 0);
    @memcpy(low[8..16], encoded[0..8]);
    @memcpy(high[0..8], encoded[8..16]);
    @memset(high[8..16], 255);
}

test "ZS-394 empty geometries return InvalidGeometry instead of QueryTooComplex" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidGeometry, encode(a, .{ .line = &.{} }, .{}));
    try std.testing.expectError(error.InvalidGeometry, encode(a, .{ .polygon = .{ .shell = &.{} } }, .{}));
    try std.testing.expectError(error.InvalidGeometry, prepare(a, .{ .field = 0, .input = .{ .geometry = .{ .line = &.{} } } }));
}
