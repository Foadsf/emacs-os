# Emacs OS

**Emacs OS** is a hardware- and vendor-agnostic fork of GNU Emacs 30 designed as a self-contained digital workspace where you can live entirely inside one portable executable across both **GUI** and **TUI**.

Every GitHub Release ships dedicated single-file monolithic portable binaries for major platforms and architectures (`linux-x86_64`, `linux-aarch64`, `windows-x86_64`, `windows-arm64`, `macos-arm64`, `macos-x86_64`, `macos-universal`) verified with `SHA256SUMS`, requiring zero host installation (no Python, no Node, no package manager). macOS arm64, x86_64, and Universal 2 binaries are cross-compiled, portability-audited, and ad-hoc signed directly on Linux CI runners via Zig, `cargo-zigbuild`, pure-Python `macho.py`, and `rcodesign`.

## Capabilities

- **Unified Aesthetic GUI + TUI Shell (`lisp/emacs-os/`):**
  - Four curated semantic palettes (**Obsidian Dark**, **Alabaster Light**, **Nordic Slate**, **High Contrast**), warm **Night Light** filter, and live display scaling (`Ctrl+=` / `Ctrl+-` / `Ctrl+0`).
  - Intuitive **Windows 10 & Apple macOS** shortcuts out of the box (`Ctrl/Cmd+C/X/V/A/Z`, `Ctrl+Y`/`Cmd+Shift+Z` Redo, `Ctrl/Cmd+S/O/N/W/T/F/P/,/Q`, `Ctrl+H` Replace, `Ctrl/Cmd+K` Spotlight Command Palette with vertical fuzzy completion, `Esc` cancel, `F1` Shortcuts, `F11`/`Cmd+Ctrl+F` Fullscreen, `delete-selection-mode`, right-click context menus, smooth scrolling), plus 1-click toggle to classic **Emacs** or **Modal** bindings.
  - **8 Virtual Desktops** (`Alt+1..8`), top workspace bar with ISO week & live clock, window tiling presets (halves, thirds, 2x2 quarters, maximize, layout undo), and `Ctrl+Tab` quick switcher.
  - **Home Dashboard with 7 Live Widgets:** Clock & ISO Week, Calendar & Agenda, Weather (Bright Sky / DWD CC BY 4.0, 0.01 deg privacy rounding), Kanban Tasks, Mail, persistent Quick Note, and workspace-scoped System Telemetry.
- **Everyday Productivity Suite ("never leave"):**
  - **Visual File Explorer + Quick Look:** multi-select, non-destructive copy/move, rename & all-or-nothing bulk rename, 30-step Undo journal, safe ZIP compress/extract (zip-slip & size-bomb protected), Recycle Bin with restore.
  - **SQLite FTS5 BM25 Unified Search:** instant lexical indexing across plain text, code, Org/Markdown, and Office `.docx`/`.xlsx`/`.pptx` XML with `ext:` and `after:` filters.
  - **Kanban Tasks Board**, **Notes with Sealed Crash Recovery**, **Mail & ISO-Week Calendar**, **Web Browser & Added HTTPS Web Apps** (native WebView xwidgets in GUI when compiled, `eww` in TUI), **Interactive Terminal**, **Scientific Calculator & Engineering Unit Converter** (locale-aware numbers, length/area/volume/pressure/temperature/current density/roughness), **Smart Clipboard History** (25 entries, pin/delete/clear, in-memory only), **Action Center** (grouped alerts + Focus Assist), **Task Manager**, **Redacted Diagnostics Viewer**, **Portable FLOSS App Store** (HTTPS + SHA-256 verified), and **Natural-Language Assistant Drawer** (`Ctrl+Alt+C`) with mandatory Preview-Before-Write confirmation.
- **Zero-Dependency Embedded Rust Daemon & Portable Enclave (`emacs-os/daemon/`):**
  - Loopback JSON-RPC 2.0 on an ephemeral port secured by a per-launch 256-bit token and strict loopback `Host` header check; automatically terminates if the parent Emacs process exits.
  - Per-user isolated enclaves (`users/<slot>/`) with lock screen, fast user switching, ephemeral zero-trace wipe on sign-out, optional `policy.json`, and GitHub Releases self-update checks.
- **Surgical GNU Emacs 30 Fork (`src/emacs_os_core.c`):**
  - Keeps upstream C changes minimal for clean rebasing against `emacs-mirror/emacs`.
  - Adds `--print-version`, `(emacs-os-version)`, and `(emacs-os-runtime-info)` at the C level while preserving standard `-Q` and `--batch` behavior.

## Quick Start

Download the single portable binary for your platform from [Releases](https://github.com/Foadsf/emacs-os/releases):

```bash
# Linux / macOS
chmod +x emacs-os-<version>-linux-x86_64
./emacs-os-<version>-linux-x86_64          # Auto-selects GUI or TUI
./emacs-os-<version>-linux-x86_64 --tui    # Force rich 24-bit TUI
./emacs-os-<version>-linux-x86_64 --selftest
```

```powershell
# Windows
.\emacs-os-<version>-windows-x86_64.exe
.\emacs-os-<version>-windows-x86_64.exe --tui
.\emacs-os-<version>-windows-x86_64.exe --selftest
```

## Architecture & Build

Full MBSE decomposition, JSON-RPC interface specification, MoSCoW prioritization, and TaskJuggler schedule live in [`emacs-os/docs/ARCHITECTURE.md`](emacs-os/docs/ARCHITECTURE.md) and [`emacs-os/docs/project.tjp`](emacs-os/docs/project.tjp).

```bash
# 1. Run Rust daemon + launcher tests & hygiene gate
cargo test --manifest-path emacs-os/Cargo.toml
python3 emacs-os/tests/test_repo_hygiene.py

# 2. Build GNU Emacs 30 fork and run ERT integration tests
./autogen.sh && ./configure --prefix="$PWD/dist/prefix" --with-sqlite3 --with-gnutls --without-native-compilation
make -j"$(nproc)" && make install
EMACS_OS_DAEMON_BIN="$PWD/emacs-os/target/release/emacs-os-daemon" \
  ./dist/prefix/bin/emacs -Q --batch -l emacs-os/tests/emacs-os-tests.el -f ert-run-tests-batch-and-exit

# 3. Package single-file portable monolith
python3 emacs-os/scripts/package_monolith.py \
  --prefix "$PWD/dist/prefix" \
  --daemon "$PWD/emacs-os/target/release/emacs-os-daemon" \
  --output dist/emacs-os-portable
```

## License

GNU General Public License v3.0 or later (same as GNU Emacs).
