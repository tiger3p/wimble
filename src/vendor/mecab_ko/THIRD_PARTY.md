# 원본과 라이선스

## MeCab-ko 엔진

원본: <https://bitbucket.org/eunjeon/mecab-ko>, 릴리스 `mecab-0.996-ko-0.9.2`.
`COPYING`은 GPL, LGPL, BSD 중 하나로 이용할 수 있다고 명시한다.
이 프로젝트에서 이식·재사용하는 엔진 부분에는 **동봉 BSD 조건(BSD-3-Clause)을 선택**한다.
독립 Zig 라이브러리와 선택형 어댑터를 배포할 때 적용 조건을 명확히 하기 위한 선택이며, 원본이 직접 허용한 선택지다.
원본 코드 변경·이식 시 원 저작권과 조건을 유지하고, 바이너리 배포에도 필요한 고지를 함께 제공한다.

원 저작권:

- Copyright (c) 2001-2008, Taku Kudo
- Copyright (c) 2004-2008, Nippon Telegraph and Telephone Corporation

원문 [COPYING](third_party/licenses/mecab-ko/COPYING), [BSD](third_party/licenses/mecab-ko/BSD),
[GPL](third_party/licenses/mecab-ko/GPL), [LGPL](third_party/licenses/mecab-ko/LGPL)를 수정 없이 보존한다.
개별 파일의 추가 저작권 고지도 실제 이식 시 유지한다.

## mecab-ko-dic

원본: <https://bitbucket.org/eunjeon/mecab-ko-dic>, 릴리스 `mecab-ko-dic-2.1.1-20180720`.
동봉 [COPYING](third_party/licenses/mecab-ko-dic/COPYING)은 **Apache License 2.0**이다.
[AUTHORS](third_party/licenses/mecab-ko-dic/AUTHORS)도 원문대로 보존한다.
사전은 엔진 BSD 선택과 별개다. 사전 수정 및 배포 시 원본 고지와 Apache-2.0 조건을 유지한다.
이 배포 파일에는 별도 `NOTICE` 파일이 없었다. 원문 COPYING의 예시 저작권 칸을 임의의 권리자 이름으로 채우지 않는다.

## 고정·재현

정확한 다운로드 URL, SHA-256, 크기는 [sources.lock.json](sources.lock.json)에 있다.
해시는 실제 받은 공식 배포 파일에서 계산했으며 별도 배포자 서명 검증은 하지 않았다.
공식 소스가 확보되어 미러와 `hephaex/mecab-ko` Rust 재구현은 사용하지 않았다.
원본 압축 파일·사전·생성 바이너리를 이 저장소에 커밋하지 않는다.
