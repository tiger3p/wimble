//! Pure-Zig Chinese Jieba morphological analyzer (DAG + Dynamic Programming +
//! 4-state B/M/E/S HMM Viterbi OOV segmenter) (`ZS-272` / `[LANG-1]`, 0 C deps).
//!
//! Exposes the standard External Tokenizer `analysis.Provider` contract:
//! - Immutable atomic-refcounted `Handle` with content-addressed `spec.id` (`jieba-zh/<sha256>`).
//! - Built-in core Chinese lexicon (`initDefault`) AND full `dict.txt` loader (`initFromDict`/`open`).
//! - `.accurate` (exact non-overlapping DAG + HMM) and `.search` (primary + dictionary sub-words).
//! - Exact UTF-8 byte offsets, Lucene position-gap preservation for stop words, and OOM safety.
const std = @import("std");
const analysis = @import("analyzer.zig");
const A = std.mem.Allocator;

pub const max_dict_bytes: usize = 64 * 1024 * 1024;
pub const max_word_bytes: usize = 256;

pub const Mode = enum {
    /// Standard Jieba DAG + HMM exact non-overlapping segmentation.
    accurate,
    /// Search-index mode: emits full word plus dictionary-verified 2- and 3-char sub-words
    /// stacked at `increment = 0, position_length = 1` (compatible with Core's default linear
    /// `index_graph.mode == .reject`; sub-words match term/boolean queries while contiguous
    /// `slop = 0` phrase queries across sub-words inside a single compound do not).
    search,
};

pub const default_stop_words = [_][]const u8{
    "的", "了", "在", "是", "我", "有", "和", "就", "不", "人", "都", "一",
    "上", "也", "很", "到", "说", "要", "去", "你", "会", "着", "没有", "看",
    "好", "自己", "这", "那", "与", "及", "对", "为", "以", "之",
};

pub const Options = struct {
    mode: Mode = .accurate,
    use_hmm: bool = true,
    use_default_stop_words: bool = false,
    stop_words: []const []const u8 = &.{},
};

/// Embedded compact core Chinese lexicon (`<word> <freq>` in standard Jieba `dict.txt` format)
/// so `Handle.initDefault` works out of the box with zero external files.
pub const default_dict_txt: []const u8 =
    \\中华人民共和国 120000
    \\中华 60000
    \\华人 45000
    \\人民 95000
    \\共和 40000
    \\共和国 70000
    \\中国 250000
    \\北京 180000
    \\北京大学 85000
    \\清华大学 85000
    \\清华 60000
    \\大学 150000
    \\上海 170000
    \\上海市 80000
    \\北京市 80000
    \\深圳 120000
    \\杭州 110000
    \\搜索引擎 95000
    \\搜索 140000
    \\引擎 85000
    \\自然语言处理 75000
    \\自然语言 65000
    \\自然 90000
    \\语言 110000
    \\处理 120000
    \\人工智能 130000
    \\人工 70000
    \\智能 110000
    \\机器学习 90000
    \\机器 80000
    \\学习 150000
    \\深度学习 85000
    \\深度 75000
    \\数据库 115000
    \\数据 210000
    \\分布式 95000
    \\分布 60000
    \\系统 180000
    \\计算机 95000
    \\计算 110000
    \\算法 110000
    \\索引 85000
    \\查询 115000
    \\分词 65000
    \\向量 75000
    \\检索 80000
    \\集群 85000
    \\节点 90000
    \\分片 70000
    \\一致性 75000
    \\高性能 80000
    \\性能 120000
    \\内存 95000
    \\磁盘 80000
    \\网络 140000
    \\协议 95000
    \\安全 130000
    \\加密 70000
    \\插件 75000
    \\扩展 85000
    \\模型 110000
    \\排序 80000
    \\优化 110000
    \\架构 90000
    \\设计 120000
    \\实现 130000
    \\开发 140000
    \\工程 100000
    \\工程师 85000
    \\研究 130000
    \\科学 120000
    \\技术 170000
    \\信息 160000
    \\服务 160000
    \\平台 140000
    \\用户 150000
    \\产品 150000
    \\公司 180000
    \\科技 140000
    \\世界 160000
    \\历史 110000
    \\文化 120000
    \\经济 140000
    \\社会 150000
    \\发展 160000
    \\工作 160000
    \\生活 150000
    \\时间 170000
    \\问题 170000
    \\方法 130000
    \\结果 120000
    \\分析 130000
    \\测试 110000
    \\支持 130000
    \\医疗 95000
    \\医院 105000
    \\患者 95000
    \\治疗 100000
    \\药物 85000
    \\法律 110000
    \\合同 95000
    \\法院 95000
    \\专利 90000
    \\发明 80000
    \\我们 220000
    \\他们 160000
    \\一个 200000
    \\可以 190000
    \\进行 150000
    \\通过 150000
    \\使用 140000
    \\提供 130000
    \\需要 140000
    \\应该 110000
    \\已经 130000
    \\非常 120000
    \\重要 120000
    \\主要 110000
    \\不同 110000
    \\同时 110000
    \\因为 110000
    \\所以 110000
    \\但是 120000
    \\如果 120000
    \\或者 100000
    \\以及 110000
    \\关于 100000
    \\今天 100000
    \\明天 80000
    \\现在 120000
    \\这里 100000
    \\那里 80000
    \\天气 85000
    \\喜欢 95000
    \\吃饭 75000
    \\餐厅 75000
    \\火车 80000
    \\飞机 80000
    \\手机 110000
    \\电脑 95000
    \\软件 105000
    \\硬件 85000
    \\代码 95000
    \\程序 100000
    \\文件 110000
    \\目录 75000
    \\日志 75000
    \\监控 80000
    \\指标 85000
    \\延迟 75000
    \\吞吐 65000
    \\吞吐量 70000
    \\并发 75000
    \\多线程 65000
    \\快照 65000
    \\恢复 85000
    \\备份 75000
