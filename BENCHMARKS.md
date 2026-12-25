# BloodCast benchmarks and architecture

This document holds the full 8-arm benchmark methodology, query and ranking specification, provenance hashes, and reproducible test commands for BloodCast.

## Architecture notes

- The stripped CLI and launcher binary links only `libSystem.B.dylib`, loading the Objective-C AppKit and file-walker bridge (`libbloodcast_ui.dylib`, built from `blood/mac/bc_panel.m`, `bc_actions.m`, `bc_walker.m`, and `bc_frecency.m`) via a single versioned `bc_ui_api_t` vtable lookup only in `--ui` mode. The Blood core is split into `fold.blood`, `frecency.blood`, `config.blood`, `index.blood`, `file_index.blood`, `launcher_machine.blood`, `ui.blood`, and `main.blood`, with architecture guides in [AGENTS.md](AGENTS.md) and [docs/architecture.md](docs/architecture.md) and structural fences verified on `macos-15` in `.github/workflows/ci.yml`.
- Open and close use a true nonactivating `NSPanel` (`canBecomeMainWindow = NO`, `animationBehavior = None`, outside-click global monitor, startup surface pre-warm, memoized `BloodCastRowView` styling/layout, and single-frame `PresentPanel` before background config/walk checks), avoiding full macOS app activation and `[NSApp hide:nil]` stalls (`3.09 ms` p50 open and `2.95 ms` p50 / `6.73 ms` p95 close across 15 cycles, with `15/15` key-window reliability).
- App discovery reads `/Applications`, `/System/Applications`, `/System/Applications/Utilities`, `/Applications/Utilities`, and `~/Applications` directly, without Spotlight (`mdfind`).
- File indexing walks `~`, `Desktop`, `Downloads`, `Documents`, `Pictures`, `Movies`, `Music`, `Projects`, `Developer`, `code`, and iCloud Drive on a background `QOS_CLASS_UTILITY` queue using `openat` with `O_NOFOLLOW_ANY`. Package bundles (`.app`, `.photoslibrary`, `.xcodeproj`, and similar directories) are stored as single files instead of descended. The snapshot is saved atomically (`0600`) to `~/.local/state/bloodcast/files.bin`, and opening the panel triggers an async depth-1 `Desktop` and `Downloads` scan on `QOS_CLASS_USER_INITIATED`.
- Activation history lives in `~/.local/state/bloodcast/frecency.tsv`. The frecency boost is `0` when `count == 0`, otherwise `min(floor(ln(count + 1) * 60) + recency_tier, 400)` with recency tiers `0d = +120`, `1-2d = +80`, `3-6d = +50`, `7-29d = +20`, and `30+d = 0`.
- Query-conditioned selection memory lives in `~/.local/state/bloodcast/query_history.tsv` (`norm_query\ttarget_id\tcount\tlast_ts`, capped at 500 entries by oldest `last_ts`, written asynchronously with `flock`, `F_FULLFSYNC`, and atomic rename). Exact normalized query matches add up to `+680` and prefix matches add up to `+160`, with zero cost when history is empty.
- Frecency writes take an exclusive lock on `<path>.lock`, keep `last_ts = max(prev.last_ts, now_ts)`, sync a unique `CreateNew` temp file with `Fs.sync(..., Ordered)`, and replace via `rename`. Loading rejects missing explicit files, unreadable files, duplicate IDs, malformed rows, zero counts, and control characters without altering existing files.

## Query and ranking

All variants except `rust-litecast` use literal multi-term fuzzy matching with ASCII case folding and ASCII whitespace normalization (` `, `\t`, `\n`, `\r` collapse to a single space). Punctuation (`!`, `^`, `$`, `'`) is matched literally. `rust-litecast` keeps `nucleo-matcher`'s `Pattern::parse` syntax as a baseline.

The benchmark tests two ranking families:

- Base fuzzy (`rust-tuned`, `blood-v0`) adds kind bias (`app = +100`, `cmd = +110`, `file = 0`) and frecency boost to the fuzzy score.
- Structural (`rust-bitmask`, `rust-bitmask-top8`, `blood-v1`, `blood-v3`, `blood-v4`) adds kind bias (`app = +100`, `cmd = +100`, `file = 0`), frecency boost, and one of two mutually exclusive bonuses. A case-insensitive prefix match against the normalized query adds `+260`, plus `+180` on exact length match. Otherwise, a single-term ASCII acronym prefix match of at least 2 bytes against word initials, CamelCase capitals, or 2-3 letter uppercase words adds `+320`, plus `+120` on exact acronym match (`lms` matches `LM Studio`, `pdfe` matches `PDF Expert`). Acronym extraction is disabled on names containing non-ASCII bytes.

