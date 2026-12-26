#!/usr/bin/env python3
import argparse, json, math, os, shutil, subprocess, time
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from claret_probe import CMD, CTRL, ROOT, SHIFT, Claret, build_probe, make_home

HERE = Path(__file__).parent
HOLDOUT = Path.home() / ".local/share/claret-evals/holdout.json"
LIMITS = {"open_p95_ms": 16.0, "type_p95_ms": 25.0, "app_mb": 1.0, "memory_mb": 25.0, "idle_cpu_pct": 0.5}


def p95(v):
    v = sorted(v)
    return v[max(0, math.ceil(0.95 * len(v)) - 1)]


def find_score(dylib, path, tmp, show):
    data = json.loads(Path(path).read_text())
    home = Path(tmp) / f"home-{Path(path).stem}"
    make_home(home, data["files"])
    c = Claret(dylib, home, "hotkey\tnone\n")
    fam, misses, shown = defaultdict(lambda: [0, 0]), [], 0
    try:
        for case in data["cases"]:
            for _ in range(4):
                c.fresh()
                s = c.do("type", text=case["query"])
                if s["visible"] and s["query"] == case["query"]:
                    break
            else:
                raise RuntimeError(f"search did not register: {case['id']}")
            got = [r["target"].removeprefix(str(home) + "/") for r in s["rows"] if r["kind"] in (2, 3)]
            ok = got[:1] == [] if not case["want"] else bool(got) and got[0] in case["want"]
            shown += (not got) if not case["want"] else any(g in case["want"] for g in got)
            fam[case["family"]][0] += ok
            fam[case["family"]][1] += 1
            if not ok:
                misses.append((case["id"], case["query"], got[:1]))
    finally:
        c.close()
    n = len(data["cases"])
    out = {"right_first": sum(v[0] for v in fam.values()), "of": n, "shown_at_all": shown,
           "pct": round(100 * sum(v[0] for v in fam.values()) / n, 1), "by_family": {k: f"{a}/{b}" for k, (a, b) in fam.items()}}
    if show:
        out["misses"] = misses
    return out


def has(state, *words):
    t = " ".join(state["text"]).lower()
    return any(w in t for w in words)


