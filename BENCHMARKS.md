# BloodCast benchmarks and architecture

This document holds the full 8-arm benchmark methodology, query and ranking specification, provenance hashes, and reproducible test commands for BloodCast.

## Architecture notes

- The stripped CLI and launcher binary links only `libSystem.B.dylib`, loading the Objective-C AppKit and file-walker bridge (`libbloodcast_ui.dylib`) via `dlopen` only in `--ui` mode.
- App discovery reads `/Applications`, `/System/Applications`, `/System/Applications/Utilities`, `/Applications/Utilities`, and `~/Applications` directly, without Spotlight (`mdfind`).
- File indexing walks `~`, `Desktop`, `Downloads`, `Documents`, `Pictures`, `Movies`, `Music`, `Projects`, `Developer`, `code`, and iCloud Drive on a background `QOS_CLASS_UTILITY` queue using `openat` with `O_NOFOLLOW_ANY`. Package bundles (`.app`, `.photoslibrary`, `.xcodeproj`, and similar directories) are stored as single files instead of descended. The snapshot is saved atomically (`0600`) to `~/.local/state/bloodcast/files.bin`, and opening the panel triggers an async depth-1 `Desktop` and `Downloads` scan on `QOS_CLASS_USER_INITIATED`.
- Activation history lives in `~/.local/state/bloodcast/frecency.tsv`. The frecency boost is `0` when `count == 0`, otherwise `min(floor(ln(count + 1) * 60) + recency_tier, 400)` with recency tiers `0d = +120`, `1-2d = +80`, `3-6d = +50`, `7-29d = +20`, and `30+d = 0`.
- Frecency writes take an exclusive lock on `<path>.lock`, keep `last_ts = max(prev.last_ts, now_ts)`, sync a unique `CreateNew` temp file with `Fs.sync(..., Ordered)`, and replace via `rename`. Loading rejects missing explicit files, unreadable files, duplicate IDs, malformed rows, zero counts, and control characters without altering existing files.

## Query and ranking

All variants except `rust-litecast` use literal multi-term fuzzy matching with ASCII case folding and ASCII whitespace normalization (` `, `\t`, `\n`, `\r` collapse to a single space). Punctuation (`!`, `^`, `$`, `'`) is matched literally. `rust-litecast` keeps `nucleo-matcher`'s `Pattern::parse` syntax as a baseline.

The benchmark tests two ranking families:

- Base fuzzy (`rust-tuned`, `blood-v0`) adds kind bias (`app = +100`, `cmd = +110`, `file = 0`) and frecency boost to the fuzzy score.
- Structural (`rust-bitmask`, `rust-bitmask-top8`, `blood-v1`, `blood-v3`, `blood-v4`) adds kind bias (`app = +100`, `cmd = +100`, `file = 0`), frecency boost, and one of two mutually exclusive bonuses. A case-insensitive prefix match against the normalized query adds `+260`, plus `+180` on exact length match. Otherwise, a single-term ASCII acronym prefix match of at least 2 bytes against word initials, CamelCase capitals, or 2-3 letter uppercase words adds `+320`, plus `+120` on exact acronym match (`lms` matches `LM Studio`, `pdfe` matches `PDF Expert`). Acronym extraction is disabled on names containing non-ASCII bytes.

`blood-v4` produces the exact same top-8 `(id, name, score)` rankings as unpruned `blood-v1` (verified with 0 mismatches across 1,350 differential queries and 101 single-query streaming parity checks). It splits entries into a frecency-sorted `hot` tier (apps, commands, frecent entries, non-ASCII names) and a tie-break-sorted `cold` tier (zero-frecency ASCII files), uses 64-wide ordered-pair bitsets with single-`u64` super-bitsets, CSR 2-byte prefix and acronym tables for structural cutoff skips, exact 4-tier boundary branch-and-bound against `pkg/fuzzy` score ceilings, reusable query scratch buffers, and a single-pass streaming scanner for one-shot `--corpus --query` invocations.

