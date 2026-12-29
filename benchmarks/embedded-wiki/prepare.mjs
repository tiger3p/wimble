// Materialize the two stored text fields once. Engine timings start after this step.
import { createHash } from "node:crypto";
import { once } from "node:events";
import { createReadStream, createWriteStream } from "node:fs";
import { createInterface } from "node:readline";

const [input, output] = process.argv.slice(2);
if (!input || !output) throw new Error("Usage: node prepare.mjs PREPARED_JSONL NEW_BINARY");
const hash = createHash("sha256");
const sink = createWriteStream(output, { flags: "wx" });
await once(sink, "open");
const lines = createInterface({ input: createReadStream(input), crlfDelay: Infinity });
const term = /(?:^|[\x09-\x0d ])history(?=$|[\x09-\x0d ])/i;
const result = { docs: 0, bytes: 0, kinds: {}, titleHits: 0, bodyHits: 0 };

for await (const line of lines) {
  const { mutation } = JSON.parse(line);
  const { title, body } = mutation.body.fields;
  const titleBytes = Buffer.from(title);
  const bodyBytes = Buffer.from(body);
  const header = Buffer.alloc(8);
  header.writeUInt32LE(titleBytes.length);
  header.writeUInt32LE(bodyBytes.length, 4);
  for (const part of [header, titleBytes, bodyBytes]) {
    hash.update(part);
    if (!sink.write(part)) await once(sink, "drain");
  }
  result.docs++;
  result.bytes += titleBytes.length + bodyBytes.length;
  result.kinds[mutation.key.kind] = (result.kinds[mutation.key.kind] ?? 0) + 1;
  result.titleHits += Number(term.test(title));
  result.bodyHits += Number(term.test(body));
}
sink.end();
await once(sink, "finish");
console.log(JSON.stringify({ ...result, sha256: hash.digest("hex") }));
