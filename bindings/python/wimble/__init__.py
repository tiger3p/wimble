"""In-process embedded full-text, vector (HNSW/sparse), and aggregation search powered by Wimble.

Backed by a CPython Stable ABI (cp311-abi3) native C extension calling `libwimble`'s
zero-copy binary C ABI directly:
- Zero JSON serialization on ingest, search, KNN, hybrid, stored-field, and aggregation paths.
- Zero-copy buffer protocol (`numpy.ndarray(dtype=np.float32)`, `array('f')`, `memoryview`).
- GIL released around every search, KNN, hybrid, batch ingest, commit, and optimize call.
- Lock-free concurrent `Reader` with reusable per-thread scratch workspaces (`PreparedQuery`).
"""

from __future__ import annotations

import json
import os
from enum import IntEnum
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

from . import _native

__all__ = [
    "Index",
    "Reader",
    "Writer",
    "PreparedQuery",
    "Status",
    "VectorMode",
    "WimbleError",
    "abi_version",
    "version",
    "check",
]


class Status(IntEnum):
    OK = 0
    INVALID_ARG = -1
    INVALID_SCHEMA = -2
    INVALID_DOCUMENT = -3
    INVALID_QUERY = -4
    UNKNOWN_FIELD = -5
    FIELD_TYPE_MISMATCH = -6
    IO = -7
    CORRUPT = -8
    OUT_OF_MEMORY = -9
    INTERNAL = -10


class VectorMode(IntEnum):
    AUTOMATIC = 0
    EXACT = 1
    ANN = 2


_MODE_MAP = {
    "automatic": VectorMode.AUTOMATIC,
    "auto": VectorMode.AUTOMATIC,
    "exact": VectorMode.EXACT,
    "ann": VectorMode.ANN,
}


def _parse_mode(mode: int | str | VectorMode) -> int:
    if isinstance(mode, int):
        return int(mode)
    key = str(mode).strip().lower()
    if key not in _MODE_MAP:
        raise ValueError(f"invalid vector search mode: {mode!r} (expected automatic, exact, or ann)")
    return int(_MODE_MAP[key])


class WimbleError(RuntimeError):
    """Typed error returned by the Wimble C ABI."""

    def __init__(self, status: int, message: str) -> None:
        try:
            self.status: Status | int = Status(status)
        except ValueError:
            self.status = status
        super().__init__(message)


_native._set_error_type(WimbleError)


def abi_version() -> int:
    return int(_native.abi_version())


def version() -> str:
    return str(_native.version())


def check(path: str | os.PathLike[str]) -> None:
    """Verify segment checksums and index structure on disk."""
    _native.check(os.fspath(path))


class PreparedQuery:
    """Compiled query bound to a `Reader` snapshot for repeated zero-parse execution."""

    __slots__ = ("_raw",)

    def __init__(self, raw: Any) -> None:
        self._raw = raw

    def close(self) -> None:
        self._raw.close()

    def __enter__(self) -> PreparedQuery:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()