`blood-v4` produces the exact same top-8 `(id, name, score)` rankings as unpruned `blood-v1` (verified with 0 mismatches across 1,350 differential queries and 101 single-query streaming parity checks). It splits entries into a frecency-sorted `hot` tier (apps, commands, frecent entries, non-ASCII names) and a tie-break-sorted `cold` tier (zero-frecency ASCII files), uses 64-wide ordered-pair bitsets with single-`u64` super-bitsets, CSR 2-byte prefix and acronym tables for structural cutoff skips, exact 4-tier boundary branch-and-bound against `pkg/fuzzy` score ceilings, reusable query scratch buffers, and a single-pass streaming scanner for one-shot `--corpus --query` invocations.

`blood-v3`, `blood-v4`, and `rust-bitmask-top8` share structural bonuses, bounded top-8 insertion, and tie-breaking by score descending, name length ascending, name ascending, target ascending, and ID ascending. BloodCast folds Latin-1/Extended-A diacritics and strips Unicode combining marks (macOS NFD) on non-ASCII entries and queries with zero ASCII-path overhead while preserving original raw bytes, downranks build/swap noise files (`.o`, `.swp`, `~`, `.DS_Store`), applies a single-pass Damerau-1 adjacent-transposition fallback only when exact/fuzzy matching returns zero hits (across both `Index` and `FileIndex`), and uses `pref2`/`init2`/`word2` CSR-first pruning for large corpora (`> 4,096` entries).

Entries use stable IDs (`app:<path>`, `cmd:<name>`, `file:<path>`). Corpus files require three tab-separated columns with kind `app`, `cmd`, or `file` and no control bytes below `0x20` or equal to `0x7f`.

## Benchmark results

Measured on clean commit `7f72e486c36d015e14d9b4f9c938a0e754ff7fbd` (`git_dirty: false`) on Apple M4 Max (16 cores), macOS 27.3 (Build `26C62`), Blood `0.0.22` (`#609f4152`, `--release --opt=s --lto=full`), and Rust `1.96.0` (`ac68faa20`).

- Blood binary SHA-256: `1e62c940f71ebc952edf9a52d85ae2b7c62c4e6297a7ef0bb3d305854f572355`
- Rust binary SHA-256: `9ea14d5ee478e7907a0539dcb046624cf419762b9affa188309cd0983a17af4b`
- Corpus ([eval/corpus.tsv](eval/corpus.tsv), SHA-256 `11570490...`): 2,178 entries (157 apps, 18 commands, 16 hand-authored synthetic files, 3 accented Unicode files, and 1,984 sequentially numbered synthetic filenames) with 20 seeded frecency rows ([eval/frecency.tsv](eval/frecency.tsv)).

Each query ran for 5 alternating-order passes of 200 timed iterations (1,000 runs per query) after 2 warm-ups. Reported `p50` and `p95` values are percentiles across per-query medians in each split, so on the 40-query suite `p95` is the 38th sorted query median rather than per-call tail latency. Fresh-process time and peak RSS are medians across 7 runs of `/usr/bin/time -l`. Sizes use `KiB` (1,024 bytes) and `MiB` (1,048,576 bytes). `MRR@8` truncates at 8 returned hits, and ranked `(id, name, score)` tuples are verified identical across all 5 passes.

[eval/queries_test.json](eval/queries_test.json) contains 30 positive and 10 negative queries disjoint from `train` and `val`. Three search queries (`x02` `Go Chrome`, `x36` `goo !z`, and `x37` `!z`) also appear in unit tests, so this split is a fixed evaluation and regression suite rather than a blind holdout. Excluding `x36` and `x37`, all eight variants score `8/8 (100%)` on the remaining negative queries.

### Fixed evaluation and regression suite (30 positive, 10 negative)