`blood-v3`, `blood-v4`, and `rust-bitmask-top8` share structural bonuses, bounded top-8 insertion, and tie-breaking by score descending, name length ascending, name ascending, target ascending, and ID ascending. The fuzzy matchers (`pkg/fuzzy` in Blood and `nucleo-matcher` in Rust) and their Unicode matching still differ. For example, `cafeine` matches `Caféine` in Rust (`Normalization::Smart`) and does not match in Blood.

Entries use stable IDs (`app:<path>`, `cmd:<name>`, `file:<path>`). Corpus files require three tab-separated columns with kind `app`, `cmd`, or `file` and no control bytes below `0x20` or equal to `0x7f`.

## Benchmark results

Measured on clean commit `cbaf94f10bbc7b70b31af7d74d8089cbe000f5f0` (`git_dirty: false`) on Apple M4 Max (16 cores), macOS 27.3 (Build `26C62`), Blood `0.0.22` (`#609f4152`, `--release --opt=s --lto=full`), and Rust `1.96.0` (`ac68faa20`).

- Blood binary SHA-256: `c599b09daf186839cbe9144441cd00bc174d13354ef131c111c03f51bb10e393`
- Rust binary SHA-256: `9ea14d5ee478e7907a0539dcb046624cf419762b9affa188309cd0983a17af4b`
- Corpus ([eval/corpus.tsv](eval/corpus.tsv), SHA-256 `11570490...`): 2,178 entries (157 apps, 18 commands, 16 hand-authored synthetic files, 3 accented Unicode files, and 1,984 sequentially numbered synthetic filenames) with 20 seeded frecency rows ([eval/frecency.tsv](eval/frecency.tsv)).

Each query ran for 5 alternating-order passes of 200 timed iterations (1,000 runs per query) after 2 warm-ups. Reported `p50` and `p95` values are percentiles across per-query medians in each split, so on the 40-query suite `p95` is the 38th sorted query median rather than per-call tail latency. Fresh-process time and peak RSS are medians across 7 runs of `/usr/bin/time -l`. Sizes use `KiB` (1,024 bytes) and `MiB` (1,048,576 bytes). `MRR@8` truncates at 8 returned hits, and ranked `(id, name, score)` tuples are verified identical across all 5 passes.

[eval/queries_test.json](eval/queries_test.json) contains 30 positive and 10 negative queries disjoint from `train` and `val`. Three search queries (`x02` `Go Chrome`, `x36` `goo !z`, and `x37` `!z`) also appear in unit tests, so this split is a fixed evaluation and regression suite rather than a blind holdout. Excluding `x36` and `x37`, all eight variants score `8/8 (100%)` on the remaining negative queries.

### Fixed evaluation and regression suite (30 positive, 10 negative)

| Variant | Engine and control | Binary | Peak RSS | Fresh-proc | Eval p50 | Eval p95 | Eval Top-1 | Eval MRR@8 | Eval Neg Spec |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `rust-litecast` | Rust `nucleo-matcher`, `Pattern::parse`, per-query `Matcher::new`, full sort | 473.6 KiB | 2.70 MiB | 5.57 ms | 23.9 us | 108.2 us | 24/30 (80.0%) | 0.830 | 8/10 (80%) |
| `rust-tuned` | Rust `nucleo-matcher`, pre-alloc and `Utf32String`, literal terms, full sort | 473.6 KiB | 2.69 MiB | 5.39 ms | 19.3 us | 78.3 us | 26/30 (86.7%) | 0.896 | 10/10 (100%) |
| `rust-bitmask` | Rust `nucleo-matcher`, L1 `u32` bitmask, structural bonus, full sort | 473.6 KiB | 2.69 MiB | 5.20 ms | 2.1 us | 75.2 us | 29/30 (96.7%) | 0.983 | 10/10 (100%) |
| `rust-bitmask-top8` | Rust `nucleo-matcher`, L1 `u32` bitmask, structural bonus, bounded top-8 | 473.6 KiB | 2.69 MiB | 5.32 ms | 2.1 us | 44.2 us | 29/30 (96.7%) | 0.983 | 10/10 (100%) |
| `blood-v0` | Blood `pkg/fuzzy`, linear scan, bounded top-8 | 438.2 KiB | 2.03 MiB | 4.62 ms | 14.2 us | 23.7 us | 26/30 (86.7%) | 0.905 | 10/10 (100%) |
| `blood-v1` | Blood `pkg/fuzzy`, structural bonus, bounded top-8 | 438.2 KiB | 2.03 MiB | 4.57 ms | 14.2 us | 26.1 us | 30/30 (100.0%) | 1.000 | 10/10 (100%) |
| `blood-v3` | Blood `pkg/fuzzy`, L1 `u32` bitmask, structural bonus, bounded top-8 | 438.2 KiB | 2.03 MiB | 4.41 ms | 1.8 us | 18.9 us | 30/30 (100.0%) | 1.000 | 10/10 (100%) |
| `blood-v4` | Blood `pkg/fuzzy`, ordered-pair super-bitsets, CSR struct2, 4-tier exact pruning | 438.2 KiB | 2.03 MiB | 4.44 ms | 0.2 us | 3.7 us | 30/30 (100.0%) | 1.000 | 10/10 (100%) |

