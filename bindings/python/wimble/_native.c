/*
 * Wimble CPython Stable ABI (cp311-abi3) native extension.
 *
 * Calls `include/wimble.h` binary C ABI directly:
 * - Zero JSON serialization/parsing on search, KNN, hybrid, stored-doc, and ingest hot paths.
 * - Zero-copy PEP 3118 buffer protocol (`PyObject_GetBuffer`) for C-contiguous float32/uint32
 *   vectors (NumPy ndarray, array('f'), memoryview).
 * - Per-reader freelist of reusable `WimbleWorkspace*` (zero steady-state malloc/free per query)
 *   protected by the GIL before/after `Py_BEGIN_ALLOW_THREADS`, enabling lock-free parallel
 *   searches across Python threads.
 * - Pre-interned field-name cache (`field_id -> PyObject* str`) for O(1) dict key creation
 *   and lookup.
 * - Lifetime & concurrency guards: `in_flight` counter prevents `close()`/`refresh()` UAF while
 *   threads hold no GIL; `PreparedQuery` holds a strong ref to `NativeReader` plus snapshot
 *   `generation` so refresh/close safely invalidates stale prepared queries.
 */

#define Py_LIMITED_API 0x030B0000
#define PY_SSIZE_T_CLEAN
#include <Python.h>

#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "wimble.h"

#define WIMBLE_MAX_WS_POOL 16

static PyObject *g_wimble_error_type = NULL;

/* -------------------------------------------------------------------------
 * Error reporting
 * ------------------------------------------------------------------------- */

static void raise_wimble_error(int32_t status, const char *detail) {
    const char *msg = detail;
    if (!msg || !msg[0]) {
        msg = wimble_last_error();
    }
    if (!msg || !msg[0]) {
        msg = wimble_status_message(status);
    }
    if (g_wimble_error_type != NULL) {
        PyObject *args = Py_BuildValue("(is)", (int)status, msg);
        if (args != NULL) {
            PyObject *exc = PyObject_CallObject(g_wimble_error_type, args);
            Py_DECREF(args);
            if (exc != NULL) {
                PyErr_SetObject(g_wimble_error_type, exc);
                Py_DECREF(exc);
                return;
            }
        }
    }
    PyErr_Format(PyExc_RuntimeError, "wimble error (%d): %s", (int)status, msg);
}

/* -------------------------------------------------------------------------
 * Cached schema table (shared by NativeWriter & NativeReader)
 * ------------------------------------------------------------------------- */

typedef struct CachedField {
    PyObject *name_obj;   /* owned str */
    uint16_t  field_id;
    uint8_t   field_type; /* WimbleFieldType */
    uint8_t   flags;      /* bit3: multi_valued */
    uint16_t  dimensions;
    uint8_t   vector_kind;
} CachedField;

typedef struct FieldCache {
    CachedField *fields;
    uint16_t     count;
    PyObject    *name_to_id; /* dict[str, int] */
} FieldCache;

static void field_cache_clear(FieldCache *fc) {
    if (fc->fields != NULL) {
        for (uint16_t i = 0; i < fc->count; i++) {
            Py_XDECREF(fc->fields[i].name_obj);
        }
        free(fc->fields);
        fc->fields = NULL;
    }
    fc->count = 0;
    Py_CLEAR(fc->name_to_id);
}

static int field_cache_populate_writer(FieldCache *fc, const WimbleWriter *w) {
    field_cache_clear(fc);
    uint16_t n = wimble_writer_field_count(w);
    fc->name_to_id = PyDict_New();
    if (!fc->name_to_id) return -1;
    if (n == 0) return 0;

    fc->fields = (CachedField *)calloc(n, sizeof(CachedField));
    if (!fc->fields) {
        PyErr_NoMemory();
        field_cache_clear(fc);
        return -1;
    }
    fc->count = n;

    for (uint16_t i = 0; i < n; i++) {
        WimbleFieldInfo info;
        int32_t st = wimble_writer_field_info(w, i, &info);
        if (st != WIMBLE_OK) {
            raise_wimble_error(st, NULL);
            field_cache_clear(fc);
            return -1;
        }
        PyObject *name = PyUnicode_FromStringAndSize(info.name_ptr, (Py_ssize_t)info.name_len);
        if (!name) {
            field_cache_clear(fc);
            return -1;
        }
        PyObject *id_obj = PyLong_FromUnsignedLong((unsigned long)i);
        if (!id_obj) {
            Py_DECREF(name);
            field_cache_clear(fc);
            return -1;
        }
        if (PyDict_SetItem(fc->name_to_id, name, id_obj) < 0) {
            Py_DECREF(id_obj);
            Py_DECREF(name);
            field_cache_clear(fc);
            return -1;
        }
        Py_DECREF(id_obj);
        fc->fields[i].name_obj = name;
        fc->fields[i].field_id = i;
        fc->fields[i].field_type = info.field_type;
        fc->fields[i].flags = info.flags;
        fc->fields[i].dimensions = info.dimensions;
        fc->fields[i].vector_kind = info.vector_kind;
    }
    return 0;
}

static int field_cache_populate_reader(FieldCache *fc, const WimbleReader *r) {
    field_cache_clear(fc);
    uint16_t n = wimble_reader_field_count(r);
    fc->name_to_id = PyDict_New();
    if (!fc->name_to_id) return -1;
    if (n == 0) return 0;

    fc->fields = (CachedField *)calloc(n, sizeof(CachedField));
    if (!fc->fields) {
        PyErr_NoMemory();
        field_cache_clear(fc);
        return -1;
    }
    fc->count = n;

    for (uint16_t i = 0; i < n; i++) {
        WimbleFieldInfo info;
        int32_t st = wimble_reader_field_info(r, i, &info);
        if (st != WIMBLE_OK) {
            raise_wimble_error(st, NULL);
            field_cache_clear(fc);
            return -1;
        }
        PyObject *name = PyUnicode_FromStringAndSize(info.name_ptr, (Py_ssize_t)info.name_len);
        if (!name) {
            field_cache_clear(fc);
            return -1;
        }
        PyObject *id_obj = PyLong_FromUnsignedLong((unsigned long)i);
        if (!id_obj) {
            Py_DECREF(name);
            field_cache_clear(fc);
            return -1;
        }
        if (PyDict_SetItem(fc->name_to_id, name, id_obj) < 0) {
            Py_DECREF(id_obj);
            Py_DECREF(name);
            field_cache_clear(fc);
            return -1;
        }
        Py_DECREF(id_obj);
        fc->fields[i].name_obj = name;
        fc->fields[i].field_id = i;
        fc->fields[i].field_type = info.field_type;
        fc->fields[i].flags = info.flags;
        fc->fields[i].dimensions = info.dimensions;
        fc->fields[i].vector_kind = info.vector_kind;
    }
    return 0;
}

/* -------------------------------------------------------------------------
 * Dynamic scratch buffers for zero-copy ingest / vector extraction
 * ------------------------------------------------------------------------- */

typedef struct PyBufList {
    Py_buffer *items;
    size_t     len;
    size_t     cap;
} PyBufList;

static int pybuflist_push(PyBufList *list, const Py_buffer *view) {
    if (list->len == list->cap) {
        size_t next = list->cap ? list->cap * 2 : 8;
        Py_buffer *n = (Py_buffer *)realloc(list->items, next * sizeof(Py_buffer));
        if (!n) {
            PyErr_NoMemory();
            return -1;
        }
        list->items = n;
        list->cap = next;
    }
    list->items[list->len++] = *view;
    return 0;
}

static void pybuflist_release_all(PyBufList *list) {
    for (size_t i = 0; i < list->len; i++) {
        PyBuffer_Release(&list->items[i]);
    }
    free(list->items);
    list->items = NULL;
    list->len = 0;
    list->cap = 0;
}

typedef struct FloatBuf {
    float *items;
    size_t len;
    size_t cap;
} FloatBuf;

static int floatbuf_reserve(FloatBuf *fb, size_t add, size_t *out_offset) {
    if (add > SIZE_MAX - fb->len) {
        PyErr_NoMemory();
        return -1;
    }
    size_t need = fb->len + add;
    if (need > fb->cap) {
        size_t next = fb->cap ? fb->cap * 2 : 64;
        while (next < need) {
            if (next > SIZE_MAX / 2) { next = need; break; }
            next *= 2;
        }
        float *n = (float *)realloc(fb->items, next * sizeof(float));
        if (!n) {
            PyErr_NoMemory();
            return -1;
        }
        fb->items = n;
        fb->cap = next;
    }
    *out_offset = fb->len;
    fb->len += add;
    return 0;
}

typedef struct U32Buf {
    uint32_t *items;
    size_t    len;
    size_t    cap;
} U32Buf;

static int u32buf_reserve(U32Buf *ub, size_t add, size_t *out_offset) {
    if (add > SIZE_MAX - ub->len) {
        PyErr_NoMemory();
        return -1;
    }
    size_t need = ub->len + add;
    if (need > ub->cap) {
        size_t next = ub->cap ? ub->cap * 2 : 64;
        while (next < need) {
            if (next > SIZE_MAX / 2) { next = need; break; }
            next *= 2;
        }
        uint32_t *n = (uint32_t *)realloc(ub->items, next * sizeof(uint32_t));
        if (!n) {
            PyErr_NoMemory();
            return -1;
        }
        ub->items = n;
        ub->cap = next;
    }
    *out_offset = ub->len;
    ub->len += add;
    return 0;
}

/* Deferred fixup for fields whose f32/u32 pointers live inside FloatBuf/U32Buf
 * (because realloc can relocate FloatBuf/U32Buf while collecting a batch). */
typedef struct IngestFieldRec {
    WimbleFieldInput inp;
    size_t           f32_off; /* SIZE_MAX means direct pointer (e.g. Py_buffer) */
    size_t           u32_off; /* SIZE_MAX means direct pointer (e.g. Py_buffer) */
} IngestFieldRec;

typedef struct IngestBatch {
    IngestFieldRec   *fields;
    size_t            fields_len;
    size_t            fields_cap;
    WimbleFieldInput *flat_fields;
    size_t           *doc_field_counts;
    WimbleDocInput   *docs;
    FloatBuf          f32s;
    U32Buf            u32s;
    PyBufList         bufs;
    PyObject        **pinned;
    size_t            pinned_len;
    size_t            pinned_cap;
} IngestBatch;

static int ingest_batch_pin(IngestBatch *b, PyObject *obj) {
    if (b->pinned_len == b->pinned_cap) {
        size_t next = b->pinned_cap ? b->pinned_cap * 2 : 16;
        PyObject **n = (PyObject **)realloc(b->pinned, next * sizeof(PyObject *));
        if (!n) {
            PyErr_NoMemory();
            return -1;
        }
        b->pinned = n;
        b->pinned_cap = next;
    }
    Py_INCREF(obj);
    b->pinned[b->pinned_len++] = obj;
    return 0;
}

static void ingest_batch_deinit(IngestBatch *b) {
    pybuflist_release_all(&b->bufs);
    for (size_t i = 0; i < b->pinned_len; i++) {
        Py_DECREF(b->pinned[i]);
    }
    free(b->pinned);
    free(b->fields);
    free(b->flat_fields);
    free(b->doc_field_counts);
    free(b->docs);
    free(b->f32s.items);
    free(b->u32s.items);
    memset(b, 0, sizeof(*b));
}

static int ingest_batch_push_field(IngestBatch *b, const IngestFieldRec *rec) {
    if (b->fields_len == b->fields_cap) {
        size_t next = b->fields_cap ? b->fields_cap * 2 : 32;
        IngestFieldRec *n = (IngestFieldRec *)realloc(b->fields, next * sizeof(IngestFieldRec));
        if (!n) {
            PyErr_NoMemory();
            return -1;
        }
        b->fields = n;
        b->fields_cap = next;
    }
    b->fields[b->fields_len++] = *rec;
    return 0;
}

