# MeCab-ko-zig 고정 소스

출처: https://github.com/beomsampyeon/mecab-ko-zig

고정 commit: `4054c63689195b78ed85d509c2e804288b7f9001`.

`src/`, `LICENSE`, `THIRD_PARTY.md`, `sources.lock.json`, `third_party/licenses/`를 해당 commit에서 가져왔다. `src/lexicon/prepared_dictionary.zig`만 우리 외부 사전 로드를 위해 수정했다. full mapped v2 생성자를 추가했고 decoded/mapped 경로가 같은 record·feature·FST·cache 검사를 공유한다. 나머지 원본과 BSD-3-Clause 엔진/별도 사전 Apache-2.0 고지는 그대로 유지한다. 사전 바이너리·빌드 산출물·외부 프로젝트의 작업 트리는 커밋하지 않는다.

우리 연결은 `src/core/analysis/korean.zig`, 파일/자산 소유는 `src/core/analysis/korean_assets.zig`, CLI의 선택·실행 수명은 `src/cli/analysis.zig`가 소유한다. 공급된 raw/prepared 사전은 로드 경계에서 검사하고 사전·설정·원본 분석 구현의 정체성을 Provider ID에 반영한다. `zig build -Dkorean-dictionary=DIR`로 사전과 라이선스를 설치하고 `burnish --korean`으로 선택한다. 사전 공급이 없는 기본 빌드에는 큰 사전 바이너리를 자동 다운로드하거나 넣지 않는다.
