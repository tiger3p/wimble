# 위키 임베디드 텍스트 색인 비교

같은 위키 문서의 제목·본문을 파일에 저장하고 단어 빈도·위치를 색인한다. 입력은 각 행이 `{"mutation": {"body": {"fields": {"title": "...", "body": "..."}}}}` 형태인 JSONL이며, `benchmarks/embedded-wiki/prepare.mjs`가 두 필드를 UTF-8 바이너리로 추출하고 원문에서 검색 정답을 센다. 레코드 형식은 제목·본문 길이(각각 4바이트 little-endian), 제목, 본문 순이다.

두 엔진의 분석 규칙은 ASCII 공백 분할과 ASCII 소문자 변환이다. Tantivy는 기존 네이티브 벤치의 분석기와 의존성 버전을 사용한다. Zig는 현재 브랜치의 공개 임베디드 `wimble.Schema`·`wimble.IndexWriter`·`wimble.IndexReader`·`wimble.Query`를 사용한다. 각 엔진의 기본 세그먼트 병합 정책을 적용한다. 색인 작업자는 하나이고 Writer의 메모리 기준값은 64MiB다. Tantivy의 문서 공급·병합 스레드도 프로세스 CPU에 포함된다.

저장소 루트에서 macOS의 비어 있는 작업 디렉터리를 지정해 실행한다.

```sh
bench=benchmarks/embedded-wiki
out=.work/wiki-core-comparison
mkdir -p "$out"
node "$bench/prepare.mjs" .work/wiki/prepared/input.jsonl "$out/wiki.bin" > "$out/fixture.json"
zig build-exe -lc -O ReleaseFast --dep wimble -Mroot="$bench/zig.zig" -O ReleaseFast -Mwimble=src/lib.zig -femit-bin="$out/zig-bench"
cargo build --manifest-path "$bench/tantivy/Cargo.toml" --locked --release --target-dir "$out/cargo"
node "$bench/run.mjs" "$out/wiki.bin" "$out/fixture.json" "$out/zig-bench" "$out/cargo/release/tantivy-core-audit" "$out/runs"
```

Zig Core의 `IndexWriter`는 단일 소유 동기 병합을 수행하므로 `commit()` 완료 시 `pending_merges=0`이다. 컴파일 적합성은 `zig build check-benchmarks`가 상시 검증한다. Tantivy는 `wait_merging_threads()`가 반환한 뒤 종료 시각을 기록한다.

모든 시간은 Writer 생성 직전부터의 누적 경과 시간이다. `feed_ms`는 마지막 문서 투입 반환, `commit_done_ms`는 최종 디스크 커밋 반환, `search_done_ms`는 새 Reader에서 전체 문서 수와 제목·본문의 `history` 일치 문서 수를 얻은 시점이다. `drained_ms`는 Writer 종료까지 포함한다. 프로세스 전체 CPU·최대 RSS는 macOS time 로그, 생성 파일의 디스크 할당량은 JSON에 남긴다. 입력 변환·관계·SDK·분산 공개는 이 측정의 범위 밖이다.

## 한국어 형태소 색인

Zig Core는 내장 MeCab-ko provider를 사용한다. Tantivy의 벤치용 토크나이저는 같은 provider를 호출해 단어, 위치 증분, 위치 길이, 바이트 범위를 받는다. 두 엔진은 각 Writer에 제목·본문 원문을 넣으며 사전 열기는 Writer 생성 전에 수행한다. Tantivy 수치에는 언어 경계를 넘는 토큰 전달과 Rust 문자열 복사가 포함된다. 검색 준비 시각은 새 Reader에서 전체 건수, 제목·본문의 `한국`, 본문의 인접 구문 `세계 대전`을 모두 센 시점이다.

재현 입력은 Wikimedia 한국어 위키 2023-11-01 스냅샷의 세 Parquet 파일이다. 아래 SQL을 DuckDB에서 실행해 문서 ID의 해시 순서로 표본을 만든다. 제목과 본문을 자르지 않는다. [원본 파일과 리비전](https://huggingface.co/datasets/wikimedia/wikipedia/tree/b04c8d1ceb2f5cd4588862100d08de323dccfbaa/20231101.ko)

```sql
COPY (
    WITH ids AS (
        SELECT id FROM read_parquet('part*.parquet')
        ORDER BY md5(id), id LIMIT 16384
    )
    SELECT {key: {kind: 'article'}, body: {fields: {title: title, body: text}}} AS mutation
    FROM read_parquet('part*.parquet') JOIN ids USING (id)
    ORDER BY md5(id), id
) TO 'ko.jsonl' (FORMAT JSON, ARRAY false);
```

macOS에서 비어 있는 출력 경로와 MeCab-ko 사전 경로를 지정한다. 이 표본의 바이너리 SHA-256은 `c4e9e1c02dbb19a4ed09c3a7136233dd1ca27d6262b97b7f2102a34f88c41b67`이다.

```sh
bench=benchmarks/embedded-wiki
out="$PWD/.work/korean-core-comparison"
mkdir -p "$out/zig-index" "$out/tantivy-index"
node "$bench/prepare.mjs" ko.jsonl "$out/wiki.bin"
zig build-exe -lc -O ReleaseFast --dep wimble -Mroot="$bench/zig.zig" -O ReleaseFast -Mwimble=src/lib.zig -femit-bin="$out/zig-bench"
zig build-lib -dynamic -lc -O ReleaseFast --dep wimble -Mroot="$bench/korean_bridge.zig" -O ReleaseFast -Mwimble=src/lib.zig -femit-bin="$out/libwiki_ko.dylib"
LIBRARY_PATH="$out" cargo build --locked --release --features korean-bench --manifest-path "$bench/tantivy/Cargo.toml" --target-dir "$out/cargo"
"$out/zig-bench" "$out/wiki.bin" "$out/zig-index" 16384 --korean "$dictionary"
DYLD_LIBRARY_PATH="$out" "$out/cargo/release/tantivy-core-audit" "$out/wiki.bin" "$out/tantivy-index" 16384 "$dictionary"
```

한국어 병렬 색인은 위 명령에서 Zig의 사전 경로 뒤에 `--parallel 4 68719476736`, Tantivy의 사전 경로 뒤에 `--workers 4`를 붙인다. 매번 새로운 색인 디렉터리를 사용한다. 양쪽의 색인 작업자는 4개이며 세그먼트 작성 버퍼 목표의 합은 64MiB다. Zig의 마지막 수는 배치 수명 동안 작업자들이 요청할 수 있는 **누적 할당 바이트**다. 해제 후 재할당도 더하므로 RSS와 별도로 보고한다. Zig는 입력을 읽어 전체 표본을 한 배치로 제출하고 Tantivy는 Writer 대기열에 문서별로 제출한다. 입력 보관·제출·병합 비용은 각 엔진의 측정에 포함된다. 첫 검색 완료와 병합 종료는 각각 비교한다.