/* Extract a 1-D float32 vector: zero-copy if C-contiguous float32 buffer, else copy into FloatBuf. */
static int extract_f32_vector(
    PyObject *obj,
    PyBufList *bufs,
    FloatBuf *fbuf,
    const float **out_direct_ptr,
    size_t *out_fbuf_off,
    size_t *out_len
) {
    *out_direct_ptr = NULL;
    *out_fbuf_off = SIZE_MAX;
    *out_len = 0;

    /* Fast path: PEP 3118 buffer protocol (NumPy float32 ndarray, array('f'), memoryview). */
    if (!PyUnicode_Check(obj) && !PyBytes_Check(obj)) {
        Py_buffer view;
        if (PyObject_GetBuffer(obj, &view, PyBUF_FORMAT | PyBUF_C_CONTIGUOUS) == 0) {
            if (view.ndim != 1) {
                PyBuffer_Release(&view);
                PyErr_SetString(PyExc_ValueError, "expected 1-D vector buffer");
                return -1;
            }
            if (view.itemsize == (Py_ssize_t)sizeof(float) &&
                view.format != NULL &&
                (strcmp(view.format, "f") == 0 || strcmp(view.format, "=f") == 0 || strcmp(view.format, "@f") == 0)) {
                size_t count = (size_t)(view.len / (Py_ssize_t)sizeof(float));
                if (pybuflist_push(bufs, &view) < 0) {
                    PyBuffer_Release(&view);
                    return -1;
                }
                *out_direct_ptr = (const float *)view.buf;
                *out_len = count;
                return 0;
            }
            /* Non-f32 buffer (e.g. float64 numpy array): fall through to sequence extraction. */
            PyBuffer_Release(&view);
        } else {
            PyErr_Clear();
        }
    }

    PyObject *seq = NULL;
    int is_list = PyList_Check(obj);
    int is_tuple = !is_list && PyTuple_Check(obj);
    if (!is_list && !is_tuple) {
        seq = PySequence_Tuple(obj);
        if (!seq) return -1;
        is_tuple = 1;
    } else {
        seq = obj;
    }

    Py_ssize_t n = is_list ? PyList_Size(seq) : PyTuple_Size(seq);
    if (n < 0) {
        if (seq != obj) Py_DECREF(seq);
        return -1;
    }
    size_t off = 0;
    if (n > 0) {
        if (floatbuf_reserve(fbuf, (size_t)n, &off) < 0) {
            if (seq != obj) Py_DECREF(seq);
            return -1;
        }
        float *dst = fbuf->items + off;
        for (Py_ssize_t i = 0; i < n; i++) {
            PyObject *item = is_list ? PyList_GetItem(seq, i) : PyTuple_GetItem(seq, i);
            double v = PyFloat_AsDouble(item);
            if (v == -1.0 && PyErr_Occurred()) {
                if (seq != obj) Py_DECREF(seq);
                return -1;
            }
            dst[i] = (float)v;
        }
        *out_fbuf_off = off;
    }
    if (seq != obj) Py_DECREF(seq);
    *out_len = (size_t)n;
    return 0;
}

/* Extract a 2-D float32 multi-vector matrix (rows, dim):
 *  - Zero-copy for 2-D C-contiguous float32 PEP 3118 buffers (NumPy ndarray, 2D memoryview).
 *  - Zero-copy for 1-D C-contiguous float32 buffers of length `rows * expected_dim` (array('f')).
 *  - Zero-copy for `(rows, flat_f32_buffer)` 2-tuples.
 *  - C-loop fallback into FloatBuf for nested 2-D sequences `[[...], ...]` or float64 arrays. */
static int extract_multi_f32_matrix(
    PyObject *obj,
    uint16_t expected_dim,
    PyBufList *bufs,
    FloatBuf *fbuf,
    const float **out_direct_ptr,
    size_t *out_fbuf_off,
    size_t *out_rows,
    size_t *out_dim
) {
    *out_direct_ptr = NULL;
    *out_fbuf_off = SIZE_MAX;
    *out_rows = 0;
    *out_dim = 0;

    if (PyTuple_Check(obj) && PyTuple_Size(obj) == 2 &&
        PyLong_Check(PyTuple_GetItem(obj, 0)) && !PyBool_Check(PyTuple_GetItem(obj, 0))) {
        unsigned long long r = PyLong_AsUnsignedLongLong(PyTuple_GetItem(obj, 0));
        if (r == (unsigned long long)-1 && PyErr_Occurred()) return -1;
        if (r == 0 || r > UINT32_MAX) {
            PyErr_SetString(PyExc_ValueError, "multi-vector row count must be in 1..UINT32_MAX");
            return -1;
        }
        size_t flat_len = 0;
        if (extract_f32_vector(PyTuple_GetItem(obj, 1), bufs, fbuf, out_direct_ptr, out_fbuf_off, &flat_len) < 0) {
            return -1;
        }
        if (flat_len == 0 || flat_len % (size_t)r != 0) {
            PyErr_SetString(PyExc_ValueError, "multi-vector flat buffer length is not divisible by rows");
            return -1;
        }
        size_t d = flat_len / (size_t)r;
        if (expected_dim != 0 && d != (size_t)expected_dim) {
            PyErr_SetString(PyExc_ValueError, "multi-vector dimension does not match field dimensions");
            return -1;
        }
        *out_rows = (size_t)r;
        *out_dim = d;
        return 0;
    }

    if (!PyUnicode_Check(obj) && !PyBytes_Check(obj)) {
        Py_buffer view;
        if (PyObject_GetBuffer(obj, &view, PyBUF_FORMAT | PyBUF_ND | PyBUF_C_CONTIGUOUS) == 0) {
            int is_f32 = (view.itemsize == (Py_ssize_t)sizeof(float) &&
                          view.format != NULL &&
                          (strcmp(view.format, "f") == 0 || strcmp(view.format, "=f") == 0 || strcmp(view.format, "@f") == 0));
            if (view.ndim == 2 && is_f32 && view.shape != NULL) {
                Py_ssize_t r = view.shape[0];
                Py_ssize_t d = view.shape[1];
                if (r <= 0 || d <= 0 || (unsigned long long)r > UINT32_MAX) {
                    PyBuffer_Release(&view);
                    PyErr_SetString(PyExc_ValueError, "2-D multi-vector buffer must have positive (rows, dim)");
                    return -1;
                }
                if (expected_dim != 0 && (size_t)d != (size_t)expected_dim) {
                    PyBuffer_Release(&view);
                    PyErr_SetString(PyExc_ValueError, "2-D multi-vector buffer dim does not match field dimensions");
                    return -1;
                }
                if (pybuflist_push(bufs, &view) < 0) {
                    PyBuffer_Release(&view);
                    return -1;
                }
                *out_direct_ptr = (const float *)view.buf;
                *out_rows = (size_t)r;
                *out_dim = (size_t)d;
                return 0;
            }
            if (view.ndim == 1 && is_f32 && expected_dim > 0) {
                size_t total = (size_t)(view.len / (Py_ssize_t)sizeof(float));
                if (total == 0 || total % (size_t)expected_dim != 0 || (total / (size_t)expected_dim) > UINT32_MAX) {
                    PyBuffer_Release(&view);
                    PyErr_SetString(PyExc_ValueError, "1-D multi-vector buffer length must be a positive multiple of field dimensions");
                    return -1;
                }
                if (pybuflist_push(bufs, &view) < 0) {
                    PyBuffer_Release(&view);
                    return -1;
                }
                *out_direct_ptr = (const float *)view.buf;
                *out_rows = total / (size_t)expected_dim;
                *out_dim = (size_t)expected_dim;
                return 0;
            }
            if (view.ndim != 2 && view.ndim != 1) {
                PyBuffer_Release(&view);
                PyErr_SetString(PyExc_ValueError, "expected 2-D (rows, dim) or 1-D flat multi-vector buffer");
                return -1;
            }
            PyBuffer_Release(&view);
        } else {
            PyErr_Clear();
        }
    }

    PyObject *rows_seq = NULL;
    int is_list = PyList_Check(obj);
    int is_tuple = !is_list && PyTuple_Check(obj);
    if (!is_list && !is_tuple) {
        rows_seq = PySequence_Tuple(obj);
        if (!rows_seq) return -1;
        is_tuple = 1;
    } else {
        rows_seq = obj;
    }

    Py_ssize_t nrows = is_list ? PyList_Size(rows_seq) : PyTuple_Size(rows_seq);
    if (nrows <= 0 || (unsigned long long)nrows > UINT32_MAX) {
        if (rows_seq != obj) Py_DECREF(rows_seq);
        PyErr_SetString(PyExc_ValueError, "multi-vector must contain at least 1 row");
        return -1;
    }

    size_t dim = expected_dim;
    size_t start_off = fbuf->len;

    for (Py_ssize_t r = 0; r < nrows; r++) {
        PyObject *row_obj = is_list ? PyList_GetItem(rows_seq, r) : PyTuple_GetItem(rows_seq, r);
        PyObject *rseq = NULL;
        int r_is_list = PyList_Check(row_obj);
        int r_is_tuple = !r_is_list && PyTuple_Check(row_obj);
        if (!r_is_list && !r_is_tuple) {
            rseq = PySequence_Tuple(row_obj);
            if (!rseq) {
                if (rows_seq != obj) Py_DECREF(rows_seq);
                return -1;
            }
            r_is_tuple = 1;
        } else {
            rseq = row_obj;
        }

        Py_ssize_t rlen = r_is_list ? PyList_Size(rseq) : PyTuple_Size(rseq);
        if (rlen <= 0) {
            if (rseq != row_obj) Py_DECREF(rseq);
            if (rows_seq != obj) Py_DECREF(rows_seq);
            PyErr_SetString(PyExc_ValueError, "multi-vector row must be non-empty");
            return -1;
        }
        if (dim == 0) {
            dim = (size_t)rlen;
            size_t total = 0;
            if ((size_t)nrows > SIZE_MAX / dim) {
                if (rseq != row_obj) Py_DECREF(rseq);
                if (rows_seq != obj) Py_DECREF(rows_seq);
                PyErr_NoMemory();
                return -1;
            }
            total = (size_t)nrows * dim;
            if (floatbuf_reserve(fbuf, total, &start_off) < 0) {
                if (rseq != row_obj) Py_DECREF(rseq);
                if (rows_seq != obj) Py_DECREF(rows_seq);
                return -1;
            }
        } else {
            if ((size_t)rlen != dim) {
                if (rseq != row_obj) Py_DECREF(rseq);
                if (rows_seq != obj) Py_DECREF(rows_seq);
                PyErr_SetString(PyExc_ValueError, "multi-vector row length does not match field dimensions");
                return -1;
            }
            if (r == 0) {
                if ((size_t)nrows > SIZE_MAX / dim) {
                    if (rseq != row_obj) Py_DECREF(rseq);
                    if (rows_seq != obj) Py_DECREF(rows_seq);
                    PyErr_NoMemory();
                    return -1;
                }
                if (floatbuf_reserve(fbuf, (size_t)nrows * dim, &start_off) < 0) {
                    if (rseq != row_obj) Py_DECREF(rseq);
                    if (rows_seq != obj) Py_DECREF(rows_seq);
                    return -1;
                }
            }
        }

        float *dst = fbuf->items + start_off + ((size_t)r * dim);
        for (Py_ssize_t d = 0; d < rlen; d++) {
            PyObject *item = r_is_list ? PyList_GetItem(rseq, d) : PyTuple_GetItem(rseq, d);
            double v = PyFloat_AsDouble(item);
            if (v == -1.0 && PyErr_Occurred()) {
                if (rseq != row_obj) Py_DECREF(rseq);
                if (rows_seq != obj) Py_DECREF(rows_seq);
                return -1;
            }
            dst[d] = (float)v;
        }
        if (rseq != row_obj) Py_DECREF(rseq);
    }

    if (rows_seq != obj) Py_DECREF(rows_seq);
    *out_fbuf_off = start_off;
    *out_rows = (size_t)nrows;
    *out_dim = dim;
    return 0;
}

/* Extract a 1-D uint32 index vector: zero-copy if C-contiguous uint32 buffer, else copy into U32Buf. */
static int extract_u32_vector(
    PyObject *obj,
    PyBufList *bufs,
    U32Buf *ubuf,
    const uint32_t **out_direct_ptr,
    size_t *out_ubuf_off,
    size_t *out_len
) {
    *out_direct_ptr = NULL;
    *out_ubuf_off = SIZE_MAX;
    *out_len = 0;

    if (!PyUnicode_Check(obj) && !PyBytes_Check(obj)) {
        Py_buffer view;
        if (PyObject_GetBuffer(obj, &view, PyBUF_FORMAT | PyBUF_C_CONTIGUOUS) == 0) {
            if (view.ndim != 1) {
                PyBuffer_Release(&view);
                PyErr_SetString(PyExc_ValueError, "expected 1-D vector buffer");
                return -1;
            }
            if (view.itemsize == (Py_ssize_t)sizeof(uint32_t) &&
                view.format != NULL &&
                (strcmp(view.format, "I") == 0 || strcmp(view.format, "=I") == 0 || strcmp(view.format, "@I") == 0 ||
                 strcmp(view.format, "L") == 0)) {
                size_t count = (size_t)(view.len / (Py_ssize_t)sizeof(uint32_t));
                if (pybuflist_push(bufs, &view) < 0) {
                    PyBuffer_Release(&view);
                    return -1;
                }
                *out_direct_ptr = (const uint32_t *)view.buf;
                *out_len = count;
                return 0;
            }
            PyBuffer_Release(&view);
        } else {
            PyErr_Clear();
        }
    }

    PyObject *seq = NULL;
    int is_list = PyList_Check(obj);
    int is_tuple = !is_list && PyTuple_Check(obj);
    if (!is_list && !is_tuple) {
        seq = PySequence_Tuple(obj);
        if (!seq) return -1;
        is_tuple = 1;
    } else {
        seq = obj;
    }

    Py_ssize_t n = is_list ? PyList_Size(seq) : PyTuple_Size(seq);
    if (n < 0) {
        if (seq != obj) Py_DECREF(seq);
        return -1;
    }
    size_t off = 0;
    if (n > 0) {
        if (u32buf_reserve(ubuf, (size_t)n, &off) < 0) {
            if (seq != obj) Py_DECREF(seq);
            return -1;
        }
        uint32_t *dst = ubuf->items + off;
        for (Py_ssize_t i = 0; i < n; i++) {
            PyObject *item = is_list ? PyList_GetItem(seq, i) : PyTuple_GetItem(seq, i);
            unsigned long long v = PyLong_AsUnsignedLongLong(item);
            if (v == (unsigned long long)-1 && PyErr_Occurred()) {
                if (seq != obj) Py_DECREF(seq);
                return -1;
            }
            if (v > UINT32_MAX) {
                if (seq != obj) Py_DECREF(seq);
                PyErr_SetString(PyExc_OverflowError, "sparse vector index exceeds uint32");
                return -1;
            }
            dst[i] = (uint32_t)v;
        }
        *out_ubuf_off = off;
    }
    if (seq != obj) Py_DECREF(seq);
    *out_len = (size_t)n;
    return 0;
}

