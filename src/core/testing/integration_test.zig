//! 엔드투엔드 + 오라클 테스트. 실제 파일시스템 인덱스를 만들고 전체 수명주기를 검증한다.

const index_mod = @import("index.zig");
const wimble = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const IndexWriter = wimble.writer.IndexWriter;
const IndexReader = wimble.reader.IndexReader;
const Schema = wimble.schema.Schema;

fn testSchema(gpa: std.mem.Allocator) !Schema {
    var s = Schema.init(gpa);
    errdefer s.deinit();
    _ = try s.addField(.{ .name = "title", .type = .text, .stored = true });
    _ = try s.addField(.{ .name = "body", .type = .text, .stored = true });
    _ = try s.addField(.{ .name = "tag", .type = .string, .stored = true });
    return s;
}

test "e2e: 색인→검색→삭제→머지 전체 수명주기" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const tmp = index_fixture.path();

    var schema = try testSchema(gpa);
    defer schema.deinit();

    {
        var w = try IndexWriter.create(gpa, io, tmp, &schema);
        defer w.deinit();

        // 세그먼트 3개 (커밋 3회)
        var i: usize = 0;
        while (i < 3) : (i += 1) {
            try w.addEncodedDocument(.{ .fields = &.{
                .{ .field_id = 0, .value = "zig 검색엔진 만들기" },
                .{ .field_id = 1, .value = "세그먼트 기반 색인 구조" },
                .{ .field_id = 2, .value = "tech" },
            } });
            try w.addEncodedDocument(.{ .fields = &.{
                .{ .field_id = 0, .value = "메시지 큐" },
                .{ .field_id = 1, .value = "카프카는 로그 기반 큐다" },
                .{ .field_id = 2, .value = "tech" },
            } });
            try w.commit();
        }
    }

    var r = try IndexReader.open(gpa, io, tmp);
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 3), r.numSegments());
    try std.testing.expectEqual(@as(u64, 6), r.numDocs());

    // 단일 용어 검색 (한글 bigram 교차)
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const clauses = [_]wimble.search.Clause{.{ .q = .{ .term = .{ .term = "검색" } } }};
        const query = try wimble.search.Query.fromClauses(&clauses, arena_state.allocator());
        const hits = try r.search(arena_state.allocator(), query, 10);
        try std.testing.expectEqual(@as(usize, 3), hits.len);
        for (hits, 0..) |hit, i| {
            try std.testing.expectEqual(@as(u32, @intCast(i)), hit.segment_ord);
            try std.testing.expectEqual(@as(u32, 0), hit.doc_id);
        }
    }
    // string 필드 정확 일치
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const clauses = [_]wimble.search.Clause{.{ .q = .{ .term = .{ .field = 2, .term = "tech" } } }};
        const query = try wimble.search.Query.fromClauses(&clauses, arena_state.allocator());
        const hits = try r.search(arena_state.allocator(), query, 10);
        try std.testing.expectEqual(@as(usize, 6), hits.len);
        for (hits, 0..) |hit, i| {
            try std.testing.expectEqual(@as(u32, @intCast(i / 2)), hit.segment_ord);
            try std.testing.expectEqual(@as(u32, @intCast(i % 2)), hit.doc_id);
        }
    }
    // must + must_not
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const clauses = [_]wimble.search.Clause{
            .{ .occur = .must, .q = .{ .term = .{ .term = "zig" } } },
            .{ .occur = .must_not, .q = .{ .term = .{ .term = "메시지" } } },
        };
        const query = try wimble.search.Query.fromClauses(&clauses, arena_state.allocator());
        const hits = try r.search(arena_state.allocator(), query, 10);
        try std.testing.expectEqual(@as(usize, 3), hits.len);
        for (hits, 0..) |hit, i| {
            try std.testing.expectEqual(@as(u32, @intCast(i)), hit.segment_ord);
            try std.testing.expectEqual(@as(u32, 0), hit.doc_id);
        }
    }

    // 삭제: 카프카 문서 3개
    {
        var w2 = try IndexWriter.open(gpa, io, tmp);
        defer w2.deinit();
        const n = try w2.deleteTerm("body", "카프카");
        try std.testing.expectEqual(@as(usize, 3), n);
        try w2.commit();
    }
    {
        var r2 = try IndexReader.open(gpa, io, tmp);
        defer r2.deinit();
        try std.testing.expectEqual(@as(u64, 3), r2.numDocs());
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const clauses = [_]wimble.search.Clause{.{ .q = .{ .term = .{ .term = "카프카" } } }};
        const query = try wimble.search.Query.fromClauses(&clauses, arena_state.allocator());
        const hits = try r2.search(arena_state.allocator(), query, 10);
        try std.testing.expectEqual(@as(usize, 0), hits.len);
    }

    // optimize: 3세그먼트(삭제 포함) → 1세그먼트
    {
        var w3 = try IndexWriter.open(gpa, io, tmp);
        defer w3.deinit();
        try w3.optimize();
    }
    {
        var r3 = try IndexReader.open(gpa, io, tmp);
        defer r3.deinit();
        try std.testing.expectEqual(@as(usize, 1), r3.numSegments());
        try std.testing.expectEqual(@as(u64, 3), r3.numDocs());
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const clauses = [_]wimble.search.Clause{.{ .q = .{ .term = .{ .term = "검색" } } }};
        const query = try wimble.search.Query.fromClauses(&clauses, arena_state.allocator());
        const hits = try r3.search(arena_state.allocator(), query, 10);
        try std.testing.expectEqual(@as(usize, 3), hits.len);
        for (hits, 0..) |hit, i| {
            try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
            try std.testing.expectEqual(@as(u32, @intCast(i)), hit.doc_id);
        }
        // 저장 필드 복원
        for (hits) |hit| {
            const fields = try r3.storedFieldsEncoded(arena_state.allocator(), hit);
            try std.testing.expectEqual(@as(usize, 3), fields.len);
            for (fields, [_][]const u8{ "zig 검색엔진 만들기", "세그먼트 기반 색인 구조", "tech" }, 0..) |field, value, fid| {
                try std.testing.expectEqual(@as(u16, @intCast(fid)), field.field_id);
                try std.testing.expectEqualStrings(value, field.value);
            }
        }
    }
}

