# Emacs OS Architecture Specification

> Hardware- and vendor-agnostic portable GNU Emacs fork with a unified GUI/TUI workspace shell and monolithic single-file cross-platform executables.

## 1. Morphological Analysis (Solution Corridor)

Selected corridor from Step 1 CCA:

- **V1-B (Surgical C-Core Fork):** Track upstream GNU Emacs `emacs-30` (`emacs-mirror/emacs`) with minimal, guarded C modifications (`src/emacs_os_core.c` + minimal hooks) to preserve clean upstream rebasing.
- **V2-C (Dedicated Per-Platform Monolithic Packaging):** Platform-native single-file portable executables (`linux-x86_64`, `linux-aarch64`, `windows-x86_64`, `windows-arm64`, `macos-arm64`, `macos-x86_64`, `macos-universal`) with `SHA256SUMS`; macOS Universal 2 binaries are cross-compiled, audited, and ad-hoc signed on Linux runners via Zig + `cargo-zigbuild` + pure-Python `macho.py` + `rcodesign`.
- **V3-B (Native OS WebView + TUI Fallback):** GUI uses platform WebView (`WebKitGTK` / `WKWebView` / `WebView2` bridge) for modern web apps; TUI uses enhanced `eww` plus native protocol clients (IMAP/JMAP, CalDAV, CardDAV, Graph, Matrix).
- **V4-B (Embedded Static Rust Daemon):** Zero-dependency multi-threaded Rust service (`emacs-os-daemon`) embedded inside the monolith, communicating with Emacs over authenticated loopback JSON-RPC 2.0.
- **V5-B (Adaptive Unified Workspace Shell):** Modern tiled workspace shell with identical mental model in GUI and TUI: 8 virtual desktops, 7 desktop widgets, `Ctrl+K` command palette & unified search, CUA defaults + 1-click Emacs/Evil toggle, visual File Explorer + Quick Look, Kanban tasks, Mail/Calendar, Terminal, Calculator, Clipboard history, Action Center, and NL Assistant.
- **V6-B (Portable Per-User Enclave):** `<data-dir>/users/<slot>/` per-user isolation, ephemeral wipe at sign-out (opt-in OS keyring persistence), sealed crash-recovery drafts, Job Objects / process groups for child cleanup, and optional `policy.json`.
- **V7-A -> V7-B (Pre-dumped `emacs.pdmp` + CI AOT Native-Comp):** Fast startup (<250 ms) with zero runtime compiler shipped inside the binary.

---

## 2. MBSE Decomposition

### 2a. System Component Diagram

```mermaid
flowchart TB
    subgraph Monolith["Monolithic Portable Executable (per OS/Arch)"]
        Boot["Launcher Bootstrapper (Rust)\nSHA-256 self-verify & unpack cache"]
        EmacsCore["GNU Emacs 30 Fork (C + pdmp)\nGUI (Win32/NS/PGTK) + TUI (24-bit color)"]
        ShellElisp["Workspace Shell (lisp/emacs-os/*.el)\nWorkspaces, Dashboard, Palette, Apps, Theme"]
        Daemon["emacs-os-daemon (Static Rust)\nLoopback JSON-RPC 2.0 + 256-bit token"]
    end

    subgraph Data["Portable Per-User Enclave"]
        Enclave["users/<slot>/ (files, drafts, undo, recycle)"]
        SearchDB["SQLite FTS5 BM25 Index"]
        Policy["policy.json + widgets.json"]
        Keyring["OS Keyring (DPAPI / Keychain / Secret Service)"]
    end

    subgraph External["External Services & Portable Tools"]
        Cloud["Pluggable Providers (OIDC/OAuth2, IMAP/CalDAV/Graph/WebDAV)"]
        Weather["Open-Meteo (weather and places)"]
        Tools["SHA-256 Verified Portable Tool Catalog"]
        Releases["GitHub Releases (SHA256SUMS Self-Update)"]
    end

    Boot -->|sets EMACS_OS_ROOT & execs| EmacsCore
    EmacsCore -->|loads pre-dumped| ShellElisp
    ShellElisp <-->|HTTP/JSON-RPC 127.0.0.1:ephemeral + X-EmacsOS-Token| Daemon
    Daemon --> Enclave
    Daemon --> SearchDB
    Daemon --> Policy
    Daemon --> Keyring
    Daemon --> Cloud
    Daemon --> Weather
    Daemon --> Tools
    Daemon --> Releases
```

