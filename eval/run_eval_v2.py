#!/usr/bin/env python3
import argparse
import ctypes
import datetime
import hashlib
import json
import math
import os
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EVAL_DIR = ROOT / "eval"
CASES_JSON = EVAL_DIR / "v2_cases.json"
CORPUS_2K = EVAL_DIR / "corpus.tsv"
FRECENCY_2K = EVAL_DIR / "frecency.tsv"
TEST_2K = EVAL_DIR / "queries_test.json"
FLOW_DIR = ROOT / ".claude/hillclimb/bloodcast-v2"
REPORT_BUILDER = Path.home() / ".claude/plugins/marketplaces/anthropic-agent-skills/skills/claude-api/shared/evals/report/build-report-lite.mjs"
EVAL_NOW_TS = "1798145000"

FILE_QUERIES = [
    {"id": "fq_01", "query": "> readme"},
    {"id": "fq_02", "query": "> 2026"},
    {"id": "fq_03", "query": "> invoice"},
    {"id": "fq_04", "query": "> downloads"},
    {"id": "fq_05", "query": "> bloodcast"},
    {"id": "fq_06", "query": "> main.blood"},
    {"id": "fq_07", "query": "> package.json"},
    {"id": "fq_08", "query": "> pdf"},
    {"id": "fq_09", "query": "> downloads invoice"},
    {"id": "fq_10", "query": "> downloads/pdf"},
    {"id": "fq_11", "query": "> doc pdf"},
    {"id": "fq_12", "query": "> bloodcast main"},
    {"id": "fq_13", "query": "> zzznomatch"},
]


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def run_cmd_line(cmd):
    try:
        return subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL).strip()
    except Exception:
        return ""


def pct(vals, p):
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, int(math.ceil(p * len(s))) - 1))
    return s[idx]


def run_quality_cases(blood_bin, cases, mode="v4", override_mode=None):
    rows = []
    errors = []
    traces = {}
    with tempfile.TemporaryDirectory(prefix="bc_eval_v2_") as td:
        for c in cases:
            cid = c["id"]
            cpath = os.path.join(td, f"{cid}.tsv")
            qpath = os.path.join(td, f"{cid}.jsonl")
            with open(cpath, "w", encoding="utf-8") as f:
                for idx, item in enumerate(c["items"]):
                    f.write(f"app\t{item}\t/items/{item}\n")
            with open(qpath, "w", encoding="utf-8") as f:
                f.write(json.dumps({"id": cid, "query": c["query"]}, ensure_ascii=False) + "\n")

            if override_mode == "oracle":
                top_names = [c["expected"]] if c["expected"] is not None else []
                top_scores = [1000] if top_names else []
                lat_us = 0.1
                status = "ok"
            elif override_mode == "null":
                top_names = []
                top_scores = []
                lat_us = 0.1
                status = "ok"
            else:
                try:
                    out = subprocess.check_output(
                        [str(blood_bin), "--corpus", cpath, "--queries", qpath, "--mode", mode, "--iters", "5"],
                        text=True,
                        stderr=subprocess.PIPE,
                    )
                    obj = json.loads(out.strip().splitlines()[0])
                    top_names = [h["name"] for h in obj.get("top", [])]
                    top_scores = [h["score"] for h in obj.get("top", [])]
                    lat_us = obj["ns"] / 1000.0
                    status = "ok"
                except Exception as exc:
                    errors.append({
                        "prompt_id": cid,
                        "rep": 0,
                        "failure_class": "exec_error",
                        "message": str(exc),
                    })
                    top_names = []
                    top_scores = []
                    lat_us = 0.0
                    status = "error"

            exp = c["expected"]
            if exp is None:
                passed = 1.0 if len(top_names) == 0 else 0.0
                mrr = passed
            else:
                rank = None
                for i, nm in enumerate(top_names):
                    if c.get("check_exact_bytes"):
                        if nm.encode("utf-8") == exp.encode("utf-8"):
                            rank = i + 1
                            break
                    elif nm == exp:
                        rank = i + 1
                        break
                passed = 1.0 if rank == 1 else 0.0
                mrr = (1.0 / rank) if rank is not None else 0.0

            row = {
                "prompt_id": cid,
                "prompt": c["query"],
                "split": c["split"],
                "tags": c["tags"],
                "rep": 0,
                "status": status,
                "model": override_mode or f"blood-{mode}",
                "grade": {
                    "pass": passed,
                    "mrr": round(mrr, 4),
                },
                "perf": {
                    "latency_us": round(lat_us, 3),
                },
            }
            rows.append(row)
            traces[cid] = [
                {
                    "role": "user",
                    "content": f"Query: `{c['query']}`\nCandidates: {json.dumps(c['items'], ensure_ascii=False)}\nExpected top-1: {json.dumps(exp, ensure_ascii=False)}",
                },
                {
                    "role": "assistant",
                    "content": f"Top results: {json.dumps(list(zip(top_names[:5], top_scores[:5])), ensure_ascii=False)}\nLatency: {lat_us:.3f} us\nVerdict: {'PASS' if passed == 1.0 else 'FAIL'} (mrr={mrr:.3f})",
                },
            ]
    return rows, errors, traces