test "e2e: flushed live count excludes buffered input and follows NRT deletion rollback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "id", .type = .string });
    var w = try IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    try std.testing.expectEqual(@as(u64, 0), w.numFlushedLiveDocs());

    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "first" }} });
    try std.testing.expectEqual(@as(u64, 0), w.numFlushedLiveDocs());
    try w.flushSegment();
    try std.testing.expectEqual(@as(u64, 1), w.numFlushedLiveDocs());
    var committed = try IndexReader.open(gpa, io, path);
    defer committed.deinit();
    try std.testing.expectEqual(@as(u64, 0), committed.numDocs());

    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "second" }} });
    try std.testing.expectEqual(@as(u64, 1), w.numFlushedLiveDocs());
    var nrt = try w.reader();
    defer nrt.deinit();
    try std.testing.expectEqual(@as(u64, 2), w.numFlushedLiveDocs());
    try std.testing.expectEqual(@as(u64, 2), nrt.numDocs());
    try std.testing.expect(!try committed.refresh());
    try std.testing.expectEqual(@as(u64, 0), committed.numDocs());

    try w.commit();
    try std.testing.expectEqual(@as(u64, 2), w.numFlushedLiveDocs());
    try std.testing.expect(try committed.refresh());
    try std.testing.expectEqual(@as(u64, 2), committed.numDocs());

    try std.testing.expectEqual(@as(usize, 1), try w.deleteExactTerm("id", "first"));
    try std.testing.expectEqual(@as(u64, 1), w.numFlushedLiveDocs());
    var deleted_nrt = try w.reader();
    defer deleted_nrt.deinit();
    try std.testing.expectEqual(@as(u64, 1), deleted_nrt.numDocs());
    try std.testing.expectEqual(@as(u64, 2), nrt.numDocs());
    try std.testing.expect(!try committed.refresh());
    try std.testing.expectEqual(@as(u64, 2), committed.numDocs());

    try w.rollback();
    try std.testing.expectEqual(@as(u64, 2), w.numFlushedLiveDocs());
    try std.testing.expectEqual(@as(u64, 1), deleted_nrt.numDocs());
    try std.testing.expectEqual(@as(u64, 2), nrt.numDocs());
    try std.testing.expect(!try committed.refresh());
    try std.testing.expectEqual(@as(u64, 2), committed.numDocs());
}