class Reader:
    """Immutable, lock-free concurrent reader over committed index snapshots.

    Multiple Python threads may execute `search`, `search_prepared`, `knn`, `hybrid`,
    `doc`, `agg_terms`, and `agg_stats` simultaneously with the GIL released.
    """

    __slots__ = ("_raw", "path")

    def __init__(self, raw: Any, path: Path) -> None:
        self._raw = raw
        self.path = path

    @classmethod
    def open(cls, path: str | os.PathLike[str]) -> Reader:
        p = Path(path)
        return cls(_native.NativeReader.open(os.fspath(p)), p)

    def refresh(self) -> bool:
        """Reload the latest committed snapshot. Returns True if generation changed."""
        return bool(self._raw.refresh())

    def close(self) -> None:
        self._raw.close()

    def __enter__(self) -> Reader:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()

    def prepare(self, query: str, *, filter: str = "") -> PreparedQuery:
        return PreparedQuery(self._raw.prepare(query, filter))

    def search(
        self,
        query: str,
        *,
        filter: str = "",
        limit: int = 10,
        fetch_docs: bool = True,
    ) -> list[tuple[Any, ...]]:
        """Run full-text BM25 search.

        Returns `(segment, doc_id, score, fields)` tuples when `fetch_docs=True`,
        or `(segment, doc_id, score)` tuples when `fetch_docs=False` (skips stored-field reads).
        """
        return self._raw.search(query, filter, limit, fetch_docs)

    def search_prepared(
        self,
        prepared: PreparedQuery,
        *,
        limit: int = 10,
        fetch_docs: bool = True,
    ) -> list[tuple[Any, ...]]:
        return self._raw.search_prepared(prepared._raw, limit, fetch_docs)

    def search_sorted(
        self,
        query: str,
        sort_field: str | int,
        *,
        desc: bool = False,
        filter: str = "",
        limit: int = 10,
        fetch_docs: bool = True,
    ) -> list[tuple[Any, ...]]:
        return self._raw.search_sorted(query, sort_field, desc, filter, limit, fetch_docs)

    def count(self, query: str, *, filter: str = "") -> int:
        return int(self._raw.count(query, filter))

    def count_prepared(self, prepared: PreparedQuery) -> int:
        return int(self._raw.count_prepared(prepared._raw))

    def knn(
        self,
        field: str | int,
        vector: Any,
        *,
        filter: str = "",
        limit: int = 10,
        mode: int | str | VectorMode = VectorMode.AUTOMATIC,
        fetch_docs: bool = True,
        ef_search: int = 0,
        rescore_multiplier: int = 0,
    ) -> list[tuple[Any, ...]]:
        """Run dense, sparse, or multi-vector (MUVERA) search (zero-copy for 1-D and 2-D float32 buffers)."""
        return self._raw.knn(field, vector, filter, limit, _parse_mode(mode), fetch_docs, ef_search, rescore_multiplier)

    def multi_knn(
        self,
        field: str | int,
        matrix: Any,
        *,
        filter: str = "",
        limit: int = 10,
        mode: int | str | VectorMode = VectorMode.AUTOMATIC,
        fetch_docs: bool = True,
        ef_search: int = 0,
        rescore_multiplier: int = 0,
    ) -> list[tuple[Any, ...]]:
        """Run 2-D `(rows, dim)` multi-vector search (MUVERA / MaxSim; zero-copy for 2-D float32 NumPy / memoryview)."""
        return self._raw.multi_knn(field, matrix, filter, limit, _parse_mode(mode), fetch_docs, ef_search, rescore_multiplier)

    def sparse_search(
        self,
        field: str | int,
        indices: Any,
        values: Any,
        *,
        filter: str = "",
        limit: int = 10,
        mode: int | str | VectorMode = VectorMode.AUTOMATIC,
        fetch_docs: bool = True,
    ) -> list[tuple[Any, ...]]:
        return self._raw.sparse_search(field, indices, values, filter, limit, _parse_mode(mode), fetch_docs)

    def hybrid(
        self,
        query: str,
        field: str | int,
        vector: Any,
        *,
        filter: str = "",
        limit: int = 10,
        rrf_k: float = 60.0,
        lexical_weight: float = 1.0,
        vector_weight: float = 1.0,
        mode: int | str | VectorMode = VectorMode.AUTOMATIC,
        fetch_docs: bool = True,
    ) -> list[tuple[Any, ...]]:
        return self._raw.hybrid(
            query, field, vector, filter, limit,
            float(rrf_k), float(lexical_weight), float(vector_weight),
            _parse_mode(mode), fetch_docs,
        )

    def doc(self, segment: int, doc_id: int) -> dict[str, Any]:
        return self._raw.doc(segment, doc_id)

    def agg_terms(
        self,
        field: str | int,
        *,
        query: str = "*",
        filter: str = "",
        limit: int = 10,
    ) -> list[tuple[str, int]]:
        return self._raw.agg_terms(field, query, filter, limit)

    def agg_stats(
        self,
        field: str | int,
        *,
        query: str = "*",
        filter: str = "",
    ) -> dict[str, Any]:
        return self._raw.agg_stats(field, query, filter)

    def num_docs(self) -> int:
        return int(self._raw.num_docs())

    def num_segments(self) -> int:
        return int(self._raw.num_segments())

    def field_count(self) -> int:
        return int(self._raw.field_count())

    def field_id(self, name: str) -> int:
        return int(self._raw.field_id(name))

    def schema(self) -> dict[str, Any]:
        return json.loads(self._raw.schema_json())

    def stats(self) -> dict[str, Any]:
        return {
            "path": os.fspath(self.path),
            "num_docs": self.num_docs(),
            "num_segments": self.num_segments(),
            "field_count": self.field_count(),
        }