| Variant | Engine and control | Binary | Peak RSS | Fresh-proc | Eval p50 | Eval p95 | Eval Top-1 | Eval MRR@8 | Eval Neg Spec |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `rust-litecast` | Rust `nucleo-matcher`, `Pattern::parse`, per-query `Matcher::new`, full sort | 473.6 KiB | 2.70 MiB | 5.70 ms | 38.6 us | 317.8 us | 24/30 (80.0%) | 0.830 | 8/10 (80%) |
| `rust-tuned` | Rust `nucleo-matcher`, pre-alloc and `Utf32String`, literal terms, full sort | 473.6 KiB | 2.69 MiB | 5.84 ms | 20.6 us | 88.2 us | 26/30 (86.7%) | 0.896 | 10/10 (100%) |
| `rust-bitmask` | Rust `nucleo-matcher`, L1 `u32` bitmask, structural bonus, full sort | 473.6 KiB | 2.69 MiB | 5.75 ms | 2.4 us | 81.5 us | 29/30 (96.7%) | 0.983 | 10/10 (100%) |
| `rust-bitmask-top8` | Rust `nucleo-matcher`, L1 `u32` bitmask, structural bonus, bounded top-8 | 473.6 KiB | 2.69 MiB | 7.18 ms | 2.3 us | 47.5 us | 29/30 (96.7%) | 0.983 | 10/10 (100%) |
| `blood-v0` | Blood `pkg/fuzzy`, linear scan, bounded top-8 | 454.2 KiB | 2.05 MiB | 5.19 ms | 16.2 us | 27.2 us | 26/30 (86.7%) | 0.905 | 10/10 (100%) |
| `blood-v1` | Blood `pkg/fuzzy`, structural bonus, bounded top-8 | 454.2 KiB | 2.05 MiB | 4.54 ms | 15.7 us | 28.6 us | 30/30 (100.0%) | 1.000 | 10/10 (100%) |
| `blood-v3` | Blood `pkg/fuzzy`, L1 `u32` bitmask, structural bonus, bounded top-8 | 454.2 KiB | 2.05 MiB | 4.45 ms | 2.1 us | 21.9 us | 30/30 (100.0%) | 1.000 | 10/10 (100%) |
| `blood-v4` | Blood `pkg/fuzzy`, ordered-pair super-bitsets, CSR struct2, 4-tier exact pruning | 454.2 KiB | 2.05 MiB | 4.52 ms | 0.2 us | 4.4 us | 30/30 (100.0%) | 1.000 | 10/10 (100%) |

### Train and validation splits (27 positive, 3 negative each)

| Variant | Train p50 | Val p50 | Val p95 | Train Top-1 | Val Top-1 | Val MRR@8 | Val Neg Spec |
|---|---:|---:|---:|---:|---:|---:|---:|
| `rust-litecast` | 23.3 us | 35.0 us | 340.9 us | 23/27 (85.2%) | 21/27 (77.8%) | 0.849 | 3/3 (100%) |
| `rust-tuned` | 18.7 us | 20.7 us | 83.6 us | 23/27 (85.2%) | 21/27 (77.8%) | 0.849 | 3/3 (100%) |
| `rust-bitmask` | 1.8 us | 1.8 us | 83.6 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |
| `rust-bitmask-top8` | 1.8 us | 1.8 us | 40.2 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |
| `blood-v0` | 15.8 us | 15.4 us | 25.9 us | 23/27 (85.2%) | 22/27 (81.5%) | 0.872 | 3/3 (100%) |
| `blood-v1` | 15.7 us | 15.7 us | 29.5 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |
| `blood-v3` | 1.8 us | 1.6 us | 18.8 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |
| `blood-v4` | 0.2 us | 0.2 us | 2.3 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |

Between `blood-v4` and `rust-bitmask-top8`, Blood is 11.9x faster at Eval p50 (`0.19 us` vs `2.26 us`), 10.8x faster at Eval p95 (`4.39 us` vs `47.55 us`), 17.3x faster at Val p95 (`2.33 us` vs `40.20 us`), 19.4 KiB smaller (`454.2 KiB` vs `473.6 KiB`), 0.64 MiB lower in peak RSS (`2.05 MiB` vs `2.69 MiB`), and 2.66 ms faster in fresh-process cold start (`4.52 ms` vs `7.18 ms` via `/usr/bin/time -l`; `1.95 ms` vs `2.38 ms` via direct `os.wait4()`, with `0.42 ms` above `bloodcast --help`). Compared to `blood-v3`, `blood-v4` is 11.3x faster at Eval p50 (`0.19 us` vs `2.14 us`), 8.1x faster at Val p95 (`2.33 us` vs `18.83 us`), and 5.0x faster at Eval p95 (`4.39 us` vs `21.93 us`).

### Live 69k file search (`>` mode)

Matched A/B run on a live 69,290-entry `~/.local/state/bloodcast/files.bin` snapshot comparing the earlier linear `u32` mask scan against the indexed `FileIndex` (`pref2` and `init2` CSR tables, 64-wide character bitsets, topological directory prefiltering, and zero-allocation path reconstruction; 50 iterations per query, 14/14 top-1 parity):

