#!/usr/bin/env python3
import argparse, json, re, subprocess, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

PROMPT = Path(__file__).with_name("review_prompt.md").read_text()


def parse(text):
    r = json.loads(re.search(r"\{.*\}", text, re.S).group(0))
    assert all(0 <= r[k] <= 10 for k in ("first_time_user", "power_user", "looks", "overall"))
    return r


def astra(images):
    with tempfile.TemporaryDirectory() as d:
        out = Path(d) / "out.txt"
        cmd = ["codex", "exec", "-m", "gpt-6.3-astra", "-c", 'model_reasoning_effort="medium"', "-s", "read-only", "--skip-git-repo-check",
               "--ephemeral", "-C", d, "-o", str(out)] + [x for i in images for x in ("-i", str(i))] + ["-"]
        subprocess.run(cmd, input=PROMPT, text=True, capture_output=True, check=True, timeout=400)
        return parse(out.read_text())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("shots", type=Path)
    ap.add_argument("--opus", type=Path, nargs="+", required=True, help="JSON replies from fresh Opus reviewers that saw only review_prompt.md and the shots")
    ap.add_argument("--out", type=Path, required=True)
    a = ap.parse_args()
    images = sorted(p.resolve() for p in a.shots.glob("*.png"))
    assert len(images) == 9
    with ThreadPoolExecutor(2) as pool:
        res = {"astra": list(pool.map(astra, [images] * 2)), "opus": [parse(p.read_text()) for p in a.opus]}
    res["score"] = min(r["overall"] for n in ("astra", "opus") for r in res[n])
    a.out.write_text(json.dumps(res, indent=1, ensure_ascii=False) + "\n")
    print(res["score"], {n: [r["overall"] for r in res[n]] for n in ("astra", "opus")})


if __name__ == "__main__":
    main()