;

pub const Handle = struct {
    storage: *Storage,

    pub fn initDefault(a: A, options: Options) !Handle {
        return initFromDict(a, default_dict_txt, options);
    }

    pub fn initFromDict(a: A, dict_txt: []const u8, options: Options) !Handle {
        if (dict_txt.len == 0 or dict_txt.len > max_dict_bytes) return error.InvalidAnalyzerConfig;
        if (!std.unicode.utf8ValidateSlice(dict_txt)) return error.InvalidUtf8;
        for (options.stop_words) |sw| {
            if (sw.len == 0 or !std.unicode.utf8ValidateSlice(sw)) return error.InvalidAnalyzerConfig;
        }

        const self = try a.create(Storage);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .references = .init(1),
            .arena = std.heap.ArenaAllocator.init(a),
            .id = "",
            .options = options,
            .total_freq = 0,
            .log_total = 0.0,
        };
        errdefer self.arena.deinit();

        const aa = self.arena.allocator();
        const owned_dict = try aa.dupe(u8, dict_txt);

        // Parse standard Jieba dict.txt lines (`<word> <freq> [pos]`) into prefix map.
        var line_it = std.mem.splitScalar(u8, owned_dict, '\n');
        while (line_it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var parts = std.mem.tokenizeAny(u8, line, " \t");
            const word = parts.next() orelse continue;
            if (word.len > max_word_bytes) return error.InvalidAnalyzerConfig;
            const freq_str = parts.next() orelse "1";
            const freq = std.fmt.parseInt(u64, freq_str, 10) catch return error.InvalidAnalyzerConfig;
            if (freq == 0) return error.InvalidAnalyzerConfig;

            const gop = try self.prefix_freq.getOrPut(aa, word);
            if (!gop.found_existing or gop.value_ptr.* == 0) {
                gop.value_ptr.* = freq;
                self.total_freq = std.math.add(u64, self.total_freq, freq) catch return error.InvalidAnalyzerConfig;
            } else if (freq > gop.value_ptr.*) {
                self.total_freq = std.math.add(u64, self.total_freq, freq - gop.value_ptr.*) catch return error.InvalidAnalyzerConfig;
                gop.value_ptr.* = freq;
            }

            // Populate every proper UTF-8 prefix with 0 (if not already a word) for O(1) DAG pruning.
            var pos: usize = 0;
            while (pos < word.len) {
                const clen = std.unicode.utf8ByteSequenceLength(word[pos]) catch return error.InvalidUtf8;
                if (pos + clen >= word.len) break;
                pos += clen;
                const pref = word[0..pos];
                const pgop = try self.prefix_freq.getOrPut(aa, pref);
                if (!pgop.found_existing) pgop.value_ptr.* = 0;
            }
        }
        if (self.total_freq == 0) return error.InvalidAnalyzerConfig;
        self.log_total = @log(@as(f64, @floatFromInt(self.total_freq)));

        // Copy stop-words into immutable set.
        if (options.use_default_stop_words) {
            for (default_stop_words) |sw| try self.stop_set.put(aa, sw, {});
        }
        const owned_stops = try aa.alloc([]const u8, options.stop_words.len);
        for (options.stop_words, owned_stops) |sw, *dst| {
            const copy = try aa.dupe(u8, sw);
            dst.* = copy;
            try self.stop_set.put(aa, copy, {});
        }
        self.options.stop_words = owned_stops;

        // Deterministic content-addressed provider ID (`jieba-zh/<sha256>`).
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("wimble-jieba-zh-provider-v1");
        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, dict_txt.len, .little);
        hash.update(&len_buf);
        hash.update(dict_txt);
        const encoded = try std.json.Stringify.valueAlloc(aa, self.options, .{});
        std.mem.writeInt(u64, &len_buf, encoded.len, .little);
        hash.update(&len_buf);
        hash.update(encoded);
        const digest = std.fmt.bytesToHex(hash.finalResult(), .lower);
        self.id = try std.fmt.allocPrint(aa, "jieba-zh/{s}", .{digest});

        return .{ .storage = self };
    }

    pub fn open(a: A, io: std.Io, dict_path: []const u8, options: Options) !Handle {
        if (dict_path.len == 0) return error.InvalidAnalyzerConfig;
        const file = try std.Io.Dir.cwd().openFile(io, dict_path, .{});
        defer file.close(io);
        const len = std.math.cast(usize, try file.length(io)) orelse return error.InvalidAnalyzerConfig;
        if (len == 0 or len > max_dict_bytes) return error.InvalidAnalyzerConfig;
        const bytes = try a.alloc(u8, len);
        defer a.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != len or try file.length(io) != len) {
            return error.InvalidAnalyzerConfig;
        }
        return initFromDict(a, bytes, options);
    }

    pub fn deinit(self: *Handle) void {
        Storage.release(self.storage);
        self.* = undefined;
    }

    pub fn provider(self: *const Handle) analysis.Provider {
        return .{
            .spec = .{ .id = self.storage.id, .version = 1 },
            .factory = .{ .ctx = self.storage, .createFn = Stream.create },
            .retainFn = Storage.retain,
            .releaseFn = Storage.release,
            .normalizer = .{ .run = normalize },
        };
    }

    pub fn chain(self: *const Handle) analysis.Chain {
        return .{ .tokenizer = .external, .external_tokenizer = self.provider().spec };
    }
};

