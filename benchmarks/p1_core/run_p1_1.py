#!/usr/bin/env python3
"""P1-1 reproducible embedded-wiki benchmark: Wimble HEAD vs Tantivy 0.26.1 vs Tantivy 0.27.0 vs Lucene 10.5.2 (async & sync merge)."""
import json, os, re, shutil, statistics, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))
import bench_common as bc

REPO = bc.REPO_ROOT
FIXTURE = os.environ.get("BURNISH_P1_WIKI_FIXTURE", "/tmp/p1_embedded_wiki/wiki.bin")
MANIFEST = os.environ.get("BURNISH_P1_WIKI_MANIFEST", "/tmp/p1_embedded_wiki/manifest.json")
OUT_JSON = bc.default_out("p1_1_results.json")

ES_LIB = os.path.join(REPO, ".work/comparison/elasticsearch-9.5.6/lib")
JAVA = os.path.join(REPO, ".work/comparison/elasticsearch-9.5.6/jdk.app/Contents/Home/bin/java")
LUCENE_CP = f"/tmp/p1_embedded_wiki/lucene-classes:{ES_LIB}/lucene-core-10.5.2.jar:{ES_LIB}/lucene-analysis-common-10.5.2.jar:{ES_LIB}/lucene-queries-10.5.2.jar"

ENGINES = {
    "wimble_head": lambda idx, docs: ["/tmp/p1_embedded_wiki/wimble-wiki", FIXTURE, idx, str(docs)],
    "tantivy_0261": lambda idx, docs: [os.path.join(REPO, "benchmarks/embedded-wiki/tantivy/target/release/tantivy-core-audit"), FIXTURE, idx, str(docs)],
    "tantivy_0270": lambda idx, docs: ["/tmp/p1_embedded_wiki/tantivy-027/target/release/tantivy-027-audit", FIXTURE, idx, str(docs)],
    "lucene_1052_async": lambda idx, docs: [JAVA, "-Xms512m", "-Xmx2g", "-cp", LUCENE_CP, "LuceneEmbeddedWiki", FIXTURE, idx, str(docs), "64", "0"],
    "lucene_1052_sync": lambda idx, docs: [JAVA, "-Xms512m", "-Xmx2g", "-cp", LUCENE_CP, "LuceneEmbeddedWiki", FIXTURE, idx, str(docs), "64", "1"],
}

def host_load():
    up = subprocess.check_output(["uptime"], text=True).strip()
    ps = subprocess.check_output(["ps", "-Ao", "%cpu="], text=True)
    total_cpu = sum(float(x) for x in ps.split() if x.strip())
    return {"uptime": up, "ps_total_cpu_pct": round(total_cpu, 1)}

def dir_stats(path):
    logical = 0
    files = 0
    for root, _, fns in os.walk(path):
        for fn in fns:
            p = os.path.join(root, fn)
            try:
                logical += os.path.getsize(p)
                files += 1
            except OSError:
                pass
    du = subprocess.check_output(["du", "-sk", path], text=True).split()[0]
    segs = None
    meta = os.path.join(path, "meta.json")
    if os.path.exists(meta):
        try:
            segs = len(json.load(open(meta)).get("segments", []))
        except Exception:
            pass
    elif os.path.exists(os.path.join(path, "manifest.json")):
        try:
            segs = len(json.load(open(os.path.join(path, "manifest.json"))).get("segments", []))
        except Exception:
            pass
    return {"allocated_kib": int(du), "logical_bytes": logical, "file_count": files, "disk_segments_meta": segs}

def parse_time_l(stderr):
    out = {}
    m = re.search(r"([\d.]+)\s+real\s+([\d.]+)\s+user\s+([\d.]+)\s+sys", stderr)
    if m:
        out["wall_s"] = float(m.group(1))
        out["user_s"] = float(m.group(2))
        out["sys_s"] = float(m.group(3))
        out["cpu_total_s"] = round(out["user_s"] + out["sys_s"], 3)
    for pat, key in [
        (r"(\d+)\s+maximum resident set size", "max_rss_bytes"),
        (r"(\d+)\s+peak memory footprint", "peak_footprint_bytes"),
        (r"(\d+)\s+page reclaims", "minor_faults"),
        (r"(\d+)\s+page faults", "major_faults"),
        (r"(\d+)\s+voluntary context switches", "voluntary_switches"),
        (r"(\d+)\s+involuntary context switches", "involuntary_switches"),
    ]:
        mm = re.search(pat, stderr)
        if mm:
            out[key] = int(mm.group(1))
    return out