static int encode_scalar_field(IngestBatch *b, const CachedField *cf, PyObject *val) {
    IngestFieldRec rec;
    memset(&rec, 0, sizeof(rec));
    rec.inp.field_id = cf->field_id;
    rec.f32_off = SIZE_MAX;
    rec.u32_off = SIZE_MAX;

    switch (cf->field_type) {
        case WIMBLE_FIELD_TEXT:
        case WIMBLE_FIELD_STRING: {
            if (!PyUnicode_Check(val)) {
                PyErr_SetString(PyExc_TypeError, "expected str for text/string field");
                return -1;
            }
            Py_ssize_t slen = 0;
            const char *s = PyUnicode_AsUTF8AndSize(val, &slen);
            if (!s) return -1;
            if (ingest_batch_pin(b, val) < 0) return -1;
            rec.inp.kind = WIMBLE_VAL_STRING;
            rec.inp.bytes_ptr = (const uint8_t *)s;
            rec.inp.bytes_len = (size_t)slen;
            return ingest_batch_push_field(b, &rec);
        }
        case WIMBLE_FIELD_U64: {
            if (PyBool_Check(val)) {
                PyErr_SetString(PyExc_TypeError, "expected non-negative int for u64 field");
                return -1;
            }
            unsigned long long u = PyLong_AsUnsignedLongLong(val);
            if (u == (unsigned long long)-1 && PyErr_Occurred()) return -1;
            rec.inp.kind = WIMBLE_VAL_U64;
            rec.inp.u64_val = (uint64_t)u;
            return ingest_batch_push_field(b, &rec);
        }
        case WIMBLE_FIELD_I64:
        case WIMBLE_FIELD_DATE: {
            if (PyBool_Check(val)) {
                PyErr_SetString(PyExc_TypeError, "expected int for i64/date field");
                return -1;
            }
            long long iv = PyLong_AsLongLong(val);
            if (iv == -1 && PyErr_Occurred()) return -1;
            rec.inp.kind = (cf->field_type == WIMBLE_FIELD_DATE) ? WIMBLE_VAL_DATE_MICROS : WIMBLE_VAL_I64;
            rec.inp.i64_val = (int64_t)iv;
            return ingest_batch_push_field(b, &rec);
        }
        case WIMBLE_FIELD_F64:
        case WIMBLE_FIELD_F32: {
            double dv = PyFloat_AsDouble(val);
            if (dv == -1.0 && PyErr_Occurred()) return -1;
            rec.inp.kind = (cf->field_type == WIMBLE_FIELD_F32) ? WIMBLE_VAL_F32 : WIMBLE_VAL_F64;
            rec.inp.f64_val = dv;
            return ingest_batch_push_field(b, &rec);
        }
        case WIMBLE_FIELD_BOOL: {
            int bv = PyObject_IsTrue(val);
            if (bv < 0) return -1;
            rec.inp.kind = WIMBLE_VAL_BOOL;
            rec.inp.u64_val = (uint64_t)(bv ? 1 : 0);
            return ingest_batch_push_field(b, &rec);
        }
        case WIMBLE_FIELD_BINARY: {
            Py_buffer view;
            if (PyObject_GetBuffer(val, &view, PyBUF_SIMPLE) < 0) return -1;
            if (pybuflist_push(&b->bufs, &view) < 0) {
                PyBuffer_Release(&view);
                return -1;
            }
            rec.inp.kind = WIMBLE_VAL_BINARY;
            rec.inp.bytes_ptr = (const uint8_t *)view.buf;
            rec.inp.bytes_len = (size_t)view.len;
            return ingest_batch_push_field(b, &rec);
        }
        case WIMBLE_FIELD_JSON: {
            if (PyUnicode_Check(val)) {
                Py_ssize_t slen = 0;
                const char *s = PyUnicode_AsUTF8AndSize(val, &slen);
                if (!s) return -1;
                if (ingest_batch_pin(b, val) < 0) return -1;
                rec.inp.kind = WIMBLE_VAL_JSON;
                rec.inp.bytes_ptr = (const uint8_t *)s;
                rec.inp.bytes_len = (size_t)slen;
                return ingest_batch_push_field(b, &rec);
            }
            Py_buffer view;
            if (PyObject_GetBuffer(val, &view, PyBUF_SIMPLE) < 0) return -1;
            if (pybuflist_push(&b->bufs, &view) < 0) {
                PyBuffer_Release(&view);
                return -1;
            }
            rec.inp.kind = WIMBLE_VAL_JSON;
            rec.inp.bytes_ptr = (const uint8_t *)view.buf;
            rec.inp.bytes_len = (size_t)view.len;
            return ingest_batch_push_field(b, &rec);
        }
        case WIMBLE_FIELD_VECTOR: {
            if (cf->vector_kind == WIMBLE_VEC_SPARSE) {
                PyObject *idx_obj = NULL;
                PyObject *val_obj = NULL;
                if (PyDict_Check(val)) {
                    idx_obj = PyDict_GetItemString(val, "indices");
                    val_obj = PyDict_GetItemString(val, "values");
                } else if (PyTuple_Check(val) && PyTuple_Size(val) == 2) {
                    idx_obj = PyTuple_GetItem(val, 0);
                    val_obj = PyTuple_GetItem(val, 1);
                }
                if (!idx_obj || !val_obj) {
                    PyErr_SetString(PyExc_TypeError, "sparse vector must be {'indices': ..., 'values': ...} or (indices, values)");
                    return -1;
                }
                const uint32_t *u_direct = NULL;
                size_t u_off = SIZE_MAX, u_len = 0;
                const float *f_direct = NULL;
                size_t f_off = SIZE_MAX, f_len = 0;
                if (extract_u32_vector(idx_obj, &b->bufs, &b->u32s, &u_direct, &u_off, &u_len) < 0) return -1;
                if (extract_f32_vector(val_obj, &b->bufs, &b->f32s, &f_direct, &f_off, &f_len) < 0) return -1;
                if (u_len != f_len) {
                    PyErr_SetString(PyExc_ValueError, "sparse vector indices and values length mismatch");
                    return -1;
                }
                rec.inp.kind = WIMBLE_VAL_SPARSE_F32;
                rec.inp.u32_ptr = u_direct;
                rec.inp.f32_ptr = f_direct;
                rec.inp.vec_len = u_len;
                rec.u32_off = u_off;
                rec.f32_off = f_off;
                return ingest_batch_push_field(b, &rec);
            } else if (cf->vector_kind == WIMBLE_VEC_MULTI_DENSE) {
                const float *f_direct = NULL;
                size_t f_off = SIZE_MAX, rows = 0, dim = 0;
                if (extract_multi_f32_matrix(val, cf->dimensions, &b->bufs, &b->f32s, &f_direct, &f_off, &rows, &dim) < 0) return -1;
                rec.inp.kind = WIMBLE_VAL_MULTI_DENSE_F32;
                rec.inp.f32_ptr = f_direct;
                rec.inp.vec_len = rows * dim;
                rec.inp.u64_val = (uint64_t)rows;
                rec.f32_off = f_off;
                return ingest_batch_push_field(b, &rec);
            } else {
                const float *f_direct = NULL;
                size_t f_off = SIZE_MAX, f_len = 0;
                if (extract_f32_vector(val, &b->bufs, &b->f32s, &f_direct, &f_off, &f_len) < 0) return -1;
                rec.inp.kind = WIMBLE_VAL_DENSE_F32;
                rec.inp.f32_ptr = f_direct;
                rec.inp.vec_len = f_len;
                rec.f32_off = f_off;
                return ingest_batch_push_field(b, &rec);
            }
        }
        default:
            raise_wimble_error(WIMBLE_ERR_FIELD_TYPE_MISMATCH, "unsupported field type");
            return -1;
    }
}

static int encode_doc_dict(IngestBatch *b, const FieldCache *fc, PyObject *doc, size_t *out_field_count) {
    if (!PyDict_Check(doc)) {
        PyErr_SetString(PyExc_TypeError, "document must be a dict");
        return -1;
    }
    size_t start_len = b->fields_len;
    Py_ssize_t pos = 0;
    PyObject *key = NULL;
    PyObject *val = NULL;
    while (PyDict_Next(doc, &pos, &key, &val)) {
        if (val == Py_None) continue;
        PyObject *id_obj = PyDict_GetItemWithError(fc->name_to_id, key);
        if (!id_obj) {
            if (!PyErr_Occurred()) {
                raise_wimble_error(WIMBLE_ERR_UNKNOWN_FIELD, "unknown field name");
            }
            return -1;
        }
        unsigned long fid = PyLong_AsUnsignedLong(id_obj);
        if (fid >= fc->count) {
            raise_wimble_error(WIMBLE_ERR_UNKNOWN_FIELD, "unknown field id");
            return -1;
        }
        const CachedField *cf = &fc->fields[fid];
        if (cf->field_type != WIMBLE_FIELD_VECTOR && (PyList_Check(val) || PyTuple_Check(val))) {
            int is_list = PyList_Check(val);
            Py_ssize_t n = is_list ? PyList_Size(val) : PyTuple_Size(val);
            for (Py_ssize_t i = 0; i < n; i++) {
                PyObject *elem = is_list ? PyList_GetItem(val, i) : PyTuple_GetItem(val, i);
                if (elem == Py_None) continue;
                if (encode_scalar_field(b, cf, elem) < 0) return -1;
            }
        } else {
            if (encode_scalar_field(b, cf, val) < 0) return -1;
        }
    }
    *out_field_count = b->fields_len - start_len;
    return 0;
}

static int ingest_batch_finalize(IngestBatch *b, size_t doc_count) {
    if (b->fields_len > 0) {
        b->flat_fields = (WimbleFieldInput *)malloc(b->fields_len * sizeof(WimbleFieldInput));
        if (!b->flat_fields) {
            PyErr_NoMemory();
            return -1;
        }
        for (size_t i = 0; i < b->fields_len; i++) {
            WimbleFieldInput inp = b->fields[i].inp;
            if (b->fields[i].f32_off != SIZE_MAX) {
                inp.f32_ptr = b->f32s.items + b->fields[i].f32_off;
            }
            if (b->fields[i].u32_off != SIZE_MAX) {
                inp.u32_ptr = b->u32s.items + b->fields[i].u32_off;
            }
            b->flat_fields[i] = inp;
        }
    }
    if (doc_count > 0 && b->doc_field_counts != NULL) {
        b->docs = (WimbleDocInput *)malloc(doc_count * sizeof(WimbleDocInput));
        if (!b->docs) {
            PyErr_NoMemory();
            return -1;
        }
        size_t cursor = 0;
        for (size_t i = 0; i < doc_count; i++) {
            size_t fc = b->doc_field_counts[i];
            b->docs[i].fields = (fc > 0) ? (b->flat_fields + cursor) : NULL;
            b->docs[i].field_count = fc;
            cursor += fc;
        }
    }
    return 0;
}

/* -------------------------------------------------------------------------
 * Stored-field decoding (zero JSON, pre-interned field-name keys)
 * ------------------------------------------------------------------------- */