const Storage = struct {
    allocator: A,
    references: std.atomic.Value(usize),
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    options: Options,
    prefix_freq: std.StringHashMapUnmanaged(u64) = .empty,
    stop_set: std.StringHashMapUnmanaged(void) = .empty,
    total_freq: u64,
    log_total: f64,

    fn retain(ctx: ?*anyopaque) void {
        const self: *Storage = @ptrCast(@alignCast(ctx.?));
        _ = self.references.fetchAdd(1, .monotonic);
    }

    fn release(ctx: ?*anyopaque) void {
        const self: *Storage = @ptrCast(@alignCast(ctx.?));
        const before = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(before > 0);
        if (before != 1) return;
        const a = self.allocator;
        self.arena.deinit();
        a.destroy(self);
    }
};

fn normalize(_: []const u8, a: A, input: []const u8) analysis.AnalysisError![]u8 {
    return a.dupe(u8, input);
}

fn isHan(cp: u21) bool {
    return (cp >= 0x4E00 and cp <= 0x9FFF) or
        (cp >= 0x3400 and cp <= 0x4DBF) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0x20000 and cp <= 0x2CEAF) or // CJK Unified Ideographs Extensions B–F
        (cp >= 0x2F800 and cp <= 0x2FA1F); // CJK Compatibility Ideographs Supplement
}

fn isNonHanWord(cp: u21) bool {
    return (cp >= 'a' and cp <= 'z') or
        (cp >= 'A' and cp <= 'Z') or
        (cp >= '0' and cp <= '9') or
        cp == '_' or cp == '+' or cp == '#' or
        (cp >= 0x00C0 and cp <= 0x024F and cp != 0x00D7 and cp != 0x00F7) or // Latin-1/Extended letters
        (cp >= 0x0370 and cp <= 0x04FF) or // Greek & Cyrillic
        (cp >= 0x3040 and cp <= 0x30FF) or // Hiragana & Katakana
        (cp >= 0xAC00 and cp <= 0xD7AF) or // Hangul Syllables
        (cp >= 0xFF10 and cp <= 0xFF19) or // Fullwidth digits
        (cp >= 0xFF21 and cp <= 0xFF3A) or // Fullwidth uppercase Latin
        (cp >= 0xFF41 and cp <= 0xFF5A); // Fullwidth lowercase Latin
}

