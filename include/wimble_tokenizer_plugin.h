/*
 * Wimble External Tokenizer Plugin C ABI (v1)
 *
 * Trusted operator-configured dynamic tokenizer plugins (.so / .dylib) loaded
 * strictly inside the Burnish product layer (`src/product/analysis/tokenizer_plugin.zig`).
 * `src/core/` never links libc or dlopen.
 *
 * Required exported symbol:
 *   const wimble_tokenizer_plugin_descriptor_v1 *wimble_tokenizer_plugin_describe_v1(void);
 *
 * Contract:
 *   - All returned descriptors, IDs, and function pointers must remain valid for
 *     the entire lifetime of the loaded dynamic library.
 *   - `tokenize` and `normalize` callbacks MUST be pure, thread-safe, and never
 *     retain borrowed input or sink pointers past return.
 *   - Emitted tokens must satisfy Core `ProviderGuard` invariants:
 *     valid UTF-8 text (<= 16 MiB), first token `increment >= 1`,
 *     `position_length >= 1`, `start <= end <= input_len`, `final_offset <= input_len`,
 *     and at most 1,000,000 tokens per input.
 */
#ifndef WIMBLE_TOKENIZER_PLUGIN_H
#define WIMBLE_TOKENIZER_PLUGIN_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define WIMBLE_TOKENIZER_PLUGIN_ABI_VERSION 1u

typedef enum wimble_tokenizer_status_v1 {
    WIMBLE_TOK_OK = 0,
    WIMBLE_TOK_ERR_FAILED = 1,
    WIMBLE_TOK_ERR_INVALID_INPUT = 2,
    WIMBLE_TOK_ERR_OOM = 3,
    WIMBLE_TOK_ERR_TOO_MANY_POSITIONS = 4,
    WIMBLE_TOK_ERR_INVALID_UTF8 = 5,
    WIMBLE_TOK_ERR_TOO_LARGE = 6
} wimble_tokenizer_status_v1;

typedef struct wimble_token_sink_v1 {
    void *ctx;
    /* Emit one token (host copies `text_ptr[0..text_len]` immediately). */
    int32_t (*emit)(
        void *ctx,
        const uint8_t *text_ptr,
        size_t text_len,
        uint32_t increment,
        uint32_t position_length,
        uint32_t start,
        uint32_t end,
        uint8_t exact_byte_offsets
    );
    /* Optional final end-state (`final_offset` defaults to `input_len`, `end_increment` to 0). */
    int32_t (*set_end)(void *ctx, uint32_t final_offset, uint32_t end_increment);
} wimble_token_sink_v1;

typedef struct wimble_normalize_sink_v1 {
    void *ctx;
    /* Emit the normalized UTF-8 output (host copies `out_ptr[0..out_len]` immediately). */
    int32_t (*set_output)(void *ctx, const uint8_t *out_ptr, size_t out_len);
} wimble_normalize_sink_v1;

typedef struct wimble_tokenizer_v1 {
    uint32_t struct_size;
    uint32_t version; /* Must be >= 1; changing semantics requires bumping version. */
    /* When `normalize == NULL` and `identity_normalizer == 1`, host supplies an identity copy normalizer. */
    uint8_t identity_normalizer;
    uint8_t _reserved[7];
    const char *id; /* Non-empty UTF-8 identifier (<= 1024 bytes). */
    const uint8_t *default_normalizer_context_ptr;
    size_t default_normalizer_context_len;
    void *(*create_instance)(void);
    void (*destroy_instance)(void *instance);
    int32_t (*tokenize)(
        void *instance,
        const uint8_t *input_ptr,
        size_t input_len,
        const wimble_token_sink_v1 *sink
    );
    int32_t (*normalize)(
        void *instance,
        const uint8_t *context_ptr,
        size_t context_len,
        const uint8_t *input_ptr,
        size_t input_len,
        const wimble_normalize_sink_v1 *sink
    );
} wimble_tokenizer_v1;

typedef struct wimble_tokenizer_plugin_descriptor_v1 {
    uint32_t abi_version;
    uint32_t struct_size;
    const char *plugin_name;
    uint32_t tokenizer_count;
    uint32_t _reserved;
    const wimble_tokenizer_v1 *tokenizers;
} wimble_tokenizer_plugin_descriptor_v1;

/* Entry symbol exported by every Wimble external tokenizer plugin. */
typedef const wimble_tokenizer_plugin_descriptor_v1 *(*wimble_tokenizer_plugin_describe_v1_fn)(void);

#ifdef __cplusplus
}
#endif

#endif /* WIMBLE_TOKENIZER_PLUGIN_H */
