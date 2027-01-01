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

독립 실행형 네트워크 서버가 아니라 **단일 샤드 검색 라이브러리**입니다. Zig 프로그램에 바로 내장해 쓰거나, [Burnish](https://github.com/tiger3p/burnish) 같은 분산 검색 서버의 샤드 커널로 조합해 사용할 수 있습니다.

---

## 만든 이유

Burnish를 개발하면서, 메모리 할당과 I/O, 취소 제어, 파일 레이아웃까지 직접 파악하고 다룰 수 있는 단일 샤드 검색 코어가 필요했습니다.

- Zig 바이너리에 검색 기능을 넣을 때 별도 런타임이나 C/C++ 빌드 연결 없이 순수 Zig로 붙이고 싶었습니다.
- 모든 메모리 할당(`std.mem.Allocator`), I/O 핸들(`std.Io`), 불변 스냅샷 수명을 호출자가 직접 제어할 수 있는 구조를 원했습니다.
- 분산 전역 BM25 통계 주입, 전문·벡터·외부 멤버십 필터가 공유하는 단일 라이브 문서 집합, 본문 재토큰화나 HNSW 재구축 없는 `ValueImage` / `PreparedRow` 컬럼 COW 업데이트처럼 바깥에서 덧붙이기 까다로운 기능을 처음부터 커널 안에 설계했습니다.
- 여러 언어의 형태소 분석기와 토크나이저를 자연스럽게 붙이고 교체할 수 있는 다국어 분석 파이프라인도 함께 넣었습니다.

그렇게 만든 단일 샤드 코어를 MIT 라이선스로 분리해, Zig 프로젝트 어디서든 따로 가져다 쓰거나 코드를 살펴볼 수 있게 두었습니다.

---

## 지원 범위

| 영역 | 지원 기능 |
| --- | --- |
| **필드 타입** | `text`, `string` (keyword), `u64`, `i64`, `f64`, `f32`, `boolean`, `date`, `binary`, `ip`, `point` / `i64_point` / `u64_point`, `geo_point`, `geo_shape`, `json`, `vector` (Dense / Sparse / Multi-Dense) |
| **쿼리와 랭킹** | Boolean(`AND`/`OR`/`NOT`), Phrase와 Slop, Interval과 Span, Prefix, Fuzzy, Regex DFA, 숫자·날짜·IP·공간 범위, JSON 경로 쿼리, Block-Max WAND/BMW 가지치기, BM25 및 커스텀 스코어러, 하이라이팅, 자동완성(Suggest), GBDT 리랭킹 |
| **벡터와 하이브리드** | Exact Scan, HNSW(FP32 / scalar8 / binary / product8 / rotated4 양자화), Multi-Dense(MUVERA FDE + 정확 MaxSim 리스코어링), Sparse WAND/IDF, `on_disk` 제로-`mmap` 리스코어링, RRF 및 가중 결합 하이브리드 검색 |
| **컬럼과 부분 갱신** | Fast DocValues, 선택적 `filter_index`, 다중 필드 정렬, 키셋 페이지네이션, 본문 재색인 없는 COW `ValueImage` / `PreparedRow` 컬럼 업데이트 |
| **집계(Aggregation)** | Terms, Numeric Stats, Ranges, Histogram, Date Histogram(IANA 타임존), t-digest Percentiles, HyperLogLog Cardinality, Top Hits, Composite, Pipeline |
| **다국어 분석** | 조합 가능한 `CharFilter -> Tokenizer -> TokenFilter` 파이프라인, 유니코드 토크나이징, Snowball 어간 추출, 동의어, n-gram/edge-n-gram, 내장 CJK 분석, 버전 관리되는 외부 `Provider` API, C ABI v1 플러그인 헤더, 옵션 `bmo-ko` 통합 |

내부 세그먼트 구조와 실행 흐름은 [`ARCHITECTURE.md`](ARCHITECTURE.md)에 정리되어 있습니다.

---

## 벤치마크 요약

영문 위키백과 실기사 127,284건(원문 `1.75 GB`, Apple M1 16 GiB, `4t_256m` 2패스 인터리빙 중앙값, `oracle_errors = 0`, Wimble `v0.3.1`) 기준입니다.

| 항목 | Wimble `v0.3.1` (`10 segs`) | Tantivy 0.27.0 (`5 segs`) | Lucene 10.5.2 (`8 segs`) |
| --- | ---: | ---: | ---: |
| 색인 `commit / drained` | 20.2 / 20.2 s | 18.9 / 23.2 s | 33.8 / 41.5 s |
| 색인 Peak RSS (`4t` / `1t`) | 667 / 301 MiB | 1,469 / 1,014 MiB | 3,089 / 2,204 MiB |
| 단일어 (`science`, 13.5K건) | 27.6 us | 61.2 us | 83.6 us |
| 구문 (`"united states"`, 57.3K건) | 4.94 ms | 5.79 ms | 5.88 ms |
| 범위+단어 (`range_and_term`, 17K건) | 407 us | 718 us | 614 us |
| 퍼지 (`fuzzy1_histry`, 36.9K건) | 1.42 ms | 6.36 ms | 2.13 ms |
| 숫자 집계 `stats` / `histogram` (36.9K건) | 117 / 145 us | 159 / 194 us | 310 / 358 us |
| 저장 원문 Fetch (`title` + `body`, Top-10) | 94.4 us | 221.1 us | 1,190 us |

`4t_256m` 기준 전체 27개 질의 중 Tantivy 대비 19/27, 자연 멀티세그먼트 Lucene 대비 25/27, 1세그먼트 강제 병합 Lucene 대비 22/27에서 앞섰습니다. 일부 OR·3~4단어 AND·prefix 질의(`prefix_scien`, `or_4term_wand`)는 Tantivy나 Lucene이 빠르고, 온디스크 인덱스(`1,844 MiB`)는 7.7~9.4% 더 큽니다. 전체 27개 질의 표와 실행 조건은 [`docs/benchmarks.ko.md`](docs/benchmarks.ko.md)에 있습니다.

---

## 설치

Python, CLI, MCP, C, Zig 어디서든 바로 설치해 쓸 수 있습니다.

- **Python (`cp311-abi3` 네이티브 휠, 외부 의존성 0)**:
  ```sh
  pip install wimble
  ```
- **Homebrew (macOS arm64 · Linux x86_64/arm64 — CLI + `libwimble` + 헤더 + MCP)**:
  ```sh
  brew install tiger3p/tap/wimble
  ```
- **프리빌드 설치 스크립트 (SHA-256 검증)**:
  ```sh
  curl -fsSL https://raw.githubusercontent.com/tiger3p/wimble/main/scripts/install.sh | sh
  ```
- **MCP 서버 (Node.js 22+, npm 의존성 0)**:
  ```sh
  npx -y wimble-mcp
  ```
- **Zig 패키지 (Zig `0.17.1`, 순수 Zig · C 의존성 0)**:
  ```sh
  zig fetch --save git+https://github.com/tiger3p/wimble#v0.3.1
  ```

---

## 현재 범위와 한계 (`v0.3.1`)

아직 `0.3.1` 단계입니다. 도입하기 전에 아래 사항을 함께 살펴봐 주세요.

- **포맷과 API 변경 가능성**: `v1.0.0` 전까지는 온디스크 세그먼트 포맷과 공개 Zig API가 바뀔 수 있습니다.
- **단일 샤드 전용**: 복제, 합의, 라우팅, 네트워크 서버 기능은 상위 계층에 맡깁니다.
- **벡터 블록 페이징과 디스크 그래프의 구분**: 이제 `.vector`, `.hnsw`, `.vextra`를 포함한 모든 세그먼트 파일이 `mmap` 없는 위치 기반 페이징(`Directory.paged_blocks`, 평문 모드에서는 선택적 `vector_index.on_disk = true`)을 지원합니다. 덕분에 암호화 스토리지 백엔드나 RAM보다 큰 코퍼스에서도 파일 전체 `mmap` 없이 동작하지만, HNSW 그래프 탐색 자체는 DiskANN 같은 디스크 전용 그래프 레이아웃이 아니라 OS 페이지 캐시 또는 유저스페이스 블록 캐시에 의존하는 랜덤 읽기 특성임을 염두에 두어야 합니다.
- **멀티벡터 저장 비용**: `algorithm = .muvera`는 가변 길이 `multi_dense` 토큰 행렬을 고정 차원 FDE 벡터(기본 `2,560`차원, 문서당 `float32` `10 KiB`)로 인코딩하고 정확 MaxSim 리스코어링용 원본 토큰 행도 함께 보관합니다. 색인 용량이 추가되는 대신 수백~수천 배 빠른 색인과 밀리초대 검색을 얻는 구조입니다.
- **Zig 버전**: 현재 **Zig `0.17.1`**([`mise.toml`](mise.toml)) 기준으로 빌드하고 테스트합니다.
- **대규모 디스크 I/O 구간**: 870개 이상의 테스트와 위키·벡터 데이터로 검증하고 있지만([`docs/benchmarks.ko.md`](docs/benchmarks.ko.md)), 수억 건 규모로 RAM을 크게 넘는 디스크 I/O 환경은 더 많은 실전 검증이 필요합니다.
- **`bmo-ko` 선택 사용 시**: 기본 `wimble` 패키지는 100% 순수 Zig(C 의존성 0)입니다. `-Dbmo_ko=true`를 켤 때만 [`tiger3p/bmo-ko`](https://github.com/tiger3p/bmo-ko)를 lazy 의존성으로 받아 프리빌드 `libbmo`를 링크합니다(`libc`도 이때만 필요).

---

## 시작하기

### 1. 프로젝트에 추가

**Zig `0.17.1`**이 필요합니다.

```sh
zig fetch --save git+https://github.com/tiger3p/wimble#v0.3.1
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

### 3. BM25 + HNSW 하이브리드 검색

전문 필드와 Dense/Sparse 벡터 필드가 같은 스키마, 세그먼트, 스냅샷을 공유합니다(전체 실행 파일: [`examples/vector_hybrid/main.zig`](examples/vector_hybrid/main.zig)):

```zig
const title = try schema.addField(.{ .name = "title", .type = .text, .stored = true });
const embedding = try schema.addField(.{
    .name = "embedding",
    .type = .vector,
    .vector_kind = .dense,
    .dimensions = 4,
    .vector_index = .{ .algorithm = .hnsw },
});

// ... `writer.addDocument(...)` 및 `writer.commit()`으로 색인 ...

const query_vec = [_]f32{ 0.90, 0.15, 0.35, 0.00 };
const lexical = try wimble.query_parser.parse(arena, &reader.schema, "search OR hnsw");
const hybrid_hits = try reader.hybrid(arena, lexical, embedding, &query_vec, 3, null, .{
    .rrf_k = 60,
    .vector_search = .{ .mode = .automatic },
});
```

### 4. Python, CLI, C ABI, MCP

- **Python (`bindings/python/`)**: `include/wimble.h` 바이너리 C ABI v1을 직접 호출하는 `cp311-abi3` 네이티브 C 확장입니다. 핫패스에서 JSON 직렬화·파싱을 거치지 않으며, 1차원 및 2차원 `(rows, dim)` `float32`/`uint32` 버퍼 프로토콜(`numpy.ndarray`, `array('f')`, `memoryview`) 제로카피 전달(Dense·Sparse·MUVERA 멀티벡터 지원), GIL 해제, 락프리 동시 `Reader`, `PreparedQuery`를 지원합니다. Apple M1(`ReleaseFast`, 10,000건, 128차원 HNSW) 실측 기준 `search_prepared(fetch_docs=False)` p50 `26.2 us`, `agg_stats` p50 `7.1 us`, 128차원 `knn` p50 `318 us`, 4스레드 병렬 처리량 `66,100 QPS`입니다. 자세한 사용법은 [`bindings/python/README.md`](bindings/python/README.md)에 있습니다.
- **CLI (`wimble`)**: C 의존성 없는 순수 Zig 바이너리입니다(`init`, `add`, `search`, `knn`, `hybrid`, `delete`, `optimize`, `stats`, `schema`, `check`, `version`).
- **C ABI v1 (`include/wimble.h`, `libwimble`)**: 락프리 `WimbleReader`, 스레드별 재사용 `WimbleWorkspace`, `WimblePreparedQuery`, 바이너리 `WimbleFieldInput` / `const float*` 벡터 호출을 제공합니다(`zig build c-lib`).
- **MCP (`tools/mcp/`)**: 외부 npm 의존성 없는 stdio 서버(`npx -y wimble-mcp`)로 로컬 인덱스 생성, 문서 적재, BM25/KNN/하이브리드 검색, 최적화, 무결성 검사를 제공합니다. 자세한 내용은 [`tools/mcp/README.md`](tools/mcp/README.md)를 참고하세요.

---

## 실행 가능한 예제

모든 예제는 CI에서 커밋마다 컴파일과 실행을 확인합니다.

| 예제 | 다루는 내용 | 실행 명령 |
| --- | --- | --- |
| [`examples/quickstart`](examples/quickstart/main.zig) | 인덱스 생성, 커밋, 기본 전문 검색 | `zig build run-example` (또는 `cd examples/quickstart && zig build run`) |
| [`examples/vector_hybrid`](examples/vector_hybrid/main.zig) | Dense HNSW k-NN과 BM25 + 벡터 RRF 하이브리드 검색 | `zig build run-example-vector-hybrid` |
| [`examples/filters_and_aggs`](examples/filters_and_aggs/main.zig) | 숫자 범위 필터, 내림차순 정렬, Terms와 Stats 집계 | `zig build run-example-filters-and-aggs` |
| [`examples/korean_bmo_ko`](examples/korean_bmo_ko/main.zig) | 옵션 `bmo-ko` 한국어 형태소 분석과 복합명사 검색 | `zig build run-example-korean-bmo-ko -Dbmo_ko=true` |

---

## 다국어 분석기와 `bmo-ko` 선택 사용

Wimble은 두 가지 경로로 여러 언어의 텍스트 분석을 지원합니다.

1. **기본 내장 순수 Zig 분석기**: 유니코드 토크나이저, Snowball 어간 추출, 동의어, 문자/토큰 필터 및 내장 CJK 분석기.
2. **외부 프로바이더와 플러그인**: Zig 코드에서 `Schema.registerProvider`로 분석기를 등록하거나, C ABI v1 규격([`docs/tokenizer-plugins.md`](docs/tokenizer-plugins.md))으로 동적 플러그인을 연결할 수 있습니다. 한국어 형태소 분석기 [`bmo-ko`](https://github.com/tiger3p/bmo-ko)는 공식 옵션 통합으로 바로 켤 수 있습니다:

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

## 문서와 벤치마크

- [`docs/benchmarks.ko.md`](docs/benchmarks.ko.md) ([English](docs/benchmarks.md)): 단일 샤드 위키 색인·검색 실측, 뒤처지는 구간, 아직 측정하지 못한 범위
- [`benchmarks/`](benchmarks/): 로컬에서 다시 실행할 수 있는 P1 코어 및 임베디드 위키 벤치마크
- [`ARCHITECTURE.md`](ARCHITECTURE.md): 세그먼트 파일 레이아웃, COW 컬럼 오버레이, 쿼리·벡터 실행 흐름, 디렉토리 구조
- [`docs/query-syntax.md`](docs/query-syntax.md): 쿼리 파서 문법, 범위·퍼지·정규식, 리터럴 매칭(`matchText`)
- [`docs/tokenizer-plugins.md`](docs/tokenizer-plugins.md): 외부 토크나이저 플러그인 C ABI v1 규격
- [`CHANGELOG.md`](CHANGELOG.md) · [`CONTRIBUTING.md`](CONTRIBUTING.md) · [`SECURITY.md`](SECURITY.md)

### `wimble`과 `wimble_kernel`

- **`wimble`** ([`src/lib.zig`](src/lib.zig)): 일반적인 임베디드 검색 API (`Schema`, `IndexWriter`, `IndexReader`, `Snapshot`, `query_parser`, `vector`, `aggregation`, `highlight`, `suggest`).
- **`wimble_kernel`** ([`src/kernel.zig`](src/kernel.zig)): Wimble 위에 검색 서버를 올릴 때 `NativeBase`, `TrackedWriter`, `ValueImage`, `PreparedRow`, `PreparedCorpus`, `Frame`, 체크포인트·컴팩션 프리미티브를 직접 조합하기 위한 저수준 모듈입니다.

---

## 로컬 빌드와 테스트

```sh
zig build                          # CLI, 헤더, 라이선스 고지 설치 (순수 Zig)
zig build c-lib                    # libwimble C ABI v1 공유 라이브러리 빌드
zig build test --summary all       # 순수 Zig 전체 테스트와 예제 실행
zig build test-embedded            # 순수 Zig 임베디드 JSON 파사드 테스트
zig build test-c-api               # 바이너리 C ABI v1 테스트
zig build check-benchmarks         # 벤치마크 타깃 컴파일 확인
zig build test -Dtest-filter=bm25  # 특정 테스트만 빠르게 실행
zig build test-bmo-ko -Dbmo_ko=true
```

질문, 버그 제보, 작은 개선 PR 모두 환영합니다. 자세한 내용은 [`CONTRIBUTING.md`](CONTRIBUTING.md)를 참고해 주세요.

*개발 참고: 이 프로젝트는 AI 코딩 도구의 도움을 받아 개발했으며, 설계 판단과 테스트·벤치마크 검증은 작성자가 직접 검토하고 실행했습니다.*

---

## 라이선스

**MIT License**입니다. 전문은 [`LICENSE`](LICENSE), 서드파티 고지는 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)에 있습니다.