### 2b. Subsystem Responsibilities and Interface Contracts

| Subsystem | Single-Sentence Responsibility | Consumes | Produces |
|---|---|---|---|
| `emacs-os-launcher` | Extracts and SHA-256-verifies embedded Emacs + daemon payload into a content-addressed cache and launches GUI or TUI cleanly. | Embedded compressed bundle + CLI flags (`--tui`, `--print-version`, `--data-dir`, `--selftest`) | Running `emacs` process with portable env vars |
| `src/emacs_os_core.c` | Exposes portable root resolution, `--print-version`, and C-level runtime metadata to Emacs Lisp without breaking upstream compatibility. | `EMACS_OS_ROOT`, `EMACS_OS_DATA`, CLI args | `(emacs-os-version)`, `(emacs-os-runtime-info)` |
| `emacs-os-daemon` | Executes all blocking/async I/O (auth, sync, FTS5 search, file ops, undo, recovery, widgets, weather, policy, catalog, process supervision, NL intents, updates). | Authenticated JSON-RPC 2.0 over `127.0.0.1:<port>` (`X-EmacsOS-Token`) | JSON-RPC responses, NDJSON events, enclave state |
| `lisp/emacs-os/*` | Renders the unified GUI/TUI workspace shell, tiling/desktops, dashboard widgets, palette, everyday apps, and assistant drawer. | User input + async JSON-RPC responses from daemon | Visual GUI/TUI buffers, child-frames/HUDs, daemon RPC calls |

### 2c. Daemon JSON-RPC 2.0 Interface Contract

Transport: HTTP/1.1 `POST /rpc` on `127.0.0.1:<ephemeral_port>` (strict `Host` header loopback validation; rejects any request without exact `X-EmacsOS-Token: <64-hex>`). Startup prints a single JSON handshake line on `stdout`:

```json
{"port": 54321, "token": "<64-hex>", "version": "0.6.6", "pid": 12345}
```

End: with `--parent-pid <pid>` the daemon ends when its standard input or the parent Emacs ends. It then closes the web windows and wipes their temporary profile.

Console: on Windows, `emacs-os-daemon --console COLUMNS ROWS PROGRAM [ARGUMENT...]` is a process of its own for each terminal. It runs the program in a pseudoconsole, connects that to its standard input and output, and rewrites the output into the control sequences that `term.el` knows (`daemon/src/console.rs`, `lisp/emacs-os/emacs-os-console.el`). `ESC [ 8 ; ROWS ; COLUMNS t` in its input sets the size. The console and everything in it ends with the program, with the input, or with this process.

Core RPC Methods:

