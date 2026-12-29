#!/usr/bin/env python3
"""
P1-2 & P1-3 Pure Core Benchmark Orchestrator (Wimble HEAD vs Tantivy 0.27.0 vs Lucene 10.5.2).
Runs interleaved ingest matrix (1t/64m, 4t/64m, 4t/256m) + 27-query pure-core search suite
+ independent oracle validation against /tmp/p1_core_articles/oracle.json.
"""
import glob
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import time

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))
import bench_common as bc

REPO = bc.REPO_ROOT
FIXTURE_DIR = os.environ.get("WIMBLE_P1_FIXTURE_DIR", "/tmp/p1_core_articles")
ARTICLES_BIN = os.path.join(FIXTURE_DIR, "articles.bin")
ORACLE_PATH = os.path.join(FIXTURE_DIR, "oracle.json")
OUT_JSON = bc.default_out("p1_2_3_results.json")

dir_bytes = bc.dir_bytes
parse_time_l = bc.parse_time_l

WIMBLE_BIN = os.path.join(FIXTURE_DIR, "wimble_p1_bench")
TANTIVY_BIN = os.path.join(REPO, "benchmarks/p1_core/tantivy_p1/target/release/tantivy-p1-bench")
ES_HOME = os.environ.get("WIMBLE_ES_HOME", os.path.join(REPO, ".work/comparison/elasticsearch-9.5.6"))
JAVA_BIN = os.path.join(ES_HOME, "jdk.app/Contents/Home/bin/java")
ES_LIB = os.path.join(ES_HOME, "lib")
LUCENE_CLASSES = os.path.join(FIXTURE_DIR, "lucene-classes")
LUCENE_CP = ":".join([LUCENE_CLASSES] + sorted(glob.glob(os.path.join(ES_LIB, "lucene-*.jar"))))

DOC_COUNT = 127274


def dir_bytes(path):
    total = 0
    for root, _, files in os.walk(path):
        for f in files:
            p = os.path.join(root, f)
            try:
                total += os.path.getsize(p)
            except OSError:
                pass
    return total


def parse_time_l(stderr_text):
    user_s = sys_s = real_s = 0.0
    max_rss_bytes = 0
    m = re.search(r"([0-9.]+)\s+real\s+([0-9.]+)\s+user\s+([0-9.]+)\s+sys", stderr_text)
    if m:
        real_s, user_s, sys_s = float(m.group(1)), float(m.group(2)), float(m.group(3))
    m_rss = re.search(r"(\d+)\s+maximum resident set size", stderr_text)
    if m_rss:
        max_rss_bytes = int(m_rss.group(1))
    return {
        "real_s": real_s,
        "user_s": user_s,
        "sys_s": sys_s,
        "cpu_s": round(user_s + sys_s, 3),
        "rss_mib": round(max_rss_bytes / (1024 * 1024), 2),
    }


def extract_json_line(text):
    for line in reversed(text.splitlines()):
        line = line.strip()
        if line.startswith("{") and line.endswith("}"):
            return json.loads(line)
    raise RuntimeError(f"No JSON output line found. Tail:\n{text[-1000:]}")


def run_engine(engine, workers, ram_mb, iters, force_merge=0, heap_mb=2048):
    idx_dir = os.path.join(FIXTURE_DIR, f"idx_{engine}_{workers}t_{ram_mb}m_fm{force_merge}")
    shutil.rmtree(idx_dir, ignore_errors=True)
    os.makedirs(idx_dir, exist_ok=True)

    if engine == "wimble_head":
        cmd = [WIMBLE_BIN, ARTICLES_BIN, idx_dir, str(DOC_COUNT), str(workers), str(ram_mb), str(iters)]
    elif engine == "tantivy_0_27":
        cmd = [TANTIVY_BIN, ARTICLES_BIN, idx_dir, str(DOC_COUNT), str(workers), str(ram_mb), str(iters)]
    elif engine.startswith("lucene_10_5"):
        cmd = [
            JAVA_BIN,
            f"-Xms{heap_mb}m",
            f"-Xmx{heap_mb}m",
            "--add-modules",
            "jdk.incubator.vector",
            "-cp",
            LUCENE_CP,
            "LuceneP1Bench",
            ARTICLES_BIN,
            idx_dir,
            str(DOC_COUNT),
            str(workers),
            str(ram_mb),
            str(iters),
            str(force_merge),
        ]
    else:
        raise ValueError(engine)

    t0 = time.monotonic()
    proc = subprocess.run(["/usr/bin/time", "-l"] + cmd, capture_output=True, text=True)
    wall_s = round(time.monotonic() - t0, 3)

    if proc.returncode != 0:
        shutil.rmtree(idx_dir, ignore_errors=True)
        raise RuntimeError(
            f"Engine {engine} failed (rc={proc.returncode}):\nSTDOUT:\n{proc.stdout[-1500:]}\nSTDERR:\n{proc.stderr[-1500:]}"
        )

    # Measure disk size BEFORE deleting
    disk_bytes = dir_bytes(idx_dir)
    shutil.rmtree(idx_dir, ignore_errors=True)

    # Wimble prints JSON to stderr (std.debug.print); Tantivy & Lucene print JSON to stdout.
    combined = proc.stdout + "\n" + proc.stderr
    payload = extract_json_line(combined)
    rusage = parse_time_l(proc.stderr)
    payload["rusage"] = rusage
    payload["wall_s"] = wall_s
    payload["disk_bytes"] = disk_bytes
    payload["disk_mib"] = round(disk_bytes / (1024 * 1024), 2)
    return payload


