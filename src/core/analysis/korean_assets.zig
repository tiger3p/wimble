//! Load ownership for Korean assets; analysis workers never perform filesystem IO.
const std = @import("std");
const analysis = @import("analyzer.zig");
const directory = @import("../index/catalog/directory.zig");
const dictionary = @import("../../vendor/mecab_ko/src/lexicon/dictionary.zig");
const prepared = @import("../../vendor/mecab_ko/src/lexicon/prepared_dictionary.zig");
const characters = @import("../../vendor/mecab_ko/src/lexicon/characters.zig");
const costs = @import("../../vendor/mecab_ko/src/lexicon/costs.zig");
const candidates = @import("../../vendor/mecab_ko/src/analysis/candidates.zig");
const A = std.mem.Allocator;
const Hash = std.crypto.hash.sha2.Sha256;
pub const upstream_commit = "4054c63689195b78ed85d509c2e804288b7f9001";
pub const Role = union(enum) { system, unknown, user: usize };
pub const Images = struct {
    system: []const u8,
    unknown: []const u8,
    characters: []const u8,
    matrix: []const u8,
    users: []const []const u8 = &.{},
    left_space_penalty: []const u8 = "",
};
pub const ImageSource = struct {
    images: Images,
    pub fn userCount(self: ImageSource) usize {
        return self.images.users.len;
    }
    pub fn penalty(self: ImageSource) []const u8 {
        return self.images.left_space_penalty;
    }
    pub fn loadDictionary(self: ImageSource, a: A, role: Role, hash: *Hash) !DictionaryAsset {
        const bytes = switch (role) {
            .system => self.images.system,
            .unknown => self.images.unknown,
            .user => |index| self.images.users[index],
        };
        hashPart(hash, bytes);
        if (!prepared.isPrepared(bytes)) return .{ .allocator = a, .value = try dictionary.Dictionary.init(a, bytes) };
        const owned = try a.dupe(u8, bytes);
        errdefer a.free(owned);
        return .{ .allocator = a, .value = try prepared.initMappedBorrowed(a, owned), .backing = .{ .image = owned } };
    }
    pub fn loadCharacters(self: ImageSource, a: A, hash: *Hash) !characters.Characters {
        hashPart(hash, self.images.characters);
        return characters.Characters.init(a, self.images.characters);
    }
    pub fn loadMatrix(self: ImageSource, a: A, hash: *Hash) !MatrixAsset {
        hashPart(hash, self.images.matrix);
        return .{ .value = try costs.Costs.init(a, self.images.matrix, self.penalty()) };
    }
};
pub const FileSource = struct {
    io: std.Io,
    directory: std.Io.Dir,
    users: []const []const u8,
    max_asset_bytes: usize,
    left_space_penalty: []const u8,
    pub fn userCount(self: FileSource) usize {
        return self.users.len;
    }
    pub fn penalty(self: FileSource) []const u8 {
        return self.left_space_penalty;
    }
    pub fn loadDictionary(self: FileSource, a: A, role: Role, hash: *Hash) !DictionaryAsset {
        const path: []const u8 = switch (role) {
            .system => "sys.dic",
            .unknown => "unk.dic",
            .user => |index| self.users[index],
        };
        const folder = if (role == .user) std.Io.Dir.cwd() else self.directory;
        var mapping = try map(folder, self.io, path, self.max_asset_bytes);
        errdefer mapping.destroy();
        const bytes = mapping.bytes();
        hashPart(hash, bytes);
        const value = if (prepared.isPrepared(bytes)) try prepared.initMappedBorrowed(a, bytes) else try dictionary.Dictionary.initBorrowed(a, bytes);
        return .{ .allocator = a, .value = value, .backing = .{ .mapping = mapping } };
    }
    pub fn read(self: FileSource, a: A, name: []const u8) ![]u8 {
        return self.directory.readFileAlloc(self.io, name, a, .limited(self.max_asset_bytes));
    }
    pub fn loadCharacters(self: FileSource, a: A, hash: *Hash) !characters.Characters {
        const bytes = try self.read(a, "char.bin");
        hashPart(hash, bytes);
        return characters.Characters.initOwned(a, bytes);
    }
    pub fn loadMatrix(self: FileSource, a: A, hash: *Hash) !MatrixAsset {
        var mapping = try map(self.directory, self.io, "matrix.bin", self.max_asset_bytes);
        errdefer mapping.destroy();
        hashPart(hash, mapping.bytes());
        return .{ .value = try costs.Costs.initBorrowed(a, mapping.bytes(), self.penalty()), .mapping = mapping };
    }
};
pub const DictionaryAsset = struct {
    allocator: A,
    value: dictionary.Dictionary,
    backing: union(enum) { none, image: []u8, mapping: directory.MappedFile } = .none,
    pub fn deinit(self: *DictionaryAsset) void {
        self.value.deinit();
        switch (self.backing) {
            .none => {},
            .image => |bytes| self.allocator.free(bytes),
            .mapping => |*mapping| mapping.destroy(),
        }
        self.* = undefined;
    }
};
pub const MatrixAsset = struct {
    value: costs.Costs,
    mapping: ?directory.MappedFile = null,
    pub fn deinit(self: *MatrixAsset) void {
        self.value.deinit();
        if (self.mapping) |*mapping| mapping.destroy();
        self.* = undefined;
    }
};
fn map(folder: std.Io.Dir, io: std.Io, path: []const u8, maximum: usize) !directory.MappedFile {
    const file = try folder.openFile(io, path, .{});
    defer file.close(io);
    const length = try file.length(io);
    if (length > maximum) return error.StreamTooLong;
    if (length == 0) return .{ .io = io, .map = null };
    return .{ .io = io, .map = try file.createMemoryMap(io, .{ .len = @intCast(length), .protection = .{ .read = true, .write = false }, .populate = false }) };
}
pub fn hashPart(hash: *Hash, bytes: []const u8) void {
    var size: [8]u8 = undefined;
    std.mem.writeInt(u64, &size, bytes.len, .little);
    hash.update(&size);
    hash.update(bytes);
}
/// Native dicrc semantics: first matching key, surrounding whitespace removed.
pub fn configValue(config: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, config, '\n');
    while (lines.next()) |line| {
        const equal = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..equal], " \t"), key)) return std.mem.trim(u8, line[equal + 1 ..], " \t\r");
    }
    return "";
}