static PyObject *decode_stored_value(const WimbleStoredField *sf) {
    switch (sf->kind) {
        case WIMBLE_VAL_STRING:
        case WIMBLE_VAL_JSON:
            return PyUnicode_FromStringAndSize(
                sf->bytes_ptr ? (const char *)sf->bytes_ptr : "",
                (Py_ssize_t)sf->bytes_len
            );
        case WIMBLE_VAL_BINARY:
            return PyBytes_FromStringAndSize(
                sf->bytes_ptr ? (const char *)sf->bytes_ptr : "",
                (Py_ssize_t)sf->bytes_len
            );
        case WIMBLE_VAL_U64:
            return PyLong_FromUnsignedLongLong((unsigned long long)sf->u64_val);
        case WIMBLE_VAL_I64:
        case WIMBLE_VAL_DATE_MICROS:
            return PyLong_FromLongLong((long long)sf->i64_val);
        case WIMBLE_VAL_F64:
        case WIMBLE_VAL_F32:
            return PyFloat_FromDouble(sf->f64_val);
        case WIMBLE_VAL_BOOL:
            return PyBool_FromLong(sf->u64_val ? 1 : 0);
        case WIMBLE_VAL_DENSE_F32: {
            PyObject *lst = PyList_New((Py_ssize_t)sf->vec_len);
            if (!lst) return NULL;
            for (size_t i = 0; i < sf->vec_len; i++) {
                PyObject *fv = PyFloat_FromDouble((double)sf->f32_ptr[i]);
                if (!fv) { Py_DECREF(lst); return NULL; }
                PyList_SetItem(lst, (Py_ssize_t)i, fv);
            }
            return lst;
        }
        case WIMBLE_VAL_SPARSE_F32: {
            PyObject *idx_list = PyList_New((Py_ssize_t)sf->vec_len);
            PyObject *val_list = PyList_New((Py_ssize_t)sf->vec_len);
            if (!idx_list || !val_list) {
                Py_XDECREF(idx_list);
                Py_XDECREF(val_list);
                return NULL;
            }
            for (size_t i = 0; i < sf->vec_len; i++) {
                PyObject *iv = PyLong_FromUnsignedLong((unsigned long)sf->u32_ptr[i]);
                PyObject *fv = PyFloat_FromDouble((double)sf->f32_ptr[i]);
                if (!iv || !fv) {
                    Py_XDECREF(iv);
                    Py_XDECREF(fv);
                    Py_DECREF(idx_list);
                    Py_DECREF(val_list);
                    return NULL;
                }
                PyList_SetItem(idx_list, (Py_ssize_t)i, iv);
                PyList_SetItem(val_list, (Py_ssize_t)i, fv);
            }
            PyObject *d = PyDict_New();
            if (!d) {
                Py_DECREF(idx_list);
                Py_DECREF(val_list);
                return NULL;
            }
            if (PyDict_SetItemString(d, "indices", idx_list) < 0 ||
                PyDict_SetItemString(d, "values", val_list) < 0) {
                Py_DECREF(d);
                Py_DECREF(idx_list);
                Py_DECREF(val_list);
                return NULL;
            }
            Py_DECREF(idx_list);
            Py_DECREF(val_list);
            return d;
        }
        case WIMBLE_VAL_MULTI_DENSE_F32: {
            size_t rows = (size_t)sf->u64_val;
            size_t dim = (rows > 0) ? (sf->vec_len / rows) : 0;
            PyObject *outer = PyList_New((Py_ssize_t)rows);
            if (!outer) return NULL;
            for (size_t r = 0; r < rows; r++) {
                PyObject *row_lst = PyList_New((Py_ssize_t)dim);
                if (!row_lst) {
                    Py_DECREF(outer);
                    return NULL;
                }
                const float *base = sf->f32_ptr + (r * dim);
                for (size_t d = 0; d < dim; d++) {
                    PyObject *fv = PyFloat_FromDouble((double)base[d]);
                    if (!fv) {
                        Py_DECREF(row_lst);
                        Py_DECREF(outer);
                        return NULL;
                    }
                    PyList_SetItem(row_lst, (Py_ssize_t)d, fv);
                }
                PyList_SetItem(outer, (Py_ssize_t)r, row_lst);
            }
            return outer;
        }
        default:
            Py_RETURN_NONE;
    }
}

static PyObject *decode_stored_fields_dict(
    const FieldCache *fc,
    const WimbleStoredField *fields,
    size_t count
) {
    PyObject *dict = PyDict_New();
    if (!dict) return NULL;

    for (size_t i = 0; i < count; i++) {
        const WimbleStoredField *sf = &fields[i];
        if (sf->field_id >= fc->count) continue;
        const CachedField *cf = &fc->fields[sf->field_id];
        PyObject *key = cf->name_obj;
        PyObject *val = decode_stored_value(sf);
        if (!val) {
            Py_DECREF(dict);
            return NULL;
        }
        int is_mv = (cf->flags & 8) != 0;
        PyObject *existing = PyDict_GetItemWithError(dict, key);
        if (!existing && PyErr_Occurred()) {
            Py_DECREF(val);
            Py_DECREF(dict);
            return NULL;
        }
        if (is_mv) {
            if (!existing) {
                PyObject *lst = PyList_New(1);
                if (!lst) {
                    Py_DECREF(val);
                    Py_DECREF(dict);
                    return NULL;
                }
                PyList_SetItem(lst, 0, val);
                if (PyDict_SetItem(dict, key, lst) < 0) {
                    Py_DECREF(lst);
                    Py_DECREF(dict);
                    return NULL;
                }
                Py_DECREF(lst);
            } else {
                int rc = PyList_Append(existing, val);
                Py_DECREF(val);
                if (rc < 0) {
                    Py_DECREF(dict);
                    return NULL;
                }
            }
        } else {
            if (!existing) {
                if (PyDict_SetItem(dict, key, val) < 0) {
                    Py_DECREF(val);
                    Py_DECREF(dict);
                    return NULL;
                }
                Py_DECREF(val);
            } else if (PyList_Check(existing)) {
                int rc = PyList_Append(existing, val);
                Py_DECREF(val);
                if (rc < 0) {
                    Py_DECREF(dict);
                    return NULL;
                }
            } else {
                PyObject *lst = PyList_New(2);
                if (!lst) {
                    Py_DECREF(val);
                    Py_DECREF(dict);
                    return NULL;
                }
                Py_INCREF(existing);
                PyList_SetItem(lst, 0, existing);
                PyList_SetItem(lst, 1, val);
                if (PyDict_SetItem(dict, key, lst) < 0) {
                    Py_DECREF(lst);
                    Py_DECREF(dict);
                    return NULL;
                }
                Py_DECREF(lst);
            }
        }
    }
    return dict;
}

/* -------------------------------------------------------------------------
 * NativeWriter
 * ------------------------------------------------------------------------- */

typedef struct NativeWriterObject {
    PyObject_HEAD
    WimbleWriter    *writer;
    WimbleWorkspace *ws;
    FieldCache       cache;
    int              in_flight;
} NativeWriterObject;

static PyTypeObject *g_writer_type = NULL;

static int writer_require_open(NativeWriterObject *self) {
    if (!self->writer) {
        PyErr_SetString(PyExc_RuntimeError, "Writer is closed");
        return -1;
    }
    if (self->in_flight > 0) {
        PyErr_SetString(PyExc_RuntimeError, "Writer does not allow concurrent operations");
        return -1;
    }
    return 0;
}

static void NativeWriter_dealloc(NativeWriterObject *self) {
    if (self->writer) {
        wimble_writer_destroy(self->writer);
        self->writer = NULL;
    }
    if (self->ws) {
        wimble_workspace_destroy(self->ws);
        self->ws = NULL;
    }
    field_cache_clear(&self->cache);
    PyTypeObject *tp = Py_TYPE((PyObject *)self);
    freefunc tp_free = (freefunc)PyType_GetSlot(tp, Py_tp_free);
    tp_free((PyObject *)self);
    Py_DECREF(tp);
}

static PyObject *writer_make(WimbleWriter *w) {
    allocfunc tp_alloc = (allocfunc)PyType_GetSlot(g_writer_type, Py_tp_alloc);
    NativeWriterObject *self = (NativeWriterObject *)tp_alloc(g_writer_type, 0);
    if (!self) {
        wimble_writer_destroy(w);
        return NULL;
    }
    self->writer = w;
    self->ws = NULL;
    memset(&self->cache, 0, sizeof(self->cache));
    self->in_flight = 0;

    int32_t st = wimble_workspace_create(&self->ws);
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        Py_DECREF(self);
        return NULL;
    }
    if (field_cache_populate_writer(&self->cache, w) < 0) {
        Py_DECREF(self);
        return NULL;
    }
    return (PyObject *)self;
}

static PyObject *NativeWriter_create(PyObject *cls, PyObject *args) {
    (void)cls;
    const char *path = NULL;
    const char *schema_ptr = NULL;
    Py_ssize_t schema_len = 0;
    if (!PyArg_ParseTuple(args, "ss#", &path, &schema_ptr, &schema_len)) return NULL;

    WimbleWriter *w = NULL;
    int32_t st;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_writer_create_json(path, schema_ptr, (size_t)schema_len, &w);
    Py_END_ALLOW_THREADS
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    return writer_make(w);
}

static PyObject *NativeWriter_open(PyObject *cls, PyObject *args) {
    (void)cls;
    const char *path = NULL;
    if (!PyArg_ParseTuple(args, "s", &path)) return NULL;

    WimbleWriter *w = NULL;
    int32_t st;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_writer_open(path, &w);
    Py_END_ALLOW_THREADS
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    return writer_make(w);
}

static PyObject *NativeWriter_close(NativeWriterObject *self, PyObject *Py_UNUSED(ignored)) {
    if (self->in_flight > 0) {
        PyErr_SetString(PyExc_RuntimeError, "cannot close Writer while an operation is in flight");
        return NULL;
    }
    if (self->writer) {
        WimbleWriter *w = self->writer;
        self->writer = NULL;
        Py_BEGIN_ALLOW_THREADS
        wimble_writer_destroy(w);
        Py_END_ALLOW_THREADS
    }
    if (self->ws) {
        wimble_workspace_destroy(self->ws);
        self->ws = NULL;
    }
    field_cache_clear(&self->cache);
    Py_RETURN_NONE;
}

static PyObject *NativeWriter_add(NativeWriterObject *self, PyObject *args) {
    PyObject *doc = NULL;
    if (!PyArg_ParseTuple(args, "O", &doc)) return NULL;
    if (writer_require_open(self) < 0) return NULL;

    IngestBatch batch;
    memset(&batch, 0, sizeof(batch));
    size_t fc = 0;
    if (encode_doc_dict(&batch, &self->cache, doc, &fc) < 0 ||
        ingest_batch_finalize(&batch, 0) < 0) {
        ingest_batch_deinit(&batch);
        return NULL;
    }

    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_writer_add_doc(self->writer, self->ws, batch.flat_fields, fc);
    Py_END_ALLOW_THREADS
    self->in_flight--;
    ingest_batch_deinit(&batch);

    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    Py_RETURN_NONE;
}

static PyObject *NativeWriter_add_many(NativeWriterObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {"docs", "threads", NULL};
    PyObject *docs_obj = NULL;
    unsigned int threads = 1;
    if (!PyArg_ParseTupleAndKeywords(args, kwds, "O|I", kwlist, &docs_obj, &threads)) return NULL;
    if (writer_require_open(self) < 0) return NULL;

    PyObject *seq = NULL;
    int is_list = PyList_Check(docs_obj);
    int is_tuple = !is_list && PyTuple_Check(docs_obj);
    if (!is_list && !is_tuple) {
        seq = PySequence_Tuple(docs_obj);
        if (!seq) return NULL;
        is_tuple = 1;
    } else {
        seq = docs_obj;
    }

    Py_ssize_t doc_count = is_list ? PyList_Size(seq) : PyTuple_Size(seq);
    if (doc_count <= 0) {
        if (seq != docs_obj) Py_DECREF(seq);
        return PyLong_FromUnsignedLongLong(0);
    }

    IngestBatch batch;
    memset(&batch, 0, sizeof(batch));
    batch.doc_field_counts = (size_t *)malloc((size_t)doc_count * sizeof(size_t));
    if (!batch.doc_field_counts) {
        if (seq != docs_obj) Py_DECREF(seq);
        return PyErr_NoMemory();
    }

    for (Py_ssize_t i = 0; i < doc_count; i++) {
        PyObject *d = is_list ? PyList_GetItem(seq, i) : PyTuple_GetItem(seq, i);
        size_t fc = 0;
        if (encode_doc_dict(&batch, &self->cache, d, &fc) < 0) {
            ingest_batch_deinit(&batch);
            if (seq != docs_obj) Py_DECREF(seq);
            return NULL;
        }
        batch.doc_field_counts[i] = fc;
    }

    if (ingest_batch_finalize(&batch, (size_t)doc_count) < 0) {
        ingest_batch_deinit(&batch);
        if (seq != docs_obj) Py_DECREF(seq);
        return NULL;
    }

    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_writer_add_batch(self->writer, self->ws, batch.docs, (size_t)doc_count, (uint32_t)threads);
    Py_END_ALLOW_THREADS
    self->in_flight--;

    ingest_batch_deinit(&batch);
    if (seq != docs_obj) Py_DECREF(seq);

    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    return PyLong_FromSsize_t(doc_count);
}

static PyObject *NativeWriter_update(NativeWriterObject *self, PyObject *args) {
    const char *kf = NULL, *kv = NULL;
    Py_ssize_t kf_len = 0, kv_len = 0;
    PyObject *doc = NULL;
    if (!PyArg_ParseTuple(args, "s#s#O", &kf, &kf_len, &kv, &kv_len, &doc)) return NULL;
    if (writer_require_open(self) < 0) return NULL;

    IngestBatch batch;
    memset(&batch, 0, sizeof(batch));
    size_t fc = 0;
    if (encode_doc_dict(&batch, &self->cache, doc, &fc) < 0 ||
        ingest_batch_finalize(&batch, 0) < 0) {
        ingest_batch_deinit(&batch);
        return NULL;
    }

    uint64_t deleted = 0;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_writer_update_doc(
        self->writer, self->ws,
        kf, (size_t)kf_len,
        kv, (size_t)kv_len,
        batch.flat_fields, fc,
        &deleted
    );
    Py_END_ALLOW_THREADS
    self->in_flight--;
    ingest_batch_deinit(&batch);

    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    return PyLong_FromUnsignedLongLong((unsigned long long)deleted);
}

static PyObject *NativeWriter_delete_term(NativeWriterObject *self, PyObject *args) {
    const char *field = NULL, *term = NULL;
    Py_ssize_t field_len = 0, term_len = 0;
    if (!PyArg_ParseTuple(args, "s#s#", &field, &field_len, &term, &term_len)) return NULL;
    if (writer_require_open(self) < 0) return NULL;

    uint64_t deleted = 0;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_writer_delete_term(self->writer, field, (size_t)field_len, term, (size_t)term_len, &deleted);
    Py_END_ALLOW_THREADS
    self->in_flight--;

    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    return PyLong_FromUnsignedLongLong((unsigned long long)deleted);
}

