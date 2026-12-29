//! Character-filter configuration ownership and source-coordinate contracts.
//! Independent of dispatch, regex engines and tokenizer execution.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Mapping = struct { from: []const u8, to: []const u8 };
pub const Config = struct {
    kind: enum { mapping, html, regex, regex_capture, html_strip } = .mapping,
    mappings: []const Mapping = &.{},
    escaped_tags: []const []const u8 = &.{},
    max_output_bytes: usize = 16 * 1024 * 1024,
    max_work: usize = 10_000_000,
};
pub const Span = struct { start: u32, end: u32, exact: bool = true };
pub const Output = struct { text: []const u8, spans: []const Span = &.{} };
pub const Error = error{ OutOfMemory, InvalidUtf8, InvalidAnalyzerConfig, NormalizationTooLarge, SearchCancelled };

pub fn validate(configs: []const Config) Error!void {
    if (configs.len > 8) return error.InvalidAnalyzerConfig;
    for (configs) |config| {
        if ((config.kind == .html or config.kind == .html_strip) and config.mappings.len != 0) return error.InvalidAnalyzerConfig;
        if (config.escaped_tags.len > 1024 or (config.kind != .html_strip and config.escaped_tags.len != 0)) return error.InvalidAnalyzerConfig;
        for (config.escaped_tags, 0..) |tag, i| {
            if (tag.len == 0 or tag.len > 256 or !std.unicode.utf8ValidateSlice(tag)) return error.InvalidAnalyzerConfig;
            for (config.escaped_tags[0..i]) |previous| if (std.ascii.eqlIgnoreCase(tag, previous)) return error.InvalidAnalyzerConfig;
        }
        if (config.max_output_bytes == 0 or config.max_output_bytes > std.math.maxInt(u32) or config.max_work == 0 or config.mappings.len > 1024) return error.InvalidAnalyzerConfig;
        for (config.mappings, 0..) |rule, i| {
            if (rule.from.len == 0 or !std.unicode.utf8ValidateSlice(rule.from) or !std.unicode.utf8ValidateSlice(rule.to)) return error.InvalidAnalyzerConfig;
            for (config.mappings[0..i]) |previous| if (std.mem.eql(u8, previous.from, rule.from)) return error.InvalidAnalyzerConfig;
        }
    }
}

pub fn spanAt(source: Output, index: usize) Span {
    return if (source.spans.len != 0) source.spans[index] else .{ .start = @intCast(index), .end = @intCast(index + 1) };
}

pub fn clone(a: Allocator, configs: []const Config) Allocator.Error![]const Config {
    const result = try a.alloc(Config, configs.len);
    var copied: usize = 0;
    errdefer {
        for (result[0..copied]) |config| {
            freeRules(a, config.mappings);
            freeTags(a, config.escaped_tags);
        }
        a.free(result);
    }
    for (configs, result) |config, *target| {
        const rules = try a.alloc(Mapping, config.mappings.len);
        var n: usize = 0;
        errdefer {
            for (rules[0..n]) |rule| {
                a.free(rule.from);
                a.free(rule.to);
            }
            a.free(rules);
        }
        for (config.mappings, rules) |rule, *out| {
            const from = try a.dupe(u8, rule.from);
            errdefer a.free(from);
            out.* = .{ .from = from, .to = try a.dupe(u8, rule.to) };
            n += 1;
        }
        const tags = try a.alloc([]const u8, config.escaped_tags.len);
        var tag_count: usize = 0;
        errdefer {
            for (tags[0..tag_count]) |tag| a.free(tag);
            a.free(tags);
        }
        for (config.escaped_tags, tags) |tag, *out| {
            out.* = try a.dupe(u8, tag);
            tag_count += 1;
        }
        target.* = config;
        target.mappings = rules;
        target.escaped_tags = tags;
        copied += 1;
    }
    return result;
}
pub fn deinit(a: Allocator, configs: []const Config) void {
    for (configs) |config| {
        freeRules(a, config.mappings);
        freeTags(a, config.escaped_tags);
    }
    a.free(configs);
}
fn freeTags(a: Allocator, tags: []const []const u8) void {
    for (tags) |tag| a.free(tag);
    a.free(tags);
}
fn freeRules(a: Allocator, rules: []const Mapping) void {
    for (rules) |rule| {
        a.free(rule.from);
        a.free(rule.to);
    }
    a.free(rules);
}