def main():
    passes = int(sys.argv[1]) if len(sys.argv) > 1 else 3
    manifest = json.load(open(MANIFEST))
    docs = manifest["docs"]
    head_sha = subprocess.check_output(["git", "-C", REPO, "rev-parse", "HEAD"], text=True).strip()
    core_sha = subprocess.check_output(["git", "-C", REPO, "log", "-n", "1", "--format=%H", "--", "src/core"], text=True).strip()
    order_base = ["wimble_head", "tantivy_0261", "tantivy_0270", "lucene_1052_async", "lucene_1052_sync"]
    schedule = []
    for p in range(passes):
        seq = list(reversed(order_base)) if p % 2 == 1 else list(order_base)
        for eng in seq:
            schedule.append((p + 1, eng))

    runs = []
    work_root = tempfile.mkdtemp(prefix="p1_1_runs_")
    try:
        for pass_no, eng in schedule:
            idx_dir = os.path.join(work_root, f"p{pass_no}_{eng}")
            os.makedirs(idx_dir, exist_ok=False)
            load_before = host_load()
            cmd = ["/usr/bin/time", "-l"] + ENGINES[eng](idx_dir, docs)
            t0 = time.monotonic()
            proc = subprocess.run(cmd, capture_output=True, text=True)
            wall_py = time.monotonic() - t0
            combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
            if proc.returncode != 0:
                raise RuntimeError(f"{eng} pass {pass_no} failed (rc={proc.returncode}):\n{combined[-1500:]}")
            kv = {k: int(v) for k, v in re.findall(r"\b(\w+)=(\d+)\b", combined)}
            # Independent exact count oracle verification
            if kv.get("docs") != manifest["docs"] or kv.get("title_history") != manifest["titleHits"] or kv.get("body_history") != manifest["bodyHits"]:
                raise RuntimeError(f"Oracle mismatch on {eng} pass {pass_no}: got {kv}, expected {manifest}")
            dstats = dir_stats(idx_dir)
            rusage = parse_time_l(proc.stderr or "")
            rec = {
                "pass": pass_no,
                "engine": eng,
                "host_before": load_before,
                "wall_py_s": round(wall_py, 3),
                "metrics": kv,
                "disk": dstats,
                "rusage": rusage,
            }
            runs.append(rec)
            print(f"[pass {pass_no}/{passes}] {eng:18s} feed={kv.get('feed_ms')}ms commit={kv.get('commit_done_ms')}ms search={kv.get('search_done_ms')}ms drained={kv.get('drained_ms')}ms cpu={rusage.get('cpu_total_s')}s rss={round(rusage.get('max_rss_bytes',0)/1048576,1)}MiB disk={round(dstats['logical_bytes']/1048576,1)}MiB segs={kv.get('drained_segments', kv.get('segments', dstats['disk_segments_meta']))}", flush=True)
            shutil.rmtree(idx_dir, ignore_errors=True)
            # Save incrementally after every run
            summary = {}
            for e in order_base:
                er = [r for r in runs if r["engine"] == e]
                if not er: continue
                def med(fn):
                    vals = [fn(r) for r in er if fn(r) is not None]
                    return {"median": round(statistics.median(vals), 2), "min": round(min(vals), 2), "max": round(max(vals), 2), "n": len(vals)} if vals else None
                summary[e] = {
                    "feed_ms": med(lambda r: r["metrics"].get("feed_ms")),
                    "commit_done_ms": med(lambda r: r["metrics"].get("commit_done_ms")),
                    "search_done_ms": med(lambda r: r["metrics"].get("search_done_ms")),
                    "drained_ms": med(lambda r: r["metrics"].get("drained_ms")),
                    "cpu_total_s": med(lambda r: r["rusage"].get("cpu_total_s")),
                    "max_rss_mib": med(lambda r: r["rusage"].get("max_rss_bytes", 0) / 1048576),
                    "disk_logical_mib": med(lambda r: r["disk"]["logical_bytes"] / 1048576),
                    "disk_alloc_mib": med(lambda r: r["disk"]["allocated_kib"] / 1024),
                }
            with open(OUT_JSON, "w") as f:
                json.dump({
                    "head_sha": head_sha,
                    "core_sha": core_sha,
                    "manifest": manifest,
                    "passes": passes,
                    "summary": summary,
                    "runs": runs,
                }, f, indent=2)
    finally:
        shutil.rmtree(work_root, ignore_errors=True)

if __name__ == "__main__":
    main()