static PyObject *NativeWriter_delete_query(NativeWriterObject *self, PyObject *args) {
    const char *query = NULL;
    Py_ssize_t query_len = 0;
    if (!PyArg_ParseTuple(args, "s#", &query, &query_len)) return NULL;
    if (writer_require_open(self) < 0) return NULL;

    uint64_t deleted = 0;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_writer_delete_query(self->writer, self->ws, query, (size_t)query_len, &deleted);
    Py_END_ALLOW_THREADS
    self->in_flight--;

    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    return PyLong_FromUnsignedLongLong((unsigned long long)deleted);
}

static PyObject *NativeWriter_commit(NativeWriterObject *self, PyObject *Py_UNUSED(ignored)) {
    if (writer_require_open(self) < 0) return NULL;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_writer_commit(self->writer);
    Py_END_ALLOW_THREADS
    self->in_flight--;
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    Py_RETURN_NONE;
}

static PyObject *NativeWriter_rollback(NativeWriterObject *self, PyObject *Py_UNUSED(ignored)) {
    if (writer_require_open(self) < 0) return NULL;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_writer_rollback(self->writer);
    Py_END_ALLOW_THREADS
    self->in_flight--;
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    Py_RETURN_NONE;
}

static PyObject *NativeWriter_optimize(NativeWriterObject *self, PyObject *Py_UNUSED(ignored)) {
    if (writer_require_open(self) < 0) return NULL;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_writer_optimize(self->writer);
    Py_END_ALLOW_THREADS
    self->in_flight--;
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    Py_RETURN_NONE;
}

static PyObject *NativeWriter_field_id(NativeWriterObject *self, PyObject *args) {
    const char *name = NULL;
    Py_ssize_t len = 0;
    if (!PyArg_ParseTuple(args, "s#", &name, &len)) return NULL;
    if (writer_require_open(self) < 0) return NULL;
    int32_t fid = wimble_writer_field_id(self->writer, name, (size_t)len);
    if (fid < 0) {
        raise_wimble_error(fid, NULL);
        return NULL;
    }
    return PyLong_FromLong((long)fid);
}

static PyObject *NativeWriter_schema_json(NativeWriterObject *self, PyObject *Py_UNUSED(ignored)) {
    if (writer_require_open(self) < 0) return NULL;
    char *json = NULL;
    int32_t st = wimble_writer_schema_json(self->writer, &json);
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    PyObject *res = PyUnicode_FromString(json ? json : "{}");
    wimble_string_free(json);
    return res;
}

static PyMethodDef NativeWriter_methods[] = {
    {"create", (PyCFunction)NativeWriter_create, METH_VARARGS | METH_CLASS, "Create a new index writer."},
    {"open", (PyCFunction)NativeWriter_open, METH_VARARGS | METH_CLASS, "Open an existing index writer."},
    {"close", (PyCFunction)NativeWriter_close, METH_NOARGS, "Close the writer and release the write lock."},
    {"add", (PyCFunction)NativeWriter_add, METH_VARARGS, "Add a single document dict."},
    {"add_many", (PyCFunction)(void (*)(void))NativeWriter_add_many, METH_VARARGS | METH_KEYWORDS, "Add a batch of document dicts."},
    {"update", (PyCFunction)NativeWriter_update, METH_VARARGS, "Atomically replace documents by key field/value."},
    {"delete_term", (PyCFunction)NativeWriter_delete_term, METH_VARARGS, "Delete documents matching field term."},
    {"delete_query", (PyCFunction)NativeWriter_delete_query, METH_VARARGS, "Delete documents matching query."},
    {"commit", (PyCFunction)NativeWriter_commit, METH_NOARGS, "Commit buffered writes."},
    {"rollback", (PyCFunction)NativeWriter_rollback, METH_NOARGS, "Rollback uncommitted writes."},
    {"optimize", (PyCFunction)NativeWriter_optimize, METH_NOARGS, "Merge segments and reclaim tombstones."},
    {"field_id", (PyCFunction)NativeWriter_field_id, METH_VARARGS, "Resolve a field name to its numeric id."},
    {"schema_json", (PyCFunction)NativeWriter_schema_json, METH_NOARGS, "Return schema JSON."},
    {NULL, NULL, 0, NULL}
};

static PyType_Slot NativeWriter_slots[] = {
    {Py_tp_dealloc, (void *)NativeWriter_dealloc},
    {Py_tp_methods, NativeWriter_methods},
    {0, NULL}
};

static PyType_Spec NativeWriter_spec = {
    "wimble._native.NativeWriter",
    sizeof(NativeWriterObject),
    0,
    Py_TPFLAGS_DEFAULT,
    NativeWriter_slots
};

/* -------------------------------------------------------------------------
 * NativeReader + NativePreparedQuery (lock-free concurrent searches!)
 * ------------------------------------------------------------------------- */

typedef struct NativeReaderObject {
    PyObject_HEAD
    WimbleReader    *reader;
    FieldCache       cache;
    WimbleWorkspace *ws_pool[WIMBLE_MAX_WS_POOL];
    int              ws_pool_len;
    int              in_flight;
    int              refreshing;
    uint64_t         generation;
} NativeReaderObject;

typedef struct NativePreparedQueryObject {
    PyObject_HEAD
    NativeReaderObject  *reader_obj; /* strong ref keeps WimbleReader alive */
    WimblePreparedQuery *pq;
    uint64_t             generation;
    int                  in_flight;
} NativePreparedQueryObject;

static PyTypeObject *g_reader_type = NULL;
static PyTypeObject *g_pq_type = NULL;

static WimbleWorkspace *reader_acquire_ws(NativeReaderObject *self) {
    if (self->ws_pool_len > 0) {
        return self->ws_pool[--self->ws_pool_len];
    }
    WimbleWorkspace *ws = NULL;
    int32_t st = wimble_workspace_create(&ws);
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    return ws;
}

static void reader_release_ws(NativeReaderObject *self, WimbleWorkspace *ws) {
    if (!ws) return;
    if (self->reader != NULL && self->ws_pool_len < WIMBLE_MAX_WS_POOL) {
        self->ws_pool[self->ws_pool_len++] = ws;
    } else {
        wimble_workspace_destroy(ws);
    }
}

static int reader_require_open(NativeReaderObject *self) {
    if (!self->reader) {
        PyErr_SetString(PyExc_RuntimeError, "Reader is closed");
        return -1;
    }
    if (self->refreshing) {
        PyErr_SetString(PyExc_RuntimeError, "cannot use Reader while refresh() is in progress");
        return -1;
    }
    return 0;
}

/* Resolve a field argument (int field_id or str field_name) in O(1) via FieldCache. */
static int reader_resolve_field(NativeReaderObject *self, PyObject *field_arg, uint16_t *out_fid) {
    if (PyLong_Check(field_arg) && !PyBool_Check(field_arg)) {
        unsigned long v = PyLong_AsUnsignedLong(field_arg);
        if (v == (unsigned long)-1 && PyErr_Occurred()) return -1;
        if (v >= self->cache.count) {
            raise_wimble_error(WIMBLE_ERR_UNKNOWN_FIELD, "unknown field id");
            return -1;
        }
        *out_fid = (uint16_t)v;
        return 0;
    }
    if (PyUnicode_Check(field_arg)) {
        PyObject *id_obj = PyDict_GetItemWithError(self->cache.name_to_id, field_arg);
        if (!id_obj) {
            if (!PyErr_Occurred()) {
                raise_wimble_error(WIMBLE_ERR_UNKNOWN_FIELD, "unknown field name");
            }
            return -1;
        }
        *out_fid = (uint16_t)PyLong_AsUnsignedLong(id_obj);
        return 0;
    }
    PyErr_SetString(PyExc_TypeError, "field must be str or int");
    return -1;
}

/* Build Python result list from WimbleHit array; optionally fetch stored fields via ws. */
static PyObject *build_hits_list(
    NativeReaderObject *self,
    WimbleWorkspace *ws,
    const WimbleHit *hits,
    size_t count,
    int fetch_docs
) {
    PyObject *out = PyList_New((Py_ssize_t)count);
    if (!out) return NULL;

    for (size_t i = 0; i < count; i++) {
        PyObject *seg = PyLong_FromUnsignedLong((unsigned long)hits[i].segment);
        PyObject *did = PyLong_FromUnsignedLong((unsigned long)hits[i].doc_id);
        PyObject *sc = PyFloat_FromDouble((double)hits[i].score);
        if (!seg || !did || !sc) {
            Py_XDECREF(seg);
            Py_XDECREF(did);
            Py_XDECREF(sc);
            Py_DECREF(out);
            return NULL;
        }
        if (fetch_docs) {
            const WimbleStoredField *sf = NULL;
            size_t sf_count = 0;
            int32_t st;
            /* Caller holds self->in_flight++ across search + build_hits_list;
             * ws->stored_arena is separate from ws->hits, so `hits` stays valid! */
            Py_BEGIN_ALLOW_THREADS
            st = wimble_doc_stored(self->reader, ws, hits[i].segment, hits[i].doc_id, &sf, &sf_count);
            Py_END_ALLOW_THREADS
            if (st != WIMBLE_OK) {
                Py_DECREF(seg);
                Py_DECREF(did);
                Py_DECREF(sc);
                Py_DECREF(out);
                raise_wimble_error(st, NULL);
                return NULL;
            }
            PyObject *fields_dict = decode_stored_fields_dict(&self->cache, sf, sf_count);
            if (!fields_dict) {
                Py_DECREF(seg);
                Py_DECREF(did);
                Py_DECREF(sc);
                Py_DECREF(out);
                return NULL;
            }
            PyObject *tup = PyTuple_New(4);
            if (!tup) {
                Py_DECREF(seg);
                Py_DECREF(did);
                Py_DECREF(sc);
                Py_DECREF(fields_dict);
                Py_DECREF(out);
                return NULL;
            }
            PyTuple_SetItem(tup, 0, seg);
            PyTuple_SetItem(tup, 1, did);
            PyTuple_SetItem(tup, 2, sc);
            PyTuple_SetItem(tup, 3, fields_dict);
            PyList_SetItem(out, (Py_ssize_t)i, tup);
        } else {
            PyObject *tup = PyTuple_New(3);
            if (!tup) {
                Py_DECREF(seg);
                Py_DECREF(did);
                Py_DECREF(sc);
                Py_DECREF(out);
                return NULL;
            }
            PyTuple_SetItem(tup, 0, seg);
            PyTuple_SetItem(tup, 1, did);
            PyTuple_SetItem(tup, 2, sc);
            PyList_SetItem(out, (Py_ssize_t)i, tup);
        }
    }
    return out;
}

static void NativePreparedQuery_dealloc(NativePreparedQueryObject *self) {
    if (self->pq) {
        wimble_query_destroy(self->pq);
        self->pq = NULL;
    }
    Py_CLEAR(self->reader_obj);
    PyTypeObject *tp = Py_TYPE((PyObject *)self);
    freefunc tp_free = (freefunc)PyType_GetSlot(tp, Py_tp_free);
    tp_free((PyObject *)self);
    Py_DECREF(tp);
}

static PyObject *NativePreparedQuery_close(NativePreparedQueryObject *self, PyObject *Py_UNUSED(ignored)) {
    if (self->in_flight > 0) {
        PyErr_SetString(PyExc_RuntimeError, "cannot close PreparedQuery while a query is in flight");
        return NULL;
    }
    if (self->pq) {
        wimble_query_destroy(self->pq);
        self->pq = NULL;
    }
    Py_CLEAR(self->reader_obj);
    Py_RETURN_NONE;
}

static PyMethodDef NativePreparedQuery_methods[] = {
    {"close", (PyCFunction)NativePreparedQuery_close, METH_NOARGS, "Destroy prepared query handle."},
    {NULL, NULL, 0, NULL}
};

static PyType_Slot NativePreparedQuery_slots[] = {
    {Py_tp_dealloc, (void *)NativePreparedQuery_dealloc},
    {Py_tp_methods, NativePreparedQuery_methods},
    {0, NULL}
};

static PyType_Spec NativePreparedQuery_spec = {
    "wimble._native.NativePreparedQuery",
    sizeof(NativePreparedQueryObject),
    0,
    Py_TPFLAGS_DEFAULT,
    NativePreparedQuery_slots
};

static void NativeReader_dealloc(NativeReaderObject *self) {
    for (int i = 0; i < self->ws_pool_len; i++) {
        wimble_workspace_destroy(self->ws_pool[i]);
        self->ws_pool[i] = NULL;
    }
    self->ws_pool_len = 0;
    if (self->reader) {
        wimble_reader_destroy(self->reader);
        self->reader = NULL;
    }
    field_cache_clear(&self->cache);
    PyTypeObject *tp = Py_TYPE((PyObject *)self);
    freefunc tp_free = (freefunc)PyType_GetSlot(tp, Py_tp_free);
    tp_free((PyObject *)self);
    Py_DECREF(tp);
}

static PyObject *NativeReader_open(PyObject *cls, PyObject *args) {
    (void)cls;
    const char *path = NULL;
    if (!PyArg_ParseTuple(args, "s", &path)) return NULL;

    WimbleReader *r = NULL;
    int32_t st;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_reader_open(path, &r);
    Py_END_ALLOW_THREADS
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }

    allocfunc tp_alloc = (allocfunc)PyType_GetSlot(g_reader_type, Py_tp_alloc);
    NativeReaderObject *self = (NativeReaderObject *)tp_alloc(g_reader_type, 0);
    if (!self) {
        wimble_reader_destroy(r);
        return NULL;
    }
    self->reader = r;
    memset(&self->cache, 0, sizeof(self->cache));
    self->ws_pool_len = 0;
    self->in_flight = 0;
    self->refreshing = 0;
    self->generation = 1;

    if (field_cache_populate_reader(&self->cache, r) < 0) {
        Py_DECREF(self);
        return NULL;
    }
    return (PyObject *)self;
}

