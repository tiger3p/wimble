<p align="left">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/wimble/wimble-logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/brand/wimble/wimble-logo-light.svg">
    <img alt="Wimble" src="assets/brand/wimble/wimble-logo-light.svg" height="44">
  </picture>
</p>

[![CI](https://github.com/tiger3p/wimble/actions/workflows/ci.yml/badge.svg)](https://github.com/tiger3p/wimble/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/zig-0.17.1-f7a41d.svg)](mise.toml)

[English](README.md) | **한국어**

**Wimble**은 C 의존성 없이 순수 Zig로 작성한 임베디드 전문·컬럼·벡터 검색 라이브러리입니다.

Elasticsearch 같은 독립 서버가 아니라 Lucene이나 Tantivy에 가까운 **단일 샤드 검색 라이브러리**입니다. Zig 애플리케이션에 직접 내장해서 쓰거나, Burnish 같은 분산 검색 서버의 샤드 커널로 조합해 씁니다.

---

## 왜 만들었는가

분산 검색·관계 엔진(**Burnish**)을 만들면서, 바이트 포맷부터 메모리 할당·취소 제어·스냅샷 수명까지 밑바닥을 직접 통제할 수 있는 단일 샤드 검색 코어가 필요했습니다.

- Zig 바이너리에 검색 기능을 넣으려고 JVM을 띄우거나 C/C++ 빌드 체인을 끌고 오고 싶지 않았습니다.
- 모든 할당(`std.mem.Allocator`), 모든 I/O(`std.Io`), 불변 스냅샷 수명을 호출자가 명시적으로 쥐고 제어할 수 있어야 했습니다.
- 기존 검색 라이브러리에 바깥에서 억지로 붙이기 까다로운 기능들(분산 전역 BM25 통계 주입, 전문·벡터·외부 멤버십 필터가 공유하는 단일 라이브 문서 집합, 본문 재토큰화나 HNSW 재구축 없는 `ValueImage` / `PreparedRow` 컬럼 COW 업데이트)을 처음부터 커널 안에 넣고 싶었습니다.
- 공백 분리 위주의 영어 중심 구조에 언어별 분석기를 덧대는 대신, 여러 언어의 형태소 분석기와 토크나이저를 깔끔하게 갈아 끼울 수 있는 다국어 분석 파이프라인이 필요했습니다.

그렇게 만든 단일 샤드 커널을 MIT 라이선스로 따로 떼어낸 저장소가 Wimble입니다.

---

## 지원 범위

| 영역 | 지원 기능 |
| --- | --- |
| **필드 타입** | `text`, `string` (keyword), `u64`, `i64`, `f64`, `f32`, `boolean`, `date`, `binary`, `ip`, `point` / `i64_point` / `u64_point`, `geo_point`, `geo_shape`, `json`, `vector` (Dense / Sparse / Multi-Dense) |
| **쿼리·랭킹** | Boolean(`AND`/`OR`/`NOT`), Phrase & Slop, Interval & Span, Prefix, Fuzzy, Regex DFA, 숫자·날짜·IP·공간 범위, JSON 경로 쿼리, Block-Max WAND/BMW 가지치기, BM25 및 커스텀 스코어러, 하이라이팅, 자동완성(Suggest), GBDT 리랭킹 |
| **벡터·하이브리드** | Exact Scan, HNSW(FP32 / scalar8 / binary 양자화), Multi-Dense, Sparse WAND, RRF 및 가중 결합 하이브리드 검색 |
| **컬럼·부분 갱신** | Fast DocValues, 선택적 `filter_index`, 다중 필드 정렬, 키셋 페이지네이션, 본문 재색인 없는 COW `ValueImage` / `PreparedRow` 컬럼 업데이트 |
| **집계(Aggregation)** | Terms, Numeric Stats, Ranges, Histogram, Date Histogram(IANA 타임존), t-digest Percentiles, HyperLogLog Cardinality, Top Hits, Composite, Pipeline |
| **다국어 분석** | 조합 가능한 `CharFilter → Tokenizer → TokenFilter` 파이프라인, 유니코드 토크나이징, Snowball 어간 추출, 동의어, n-gram/edge-n-gram, 내장 CJK 분석, 버전 관리되는 외부 `Provider` API, C ABI v1 플러그인 헤더, 옵션 `bmo-ko` 통합 |

내부 세그먼트 구조와 실행 흐름은 [`ARCHITECTURE.md`](ARCHITECTURE.md)에 정리되어 있습니다.

---

## 현재 한계 (`v0.1.0`)

아직 `0.1.0`입니다. 쓰기 전에 아래 사항을 미리 확인하는 편이 좋습니다.

- **포맷과 API 변경 가능성**: `v1.0.0` 전까지는 온디스크 세그먼트 포맷이나 공개 Zig API가 바뀔 수 있습니다.
- **단일 샤드 전용**: Raft 합의, 복제, 샤딩 라우팅, HTTP 서버는 의도적으로 범위 밖에 둡니다.
- **Zig 버전**: 현재 **Zig `0.17.1`**([`mise.toml`](mise.toml))을 기준으로 테스트합니다.
- **초대규모 디스크 I/O 구간**: 850개 이상의 단위·계약 테스트와 실제 위키/벡터 코퍼스 실측을 통과했지만, 수억 건 규모로 RAM을 크게 넘기는 디스크 바운드 실전 운영 경험은 앞으로 더 쌓아야 합니다.
- **`bmo-ko` 옵션 사용 시**: 기본 `wimble` 패키지는 100% 순수 Zig(C 의존성 0)입니다. `-Dbmo_ko=true`를 켤 때만 [`tiger3p/bmo-ko`](https://github.com/tiger3p/bmo-ko)를 lazy 의존성으로 받아 프리빌드 `libbmo` 공유 라이브러리를 링크합니다(`libc`도 이때만 필요).

---

## 시작하기

### 1. 프로젝트에 추가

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

### 2. 색인과 검색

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

    {
        var writer = try wimble.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = title, .value = "Wimble Kernel" },
            .{ .field_id = body, .value = "Pure Zig full-text and vector search engine" },
        } });
        try writer.commit();
    }

    var reader = try wimble.IndexReader.open(gpa, io, path);
    defer reader.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const query = try wimble.query_parser.parse(arena_state.allocator(), &reader.schema, "zig");
    const hits = try reader.search(arena_state.allocator(), query, 10);
    std.debug.print("matched {d} doc(s)\n", .{hits.len});
}
```

---

## 실행 가능한 예제

모든 예제는 CI에서 매 커밋마다 컴파일·실행을 검증합니다.

| 예제 | 다루는 내용 | 실행 명령 |
| --- | --- | --- |
| [`examples/quickstart`](examples/quickstart/main.zig) | 최소 인덱스 생성·커밋·전문 검색 | `zig build run-example` (또는 `cd examples/quickstart && zig build run`) |
| [`examples/vector_hybrid`](examples/vector_hybrid/main.zig) | Dense HNSW k-NN 및 BM25 + 벡터 RRF 하이브리드 검색 | `zig build run-example-vector-hybrid` |
| [`examples/filters_and_aggs`](examples/filters_and_aggs/main.zig) | 숫자 범위 필터, 내림차순 정렬, Terms·Stats 집계 | `zig build run-example-filters-and-aggs` |
| [`examples/korean_bmo_ko`](examples/korean_bmo_ko/main.zig) | 옵션 `bmo-ko` 한국어 형태소 분석 및 복합명사 검색 | `zig build run-example-korean-bmo-ko -Dbmo_ko=true` |

---

## 다국어 분석기와 `bmo-ko` 선택 사용

Wimble은 앞으로 다양한 언어별 분석기를 추가·교체할 수 있도록 두 가지 경로를 제공합니다.

1. **기본 내장 순수 Zig 분석기**: 유니코드 토크나이저, Snowball 어간 추출, 동의어, 문자/토큰 필터 및 내장 CJK 분석기.
2. **외부 프로바이더 & 플러그인**: Zig에서 `Schema.registerProvider`로 커스텀 분석기를 등록하거나, C ABI v1 규격([`docs/tokenizer-plugins.md`](docs/tokenizer-plugins.md))으로 동적 플러그인을 붙일 수 있습니다. 한국어 문맥 기반 형태소 분석기 [`bmo-ko`](https://github.com/tiger3p/bmo-ko)는 공식 옵션 통합으로 바로 켤 수 있습니다:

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

```zig
var ko = try bmo_ko.Engine.init(.{}); // 사용자 사전이 있으면 .{ .user_dict_path = "user.tsv" }
defer ko.deinit();

