# BloodCast
- Follow `/uncomplect` and `/rat-stack-mode` for every change; full boundaries and system-of-record table live in [docs/architecture.md](docs/architecture.md).
- Keep UI lifecycle, resume timing, command routing, and row capabilities pure in `blood/launcher_machine.blood`, tested in `blood/bloodcast_tests.blood`.
- Keep `blood/mac/bc_panel.m` free of domain policy and focus-stealing calls (`activateIgnoringOtherApps`, `[NSApp hide:nil]`); all UI symbols cross one versioned `bc_ui_api_t` vtable in `blood/mac/bloodcast_bridge.c`.
- Route all C durable writes through `bc_write_file_atomic` (`F_FULLFSYNC` + atomic rename) and track failures honestly.
- Mechanical fences (single `dlsym`, zero ObjC domain strings, zero code comments, zero `blood lint` warnings/advices, `libSystem.B.dylib`-only CLI linkage, `60/60` v2 eval) are enforced in [.github/workflows/ci.yml](.github/workflows/ci.yml).