// ===========================================================================
// 4-State HMM Viterbi (B=0, M=1, E=2, S=3) for OOV Chinese Segmentation
// ===========================================================================

const State = enum(u2) { B = 0, M = 1, E = 2, S = 3 };
const neg_inf: f64 = -3.14e100;

/// Exact Jieba initial state log-probabilities (only B or S can start a word).
const p_start = [4]f64{
    -0.26268660809250016, // B
    neg_inf, // M
    neg_inf, // E
    -1.4652633398537678, // S
};

/// Exact Jieba state transition log-probabilities (`p_trans[from][to]`).
const p_trans = [4][4]f64{
    // From B -> {E, M}
    .{ neg_inf, -0.916290731874155, -0.510825623765990, neg_inf },
    // From M -> {E, M}
    .{ neg_inf, -0.8085250474669937, -0.5897149736854513, neg_inf },
    // From E -> {B, S}
    .{ -0.5897149736854513, neg_inf, neg_inf, -0.8085250474669937 },
    // From S -> {B, S}
    .{ -0.7211965654669841, neg_inf, neg_inf, -0.6658631448798212 },
};

/// Emission log-probability lookup for high-frequency Chinese function/affix morphemes
/// with smooth neutral fallback favoring 2-char OOV compounds over unigram fragmentation.
fn hmmEmit(state: State, cp: u21) f64 {
    // High-frequency standalone function characters strongly prefer S (singleton).
    const strong_single = switch (cp) {
        0x7684, // 的
        0x4E86, // 了
        0x5728, // 在
        0x662F, // 是
        0x548C, // 和
        0x4E5F, // 也
        0x90FD, // 都
        0x5C31, // 就
        0x4E0E, // 与
        0x53CA, // 及
        0x4E4B, // 之
        0x628A, // 把
        0x88AB, // 被
        0x8BA9, // 让
        0x7ED9, // 给
        0x5417, // 吗
        0x5462, // 呢
        0x5427, // 吧
        0x554A, // 啊
        => true,
        else => false,
    };
    if (strong_single) {
        return switch (state) {
            .S => -1.5,
            .B => -6.5,
            .M => -7.5,
            .E => -6.0,
        };
    }
    // Common Chinese word-initial prefixes (小, 老, 第, 超, 新, 大, 非, 反, 多, 总, 副, 高, 低, 微).
    const strong_begin = switch (cp) {
        0x5C0F, 0x8001, 0x7B2C, 0x8D85, 0x65B0, 0x5927, 0x975E, 0x53CD, 0x591A, 0x603B, 0x526F, 0x9AD8, 0x4F4E, 0x5FAE => true,
        else => false,
    };
    if (strong_begin) {
        return switch (state) {
            .B => -2.5,
            .S => -4.8,
            .M => -5.5,
            .E => -5.2,
        };
    }
    // Common Chinese word-final suffixes (者, 化, 性, 度, 率, 器, 员, 家, 学, 院, 市, 省, 国, 们, 子, 儿, 机, 网, 库).
    const strong_end = switch (cp) {
        0x8005, 0x5316, 0x6027, 0x5EA6, 0x7387, 0x5668, 0x5458, 0x5BB6, 0x5B66, 0x9662, 0x5E02, 0x7701, 0x56FD, 0x4EEC, 0x5B50, 0x513F, 0x673A, 0x7F51, 0x5E93 => true,
        else => false,
    };
    if (strong_end) {
        return switch (state) {
            .E => -2.4,
            .S => -4.8,
            .M => -5.2,
            .B => -5.6,
        };
    }
    // Neutral OOV Han character: slightly prefers B/E compound pairing over S fragmentation.
    return switch (state) {
        .B => -4.2,
        .E => -4.2,
        .M => -5.0,
        .S => -4.6,
    };
}

const Emitted = struct {
    text: []const u8,
    increment: u32,
    start: u32,
    end: u32,
};

