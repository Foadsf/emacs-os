# Emacs OS

**Emacs OS** is a hardware- and vendor-agnostic fork of GNU Emacs 30 designed as a self-contained digital workspace where you can live entirely inside one portable executable across both **GUI** and **TUI**.

Every GitHub Release ships one portable file for each of `linux-x86_64`, `linux-aarch64`, `windows-x86_64`, `windows-arm64`, `macos-arm64`, `macos-x86_64` and `macos-universal`, with `SHA256SUMS`. These files contain everything, Emacs included, and need no installation (no Python, no Node, no package manager). Up to v0.6.1, the Linux files needed GTK 3 and other libraries of a recent system, and the Windows files needed the Microsoft Visual C++ runtime. Up to v0.6.2, a double click on the Windows files failed on Windows Server 2022, and probably on every Windows before 11 24H2.

The files need no particular processor or graphics card. The Linux files are tested on emulated processors from 2003 (AMD Opteron) and 2006 (Intel Core 2) and on the one of the Raspberry Pi 3.

Web pages and sign-in open in windows of Emacs OS, not in your browser. On Linux they are drawn by WebKitGTK, which the files contain, without the graphics card; on macOS by the WebKit of the system; on Windows by an installed Edge, Chrome or Brave. On Linux 5.13 and later, the processes that run web pages cannot read your files. Fixes for the web engine on Linux come only with a new version of Emacs OS, and video and sound do not play in it.

The macOS files need macOS 13 or later. They are put together on Linux CI runners with Zig, `cargo-zigbuild`, `macho.py` and `rcodesign`, and contain the unchanged GNU Emacs 30.2 from [emacs-builds](https://github.com/jimeh/emacs-builds/releases/tag/Emacs-30.2) ([source](https://github.com/emacs-mirror/emacs/tree/emacs-30.2)) with the shell and the service of Emacs OS. The macOS files of v0.6.0 and earlier do not work.

## Capabilities

- **One shell in a window and in a terminal (`lisp/emacs-os/`).** Every view follows the size of its window: the rail shows names or only icons, columns appear where there is room, and panes sit side by side or replace each other.
  - Four themes (Obsidian, Alabaster, Nordic, High contrast), Night Light, and scaling with `Ctrl+=`, `Ctrl+-` and `Ctrl+0`.
  - The shortcuts of Windows and macOS (`Ctrl/Cmd+C/X/V/A/Z/Y/S/O/N/W/F`, `Ctrl+K` to search files, apps and commands, `Esc` to cancel). `F1` lists them all. Emacs and Vi keys can be chosen in Settings.
  - Up to 8 desktops (`Alt+1` to `Alt+8`) and window arrangements (halves, thirds, quarters).
- **Everyday work.**
  - **Files:** two panes, tags, copy, move, rename one or many, undo, ZIP archives, and a Recycle Bin.
  - **Search** in the text of files, including Word, Excel and PowerPoint documents.
  - **Mail** (Microsoft, Google, or any IMAP/SMTP server), **Calendar** with week numbers and `.ics` import, **Tasks** on a board, and **Notes** that survive a crash.
  - **PDF:** pages are drawn by the built-in renderer; rotate, reorder, extract and merge them. **Pictures:** crop, rotate, resize and convert; in a terminal they are drawn with colored half blocks. **Music**, **Office** documents to read, and **archives**.
  - **Web** pages in windows of Emacs OS, as text in a terminal. **Terminal**, **Calculator** with units, clipboard history, notifications, Task Manager, and a catalog of free programs for the terminal that are checked against their SHA-256 sums.
  - An **assistant** that understands simple requests without any server, and asks before it changes anything.
- **A service in Rust (`emacs-os/daemon/`)** does everything that takes time, so that the shell stays responsive. It listens on a loopback port with a new 256-bit token for every start, keeps a folder per account, and ends with Emacs. The weather comes from [Open-Meteo](https://open-meteo.com/) (CC BY 4.0), for a place that you choose, and only then.
- **GNU Emacs 30 with few changes in C** (`src/emacs_os_core.c`, and 24-bit color in the Windows console), so that new versions of Emacs can be merged. `emacs -Q` and `--batch` work as usual.

### Known limits

- On Windows, the terminal inside Emacs OS runs a shell without a console: commands work, but full-screen programs such as `vim` do not.
- Signing in to Microsoft uses the public client ID of Microsoft's own command line tools. Organizations can block it; Accounts accepts a client ID of your own. Google always needs your own client ID for Drive, Mail and Calendar.
- The PIN keeps people from the open workspace. It does not encrypt the files.

## Quick Start

Download the portable file for your platform from [Releases](https://github.com/Foadsf/emacs-os/releases):

```bash
# Linux; on macOS the same with macos-arm64 (Apple silicon), macos-x86_64 (Intel) or macos-universal
chmod +x emacs-os-<version>-linux-x86_64
./emacs-os-<version>-linux-x86_64          # A window, or the terminal without a display
./emacs-os-<version>-linux-x86_64 --tui    # Force the terminal version
./emacs-os-<version>-linux-x86_64 --selftest
```

```powershell
# Windows
.\emacs-os-<version>-windows-x86_64.exe
.\emacs-os-<version>-windows-x86_64.exe --tui
.\emacs-os-<version>-windows-x86_64.exe --selftest
```

The files are not signed by a registered publisher, so the system asks before the first start. On Windows, choose **More info**, then **Run anyway**. On macOS, try to start the file once, then choose **Open Anyway** in System Settings, Privacy & Security. The first start unpacks Emacs OS into a folder beside the file.

## Architecture & Build

Full MBSE decomposition, JSON-RPC interface specification, MoSCoW prioritization, and TaskJuggler schedule live in [`emacs-os/docs/ARCHITECTURE.md`](emacs-os/docs/ARCHITECTURE.md) and [`emacs-os/docs/project.tjp`](emacs-os/docs/project.tjp).

```bash
# 1. Run Rust daemon + launcher tests & hygiene gate
cargo test --manifest-path emacs-os/Cargo.toml
python3 emacs-os/tests/test_repo_hygiene.py
python3 emacs-os/tests/test_ui_contract.py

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
