/*
 * Wimble C ABI v1 (MIT License)
 *
 * Zero-overhead, zero-copy binary C ABI over Wimble's pure-Zig core.
 *
 * Handle & Concurrency Model (modeled after bmo.h):
 * - `WimbleReader`: immutable, lock-free, thread-safe for concurrent search,
 *   KNN, hybrid, stored-field lookup, and aggregation calls across threads.
 *   (`wimble_reader_refresh` mutates the reader and requires external sync.)
 * - `WimbleWorkspace`: mutable reusable per-thread / per-request scratch arena
 *   and flat output buffer (NOT thread-safe). Every returned slice (`WimbleHit*`,
 *   `WimbleStoredField*`, `WimbleTermBucket*`) borrows directly from `ws` with
 *   zero per-query malloc/free and stays valid until the next call using `ws`
 *   or `wimble_workspace_destroy(ws)`.
 * - `WimblePreparedQuery`: immutable compiled query bound to a `WimbleReader`
 *   snapshot; thread-safe for concurrent `wimble_search_prepared` calls. Must
 *   be destroyed before the reader that created it is refreshed or destroyed.
 * - `WimbleWriter`: exclusive single-writer handle (NOT thread-safe).
 */
#ifndef WIMBLE_H
#define WIMBLE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define WIMBLE_ABI_VERSION 1u

typedef enum WimbleStatus {
    WIMBLE_OK = 0,
    WIMBLE_ERR_INVALID_ARG = -1,
    WIMBLE_ERR_INVALID_SCHEMA = -2,
    WIMBLE_ERR_INVALID_DOCUMENT = -3,
    WIMBLE_ERR_INVALID_QUERY = -4,
    WIMBLE_ERR_UNKNOWN_FIELD = -5,
    WIMBLE_ERR_FIELD_TYPE_MISMATCH = -6,
    WIMBLE_ERR_IO = -7,
    WIMBLE_ERR_CORRUPT = -8,
    WIMBLE_ERR_OUT_OF_MEMORY = -9,
    WIMBLE_ERR_INTERNAL = -10
} WimbleStatus;

typedef enum WimbleFieldType {
    WIMBLE_FIELD_TEXT = 0,
    WIMBLE_FIELD_STRING = 1,
    WIMBLE_FIELD_U64 = 2,
    WIMBLE_FIELD_I64 = 3,
    WIMBLE_FIELD_F64 = 4,
    WIMBLE_FIELD_VECTOR = 5,
    WIMBLE_FIELD_BINARY = 6,
    WIMBLE_FIELD_DATE = 7,
    WIMBLE_FIELD_F32 = 8,
    WIMBLE_FIELD_BOOL = 9,
    WIMBLE_FIELD_JSON = 10,
    WIMBLE_FIELD_OTHER = 255
} WimbleFieldType;

typedef enum WimbleVectorKind {
    WIMBLE_VEC_DENSE = 0,
    WIMBLE_VEC_SPARSE = 1,
    WIMBLE_VEC_MULTI_DENSE = 2
} WimbleVectorKind;

typedef enum WimbleValueKind {
    WIMBLE_VAL_STRING = 0,   /* UTF-8 bytes (text or string field) */
    WIMBLE_VAL_U64 = 1,
    WIMBLE_VAL_I64 = 2,
    WIMBLE_VAL_F64 = 3,
    WIMBLE_VAL_F32 = 4,
    WIMBLE_VAL_BOOL = 5,
    WIMBLE_VAL_DATE_MICROS = 6,
    WIMBLE_VAL_BINARY = 7,
    WIMBLE_VAL_JSON = 8,
    WIMBLE_VAL_DENSE_F32 = 9,
    WIMBLE_VAL_SPARSE_F32 = 10,
    WIMBLE_VAL_MULTI_DENSE_F32 = 11
} WimbleValueKind;

typedef enum WimbleVectorMode {
    WIMBLE_VEC_MODE_AUTOMATIC = 0,
    WIMBLE_VEC_MODE_EXACT = 1,
    WIMBLE_VEC_MODE_ANN = 2
} WimbleVectorMode;

