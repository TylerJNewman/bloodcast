#!/usr/bin/env python3
import argparse
import hashlib
import json
import math
import os
import platform
import re
import shutil
import statistics
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EVAL_DIR = ROOT / "eval"
CORPUS = EVAL_DIR / "corpus.tsv"
FRECENCY = EVAL_DIR / "frecency.tsv"
TRAIN_JSON = EVAL_DIR / "queries_train.json"
VAL_JSON = EVAL_DIR / "queries_val.json"
TEST_JSON = EVAL_DIR / "queries_test.json"
HILLCLIMB_DIR = ROOT / ".claude/hillclimb/bloodcast"
EVAL_NOW_TS = "1798145000"
ARM_NAME_RE = re.compile(r"^[A-Za-z0-9_-]+$")


def write_queries_jsonl(cases, path):
    with open(path, "w", encoding="utf-8") as f:
        for c in cases:
            f.write(json.dumps({"id": c["id"], "query": c["query"]}, ensure_ascii=False) + "\n")


def split_lf_lines(text):
    lines = []
    for raw in text.split("\n"):
        if raw.endswith("\r"):
            raw = raw[:-1]
        if raw:
            lines.append(raw)
    return lines


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def validate_splits(train, val, test):
    seen_ids = {}
    seen_queries = {}
    for split_name, cases in (("train", train), ("val", val), ("test", test)):
        for c in cases:
            qid = c["id"]
            if qid in seen_ids:
                raise RuntimeError(f"Duplicate query id {qid!r} in {split_name} and {seen_ids[qid]}")
            seen_ids[qid] = split_name
            norm = " ".join(c["query"].lower().split())
            if norm in seen_queries:
                raise RuntimeError(f"Duplicate normalized query {norm!r} in {split_name} and {seen_queries[norm]}")
            seen_queries[norm] = split_name


def run_batch(cmd_prefix, q_jsonl, cases, iters):
    cmd = list(cmd_prefix) + [
        "--corpus", str(CORPUS),
        "--frecency", str(FRECENCY),
        "--now", EVAL_NOW_TS,
        "--queries", str(q_jsonl),
        "--iters", str(iters),
    ]
    out = subprocess.check_output(cmd, text=True)
    expected_queries = {c["id"]: c["query"] for c in cases}
    rows = {}
    for line in split_lf_lines(out):
        obj = json.loads(line)
        qid = obj.get("id")
        if not isinstance(qid, str) or qid not in expected_queries:
            raise RuntimeError(f"Unexpected query id returned: {qid!r}")
        if obj.get("query") != expected_queries[qid]:
            raise RuntimeError(f"Echoed query mismatch for {qid}: {obj.get('query')!r} != {expected_queries[qid]!r}")
        ns = obj.get("ns")
        if type(ns) is not int or ns < 0:
            raise RuntimeError(f"Invalid timing value for {qid}: {ns!r}")
        top = obj.get("top")
        if not isinstance(top, list) or len(top) > 8:
            raise RuntimeError(f"Invalid top result list for {qid}: len={len(top) if isinstance(top, list) else type(top)}")
        for hit in top:
            if (
                not isinstance(hit, dict)
                or not isinstance(hit.get("id"), str)
                or not isinstance(hit.get("name"), str)
                or type(hit.get("score")) is not int
            ):
                raise RuntimeError(f"Malformed hit in {qid}: {hit!r}")
        if qid in rows:
            raise RuntimeError(f"Duplicate query id returned: {qid!r}")
        rows[qid] = obj
    if len(rows) != len(expected_queries):
        raise RuntimeError(f"Incomplete batch results: got {len(rows)}, expected {len(expected_queries)}")
    return rows


def measure_fresh_process_and_rss(cmd_prefix, query="chrome", reps=7):
    times_ms = []
    rss_bytes = []
    cmd = list(cmd_prefix) + [
        "--corpus", str(CORPUS),
        "--frecency", str(FRECENCY),
        "--now", EVAL_NOW_TS,
        "--query", query,
    ]
    for _ in range(reps):
        t0 = time.perf_counter()
        p = subprocess.run(["/usr/bin/time", "-l"] + cmd, capture_output=True, text=True, check=True)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        times_ms.append(dt_ms)
        matches = [ln for ln in split_lf_lines(p.stderr) if "maximum resident set size" in ln]
        if len(matches) != 1:
            raise RuntimeError(f"Expected 1 RSS line from /usr/bin/time -l, got {len(matches)}:\n{p.stderr}")
        parsed = int(matches[0].strip().split()[0])
        if parsed <= 0:
            raise RuntimeError(f"Non-positive RSS value parsed: {parsed}")
        rss_bytes.append(parsed)
    return (
        statistics.median(times_ms),
        statistics.median(rss_bytes) / (1024 * 1024),
    )


