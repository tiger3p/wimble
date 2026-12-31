#!/usr/bin/env node
/**
 * Zero-dependency Model Context Protocol (MCP) stdio server for embedded Wimble.
 *
 * Delegates every operation directly to the native `wimble` CLI binary via
 * `execFile` (no shell interpolation, zero npm runtime dependencies).
 */

import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import readline from "node:readline";
import { fileURLToPath } from "node:url";

const SERVER_INFO = {
  name: "wimble-mcp",
  version: "0.3.0",
};

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_INDEX_DIR = process.env.WIMBLE_INDEX_DIR || "";
const TIMEOUT_MS = Math.max(1000, Number(process.env.WIMBLE_TIMEOUT_MS || 30000));

function resolveWimbleBin() {
  if (process.env.WIMBLE_BIN) return process.env.WIMBLE_BIN;
  const sibling = path.resolve(__dirname, "../../zig-out/bin/wimble");
  if (fs.existsSync(sibling)) return sibling;
  return "wimble";
}

function resolveIndexDir(input) {
  const dir = typeof input?.index_dir === "string" && input.index_dir.trim() !== ""
    ? input.index_dir.trim()
    : DEFAULT_INDEX_DIR;
  if (!dir) {
    throw new Error("index_dir is required (pass 'index_dir' or set WIMBLE_INDEX_DIR)");
  }
  return dir;
}

function runWimble(args, stdinText = null) {
  return new Promise((resolve, reject) => {
    const bin = resolveWimbleBin();
    const child = execFile(
      bin,
      args,
      { timeout: TIMEOUT_MS, maxBuffer: 16 * 1024 * 1024 },
      (err, stdout, stderr) => {
        if (err) {
          const msg = (stderr || err.message || String(err)).trim();
          reject(new Error(`wimble ${args[0] || ""} failed: ${msg}`));
          return;
        }
        try {
          resolve(JSON.parse(stdout));
        } catch {
          resolve({ raw: stdout.trim() });
        }
      },
    );
    if (stdinText !== null && child.stdin) {
      child.stdin.on("error", () => {});
      child.stdin.end(stdinText);
    }
  });
}

const TOOLS = [
  {
    name: "init_index",
    description: "Create a new embedded Wimble index directory with an optional JSON schema (defaults to id/title/body/tags).",
    inputSchema: {
      type: "object",
      properties: {
        index_dir: { type: "string", description: "Target index directory path (defaults to WIMBLE_INDEX_DIR)" },
        schema: { type: "object", description: "Optional Wimble JSON schema ({ fields: [...] })" },
      },
    },
  },
  {
    name: "add_documents",
    description: "Add one or more JSON documents to a Wimble index and commit.",
    inputSchema: {
      type: "object",
      properties: {
        index_dir: { type: "string" },
        documents: {
          type: "array",
          items: { type: "object" },
          description: "Array of JSON document objects matching the index schema",
        },
      },
      required: ["documents"],
    },
  },
  {
    name: "search",
    description: "Search a Wimble index using BM25 full-text queries, optional range/boolean filters, sorting, and exact aggregations.",
    inputSchema: {
      type: "object",
      properties: {
        index_dir: { type: "string" },
        query: { type: "string", description: "Query string (e.g. 'zig AND search', default '*')" },
        filter: { type: "string", description: "Optional filter expression (e.g. 'price:[100 TO 500]')" },
        limit: { type: "integer", minimum: 1, maximum: 1000, default: 10 },
        sort: { type: "object", properties: { field: { type: "string" }, desc: { type: "boolean" } } },
        aggs: { type: "object", description: "Optional named aggregations (terms, stats)" },
      },
    },
  },
  {
    name: "knn",
    description: "Run dense HNSW/flat, sparse, or multi-vector (MUVERA) nearest-neighbor search against a Wimble index.",
    inputSchema: {
      type: "object",
      properties: {
        index_dir: { type: "string" },
        field: { type: "string", description: "Vector field name" },
        values: { type: "array", description: "1-D number[] for dense/sparse, or 2-D number[][] for multi_dense (MUVERA)" },
        indices: { type: "array", items: { type: "integer" }, description: "Optional sparse vector indices" },
        filter: { type: "string" },
        limit: { type: "integer", minimum: 1, maximum: 1000, default: 10 },
        mode: { type: "string", enum: ["automatic", "exact", "ann"], default: "automatic" },
      },
      required: ["field", "values"],
    },
  },
  {
    name: "hybrid",
    description: "Run BM25 + vector (dense, sparse, or multi-vector MUVERA) Reciprocal Rank Fusion (RRF) hybrid search.",
    inputSchema: {
      type: "object",
      properties: {
        index_dir: { type: "string" },
        query: { type: "string" },
        field: { type: "string" },
        values: { type: "array", description: "1-D number[] for dense/sparse, or 2-D number[][] for multi_dense (MUVERA)" },
        indices: { type: "array", items: { type: "integer" }, description: "Optional sparse vector indices" },
        filter: { type: "string" },
        limit: { type: "integer", minimum: 1, maximum: 1000, default: 10 },
        rrf_k: { type: "number", default: 60 },
        mode: { type: "string", enum: ["automatic", "exact", "ann"], default: "automatic" },
      },
      required: ["query", "field", "values"],
    },
  },
  {
    name: "delete_documents",
    description: "Delete matching documents by exact field/term or query expression and commit.",
    inputSchema: {
      type: "object",
      properties: {
        index_dir: { type: "string" },
        field: { type: "string" },
        term: { type: "string" },
        query: { type: "string" },
      },
    },
  },
  {
    name: "optimize_index",
    description: "Force-merge segments and reclaim deleted documents in a Wimble index.",
    inputSchema: {
      type: "object",
      properties: { index_dir: { type: "string" } },
    },
  },
  {
    name: "index_stats",
    description: "Inspect document count, segment count, and schema of a Wimble index.",
    inputSchema: {
      type: "object",
      properties: { index_dir: { type: "string" } },
    },
  },
  {
    name: "check_index",
    description: "Verify all segment checksums and index structure of a Wimble index.",
    inputSchema: {
      type: "object",
      properties: { index_dir: { type: "string" } },
    },
  },
];