typedef struct WimbleWriter WimbleWriter;
typedef struct WimbleReader WimbleReader;
typedef struct WimbleWorkspace WimbleWorkspace;
typedef struct WimblePreparedQuery WimblePreparedQuery;

typedef struct WimbleHit {
    uint32_t segment;
    uint32_t doc_id;
    float    score;
} WimbleHit;

typedef struct WimbleFieldInfo {
    uint16_t    field_id;
    uint8_t     field_type;     /* WimbleFieldType */
    uint8_t     flags;          /* bit0: indexed, bit1: stored, bit2: fast, bit3: multi_valued */
    uint16_t    dimensions;     /* for dense vectors */
    uint8_t     vector_kind;    /* WimbleVectorKind */
    uint8_t     _reserved;
    const char *name_ptr;       /* NOT NUL-terminated; borrows from reader/writer */
    size_t      name_len;
} WimbleFieldInfo;

typedef struct WimbleFieldInput {
    uint16_t        field_id;
    uint8_t         kind;       /* WimbleValueKind */
    uint8_t         _reserved[5];
    /* Scalar / pointer payloads (tagged by `kind`): */
    const uint8_t  *bytes_ptr;  /* STRING, BINARY, JSON */
    size_t          bytes_len;
    const float    *f32_ptr;    /* DENSE_F32, SPARSE_F32, MULTI_DENSE_F32 values */
    const uint32_t *u32_ptr;    /* SPARSE_F32 indices */
    size_t          vec_len;    /* element count (rows * dim for MULTI_DENSE_F32) */
    uint64_t        u64_val;    /* U64, BOOL (0/1), or row count for MULTI_DENSE_F32 */
    int64_t         i64_val;    /* I64, DATE_MICROS */
    double          f64_val;    /* F64, F32 */
} WimbleFieldInput;

typedef struct WimbleDocInput {
    const WimbleFieldInput *fields;
    size_t                  field_count;
} WimbleDocInput;

typedef struct WimbleStoredField {
    uint16_t        field_id;
    uint8_t         kind;       /* WimbleValueKind */
    uint8_t         _reserved[5];
    const uint8_t  *bytes_ptr;  /* STRING, BINARY, JSON (borrows from ws) */
    size_t          bytes_len;
    const float    *f32_ptr;    /* DENSE_F32, SPARSE_F32, MULTI_DENSE_F32 values (borrows from ws) */
    const uint32_t *u32_ptr;    /* SPARSE_F32 indices (borrows from ws) */
    size_t          vec_len;    /* element count (rows * dim for MULTI_DENSE_F32) */
    uint64_t        u64_val;    /* U64, BOOL (0/1), or row count for MULTI_DENSE_F32 */
    int64_t         i64_val;
    double          f64_val;
} WimbleStoredField;

typedef struct WimbleTermBucket {
    const char *key_ptr;        /* NOT NUL-terminated; borrows from ws */
    size_t      key_len;
    uint64_t    count;
} WimbleTermBucket;

typedef struct WimbleNumericStats {
    uint64_t count;
    uint64_t matched_docs;
    uint64_t missing_docs;
    uint8_t  has_min_max;
    uint8_t  sum_kind;          /* 0=u64/unsigned, 1=i64/signed, 2=f64/float */
    uint8_t  _reserved[6];
    double   min_f64;
    double   max_f64;
    double   sum_f64;
    double   avg_f64;
    int64_t  min_i64;
    int64_t  max_i64;
    int64_t  sum_i64;
    uint64_t min_u64;
    uint64_t max_u64;
    uint64_t sum_u64;
} WimbleNumericStats;

/* Metadata & diagnostics */
uint32_t wimble_abi_version(void);
const char* wimble_version(void);
const char* wimble_status_message(int32_t status);
const char* wimble_last_error(void);
void wimble_string_free(char* str);