def score_split(cases, rows_by_pass):
    pos_total = 0
    top1_hits = 0
    top3_hits = 0
    mrr_sum = 0.0
    neg_total = 0
    neg_hits = 0
    lat_us = []
    scored_rows = []

    for c in cases:
        qid = c["id"]
        exp = c["expected"]
        ns_samples = [r[qid]["ns"] for r in rows_by_pass]
        med_ns = statistics.median(ns_samples)
        med_us = med_ns / 1000.0
        lat_us.append(med_us)

        top_first = [(t["id"], t["name"], t["score"]) for t in rows_by_pass[0][qid]["top"][:8]]
        for pass_idx, r in enumerate(rows_by_pass[1:], start=1):
            top_cur = [(t["id"], t["name"], t["score"]) for t in r[qid]["top"][:8]]
            if top_cur != top_first:
                raise RuntimeError(f"Non-deterministic ranking for {qid} on pass {pass_idx}: {top_cur} != {top_first}")
        names = [name for _, name, _ in top_first[:8]]

        if exp is None:
            neg_total += 1
            ok = len(names) == 0
            if ok:
                neg_hits += 1
            grade = {"neg_ok": 1.0 if ok else 0.0}
        else:
            pos_total += 1
            rank = None
            for i, n in enumerate(names):
                if n == exp:
                    rank = i + 1
                    break
            t1 = 1.0 if rank == 1 else 0.0
            t3 = 1.0 if (rank is not None and rank <= 3) else 0.0
            rr = (1.0 / rank) if rank is not None else 0.0
            top1_hits += int(t1)
            top3_hits += int(t3)
            mrr_sum += rr
            grade = {"top1": t1, "top3": t3, "mrr": rr}

        scored_rows.append({
            "prompt_id": qid,
            "prompt": c["query"],
            "tags": [c["tag"]],
            "expected": exp,
            "got_top3": names[:3],
            "status": "ok",
            "grade": grade,
            "latency_us": round(med_us, 3),
            "pass_ns": ns_samples,
        })

    lat_sorted = sorted(lat_us)

    def pct(p):
        idx = min(len(lat_sorted) - 1, max(0, int(math.ceil(p * len(lat_sorted))) - 1))
        return lat_sorted[idx]

    return {
        "pos_n": pos_total,
        "neg_n": neg_total,
        "top1_hits": top1_hits,
        "top3_hits": top3_hits,
        "neg_hits": neg_hits,
        "top1_acc": round(top1_hits / max(1, pos_total), 4),
        "top3_recall": round(top3_hits / max(1, pos_total), 4),
        "mrr_at_8": round(mrr_sum / max(1, pos_total), 4),
        "neg_specificity": round(neg_hits / max(1, neg_total), 4),
        "p50_us": round(pct(0.50), 2),
        "p95_us": round(pct(0.95), 2),
        "p99_us": round(pct(0.99), 2),
        "mean_us": round(statistics.mean(lat_us), 2),
    }, scored_rows


def run_cmd_line(cmd):
    try:
        return subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL).strip()
    except Exception:
        return ""


def collect_env_metadata(passes, iters, include_test):
    blood_bin = os.environ.get("BLOOD_BIN") or shutil.which("blood") or str(Path.home() / ".blood/bin/blood")
    cpu = run_cmd_line(["sysctl", "-n", "machdep.cpu.brand_string"]) or platform.processor()
    os_ver = run_cmd_line(["sw_vers", "-productVersion"]) or platform.platform()
    os_build = run_cmd_line(["sw_vers", "-buildVersion"])
    dirty = bool(run_cmd_line(["git", "-C", str(ROOT), "status", "--porcelain"]))
    return {
        "cpu": cpu,
        "ncpu": os.cpu_count(),
        "os": f"{platform.system()} {os_ver}".strip(),
        "os_build": os_build,
        "blood_version": run_cmd_line([blood_bin, "--version"]) if os.path.exists(blood_bin) else "",
        "rustc_version": run_cmd_line(["rustc", "--version"]),
        "git_rev": run_cmd_line(["git", "-C", str(ROOT), "rev-parse", "HEAD"]),
        "git_dirty": dirty,
        "corpus_sha256": sha256_file(CORPUS),
        "frecency_sha256": sha256_file(FRECENCY),
        "train_sha256": sha256_file(TRAIN_JSON),
        "val_sha256": sha256_file(VAL_JSON),
        "test_sha256": sha256_file(TEST_JSON) if include_test else "",
        "passes": passes,
        "iters": iters,
        "include_test": include_test,
    }


