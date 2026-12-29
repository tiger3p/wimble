// macOS. Run after both release builds, with a fresh directory for the measurements.
import { spawnSync } from "node:child_process";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { resolve, join } from "node:path";

const [fixture, manifestPath, zig, tantivy, output, ...options] = process.argv.slice(2);
if (!output || options.length !== 0) {
  throw new Error("Usage: node run.mjs BINARY MANIFEST ZIG TANTIVY NEW_DIRECTORY");
}
const expected = JSON.parse(readFileSync(manifestPath));
const binaries = { zig: resolve(zig), tantivy: resolve(tantivy) };
mkdirSync(output);
for (const [i, engine] of ["tantivy", "zig", "zig", "tantivy"].entries()) {
  const name = [engine, i + 1].join("-");
  const index = join(output, name);
  mkdirSync(index);
  const engineOptions = engine === "zig" ? options : [];
  const run = spawnSync("/usr/bin/time", ["-l", binaries[engine], fixture, index, String(expected.docs), ...engineOptions], { encoding: "utf8" });
  const log = (run.stdout ?? "") + (run.stderr ?? "");
  writeFileSync(join(output, name + ".log"), log);
  if (run.error) throw run.error;
  if (run.status !== 0) throw new Error(name + " failed; inspect the run log");
  const values = Object.fromEntries([...log.matchAll(/\b(\w+)=(\d+)\b/g)].map(([, key, val]) => [key, Number(val)]));
  if (values.docs !== expected.docs || values.title_history !== expected.titleHits || values.body_history !== expected.bodyHits) {
    throw new Error(name + " returned an unexpected count");
  }
  const size = spawnSync("du", ["-sk", index], { encoding: "utf8" });
  if (size.status !== 0) throw new Error("Unable to measure index size");
  const diskSegments = JSON.parse(readFileSync(join(index, "meta.json"))).segments.length;
  writeFileSync(join(output, name + ".json"), JSON.stringify({ engine, options: engineOptions, ...values, diskSegments, allocatedKiB: Number(size.stdout.split(/\s+/)[0]) }, null, 2));
  console.log(name, values.search_done_ms, "ms");
  rmSync(index, { recursive: true });
}