static PyObject *NativeReader_refresh(NativeReaderObject *self, PyObject *Py_UNUSED(ignored)) {
    if (reader_require_open(self) < 0) return NULL;
    if (self->in_flight > 0) {
        PyErr_SetString(PyExc_RuntimeError, "cannot refresh Reader while concurrent queries are in flight");
        return NULL;
    }
    uint8_t changed = 0;
    int32_t st;
    self->refreshing = 1;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_reader_refresh(self->reader, &changed);
    Py_END_ALLOW_THREADS
    self->refreshing = 0;
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    if (changed) {
        self->generation++;
        if (field_cache_populate_reader(&self->cache, self->reader) < 0) return NULL;
    }
    return PyBool_FromLong(changed ? 1 : 0);
}

static PyObject *NativeReader_close(NativeReaderObject *self, PyObject *Py_UNUSED(ignored)) {
    if (self->in_flight > 0 || self->refreshing) {
        PyErr_SetString(PyExc_RuntimeError, "cannot close Reader while concurrent queries or refresh are in flight");
        return NULL;
    }
    for (int i = 0; i < self->ws_pool_len; i++) {
        wimble_workspace_destroy(self->ws_pool[i]);
        self->ws_pool[i] = NULL;
    }
    self->ws_pool_len = 0;
    if (self->reader) {
        WimbleReader *r = self->reader;
        self->reader = NULL;
        self->generation++;
        Py_BEGIN_ALLOW_THREADS
        wimble_reader_destroy(r);
        Py_END_ALLOW_THREADS
    }
    field_cache_clear(&self->cache);
    Py_RETURN_NONE;
}

static PyObject *NativeReader_prepare(NativeReaderObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {"query", "filter", NULL};
    const char *q = NULL, *f = "";
    Py_ssize_t q_len = 0, f_len = 0;
    if (!PyArg_ParseTupleAndKeywords(args, kwds, "s#|s#", kwlist, &q, &q_len, &f, &f_len)) return NULL;
    if (reader_require_open(self) < 0) return NULL;

    WimblePreparedQuery *pq = NULL;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_query_prepare(self->reader, q, (size_t)q_len, f, (size_t)f_len, &pq);
    Py_END_ALLOW_THREADS
    self->in_flight--;
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }

    allocfunc tp_alloc = (allocfunc)PyType_GetSlot(g_pq_type, Py_tp_alloc);
    NativePreparedQueryObject *obj = (NativePreparedQueryObject *)tp_alloc(g_pq_type, 0);
    if (!obj) {
        wimble_query_destroy(pq);
        return NULL;
    }
    Py_INCREF((PyObject *)self);
    obj->reader_obj = self;
    obj->pq = pq;
    obj->generation = self->generation;
    obj->in_flight = 0;
    return (PyObject *)obj;
}

static PyObject *NativeReader_search(NativeReaderObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {"query", "filter", "limit", "fetch_docs", NULL};
    const char *q = NULL, *f = "";
    Py_ssize_t q_len = 0, f_len = 0;
    unsigned int limit = 10;
    int fetch_docs = 1;
    if (!PyArg_ParseTupleAndKeywords(args, kwds, "s#|s#Ip", kwlist, &q, &q_len, &f, &f_len, &limit, &fetch_docs)) return NULL;
    if (reader_require_open(self) < 0) return NULL;

    WimbleWorkspace *ws = reader_acquire_ws(self);
    if (!ws) return NULL;

    const WimbleHit *hits = NULL;
    size_t count = 0;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_search(self->reader, ws, q, (size_t)q_len, f, (size_t)f_len, (uint32_t)limit, &hits, &count);
    Py_END_ALLOW_THREADS

    if (st != WIMBLE_OK) {
        self->in_flight--;
        reader_release_ws(self, ws);
        raise_wimble_error(st, NULL);
        return NULL;
    }
    PyObject *res = build_hits_list(self, ws, hits, count, fetch_docs);
    self->in_flight--;
    reader_release_ws(self, ws);
    return res;
}

static PyObject *NativeReader_search_prepared(NativeReaderObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {"prepared", "limit", "fetch_docs", NULL};
    PyObject *pq_arg = NULL;
    unsigned int limit = 10;
    int fetch_docs = 1;
    if (!PyArg_ParseTupleAndKeywords(args, kwds, "O|Ip", kwlist, &pq_arg, &limit, &fetch_docs)) return NULL;
    if (reader_require_open(self) < 0) return NULL;
    if (!PyObject_TypeCheck(pq_arg, g_pq_type)) {
        PyErr_SetString(PyExc_TypeError, "expected NativePreparedQuery");
        return NULL;
    }
    NativePreparedQueryObject *pq = (NativePreparedQueryObject *)pq_arg;
    if (!pq->pq || pq->reader_obj != self || pq->generation != self->generation) {
        PyErr_SetString(PyExc_ValueError, "PreparedQuery is closed or stale for this Reader snapshot");
        return NULL;
    }

    WimbleWorkspace *ws = reader_acquire_ws(self);
    if (!ws) return NULL;

    const WimbleHit *hits = NULL;
    size_t count = 0;
    int32_t st;
    self->in_flight++;
    pq->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_search_prepared(self->reader, ws, pq->pq, (uint32_t)limit, &hits, &count);
    Py_END_ALLOW_THREADS
    pq->in_flight--;

    if (st != WIMBLE_OK) {
        self->in_flight--;
        reader_release_ws(self, ws);
        raise_wimble_error(st, NULL);
        return NULL;
    }
    PyObject *res = build_hits_list(self, ws, hits, count, fetch_docs);
    self->in_flight--;
    reader_release_ws(self, ws);
    return res;
}

static PyObject *NativeReader_search_sorted(NativeReaderObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {"query", "sort_field", "desc", "filter", "limit", "fetch_docs", NULL};
    const char *q = NULL, *f = "";
    Py_ssize_t q_len = 0, f_len = 0;
    PyObject *sort_field_arg = NULL;
    int desc = 0;
    unsigned int limit = 10;
    int fetch_docs = 1;
    if (!PyArg_ParseTupleAndKeywords(
            args, kwds, "s#O|ps#Ip", kwlist,
            &q, &q_len, &sort_field_arg, &desc, &f, &f_len, &limit, &fetch_docs)) return NULL;
    if (reader_require_open(self) < 0) return NULL;

    uint16_t sort_fid = 0;
    if (reader_resolve_field(self, sort_field_arg, &sort_fid) < 0) return NULL;

    WimbleWorkspace *ws = reader_acquire_ws(self);
    if (!ws) return NULL;

    const WimbleHit *hits = NULL;
    size_t count = 0;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_search_sorted(
        self->reader, ws, q, (size_t)q_len, f, (size_t)f_len,
        sort_fid, (uint8_t)(desc ? 1 : 0), (uint32_t)limit, &hits, &count
    );
    Py_END_ALLOW_THREADS

    if (st != WIMBLE_OK) {
        self->in_flight--;
        reader_release_ws(self, ws);
        raise_wimble_error(st, NULL);
        return NULL;
    }
    PyObject *res = build_hits_list(self, ws, hits, count, fetch_docs);
    self->in_flight--;
    reader_release_ws(self, ws);
    return res;
}

static PyObject *NativeReader_count(NativeReaderObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {"query", "filter", NULL};
    const char *q = NULL, *f = "";
    Py_ssize_t q_len = 0, f_len = 0;
    if (!PyArg_ParseTupleAndKeywords(args, kwds, "s#|s#", kwlist, &q, &q_len, &f, &f_len)) return NULL;
    if (reader_require_open(self) < 0) return NULL;

    WimbleWorkspace *ws = reader_acquire_ws(self);
    if (!ws) return NULL;

    uint64_t total = 0;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_count(self->reader, ws, q, (size_t)q_len, f, (size_t)f_len, &total);
    Py_END_ALLOW_THREADS
    self->in_flight--;
    reader_release_ws(self, ws);

    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    return PyLong_FromUnsignedLongLong((unsigned long long)total);
}

static PyObject *NativeReader_count_prepared(NativeReaderObject *self, PyObject *args) {
    PyObject *pq_arg = NULL;
    if (!PyArg_ParseTuple(args, "O", &pq_arg)) return NULL;
    if (reader_require_open(self) < 0) return NULL;
    if (!PyObject_TypeCheck(pq_arg, g_pq_type)) {
        PyErr_SetString(PyExc_TypeError, "expected NativePreparedQuery");
        return NULL;
    }
    NativePreparedQueryObject *pq = (NativePreparedQueryObject *)pq_arg;
    if (!pq->pq || pq->reader_obj != self || pq->generation != self->generation) {
        PyErr_SetString(PyExc_ValueError, "PreparedQuery is closed or stale for this Reader snapshot");
        return NULL;
    }

    WimbleWorkspace *ws = reader_acquire_ws(self);
    if (!ws) return NULL;

    uint64_t total = 0;
    int32_t st;
    self->in_flight++;
    pq->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_count_prepared(self->reader, ws, pq->pq, &total);
    Py_END_ALLOW_THREADS
    pq->in_flight--;
    self->in_flight--;
    reader_release_ws(self, ws);

    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    return PyLong_FromUnsignedLongLong((unsigned long long)total);
}

static PyObject *NativeReader_knn(NativeReaderObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {"field", "vector", "filter", "limit", "mode", "fetch_docs", "ef_search", "rescore_multiplier", NULL};
    PyObject *field_arg = NULL, *vec_arg = NULL;
    const char *f = "";
    Py_ssize_t f_len = 0;
    unsigned int limit = 10;
    unsigned int mode = 0;
    int fetch_docs = 1;
    unsigned int ef_search = 0;
    unsigned int rescore_multiplier = 0;
    if (!PyArg_ParseTupleAndKeywords(
            args, kwds, "OO|s#IIpII", kwlist,
            &field_arg, &vec_arg, &f, &f_len, &limit, &mode, &fetch_docs,
            &ef_search, &rescore_multiplier)) return NULL;
    if (reader_require_open(self) < 0) return NULL;
    if (mode > WIMBLE_VEC_MODE_ANN) {
        PyErr_SetString(PyExc_ValueError, "invalid vector search mode");
        return NULL;
    }
    if (rescore_multiplier > 1000) {
        PyErr_SetString(PyExc_ValueError, "rescore_multiplier must be in 0..1000");
        return NULL;
    }

    uint16_t fid = 0;
    if (reader_resolve_field(self, field_arg, &fid) < 0) return NULL;
    const CachedField *cf = &self->cache.fields[fid];
    if (cf->vector_kind != WIMBLE_VEC_MULTI_DENSE && (ef_search != 0 || rescore_multiplier != 0)) {
        PyErr_SetString(PyExc_ValueError, "ef_search and rescore_multiplier overrides are only supported on multi_dense fields");
        return NULL;
    }

    PyBufList bufs = {0};
    U32Buf ubuf = {0};
    FloatBuf fbuf = {0};
    const float *vec_ptr = NULL;
    const uint32_t *idx_ptr = NULL;
    size_t rows = 0, dim = 0;

    if (cf->vector_kind == WIMBLE_VEC_MULTI_DENSE) {
        const float *direct = NULL;
        size_t off = SIZE_MAX;
        if (extract_multi_f32_matrix(vec_arg, cf->dimensions, &bufs, &fbuf, &direct, &off, &rows, &dim) < 0) {
            pybuflist_release_all(&bufs);
            free(fbuf.items);
            return NULL;
        }
        vec_ptr = direct ? direct : (off != SIZE_MAX ? fbuf.items + off : NULL);
    } else if (cf->vector_kind == WIMBLE_VEC_SPARSE) {
        PyObject *idx_obj = NULL, *val_obj = NULL;
        if (PyDict_Check(vec_arg)) {
            idx_obj = PyDict_GetItemString(vec_arg, "indices");
            val_obj = PyDict_GetItemString(vec_arg, "values");
        } else if (PyTuple_Check(vec_arg) && PyTuple_Size(vec_arg) == 2) {
            idx_obj = PyTuple_GetItem(vec_arg, 0);
            val_obj = PyTuple_GetItem(vec_arg, 1);
        }
        if (!idx_obj || !val_obj) {
            PyErr_SetString(PyExc_TypeError, "sparse vector must be {'indices': ..., 'values': ...} or (indices, values)");
            return NULL;
        }
        const uint32_t *u_direct = NULL;
        size_t u_off = SIZE_MAX, u_len = 0;
        const float *f_direct = NULL;
        size_t f_off = SIZE_MAX, f_len_v = 0;
        if (extract_u32_vector(idx_obj, &bufs, &ubuf, &u_direct, &u_off, &u_len) < 0 ||
            extract_f32_vector(val_obj, &bufs, &fbuf, &f_direct, &f_off, &f_len_v) < 0 ||
            u_len != f_len_v) {
            if (!PyErr_Occurred()) PyErr_SetString(PyExc_ValueError, "sparse indices and values length mismatch");
            pybuflist_release_all(&bufs);
            free(ubuf.items);
            free(fbuf.items);
            return NULL;
        }
        idx_ptr = u_direct ? u_direct : (u_off != SIZE_MAX ? ubuf.items + u_off : NULL);
        vec_ptr = f_direct ? f_direct : (f_off != SIZE_MAX ? fbuf.items + f_off : NULL);
        dim = u_len;
    } else {
        const float *direct = NULL;
        size_t off = SIZE_MAX;
        if (extract_f32_vector(vec_arg, &bufs, &fbuf, &direct, &off, &dim) < 0) {
            pybuflist_release_all(&bufs);
            free(fbuf.items);
            return NULL;
        }
        vec_ptr = direct ? direct : (off != SIZE_MAX ? fbuf.items + off : NULL);
    }

    WimbleWorkspace *ws = reader_acquire_ws(self);
    if (!ws) {
        pybuflist_release_all(&bufs);
        free(ubuf.items);
        free(fbuf.items);
        return NULL;
    }

    const WimbleHit *hits = NULL;
    size_t count = 0;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    if (cf->vector_kind == WIMBLE_VEC_MULTI_DENSE) {
        st = wimble_multi_vector_search_ex(self->reader, ws, fid, vec_ptr, rows, dim, f, (size_t)f_len, (uint32_t)limit, (uint8_t)mode, (uint32_t)ef_search, (uint16_t)rescore_multiplier, &hits, &count);
    } else if (cf->vector_kind == WIMBLE_VEC_SPARSE) {
        st = wimble_sparse_search(self->reader, ws, fid, idx_ptr, vec_ptr, dim, f, (size_t)f_len, (uint32_t)limit, (uint8_t)mode, &hits, &count);
    } else {
        st = wimble_knn_f32(self->reader, ws, fid, vec_ptr, dim, f, (size_t)f_len, (uint32_t)limit, (uint8_t)mode, &hits, &count);
    }
    Py_END_ALLOW_THREADS

    pybuflist_release_all(&bufs);
    free(ubuf.items);
    free(fbuf.items);

    if (st != WIMBLE_OK) {
        self->in_flight--;
        reader_release_ws(self, ws);
        raise_wimble_error(st, NULL);
        return NULL;
    }
    PyObject *res = build_hits_list(self, ws, hits, count, fetch_docs);
    self->in_flight--;
    reader_release_ws(self, ws);
    return res;
}

