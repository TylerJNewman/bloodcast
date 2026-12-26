# Claret

Claret (called BloodCast until v0.7.0) is a fast macOS launcher and Spotlight-free file search written in [Blood](https://github.com/anomalyco/blood) (`0.0.22`) with a thin AppKit bridge.

<p align="center">
  <img src="docs/demo.gif" alt="Animated illustration of Claret: vsc finds Visual Studio Code, spotfy finds Spotify, left lists window commands, invoice lists files newest first" width="800" />
</p>

## What it does

- Scans macOS app folders directly without Spotlight and ranks results by fuzzy score, prefix/acronym match, diacritic and macOS NFD folding (while preserving raw NFD bytes), zero-cost Damerau-1 typo fallback, file search by whole words, short forms, months, kinds (`beach photo`) and folder names with the newest version first, noise-file downranking, local frecency (`~/.local/state/claret/frecency.tsv`), and query-conditioned selection memory (`~/.local/state/claret/query_history.tsv`).
- Opens and closes as a true nonactivating `NSPanel` (`canBecomeMainWindow = NO`, `animationBehavior = None`, outside-click global monitor, startup surface pre-warm, memoized row views) with zero macOS app activation switching, zero `[NSApp hide:nil]` handoff stalls, and a single atomic paint per open.
- Dismisses immediately on `Return` with async app launching, window commands, and background frecency and query-history writes so activation never stalls the UI. Reopening within 10 seconds after blur or hotkey toggle resumes the last query selected for instant overwrite (`resume_secs` in config, `0` to disable).
- Finds apps by the name macOS shows and by the names they also go by, so a renamed app still turns up under its old name (`cursor` and `grok build` both find Grok Build).
- Switches between apps: running apps have a dot beside their icon, and the app you used before the current one is first in the list, so opening Claret and pressing `Return` goes back to it.
- Shows up to three matching files under the apps once you type three characters.
- Searches user files when you type `>` (or choose `Search Files`) using a background walker that caches to `~/.local/state/claret/files.bin` (`0600`) and refreshes `Desktop` and `Downloads` asynchronously on open. Supports diacritics, macOS NFD paths, Damerau-1 typo fallback, noise-file downranking, slash paths (`> downloads/pdf`), space-separated folder and filename terms in any order (`> downloads invoice` or `> invoice downloads`), and acronyms (`> lphl`).
- Browses any directory live when you type `~/` or `/`.
- Opens a file with any app that can read it, and quits running apps, from `Cmd+K`.
- Has 10 looks to choose from, each a symbol with a matching color: type `look` and press `Return`.
- Runs everyday Mac commands: `Sleep`, `Start Screen Saver`, and `Toggle Dark Mode`.
- Comes back and says what went wrong when an app or file can't be opened.
- Includes built-in window tiling commands, `Cmd+Y` Quick Look previews, Finder reveal, and live-reloaded user config (`~/.config/claret/config.tsv`) for themes, hotkeys, extra folders, and custom commands, with zero network requests.

## Basic metrics

Measured on Apple M4 Max (macOS 27.3, commit `9518bcb`) in interleaved head-to-head runs against release builds of `saghen/frizbee` (ARM64 NEON, 1-thread and 8-thread), `helix-editor/nucleo` (Rust), and `jhawthorn/fzy` (C):

| Corpus | Claret (1 thread) | `frizbee` NEON 1t | `frizbee` NEON 8t | `nucleo` (Rust) | `fzy` (C) |
|---|---:|---:|---:|---:|---:|
| 2.1k launcher (`eval/corpus.tsv`, 40 q) | **0.23 us** | 7.19 us | 35.47 us | 19.09 us | 66.53 us |
| 13k UE4 paths (20 q) | **4.44 us** | 50.01 us | 86.69 us | 223.45 us | 404.97 us |
| 47k Steam titles (20 q) | **34.69 us** | 352.94 us | 137.72 us | 1,561.14 us | 1,655.95 us |
| 69k real files (`>` `FileIndex`, 13 q) | **37.56 us** | 979.44 us | 298.41 us | 3,288.88 us | 6,671.00 us |

On the stripped CLI (`502.6 KiB`, `2.06 MiB` peak RSS, `5.81 ms` fresh process), Claret scores `30/30 (100%)` Top-1 and `10/10 (100%)` negative specificity on the 40-query regression suite (`0.2 us` p50 / `4.0 us` p95), and `60/60 (100%)` across the v2 cross-repo quality suite (diacritics, macOS NFD, ordering invariants, multi-term, noise files, Damerau-1 typos, and hard negatives). `Claret.app` idles at `26 MB` physical footprint and `0.0%` CPU without loading `WritingTools`. See [BENCHMARKS.md](BENCHMARKS.md) for the full 8-arm suite, v2 hill-climb trajectory, and reproducible commands.

## Install on macOS

Requires Apple Silicon and macOS 15 or later.

### Homebrew Cask (recommended)

Clears the Gatekeeper quarantine attribute automatically (no manual `xattr` step):

```bash
brew tap TylerJNewman/claret https://github.com/TylerJNewman/claret
brew install --cask TylerJNewman/claret/claret
```

### Prebuilt release zip

Download `Claret-v0.9.0-macos-arm64.zip` from [GitHub Releases](https://github.com/TylerJNewman/claret/releases). The archive is ad-hoc signed and not notarized:

```bash
unzip Claret-v0.9.0-macos-arm64.zip -d ~/Applications/
xattr -dr com.apple.quarantine ~/Applications/Claret.app
open ~/Applications/Claret.app
```

### Build from source

Requires [Blood](https://github.com/anomalyco/blood) (`0.0.22`):

```bash
git clone https://github.com/TylerJNewman/claret.git
cd claret
./install-app.sh
```

`install-app.sh` builds `~/Applications/Claret.app`, installs a `RunAtLoad` LaunchAgent, and starts Claret in the background. Pass `--no-launch-agent` or `--no-open` to skip either step.

If Spotlight already uses `Cmd+Space`, Claret opens with `Option+Space` instead, and says so on its opening screen. To use `Cmd+Space`, disable Show Spotlight search under System Settings, Keyboard, Keyboard Shortcuts, Spotlight, then press `Cmd+R` in Claret. The first time you use `Toggle Dark Mode`, macOS asks whether Claret may control System Events. Window commands require Accessibility permission under System Settings, Privacy & Security, Accessibility.

## Customize

To change the key that opens Claret, type `shortcut`, press `Return`, and press the new keys. Claret refuses keys that other apps rely on, such as `Cmd+C`.

To change the symbol and color, type `look`, press `Return`, and pick one. It changes right away.

For everything else, press `Cmd+,` in Claret, run `Edit Config`, or choose **Edit Config...** from the menu bar icon. Claret creates a commented `~/.config/claret/config.tsv` and opens it in your default text editor. Saving the file applies changes automatically (or press `Cmd+R`):

```tsv
# Global shortcut: cmd+space, opt+space, ctrl+space, cmd+shift+space, opt+k, none
hotkey	opt+space

# Symbol and color: claret (default), water, rain, sun, honey, leaf, ember, moon, blossom, pearl
# With a theme below, the look keeps its symbol and color and the theme sets the background.
# An accent color below replaces the look's color.
look	claret

# Theme preset: blood (default), slate, midnight, amber, emerald, light
theme	slate

# Optional hex color overrides (#RRGGBB)
# accent	#60a5fa
# bg	#121a2c

# Search box text, panel width in pixels (480 to 960), and query resume window in seconds (0 disables)
placeholder	Launch
width	680
resume_secs	10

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
| `Cmd+Space` (fallback `Option+Space`) | Toggle Claret |
| `Up` / `Down` or `Ctrl+P` / `Ctrl+N` | Move selection |
| `Return` | Open or switch to app, or open file, folder, or command. While browsing, go into a folder. With no match, search in Finder |
| `>` | Search files |
| `~/` or `/` | Browse folders live, scrolling past the first eight |
| `Tab` / `Shift+Tab` | Go into a folder, or back up |
| `Cmd+K` | List everything you can do with the selected row |
| `Cmd+Y` | Quick Look preview |
| `Cmd+Return` or `Cmd+Shift+O` | Reveal in Finder |
| `Cmd+C` | Copy the file or folder itself |
| `Cmd+Shift+C` | Copy path |
| `Cmd+1` to `Cmd+8` | Jump to row |
| `Cmd+R` | Refresh apps, files, and config |
| `Cmd+,` | Edit config (`~/.config/claret/config.tsv`) |
| `Esc` | Clear or close |
| `Cmd+W` / `Cmd+Q` | Close the window. Claret keeps running; quit it from the menu bar icon |

Type `help` or `?` to see how to use Claret.

## License

[MIT](LICENSE)