| Namespace | Methods | Error Contract |
|---|---|---|
| `system.*` | `system.health`, `system.metrics`, `system.policy.get`, `system.diagnostics.list`, `system.diagnostics.clear`, `system.update.check`, `system.update.stage` | `-32602` invalid params, `-32001` unauthorized, `-32010` policy blocked |
| `session.*` | `session.status`, `session.signin`, `session.lock`, `session.unlock`, `session.set_pin`, `session.switch`, `session.signout` | Locked sessions refuse `fs.*`, `search.*`, `archive.*`, `recovery.*` with `-32002` |
| `fs.*` | `fs.list`, `fs.find`, `fs.quicklook`, `fs.copy`, `fs.move`, `fs.rename`, `fs.bulk_rename`, `fs.mkdir`, `fs.delete_to_bin`, `fs.bin.list`, `fs.bin.restore`, `fs.bin.empty`, `fs.undo` | Rejects `..`, path traversal, symlink escapes, Windows reserved device names (`CON`, `NUL`, etc.), read-only mounts (`-32020`) |
| `archive.*` | `archive.list`, `archive.zip`, `archive.unzip` | Enforces max entry count (5000), max uncompressed size (256 MB), and zip-slip rejection |
| `search.*` | `search.index_rebuild`, `search.query` | Pure SQLite FTS5 BM25 lexical search with `ext:` / `after:` / `before:` filters; each query first reads the files that changed |
| `recovery.*` | `recovery.save_draft`, `recovery.list_drafts`, `recovery.discard_draft` | Per-user sealed drafts; auto-deleted on explicit save or sign-out |
| `widgets.*` | `widgets.get`, `widgets.save`, `widgets.places`, `widgets.weather` | Weather honors `policy.weather != "block"`, rounds lat/lon to 0.01 deg |
| `tasks.*` | `tasks.list`, `tasks.create`, `tasks.move`, `tasks.update`, `tasks.delete` | Kanban buckets + checklists persisted in enclave. Notes are ordinary files |
| `calendar.*` | `calendar.list`, `calendar.create`, `calendar.delete`, `calendar.import_ics` | Times are ISO 8601; a date alone is a whole day |
| `mail.*` | `mail.list`, `mail.search`, `mail.draft.save`, `mail.move`, `mail.delete`, `mail.set_flags`, `mail.save_attachment`, `mail.sync_imap`, `mail.send_smtp`, `mail.accounts.list`, `mail.accounts.save` | Sending needs `confirmed: true` |
| `auth.*`, `cloud.*` | `auth.status`, `auth.providers.*`, `auth.oauth.*`, `auth.webview.*`, `cloud.sync_all`, `cloud.drive.*`, `cloud.mail.send` | Tokens are kept encrypted; run in the background, so a slow server never blocks the shell |
| `tags.*`, `metadata.*` | `tags.add`, `tags.get`, `tags.list`, `tags.query`, `tags.remove`, `metadata.inspect`, `metadata.set`, `metadata.strip`, `metadata.undo` | Tags follow files that are moved or renamed |
| `pdf.*` | `pdf.inspect`, `pdf.page`, `pdf.search`, `pdf.edit`, `pdf.merge` | `pdf.page` draws a PNG of `width_px`; `render_kind` is `text` if it could not |
| `pictures.*`, `music.*`, `office.*` | `pictures.inspect`, `pictures.edit`, `music.*`, `office.doc.*`, `office.excel.*` | `tui_pixels` are rows of `rrggbb` pixels for half blocks |
| `webview.*` | `webview.open`, `webview.list`, `webview.close`, `webview.clear_session` | A window with a profile of its own |
| `calc.*` | `calc.eval` | Safe math expression + engineering unit converter (length, area, volume, pressure, temperature, current density, roughness) |
| `clipboard.*` | `clipboard.list`, `clipboard.push`, `clipboard.pin`, `clipboard.delete`, `clipboard.clear` | Bounded to 25 entries, in-memory only, wiped on sign-out |
| `apps.*` | `apps.catalog`, `apps.install`, `apps.webapps.*` | Programs for the terminal only: Emacs OS does not host the windows of other programs. HTTPS + SHA-256 mandatory |
| `assistant.*` | `assistant.query`, `assistant.confirm` | Deterministic offline intent parser; write intents require explicit `confirm_id` |

Tests: `emacs-os/tests/test_ui_contract.py` compares every call in the shell with the service, and `emacs-os/tests/emacs-os-tests.el` opens every view at 80 columns, presses buttons and compares the shortcuts with the list of `F1`.

---

## 3. MoSCoW Prioritization

