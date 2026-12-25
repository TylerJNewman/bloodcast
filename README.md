# BloodCast

BloodCast is a fast macOS launcher and Spotlight-free file search written in [Blood](https://github.com/anomalyco/blood) (`0.0.22`) with a thin AppKit bridge.

## What it does

- Scans macOS app folders directly without Spotlight and ranks results by fuzzy score, prefix/acronym match, and local frecency (`~/.local/state/bloodcast/frecency.tsv`).
- Searches user files when you type `>` (or choose `Search Files`) using a background walker that caches to `~/.local/state/bloodcast/files.bin` (`0600`) and refreshes `Desktop` and `Downloads` asynchronously on open. Supports slash paths (`> downloads/pdf`), space-separated folder and filename terms in any order (`> downloads invoice` or `> invoice downloads`), and acronyms (`> lphl`).
- Browses any directory live when you type `~/` or `/`.
- Includes built-in window tiling commands, `Cmd+Y` Quick Look previews, Finder reveal, and live-reloaded user config (`~/.config/bloodcast/config.tsv`) for themes, hotkeys, extra folders, and custom commands, with zero network requests.

## Basic metrics

Measured on Apple M4 Max (macOS 27.3, 2,178-entry corpus, commit `7f72e48`) against the fastest matched Rust baseline (`nucleo-matcher`, bitmask + top-8):

| Metric | BloodCast | Rust baseline |
|---|---:|---:|
| Binary size (stripped CLI) | 454.2 KiB | 473.6 KiB |
| Peak memory (CLI) | 2.05 MiB | 2.69 MiB |
| Cold start (`os.wait4` / `/usr/bin/time`) | 1.95 ms / 4.52 ms | 2.38 ms / 7.18 ms |
| Search latency (Eval p50 / p95) | 0.19 us / 4.39 us | 2.26 us / 47.55 us |
| Eval Top-1 accuracy (30 queries) | 30/30 (100%) | 29/30 (96.7%) |

In UI mode across 69k real files, `>` file search runs at `34 us` median (`2-5 us` for common prefix queries like `> pdf` and `> inv`, `102-272 us` for folder+file queries like `> bloodcast main` and `> downloads invoice`). `BloodCast.app` idles at ~24 MiB physical memory and 0% CPU, with ~1 ms warm `Desktop` and `Downloads` refreshes. See [BENCHMARKS.md](BENCHMARKS.md) for the full 8-arm suite, 69k file-search table, and reproducible commands.

## Install on macOS

Requires Apple Silicon and macOS 15 or later.

### Homebrew Cask (recommended)

Clears the Gatekeeper quarantine attribute automatically (no manual `xattr` step):

```bash
brew tap TylerJNewman/bloodcast https://github.com/TylerJNewman/bloodcast
brew install --cask TylerJNewman/bloodcast/bloodcast
```

### Prebuilt release zip

Download `BloodCast-v0.3.0-macos-arm64.zip` from [GitHub Releases](https://github.com/TylerJNewman/bloodcast/releases). The archive is ad-hoc signed and not notarized:

```bash
unzip BloodCast-v0.3.0-macos-arm64.zip -d ~/Applications/
xattr -dr com.apple.quarantine ~/Applications/BloodCast.app
open ~/Applications/BloodCast.app
```

### Build from source

Requires [Blood](https://github.com/anomalyco/blood) (`0.0.22`):

```bash
git clone https://github.com/TylerJNewman/bloodcast.git
cd bloodcast
./install-app.sh
```

`install-app.sh` builds `~/Applications/BloodCast.app`, installs a `RunAtLoad` LaunchAgent, and starts BloodCast in the background. Pass `--no-launch-agent` or `--no-open` to skip either step.

To use `Cmd+Space` when Spotlight already holds it, disable Show Spotlight search under System Settings, Keyboard, Keyboard Shortcuts, Spotlight. Window commands require Accessibility permission under System Settings, Privacy & Security, Accessibility.

## Customize

Press `Cmd+,` in BloodCast, run `Edit Config`, or choose **Edit Config...** from the menu bar icon. BloodCast creates a commented `~/.config/bloodcast/config.tsv` and opens it in your default text editor. Saving the file applies changes automatically (or press `Cmd+R`):

```tsv
# Global shortcut: cmd+space, opt+space, ctrl+space, cmd+shift+space, opt+k, none
hotkey	opt+space

# Theme preset: blood (default), slate, midnight, amber, emerald, light
theme	slate

# Optional hex color overrides (#RRGGBB)
# accent	#60a5fa
# bg	#121a2c

# Search box placeholder and panel width in pixels (480 to 960)
placeholder	Launch
width	680

# Extra folders to index for `>` file search, and extra directory names to skip
folder	~/Work
skip	.venv
# default_folders	off

# Custom commands (tab-separated): open (URL or path) or shell
cmd	GitHub	open	https://github.com
cmd	Notes	open	~/Documents/Notes
cmd	Sleep Display	shell	pmset displaysleepnow
```

## Shortcuts

| Shortcut | Action |
|---|---|
| `Cmd+Space` (fallback `Option+Space`) | Toggle BloodCast |
| `Up` / `Down` or `Ctrl+P` / `Ctrl+N` | Move selection |
| `Return` | Open app, file, folder, or command |
| `>` | Search files |
| `~/` or `/` | Browse folders live |
| `Tab` | Drill into folder or enter `Search Files` |
| `Cmd+Y` | Quick Look preview |
| `Cmd+Return` or `Cmd+Shift+O` | Reveal in Finder |
| `Cmd+Shift+C` | Copy path |
| `Cmd+1` to `Cmd+8` | Jump to row |
| `Cmd+R` | Refresh apps, files, and config |
| `Cmd+,` | Edit config (`~/.config/bloodcast/config.tsv`) |
| `Esc` / `Cmd+Q` | Clear or close / Quit |

## License

[MIT](LICENSE)
