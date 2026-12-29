//! Stable, length-delimited query and span fingerprints for continuation contracts.
const spans_mod = @import("spans.zig");
const float_values_mod = @import("../values/float.zig");
const search = @import("model.zig");
const geo_mod = @import("../spatial/geo.zig");
const fields_mod = @import("../json/fields.zig");
const nested_mod = @import("../json/nested.zig");

const std = @import("std");

const Hash = std.crypto.hash.sha2.Sha256;
pub fn queryWithCorpus(prepared: search.Query, corpus: ?[32]u8) [32]u8 {
    const native = query(prepared);
    const binding = corpus orelse return native;
    var hash = Hash.init(.{});
    hash.update("wimble-corpus-query-v1");
    hash.update(&native);
    hash.update(&binding);
    return hash.finalResult();
}
fn number(h: *Hash, comptime T: type, value: T) void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    h.update(&bytes);
}
fn string(h: *Hash, text: []const u8) void {
    number(h, u64, text.len);
    h.update(text);
}
fn boolean(h: *Hash, value: bool) void {
    number(h, u8, @intFromBool(value));
}
fn field(h: *Hash, fid: ?u16) void {
    boolean(h, fid != null);
    if (fid) |value| number(h, u16, value);
}
/// Input must have passed bounded IndexReader.prepareQuery validation/rewrite.
pub fn query(prepared: search.Query) [32]u8 {
    var h = Hash.init(.{});
    h.update("wimble-query-v6");
    number(&h, u32, @bitCast(prepared.similarity.k1));
    number(&h, u32, @bitCast(prepared.similarity.b));
    boolean(&h, prepared.similarity.provider != null);
    if (prepared.similarity.provider) |provider| {
        string(&h, provider.name);
        number(&h, u64, provider.version);
        string(&h, provider.context);
        boolean(&h, provider.requires_ttf);
        boolean(&h, provider.requires_collection_stats);
    }
    node(&h, prepared.root);
    var result: [32]u8 = undefined;
    h.final(&result);
    return result;
}
pub fn spanFingerprint(source: spans_mod.Source) [32]u8 {
    var h = Hash.init(.{});
    spanSource(&h, source);
    var result: [32]u8 = undefined;
    h.final(&result);
    return result;
}
fn spanSource(h: *Hash, source: spans_mod.Source) void {
    number(h, u8, @backingInt(std.meta.activeTag(source)));
    switch (source) {
        .positioned => |p| {
            number(h, u64, p.terms.len);
            for (p.terms, p.positions) |term, pos| {
                string(h, term);
                number(h, u32, pos);
            }
        },
        .field_mask => |masked| {
            number(h, u16, masked.field);
            spanSource(h, masked.source.*);
        },
        .extend => |v| {
            number(h, u32, v.before);
            number(h, u32, v.after);
            spanSource(h, v.source.*);
        },
        .relation => |relation| {
            number(h, u8, @backingInt(relation.kind));
            spanSource(h, relation.source.*);
            spanSource(h, relation.reference.*);
        },
        .term => |term| string(h, term),
        .or_sources, .phrase => |children| {
            number(h, u64, children.len);
            for (children) |child| spanSource(h, child);
        },
        .near => |near| {
            number(h, u32, near.slop);
            boolean(h, near.ordered);
            number(h, u64, near.sources.len);
            for (near.sources) |child| spanSource(h, child);
        },
        .repeating => |repeat| {
            number(h, u16, repeat.count);
            spanSource(h, repeat.source.*);
        },
        .filter => |filter| {
            boolean(h, filter.max_width != null);
            if (filter.max_width) |width| number(h, u32, width);
            boolean(h, filter.max_gaps != null);
            if (filter.max_gaps) |gaps| number(h, u32, gaps);
            spanSource(h, filter.source.*);
        },
        .position_range => |range| {
            number(h, u32, range.start);
            number(h, u32, range.end);
            spanSource(h, range.source.*);
        },
        .excluding => |exclude| {
            number(h, u32, exclude.pre);
            number(h, u32, exclude.post);
            spanSource(h, exclude.include.*);
            spanSource(h, exclude.exclude.*);
        },
        .containing, .within => |pair| {
            spanSource(h, pair.big.*);
            spanSource(h, pair.little.*);
        },
        .none => {},
    }
}
fn node(h: *Hash, n: search.Node) void {
    number(h, u8, @backingInt(std.meta.activeTag(n)));
    switch (n) {
        .prepared_membership => |membership| h.update(&membership.fingerprint()),
        .interval => |interval| {
            number(h, u16, interval.field);
            number(h, u64, interval.max_work);
            number(h, u64, interval.max_intervals);
            number(h, u64, interval.max_bytes);
            number(h, u32, @bitCast(interval.pivot));
            number(h, u32, @bitCast(interval.exponent));
            spanSource(h, interval.source);
        },
        .span => |span| {
            number(h, u16, span.field);
            number(h, u64, span.max_work);
            number(h, u64, span.max_intervals);
            number(h, u64, span.max_bytes);
            spanSource(h, span.source);
        },
        .term => |t| {
            field(h, t.field);
            string(h, t.term);
        },
        .constant_terms => |group| {
            number(h, u16, group.field);
            number(h, u64, group.terms.len);
            for (group.terms) |term| string(h, term.term);
        },
        .blended_terms => |group| {
            number(h, u16, group.field);
            number(h, u64, group.terms.len);
            for (group.terms) |term| {
                string(h, term.term);
                number(h, u32, @bitCast(term.boost));
            }
            const stats = group.prepared.?;
            number(h, u64, stats.doc_freq);
            number(h, u64, stats.documents);
            number(h, u64, stats.total_tokens);
        },
        .phrase => |p| {
            field(h, p.field);
            number(h, u32, p.slop);
            number(h, u64, p.terms.len);
            for (p.terms) |t| string(h, t);
            number(h, u64, p.positions.len);
            for (p.positions) |v| number(h, u32, v);
        },
        .range => |r| {
            number(h, u16, r.field);
            number(h, u64, r.min);
            number(h, u64, r.max);
        },
        .ip_range => |r| {
            number(h, u16, r.field);
            h.update(&r.min);
            h.update(&r.max);
        },
        .point_range => |r| {
            number(h, u16, r.field);
            number(h, u64, r.min.len);
            for (r.min) |v| number(h, u64, float_values_mod.encode(v));
            for (r.max) |v| number(h, u64, float_values_mod.encode(v));
        },
        .i64_point_range => |r| {
            number(h, u16, r.field);
            number(h, u64, r.min.len);
            for (r.min) |v| number(h, u64, @bitCast(v));
            for (r.max) |v| number(h, u64, @bitCast(v));
        },
        .geo_box => |q| {
            number(h, u16, q.field);
            for ([_]f64{ q.min_lat, q.max_lat, q.min_lon, q.max_lon }) |v| number(h, u64, float_values_mod.encode(v));
        },
        .u64_point_range => |r| {
            number(h, u16, r.field);
            number(h, u64, r.min.len);
            for (r.min) |v| number(h, u64, v);
            for (r.max) |v| number(h, u64, v);
        },
        .geo_distance => |q| {
            number(h, u16, q.field);
            for ([_]f64{ q.lat, q.lon, q.radius }) |v| number(h, u64, float_values_mod.encode(v));
        },
        .geo_polygons => |q| {
            number(h, u16, q.field);
            number(h, u64, q.polygons.len);
            for (q.polygons) |polygon| {
                geoRing(h, polygon.shell);
                number(h, u64, polygon.holes.len);
                for (polygon.holes) |hole| geoRing(h, hole);
            }
        },
        .exists => |fid| number(h, u16, fid),
        .geo_shape => |q| {
            number(h, u16, q.field);
            number(h, u8, @backingInt(q.relation));
            number(h, u64, q.limits.max_vertices);
            number(h, u64, q.limits.max_work);
            // Fingerprints are computed after preparation owns canonical bytes.
            string(h, q.input.encoded);
        },
        .json_nested => |q| {
            number(h, u16, q.field);
            jsonPath(h, q.path);
            nestedFilter(h, q.filter);
        },
        .json_path => |q| {
            number(h, u16, q.field);
            number(h, u64, q.path.len);
            for (q.path) |s| string(h, s);
            number(h, u8, @backingInt(q.predicate));
            switch (q.predicate) {
                .exists => {},
                .equal => |v| jsonValue(h, v),
                .range => |r| {
                    boolean(h, r.min != null);
                    boolean(h, r.max != null);
                    if (r.min) |v| jsonValue(h, v);
                    if (r.max) |v| jsonValue(h, v);
                    boolean(h, r.include_min);
                    boolean(h, r.include_max);
                },
            }
        },
        .boolean => |b| {
            boolean(h, b.minimum_should_match != null);
            if (b.minimum_should_match) |v| number(h, u32, v);
            inline for (.{ "musts", "shoulds", "must_nots" }) |name| {
                const children = @field(b, name);
                number(h, u64, children.len);
                for (children) |child| node(h, child);
            }
        },
        .disjunction_max => |d| {
            number(h, u32, @bitCast(d.tie_breaker));
            number(h, u64, d.queries.len);
            for (d.queries) |child| node(h, child);
        },
        .boost => |b| {
            number(h, u32, @bitCast(b.factor));
            node(h, b.query.*);
        },
        .constant_score => |child| node(h, child.*),
        .multi_term => unreachable, // prepareQuery always rewrites these before hashing.
        .match_all, .match_none => {},
    }
}
fn geoRing(h: *Hash, ring: geo_mod.Ring) void {
    number(h, u64, ring.len);
    for (ring) |point| {
        number(h, u64, float_values_mod.encode(point.lat));
        number(h, u64, float_values_mod.encode(point.lon));
    }
}