test "e2e: 자동 tiered 머지 (8개 이상 세그먼트 병합)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const tmp = index_fixture.path();

    var schema = try testSchema(gpa);
    defer schema.deinit();
    var w = try IndexWriter.create(gpa, io, tmp, &schema);
    defer w.deinit();

    var i: usize = 0;
    while (i < 12) : (i += 1) {
        try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 1, .value = "자동 머지 테스트 문서" }} });
        try w.commit();
    }
    // 12 커밋 → 8개 시점에서 8개 병합 → 남는 세그먼트는 5개 이하여야 한다
    try std.testing.expect(w.mn.segments.items.len <= 6);
    try std.testing.expectEqual(@as(u64, 12), w.numFlushedLiveDocs());

    var r = try IndexReader.open(gpa, io, tmp);
    defer r.deinit();
    try std.testing.expectEqual(@as(u64, 12), r.numDocs());
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const clauses = [_]wimble.search.Clause{.{ .q = .{ .term = .{ .term = "머지" } } }};
    const query = try wimble.search.Query.fromClauses(&clauses, arena_state.allocator());
    const hits = try r.search(arena_state.allocator(), query, 20);
    try std.testing.expectEqual(@as(usize, 12), hits.len);
}

test "oracle: 랜덤 문서 무식한 역색인과 결과 일치" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const tmp = index_fixture.path();

    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rand = prng.random();

    // 어휘: 영어 + 한글 bigram 조합
    const vocab = [_][]const u8{ "alpha", "beta", "gamma", "delta", "검색", "색인", "데이터", "큐", "zig", "merge" };
    const ndocs: usize = 120;

    // 랜덤 문서 생성 (오라클과 동일 데이터 사용)
    var docs_words: [ndocs]std.ArrayList([]const u8) = undefined;
    for (&docs_words) |*l| l.* = .empty;
    defer for (&docs_words) |*l| {
        for (l.items) |wd| gpa.free(wd);
        l.deinit(gpa);
    };
    for (&docs_words) |*l| {
        const n = rand.intRangeAtMost(usize, 1, 8);
        var j: usize = 0;
        while (j < n) : (j += 1) {
            const word = vocab[rand.intRangeLessThan(usize, 0, vocab.len)];
            // 오라클 비교는 '단어 포함 여부' 기준 — 문서를 단어의 공백 결합으로 구성하면
            // 토크나이저가 각 단어를 그대로 토큰으로 만든다.
            try l.append(gpa, try gpa.dupe(u8, word));
        }
    }

    // 오라클: 단어 → 문서 집합
    var oracle: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty;
    defer {
        var it = oracle.iterator();
        while (it.next()) |e| {
            e.value_ptr.deinit(gpa);
        }
        oracle.deinit(gpa);
    }
    for (&docs_words, 0..) |*l, di| {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        for (l.items) |word| {
            const gop = try seen.getOrPut(gpa, word);
            if (!gop.found_existing) {
                const og = try oracle.getOrPut(gpa, word);
                if (!og.found_existing) og.value_ptr.* = .empty;
                try og.value_ptr.append(gpa, @intCast(di));
            }
        }
    }

    // 엔진 색인 (문서 = 단어들을 공백으로 결합한 body)
    var schema = Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true }); // 내용 검증용
    var w = try IndexWriter.create(gpa, io, tmp, &schema);
    defer w.deinit();
    // 예산을 줄여 다중 세그먼트 유도. PostingArena+delta-VByte로 메모리 사용량이 크게 줄어
    // 300건이 4 KiB 예산에서 다중 세그먼트로 분리되도록 설정한다.
    w.budget = 2 * 1024;
    for (&docs_words) |*l| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        for (l.items, 0..) |word, wi| {
            if (wi > 0) try body.append(gpa, ' ');
            try body.appendSlice(gpa, word);
        }
        try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = body.items }} });
    }
    try w.commit();
    try std.testing.expect(w.mn.segments.items.len >= 2); // 다중 세그먼트 보장

    var r = try IndexReader.open(gpa, io, tmp);
    defer r.deinit();

    // 모든 어휘 항목에 대해 매치 문서 집합 비교
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (vocab) |word| {
        // 쿼리 용어도 색인과 동일한 default 애널라이저로 분석한다.
        // 어휘의 bigram들이 서로 겹치지 않으므로 OR 매칭 = 단어 포함과 동치.
        var clause_list: std.ArrayList(wimble.search.Clause) = .empty;
        defer clause_list.deinit(arena);
        const toks = try wimble.analysis.tokenizeAll(arena, &wimble.analysis.default_analyzer, word);
        for (toks) |t| {
            try clause_list.append(arena, .{ .q = .{ .term = .{ .term = t.text } } });
        }
        const query = try wimble.search.Query.fromClauses(clause_list.items, arena);
        const hits = try r.search(arena, query, ndocs);
        const expected = oracle.get(word);
        const expect_n: usize = if (expected) |e| e.items.len else 0;
        try std.testing.expectEqual(expect_n, hits.len);

        // 문서 내용 기반 검증 — 머지는 문서를 재배치/재번호링하므로(Lucene과 동일한
        // 합법 동작) 전역 id 순서는 가정할 수 없다. 대신 각 히트의 저장 본문이
        // 실제로 그 단어를 포함하는지 확인한다(단어는 공백 결합이므로 토큰 일치).
        // 정답 개수와 포함 여부만으로는 한 문서를 중복 반환하는 오류를 잡지 못한다.
        for (hits, 0..) |h, hit_index| {
            for (hits[0..hit_index]) |prior| {
                try std.testing.expect(prior.segment_ord != h.segment_ord or prior.doc_id != h.doc_id);
            }
            const fields = try r.storedFieldsEncoded(arena, h);
            try std.testing.expect(fields.len >= 1);
            // 본문은 단어를 공백으로 결합한 것이므로 공백 분할 정확 매치로 확인
            var found = false;
            var wit = std.mem.splitScalar(u8, fields[0].value, ' ');
            while (wit.next()) |bw| {
                if (std.mem.eql(u8, bw, word)) found = true;
            }
            if (!found) {
                std.debug.print("FALSE POSITIVE: word '{s}' not in stored body '{s}'\n", .{ word, fields[0].value });
                return error.TestUnexpectedResult;
            }
        }
        _ = &arena_state;
    }
}