def bench_corpus_batch(blood_bin, corpus_path, queries, iters, passes, frecency=None, mode="v4"):
    with tempfile.TemporaryDirectory(prefix="bc_scale_") as td:
        qpath = os.path.join(td, "q.jsonl")
        with open(qpath, "w", encoding="utf-8") as f:
            for i, q in enumerate(queries):
                f.write(json.dumps({"id": f"s{i:03d}", "query": q}, ensure_ascii=False) + "\n")
        cmd = [str(blood_bin), "--corpus", str(corpus_path), "--queries", qpath, "--mode", mode, "--iters", str(iters)]
        if frecency:
            cmd += ["--frecency", str(frecency), "--now", EVAL_NOW_TS]
        per_q = {q: [] for q in queries}
        hits_count = 0
        for _ in range(passes):
            out = subprocess.check_output(cmd, text=True)
            h = 0
            for line in out.strip().splitlines():
                obj = json.loads(line)
                per_q[obj["query"]].append(obj["ns"] / 1000.0)
                if obj.get("top"):
                    h += 1
            hits_count = h
        meds = {q: statistics.median(v) for q, v in per_q.items()}
        vals = list(meds.values())
        worst = sorted(((v, q) for q, v in meds.items()), reverse=True)[:5]
        return {
            "n_queries": len(queries),
            "hits": hits_count,
            "p50_us": round(pct(vals, 0.50), 2),
            "p95_us": round(pct(vals, 0.95), 2),
            "max_us": round(max(vals), 2),
            "mean_us": round(statistics.mean(vals), 2),
            "worst": [[q, round(v, 2)] for v, q in worst],
        }


def bench_file_index(blood_bin, files_cache, iters, passes):
    with tempfile.TemporaryDirectory(prefix="bc_fidx_") as td:
        qpath = os.path.join(td, "fq.jsonl")
        with open(qpath, "w", encoding="utf-8") as f:
            for item in FILE_QUERIES:
                f.write(json.dumps(item, ensure_ascii=False) + "\n")
        cmd = [str(blood_bin), "--files-cache", str(files_cache), "--queries", qpath, "--iters", str(iters)]
        per_q = {item["query"]: [] for item in FILE_QUERIES}
        top1_map = {}
        hits_count = 0
        for _ in range(passes):
            out = subprocess.check_output(cmd, text=True)
            h = 0
            for line in out.strip().splitlines():
                obj = json.loads(line)
                per_q[obj["query"]].append(obj["ns"] / 1000.0)
                if obj.get("top"):
                    h += 1
                    top1_map[obj["query"]] = obj["top"][0]["target"]
            hits_count = h
        meds = {q: statistics.median(v) for q, v in per_q.items()}
        vals = list(meds.values())
        return {
            "n_queries": len(FILE_QUERIES),
            "hits": hits_count,
            "p50_us": round(pct(vals, 0.50), 2),
            "p95_us": round(pct(vals, 0.95), 2),
            "max_us": round(max(vals), 2),
            "mean_us": round(statistics.mean(vals), 2),
            "per_query_us": {q: round(v, 2) for q, v in meds.items()},
        }


