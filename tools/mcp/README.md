# `wimble-mcp` — MCP Server for Embedded Wimble

Zero-dependency Model Context Protocol (MCP) stdio server over the local `wimble` CLI binary. Lets AI assistants create, index, search, and run vector/hybrid queries over local embedded Wimble index directories with no background server required.

## Prerequisites

- `wimble` CLI installed (`brew install tiger3p/tap/wimble` or `curl -fsSL https://raw.githubusercontent.com/tiger3p/wimble/main/scripts/install.sh | sh`)
- Node.js 22+

## Claude Desktop / Cursor / Claude Code Configuration

```json
{
  "mcpServers": {
    "wimble": {
      "command": "npx",
      "args": ["-y", "wimble-mcp"],
      "env": {
        "WIMBLE_INDEX_DIR": "/ABS/PATH/TO/MY/WIMBLE-INDEX"
      }
    }
  }
}
```

Or if installed via Homebrew / `install.sh` (which installs `wimble-mcp` on `PATH`), set `"command": "wimble-mcp"` with `"args": []`.

## Exposed Tools

- `init_index`: Create an embedded index directory with a custom or default schema
- `add_documents`: Index JSON documents and commit
- `search`: BM25 full-text search with optional filters, sorting, and aggregations (`terms`, `stats`)
- `knn`: Dense HNSW/flat, sparse, or multi-vector (MUVERA) nearest-neighbor search
- `hybrid`: BM25 + vector (dense, sparse, or multi-vector MUVERA) RRF hybrid search
- `delete_documents`: Delete by field/term or query and commit
- `optimize_index`: Merge segments and reclaim deleted documents
- `index_stats`: Document/segment counts and persisted schema
- `check_index`: Verify all segment checksums and index structure