async function callTool(name, input = {}) {
  const dir = resolveIndexDir(input);
  switch (name) {
    case "init_index": {
      const args = ["init", dir];
      if (input.schema && typeof input.schema === "object") {
        args.push("--schema", JSON.stringify(input.schema));
      } else {
        args.push("--default");
      }
      return runWimble(args);
    }
    case "add_documents": {
      if (!Array.isArray(input.documents) || input.documents.length === 0) {
        throw new Error("documents must be a non-empty array of JSON objects");
      }
      return runWimble(["add", dir, "-"], JSON.stringify(input.documents));
    }
    case "search": {
      const req = {
        query: typeof input.query === "string" ? input.query : "*",
        limit: typeof input.limit === "number" ? input.limit : 10,
      };
      if (typeof input.filter === "string" && input.filter.length > 0) req.filter = input.filter;
      if (input.sort && typeof input.sort === "object") req.sort = input.sort;
      if (input.aggs && typeof input.aggs === "object") req.aggs = input.aggs;
      return runWimble(["search", dir, "--json", "-"], JSON.stringify(req));
    }
    case "knn": {
      if (typeof input.field !== "string" || !Array.isArray(input.values)) {
        throw new Error("field and values are required");
      }
      const vec = {
        field: input.field,
        values: input.values,
        mode: typeof input.mode === "string" ? input.mode : "automatic",
      };
      if (Array.isArray(input.indices)) vec.indices = input.indices;
      const req = {
        limit: typeof input.limit === "number" ? input.limit : 10,
        vector: vec,
      };
      if (typeof input.filter === "string" && input.filter.length > 0) req.filter = input.filter;
      return runWimble(["search", dir, "--json", "-"], JSON.stringify(req));
    }
    case "hybrid": {
      if (typeof input.query !== "string" || typeof input.field !== "string" || !Array.isArray(input.values)) {
        throw new Error("query, field, and values are required");
      }
      const vec = {
        field: input.field,
        values: input.values,
        mode: typeof input.mode === "string" ? input.mode : "automatic",
        hybrid: { rrf_k: typeof input.rrf_k === "number" ? input.rrf_k : 60 },
      };
      if (Array.isArray(input.indices)) vec.indices = input.indices;
      const req = {
        query: input.query,
        limit: typeof input.limit === "number" ? input.limit : 10,
        vector: vec,
      };
      if (typeof input.filter === "string" && input.filter.length > 0) req.filter = input.filter;
      return runWimble(["search", dir, "--json", "-"], JSON.stringify(req));
    }
    case "delete_documents": {
      if (typeof input.query === "string" && input.query.length > 0) {
        return runWimble(["delete", dir, "--query", input.query]);
      }
      if (typeof input.field === "string" && typeof input.term === "string") {
        return runWimble(["delete", dir, "--field", input.field, "--term", input.term]);
      }
      throw new Error("provide either query or (field and term)");
    }
    case "optimize_index":
      return runWimble(["optimize", dir]);
    case "index_stats": {
      const [stats, schema] = await Promise.all([
        runWimble(["stats", dir]),
        runWimble(["schema", dir]),
      ]);
      return { ...stats, schema };
    }
    case "check_index":
      return runWimble(["check", dir]);
    default:
      throw new Error(`Unknown tool: ${name}`);
  }
}

function send(msg) {
  process.stdout.write(`${JSON.stringify(msg)}\n`);
}

async function handleRequest(msg) {
  if (!msg || typeof msg !== "object" || msg.jsonrpc !== "2.0") return;
  const { id, method, params } = msg;

  if (method === "notifications/initialized") return;
  if (id === undefined || id === null) return;

  try {
    if (method === "initialize") {
      send({
        jsonrpc: "2.0",
        id,
        result: {
          protocolVersion: params?.protocolVersion || "2024-11-05",
          capabilities: { tools: { listChanged: false } },
          serverInfo: SERVER_INFO,
        },
      });
      return;
    }
    if (method === "ping") {
      send({ jsonrpc: "2.0", id, result: {} });
      return;
    }
    if (method === "tools/list") {
      send({ jsonrpc: "2.0", id, result: { tools: TOOLS } });
      return;
    }
    if (method === "tools/call") {
      const result = await callTool(params?.name, params?.arguments || {});
      send({
        jsonrpc: "2.0",
        id,
        result: {
          content: [{ type: "text", text: JSON.stringify(result, null, 2) }],
        },
      });
      return;
    }
    send({ jsonrpc: "2.0", id, error: { code: -32601, message: `Method not found: ${method}` } });
  } catch (err) {
    if (method === "tools/call") {
      send({
        jsonrpc: "2.0",
        id,
        result: {
          isError: true,
          content: [{ type: "text", text: err?.message || String(err) }],
        },
      });
    } else {
      send({ jsonrpc: "2.0", id, error: { code: -32603, message: err?.message || String(err) } });
    }
  }
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let msg;
  try {
    msg = JSON.parse(trimmed);
  } catch {
    return;
  }
  handleRequest(msg);
});