def bench_ui_startup_and_footprint(dylib_path, reps=3):
    script = """
import ctypes, json, os, re, subprocess, sys, time
dylib = sys.argv[1]
lib = ctypes.CDLL(dylib)
lib.bc_ui_init.argtypes = [ctypes.c_uint32]
lib.bc_ui_init.restype = ctypes.c_int32
lib.bc_ui_shutdown.argtypes = []
t0 = time.perf_counter()
rc = lib.bc_ui_init(0)
dt_ms = (time.perf_counter() - t0) * 1000.0
fp_out = subprocess.check_output(["footprint", "-p", str(os.getpid()), "-f", "bytes"], text=True)
fp_bytes = 0
for line in fp_out.splitlines():
    if "Footprint:" in line:
        m = re.search(r"Footprint:\\s*([0-9]+)", line)
        if m:
            fp_bytes = int(m.group(1))
            break
lib.bc_ui_shutdown()
print(json.dumps({"rc": rc, "init_ms": dt_ms, "footprint_mib": fp_bytes / (1024.0 * 1024.0)}))
"""
    init_ms = []
    fp_mib = []
    for _ in range(reps):
        out = subprocess.check_output([sys.executable, "-c", script, str(dylib_path)], text=True)
        obj = json.loads(out.strip().splitlines()[-1])
        if obj["rc"] != 0:
            raise RuntimeError(f"bc_ui_init returned {obj['rc']}")
        init_ms.append(obj["init_ms"])
        fp_mib.append(obj["footprint_mib"])
    return {
        "reps": reps,
        "init_ms_median": round(statistics.median(init_ms), 2),
        "init_ms_range": [round(min(init_ms), 2), round(max(init_ms), 2)],
        "footprint_mib_median": round(statistics.median(fp_mib), 2),
        "footprint_mib_range": [round(min(fp_mib), 2), round(max(fp_mib), 2)],
    }


def summarize_splits(rows):
    out = {}
    for sp in ("train", "val", "test", "all"):
        sub = rows if sp == "all" else [r for r in rows if r["split"] == sp]
        if not sub:
            continue
        p = sum(r["grade"]["pass"] for r in sub)
        mrr = sum(r["grade"]["mrr"] for r in sub)
        by_tag = {}
        for r in sub:
            t = r["tags"][0]
            by_tag.setdefault(t, [0, 0])
            by_tag[t][0] += int(r["grade"]["pass"])
            by_tag[t][1] += 1
        out[sp] = {
            "n": len(sub),
            "pass_hits": int(p),
            "pass_rate": round(p / len(sub), 4),
            "mrr": round(mrr / len(sub), 4),
            "by_tag": {k: f"{v[0]}/{v[1]}" for k, v in sorted(by_tag.items())},
        }
    return out


def ensure_state(cases, flow_dir):
    state_path = flow_dir / "_state.json"
    state = {
        "goal": "Raise BloodCast cross-repo quality (diacritics, macOS NFD, ordering, typo tolerance, noise filtering, 100% negative specificity), close large-corpus latency gaps vs frizbee NEON (13k/47k/69k FileIndex), and cut macOS UI startup latency and resident footprint.",
        "metrics": [
            {"id": "pass", "label": "Pass", "kind": "binary", "scale": 1, "better": "higher"},
            {"id": "mrr", "label": "MRR@8", "kind": "float", "scale": 1, "better": "higher"},
        ],
        "perf_fields": [
            {"id": "latency_us", "label": "Lat (us)", "unit": "us"},
        ],
        "train_ids": [c["id"] for c in cases if c["split"] == "train"],
        "val_ids": [c["id"] for c in cases if c["split"] == "val"],
        "test_ids": [c["id"] for c in cases if c["split"] == "test"],
        "harness_paths": ["eval/run_eval_v2.py", "eval/v2_cases.json"],
    }
    state_path.write_text(json.dumps(state, indent=2) + "\n", encoding="utf-8")