static PyObject *NativeReader_sparse_search(NativeReaderObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {"field", "indices", "values", "filter", "limit", "mode", "fetch_docs", NULL};
    PyObject *field_arg = NULL, *idx_arg = NULL, *val_arg = NULL;
    const char *f = "";
    Py_ssize_t f_len = 0;
    unsigned int limit = 10;
    unsigned int mode = 0;
    int fetch_docs = 1;
    if (!PyArg_ParseTupleAndKeywords(
            args, kwds, "OOO|s#IIp", kwlist,
            &field_arg, &idx_arg, &val_arg, &f, &f_len, &limit, &mode, &fetch_docs)) return NULL;
    if (reader_require_open(self) < 0) return NULL;
    if (mode > WIMBLE_VEC_MODE_ANN) {
        PyErr_SetString(PyExc_ValueError, "invalid vector search mode");
        return NULL;
    }

    uint16_t fid = 0;
    if (reader_resolve_field(self, field_arg, &fid) < 0) return NULL;

    PyBufList bufs = {0};
    U32Buf ubuf = {0};
    FloatBuf fbuf = {0};
    const uint32_t *u_direct = NULL;
    size_t u_off = SIZE_MAX, u_len = 0;
    const float *f_direct = NULL;
    size_t f_off = SIZE_MAX, f_len_v = 0;
    if (extract_u32_vector(idx_arg, &bufs, &ubuf, &u_direct, &u_off, &u_len) < 0 ||
        extract_f32_vector(val_arg, &bufs, &fbuf, &f_direct, &f_off, &f_len_v) < 0) {
        pybuflist_release_all(&bufs);
        free(ubuf.items);
        free(fbuf.items);
        return NULL;
    }
    if (u_len != f_len_v) {
        pybuflist_release_all(&bufs);
        free(ubuf.items);
        free(fbuf.items);
        PyErr_SetString(PyExc_ValueError, "sparse vector indices and values length mismatch");
        return NULL;
    }
    const uint32_t *i_ptr = u_direct ? u_direct : (u_off != SIZE_MAX ? ubuf.items + u_off : NULL);
    const float *v_ptr = f_direct ? f_direct : (f_off != SIZE_MAX ? fbuf.items + f_off : NULL);

    WimbleWorkspace *ws = reader_acquire_ws(self);
    if (!ws) {
        pybuflist_release_all(&bufs);
        free(ubuf.items);
        free(fbuf.items);
        return NULL;
    }

    const WimbleHit *hits = NULL;
    size_t count = 0;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_sparse_search(
        self->reader, ws, fid, i_ptr, v_ptr, u_len,
        f, (size_t)f_len, (uint32_t)limit, (uint8_t)mode, &hits, &count
    );
    Py_END_ALLOW_THREADS

    pybuflist_release_all(&bufs);
    free(ubuf.items);
    free(fbuf.items);

    if (st != WIMBLE_OK) {
        self->in_flight--;
        reader_release_ws(self, ws);
        raise_wimble_error(st, NULL);
        return NULL;
    }
    PyObject *res = build_hits_list(self, ws, hits, count, fetch_docs);
    self->in_flight--;
    reader_release_ws(self, ws);
    return res;
}

static PyObject *NativeReader_hybrid(NativeReaderObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {
        "query", "field", "vector", "filter", "limit",
        "rrf_k", "lexical_weight", "vector_weight", "mode", "fetch_docs", NULL
    };
    const char *q = NULL, *f = "";
    Py_ssize_t q_len = 0, f_len = 0;
    PyObject *field_arg = NULL, *vec_arg = NULL;
    unsigned int limit = 10;
    float rrf_k = 60.0f, lex_w = 1.0f, vec_w = 1.0f;
    unsigned int mode = 0;
    int fetch_docs = 1;
    if (!PyArg_ParseTupleAndKeywords(
            args, kwds, "s#OO|s#IfffIp", kwlist,
            &q, &q_len, &field_arg, &vec_arg, &f, &f_len, &limit,
            &rrf_k, &lex_w, &vec_w, &mode, &fetch_docs)) return NULL;
    if (reader_require_open(self) < 0) return NULL;
    if (mode > WIMBLE_VEC_MODE_ANN) {
        PyErr_SetString(PyExc_ValueError, "invalid vector search mode");
        return NULL;
    }

    uint16_t fid = 0;
    if (reader_resolve_field(self, field_arg, &fid) < 0) return NULL;
    const CachedField *cf = &self->cache.fields[fid];

    PyBufList bufs = {0};
    U32Buf ubuf = {0};
    FloatBuf fbuf = {0};
    const float *vec_ptr = NULL;
    const uint32_t *idx_ptr = NULL;
    size_t rows = 0, dim = 0;

    if (cf->vector_kind == WIMBLE_VEC_MULTI_DENSE) {
        const float *direct = NULL;
        size_t off = SIZE_MAX;
        if (extract_multi_f32_matrix(vec_arg, cf->dimensions, &bufs, &fbuf, &direct, &off, &rows, &dim) < 0) {
            pybuflist_release_all(&bufs);
            free(fbuf.items);
            return NULL;
        }
        vec_ptr = direct ? direct : (off != SIZE_MAX ? fbuf.items + off : NULL);
    } else if (cf->vector_kind == WIMBLE_VEC_SPARSE) {
        PyObject *idx_obj = NULL, *val_obj = NULL;
        if (PyDict_Check(vec_arg)) {
            idx_obj = PyDict_GetItemString(vec_arg, "indices");
            val_obj = PyDict_GetItemString(vec_arg, "values");
        } else if (PyTuple_Check(vec_arg) && PyTuple_Size(vec_arg) == 2) {
            idx_obj = PyTuple_GetItem(vec_arg, 0);
            val_obj = PyTuple_GetItem(vec_arg, 1);
        }
        if (!idx_obj || !val_obj) {
            PyErr_SetString(PyExc_TypeError, "sparse vector must be {'indices': ..., 'values': ...} or (indices, values)");
            return NULL;
        }
        const uint32_t *u_direct = NULL;
        size_t u_off = SIZE_MAX, u_len = 0;
        const float *f_direct = NULL;
        size_t f_off = SIZE_MAX, f_len_v = 0;
        if (extract_u32_vector(idx_obj, &bufs, &ubuf, &u_direct, &u_off, &u_len) < 0 ||
            extract_f32_vector(val_obj, &bufs, &fbuf, &f_direct, &f_off, &f_len_v) < 0 ||
            u_len != f_len_v) {
            if (!PyErr_Occurred()) PyErr_SetString(PyExc_ValueError, "sparse indices and values length mismatch");
            pybuflist_release_all(&bufs);
            free(ubuf.items);
            free(fbuf.items);
            return NULL;
        }
        idx_ptr = u_direct ? u_direct : (u_off != SIZE_MAX ? ubuf.items + u_off : NULL);
        vec_ptr = f_direct ? f_direct : (f_off != SIZE_MAX ? fbuf.items + f_off : NULL);
        dim = u_len;
    } else {
        const float *direct = NULL;
        size_t off = SIZE_MAX;
        if (extract_f32_vector(vec_arg, &bufs, &fbuf, &direct, &off, &dim) < 0) {
            pybuflist_release_all(&bufs);
            free(fbuf.items);
            return NULL;
        }
        vec_ptr = direct ? direct : (off != SIZE_MAX ? fbuf.items + off : NULL);
    }

    WimbleWorkspace *ws = reader_acquire_ws(self);
    if (!ws) {
        pybuflist_release_all(&bufs);
        free(ubuf.items);
        free(fbuf.items);
        return NULL;
    }

    const WimbleHit *hits = NULL;
    size_t count = 0;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    if (cf->vector_kind == WIMBLE_VEC_MULTI_DENSE) {
        st = wimble_hybrid_multi_f32(
            self->reader, ws, q, (size_t)q_len, fid, vec_ptr, rows, dim,
            f, (size_t)f_len, (uint32_t)limit, rrf_k, lex_w, vec_w, (uint8_t)mode,
            &hits, &count
        );
    } else if (cf->vector_kind == WIMBLE_VEC_SPARSE) {
        st = wimble_hybrid_sparse_f32(
            self->reader, ws, q, (size_t)q_len, fid, idx_ptr, vec_ptr, dim,
            f, (size_t)f_len, (uint32_t)limit, rrf_k, lex_w, vec_w, (uint8_t)mode,
            &hits, &count
        );
    } else {
        st = wimble_hybrid_f32(
            self->reader, ws, q, (size_t)q_len, fid, vec_ptr, dim,
            f, (size_t)f_len, (uint32_t)limit, rrf_k, lex_w, vec_w, (uint8_t)mode,
            &hits, &count
        );
    }
    Py_END_ALLOW_THREADS

    pybuflist_release_all(&bufs);
    free(ubuf.items);
    free(fbuf.items);

    if (st != WIMBLE_OK) {
        self->in_flight--;
        reader_release_ws(self, ws);
        raise_wimble_error(st, NULL);
        return NULL;
    }
    PyObject *res = build_hits_list(self, ws, hits, count, fetch_docs);
    self->in_flight--;
    reader_release_ws(self, ws);
    return res;
}

static PyObject *NativeReader_doc(NativeReaderObject *self, PyObject *args) {
    unsigned int seg = 0, doc_id = 0;
    if (!PyArg_ParseTuple(args, "II", &seg, &doc_id)) return NULL;
    if (reader_require_open(self) < 0) return NULL;

    WimbleWorkspace *ws = reader_acquire_ws(self);
    if (!ws) return NULL;

    const WimbleStoredField *sf = NULL;
    size_t count = 0;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_doc_stored(self->reader, ws, (uint32_t)seg, (uint32_t)doc_id, &sf, &count);
    Py_END_ALLOW_THREADS

    if (st != WIMBLE_OK) {
        self->in_flight--;
        reader_release_ws(self, ws);
        raise_wimble_error(st, NULL);
        return NULL;
    }
    PyObject *res = decode_stored_fields_dict(&self->cache, sf, count);
    self->in_flight--;
    reader_release_ws(self, ws);
    return res;
}

