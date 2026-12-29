# Third-Party Notices

Wimble incorporates or optionally integrates the following third-party software and test data. Original license texts and copyright notices are preserved in this repository and installed under `share/licenses/wimble/`.

## 1. `mecab-ko-zig`, MeCab-ko & `mecab-ko-dic` (`src/vendor/mecab_ko/`, Bundled Pure-Zig)
- **`mecab-ko-zig` (Vendored Pure-Zig Port)**: <https://github.com/tiger3p/mecab-ko-zig> (pinned commit `4054c63689195b78ed85d509c2e804288b7f9001`)
  - Copyright (c) 2026, mecab-ko-zig contributors
  - **License**: BSD-3-Clause (`src/vendor/mecab_ko/LICENSE`)
- **Upstream MeCab-ko Engine**: <https://bitbucket.org/eunjeon/mecab-ko> (`mecab-0.996-ko-0.9.2`)
  - Copyright (c) 2001-2008, Taku Kudo; Copyright (c) 2004-2008, Nippon Telegraph and Telephone Corporation
  - **License**: BSD-3-Clause (elected per upstream `COPYING`)
- **Upstream `mecab-ko-dic`**: <https://bitbucket.org/eunjeon/mecab-ko-dic> (`mecab-ko-dic-2.1.1-20180720`)
  - **License**: Apache-2.0
- **Original Texts**: `src/vendor/mecab_ko/LICENSE`, `src/vendor/mecab_ko/THIRD_PARTY.md`, and `src/vendor/mecab_ko/third_party/licenses/`

## 2. `bmo-ko` (`src/integrations/bmo_ko/`, Optional Lazy Dependency)
- **Upstream**: <https://github.com/tiger3p/bmo-ko> (`v0.1.8`, pinned commit `09562b559eafc31122c35fc632a1fe7dc5de3287`)
- **License**: Apache-2.0
- **Scope**: Declared as a `.lazy = true` package dependency in `build.zig.zon`. Not fetched, compiled, or linked by default; enabled only when explicitly opting in with `-Dbmo_ko=true` (for the `wimble_bmo_ko` Zig provider module or the `libwimble_bmo_ko` C ABI v1 plugin).

## 3. Unicode Character Database Test Data (`testdata/unicode-16.0.0/`, Test-Only)
- **Upstream**: Unicode Consortium — Unicode 16.0.0 UAX #29 Sentence Break Test Data
- **License**: Unicode-3.0 (`testdata/unicode-16.0.0/LICENSE.txt`)
- **Scope**: Used exclusively by unit tests in this repository; not bundled in the `wimble` Zig package distribution (`build.zig.zon`).
