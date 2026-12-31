#!/usr/bin/env node
/**
 * End-to-end stdio test for `wimble-mcp` backed by `zig-out/bin/wimble`.
 */

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import readline from "node:readline";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../..");
const WIMBLE_BIN = process.env.WIMBLE_BIN || path.join(REPO_ROOT, "zig-out/bin/wimble");
const MCP_SCRIPT = path.join(__dirname, "wimble-mcp.mjs");

async function main() {
  assert.ok(fs.existsSync(WIMBLE_BIN), `missing ${WIMBLE_BIN}; run 'zig build' first`);
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "wimble-mcp-e2e-"));
  const indexDir = path.join(tmpDir, "idx");

  const proc = spawn(process.execPath, [MCP_SCRIPT], {
    env: { ...process.env, WIMBLE_BIN, WIMBLE_INDEX_DIR: indexDir },
    stdio: ["pipe", "pipe", "pipe"],
  });

  const rl = readline.createInterface({ input: proc.stdout });
  const pending = new Map();
  rl.on("line", (line) => {
    const msg = JSON.parse(line);
    const fn = pending.get(msg.id);
    if (fn) {
      pending.delete(msg.id);
      fn(msg);
    }
  });

  let nextId = 1;
  function rpc(method, params) {
    const id = nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`timeout on ${method}`)), 15000);
      pending.set(id, (msg) => {
        clearTimeout(timer);
        resolve(msg);
      });
      proc.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    });
  }

  try {
    const initRes = await rpc("initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "test", version: "1.0" } });
    assert.equal(initRes.result.serverInfo.name, "wimble-mcp");

    const listRes = await rpc("tools/list", {});
    assert.ok(listRes.result.tools.length >= 9);

    const call = async (name, args = {}) => {
      const r = await rpc("tools/call", { name, arguments: args });
      assert.ok(!r.result.isError, JSON.stringify(r));
      return JSON.parse(r.result.content[0].text);
    };

    await call("init_index", {
      schema: {
        fields: [
          { name: "id", type: "string", indexed: true, stored: true, fast: true },
          { name: "title", type: "text", stored: true },
          { name: "embedding", type: "vector", dimensions: 3, metric: "cosine", algorithm: "hnsw" },
          { name: "colbert", type: "vector", vector_kind: "multi_dense", dimensions: 3, metric: "cosine", algorithm: "muvera", on_disk: true },
        ],
      },
    });

    const added = await call("add_documents", {
      documents: [
        { id: "a", title: "Zig embedded search", embedding: [0.95, 0.05, 0.0], colbert: [[0.95, 0.05, 0.0], [0.85, 0.15, 0.1]] },
        { id: "b", title: "Vector HNSW nearest neighbor", embedding: [0.1, 0.95, 0.0], colbert: [[0.05, 0.95, 0.0], [0.1, 0.85, 0.25]] },
      ],
    });
    assert.equal(added.added, 2);

    const lex = await call("search", { query: "zig", limit: 5 });
    assert.equal(lex.total_hits, 1);
    assert.equal(lex.hits[0].fields.id, "a");

    const knn = await call("knn", { field: "embedding", values: [0.05, 0.98, 0.0], limit: 1 });
    assert.equal(knn.hits[0].fields.id, "b");

    const hyb = await call("hybrid", { query: "search", field: "embedding", values: [0.95, 0.05, 0.0], limit: 2 });
    assert.equal(hyb.hits[0].fields.id, "a");

    const mvKnn = await call("knn", { field: "colbert", values: [[0.05, 0.98, 0.0], [0.1, 0.88, 0.2]], mode: "ann", limit: 1 });
    assert.equal(mvKnn.hits[0].fields.id, "b");

    const mvHyb = await call("hybrid", { query: "zig", field: "colbert", values: [[0.95, 0.05, 0.0], [0.85, 0.15, 0.1]], mode: "ann", limit: 2 });
    assert.equal(mvHyb.hits[0].fields.id, "a");

    const del = await call("delete_documents", { field: "id", term: "b" });
    assert.equal(del.deleted, 1);

    await call("optimize_index");
    const st = await call("index_stats");
    assert.equal(st.num_docs, 1);

    const chk = await call("check_index");
    assert.equal(chk.ok, true);

    console.log("PASS: wimble-mcp E2E verified (init, add, search, knn, hybrid, delete, optimize, stats, check).");
  } finally {
    proc.kill();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