test "e2e: 프레이즈 쿼리" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const tmp = index_fixture.path();

    var schema = Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true });

    var w = try IndexWriter.create(gpa, io, tmp, &schema);
    defer w.deinit();
    // 구문 "한국어 검색" 포함 / 어순 다름 / 단어만 분리 — 3종 문서
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "나는 한국어 검색 엔진을 만든다" }} }); // 매치
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "나는 검색 한국어 엔진을 만든다" }} }); // 어순 역전
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "한국어로 검색 엔진을 만든다" }} }); // 한국어로 (bigram 경계 다름)
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "검색 엔진을 한국어로 만든다" }} }); // 떨어져 있음
    try w.commit();

    var r = try IndexReader.open(gpa, io, tmp);
    defer r.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // "한국어 검색" → 토큰 [한국, 국어, 검색]: doc0만 연속 정합
    {
        const terms = [_][]const u8{ "한국", "국어", "검색" };
        const clauses = [_]wimble.search.Clause{.{ .q = .{ .phrase = .{ .terms = &terms } } }};
        const query = try wimble.search.Query.fromClauses(&clauses, arena);
        const hits = try r.search(arena, query, 10);
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        const fields = try r.storedFieldsEncoded(arena, hits[0]);
        try std.testing.expectEqualStrings("나는 한국어 검색 엔진을 만든다", fields[0].value);
    }
    // 어순 역전은 매치되지 않음 (위에서 이미 검증됨: hits.len == 1)
    // 단일 토큰 프레이즈 = 용어와 동치
    {
        const terms = [_][]const u8{"검색"};
        const clauses = [_]wimble.search.Clause{.{ .q = .{ .phrase = .{ .terms = &terms } } }};
        const query = try wimble.search.Query.fromClauses(&clauses, arena);
        const hits = try r.search(arena, query, 10);
        try std.testing.expectEqual(@as(usize, 4), hits.len);
    }
    // 프레이즈 must_not 조합: "엔진을 만든다" 포함 제외
    // (토큰화: 엔진, 진을, 만든, 든다 — 연속 위치 필요)
    {
        const pterms = [_][]const u8{ "엔진", "진을", "만든", "든다" };
        const clauses = [_]wimble.search.Clause{
            .{ .q = .{ .term = .{ .term = "검색" } } },
            .{ .occur = .must_not, .q = .{ .phrase = .{ .terms = &pterms } } },
        };
        const query = try wimble.search.Query.fromClauses(&clauses, arena);
        const hits = try r.search(arena, query, 10);
        // doc0/1/2는 "엔진을 만든다" 구문 포함 → 제외. doc3는 구문이 깨져 생존.
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        const fields = try r.storedFieldsEncoded(arena, hits[0]);
        try std.testing.expectEqualStrings("검색 엔진을 한국어로 만든다", fields[0].value);
    }
}