def jobs(dylib, tmp):
    files = [[f"Documents/Trips/Rome/Rome Plan {i}.txt", i] for i in range(1, 4)] + [["Documents/Trips/Oslo/Oslo Plan.txt", 2]]
    res = {}

    home = Path(tmp) / "home-new"
    make_home(home, files)
    c = Claret(dylib, home)
    try:
        s = c.fresh()
        res["new: the first window says which keys open Claret"] = has(s, "⌘space", "⌥space", "cmd+space", "option+space", "command space")
        c.do("type", text="shortcut")
        s = c.key("return")
        res["new: the shortcut can be changed without a text file"] = s["visible"] and not any(d.startswith("open_text_file") for d in s["did"]) and has(s, "press", "record", "type the keys")
        c.fresh()
        s = c.do("type", text="help")
        res["new: typing help shows how to use Claret"] = bool(s["rows"]) and s["rows"][0]["kind"] == 1
        c.fresh()
        s = c.do("type", text="qzxvkw")
        res["new: a search with no match suggests what to do next"] = not s["rows"] and any(t.lower() not in ("qzxvkw", "no matches") for t in s["text"])
        c.fresh()
        s = c.do("type", text="oslo plan")
        i = next((i for i, r in enumerate(s["rows"]) if r["name"] == "Oslo Plan.txt"), None)
        s = c.do("click", row=i) if i is not None else {"did": []}
        res["new: a file can be found by name and opened with the mouse"] = any(d.startswith("open_path") and "Oslo Plan" in d for d in s["did"])
        c.fresh()
        s = c.do("type", text="search files")
        s = c.key("return")
        res["new: file search opens without knowing the > sign"] = s["query"].startswith(">")
        s = c.fresh()
        res["new: VoiceOver can read each row and press it"] = bool(s["ax"]) and all(a["element"] and a["label"] and a["role"] in ("AXButton", "AXRow", "AXCell", "AXMenuItem") for a in s["ax"])
        c.fresh()
        s = c.key("q", CMD)
        time.sleep(0.5)
        res["new: Cmd+Q closes the window but Claret keeps running"] = c.alive() and not s["visible"]
    except (OSError, ValueError):
        res["new: Cmd+Q closes the window but Claret keeps running"] = False
    finally:
        c.close()

    home = Path(tmp) / "home-power"
    make_home(home, files)
    c = Claret(dylib, home, "hotkey\tnone\n")
    try:
        s = c.fresh()
        res["power: Down then Return opens the second row"] = False
        want = s["rows"][1]["target"]
        c.key("down")
        s = c.key("return")
        res["power: Down then Return opens the second row"] = f"open_app:{want}" in s["did"]
        s = c.fresh()
        want = s["rows"][1]["target"]
        s = c.key("2", CMD)
        res["power: Cmd+2 opens the second row"] = f"open_app:{want}" in s["did"]
        c.fresh()
        c.do("type", text="~/Documents/Trips/Rome")
        inside = c.key("tab")
        up = c.do("key", code=48, mods=SHIFT, ch="\x19")
        res["power: Tab goes into a folder and Shift+Tab goes back up"] = inside["query"].rstrip("/").endswith("Rome") and up["query"].rstrip("/").endswith("Trips")
        c.fresh()
        c.do("type", text="oslo plan")
        s = c.key("k", CMD)
        res["power: Cmd+K lists everything you can do with a file"] = has(s, "reveal", "show in finder") and has(s, "copy path") and has(s, "quick look")
        c.fresh()
        c.do("type", text="oslo plan")
        s = c.key("return", CMD)
        res["power: Cmd+Return shows the file in Finder"] = any(d.startswith("reveal_path") for d in s["did"])
        c.fresh()
        s = c.key("w", CMD)
        res["power: Cmd+W closes the window"] = not s["visible"]
        c.fresh()
        c.do("type", text="oslo plan")
        c.do("toggle")
        s = c.do("open")
        res["power: reopening right away brings back the last search"] = s["query"] == "oslo plan"
    finally:
        c.close()

    home = Path(tmp) / "home-big"
    base = home / "Documents/Archive"
    for d in range(120):
        p = base / f"Box {d:03}"
        p.mkdir(parents=True)
        for i in range(1000):
            os.close(os.open(p / f"scan {d:03} {i:04}.txt", os.O_CREAT | os.O_WRONLY))
    make_home(home, [["Documents/Archive/Zeta/Letters/Violin Lesson Notes.txt", 3]])
    c = Claret(dylib, home, "hotkey\tnone\n")
    try:
        c.fresh()
        s = c.do("type", text="violin lesson notes")
        res["power: a file is still found on a Mac with 120,000 files"] = any(r["name"] == "Violin Lesson Notes.txt" for r in s["rows"])
    finally:
        c.close()
        shutil.rmtree(home, ignore_errors=True)
    return res


