//! 세그먼트 식별자와 메타데이터.

const delta_mod = @import("../../values/delta.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const segment_id_len = 16; // hex 16자

pub const SegmentId = [segment_id_len]u8;

pub fn newSegmentId(io: std.Io) SegmentId {
    var raw: [8]u8 = undefined;
    std.Io.random(io, &raw);
    var id: SegmentId = undefined;
    const hex = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        id[i * 2] = hex[b >> 4];
        id[i * 2 + 1] = hex[b & 0xf];
    }
    return id;
}

/// 세그먼트 상태 (커밋된 메타 + 런타임 삭제 상태).
pub const SegmentMeta = struct {
    id: SegmentId,
    /// 기록된 문서 수 (doc id는 0..num_docs-1 밀집)
    num_docs: u32,
    /// 삭제된 문서 수
    deleted: u32 = 0,
    /// 삭제 비트맵 세대. 0 = 삭제 없음. 파일명: <segid>.del.<gen>
    /// 세대를 매니페스트가 참조하므로 삭제 커밋도 원자적이 된다.
    del_gen: u32 = 0,
    /// Identifies deletion branches when rollback/reopen reuses a generation.
    /// Zero is retained for existing manifests until the next deletion.
    del_stamp: u64 = 0,
    column_view_stamp: u64 = 0,
    column_views: []const delta_mod.Ref = &.{},
    /// Fields whose docvalues may differ from the original stored representation.
    updated_fields: []const u16 = &.{},
    has_vector_graph: bool = false,
    has_offsets: bool = false,
    has_string_values: bool = false,
    has_numeric_lists: bool = false,
    /// 필드별 총 토큰 수 (BM25 avgdl용), field_id 인덱스
    total_tokens: []u64,
    doc_counts: []u32,

    pub fn idSlice(self: *const SegmentMeta) []const u8 {
        return &self.id;
    }

    pub fn ledgerExt(self: *const SegmentMeta, buffer: []u8) ![]const u8 {
        if (self.column_view_stamp != 0) return std.fmt.bufPrint(buffer, "check.{d}.cv.{x}", .{ self.del_gen, self.column_view_stamp });
        return std.fmt.bufPrint(buffer, "check.{d}", .{self.del_gen});
    }
    pub fn columnUpdated(self: *const SegmentMeta, field: u16) bool {
        return std.mem.indexOfScalar(u16, self.updated_fields, field) != null;
    }

    pub fn liveDocs(self: *const SegmentMeta) u32 {
        return self.num_docs - self.deleted;
    }

    pub fn deinit(self: *SegmentMeta, gpa: Allocator) void {
        gpa.free(self.column_views);
        gpa.free(self.updated_fields);
        gpa.free(self.total_tokens);
        gpa.free(self.doc_counts);
    }

    pub fn clone(self: SegmentMeta, gpa: Allocator) !SegmentMeta {
        var result = self;
        result.column_views = try gpa.dupe(delta_mod.Ref, self.column_views);
        errdefer gpa.free(result.column_views);
        result.updated_fields = try gpa.dupe(u16, self.updated_fields);
        errdefer gpa.free(result.updated_fields);
        result.total_tokens = try gpa.dupe(u64, self.total_tokens);
        errdefer gpa.free(result.total_tokens);
        result.doc_counts = try gpa.dupe(u32, self.doc_counts);
        return result;
    }

    /// Clone only segment metadata across an allocator boundary. The returned
    /// list owns every element; callers deinit elements before the list or move
    /// the complete list to its new owner. Failure retains no partial copies.
    pub fn cloneList(gpa: Allocator, source: []const SegmentMeta) !std.ArrayList(SegmentMeta) {
        var result: std.ArrayList(SegmentMeta) = .empty;
        errdefer {
            for (result.items) |*meta| meta.deinit(gpa);
            result.deinit(gpa);
        }
        try result.ensureTotalCapacity(gpa, source.len);
        for (source) |meta| result.appendAssumeCapacity(try meta.clone(gpa));
        return result;
    }
};

test "segment id hex format" {
    const id = newSegmentId(std.testing.io);
    for (id) |c| {
        try std.testing.expect(std.ascii.isHex(c));
    }
}