try ko.registerAll(&schema); // bmo-ko, bmo-ko-colloquial, bmo-ko-full, bmo-ko-raw
const body = try schema.addField(bmo_ko.textField("body", .search));

// 기존 인덱스를 다시 열 때는 providers를 함께 넘깁니다
const providers = ko.providers();
var reader = try wimble.IndexReader.openWithProviders(gpa, io, path, &providers);
```

외부 서버에서 동적 로딩할 C ABI v1 플러그인(`libwimble_bmo_ko` + `libbmo`)으로 빌드할 수도 있습니다:

```sh
zig build bmo-ko-plugin -Dbmo_ko=true
zig build test-bmo-ko -Dbmo_ko=true
```

---

## 문서

- [`ARCHITECTURE.md`](ARCHITECTURE.md) — 세그먼트 파일 레이아웃, COW 컬럼 오버레이, 쿼리·벡터 실행 흐름, 디렉토리 구조
- [`docs/query-syntax.md`](docs/query-syntax.md) — 쿼리 파서 문법, 범위·퍼지·정규식, 리터럴 매칭(`matchText`)
- [`docs/tokenizer-plugins.md`](docs/tokenizer-plugins.md) — 외부 토크나이저 플러그인 C ABI v1 규격
- [`CHANGELOG.md`](CHANGELOG.md) — 릴리스 이력
- [`CONTRIBUTING.md`](CONTRIBUTING.md) · [`SECURITY.md`](SECURITY.md)

### `wimble` vs `wimble_kernel`

- **`wimble`** ([`src/lib.zig`](src/lib.zig)): 일반적인 임베디드 검색 API (`Schema`, `IndexWriter`, `IndexReader`, `Snapshot`, `query_parser`, `vector`, `aggregation`, `highlight`, `suggest`).
- **`wimble_kernel`** ([`src/kernel.zig`](src/kernel.zig)): Wimble 위에 검색 서버를 올릴 때 래퍼 비용 없이 `NativeBase`, `TrackedWriter`, `ValueImage`, `PreparedRow`, `PreparedCorpus`, `Frame`, 체크포인트·컴팩션 프리미티브를 직접 조합하기 위한 저수준 모듈입니다.

---

## 로컬 빌드와 테스트

```sh
zig build                          # 헤더 및 라이선스 고지 설치
zig build test --summary all       # 순수 Zig 전체 테스트 + 예제 실행
zig build test -Dtest-filter=bm25  # 특정 테스트만 빠르게 실행
zig build test-bmo-ko -Dbmo_ko=true
```

---

## 라이선스

**MIT License** — 전문은 [`LICENSE`](LICENSE)를 참고하세요.  
서드파티 코드 및 테스트 데이터 고지는 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)에 정리되어 있습니다.
