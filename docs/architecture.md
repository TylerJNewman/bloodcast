# BloodCast Architecture Guide

BloodCast uses `/uncomplect` (Hickey complection, Ousterhout deep modules, Young one-week deletability, DDD boundaries, pure core + typed effects) and `/rat-stack-mode` (named system of record, single policy owner, bounded reads, honest outcomes, mechanical fences).

## Bounded contexts and paved path

Each concern has one named place. Do not braid concerns across layers.

| Context | Files | Allowed effects | Owns |
| --- | --- | --- | --- |
| Text folding & matching | `blood/fold.blood` | None (pure) | ASCII/Latin/NFD folding, masks, initials, noise penalties |
| App/command search | `blood/index.blood` | `std.sys.Fs` (load only) | `Index`, `blood-v4` CSR/bitset engine, streaming single query |
| File search | `blood/file_index.blood` | `std.sys.Fs` (load/dir browse) | `FileIndex`, `>` search, live `~/` and `/` browsing |
| User config | `blood/config.blood` | `std.sys.Fs` | `Config`, `config.tsv` parsing, `walk_sig` |
| Usage projections | `blood/frecency.blood` | `std.sys.Fs`, `std.sys.Clock` | `FrecencyStat`, `BoostLookup`, `QueryHistEntry`, CLI `--record` |
| Launcher lifecycle | `blood/launcher_machine.blood` | None (pure) | `LauncherState`, `LauncherEvent`, `LauncherEffect`, 10s resume, inline file rows, previous-app row order, `ItemAction`, `ActionCaps`, command icon IDs |
| Effectful UI shell | `blood/ui.blood`, `blood/main.blood` | `Fs`, `Clock`, `Stdio`, `MacUI` | Event decoding, effect interpretation, CLI entrypoint |
| macOS platform adapter | `blood/mac/bloodcast_abi.h`, `bloodcast_bridge.c`, `bc_*.m` | Cocoa/POSIX/AX | Single `bc_ui_api_t` vtable, nonactivating `NSPanel`, OS actions, app names and running apps (`bc_apps.m`), background walker, atomic disk writes |

## System of record

| Store | Path | Writer | Derived read models | Bounds & validation |
| --- | --- | --- | --- | --- |
| Config | `~/.config/bloodcast/config.tsv` | User (`ensure_config_file` creates template once) | `Config`, `walk_sig`, hotkey/theme | Max 32 folders, 64 skips, 256 commands; `resume_secs` `0..3600` |
| Frecency | `~/.local/state/bloodcast/frecency.tsv` | Exclusive `flock` + `bc_write_file_atomic` (`F_FULLFSYNC` + `rename`) or `record_frecency` | `BoostLookup`, `Entry.frecency_boost` | Rejects bytes `< 32` or `127`, duplicate IDs, zero counts; 16 MiB read bound |
| Query history | `~/.local/state/bloodcast/query_history.tsv` | `bc_ui_record_usage_async` (`bc_write_file_atomic`) | `QueryHistEntry` exact/prefix boost map | 500-row LRU cap, 128-byte normalized query, 4 MiB read bound |
| File snapshot | `~/.local/state/bloodcast/files.bin` | `bc_walker.m` via `bc_write_file_atomic` | `FileIndex` | `BCFI` v2 gated by `walk_sig`, `O_NOFOLLOW_ANY`, `0600` |

## Standing rules

1. **Keep the pure core pure.** Put UI state, timers, resume rules, command routing, and reload policy in `blood/launcher_machine.blood` with deterministic unit tests in `blood/bloodcast_tests.blood`.
2. **Zero domain policy in Objective-C.** `blood/mac/bc_panel.m` renders rows and capability bits (`BC_CAP_*`, icon IDs); never match command strings or query prefixes in `.m` files.
3. **One deep ABI seam.** All dynamic UI symbols cross a single `bc_ui_api(BC_UI_ABI_VERSION)` vtable lookup in `blood/mac/bloodcast_bridge.c`.
4. **Nonactivating open/close feel.** `BloodCastPanel` uses `NSWindowStyleMaskNonactivatingPanel`, `canBecomeMainWindow = NO`, `animationBehavior = NSWindowAnimationBehaviorNone`, startup surface pre-warm, memoized row views, and a deferred outside-click global monitor. Never call `[NSApp activateIgnoringOtherApps:YES]` on open or `[NSApp hide:nil]` on close. Emit `PresentPanel` before background checks.
5. **One atomic disk helper.** Route durable C writes through `bc_write_file_atomic` (`O_EXCL | O_NOFOLLOW`, `0600`, `F_FULLFSYNC`, `rename`) and increment `g_persist_errors` on failure.
6. **Zero headless UI linkage.** `otool -L blood/bloodcast` must link only `/usr/lib/libSystem.B.dylib`.
7. **Zero code comments and zero warnings.** Keep `blood/` free of `//` and `/*` comments and `blood lint` free of warnings, errors, and `silent_try_discard` advices.

## Verification gate

Run locally and verify green in `.github/workflows/ci.yml`:

```bash
./build.sh
(cd blood && "$HOME/.blood/bin/blood" lint)
python3 eval/test_concurrency.py blood/bloodcast
python3 eval/run_eval.py --passes 2 --iters 20 --include-test --arm blood-v4=blood/bloodcast::--mode::v4
python3 eval/run_eval_v2.py --variant check --passes 2 --skip-ui --no-report --flow-dir /tmp/bc-eval
ruby -c Casks/bloodcast.rb
```