test "e2e: 필드별 애널라이저 — 색인/질의 대칭성" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const tmp = index_fixture.path();

    var schema = Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body_bigram", .type = .text, .stored = true, .analyzer = "default" });
    _ = try schema.addField(.{ .name = "body_simple", .type = .text, .stored = true, .analyzer = "simple" });

    var w = try IndexWriter.create(gpa, io, tmp, &schema);
    defer w.deinit();
    try w.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "한국어 검색 엔진" },
        .{ .field_id = 1, .value = "한국어 검색 엔진" },
    } });
    try w.commit();

    var r = try IndexReader.open(gpa, io, tmp);
    defer r.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // default 필드: "한국어" → 한국+국어 bigram으로 조회해야 매치
    {
        const toks = try wimble.analysis.tokenizeAll(arena, &wimble.analysis.default_analyzer, "한국어");
        var clause_list: std.ArrayList(wimble.search.Clause) = .empty;
        defer clause_list.deinit(arena);
        for (toks) |t| {
            try clause_list.append(arena, .{ .q = .{ .term = .{ .field = 0, .term = t.text } } });
        }
        const query = try wimble.search.Query.fromClauses(clause_list.items, arena);
        const hits = try r.search(arena, query, 10);
        try std.testing.expectEqual(@as(usize, 1), hits.len);
    }
    // simple 필드: "한국어" 통째 토큰으로 조회해야만 매치 (bigram으로는 안 됨)
    {
        const toks = try wimble.analysis.tokenizeAll(arena, &wimble.analysis.simple_analyzer, "한국어");
        try std.testing.expectEqual(@as(usize, 1), toks.len); // 통째
        const clauses = [_]wimble.search.Clause{.{ .q = .{ .term = .{ .field = 1, .term = "한국어" } } }};
        const query = try wimble.search.Query.fromClauses(&clauses, arena);
        const hits = try r.search(arena, query, 10);
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        // bigram 토큰 "한국"은 simple 필드에 없음
        const clauses2 = [_]wimble.search.Clause{.{ .q = .{ .term = .{ .field = 1, .term = "한국" } } }};
        const query2 = try wimble.search.Query.fromClauses(&clauses2, arena);
        const hits2 = try r.search(arena, query2, 10);
        try std.testing.expectEqual(@as(usize, 0), hits2.len);
    }
    // 프레이즈는 default 필드에서만 성립 (simple 필드는 위치 체인 없이 통째 토큰)
    {
        const pterms = [_][]const u8{ "한국", "국어", "검색" };
        const clauses = [_]wimble.search.Clause{.{ .q = .{ .phrase = .{ .field = 0, .terms = &pterms } } }};
        const query = try wimble.search.Query.fromClauses(&clauses, arena);
        const hits = try r.search(arena, query, 10);
        try std.testing.expectEqual(@as(usize, 1), hits.len);
    }
}

