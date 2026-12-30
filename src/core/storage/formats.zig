//! Public segment-format catalog. Concrete codecs and their tests live in storage/.
//! These aliases preserve API/type identity without forwarding runtime calls.
//!
//! 포맷 개요 (little-endian; .idx/.pos의 raw framing은 manifest 버전이 소유):
//!   .term     용어 사전 — FST + 필드별 section/offset 테이블
//!   .idx      doc/freq 포스팅 — 128개 수직 패킹, 부분 varint; 단일 블록 위치는 inline
//!   .pos      다중 블록 term의 위치 payload와 term별 cold block 경계표
//!   .fieldnorm 문서별 필드 길이 u8 손실 양자화 (BM25 정규화)
//!   .store    저장 문서 — 16KiB/최대64문서 LZ4 블록 + first_doc/byte_offset 테이블
//!   .del      삭제 문서 비트맵

const storage_io = @import("io.zig");
const norm_codec = @import("norms.zig");
const posting_codec = @import("postings.zig");
const term_codec = @import("terms.zig");
const lz4_codec = @import("lz4.zig");
const docstore_codec = @import("docstore.zig");
const deletion_codec = @import("deletions.zig");
const column_codec = @import("columns.zig");

pub const Error = storage_io.Error;
pub const PagedFile = storage_io.PagedFile;
pub const ByteSource = storage_io.ByteSource;

pub const writeHeader = storage_io.writeHeader;
pub const verifyHeader = storage_io.verifyHeader;
pub const putU32 = storage_io.putU32;
pub const putU16 = storage_io.putU16;
pub const putU64 = storage_io.putU64;
pub const getU16 = storage_io.getU16;
pub const getU32 = storage_io.getU32;
pub const getU64 = storage_io.getU64;
pub const Sink = storage_io.Sink;
pub const ListSink = storage_io.ListSink;
pub const quantizeLen = norm_codec.quantizeLen;
pub const dequantizeLen = norm_codec.dequantizeLen;

pub const format_version = storage_io.format_version;

// Public format catalog; implementations and ownership live in storage modules.

pub const postings_block_len = posting_codec.postings_block_len;
pub const BlockScoreCtx = posting_codec.BlockScoreCtx;
pub const PostingsWriteResult = posting_codec.PostingsWriteResult;
pub const writePostingsWithWorkspace = posting_codec.writePostingsWithWorkspace;
pub const PostingsWorkspace = posting_codec.PostingsWorkspace;
pub const PostingsStreamWriter = posting_codec.PostingsStreamWriter;
pub const PostingsIterator = posting_codec.PostingsIterator;
pub const postingsDocFreq = posting_codec.postingsDocFreq;
pub const packVals = posting_codec.packVals;

pub const magic_term = term_codec.magic_term;
pub const magic_fieldnorm = norm_codec.magic_fieldnorm;
pub const magic_store = docstore_codec.magic_store;
pub const magic_del = deletion_codec.magic_del;
pub const magic_column = column_codec.magic_column;

// ---------------------------------------------------------------------------
// fieldnorm: 필드 길이 손실 양자화 (Lucene류 8비트 인코딩)
//   n < 8: 정확히 n. n >= 8: byte = ((bitlen(n)-3) << 3) | ((n >> (bitlen(n)-4)) & 7)
//   복호화: (8|m) << e. 단조 증가, 상대 오차 ≤ 1/8.
// ---------------------------------------------------------------------------

pub const writeFieldNorms = norm_codec.writeFieldNorms;
pub const parseFieldNorms = norm_codec.parseFieldNorms;

pub const TermInfo = term_codec.TermInfo;
pub const FstBuilder = term_codec.FstBuilder;
pub const FstReader = term_codec.FstReader;
pub const max_term_len = term_codec.max_term_len;
pub const TermDictWriter = term_codec.TermDictWriter;
pub const TermDictReader = term_codec.TermDictReader;

pub const store_block_docs = docstore_codec.store_block_docs;
pub const store_block_bytes = docstore_codec.store_block_bytes;
pub const StoredField = docstore_codec.StoredField;
pub const DocStoreWriter = docstore_codec.DocStoreWriter;
pub const DocStoreReader = docstore_codec.DocStoreReader;
pub const lz4Compress = lz4_codec.lz4Compress;
pub const lz4Decompress = lz4_codec.lz4Decompress;

pub const DelBitmap = deletion_codec.DelBitmap;

pub const column_block_len = column_codec.column_block_len;
pub const writeColumns = column_codec.writeColumns;
pub const ColumnData = column_codec.ColumnData;
pub const ColumnStreamWriter = column_codec.ColumnStreamWriter;
pub const ColumnReader = column_codec.ColumnReader;

test {
    _ = storage_io;
}
