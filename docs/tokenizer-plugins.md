# External Tokenizer Plugins (C ABI v1)

Wimble's core (`src/core/`) has zero C dependencies and never calls `dlopen`. To allow external morphological analyzers or language-specific tokenizers to be plugged into Wimble or host servers built on Wimble, this repository defines a versioned C ABI header:

- Header: [`include/wimble_tokenizer_plugin.h`](../include/wimble_tokenizer_plugin.h)
- ABI version: `WIMBLE_TOKENIZER_PLUGIN_ABI_VERSION = 1`
- Reference implementation: [`src/integrations/bmo_ko/c_plugin.zig`](../src/integrations/bmo_ko/c_plugin.zig)

---

## Required Exported Symbol

A dynamic library (`.so` / `.dylib` / `.dll`) must export one C symbol:

```c
const wimble_tokenizer_plugin_descriptor_v1 *
wimble_tokenizer_plugin_describe_v1(void);
```

The descriptor returns a static array of `wimble_tokenizer_v1` entries, each exposing:
- `id`: Non-empty UTF-8 identifier (up to 1024 bytes), e.g. `"bmo-ko"`.
- `version`: Positive integer (`>= 1`). Bump the version whenever tokenization output semantics change so existing indexes detect mismatches explicitly instead of silently returning wrong search results.
- `create_instance` / `destroy_instance`: Lifecycle hooks for immutable analyzer state or workspace pools.
- `tokenize`: Receives UTF-8 input bytes and emits tokens through `wimble_token_sink_v1.emit` and optional `set_end`.
- `normalize` (or `identity_normalizer = 1`): Term normalization for prefix/wildcard/regex queries.

---

## Token Invariants (`ProviderGuard`)

Every token emitted by `tokenize` is validated at runtime by Wimble's `ProviderGuard`. Violations fail the operation with `ExternalAnalyzerFailure` instead of corrupting an index:

1. `text` must be valid UTF-8 and at most `16 MiB`.
2. The first emitted token must have `increment >= 1`.
3. Every token must have `position_length >= 1`.
4. Byte offsets must satisfy `start <= end <= input_len` and `final_offset <= input_len`.
5. At most `1,000,000` tokens may be emitted per input.
6. `tokenize` and `normalize` must be thread-safe and must not retain pointers to `input_ptr` or `sink` after returning (the host copies token bytes during `emit`).

---

## Token Graphs (`position_length > 1`)

Morphological analyzers that decompose compound words (for example, emitting both the compound surface form and its sub-tokens at overlapping positions) produce a token graph (`position_length > 1`).

Fields using such a tokenizer must declare an explicit indexing graph policy on `FieldDef`:

```zig
const body = try schema.addField(.{
    .name = "body",
    .type = .text,
    .analysis_chain = .{
        .tokenizer = .external,
        .external_tokenizer = .{ .id = "my-tokenizer", .version = 1 },
    },
    .index_graph = .{ .mode = .flatten },
});
```

---

## Building the Reference `bmo-ko` Plugin

```sh
zig build bmo-ko-plugin -Dbmo_ko=true
# Output in zig-out/lib/: libwimble_bmo_ko.{dylib,so} + libbmo.{dylib,so}
```
