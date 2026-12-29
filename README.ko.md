<p align="left">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/wimble/wimble-logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/brand/wimble/wimble-logo-light.svg">
    <img alt="Wimble" src="assets/brand/wimble/wimble-logo-light.svg" height="44">
  </picture>
</p>

[English](README.md) | **한국어**

**Wimble**은 C 의존성 없이 순수 Zig로 작성한 임베디드 전문·컬럼·벡터 검색 커널입니다.

---

## 왜 만들었는가

분산 검색·관계 엔진(**Burnish**)을 만들면서, 바이트 포맷부터 메모리 할당·취소 제어·스냅샷 수명까지 밑바닥을 직접 통제할 수 있는 단일 샤드 검색 커널이 필요했습니다.

- Zig 바이너리에 검색 기능을 넣으려고 JVM을 띄우거나 C/C++ 빌드 체인을 끌고 오고 싶지 않았습니다.
- 모든 할당(`std.mem.Allocator`), 모든 I/O(`std.Io`), 불변 스냅샷 수명을 호출자가 명시적으로 쥐고 제어할 수 있어야 했습니다.
- 기존 검색 라이브러리에 바깥에서 억지로 붙이기 까다로운 기능들(분산 전역 BM25 통계 주입, 전문·벡터·관계 멤버십 필터가 공유하는 단일 라이브 문서 집합, 본문 재토큰화나 HNSW 재구축 없는 컬럼 COW 업데이트)을 처음부터 커널 안에 넣고 싶었습니다.
- 한국어와 CJK 형태소 분석을 나중에 대충 붙이는 게 아니라 처음부터 제대로 다루고 싶었습니다.

그렇게 만든 단일 샤드 커널을 MIT 라이선스로 따로 떼어낸 저장소가 Wimble입니다. 가벼운 Zig 앱에 임베디드 검색으로 바로 붙여서 써도 되고, 별도 검색 서버의 코어로 써도 됩니다.

---

## 설계 초점

Wimble은 의도적으로 단일 샤드 라이브러리로 범위를 좁히고, 색인과 검색 자체에 집중합니다.

- **100% 순수 Zig, C 의존성 0**: 기본 패키지는 `libc`, OpenSSL, 외부 네이티브 라이브러리 없이 `zig fetch`만으로 바로 빌드됩니다.
- **전문 검색과 랭킹**: Block-Max WAND/BMW 가지치기, BM25 및 커스텀 스코어러, Phrase/Slop/Interval/Span/Prefix/Fuzzy/Regex 쿼리, 쿼리 파서, 스니펫 하이라이팅, 자동완성(Suggest), GBDT 리랭킹을 제공합니다.
- **타입 컬럼 & COW 부분 업데이트**: 정수·실수·불리언·날짜·바이너리·IP·공간(BKD 트리)·JSON 경로 컬럼을 지원합니다. 텍스트가 바뀌지 않은 컬럼 수정은 `ValueImage` / `PreparedRow` COW 오버레이를 통해 본문 재색인 없이 반영할 수 있습니다.
- **Dense · Sparse · 하이브리드 벡터**: Exact Scan, HNSW(FP32 / scalar8 / binary 양자화), Multi-Dense, Sparse WAND, RRF/가중 결합을 같은 스냅샷 안에서 처리합니다.
- **집계(Aggregation)**: Terms, Stats, Range, Histogram, Date Histogram(IANA 타임존 지원), t-digest Percentiles, HyperLogLog Cardinality, Top Hits, Composite, Pipeline 집계를 지원합니다.
- **한국어 및 다국어 분석**: 표준 유니코드 토크나이저, Snowball 어간 추출, 동의어, 순수 Zig 내장 한국어(`mecab-ko-zig`)·일본어·중국어 분석기를 기본 제공하며, 필요하면 **옵션으로 `bmo-ko` 형태소 분석기(`-Dbmo_ko=true`)**를 바로 켜거나 [`include/wimble_tokenizer_plugin.h`](include/wimble_tokenizer_plugin.h) C ABI로 원하는 분석기를 붙일 수 있습니다.

---

## 현재 한계 (`v0.1.0`)

아직 `0.1.0`입니다. 쓰기 전에 아래 한계를 미리 알고 선택하시는 편이 좋습니다.