/* Reusable per-thread / per-request scratch workspace */
int32_t wimble_workspace_create(WimbleWorkspace** out_ws);
void wimble_workspace_destroy(WimbleWorkspace* ws);

/* Exclusive Writer lifecycle */
int32_t wimble_writer_create_json(
    const char* path,
    const char* schema_json,
    size_t schema_len,
    WimbleWriter** out_writer
);
int32_t wimble_writer_open(const char* path, WimbleWriter** out_writer);
void wimble_writer_destroy(WimbleWriter* writer);

uint16_t wimble_writer_field_count(const WimbleWriter* writer);
int32_t wimble_writer_field_id(const WimbleWriter* writer, const char* name, size_t name_len);
int32_t wimble_writer_field_info(const WimbleWriter* writer, uint16_t field_id, WimbleFieldInfo* out_info);
int32_t wimble_writer_schema_json(const WimbleWriter* writer, char** out_json);

/* Zero-copy binary ingest & mutations */
int32_t wimble_writer_add_doc(
    WimbleWriter* writer,
    WimbleWorkspace* ws,
    const WimbleFieldInput* fields,
    size_t field_count
);
int32_t wimble_writer_add_batch(
    WimbleWriter* writer,
    WimbleWorkspace* ws,
    const WimbleDocInput* docs,
    size_t doc_count,
    uint32_t threads
);
int32_t wimble_writer_update_doc(
    WimbleWriter* writer,
    WimbleWorkspace* ws,
    const char* key_field,
    size_t key_field_len,
    const char* key_value,
    size_t key_value_len,
    const WimbleFieldInput* fields,
    size_t field_count,
    uint64_t* out_deleted
);
int32_t wimble_writer_delete_term(
    WimbleWriter* writer,
    const char* field,
    size_t field_len,
    const char* term,
    size_t term_len,
    uint64_t* out_deleted
);
int32_t wimble_writer_delete_query(
    WimbleWriter* writer,
    WimbleWorkspace* ws,
    const char* query,
    size_t query_len,
    uint64_t* out_deleted
);
int32_t wimble_writer_commit(WimbleWriter* writer);
int32_t wimble_writer_rollback(WimbleWriter* writer);
int32_t wimble_writer_optimize(WimbleWriter* writer);

/* Immutable, lock-free concurrent Reader lifecycle */
int32_t wimble_reader_open(const char* path, WimbleReader** out_reader);
int32_t wimble_reader_refresh(WimbleReader* reader, uint8_t* out_changed);
void wimble_reader_destroy(WimbleReader* reader);

uint64_t wimble_reader_num_docs(const WimbleReader* reader);
uint64_t wimble_reader_num_segments(const WimbleReader* reader);
uint16_t wimble_reader_field_count(const WimbleReader* reader);
int32_t wimble_reader_field_id(const WimbleReader* reader, const char* name, size_t name_len);
int32_t wimble_reader_field_info(const WimbleReader* reader, uint16_t field_id, WimbleFieldInfo* out_info);
int32_t wimble_reader_schema_json(const WimbleReader* reader, char** out_json);

/* Prepared Query (compiled once against a reader snapshot, executed concurrently) */
int32_t wimble_query_prepare(
    const WimbleReader* reader,
    const char* query_ptr,
    size_t query_len,
    const char* filter_ptr,
    size_t filter_len,
    WimblePreparedQuery** out_query
);
void wimble_query_destroy(WimblePreparedQuery* query);

/* Zero-copy hot-path search, sort, count, vector KNN, sparse, hybrid */
int32_t wimble_search(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    const char* query_ptr,
    size_t query_len,
    const char* filter_ptr,
    size_t filter_len,
    uint32_t top_k,
    const WimbleHit** out_hits,
    size_t* out_count
);

int32_t wimble_search_prepared(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    const WimblePreparedQuery* query,
    uint32_t top_k,
    const WimbleHit** out_hits,
    size_t* out_count
);

int32_t wimble_search_sorted(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    const char* query_ptr,
    size_t query_len,
    const char* filter_ptr,
    size_t filter_len,
    uint16_t sort_field_id,
    uint8_t desc,
    uint32_t top_k,
    const WimbleHit** out_hits,
    size_t* out_count
);