### Train and validation splits (27 positive, 3 negative each)

| Variant | Train p50 | Val p50 | Val p95 | Train Top-1 | Val Top-1 | Val MRR@8 | Val Neg Spec |
|---|---:|---:|---:|---:|---:|---:|---:|
| `rust-litecast` | 21.8 us | 23.3 us | 85.8 us | 23/27 (85.2%) | 21/27 (77.8%) | 0.849 | 3/3 (100%) |
| `rust-tuned` | 17.7 us | 19.1 us | 76.7 us | 23/27 (85.2%) | 21/27 (77.8%) | 0.849 | 3/3 (100%) |
| `rust-bitmask` | 1.6 us | 1.6 us | 74.7 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |
| `rust-bitmask-top8` | 1.6 us | 1.6 us | 37.3 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |
| `blood-v0` | 13.7 us | 13.4 us | 22.9 us | 23/27 (85.2%) | 22/27 (81.5%) | 0.872 | 3/3 (100%) |
| `blood-v1` | 13.8 us | 13.5 us | 25.3 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |
| `blood-v3` | 1.5 us | 1.4 us | 16.2 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |
| `blood-v4` | 0.2 us | 0.2 us | 2.2 us | 27/27 (100.0%) | 26/27 (96.3%) | 0.982 | 3/3 (100%) |

Between `blood-v4` and `rust-bitmask-top8`, Blood is 12.2x faster at Eval p50 (`0.17 us` vs `2.08 us`), 12.0x faster at Eval p95 (`3.69 us` vs `44.16 us`), 17.3x faster at Val p95 (`2.15 us` vs `37.27 us`), 35.4 KiB smaller (`438.2 KiB` vs `473.6 KiB`), 0.66 MiB lower in peak RSS (`2.03 MiB` vs `2.69 MiB`), and 0.88 ms faster in fresh-process cold start (`4.44 ms` vs `5.32 ms` via `/usr/bin/time -l`; `1.55 ms` vs `2.31 ms` via direct `os.wait4()`, with `0.22 ms` above `bloodcast --help`). Compared to `blood-v3`, `blood-v4` is 10.8x faster at Eval p50 (`0.17 us` vs `1.84 us`), 7.5x faster at Val p95 (`2.15 us` vs `16.23 us`), and 5.1x faster at Eval p95 (`3.69 us` vs `18.87 us`).

The one Top-1 difference on the 40-query suite (`30/30` vs `29/30`) is `mc`, where Blood scores `MonitorControl` at `587` over `Mission Control` at `585` and Rust scores `Mission Control` at `593` over `MonitorControl` at `589`.

An earlier `blood-v2` variant packed names into a flat buffer with `fuzzy.Matcher.scan_ascii_records` and a 220 KiB byte-offset lookup table. It regressed p95, fresh-process time, and binary size on this 2.1k corpus and was reverted in favor of `blood-v3` and `blood-v4`.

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