- **포맷과 API 변경 가능성**: `v1.0.0` 전까지는 온디스크 세그먼트 포맷이나 공개 Zig API가 바뀔 수 있습니다. 버전 간 온디스크 무중단 호환은 아직 보장하지 않습니다.
- **단일 샤드 전용(의도된 경계)**: Raft 합의, 복제, 샤딩 라우팅, HTTP 서버는 Wimble의 책임이 아닙니다. 분산 실행 계층이 필요하면 Burnish 같은 상위 엔진에서 조합합니다.
- **Zig 버전 고정**: 현재 **Zig `0.17.1`**([`mise.toml`](mise.toml)) 기준으로 테스트합니다.
- **초대규모 디스크 I/O 구간**: 850개 이상의 단위·계약 테스트와 실제 위키/벡터 코퍼스 실측을 통과했지만, 수억 건 규모로 RAM을 크게 넘기는 디스크 바운드 실전 운영 경험은 앞으로 더 쌓아야 합니다.
- **`bmo-ko` 옵션 사용 시 주의**: 기본 `wimble` 모듈은 순수 Zig(C 의존성 0)이지만, `-Dbmo_ko=true`를 켜면 [`tiger3p/bmo-ko`](https://github.com/tiger3p/bmo-ko)를 lazy 의존성으로 받아 프리빌드 `libbmo` 공유 라이브러리를 링크합니다(`libc`는 이 옵션을 켤 때만 필요합니다).

---

## 시작하기

### 1. 프로젝트에 Wimble 추가하기

**Zig `0.17.1`**이 필요합니다.

```sh
zig fetch --save git+https://github.com/tiger3p/wimble#v0.1.0
```

`build.zig`에 모듈을 연결합니다:

```zig
const wimble = b.dependency("wimble", .{
    .target = target,
    .optimize = optimize,
}).module("wimble");

exe.root_module.addImport("wimble", wimble);
```

### 2. 첫 인덱스 만들고 검색해 보기

```zig
const std = @import("std");
const wimble = @import("wimble");

pub fn main() !void {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const path = "/tmp/wimble-quickstart";
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, path) catch {};

    var schema = wimble.Schema.init(gpa);
    defer schema.deinit();
    const title = try schema.addField(.{ .name = "title", .type = .text, .stored = true });
    const body = try schema.addField(.{ .name = "body", .type = .text, .stored = true });

    // 문서 색인 및 커밋
    {
        var writer = try wimble.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = title, .value = "Wimble Kernel" },
            .{ .field_id = body, .value = "Pure Zig full-text and vector search engine" },
        } });
        try writer.commit();
    }

    // 불변 리더를 열어 검색
    var reader = try wimble.IndexReader.open(gpa, io, path);
    defer reader.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const query = try wimble.query_parser.parse(arena_state.allocator(), &reader.schema, "zig");
    const hits = try reader.search(arena_state.allocator(), query, 10);
    std.debug.print("matched {d} doc(s)\n", .{hits.len});
}
```

이 저장소에서 바로 실행해 볼 수도 있습니다:

```sh
cd examples/quickstart && zig build run
```

---

## 한국어 형태소 분석기(`bmo-ko`) 선택해서 쓰기

복합명사 분해·구어체/오타 복원·사용자 사전을 지원하는 [`bmo-ko`](https://github.com/tiger3p/bmo-ko)를 쓰고 싶다면 `.bmo_ko = true` 옵션만 켜면 됩니다. (이 옵션을 켜지 않으면 `bmo-ko`는 다운로드조차 되지 않습니다.)

```zig
// build.zig
const wimble_dep = b.dependency("wimble", .{
    .target = target,
    .optimize = optimize,
    .bmo_ko = true,
});
exe.root_module.addImport("wimble", wimble_dep.module("wimble"));
exe.root_module.addImport("wimble_bmo_ko", wimble_dep.module("wimble_bmo_ko"));
```

코드에서는 4가지 프리셋(`bmo-ko`, `bmo-ko-colloquial`, `bmo-ko-full`, `bmo-ko-raw`)을 한 번에 등록해 바로 쓸 수 있습니다:

```zig
const wimble = @import("wimble");
const bmo_ko = @import("wimble_bmo_ko");

var ko = try bmo_ko.Engine.init(.{}); // 사용자 사전이 있으면 .{ .user_dict_path = "user.tsv" }
defer ko.deinit();

var schema = wimble.Schema.init(gpa);
defer schema.deinit();
try ko.registerAll(&schema);

// 복합명사 그래프 평탄화(index_graph = .flatten)까지 기본 세팅된 헬퍼
const body = try schema.addField(bmo_ko.textField("body", .search));

// ... 문서 색인 및 커밋 ...

// 기존 인덱스를 다시 열 때는 providers를 함께 넘겨줍니다
const providers = ko.providers();
var reader = try wimble.IndexReader.openWithProviders(gpa, io, path, &providers);
defer reader.deinit();
```

외부 서버(Burnish 등)에서 동적 로딩할 수 있는 C ABI v1 플러그인(`libwimble_bmo_ko` + `libbmo`)으로 빌드할 수도 있습니다:

```sh
zig build bmo-ko-plugin -Dbmo_ko=true
zig build test-bmo-ko -Dbmo_ko=true
```

외부 공유 라이브러리 없이 **끝까지 순수 Zig**로만 쓰고 싶다면, 내장된 `wimble.analysis.korean`(`mecab-ko-zig` 기반)을 선택해 MeCab-ko 사전 디렉토리만 지정해 쓰시면 됩니다.

---

## `wimble` vs `wimble_kernel` 모듈 차이

`build.zig`는 용도에 따라 두 개의 모듈을 내보냅니다.

- **`wimble`** ([`src/lib.zig`](src/lib.zig)): 일반적인 임베디드 검색용 공개 API (`Schema`, `IndexWriter`, `IndexReader`, `Snapshot`, `query_parser`, `vector`, `highlight`, `suggest`). 대부분 여기서 시작하시면 됩니다.
- **`wimble_kernel`** ([`src/kernel.zig`](src/kernel.zig)): Wimble 위에 분산 검색 서버나 커스텀 엔진을 올릴 때 래퍼 비용 없이 `NativeBase`, `TrackedWriter`, `ValueImage`, `PreparedRow`, `PreparedCorpus`, `Frame`, 집계 트리, 체크포인트·컴팩션 프리미티브를 직접 조합하기 위한 저수준 모듈입니다.

---

## 로컬 빌드와 테스트

```sh
# 헤더 및 라이선스 고지 설치 (zig-out/)
zig build

# 순수 Zig 코어·계약·MeCab-ko·예제 전체 테스트 실행
zig build test --summary all

# 특정 테스트만 빠르게 필터링 실행
zig build test -Dtest-filter="bm25"

# 옵션 bmo-ko 한국어 통합 테스트 실행
zig build test-bmo-ko -Dbmo_ko=true
```

---

## 라이선스

**MIT License** — 전문은 [`LICENSE`](LICENSE)를 참고하세요.  
벤더링된 `mecab-ko-zig`, 옵션 `bmo-ko`, 테스트용 유니코드 데이터 등 서드파티 고지는 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)에 정리되어 있습니다.