class Writer:
    """Exclusive single-writer handle for zero-copy binary document ingest and commits."""

    __slots__ = ("_raw", "path")

    def __init__(self, raw: Any, path: Path) -> None:
        self._raw = raw
        self.path = path

    @classmethod
    def create(cls, path: str | os.PathLike[str], schema: Mapping[str, Any] | str) -> Writer:
        p = Path(path)
        schema_str = schema if isinstance(schema, str) else json.dumps(schema, separators=(",", ":"))
        return cls(_native.NativeWriter.create(os.fspath(p), schema_str), p)

    @classmethod
    def open(cls, path: str | os.PathLike[str]) -> Writer:
        p = Path(path)
        return cls(_native.NativeWriter.open(os.fspath(p)), p)

    def close(self) -> None:
        self._raw.close()

    def __enter__(self) -> Writer:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()

    def add(self, doc: Mapping[str, Any]) -> None:
        self._raw.add(doc)

    def add_many(self, docs: Iterable[Mapping[str, Any]], *, threads: int = 1) -> int:
        seq = docs if isinstance(docs, (list, tuple)) else list(docs)
        return int(self._raw.add_many(seq, threads))

    def update(self, key_field: str, key_value: str, doc: Mapping[str, Any]) -> int:
        return int(self._raw.update(key_field, key_value, doc))

    def delete(self, field: str, term: str) -> int:
        return int(self._raw.delete_term(field, term))

    def delete_query(self, query: str) -> int:
        return int(self._raw.delete_query(query))

    def commit(self) -> None:
        self._raw.commit()

    def rollback(self) -> None:
        self._raw.rollback()

    def optimize(self) -> None:
        self._raw.optimize()

    def field_id(self, name: str) -> int:
        return int(self._raw.field_id(name))

    def schema(self) -> dict[str, Any]:
        return json.loads(self._raw.schema_json())