test "e2e: fast fields — 필터/정렬/머지 불변" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const tmp = index_fixture.path();

    var schema = Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "title", .type = .text, .stored = true });
    _ = try schema.addField(.{ .name = "price", .type = .u64, .stored = true });

    {
        var w = try IndexWriter.create(gpa, io, tmp, &schema);
        defer w.deinit();
        // 3세그먼트 × 가격 다양
        var seg_i: usize = 0;
        while (seg_i < 3) : (seg_i += 1) {
            var d: usize = 0;
            while (d < 10) : (d += 1) {
                var price_buf: [24]u8 = undefined;
                const price = (seg_i * 10 + d) * 100; // 0..2900
                const ps = std.fmt.bufPrint(&price_buf, "{d}", .{price}) catch unreachable;
                try w.addEncodedDocument(.{ .fields = &.{
                    .{ .field_id = 0, .value = "가격 테스트 문서" },
                    .{ .field_id = 1, .value = ps },
                } });
            }
            try w.commit();
        }
    }

    var r = try IndexReader.open(gpa, io, tmp);
    defer r.deinit();
    try std.testing.expectEqual(@as(u64, 30), r.numDocs());

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const clauses = [_]wimble.search.Clause{.{ .q = .{ .term = .{ .term = "가격" } } }};
    const base_query = try wimble.search.Query.fromClauses(&clauses, arena);

    // 정렬 오름차순: 문서 전역 id = 세그먼트 순서 기준 (price = 전역 id × 100)
    {
        const hits = try r.searchSorted(arena, base_query, .{ .field = 1, .desc = false }, 5);
        try std.testing.expectEqual(@as(usize, 5), hits.len);
        for (hits, [_][]const u8{ "0", "100", "200", "300", "400" }) |hit, price| {
            const fields = try r.storedFieldsEncoded(arena, hit);
            try std.testing.expectEqualStrings(price, fields[1].value);
        }
    }
    // 정렬 내림차순
    {
        const hits = try r.searchSorted(arena, base_query, .{ .field = 1, .desc = true }, 3);
        try std.testing.expectEqual(@as(usize, 3), hits.len);
        for (hits, [_][]const u8{ "2900", "2800", "2700" }) |hit, price| {
            const fields = try r.storedFieldsEncoded(arena, hit);
            try std.testing.expectEqualStrings(price, fields[1].value);
        }
    }
    // range 필터: 500~900 → 5문서
    {
        const nodes = try arena.alloc(wimble.search.Node, 2);
        nodes[0] = base_query.root;
        nodes[1] = .{ .range = .{ .field = 1, .min = 500, .max = 900 } };
        const fq = wimble.search.Query{ .root = .{ .boolean = .{ .musts = nodes } } };
        const hits = try r.search(arena, fq, 10);
        try std.testing.expectEqual(@as(usize, 5), hits.len);
        var seen = @as([5]bool, @splat(false));
        for (hits) |hit| {
            const fields = try r.storedFieldsEncoded(arena, hit);
            const price = try std.fmt.parseInt(u64, fields[1].value, 10);
            try std.testing.expect(price >= 500 and price <= 900 and price % 100 == 0);
            const ordinal: usize = @intCast((price - 500) / 100);
            try std.testing.expect(!seen[ordinal]);
            seen[ordinal] = true;
        }
    }

    // 머지 후에도 컬럼 유지 (불변 검증)
    {
        var w2 = try IndexWriter.open(gpa, io, tmp);
        defer w2.deinit();
        try w2.optimize();
    }
    {
        var r2 = try IndexReader.open(gpa, io, tmp);
        defer r2.deinit();
        try std.testing.expectEqual(@as(usize, 1), r2.numSegments());
        try std.testing.expectEqual(@as(u64, 30), r2.numDocs());
        var arena2_state = std.heap.ArenaAllocator.init(gpa);
        defer arena2_state.deinit();
        const hits = try r2.searchSorted(arena2_state.allocator(), base_query, .{ .field = 1, .desc = true }, 1);
        const first = try r2.storedFieldsEncoded(arena2_state.allocator(), hits[0]);
        try std.testing.expectEqualStrings("2900", first[1].value);
    }
}