const Stream = struct {
    terms: []const Emitted,
    ending: analysis.EndState,
    cursor: usize = 0,

    fn create(ctx: ?*anyopaque, arena: A, input: []const u8, _: ?analysis.TokenStream) analysis.AnalysisError!analysis.TokenStream {
        const owner: *const Storage = @ptrCast(@alignCast(ctx.?));
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        if (input.len > std.math.maxInt(u32)) return error.NormalizationTooLarge;

        var list: std.ArrayList(Emitted) = .empty;
        var gap: u32 = 0;

        var i: usize = 0;
        while (i < input.len) {
            const clen = std.unicode.utf8ByteSequenceLength(input[i]) catch return error.InvalidUtf8;
            if (i + clen > input.len) return error.InvalidUtf8;
            const cp = std.unicode.utf8Decode(input[i .. i + clen]) catch return error.InvalidUtf8;

            if (isHan(cp)) {
                const run_start = i;
                var cp_offsets: std.ArrayList(usize) = .empty;
                var cps: std.ArrayList(u21) = .empty;
                while (i < input.len) {
                    const l = std.unicode.utf8ByteSequenceLength(input[i]) catch return error.InvalidUtf8;
                    if (i + l > input.len) return error.InvalidUtf8;
                    const c = std.unicode.utf8Decode(input[i .. i + l]) catch return error.InvalidUtf8;
                    if (!isHan(c)) break;
                    try cp_offsets.append(arena, i);
                    try cps.append(arena, c);
                    i += l;
                }
                try cp_offsets.append(arena, i);
                try segmentHanRun(owner, arena, input, cp_offsets.items, cps.items, &list, &gap);
                _ = run_start;
            } else if (isNonHanWord(cp)) {
                const start = i;
                i += clen;
                while (i < input.len) {
                    const l = std.unicode.utf8ByteSequenceLength(input[i]) catch return error.InvalidUtf8;
                    if (i + l > input.len) return error.InvalidUtf8;
                    const c = std.unicode.utf8Decode(input[i .. i + l]) catch return error.InvalidUtf8;
                    if (!isNonHanWord(c)) break;
                    i += l;
                }
                try emitToken(owner, arena, input[start..i], start, i, false, &list, &gap);
            } else {
                // Whitespace or punctuation separator.
                i += clen;
            }
        }

        var max_bytes: usize = 0;
        for (list.items) |item| max_bytes = @max(max_bytes, item.text.len);

        const self = try arena.create(Stream);
        self.* = .{
            .terms = list.items,
            .ending = .{ .offset = @intCast(input.len), .increment = gap },
        };
        return .{
            .ctx = self,
            .nextFn = next,
            .endFn = end,
            .final_offset = @intCast(input.len),
            .max_token_bytes = max_bytes,
        };
    }

    fn emitToken(
        owner: *const Storage,
        arena: A,
        word: []const u8,
        start: usize,
        end_off: usize,
        is_sub: bool,
        list: *std.ArrayList(Emitted),
        gap: *u32,
    ) analysis.AnalysisError!void {
        if (word.len == 0) return;
        if (!is_sub and owner.stop_set.contains(word)) {
            gap.* = std.math.add(u32, gap.*, 1) catch return error.TooManyPositions;
            return;
        }
        const inc: u32 = if (is_sub) 0 else blk: {
            const v = std.math.add(u32, 1, gap.*) catch return error.TooManyPositions;
            gap.* = 0;
            break :blk v;
        };
        try list.append(arena, .{
            .text = word,
            .increment = inc,
            .start = @intCast(start),
            .end = @intCast(end_off),
        });
    }

    fn emitWordWithSearchSubwords(
        owner: *const Storage,
        arena: A,
        input: []const u8,
        cp_offsets: []const usize,
        c_start: usize,
        c_end: usize,
        list: *std.ArrayList(Emitted),
        gap: *u32,
    ) analysis.AnalysisError!void {
        const b_start = cp_offsets[c_start];
        const b_end = cp_offsets[c_end];
        const word = input[b_start..b_end];
        const was_stopped = owner.stop_set.contains(word);
        try emitToken(owner, arena, word, b_start, b_end, false, list, gap);

        if (owner.options.mode == .search and !was_stopped) {
            const clen = c_end - c_start;
            if (clen > 2) {
                for (c_start..c_end - 1) |k| {
                    const sb = cp_offsets[k];
                    const eb = cp_offsets[k + 2];
                    const sub = input[sb..eb];
                    if (owner.prefix_freq.get(sub)) |f| if (f > 0 and !owner.stop_set.contains(sub)) {
                        try emitToken(owner, arena, sub, sb, eb, true, list, gap);
                    };
                }
            }
            if (clen > 3) {
                for (c_start..c_end - 2) |k| {
                    const sb = cp_offsets[k];
                    const eb = cp_offsets[k + 3];
                    const sub = input[sb..eb];
                    if (owner.prefix_freq.get(sub)) |f| if (f > 0 and !owner.stop_set.contains(sub)) {
                        try emitToken(owner, arena, sub, sb, eb, true, list, gap);
                    };
                }
            }
        }
    }

    fn segmentHanRun(
        owner: *const Storage,
        arena: A,
        input: []const u8,
        cp_offsets: []const usize,
        cps: []const u21,
        list: *std.ArrayList(Emitted),
        gap: *u32,
    ) analysis.AnalysisError!void {
        const n = cps.len;
        if (n == 0) return;

        // 1. Reverse DP over prefix-pruned DAG.
        const route_prob = try arena.alloc(f64, n + 1);
        const route_next = try arena.alloc(usize, n + 1);
        route_prob[n] = 0.0;
        route_next[n] = n;

        var idx: usize = n;
        while (idx > 0) {
            idx -= 1;
            var best_prob: f64 = -std.math.inf(f64);
            var best_end: usize = idx + 1;

            var j: usize = idx;
            while (j < n) : (j += 1) {
                const sub = input[cp_offsets[idx]..cp_offsets[j + 1]];
                if (owner.prefix_freq.get(sub)) |freq| {
                    if (freq > 0) {
                        const cand = @log(@as(f64, @floatFromInt(freq))) - owner.log_total + route_prob[j + 1];
                        if (cand > best_prob) {
                            best_prob = cand;
                            best_end = j + 1;
                        }
                    }
                } else {
                    // Single-character fallback when first char isn't in prefix map.
                    if (j == idx) {
                        best_prob = -owner.log_total + route_prob[idx + 1];
                        best_end = idx + 1;
                    }
                    break;
                }
            }
            // If first char was only a 0-freq prefix (not itself a standalone word), keep single-char edge.
            if (!std.math.isFinite(best_prob)) {
                best_prob = -owner.log_total + route_prob[idx + 1];
                best_end = idx + 1;
            }
            route_prob[idx] = best_prob;
            route_next[idx] = best_end;
        }

        // 2. Walk optimal DP path; batch consecutive single-char OOV tokens through HMM Viterbi.
        var cur: usize = 0;
        var buf_start: usize = 0;
        var buf_len: usize = 0;
        while (cur < n) {
            const nxt = route_next[cur];
            if (nxt - cur == 1) {
                if (buf_len == 0) buf_start = cur;
                buf_len += 1;
            } else {
                if (buf_len != 0) {
                    try flushOovBuffer(owner, arena, input, cp_offsets, cps, buf_start, buf_start + buf_len, list, gap);
                    buf_len = 0;
                }
                try emitWordWithSearchSubwords(owner, arena, input, cp_offsets, cur, nxt, list, gap);
            }
            cur = nxt;
        }
        if (buf_len != 0) {
            try flushOovBuffer(owner, arena, input, cp_offsets, cps, buf_start, buf_start + buf_len, list, gap);
        }
    }

    fn flushOovBuffer(
        owner: *const Storage,
        arena: A,
        input: []const u8,
        cp_offsets: []const usize,
        cps: []const u21,
        start_c: usize,
        end_c: usize,
        list: *std.ArrayList(Emitted),
        gap: *u32,
    ) analysis.AnalysisError!void {
        const m = end_c - start_c;
        if (m == 1 or !owner.options.use_hmm) {
            for (start_c..end_c) |k| {
                try emitToken(owner, arena, input[cp_offsets[k]..cp_offsets[k + 1]], cp_offsets[k], cp_offsets[k + 1], false, list, gap);
            }
            return;
        }

        // If the entire buffer happens to exist as a single dictionary word, emit directly.
        if (owner.prefix_freq.get(input[cp_offsets[start_c]..cp_offsets[end_c]])) |f| if (f > 0) {
            try emitWordWithSearchSubwords(owner, arena, input, cp_offsets, start_c, end_c, list, gap);
            return;
        };

        // 4-state B/M/E/S Viterbi decoding over `cps[start_c..end_c]`.
        const back = try arena.alloc([4]u2, m);
        var prev_prob: [4]f64 = undefined;
        for (0..4) |s| {
            prev_prob[s] = p_start[s] + hmmEmit(@enumFromInt(s), cps[start_c]);
            back[0][s] = @intCast(s);
        }
        for (1..m) |t| {
            var cur_prob: [4]f64 = undefined;
            for (0..4) |s| {
                const em = hmmEmit(@enumFromInt(s), cps[start_c + t]);
                var best_p: f64 = neg_inf;
                var best_prev: u2 = 0;
                for (0..4) |ps| {
                    const tr = p_trans[ps][s];
                    if (tr <= neg_inf / 2.0) continue;
                    const cand = prev_prob[ps] + tr + em;
                    if (cand > best_p) {
                        best_p = cand;
                        best_prev = @intCast(ps);
                    }
                }
                cur_prob[s] = best_p;
                back[t][s] = best_prev;
            }
            prev_prob = cur_prob;
        }

        // Backtrack from best terminal state in {E, S}.
        const states = try arena.alloc(State, m);
        var cur_s: u2 = if (prev_prob[@intFromEnum(State.E)] >= prev_prob[@intFromEnum(State.S)])
            @intFromEnum(State.E)
        else
            @intFromEnum(State.S);
        var t: usize = m;
        while (t > 0) {
            t -= 1;
            states[t] = @enumFromInt(cur_s);
            cur_s = back[t][cur_s];
        }

        var w_start: usize = 0;
        var in_word = false;
        for (states, 0..) |st, k| {
            switch (st) {
                .B => {
                    if (in_word) {
                        try emitToken(owner, arena, input[cp_offsets[start_c + w_start]..cp_offsets[start_c + k]], cp_offsets[start_c + w_start], cp_offsets[start_c + k], false, list, gap);
                    }
                    w_start = k;
                    in_word = true;
                },
                .M => {
                    if (!in_word) {
                        w_start = k;
                        in_word = true;
                    }
                },
                .E => {
                    const ws = if (in_word) w_start else k;
                    try emitToken(owner, arena, input[cp_offsets[start_c + ws]..cp_offsets[start_c + k + 1]], cp_offsets[start_c + ws], cp_offsets[start_c + k + 1], false, list, gap);
                    in_word = false;
                },
                .S => {
                    if (in_word) {
                        try emitToken(owner, arena, input[cp_offsets[start_c + w_start]..cp_offsets[start_c + k]], cp_offsets[start_c + w_start], cp_offsets[start_c + k], false, list, gap);
                        in_word = false;
                    }
                    try emitToken(owner, arena, input[cp_offsets[start_c + k]..cp_offsets[start_c + k + 1]], cp_offsets[start_c + k], cp_offsets[start_c + k + 1], false, list, gap);
                },
            }
        }
        if (in_word) {
            try emitToken(owner, arena, input[cp_offsets[start_c + w_start]..cp_offsets[end_c]], cp_offsets[start_c + w_start], cp_offsets[end_c], false, list, gap);
        }
    }

    fn next(ctx: *anyopaque, stream: *analysis.TokenStream) bool {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        if (self.cursor == self.terms.len) return false;
        const item = self.terms[self.cursor];
        self.cursor += 1;
        stream.token = .{
            .text = item.text,
            .increment = item.increment,
            .position_length = 1,
            .start = item.start,
            .end = item.end,
            .exact_byte_offsets = true,
        };
        return true;
    }

    fn end(ctx: *anyopaque) analysis.StreamEndError!analysis.EndState {
        const self: *const Stream = @ptrCast(@alignCast(ctx));
        return self.ending;
    }
};