pub fn OpenOptions(comptime AnalysisOptions: type) type {
    return struct {
        analysis: AnalysisOptions = .{},
        users: []const []const u8 = &.{},
        max_asset_bytes: usize = 512 * 1024 * 1024,
    };
}

pub fn cloneTags(a: A, tags: []const []const u8) ![]const []const u8 {
    const result = try a.alloc([]const u8, tags.len);
    for (result, tags) |*out, tag| out.* = try a.dupe(u8, tag);
    return result;
}

// Multi-term normalization preserves the literal; configured Unicode/case
// filters are applied by the existing analysis chain, never by morphology.
fn normalizeLiteralPreserve(_: []const u8, a: A, input: []const u8) analysis.AnalysisError![]u8 {
    return a.dupe(u8, input);
}

/// Shared refcounted MeCab asset/model lifecycle and content-addressed provider ID
/// generator for both Korean (`mecab-ko`) and Japanese (`mecab-ja`) analyzers.
pub fn ProviderHandle(
    comptime AnalysisOptions: type,
    comptime domain_tag: []const u8,
    comptime id_prefix: []const u8,
    comptime prepareOptionsFn: fn (A, AnalysisOptions) anyerror!AnalysisOptions,
    comptime createStreamFn: fn (*const candidates.Model, *const AnalysisOptions, A, []const u8) analysis.AnalysisError!analysis.TokenStream,
) type {
    return struct {
        const Self = @This();
        pub const OpenOpts = OpenOptions(AnalysisOptions);

        storage: *Storage,

        pub const Storage = struct {
            allocator: A,
            references: std.atomic.Value(usize),
            policy: std.heap.ArenaAllocator,
            id: []const u8,
            options: AnalysisOptions,
            system: DictionaryAsset,
            unknown: DictionaryAsset,
            users: []DictionaryAsset,
            characters: characters.Characters,
            costs: MatrixAsset,
            model: candidates.Model,

            fn retain(ctx: ?*anyopaque) void {
                const self: *Storage = @ptrCast(@alignCast(ctx.?));
                _ = self.references.fetchAdd(1, .monotonic);
            }

            fn release(ctx: ?*anyopaque) void {
                const self: *Storage = @ptrCast(@alignCast(ctx.?));
                const before = self.references.fetchSub(1, .acq_rel);
                std.debug.assert(before > 0);
                if (before != 1) return;
                self.model.deinit();
                for (self.users) |*user| user.deinit();
                self.allocator.free(self.users);
                self.costs.deinit();
                self.characters.deinit();
                self.unknown.deinit();
                self.system.deinit();
                self.policy.deinit();
                self.allocator.destroy(self);
            }

            fn createStream(ctx: ?*anyopaque, arena: A, input: []const u8, _: ?analysis.TokenStream) analysis.AnalysisError!analysis.TokenStream {
                const owner: *const Storage = @ptrCast(@alignCast(ctx.?));
                return createStreamFn(&owner.model, &owner.options, arena, input);
            }
        };

        pub fn init(a: A, images: Images, options: AnalysisOptions) !Self {
            return initialize(a, ImageSource{ .images = images }, options);
        }

        pub fn open(a: A, io: std.Io, path: []const u8, options: OpenOpts) !Self {
            if (options.max_asset_bytes == 0) return error.InvalidAnalyzerConfig;
            const folder = try std.Io.Dir.cwd().openDir(io, path, .{});
            defer folder.close(io);
            var source = FileSource{
                .io = io,
                .directory = folder,
                .users = options.users,
                .max_asset_bytes = options.max_asset_bytes,
                .left_space_penalty = "",
            };
            const config = try source.read(a, "dicrc");
            defer a.free(config);
            if (configValue(config, "unk-feature").len != 0) return error.UnsupportedUnknownFeatureOverride;
            source.left_space_penalty = configValue(config, "left-space-penalty-factor");
            var policy = options.analysis;
            const grouping = configValue(config, "max-grouping-size");
            if (policy.max_grouping_size == 0 and grouping.len != 0) {
                policy.max_grouping_size = std.fmt.parseInt(usize, grouping, 10) catch return error.InvalidAnalyzerConfig;
            }
            return initialize(a, source, policy);
        }

        fn initialize(a: A, source: anytype, options: AnalysisOptions) !Self {
            var hash = Hash.init(.{});
            hash.update(domain_tag);
            hash.update(upstream_commit);
            const self = try a.create(Storage);
            errdefer a.destroy(self);
            self.allocator = a;
            self.references = .init(1);
            self.policy = std.heap.ArenaAllocator.init(a);
            errdefer self.policy.deinit();
            const policy = self.policy.allocator();
            self.options = try prepareOptionsFn(policy, options);
            self.system = try source.loadDictionary(a, .system, &hash);
            errdefer self.system.deinit();
            self.unknown = try source.loadDictionary(a, .unknown, &hash);
            errdefer self.unknown.deinit();
            self.characters = try source.loadCharacters(a, &hash);
            errdefer self.characters.deinit();
            self.costs = try source.loadMatrix(a, &hash);
            errdefer self.costs.deinit();
            hashPart(&hash, source.penalty());
            const user_count = source.userCount();
            self.users = try a.alloc(DictionaryAsset, user_count);
            errdefer a.free(self.users);
            var initialized: usize = 0;
            errdefer for (self.users[0..initialized]) |*user| user.deinit();
            const user_pointers = try policy.alloc(*const dictionary.Dictionary, user_count);
            var encoded_count: [8]u8 = undefined;
            std.mem.writeInt(u64, &encoded_count, user_count, .little);
            hashPart(&hash, &encoded_count);
            for (self.users, user_pointers, 0..) |*user, *pointer, index| {
                user.* = try source.loadDictionary(a, .{ .user = index }, &hash);
                initialized += 1;
                pointer.* = &user.value;
            }
            // All referenced assets have reached their final stable address.
            self.model = try candidates.Model.initWithAssets(a, .{
                .system = &self.system.value,
                .unknown = &self.unknown.value,
                .users = user_pointers,
                .characters = &self.characters,
                .costs = &self.costs.value,
            }, .{ .max_grouping_size = self.options.max_grouping_size });
            errdefer self.model.deinit();
            const encoded = try std.json.Stringify.valueAlloc(policy, self.options, .{});
            hashPart(&hash, encoded);
            const digest = std.fmt.bytesToHex(hash.finalResult(), .lower);
            self.id = try std.fmt.allocPrint(policy, "{s}/{s}", .{ id_prefix, digest });
            return .{ .storage = self };
        }

        pub fn deinit(self: *Self) void {
            Storage.release(self.storage);
            self.* = undefined;
        }

        /// Borrowed descriptor: register it before releasing this handle. The
        /// schema copies identity and retains context; no dictionary/code is persisted.
        pub fn provider(self: *const Self) analysis.Provider {
            return .{
                .spec = .{ .id = self.storage.id, .version = 1 },
                .factory = .{ .ctx = self.storage, .createFn = Storage.createStream },
                .retainFn = Storage.retain,
                .releaseFn = Storage.release,
                .normalizer = .{ .run = normalizeLiteralPreserve },
            };
        }

        pub fn chain(self: *const Self) analysis.Chain {
            return .{ .tokenizer = .external, .external_tokenizer = self.provider().spec };
        }
    };
}