test "회귀: 다중 블록 포스팅에서 field=null 불리언 교집합" {
    // DisjunctionScorer.advance가 target 이상을 반환하는지 — 128文档 블록을
    // 넘기는 df에서 field=null must 절 결합이 매치를 놓치지 않는지 검증.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const tmp = index_fixture.path();

    var schema = Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "title", .type = .text, .stored = false });
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = false });
    var w = try IndexWriter.create(gpa, io, tmp, &schema);
    defer w.deinit();
    // 300문서 (블록 2개 이상). doc마다 "the" + 짝수 문서에만 "rare" 포함
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        const body = if (i % 2 == 0) "the common rare" else "the common";
        try w.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = "the" },
            .{ .field_id = 1, .value = body },
        } });
    }
    try w.commit();

    var r = try IndexReader.open(gpa, io, tmp);
    defer r.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clause_list: std.ArrayList(wimble.search.Clause) = .empty;
    try clause_list.append(arena, .{ .occur = .must, .q = .{ .term = .{ .term = "the" } } });
    try clause_list.append(arena, .{ .occur = .must, .q = .{ .term = .{ .term = "rare" } } });
    const query = try wimble.search.Query.fromClauses(clause_list.items, arena);
    const hits = try r.search(arena, query, 200);
    try std.testing.expectEqual(@as(usize, 150), hits.len);
    try std.testing.expectEqual(@as(usize, 1), r.segments.len);
    var seen = @as([300]bool, @splat(false));
    for (hits) |hit| {
        try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
        try std.testing.expect(hit.doc_id < seen.len and hit.doc_id % 2 == 0);
        try std.testing.expect(!seen[hit.doc_id]);
        seen[hit.doc_id] = true;
    }
}

test "회귀: 블록 최대점수 스킵이 top-K 정확성을 유지" {
    // 다중 블록(>128 문서)에서 조기종료 스킵이 켜진 top-10과 전체 순회 top-10이 일치하는지.
    // top_k=400으로 전체를 뽑아 상위 10과 비교한다 (동점은 문서 id순).
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const tmp = index_fixture.path();

    var schema = Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = false });
    var w = try IndexWriter.create(gpa, io, tmp, &schema);
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const rand = prng.random();
    const vocab = [_][]const u8{ "alpha", "beta", "gamma", "delta", "the", "of", "and", "rare", "unique", "zig" };
    const query_terms = [_][]const u8{ "the", "alpha", "rare", "unique" };
    var expected_counts = @as([query_terms.len]usize, @splat(0));
    var buf: [256]u8 = undefined;
    var i: usize = 0;
    while (i < 400) : (i += 1) { // 4개 블록
        var len: usize = 0;
        const nw = rand.intRangeAtMost(usize, 5, 30);
        for (0..nw) |_| {
            if (len > 0) {
                buf[len] = ' ';
                len += 1;
            }
            const word = vocab[rand.intRangeLessThan(usize, 0, vocab.len)];
            @memcpy(buf[len .. len + word.len], word);
            len += word.len;
        }
        for (query_terms, &expected_counts) |term, *expected_count| {
            var words = std.mem.splitScalar(u8, buf[0..len], ' ');
            while (words.next()) |word| if (std.mem.eql(u8, word, term)) {
                expected_count.* += 1;
                break;
            };
        }
        try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = buf[0..len] }} });
    }
    try w.commit();

    var r = try IndexReader.open(gpa, io, tmp);
    defer r.deinit();
    for (query_terms, expected_counts) |term, expected_count| {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const clauses = [_]wimble.search.Clause{.{ .q = .{ .term = .{ .term = term } } }};
        const query = try wimble.search.Query.fromClauses(&clauses, arena);
        const top10 = try r.search(arena, query, 10);
        const all = try r.search(arena, query, 400);
        try std.testing.expectEqual(expected_count, all.len);
        try std.testing.expectEqual(@min(@as(usize, 10), expected_count), top10.len);
        for (top10, all[0..top10.len]) |actual, expected| {
            try std.testing.expectEqual(expected.segment_ord, actual.segment_ord);
            try std.testing.expectEqual(expected.doc_id, actual.doc_id);
            try std.testing.expectApproxEqAbs(expected.score, actual.score, 0.000001);
        }
    }
}