def validate_search_payload(payload, oracle):
    errors = []
    q = payload.get("queries", {})
    counts = oracle["counts"]
    terms = counts["term"]

    exact_map = {
        "term_low_quantum": terms["quantum"],
        "term_low_anarchism": terms["anarchism"],
        "term_low_cryptography": terms["cryptography"],
        "term_med_science": terms["science"],
        "term_med_university": terms["university"],
        "term_high_history_exact": terms["history"],
        "and_united_states": counts["and_united_states"],
        "and_world_war_century": counts["and_world_war_century"],
        "and_us_mil_hist": counts["and_us_mil_hist"],
        "or_quantum_physics_exact": counts["or_quantum_physics"],
        "or_4term_exact": counts["or_sci_hist_phil_econ"],
        "and_not_us_football": counts["and_not_us_football"],
        "phrase0_united_states": counts["phrase0_united_states"],
        "phrase0_world_war": counts["phrase0_world_war"],
        "phrase0_history_of": counts["phrase0_history_of"],
        "prefix_scien": counts["prefix_scien"],
        "range_and_term": counts["history_and_tb_ge_20000"],
        "sort_tb_desc": terms["history"],
        "fetch_top10_source": terms["history"],
    }

    for k, expected in exact_map.items():
        if k not in q:
            errors.append(f"missing query {k}")
            continue
        actual = q[k]["total_hits"]
        if actual != expected:
            errors.append(f"{k}: total_hits={actual} != oracle {expected}")

    # Verify WAND / TopK top1 matches exact top1 (or positive score & hits == top_k)
    for wk, ek, exp_k in [
        ("term_high_history_wand", "term_high_history_exact", 10),
        ("term_high_history_top100", "term_high_history_exact", 100),
        ("term_high_history_top1000", "term_high_history_exact", 1000),
        ("or_4term_wand", "or_4term_exact", 10),
    ]:
        if wk in q and ek in q:
            if q[wk]["hits"] != exp_k:
                errors.append(f"{wk}: hits={q[wk]['hits']} != {exp_k}")
            if q[wk]["top1_doc_id"] != q[ek]["top1_doc_id"]:
                errors.append(f"{wk}: top1_doc_id={q[wk]['top1_doc_id']} != exact {q[ek]['top1_doc_id']}")

    # Verify sort_tb_desc exact top-10 doc_ids
    exp_top10 = [r["doc_id"] for r in oracle["history_sort_tb_desc_top10"]]
    if "sort_tb_desc" in q:
        got_top10 = q["sort_tb_desc"].get("top10_ids", [])
        if got_top10 != exp_top10:
            errors.append(f"sort_tb_desc top10_ids={got_top10} != oracle {exp_top10}")

    # Verify fetch_top10_source read actual stored bytes
    if "fetch_top10_source" in q and q["fetch_top10_source"].get("extra", 0) <= 0:
        errors.append("fetch_top10_source read 0 source bytes")

    # Verify stats aggregation
    st_oracle = oracle["stats_history_tb"]
    if "agg_stats_history" in q:
        agg = q["agg_stats_history"].get("agg", {})
        for f in ("count", "sum", "min", "max"):
            if agg.get(f) != st_oracle[f]:
                errors.append(f"agg_stats_history.{f}={agg.get(f)} != oracle {st_oracle[f]}")

    # Verify histogram aggregation
    if "agg_hist_history" in q:
        agg = q["agg_hist_history"].get("agg", {})
        exp_buckets = len(st_oracle["hist_10k"])
        if agg.get("count") != st_oracle["count"]:
            errors.append(f"agg_hist_history.count={agg.get('count')} != oracle {st_oracle['count']}")
        if agg.get("buckets") != exp_buckets:
            errors.append(f"agg_hist_history.buckets={agg.get('buckets')} != oracle {exp_buckets}")

    # Verify phrase slop=2 >= forward-only oracle count
    if "phrase2_united_states" in q:
        if q["phrase2_united_states"]["total_hits"] < counts["phrase2_united_states_fwd"]:
            errors.append(
                f"phrase2_united_states={q['phrase2_united_states']['total_hits']} < fwd_oracle {counts['phrase2_united_states_fwd']}"
            )

    # Verify dynamic update
    du = payload.get("dynamic_update", {})
    if du.get("docs_after") != DOC_COUNT - 1000 + 500:
        errors.append(f"dynamic_update.docs_after={du.get('docs_after')} != {DOC_COUNT - 500}")

    return errors