| # | Requirement | Priority | Rationale |
|---|---|---|---|
| 1 | Public GNU Emacs 30 GitHub fork (`Foadsf/emacs-os`), zero vendor lock-in / private org references | M | Core project identity & upstream compatibility |
| 2 | Surgical C-core patch (`src/emacs_os_core.c`, portable `EMACS_OS_ROOT`, `--print-version`) | M | Required for monolithic relocation and verified updates |
| 3 | Embedded static Rust daemon (`emacs-os-daemon`) with authenticated loopback JSON-RPC, enclave isolation, FTS5 search, safe FS/undo/bin/zip, recovery drafts, Kanban tasks, calc/units, widgets, weather, policy, clipboard, catalog, NL assistant, and unit/integration tests | M | Keeps Emacs UI responsive and zero-dependency |
| 4 | Unified aesthetic GUI + TUI workspace shell (`lisp/emacs-os/*.el`): themes + night light + scaling, CUA/Emacs/Evil modes, 8 workspaces + tiling, 7-widget dashboard, `Ctrl+K` palette, File Explorer + Quick Look, Notes, Tasks Kanban, Mail/Calendar/Web/Terminal/Calc/Clipboard/TaskMan/Store/Settings, Notifications, Assistant drawer | M | Core "live digitally without leaving" user experience |
| 5 | Single-file monolithic portable launcher (`emacs-os-launcher`) with compile-time SHA-256 verification and `--selftest` | M | Delivers true one-file portable executable experience |
| 6 | Verified local build & automated test suite (Rust tests, Elisp ERT tests, GUI+TUI headless verification, repo hygiene scan) | M | Proof of working MVP before release |
| 7 | GitHub Actions cross-platform release pipeline (`linux-x64`, `linux-arm64`, `windows-x64`, `windows-arm64`, `macos-arm64`, `macos-x64`, `SHA256SUMS`) | M | Public fork releases for major OSes/architectures |
| 8 | Zero-Mac-runner macOS Universal 2 (`arm64` + `x86_64`) pipeline via Linux Zig + `cargo-zigbuild` + `macho.py` + `rcodesign` | M | Dedicated portable macOS executables built without proprietary Mac CI runners |
| 9 | Native Windows WebView2 C xwidget embedding inside Win32 frames | S | Rich in-frame browser on Windows (Linux/macOS use `xwidget-webkit` directly) |
| 10 | Live OAuth2 PKCE sync connectors (OneDrive/Google Drive/IMAP/CalDAV/Matrix) with real credentials | S | Pluggable adapters ready in daemon; live provider verification in Wave 2 |
| 11 | AOT native-compilation (`libgccjit`) baked into CI release bundles | C | Startup/runtime speed optimization beyond `pdmp` + byte-comp |
| 12 | Full OS hypervisor/MicroVM or host driver/Bluetooth/BitLocker management | W | Violates unprivileged hardware-agnostic portability |

---

## 4. Backward Planning

### 4a. Reverse Dependency Chain

```text
End Goal: Public Foadsf/emacs-os fork live with verified MVP, local portable monolith, and cross-platform CI release pipeline
  <- Full verification suite (Rust tests, ERT tests, hygiene scan, local binary smoke + GUI/TUI check, CI workflow live)
    <- GitHub Actions multi-OS/arch monolithic release pipeline (.github/workflows/ci.yml, release.yml)
      <- Monolithic portable launcher (emacs-os/launcher/) + local Emacs 30 build & packaging
        <- Unified GUI/TUI Workspace Shell (lisp/emacs-os/*.el) + ERT test suite
        <- Surgical GNU Emacs C-core patch (src/emacs_os_core.c + hooks)
        <- Embedded Rust async daemon (emacs-os/daemon/) + comprehensive Rust test suite
          <- MBSE Architecture & TaskJuggler Plan (emacs-os/docs/ARCHITECTURE.md, project.tjp)
            <- Fork emacs-mirror/emacs -> Foadsf/emacs-os (done)
```