def write_variant(flow_dir, variant, rows, errors, traces, summary, change_md=None, change_patch=None):
    vdir = flow_dir / variant
    tdir = vdir / "traces"
    tdir.mkdir(parents=True, exist_ok=True)
    with open(vdir / "results.jsonl", "w", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    with open(vdir / "errors.jsonl", "w", encoding="utf-8") as f:
        for e in errors:
            f.write(json.dumps(e, ensure_ascii=False) + "\n")
    for cid, tr in traces.items():
        with open(tdir / f"{cid}_rep0.json", "w", encoding="utf-8") as f:
            json.dump(tr, f, indent=2, ensure_ascii=False)
    with open(vdir / "summary.json", "w", encoding="utf-8") as f:
        json.dump(summary, f, indent=2, ensure_ascii=False)
    if change_md is not None:
        (vdir / "change.md").write_text(change_md, encoding="utf-8")
    if change_patch is not None:
        (vdir / "change.patch").write_text(change_patch, encoding="utf-8")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--variant", default="baseline")
    ap.add_argument("--blood", default=str(ROOT / "blood/bloodcast"))
    ap.add_argument("--dylib", default=str(ROOT / "blood/libbloodcast_ui.dylib"))
    ap.add_argument("--flow-dir", default=str(FLOW_DIR))
    ap.add_argument("--scale-dir", default="")
    ap.add_argument("--files-cache", default=os.path.expanduser("~/.local/state/bloodcast/files.bin"))
    ap.add_argument("--passes", type=int, default=3)
    ap.add_argument("--sanity", action="store_true")
    ap.add_argument("--skip-ui", action="store_true")
    ap.add_argument("--change-line", default="")
    ap.add_argument("--no-report", action="store_true")
    args = ap.parse_args()

    cases = json.loads(CASES_JSON.read_text(encoding="utf-8"))
    flow_dir = Path(args.flow_dir)
    flow_dir.mkdir(parents=True, exist_ok=True)
    ensure_state(cases, flow_dir)

    if args.sanity:
        sdir = flow_dir / "_sanity"
        sdir.mkdir(parents=True, exist_ok=True)
        o_rows, o_err, _ = run_quality_cases(args.blood, cases, override_mode="oracle")
        n_rows, n_err, _ = run_quality_cases(args.blood, cases, override_mode="null")
        sanity = {
            "oracle": summarize_splits(o_rows),
            "null_baseline": summarize_splits(n_rows),
            "oracle_errors": len(o_err),
            "null_errors": len(n_err),
        }
        (sdir / "sanity.json").write_text(json.dumps(sanity, indent=2) + "\n", encoding="utf-8")
        print(json.dumps(sanity, indent=2))
        return

    uptime_before = run_cmd_line(["uptime"])
    rows, errors, traces = run_quality_cases(args.blood, cases, mode="v4")
    if errors:
        raise RuntimeError(f"Eval errors encountered: {errors}")

    splits = summarize_splits(rows)
    scale = {}

    q2k = [c["query"] for c in json.loads(TEST_2K.read_text(encoding="utf-8"))]
    scale["launcher_2k"] = bench_corpus_batch(args.blood, CORPUS_2K, q2k, iters=30, passes=args.passes, frecency=FRECENCY_2K)

    if args.scale_dir:
        sdir = Path(args.scale_dir)
        ue4_c = sdir / "ue4_13k.tsv"
        ue4_q = sdir / "ue4_queries.txt"
        if ue4_c.exists() and ue4_q.exists():
            qs = [l.strip() for l in ue4_q.read_text().splitlines() if l.strip()]
            scale["ue4_13k"] = bench_corpus_batch(args.blood, ue4_c, qs, iters=15, passes=args.passes)
        st_c = sdir / "steam_47k.tsv"
        st_q = sdir / "steam_queries.txt"
        if st_c.exists() and st_q.exists():
            qs = [l.strip() for l in st_q.read_text().splitlines() if l.strip()]
            scale["steam_47k"] = bench_corpus_batch(args.blood, st_c, qs, iters=10, passes=args.passes)

    if args.files_cache and os.path.exists(args.files_cache):
        scale["file_index_69k"] = bench_file_index(args.blood, args.files_cache, iters=15, passes=args.passes)

    ui_bench = None
    if not args.skip_ui and os.path.exists(args.dylib):
        ui_bench = bench_ui_startup_and_footprint(args.dylib, reps=3)

    uptime_after = run_cmd_line(["uptime"])
    summary = {
        "variant": args.variant,
        "model": f"blood-v4@{run_cmd_line(['git', '-C', str(ROOT), 'rev-parse', '--short', 'HEAD'])}",
        "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "uptime_before": uptime_before,
        "uptime_after": uptime_after,
        "binary_kib": round(os.path.getsize(args.blood) / 1024.0, 1),
        "cases_sha256": sha256_file(CASES_JSON),
        "errors": len(errors),
        "quality": splits,
        "scale": scale,
        "ui_startup": ui_bench,
    }

    change_md = f"# {args.change_line}\n" if args.change_line else None
    write_variant(flow_dir, args.variant, rows, errors, traces, summary, change_md=change_md)

    if not args.no_report and REPORT_BUILDER.exists():
        subprocess.run(["node", str(REPORT_BUILDER), str(flow_dir)], check=True)

    print(json.dumps({
        "variant": args.variant,
        "train": splits["train"],
        "val": splits["val"],
        "test": splits["test"],
        "scale": {k: {m: v[m] for m in ("p50_us", "p95_us", "max_us", "hits")} for k, v in scale.items()},
        "ui_startup": ui_bench,
        "binary_kib": summary["binary_kib"],
    }, indent=2))


if __name__ == "__main__":
    main()
