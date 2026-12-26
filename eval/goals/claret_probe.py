import json, os, shutil, socket, subprocess, sys, tempfile, time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CMD, SHIFT, CTRL = 1 << 20, 1 << 17, 1 << 18
KEYS = {"return": (36, "\r"), "esc": (53, "\x1b"), "tab": (48, "\t"), "down": (125, "\uf701"), "up": (126, "\uf700"),
        "k": (40, "k"), "q": (12, "q"), "w": (13, "w"), "n": (45, "n"), "2": (19, "2"), "y": (16, "y"), ",": (43, ",")}


def build_probe(out):
    fw = [x for f in ("AppKit", "ApplicationServices", "Carbon", "Foundation", "Quartz", "QuartzCore") for x in ("-framework", f)]
    mac = ROOT / "blood/mac"
    srcs = [str(p) for p in sorted(mac.glob("bc_*.m")) if p.name != "bc_panel.m"]
    subprocess.run(["clang", "-shared", "-O2", "-std=c23", "-fobjc-arc", f"-I{ROOT}/blood", *fw,
                    str(Path(__file__).with_name("probe.m")), *srcs, "-o", str(out)], check=True)


def make_home(home, files):
    now = time.time()
    for rel, age in files:
        p = Path(home) / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(b"")
        os.utime(p, (now - age * 86400,) * 2)


class Claret:
    def __init__(self, dylib, home, config=None):
        self.home = str(home)
        self.sock = tempfile.mktemp(prefix="clp", dir="/tmp")
        if config is not None:
            c = Path(home) / ".config/claret"
            c.mkdir(parents=True, exist_ok=True)
            (c / "config.tsv").write_text(config)
        env = {"HOME": self.home, "PATH": "/usr/bin:/bin", "CLARET_UI_DYLIB": str(dylib), "CLARET_PROBE": self.sock}
        self.p = subprocess.Popen([str(ROOT / "blood/claret"), "--ui", "--background"], env=env, stderr=subprocess.DEVNULL)
        for _ in range(100):
            if os.path.exists(self.sock):
                break
            time.sleep(0.1)
        cache = Path(home) / ".local/state/claret/files.bin"
        for _ in range(300):
            if cache.exists():
                break
            time.sleep(0.1)
        time.sleep(1.5)

    def do(self, op="state", wait=0.12, **kw):
        self._send(op, kw)
        time.sleep(wait)
        return self._send("state", {})

    def _send(self, op, kw):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(10)
        s.connect(self.sock)
        s.sendall(json.dumps({"op": op, **kw}).encode())
        out = b""
        while chunk := s.recv(65536):
            out += chunk
        s.close()
        return json.loads(out)

    def key(self, name, mods=0):
        code, ch = KEYS[name]
        return self.do("key", code=code, mods=mods, ch=ch)

    def fresh(self):
        s = self.do()
        for _ in range(3):
            if not s["visible"]:
                break
            s = self.key("esc")
        return self.do("open")

    def alive(self):
        return self.p.poll() is None

    def close(self):
        if self.alive():
            self.p.terminate()
            self.p.wait(10)
        if os.path.exists(self.sock):
            os.unlink(self.sock)
