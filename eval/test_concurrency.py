#!/usr/bin/env python3
import concurrent.futures
import json
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BIN = ROOT / "blood/bloodcast"
RUST_BIN = ROOT / "rust-baseline/target/release/rust-baseline"


def record_one(frec_path, item_id, ts):
    subprocess.run(
        [str(BIN), "--record", item_id, "--frecency", str(frec_path), "--now", str(ts)],
        check=True,
        capture_output=True,
        text=True,
    )


def main():
    with tempfile.TemporaryDirectory() as td:
        td_path = Path(td)
        frec = td_path / "frecency.tsv"
        jobs = []
        for i in range(16):
            jobs.append(("app:/Applications/Ghostty.app", 1798145000 + i))
        for i in range(8):
            jobs.append((f"app:/Applications/App{i}.app", 1798145100 + i))

        with concurrent.futures.ThreadPoolExecutor(max_workers=12) as ex:
            futs = [ex.submit(record_one, frec, item_id, ts) for item_id, ts in jobs]
            for f in futs:
                f.result()

        rows = {}
        for line in frec.read_text(encoding="utf-8").splitlines():
            parts = line.split("\t")
            assert len(parts) == 3, f"Bad row: {line!r}"
            rows[parts[0]] = (int(parts[1]), int(parts[2]))

        assert rows.get("app:/Applications/Ghostty.app") == (16, 1798145015), f"Unexpected Ghostty row: {rows}"
        for i in range(8):
            key = f"app:/Applications/App{i}.app"
            assert rows.get(key) == (1, 1798145100 + i), f"Lost concurrent app {key}: {rows}"

        leftover_tmps = list(td_path.glob("*.tmp.*"))
        assert not leftover_tmps, f"Leftover temp files: {leftover_tmps}"

        corrupt_cases = [
            ("missing_cols.tsv", b"not-a-valid-row\n"),
            ("dup_desc.tsv", b"app:/Applications/Ghostty.app\t100\t1\napp:/Applications/Ghostty.app\t1\t1\n"),
            ("dup_asc.tsv", b"app:/Applications/Ghostty.app\t1\t1\napp:/Applications/Ghostty.app\t100\t1\n"),
            ("ctrl_soh.tsv", b"app:/x\x01y\t1\t1\n"),
            ("ctrl_nul.tsv", b"app:/x\x00y\t1\t1\n"),
            ("valid_then_bad.tsv", b"app:/Applications/Ghostty.app\t1\t1\ncorrupt\n"),
        ]
        for fname, raw_bytes in corrupt_cases:
            p = td_path / fname
            p.write_bytes(raw_bytes)
            proc = subprocess.run(
                [str(BIN), "--record", "app:/Applications/Ghostty.app", "--frecency", str(p), "--now", "1798145200"],
                capture_output=True,
            )
            assert proc.returncode != 0, f"Expected --record to fail on {fname}"
            assert p.read_bytes() == raw_bytes, f"{fname} was overwritten!"
            for b in ([BIN] + ([RUST_BIN] if RUST_BIN.exists() else [])):
                qproc = subprocess.run(
                    [str(b), "--corpus", str(ROOT / "eval/corpus.tsv"), "--frecency", str(p), "--query", "gh"],
                    capture_output=True,
                )
                assert qproc.returncode != 0, f"Expected {b.name} query to reject {fname}"

        bad_corpus = td_path / "bad_corpus.tsv"
        bad_corpus.write_bytes(b"app\tSame\t/a\tb\n")
        for b in ([BIN] + ([RUST_BIN] if RUST_BIN.exists() else [])):
            p = subprocess.run([str(b), "--corpus", str(bad_corpus), "--query", "same"], capture_output=True)
            assert p.returncode == 2, f"Expected {b.name} to reject extra-tab corpus row"

        cr_cases = [
            ("lf.tsv", b"app\tAlpha\t/Applications/Alpha.app\n", 0),
            ("crlf.tsv", b"app\tAlpha\t/Applications/Alpha.app\r\n", 0),
            ("cr2.tsv", b"app\tAlpha\t/Applications/Alpha.app\r\r\n", 2),
            ("cr3.tsv", b"app\tAlpha\t/Applications/Alpha.app\r\r\r\n", 2),
        ]
        for fname, raw_bytes, want_rc in cr_cases:
            cf = td_path / fname
            cf.write_bytes(raw_bytes)
            for b in ([BIN] + ([RUST_BIN] if RUST_BIN.exists() else [])):
                p = subprocess.run([str(b), "--corpus", str(cf), "--query", "alpha"], capture_output=True)
                assert p.returncode == want_rc, f"CR check {fname} failed for {b.name}: got {p.returncode}, want {want_rc}"

        tie_a = td_path / "tie_a.tsv"
        tie_b = td_path / "tie_b.tsv"
        tie_a.write_text("cmd\tSame\tSame\napp\tSame\tSame\n", encoding="utf-8")
        tie_b.write_text("app\tSame\tSame\ncmd\tSame\tSame\n", encoding="utf-8")
        for b, mode in ([(BIN, "v3")] + ([(RUST_BIN, "bitmask-top8")] if RUST_BIN.exists() else [])):
            oa = subprocess.check_output([str(b), "--mode", mode, "--corpus", str(tie_a), "--query", "same"], text=True)
            ob = subprocess.check_output([str(b), "--mode", mode, "--corpus", str(tie_b), "--query", "same"], text=True)
            assert oa == ob, f"Order-dependent tie output for {b.name}: {oa!r} != {ob!r}"

        bad_jsonl_cases = [
            '{"id":"a","query":"x"}junk\n',
            '{"id":"a","query":"x",}\n',
            '{"id":"a","query":"x"\n',
            '{"id":"a","query":"x","query":"y"}\n',
            '{"id":"a","query":"\x01"}\n',
            '{"id":"a","query":"\\ud800\\u0041"}\n',
            '{"id":"a","query":"\\u+041"}\n',
        ]
        for idx, line in enumerate(bad_jsonl_cases):
            qf = td_path / f"bad_q_{idx}.jsonl"
            qf.write_text(line, encoding="utf-8")
            for b in ([BIN] + ([RUST_BIN] if RUST_BIN.exists() else [])):
                p = subprocess.run(
                    [str(b), "--corpus", str(ROOT / "eval/corpus.tsv"), "--queries", str(qf), "--iters", "1"],
                    capture_output=True,
                )
                assert p.returncode == 2, f"Expected {b.name} to reject malformed JSONL {line!r}"

        unicode_sep_q = td_path / "unicode_sep.jsonl"
        unicode_cases = [
            {"id": "u1", "query": "a\u2028b"},
            {"id": "u2", "query": "a\u2029b"},
            {"id": "u3", "query": "a\u0085b"},
        ]
        unicode_sep_q.write_text(
            "".join(json.dumps(c, ensure_ascii=False) + "\n" for c in unicode_cases),
            encoding="utf-8",
        )
        import sys
        sys.path.insert(0, str(ROOT / "eval"))
        import run_eval as re_mod
        for b, mode in ([(BIN, "v3")] + ([(RUST_BIN, "bitmask-top8")] if RUST_BIN.exists() else [])):
            res = re_mod.run_batch([str(b), "--mode", mode], unicode_sep_q, unicode_cases, 1)
            assert len(res) == 3, f"Unicode separator roundtrip failed for {b.name}"

        bad_cli = [
            ["--background"],
            ["--ui", "--ui"],
            ["--ui", "--query", "chrome"],
            ["--corpus", str(ROOT / "eval/corpus.tsv"), "--query", "--now"],
            ["--corpus", str(ROOT / "eval/corpus.tsv"), "--query", "a", "--query", "b"],
            ["--corpus", str(ROOT / "eval/corpus.tsv"), "--mode", "v0", "--mode", "v3", "--query", "a"],
            ["--record", "app:/Applications/Ghostty.app", "--record", "app:/Applications/Safari.app", "--frecency", str(frec)],
            ["--query", "chrome", "--queries", str(frec)],
            ["--live", "--corpus", str(frec), "--query", "chrome"],
            ["--live", "--record", "app:/Applications/Ghostty.app", "--frecency", str(frec)],
            ["--record", "", "--frecency", str(frec)],
            ["--corpus", str(ROOT / "eval/corpus.tsv"), "--queries", str(frec), "--iters", "0"],
            ["--corpus", str(ROOT / "eval/corpus.tsv"), "--query", "chrome", "--iters", "10"],
            ["--corpus", str(ROOT / "eval/corpus.tsv"), "--frecency", str(td_path / "missing.tsv"), "--query", "chrome"],
        ]
        for argv in bad_cli:
            p = subprocess.run([str(BIN)] + argv, capture_output=True, text=True)
            assert p.returncode == 2, f"Expected exit 2 for {argv}, got {p.returncode}: {p.stderr}"

        if RUST_BIN.exists():
            rust_bad = [
                ["--corpus", str(ROOT / "eval/corpus.tsv"), "--query", "--now"],
                ["--corpus", str(ROOT / "eval/corpus.tsv"), "--query", "a", "--query", "b"],
                ["--corpus", str(ROOT / "eval/corpus.tsv"), "--mode", "bad", "--mode", "bitmask-top8", "--query", "a"],
                ["--corpus", str(ROOT / "eval/corpus.tsv"), "--query", "chrome", "--queries", str(frec)],
                ["--corpus", str(ROOT / "eval/corpus.tsv"), "--queries", str(frec), "--iters", "0"],
                ["--corpus", str(ROOT / "eval/corpus.tsv"), "--query", "chrome", "--iters", "10"],
                ["--corpus", str(ROOT / "eval/corpus.tsv"), "--frecency", str(td_path / "missing.tsv"), "--query", "chrome"],
            ]
            for argv in rust_bad:
                p = subprocess.run([str(RUST_BIN)] + argv, capture_output=True, text=True)
                assert p.returncode == 2, f"Expected Rust exit 2 for {argv}, got {p.returncode}: {p.stderr}"

    print("PASS: 24 concurrent --record jobs (12 worker threads), monotonic max timestamp, corruption/duplicate preservation, strict JSONL/corpus/CLI checks")


if __name__ == "__main__":
    main()