test "LANG-1 Chinese Jieba DAG + HMM accurate/search segmentation, stop-word gaps, offsets, highlighting, and OOM safety" {
    const a = std.testing.allocator;
    const allocations = @import("../testing/allocations.zig");
    const test_index = @import("../testing/index.zig");
    const zs = @import("../root.zig");

    var handle = try Handle.initDefault(a, .{ .mode = .accurate, .use_hmm = true, .use_default_stop_words = true });
    defer handle.deinit();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    // 1. DAG + Stop-word gap + mixed ASCII + HMM OOV:
    //    "北京大学的高性能Zig搜索引擎" -> "北京大学"(inc=1), ["的" stop -> gap+1], "高性能"(inc=2), "Zig"(inc=1), "搜索引擎"(inc=1)
    const text = "北京大学的高性能Zig搜索引擎";
    var st = try handle.provider().factory.create(arena.allocator(), text, null);
    const expected = [_]struct { t: []const u8, inc: u32 }{
        .{ .t = "北京大学", .inc = 1 },
        .{ .t = "高性能", .inc = 2 },
        .{ .t = "Zig", .inc = 1 },
        .{ .t = "搜索引擎", .inc = 1 },
    };
    for (expected) |ex| {
        try std.testing.expect(st.next());
        try std.testing.expectEqualStrings(ex.t, st.token.text);
        try std.testing.expectEqual(ex.inc, st.token.increment);
        try std.testing.expectEqualStrings(ex.t, text[st.token.start..st.token.end]);
        try std.testing.expect(st.token.exact_byte_offsets);
    }
    try std.testing.expect(!st.next());
    try std.testing.expectEqual(@as(u32, @intCast(text.len)), (try st.end()).offset);

    // 2. HMM OOV grouping: "小明来了" ("小明" is NOT in default_dict_txt -> B+E -> "小明", "来" -> "来", "了" stop -> EndState.increment=1!)
    var hmm_st = try handle.provider().factory.create(arena.allocator(), "小明来了", null);
    try std.testing.expect(hmm_st.next());
    try std.testing.expectEqualStrings("小明", hmm_st.token.text);
    try std.testing.expect(hmm_st.next());
    try std.testing.expectEqualStrings("来", hmm_st.token.text);
    try std.testing.expect(!hmm_st.next());
    try std.testing.expectEqual(@as(u32, 1), (try hmm_st.end()).increment);

    // 3. Search mode emits primary compound + dictionary sub-words ("中华人民共和国" -> "中华", "华人", "人民", "共和", "共和国")!
    var search_handle = try Handle.initDefault(a, .{ .mode = .search });
    defer search_handle.deinit();
    var s_st = try search_handle.provider().factory.create(arena.allocator(), "中华人民共和国", null);
    var saw_full = false;
    var saw_zhonghua = false;
    var saw_renmin = false;
    var saw_gongheguo = false;
    while (s_st.next()) {
        if (std.mem.eql(u8, s_st.token.text, "中华人民共和国")) {
            saw_full = true;
            try std.testing.expectEqual(@as(u32, 1), s_st.token.increment);
        } else {
            try std.testing.expectEqual(@as(u32, 0), s_st.token.increment);
        }
        if (std.mem.eql(u8, s_st.token.text, "中华")) saw_zhonghua = true;
        if (std.mem.eql(u8, s_st.token.text, "人民")) saw_renmin = true;
        if (std.mem.eql(u8, s_st.token.text, "共和国")) saw_gongheguo = true;
    }
    try std.testing.expect(saw_full and saw_zhonghua and saw_renmin and saw_gongheguo);

    // 4. Full IndexWriter + IndexReader + Highlighting E2E behind ProviderGuard!
    var loc = try test_index.Index.init();
    defer loc.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try schema.registerProvider(search_handle.provider());
    try schema.registerAnalyzer(.{ .name = "zh", .chain = search_handle.chain() });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "zh", .offsets = true });
    var writer = try zs.IndexWriter.create(a, std.testing.io, loc.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "中华人民共和国搜索引擎" }} });
    try writer.commit();

    var reader = try zs.IndexReader.openWithProviders(a, std.testing.io, loc.path(), &.{search_handle.provider()});
    defer reader.deinit();
    const q = try zs.query_parser.parse(arena.allocator(), &reader.schema, "body:共和国");
    try std.testing.expectEqual(@as(u64, 1), try reader.count(arena.allocator(), q));
    var hl = try reader.highlight(a, q, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer hl.deinit();
    try std.testing.expectEqualStrings("共和国", "中华人民共和国搜索引擎"[hl.ranges[0].start..hl.ranges[0].end]);

    // 4b. Non-BMP CJK Ext B, accented Latin, and fullwidth alphanumerics MUST NOT be silently dropped!
    {
        const mixed = "café Müller ２０２６ ＡＩ \u{20000}";
        var mst = try handle.provider().factory.create(arena.allocator(), mixed, null);
        try std.testing.expect(mst.max_token_bytes < mixed.len);
        const want = [_][]const u8{ "café", "Müller", "２０２６", "ＡＩ", "\u{20000}" };
        for (want) |w| {
            try std.testing.expect(mst.next());
            try std.testing.expectEqualStrings(w, mst.token.text);
        }
        try std.testing.expect(!mst.next());
        _ = try mst.end();
    }

    // 5. OOM safety sweep!
    const Trial = struct {
        fn run(alloc: A) !void {
            var h = try Handle.initFromDict(alloc, "搜索 100\n引擎 100\n搜索引擎 200\n", .{ .mode = .search });
            defer h.deinit();
            var sc = std.heap.ArenaAllocator.init(alloc);
            defer sc.deinit();
            var st2 = try h.provider().factory.create(sc.allocator(), "小明搜索引擎", null);
            while (st2.next()) {}
            _ = try st2.end();
        }
    };
    try allocations.checkAllFailures(a, Trial.run, .{});
}