def main():
    global DOC_COUNT
    with open(ORACLE_PATH) as f:
        oracle = json.load(f)
    if "docs" in oracle:
        DOC_COUNT = int(oracle["docs"])

    results = {
        "meta": {
            "docs": DOC_COUNT,
            "total_body_bytes": oracle["total_body_bytes"],
            "total_tokens": oracle["total_tokens"],
            "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        },
        "ingest_matrix": [],
        "search_runs": [],
    }

    # --- Phase 1: P1-2 Ingest Matrix (iters=0, interleaved forward & reverse) ---
    ingest_configs = [
        ("1t_64m", 1, 64),
        ("4t_64m", 4, 64),
        ("4t_256m", 4, 256),
    ]
    engines = ["wimble_head", "tantivy_0_27", "lucene_10_5"]

    for cfg_name, workers, ram_mb in ingest_configs:
        for pass_idx, order in enumerate([engines, list(reversed(engines))], start=1):
            for eng in order:
                print(f"[P1-2] {cfg_name} pass={pass_idx} engine={eng} ...", flush=True)
                res = run_engine(eng, workers, ram_mb, iters=0, force_merge=0)
                res["config"] = cfg_name
                res["pass"] = pass_idx
                results["ingest_matrix"].append(res)
                print(
                    f"  -> drained={res['drained_ms']}ms feed={res['feed_ms']}ms "
                    f"cpu={res['rusage']['cpu_s']}s rss={res['rusage']['rss_mib']}MiB "
                    f"disk={res['disk_mib']}MiB segs={res['segs_initial']}",
                    flush=True,
                )

    # --- Phase 2: P1-3 Pure-Core 27-Query Search + Dynamic Update (iters=100, 2 interleaved passes) ---
    search_specs = [
        ("wimble_head", "wimble_head", 0),
        ("tantivy_0_27", "tantivy_0_27", 0),
        ("lucene_10_5_multi", "lucene_10_5", 0),
        ("lucene_10_5_1seg", "lucene_10_5", 1),
    ]
    for pass_idx, order in enumerate([search_specs, list(reversed(search_specs))], start=1):
        for label, eng, fm in order:
            print(f"[P1-3] search pass={pass_idx} label={label} (iters=100) ...", flush=True)
            res = run_engine(eng, workers=4, ram_mb=256, iters=100, force_merge=fm)
            res["label"] = label
            res["pass"] = pass_idx
            errs = validate_search_payload(res, oracle)
            res["oracle_errors"] = errs
            results["search_runs"].append(res)
            du = res.get("dynamic_update", {})
            print(
                f"  -> segs={res.get('segs_final')} oracle_errors={len(errs)} "
                f"dyn_update={du.get('elapsed_ms')}ms (docs_after={du.get('docs_after')}) "
                f"rss={res['rusage']['rss_mib']}MiB",
                flush=True,
            )
            if errs:
                for e in errs:
                    print(f"     ORACLE ERROR: {e}", flush=True)

    os.makedirs(os.path.dirname(OUT_JSON), exist_ok=True)
    with open(OUT_JSON, "w") as f:
        json.dump(results, f, indent=2)
    print(f"\nSaved complete raw results to {OUT_JSON}", flush=True)

    # Print quick summary table
    print("\n=== P1-2 INGEST SUMMARY (median of 2 passes) ===")
    for cfg_name, _, _ in ingest_configs:
        for eng in engines:
            rows = [r for r in results["ingest_matrix"] if r["config"] == cfg_name and r["engine"] == eng]
            if not rows:
                continue
            med_ms = statistics.median([r["drained_ms"] for r in rows])
            med_cpu = statistics.median([r["rusage"]["cpu_s"] for r in rows])
            med_rss = statistics.median([r["rusage"]["rss_mib"] for r in rows])
            med_disk = statistics.median([r["disk_mib"] for r in rows])
            segs = rows[0]["segs_initial"]
            print(f"  {cfg_name:8s} {eng:14s}: drained={med_ms:7.0f}ms cpu={med_cpu:6.2f}s rss={med_rss:6.1f}MiB disk={med_disk:6.1f}MiB segs={segs}")

    print("\n=== P1-3 SEARCH SUMMARY (p50_us median of 2 passes) ===")
    all_qnames = list(results["search_runs"][0]["queries"].keys())
    labels = [s[0] for s in search_specs]
    header = f"{'query':28s} " + " ".join(f"{lb:>16s}" for lb in labels)
    print(header)
    for qn in all_qnames:
        vals = []
        for lb in labels:
            rows = [r for r in results["search_runs"] if r["label"] == lb]
            p50 = statistics.median([r["queries"][qn]["p50_us"] for r in rows])
            vals.append(f"{p50:14.1f}us")
        print(f"{qn:28s} " + " ".join(f"{v:>16s}" for v in vals))


if __name__ == "__main__":
    main()