| Query | Linear scan | Indexed `FileIndex` | Speedup |
|---|---:|---:|---:|
| `> pdf` | 627 us | 2 us | 313.5x |
| `> a` | 1,144 us | 5 us | 228.8x |
| `> inv` | 303 us | 4 us | 75.8x |
| `> invoice` | 118 us | 3 us | 39.3x |
| `> readme` | 316 us | 20 us | 15.8x |
| `> 2026` | 550 us | 38 us | 14.5x |
| `> bloodcast main` | 1,091 us | 102 us | 10.7x |
| `> doc pdf` | 1,990 us | 202 us | 9.9x |
| `> downloads invoice` | 1,010 us | 272 us | 3.7x |
| `> downloads/pdf` | 400 us | 204 us | 2.0x |
| 14-query median | 475 us | 34 us | 14.0x |

The one Top-1 difference on the 40-query suite (`30/30` vs `29/30`) is `mc`, where Blood scores `MonitorControl` at `587` over `Mission Control` at `585` and Rust scores `Mission Control` at `593` over `MonitorControl` at `589`.

An earlier `blood-v2` variant packed names into a flat buffer with `fuzzy.Matcher.scan_ascii_records` and a 220 KiB byte-offset lookup table. It regressed p95, fresh-process time, and binary size on this 2.1k corpus and was reverted in favor of `blood-v3` and `blood-v4`.

### v0.4.0 cross-repo eval and competitor head-to-head

Evaluated on commit `9518bcb` (Apple M4 Max, 16 cores, macOS 27.3, load ~21) across 3 interleaved alternating rounds against release builds of `saghen/frizbee` (ARM64 NEON, 1-thread and 8-thread), `helix-editor/nucleo` (Rust), and `jhawthorn/fzy` (C):

| Corpus | BloodCast `v0.4.0` (1t) | `frizbee` NEON 1t | `frizbee` NEON 8t | `nucleo` (Rust) | `fzy` (C) |
|---|---:|---:|---:|---:|---:|
| 2.1k launcher (40 q) | **0.23 us** (`0.22-0.23`) | 7.19 us | 35.47 us | 19.09 us | 66.53 us |
| 13k UE4 paths (20 q) | **4.44 us** (`4.17-4.87`) | 50.01 us | 86.69 us | 223.45 us | 404.97 us |
| 47k Steam titles (20 q) | **34.69 us** (`27.15-37.34`) | 352.94 us | 137.72 us | 1,561.14 us | 1,655.95 us |
| 69k live disk (`>` `FileIndex`, 13 q) | **37.56 us** (`36.48-40.73`) | 979.44 us | 298.41 us | 3,288.88 us | 6,671.00 us |

Tail note: on `47k_steam` non-prefix / non-word-start p95 queries, 8-thread NEON `frizbee` (`170.5 us`) remains faster than single-threaded BloodCast (`574.7 us`).

On the 60-case v2 cross-repo quality suite ([eval/v2_cases.json](eval/v2_cases.json), [eval/run_eval_v2.py](eval/run_eval_v2.py), 20 train / 20 val / 20 test covering Vicinae diacritics and ordering, Verve macOS NFD byte preservation, fzy pairwise invariants, noise-file downranking, Damerau-1 typos, and hard negatives):

- Baseline (`5b085a3`): `14/20 (70%)` train, `12/20 (60%)` val, `11/20 (55%)` test
- `v0.4.0` (`9518bcb`): `20/20 (100%)` train, `20/20 (100%)` val, `20/20 (100%)` test (`100%` negative specificity; original `eval/run_eval.py` guardrail unchanged at `30/30` Top-1, `10/10` Neg Spec, `0.2 us` p50, `4.0 us` p95, `502.6 KiB`, `2.06 MiB` RSS)
- Cold `bc_ui_init(0)` (5-round interleaved A/B): `92.52 ms` (`84.44-113.32`) -> `79.09 ms` (`72.81-84.17`), `WritingTools` loaded `True -> False`, init `phys_footprint` `15.19 -> 14.31 MiB`, live `BloodCast.app` footprint `33 MB -> 26 MB`.
- An intermediate `v4` `FileIndex` expansion (`+650` LOC, `+32 KiB`) only gained `1.07x` median while regressing 6 single-term queries (`> 2026`, `> readme`) and was reverted before `v0.4.0`.

## CLI usage

```bash
./build.sh
./blood/bloodcast --help
./blood/bloodcast --ui
./blood/bloodcast --live --query "gc"
./blood/bloodcast --record "app:/Applications/Ghostty.app"
./blood/bloodcast --corpus eval/corpus.tsv --frecency /tmp/frec.tsv --now 1798145000 --query "gh"
```

## Run tests and benchmark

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
  --arm "blood-v3=blood/bloodcast::--mode::v3" \
  --arm "blood-v4=blood/bloodcast::--mode::v4"
```