int32_t wimble_count(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    const char* query_ptr,
    size_t query_len,
    const char* filter_ptr,
    size_t filter_len,
    uint64_t* out_total
);

int32_t wimble_count_prepared(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    const WimblePreparedQuery* query,
    uint64_t* out_total
);

int32_t wimble_knn_f32(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    uint16_t field_id,
    const float* vec_ptr,
    size_t dim,
    const char* filter_ptr,
    size_t filter_len,
    uint32_t top_k,
    uint8_t mode,
    const WimbleHit** out_hits,
    size_t* out_count
);

int32_t wimble_sparse_search(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    uint16_t field_id,
    const uint32_t* indices_ptr,
    const float* values_ptr,
    size_t len,
    const char* filter_ptr,
    size_t filter_len,
    uint32_t top_k,
    uint8_t mode,
    const WimbleHit** out_hits,
    size_t* out_count
);

int32_t wimble_multi_vector_search(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    uint16_t field_id,
    const float* vec_ptr,
    size_t rows,
    size_t dim,
    const char* filter_ptr,
    size_t filter_len,
    uint32_t top_k,
    uint8_t mode,
    const WimbleHit** out_hits,
    size_t* out_count
);

int32_t wimble_multi_vector_search_ex(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    uint16_t field_id,
    const float* vec_ptr,
    size_t rows,
    size_t dim,
    const char* filter_ptr,
    size_t filter_len,
    uint32_t top_k,
    uint8_t mode,
    uint32_t ef_search,
    uint16_t rescore_multiplier,
    const WimbleHit** out_hits,
    size_t* out_count
);

int32_t wimble_hybrid_f32(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    const char* query_ptr,
    size_t query_len,
    uint16_t field_id,
    const float* vec_ptr,
    size_t dim,
    const char* filter_ptr,
    size_t filter_len,
    uint32_t top_k,
    float rrf_k,
    float lexical_weight,
    float vector_weight,
    uint8_t mode,
    const WimbleHit** out_hits,
    size_t* out_count
);

int32_t wimble_hybrid_sparse_f32(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    const char* query_ptr,
    size_t query_len,
    uint16_t field_id,
    const uint32_t* indices_ptr,
    const float* values_ptr,
    size_t len,
    const char* filter_ptr,
    size_t filter_len,
    uint32_t top_k,
    float rrf_k,
    float lexical_weight,
    float vector_weight,
    uint8_t mode,
    const WimbleHit** out_hits,
    size_t* out_count
);

int32_t wimble_hybrid_multi_f32(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    const char* query_ptr,
    size_t query_len,
    uint16_t field_id,
    const float* vec_ptr,
    size_t rows,
    size_t dim,
    const char* filter_ptr,
    size_t filter_len,
    uint32_t top_k,
    float rrf_k,
    float lexical_weight,
    float vector_weight,
    uint8_t mode,
    const WimbleHit** out_hits,
    size_t* out_count
);

/* On-demand zero-copy stored document field retrieval (borrows from ws) */
int32_t wimble_doc_stored(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    uint32_t segment,
    uint32_t doc_id,
    const WimbleStoredField** out_fields,
    size_t* out_count
);

/* Exact binary aggregations */
int32_t wimble_agg_terms(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    const char* query_ptr,
    size_t query_len,
    const char* filter_ptr,
    size_t filter_len,
    uint16_t field_id,
    uint32_t limit,
    const WimbleTermBucket** out_buckets,
    size_t* out_count
);

int32_t wimble_agg_stats(
    const WimbleReader* reader,
    WimbleWorkspace* ws,
    const char* query_ptr,
    size_t query_len,
    const char* filter_ptr,
    size_t filter_len,
    uint16_t field_id,
    WimbleNumericStats* out_stats
);

/* Index integrity verification */
int32_t wimble_check(const char* path);

#ifdef __cplusplus
}
#endif

#endif /* WIMBLE_H */