class Index:
    """Ergonomic combined Writer + auto-refreshed Reader handle for single-process scripts.

    For multi-threaded read workloads or zero-allocation query loops, prefer using
    `Writer` and `Reader` (with `reader.prepare(...)`) directly.
    """

    __slots__ = ("path", "_writer", "_reader")

    def __init__(self, writer: Writer) -> None:
        self.path = writer.path
        self._writer: Writer | None = writer
        self._reader: Reader | None = None

    @classmethod
    def create(cls, path: str | os.PathLike[str], schema: Mapping[str, Any] | str) -> Index:
        return cls(Writer.create(path, schema))

    @classmethod
    def open(cls, path: str | os.PathLike[str]) -> Index:
        return cls(Writer.open(path))

    @property
    def writer(self) -> Writer:
        if self._writer is None:
            raise RuntimeError("Index is closed")
        return self._writer

    @property
    def reader(self) -> Reader:
        if self._writer is None:
            raise RuntimeError("Index is closed")
        if self._reader is None:
            self._reader = Reader.open(self.path)
        return self._reader

    def close(self) -> None:
        if self._reader is not None:
            self._reader.close()
            self._reader = None
        if self._writer is not None:
            self._writer.close()
            self._writer = None

    def __enter__(self) -> Index:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()

    def add(self, doc: Mapping[str, Any]) -> None:
        self.writer.add(doc)

    def add_many(self, docs: Iterable[Mapping[str, Any]], *, threads: int = 1) -> int:
        return self.writer.add_many(docs, threads=threads)

    def update(self, key_field: str, key_value: str, doc: Mapping[str, Any]) -> int:
        return self.writer.update(key_field, key_value, doc)

    def delete(self, field: str, term: str) -> int:
        return self.writer.delete(field, term)

    def delete_query(self, query: str) -> int:
        return self.writer.delete_query(query)

    def commit(self) -> None:
        self.writer.commit()
        if self._reader is not None:
            self._reader.refresh()

    def rollback(self) -> None:
        self.writer.rollback()

    def optimize(self) -> None:
        self.writer.optimize()
        if self._reader is not None:
            self._reader.refresh()

    def prepare(self, query: str, *, filter: str = "") -> PreparedQuery:
        return self.reader.prepare(query, filter=filter)

    def search(
        self,
        query: str,
        *,
        filter: str = "",
        sort: str | None = None,
        limit: int = 10,
        fetch_docs: bool = True,
    ) -> list[tuple[Any, ...]]:
        if sort:
            if ":" in sort:
                sort_field, direction = sort.rsplit(":", 1)
                desc = direction.lower() == "desc"
            else:
                sort_field, desc = sort, False
            return self.reader.search_sorted(
                query, sort_field, desc=desc, filter=filter, limit=limit, fetch_docs=fetch_docs
            )
        return self.reader.search(query, filter=filter, limit=limit, fetch_docs=fetch_docs)

    def search_prepared(
        self,
        prepared: PreparedQuery,
        *,
        limit: int = 10,
        fetch_docs: bool = True,
    ) -> list[tuple[Any, ...]]:
        return self.reader.search_prepared(prepared, limit=limit, fetch_docs=fetch_docs)

    def count(self, query: str = "*", *, filter: str = "") -> int:
        return self.reader.count(query, filter=filter)

    def knn(
        self,
        field: str | int,
        vector: Any,
        *,
        filter: str = "",
        limit: int = 10,
        mode: int | str | VectorMode = VectorMode.AUTOMATIC,
        fetch_docs: bool = True,
        ef_search: int = 0,
        rescore_multiplier: int = 0,
    ) -> list[tuple[Any, ...]]:
        return self.reader.knn(
            field, vector, filter=filter, limit=limit, mode=mode,
            fetch_docs=fetch_docs, ef_search=ef_search, rescore_multiplier=rescore_multiplier,
        )

    def multi_knn(
        self,
        field: str | int,
        matrix: Any,
        *,
        filter: str = "",
        limit: int = 10,
        mode: int | str | VectorMode = VectorMode.AUTOMATIC,
        fetch_docs: bool = True,
        ef_search: int = 0,
        rescore_multiplier: int = 0,
    ) -> list[tuple[Any, ...]]:
        return self.reader.multi_knn(
            field, matrix, filter=filter, limit=limit, mode=mode,
            fetch_docs=fetch_docs, ef_search=ef_search, rescore_multiplier=rescore_multiplier,
        )

    def hybrid(
        self,
        query: str,
        field: str | int,
        vector: Any,
        *,
        filter: str = "",
        limit: int = 10,
        rrf_k: float = 60.0,
        lexical_weight: float = 1.0,
        vector_weight: float = 1.0,
        mode: int | str | VectorMode = VectorMode.AUTOMATIC,
        fetch_docs: bool = True,
    ) -> list[tuple[Any, ...]]:
        return self.reader.hybrid(
            query, field, vector,
            filter=filter, limit=limit, rrf_k=rrf_k,
            lexical_weight=lexical_weight, vector_weight=vector_weight,
            mode=mode, fetch_docs=fetch_docs,
        )

    def doc(self, segment: int, doc_id: int) -> dict[str, Any]:
        return self.reader.doc(segment, doc_id)

    def agg_terms(
        self,
        field: str | int,
        *,
        query: str = "*",
        filter: str = "",
        limit: int = 10,
    ) -> list[tuple[str, int]]:
        return self.reader.agg_terms(field, query=query, filter=filter, limit=limit)

    def agg_stats(
        self,
        field: str | int,
        *,
        query: str = "*",
        filter: str = "",
    ) -> dict[str, Any]:
        return self.reader.agg_stats(field, query=query, filter=filter)

    def stats(self) -> dict[str, Any]:
        return self.reader.stats()

    def schema(self) -> dict[str, Any]:
        return self.writer.schema()
