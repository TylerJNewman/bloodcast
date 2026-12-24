# BloodCast

Ultra-lean native macOS launcher and persistent frecency search engine written in [Blood](https://github.com/anomalyco/blood) (`0.0.22`) with a minimal Objective-C AppKit bridge, inspired by [Litecast](https://github.com/kumayu0108/litecast) and benchmarked against Rust (`nucleo-matcher`) across matched algorithmic controls.

- **Native macOS floating launcher (`BloodCast.app`):** subtle dark crimson translucent `NSPanel` (~476 KiB single stripped binary), global `Cmd+Space` hotkey (with automatic `Option+Space` fallback if Spotlight owns `Cmd+Space`), menu bar quick menu, live microsecond query timing badge, `Cmd+1..8` jump shortcuts, and built-in Accessibility window tiling.
- **Zero Spotlight (`mdfind`) dependency:** scans `/Applications`, `/System/Applications`, `/System/Applications/Utilities`, `/Applications/Utilities`, and `~/Applications` directly alongside built-in window commands.
- **Persistent frecency ranking:** returns `0` when `count == 0`, otherwise `min(floor(ln(count + 1) * 60) + recency_tier, 400)` with recency tiers (`0d = +120`, `1-2d = +80`, `3-6d = +50`, `7-29d = +20`, `30+d = 0`). Writes serialize under an exclusive lock file (`<path>.lock`), maintain monotonic `last_ts = max(prev.last_ts, now_ts)`, sync a unique `CreateNew` temp file (`Fs.sync(..., Ordered)`), and replace via atomic `rename` (without an explicit parent-directory `fsync` for power-loss durability). Loading fails closed on missing explicit files, unreadable files, duplicate IDs, malformed rows, zero counts, or control-character IDs without overwriting existing history.
- **Train / validation / fixed evaluation & regression suite:** 100 disjoint queries across three splits (30 train, 30 validation, 40 fixed evaluation & regression cases) over a 2,178-entry corpus ([eval/run_eval.py](eval/run_eval.py)).

## Query & Ranking Semantics

All non-Litecast variants use literal fuzzy terms with ASCII case-insensitive matching and ASCII whitespace normalization (` `, `\t`, `\n`, `\r` collapsed to a single space; punctuation such as `!`, `^`, `$`, `'` matched literally rather than as operator syntax). `rust-litecast` intentionally retains `nucleo-matcher`'s `Pattern::parse` syntax as a baseline.

The benchmark compares two ranking families:

- **Base fuzzy family (`rust-tuned`, `blood-v0`):** literal multi-term fuzzy score plus kind bias (`app = +100`, `cmd = +110`, `file = 0`) plus frecency boost.
- **Structural ranking family (`rust-bitmask`, `rust-bitmask-top8`, `blood-v1`, `blood-v3`):** literal multi-term fuzzy score plus kind bias (`app = +100`, `cmd = +100`, `file = 0`), frecency boost, and mutually exclusive structural bonuses:
  - Case-insensitive prefix match against the normalized query (`+260`, plus `+180` on exact length match).
  - Otherwise, single-term ASCII acronym prefix match (`>= 2` query bytes) against word-initial / CamelCase / 2-3-char all-caps initials (`+320`, plus `+120` on exact acronym match, e.g. `lms` -> `LM Studio`, `pdfe` -> `PDF Expert`). Acronym extraction is disabled on names containing non-ASCII bytes.
- **Controlled comparison (`blood-v3` vs `rust-bitmask-top8`):** matches bitmask prefiltering, structural ranking, bounded top-8 insertion, and deterministic tie-breaking `(score desc, name_len asc, name asc, target asc, id asc)`. The underlying fuzzy matchers (`Blood pkg/fuzzy` vs `Rust nucleo-matcher`) and their Unicode normalization behavior still differ (for example, unaccented `cafeine` matches `Caféine` in Rust `Normalization::Smart` and does not match in Blood `pkg/fuzzy`).
- **Stable IDs:** entries are identified by `app:<path>`, `cmd:<name>`, or `file:<path>`. Corpus rows strictly require 3 tab-separated fields with valid kind (`app`, `cmd`, `file`) and no control characters (`< 0x20` or `0x7f`).

## Measured Results

Provenance: measured on clean commit `b7cd875d41f7fcd753af02d2ba453d183d728902` (`git_dirty: false`) on **Apple M4 Max** (16 cores), **macOS 27.3** (Build `26C62`), **Blood `0.0.22`** (`#609f4152`), **Rust `1.96.0`** (`ac68faa20`).

- Blood binary SHA-256: `008c8ae175ef43c267760cb756713631c21a58b161938466438dd245247850de`
- Rust binary SHA-256: `9ea14d5ee478e7907a0539dcb046624cf419762b9affa188309cd0983a17af4b`
- Corpus ([eval/corpus.tsv](eval/corpus.tsv), SHA-256 `11570490...`): 2,178 entries (157 macOS/dev apps, 18 window/process commands, 16 hand-authored synthetic files, 3 accented Unicode files, and 1,984 sequentially numbered synthetic filenames) plus 20 seeded frecency records ([eval/frecency.tsv](eval/frecency.tsv)).

Measurement definitions & scope notes:
- **Latency (`p50` / `p95`):** 5 alternating-order passes x 200 iterations (1,000 timed runs per query) after 2 warm-ups; each query's latency is the median of its 5 per-pass batch averages (hot search throughput), and `p50` / `p95` are percentiles across queries in that split (on the 40-query test suite, `p95` is the 38th ordered query median, not individual-call tail latency). Multipliers vary somewhat with system load across runs.
- **Fresh-process ms & Peak RSS MiB:** median across 7 fresh invocations wrapped in `/usr/bin/time -l` (includes wrapper overhead, corpus load, indexing, one query, stdout write, exit). Binary sizes use `KiB` (1,024 B) and compare complete multi-mode executables; RSS uses `MiB` (1,048,576 B).
- **MRR@8:** mean reciprocal rank truncated at 8 hits. Exact ranked `(id, name, score)` determinism is verified across all 5 passes.
- **Fixed Evaluation & Regression Suite disclosure:** `eval/queries_test.json` (40 queries: 30 positive, 10 negative) is disjoint from `train` and `val`, but includes 3 search queries (`x02`, `x36`, `x37`) also exercised by unit tests (`Go Chrome`, `goo !z`, `!z`), so it is a fixed evaluation and regression suite rather than a blind holdout. Excluding the two literal-operator negatives (`x36`, `x37`), all seven variants score `8/8 (100%)` on the remaining negative queries.

### Fixed Evaluation & Regression Suite (40 queries: 30 positive, 10 negative)

| Variant | Engine & Control | Binary | Peak RSS | Fresh-proc | Eval p50 | Eval p95 | Eval Top-1 | Eval MRR@8 | Eval Neg Spec |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `rust-litecast` | Rust `nucleo-matcher`, `Pattern::parse`, per-query `Matcher::new`, full sort | 473.6 KiB | 2.88 MiB | 5.29 ms | 23.0 us | 101.2 us | 24/30 (80.0%) | 0.830 | 8/10 (80%) |
| `rust-tuned` | Rust `nucleo-matcher`, pre-alloc + `Utf32String`, literal terms, full sort | 473.6 KiB | 2.86 MiB | 5.52 ms | 19.2 us | 77.2 us | 26/30 (86.7%) | 0.896 | 10/10 (100%) |
| `rust-bitmask` | Rust `nucleo-matcher` + L1 `u32` bitmask + acronym/prefix, full sort | 473.6 KiB | 2.86 MiB | 5.71 ms | 2.1 us | 72.2 us | 29/30 (96.7%) | 0.983 | 10/10 (100%) |
| `rust-bitmask-top8` | Rust `nucleo-matcher` + L1 `u32` bitmask + acronym/prefix + bounded top-8 | 473.6 KiB | 2.88 MiB | 5.41 ms | 2.0 us | 44.1 us | 29/30 (96.7%) | 0.983 | 10/10 (100%) |
| `blood-v0` | Blood `pkg/fuzzy`, linear scan + bounded top-8 | 420.8 KiB | 3.12 MiB | 5.48 ms | 11.2 us | 22.8 us | 26/30 (86.7%) | 0.905 | 10/10 (100%) |
| `blood-v1` | Blood `pkg/fuzzy` + acronym/prefix + bounded top-8 | 420.8 KiB | 3.12 MiB | 5.50 ms | 11.3 us | 23.6 us | 30/30 (100.0%) | 1.000 | 10/10 (100%) |
| **`blood-v3`** | **Blood `pkg/fuzzy` + L1 `u32` bitmask + acronym/prefix + bounded top-8** | **420.8 KiB** | **3.12 MiB** | **5.28 ms** | **1.4 us** | **18.4 us** | **30/30 (100.0%)** | **1.000** | **10/10 (100%)** |

### Train & Validation Splits (30 train / 30 validation: 27 positive, 3 negative each)

| Variant | Train p50 | Val p50 | Val p95 | Train Top-1 | Val Top-1 | Val MRR@8 | Val Neg Spec |
|---|---:|---:|---:|---:|---:|---:|---:|
| `rust-litecast` | 20.5 us | 22.4 us | 78.7 us | 23/27 (85.2%) | 21/27 (77.8%) | 0.849 | 3/3 (100%) |
| `rust-tuned` | 17.4 us | 19.3 us | 75.3 us | 23/27 (85.2%) | 21/27 (77.8%) | 0.849 | 3/3 (100%) |
| `rust-bitmask` | 1.6 us | 1.6 us | 71.1 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |
| `rust-bitmask-top8` | 1.6 us | 1.6 us | 37.0 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |
| `blood-v0` | 10.5 us | 10.2 us | 23.0 us | 23/27 (85.2%) | 22/27 (81.5%) | 0.872 | 3/3 (100%) |
| `blood-v1` | 10.5 us | 10.3 us | 24.4 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |
| **`blood-v3`** | **1.3 us** | **1.2 us** | **15.0 us** | **27/27 (100.0%)** | **26/27 (96.3%)** | **0.982** | **3/3 (100%)** |

Key observations on this synthetic workload:
- **Controlling top-8 selection matters:** switching Rust from full sort (`rust-bitmask`) to bounded top-8 insertion (`rust-bitmask-top8`) cuts Rust's Eval p95 from `72.2 us` to `44.1 us` (-39%) and Val p95 from `71.1 us` to `37.0 us` (-48%).
- **Controlled comparison (`blood-v3` vs `rust-bitmask-top8`):** with matched bitmask prefiltering, structural ranking, bounded top-8 insertion, and tie-breaking, `blood-v3` runs **2.4x faster at Eval p95** (`18.4 us` vs `44.1 us`), **2.5x faster at Val p95** (`15.0 us` vs `37.0 us`), **1.4x faster at Eval p50** (`1.4 us` vs `2.0 us`), and ships an **11% smaller stripped binary** (`420.8 KiB` vs `473.6 KiB`) with slightly higher peak RSS (`3.12 MiB` vs `2.88 MiB`). The sole Top-1 difference on the 40-query suite (`30/30` vs `29/30`) is a close scoring difference on the ambiguous acronym `mc`: Blood ranks `MonitorControl` first (`587` vs `585`), while Rust ranks `Mission Control` first (`593` vs `589`).
- **Reverted experiment (`blood-v2`):** packing names into a flat buffer with `fuzzy.Matcher.scan_ascii_records` plus a 220 KiB byte-offset lookup table regressed p95, fresh-process time, and binary size on this 2.1k corpus, so it was reverted in favor of the 8.7 KiB L1-resident `Vec<u32>` bitmask in `blood-v3`.

## Install BloodCast.app (macOS Apple Silicon, macOS 15+)

### Option 1: Build & Install from Source (Recommended)

Requires macOS and [Blood](https://github.com/anomalyco/blood) (`0.0.22`):

```bash
git clone https://github.com/TylerJNewman/bloodcast.git
cd bloodcast
./install-app.sh
```

`install-app.sh` builds and ad-hoc signs `~/Applications/BloodCast.app`, registers a per-user LaunchAgent (`~/Library/LaunchAgents/com.bloodcast.launcher.plist` with `RunAtLoad`, no unconditional `KeepAlive` so Quit persists), and starts BloodCast in the background. Pass `--no-launch-agent` to skip the LaunchAgent or `--no-open` to install without launching immediately.

### Option 2: Prebuilt Ad-Hoc Release Zip

Download `BloodCast-v0.1.0-macos-arm64.zip` from [GitHub Releases](https://github.com/TylerJNewman/bloodcast/releases) (Apple Silicon, macOS 15+, **ad-hoc signed, not notarized**):

```bash
unzip BloodCast-v0.1.0-macos-arm64.zip -d ~/Applications/
xattr -dr com.apple.quarantine ~/Applications/BloodCast.app
open ~/Applications/BloodCast.app
```

If Spotlight still owns `Cmd+Space` on your Mac, disable it in **System Settings -> Keyboard -> Keyboard Shortcuts -> Spotlight -> Show Spotlight search** (BloodCast automatically falls back to `Option+Space` if `Cmd+Space` is taken).

### Shortcuts, Local Data & Permissions

- **Shortcuts:** `Cmd+Space` toggle (`Option+Space` fallback), `↑`/`↓` or `Ctrl+P`/`Ctrl+N` move, `Return` open, `Cmd+1..8` jump directly, `Cmd+R` refresh apps, `Esc` clear/close, `Cmd+Q` quit.
- **Local data only (zero telemetry):** activation counts, timestamps, and stable entry IDs (including full application paths) are stored locally in `~/.local/state/bloodcast/frecency.tsv`. Installer LaunchAgent logs go to `~/Library/Logs/bloodcast.log`.
- **Accessibility permission:** required only if you run BloodCast's built-in window-tiling commands (grant in **System Settings -> Privacy & Security -> Accessibility**).

## CLI Quick Start

Requires macOS, [Blood](https://github.com/anomalyco/blood) (`0.0.22`), and optionally Rust (`cargo`) for the comparison baseline.

```bash
./build.sh
./blood/bloodcast --help

# Launch the native floating panel directly
./blood/bloodcast --ui

# Search installed macOS apps + window commands directly (no Spotlight)
# Output columns: score\tname\ttarget\tid
./blood/bloodcast --live --query "gc"

# Record an activation using the stable id column (~/.local/state/bloodcast/frecency.tsv)
./blood/bloodcast --record "app:/Applications/Ghostty.app"
./blood/bloodcast --live --query "gh"

# Deterministic query or activation with explicit state file and timestamp
./blood/bloodcast --record "app:/Applications/Ghostty.app" --frecency /tmp/frec.tsv --now 1798145000
./blood/bloodcast --corpus eval/corpus.tsv --frecency /tmp/frec.tsv --now 1798145000 --query "gh"
```

## Reproduce Tests & Benchmark

```bash
./build.sh
(cd blood && blood lint)
(cd rust-baseline && cargo test && cargo build --release)
python3 eval/test_concurrency.py

python3 eval/run_eval.py --passes 5 --iters 200 --include-test \
  --arm "rust-litecast=rust-baseline/target/release/rust-baseline::--mode::litecast" \
  --arm "rust-tuned=rust-baseline/target/release/rust-baseline::--mode::tuned" \
  --arm "rust-bitmask=rust-baseline/target/release/rust-baseline::--mode::bitmask" \
  --arm "rust-bitmask-top8=rust-baseline/target/release/rust-baseline::--mode::bitmask-top8" \
  --arm "blood-v0=blood/bloodcast::--mode::v0" \
  --arm "blood-v1=blood/bloodcast::--mode::v1" \
  --arm "blood-v3=blood/bloodcast::--mode::v3"
```

## Roadmap

1. Scoped non-code file walker (respecting ignore/exclude lists without `fseventsd` churn).
2. Developer ID signed and notarized release builds alongside user-customizable hotkey and theme accents.

## License

[MIT](LICENSE)