def limits(dylib, tmp):
    home = Path(tmp) / "home-speed"
    data = json.loads((HERE / "find_dev.json").read_text())
    make_home(home, data["files"])
    c = Claret(dylib, home, "hotkey\tnone\n")
    try:
        opens, type_ms = [], []
        for _ in range(42):
            c.fresh()
            opens.append(c.do()["open_ms"])
            c.do("toggle")
        for case in data["cases"]:
            c.fresh()
            type_ms.append(c.do("type", text=case["query"])["type_ms"])
    finally:
        c.close()
    out = {"open_p95_ms": round(p95(opens[2:]), 1), "type_p95_ms": round(p95(type_ms[2:]), 1)}
    app = Path(tmp) / "stage"
    app.mkdir()
    shutil.copy(ROOT / "blood/claret", app)
    shutil.copy(ROOT / "blood/libclaret_ui.dylib", app)
    out["app_mb"] = round(sum(f.stat().st_size for f in app.iterdir()) / 1e6, 2)
    env = {"HOME": str(home), "PATH": "/usr/bin:/bin"}
    p = subprocess.Popen([str(app / "claret"), "--ui", "--background"], env=env, stderr=subprocess.DEVNULL)
    try:
        time.sleep(6)
        cpu = lambda: sum(float(x) * m for x, m in zip(subprocess.check_output(["ps", "-o", "cputime=", "-p", str(p.pid)], text=True).strip().replace("-", ":").split(":")[::-1], (1, 60, 3600, 86400)))
        a = cpu()
        time.sleep(10)
        out["idle_cpu_pct"] = round((cpu() - a) * 10, 2)
        fp = subprocess.check_output(["footprint", "-p", str(p.pid), "-f", "bytes"], text=True)
        out["memory_mb"] = round(int(fp.split("Footprint:")[1].split()[0]) / 1e6, 1)
    finally:
        p.terminate()
        p.wait(10)
    return {k: {"value": out[k], "limit": LIMITS[k], "ok": out[k] <= LIMITS[k]} for k in LIMITS}


def shots(dylib, tmp, out):
    out.mkdir(parents=True, exist_ok=True)
    data = json.loads((HERE / "find_dev.json").read_text())
    home = Path(tmp) / "home-shots"
    make_home(home, data["files"])
    c = Claret(dylib, home)
    try:
        steps = [("1-just-opened", None), ("2-typing-an-app", "cal"), ("3-finding-a-file", "wedding"), ("4-file-search", "> invoice"),
                 ("5-browsing-a-folder", "~/Documents/"), ("6-no-match", "qzxvkw"), ("7-changing-the-shortcut", "shortcut"), ("8-asking-for-help", "help")]
        for name, q in steps:
            c.fresh()
            if q:
                c.do("type", text=q)
            c.do("shot", path=str((out / f"{name}.png").resolve()))
        c.fresh()
        c.do("type", text="wedding")
        c.key("k", CMD)
        c.do("shot", path=str((out / "9-cmd-k-on-a-file.png").resolve()))
    finally:
        c.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--holdout", action="store_true")
    ap.add_argument("--shots", type=Path)
    ap.add_argument("--only", choices=["find", "jobs", "limits", "shots"])
    ap.add_argument("--out", type=Path)
    a = ap.parse_args()
    tmp = "/private/tmp/claret-goals"
    try:
        os.mkdir(tmp, 0o700)
    except FileExistsError:
        raise SystemExit(f"{tmp} exists. Another run is using it, or one crashed: check, then delete it.")
    res = {"commit": subprocess.check_output(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"], text=True).strip(), "load": os.getloadavg()[0]}
    try:
        dylib = Path(tmp) / "probe.dylib"
        build_probe(dylib)
        want = lambda k: a.only in (None, k)
        with ThreadPoolExecutor(3) as pool:
            find = pool.submit(find_score, dylib, HERE / "find_dev.json", tmp, True) if want("find") else None
            unseen = pool.submit(find_score, dylib, HOLDOUT, tmp, False) if a.holdout else None
            tasks = pool.submit(jobs, dylib, tmp) if want("jobs") else None
            if find:
                res["find"] = find.result()
            if unseen:
                res["find_unseen"] = unseen.result()
            if tasks:
                j = tasks.result()
                res["jobs"] = {"done": sum(map(bool, j.values())), "of": len(j), "each": {k: bool(v) for k, v in j.items()}}
        if want("limits"):
            res["limits"] = limits(dylib, tmp)
        if a.shots:
            shots(dylib, tmp, a.shots)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    text = json.dumps(res, indent=1, ensure_ascii=False)
    print(text)
    if a.out:
        a.out.write_text(text + "\n")


if __name__ == "__main__":
    main()