fn jsonValue(h: *Hash, v: fields_mod.Value) void {
    number(h, u8, @backingInt(v));
    switch (v) {
        .i64 => |x| number(h, i64, x),
        .u64 => |x| number(h, u64, x),
        .f64 => |x| number(h, u64, if (x == 0) 0 else @as(u64, @bitCast(x))),
        .boolean => |x| boolean(h, x),
        .string => |s| string(h, s),
    }
}
fn jsonPath(h: *Hash, path: []const []const u8) void {
    number(h, u64, path.len);
    for (path) |part| string(h, part);
}
fn nestedFilter(h: *Hash, filter: nested_mod.Filter) void {
    number(h, u8, @backingInt(filter));
    switch (filter) {
        .text => |t| {
            jsonPath(h, t.path);
            number(h, u8, @backingInt(t.mode));
            number(h, u64, t.terms.len);
            for (t.terms) |term| string(h, term);
        },
        .path => |p| {
            jsonPath(h, p.path);
            number(h, u8, @backingInt(p.predicate));
            switch (p.predicate) {
                .exists => {},
                .equal => |v| jsonValue(h, v),
                .range => |r| {
                    boolean(h, r.min != null);
                    boolean(h, r.max != null);
                    if (r.min) |v| jsonValue(h, v);
                    if (r.max) |v| jsonValue(h, v);
                    boolean(h, r.include_min);
                    boolean(h, r.include_max);
                },
            }
        },
        .nested => |n| {
            jsonPath(h, n.path);
            nestedFilter(h, n.filter.*);
        },
        .boolean => |b| {
            boolean(h, b.minimum_should_match != null);
            if (b.minimum_should_match) |n| number(h, u32, n);
            inline for (.{ "musts", "shoulds", "must_nots" }) |name| {
                const children = @field(b, name);
                number(h, u64, children.len);
                for (children) |child| nestedFilter(h, child);
            }
        },
    }
}