def validate_arm_name(name):
    if not ARM_NAME_RE.fullmatch(name):
        raise SystemExit(f"Invalid arm name {name!r}: must match ^[A-Za-z0-9_-]+$")
    out_dir = (HILLCLIMB_DIR / name).resolve()
    base_dir = HILLCLIMB_DIR.resolve()
    if out_dir.parent != base_dir:
        raise SystemExit(f"Unsafe arm output path for {name!r}")
    return out_dir


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--passes", type=int, default=5)
    ap.add_argument("--iters", type=int, default=200)
    ap.add_argument("--include-test", action="store_true")
    ap.add_argument("--arm", action="append", required=True)
    args = ap.parse_args()

    if args.passes <= 0:
        raise SystemExit("--passes must be positive")
    if args.iters <= 0:
        raise SystemExit("--iters must be positive")

    train = json.loads(TRAIN_JSON.read_text())
    val = json.loads(VAL_JSON.read_text())
    test = json.loads(TEST_JSON.read_text()) if args.include_test else []
    validate_splits(train, val, json.loads(TEST_JSON.read_text()))
    all_cases = train + val + test

    arms = []
    seen_names = set()
    for spec in args.arm:
        if "=" not in spec:
            raise SystemExit(f"Invalid --arm {spec!r}: expected name=binary[::arg...]")
        name, rest = spec.split("=", 1)
        if name in seen_names:
            raise SystemExit(f"Duplicate arm name: {name!r}")
        seen_names.add(name)
        vdir = validate_arm_name(name)
        cmd = rest.split("::")
        arms.append((name, cmd, vdir))

    with tempfile.TemporaryDirectory() as td:
        q_jsonl = Path(td) / "all_queries.jsonl"
        write_queries_jsonl(all_cases, q_jsonl)

        results = {name: [] for name, _, _ in arms}
        for p in range(args.passes):
            order = arms if (p % 2 == 0) else list(reversed(arms))
            for name, cmd, _ in order:
                results[name].append(run_batch(cmd, q_jsonl, all_cases, args.iters))

    if args.include_test:
        print(f"\n{'Variant':<18} | {'Bin KiB':>7} | {'RSS MiB':>7} | {'Fresh ms':>8} | {'Val p50':>8} | {'Test p50':>8} | {'Test p95':>8} | {'Val Top1':>11} | {'Test Top1':>11} | {'T MRR@8':>7} | {'T Spec':>9}")
        print("-" * 138)
    else:
        print(f"\n{'Variant':<18} | {'Bin KiB':>7} | {'RSS MiB':>7} | {'Fresh ms':>8} | {'Tr p50':>8} | {'Val p50':>8} | {'Val p95':>8} | {'Tr Top1':>11} | {'Val Top1':>11} | {'V MRR@8':>7} | {'V Spec':>9}")
        print("-" * 138)

    env_meta = collect_env_metadata(args.passes, args.iters, args.include_test)
    for name, cmd, vdir in arms:
        bin_kib = round(os.path.getsize(cmd[0]) / 1024.0, 1)
        fresh_ms, rss_mib = measure_fresh_process_and_rss(cmd)
        tr_sum, tr_rows = score_split(train, results[name])
        va_sum, va_rows = score_split(val, results[name])
        te_sum, te_rows = score_split(test, results[name]) if args.include_test else (None, [])

        vdir.mkdir(parents=True, exist_ok=True)
        with open(vdir / "results.jsonl", "w", encoding="utf-8") as f:
            for split_name, rows in (("train", tr_rows), ("val", va_rows), ("test", te_rows)):
                for r in rows:
                    r["split"] = split_name
                    f.write(json.dumps(r) + "\n")
        summary = {
            "variant": name,
            "cmd": cmd,
            "binary_sha256": sha256_file(cmd[0]),
            "metadata": env_meta,
            "binary_kib": bin_kib,
            "peak_rss_mib": round(rss_mib, 2),
            "fresh_process_ms": round(fresh_ms, 2),
            "train": tr_sum,
            "val": va_sum,
        }
        if te_sum is not None:
            summary["test"] = te_sum
        (vdir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")

        if te_sum is not None:
            print(
                f"{name:<18} | {bin_kib:>7.1f} | {rss_mib:>7.2f} | {fresh_ms:>8.2f} | "
                f"{va_sum['p50_us']:>6.1f}us | {te_sum['p50_us']:>6.1f}us | {te_sum['p95_us']:>6.1f}us | "
                f"{va_sum['top1_hits']:>2}/{va_sum['pos_n']:<2} {va_sum['top1_acc']*100:>5.1f}% | "
                f"{te_sum['top1_hits']:>2}/{te_sum['pos_n']:<2} {te_sum['top1_acc']*100:>5.1f}% | "
                f"{te_sum['mrr_at_8']:>7.3f} | {te_sum['neg_hits']:>2}/{te_sum['neg_n']:<2} {te_sum['neg_specificity']*100:>3.0f}%"
            )
        else:
            print(
                f"{name:<18} | {bin_kib:>7.1f} | {rss_mib:>7.2f} | {fresh_ms:>8.2f} | "
                f"{tr_sum['p50_us']:>6.1f}us | {va_sum['p50_us']:>6.1f}us | {va_sum['p95_us']:>6.1f}us | "
                f"{tr_sum['top1_hits']:>2}/{tr_sum['pos_n']:<2} {tr_sum['top1_acc']*100:>5.1f}% | "
                f"{va_sum['top1_hits']:>2}/{va_sum['pos_n']:<2} {va_sum['top1_acc']*100:>5.1f}% | "
                f"{va_sum['mrr_at_8']:>7.3f} | {va_sum['neg_hits']:>2}/{va_sum['neg_n']:<2} {va_sum['neg_specificity']*100:>3.0f}%"
            )


if __name__ == "__main__":
    main()