static PyObject *NativeReader_agg_terms(NativeReaderObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {"field", "query", "filter", "limit", NULL};
    PyObject *field_arg = NULL;
    const char *q = "*", *f = "";
    Py_ssize_t q_len = 1, f_len = 0;
    unsigned int limit = 10;
    if (!PyArg_ParseTupleAndKeywords(
            args, kwds, "O|s#s#I", kwlist,
            &field_arg, &q, &q_len, &f, &f_len, &limit)) return NULL;
    if (reader_require_open(self) < 0) return NULL;

    uint16_t fid = 0;
    if (reader_resolve_field(self, field_arg, &fid) < 0) return NULL;

    WimbleWorkspace *ws = reader_acquire_ws(self);
    if (!ws) return NULL;

    const WimbleTermBucket *buckets = NULL;
    size_t count = 0;
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_agg_terms(self->reader, ws, q, (size_t)q_len, f, (size_t)f_len, fid, (uint32_t)limit, &buckets, &count);
    Py_END_ALLOW_THREADS
    self->in_flight--;

    if (st != WIMBLE_OK) {
        reader_release_ws(self, ws);
        raise_wimble_error(st, NULL);
        return NULL;
    }

    PyObject *out = PyList_New((Py_ssize_t)count);
    if (!out) {
        reader_release_ws(self, ws);
        return NULL;
    }
    for (size_t i = 0; i < count; i++) {
        PyObject *k = PyUnicode_FromStringAndSize(buckets[i].key_ptr, (Py_ssize_t)buckets[i].key_len);
        PyObject *c = PyLong_FromUnsignedLongLong((unsigned long long)buckets[i].count);
        PyObject *t = (k && c) ? PyTuple_New(2) : NULL;
        if (!t) {
            Py_XDECREF(k);
            Py_XDECREF(c);
            Py_DECREF(out);
            reader_release_ws(self, ws);
            return NULL;
        }
        PyTuple_SetItem(t, 0, k);
        PyTuple_SetItem(t, 1, c);
        PyList_SetItem(out, (Py_ssize_t)i, t);
    }
    reader_release_ws(self, ws);
    return out;
}

static PyObject *NativeReader_agg_stats(NativeReaderObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {"field", "query", "filter", NULL};
    PyObject *field_arg = NULL;
    const char *q = "*", *f = "";
    Py_ssize_t q_len = 1, f_len = 0;
    if (!PyArg_ParseTupleAndKeywords(
            args, kwds, "O|s#s#", kwlist,
            &field_arg, &q, &q_len, &f, &f_len)) return NULL;
    if (reader_require_open(self) < 0) return NULL;

    uint16_t fid = 0;
    if (reader_resolve_field(self, field_arg, &fid) < 0) return NULL;

    WimbleWorkspace *ws = reader_acquire_ws(self);
    if (!ws) return NULL;

    WimbleNumericStats stats;
    memset(&stats, 0, sizeof(stats));
    int32_t st;
    self->in_flight++;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_agg_stats(self->reader, ws, q, (size_t)q_len, f, (size_t)f_len, fid, &stats);
    Py_END_ALLOW_THREADS
    self->in_flight--;
    reader_release_ws(self, ws);

    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }

    PyObject *d = PyDict_New();
    if (!d) return NULL;

    PyObject *v_count = PyLong_FromUnsignedLongLong((unsigned long long)stats.count);
    PyObject *v_matched = PyLong_FromUnsignedLongLong((unsigned long long)stats.matched_docs);
    PyObject *v_missing = PyLong_FromUnsignedLongLong((unsigned long long)stats.missing_docs);
    PyObject *v_min = NULL, *v_max = NULL, *v_sum = NULL, *v_avg = NULL;

    if (stats.has_min_max) {
        if (stats.sum_kind == 0) {
            v_min = PyLong_FromUnsignedLongLong((unsigned long long)stats.min_u64);
            v_max = PyLong_FromUnsignedLongLong((unsigned long long)stats.max_u64);
        } else if (stats.sum_kind == 1) {
            v_min = PyLong_FromLongLong((long long)stats.min_i64);
            v_max = PyLong_FromLongLong((long long)stats.max_i64);
        } else {
            v_min = PyFloat_FromDouble(stats.min_f64);
            v_max = PyFloat_FromDouble(stats.max_f64);
        }
    } else {
        Py_INCREF(Py_None);
        Py_INCREF(Py_None);
        v_min = Py_None;
        v_max = Py_None;
    }

    if (stats.sum_kind == 0) {
        v_sum = PyLong_FromUnsignedLongLong((unsigned long long)stats.sum_u64);
    } else if (stats.sum_kind == 1) {
        v_sum = PyLong_FromLongLong((long long)stats.sum_i64);
    } else {
        v_sum = PyFloat_FromDouble(stats.sum_f64);
    }
    if (stats.count > 0) {
        v_avg = PyFloat_FromDouble(stats.avg_f64);
    } else {
        Py_INCREF(Py_None);
        v_avg = Py_None;
    }

    int ok = v_count && v_matched && v_missing && v_min && v_max && v_sum && v_avg &&
             PyDict_SetItemString(d, "count", v_count) == 0 &&
             PyDict_SetItemString(d, "matched_docs", v_matched) == 0 &&
             PyDict_SetItemString(d, "missing_docs", v_missing) == 0 &&
             PyDict_SetItemString(d, "min", v_min) == 0 &&
             PyDict_SetItemString(d, "max", v_max) == 0 &&
             PyDict_SetItemString(d, "sum", v_sum) == 0 &&
             PyDict_SetItemString(d, "avg", v_avg) == 0;

    Py_XDECREF(v_count);
    Py_XDECREF(v_matched);
    Py_XDECREF(v_missing);
    Py_XDECREF(v_min);
    Py_XDECREF(v_max);
    Py_XDECREF(v_sum);
    Py_XDECREF(v_avg);

    if (!ok) {
        Py_DECREF(d);
        return NULL;
    }
    return d;
}

static PyObject *NativeReader_num_docs(NativeReaderObject *self, PyObject *Py_UNUSED(ignored)) {
    if (reader_require_open(self) < 0) return NULL;
    return PyLong_FromUnsignedLongLong((unsigned long long)wimble_reader_num_docs(self->reader));
}

static PyObject *NativeReader_num_segments(NativeReaderObject *self, PyObject *Py_UNUSED(ignored)) {
    if (reader_require_open(self) < 0) return NULL;
    return PyLong_FromUnsignedLongLong((unsigned long long)wimble_reader_num_segments(self->reader));
}

static PyObject *NativeReader_field_count(NativeReaderObject *self, PyObject *Py_UNUSED(ignored)) {
    if (reader_require_open(self) < 0) return NULL;
    return PyLong_FromUnsignedLong((unsigned long)self->cache.count);
}

static PyObject *NativeReader_field_id(NativeReaderObject *self, PyObject *args) {
    PyObject *name = NULL;
    if (!PyArg_ParseTuple(args, "O", &name)) return NULL;
    if (reader_require_open(self) < 0) return NULL;
    uint16_t fid = 0;
    if (reader_resolve_field(self, name, &fid) < 0) return NULL;
    return PyLong_FromUnsignedLong((unsigned long)fid);
}

static PyObject *NativeReader_schema_json(NativeReaderObject *self, PyObject *Py_UNUSED(ignored)) {
    if (reader_require_open(self) < 0) return NULL;
    char *json = NULL;
    int32_t st = wimble_reader_schema_json(self->reader, &json);
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    PyObject *res = PyUnicode_FromString(json ? json : "{}");
    wimble_string_free(json);
    return res;
}

static PyMethodDef NativeReader_methods[] = {
    {"open", (PyCFunction)NativeReader_open, METH_VARARGS | METH_CLASS, "Open a lock-free reader."},
    {"refresh", (PyCFunction)NativeReader_refresh, METH_NOARGS, "Reload latest committed snapshot."},
    {"close", (PyCFunction)NativeReader_close, METH_NOARGS, "Close the reader."},
    {"prepare", (PyCFunction)(void (*)(void))NativeReader_prepare, METH_VARARGS | METH_KEYWORDS, "Compile a reusable prepared query."},
    {"search", (PyCFunction)(void (*)(void))NativeReader_search, METH_VARARGS | METH_KEYWORDS, "Run full-text search."},
    {"search_prepared", (PyCFunction)(void (*)(void))NativeReader_search_prepared, METH_VARARGS | METH_KEYWORDS, "Run a prepared query."},
    {"search_sorted", (PyCFunction)(void (*)(void))NativeReader_search_sorted, METH_VARARGS | METH_KEYWORDS, "Run sorted search."},
    {"count", (PyCFunction)(void (*)(void))NativeReader_count, METH_VARARGS | METH_KEYWORDS, "Count matching documents."},
    {"count_prepared", (PyCFunction)NativeReader_count_prepared, METH_VARARGS, "Count matching documents for a prepared query."},
    {"knn", (PyCFunction)(void (*)(void))NativeReader_knn, METH_VARARGS | METH_KEYWORDS, "Run dense, sparse, or multi-vector (MUVERA) nearest-neighbor search."},
    {"multi_knn", (PyCFunction)(void (*)(void))NativeReader_knn, METH_VARARGS | METH_KEYWORDS, "Run multi-vector (ColBERT/MUVERA) nearest-neighbor search."},
    {"sparse_search", (PyCFunction)(void (*)(void))NativeReader_sparse_search, METH_VARARGS | METH_KEYWORDS, "Run sparse vector search."},
    {"hybrid", (PyCFunction)(void (*)(void))NativeReader_hybrid, METH_VARARGS | METH_KEYWORDS, "Run BM25 + vector (dense, sparse, or multi-vector MUVERA) RRF hybrid search."},
    {"doc", (PyCFunction)NativeReader_doc, METH_VARARGS, "Fetch stored fields for (segment, doc_id)."},
    {"agg_terms", (PyCFunction)(void (*)(void))NativeReader_agg_terms, METH_VARARGS | METH_KEYWORDS, "Run exact terms aggregation."},
    {"agg_stats", (PyCFunction)(void (*)(void))NativeReader_agg_stats, METH_VARARGS | METH_KEYWORDS, "Run exact numeric stats aggregation."},
    {"num_docs", (PyCFunction)NativeReader_num_docs, METH_NOARGS, "Number of live documents."},
    {"num_segments", (PyCFunction)NativeReader_num_segments, METH_NOARGS, "Number of segments."},
    {"field_count", (PyCFunction)NativeReader_field_count, METH_NOARGS, "Number of schema fields."},
    {"field_id", (PyCFunction)NativeReader_field_id, METH_VARARGS, "Resolve a field name to its numeric id."},
    {"schema_json", (PyCFunction)NativeReader_schema_json, METH_NOARGS, "Return schema JSON."},
    {NULL, NULL, 0, NULL}
};

static PyType_Slot NativeReader_slots[] = {
    {Py_tp_dealloc, (void *)NativeReader_dealloc},
    {Py_tp_methods, NativeReader_methods},
    {0, NULL}
};

static PyType_Spec NativeReader_spec = {
    "wimble._native.NativeReader",
    sizeof(NativeReaderObject),
    0,
    Py_TPFLAGS_DEFAULT,
    NativeReader_slots
};

/* -------------------------------------------------------------------------
 * Module-level functions
 * ------------------------------------------------------------------------- */

static PyObject *mod_abi_version(PyObject *self, PyObject *Py_UNUSED(ignored)) {
    (void)self;
    return PyLong_FromUnsignedLong((unsigned long)wimble_abi_version());
}

static PyObject *mod_version(PyObject *self, PyObject *Py_UNUSED(ignored)) {
    (void)self;
    return PyUnicode_FromString(wimble_version());
}

static PyObject *mod_check(PyObject *self, PyObject *args) {
    (void)self;
    const char *path = NULL;
    if (!PyArg_ParseTuple(args, "s", &path)) return NULL;
    int32_t st;
    Py_BEGIN_ALLOW_THREADS
    st = wimble_check(path);
    Py_END_ALLOW_THREADS
    if (st != WIMBLE_OK) {
        raise_wimble_error(st, NULL);
        return NULL;
    }
    Py_RETURN_NONE;
}

static PyObject *mod_set_error_type(PyObject *self, PyObject *args) {
    (void)self;
    PyObject *err_type = NULL;
    if (!PyArg_ParseTuple(args, "O", &err_type)) return NULL;
    Py_INCREF(err_type);
    Py_XDECREF(g_wimble_error_type);
    g_wimble_error_type = err_type;
    Py_RETURN_NONE;
}

static PyMethodDef module_methods[] = {
    {"abi_version", mod_abi_version, METH_NOARGS, "Return Wimble C ABI version."},
    {"version", mod_version, METH_NOARGS, "Return Wimble library version string."},
    {"check", mod_check, METH_VARARGS, "Verify index checksums and integrity."},
    {"_set_error_type", mod_set_error_type, METH_VARARGS, "Register Python WimbleError class."},
    {NULL, NULL, 0, NULL}
};

static struct PyModuleDef module_def = {
    PyModuleDef_HEAD_INIT,
    "_native",
    "Zero-overhead CPython Stable ABI native binding for Wimble.",
    -1,
    module_methods,
    NULL,
    NULL,
    NULL,
    NULL
};

PyMODINIT_FUNC PyInit__native(void) {
    PyObject *m = PyModule_Create(&module_def);
    if (!m) return NULL;

    g_writer_type = (PyTypeObject *)PyType_FromSpec(&NativeWriter_spec);
    if (!g_writer_type) { Py_DECREF(m); return NULL; }

    g_reader_type = (PyTypeObject *)PyType_FromSpec(&NativeReader_spec);
    if (!g_reader_type) { Py_DECREF(m); return NULL; }

    g_pq_type = (PyTypeObject *)PyType_FromSpec(&NativePreparedQuery_spec);
    if (!g_pq_type) { Py_DECREF(m); return NULL; }

    if (PyModule_AddObject(m, "NativeWriter", (PyObject *)g_writer_type) < 0 ||
        PyModule_AddObject(m, "NativeReader", (PyObject *)g_reader_type) < 0 ||
        PyModule_AddObject(m, "NativePreparedQuery", (PyObject *)g_pq_type) < 0) {
        Py_DECREF(m);
        return NULL;
    }
    return m;
}
