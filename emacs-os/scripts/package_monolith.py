#!/usr/bin/env python3
"""Package a compiled GNU Emacs + emacs-os-daemon into a single-file monolithic portable executable."""
from __future__ import annotations

import argparse
import hashlib
import os
import pathlib
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile


def matching_pdmp(emacs: pathlib.Path, prefix: pathlib.Path) -> pathlib.Path:
    """Return the dump under PREFIX that belongs to EMACS.

    A build directory keeps the dumps of earlier builds, and Emacs starts only with its own: a dump
    begins with a magic of 16 bytes and the fingerprint, 32 bytes that the program contains too.
    """
    program = emacs.read_bytes()
    dumps = [p for p in prefix.rglob("*.pdmp") if p.is_file()]
    for dump in sorted(dumps, key=lambda p: ("bootstrap" in p.name, p.name != "emacs.pdmp", p.name)):
        with dump.open("rb") as f:
            head = f.read(48)
        if head.startswith(b"DUMPEDGNUEMACS") and head[16:48] in program:
            return dump
    raise FileNotFoundError(f"None of the {len(dumps)} dumps under {prefix} belongs to {emacs.name}; refusing to package it")


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _pe_imported_dlls(target: pathlib.Path, ucrt_bin: pathlib.Path) -> list[str]:
    """Return DLL basenames imported by a Windows PE binary using objdump/llvm-objdump or ldd."""
    for tool_name in ("llvm-objdump.exe", "objdump.exe"):
        tool = ucrt_bin / tool_name
        if tool.is_file():
            try:
                out = subprocess.check_output([str(tool), "-p", str(target)], text=True, errors="ignore")
                names = []
                for line in out.splitlines():
                    s = line.strip()
                    if s.startswith("DLL Name:"):
                        names.append(s.split(":", 1)[1].strip())
                if names:
                    return names
            except Exception:
                pass
    msys_root = ucrt_bin.parent.parent
    ldd = msys_root / "usr" / "bin" / "ldd.exe"
    if not ldd.exists():
        ldd = pathlib.Path(r"C:\msys64\usr\bin\ldd.exe")
    if not ldd.exists():
        return []
    env = os.environ.copy()
    env["PATH"] = f"{ucrt_bin};{env.get('PATH', '')}"
    try:
        out = subprocess.check_output([str(ldd), str(target)], text=True, env=env, errors="ignore")
    except Exception:
        return []
    names = []
    for line in out.splitlines():
        if "=>" not in line:
            continue
        rhs = line.split("=>", 1)[1].strip().split(" (")[0].strip()
        if rhs:
            names.append(pathlib.Path(rhs).name)
    return names


def collect_windows_dlls(emacs_bin: pathlib.Path, out_bin_dir: pathlib.Path, ucrt_bin: pathlib.Path | None) -> int:
    """Copy direct and Emacs dynamic-library runtime DLLs plus transitive deps into out_bin_dir."""
    if not ucrt_bin or not ucrt_bin.is_dir():
        raise FileNotFoundError(f"Windows toolchain bin directory not found: {ucrt_bin}")

    # Seed with emacs.exe plus optional dynamic DLLs Emacs loads via dynamic-library-alist.
    optional_globs = [
        "libsqlite3-*.dll", "libgnutls-*.dll", "libxml2-*.dll", "zlib1.dll",
        "libpng16-*.dll", "libjpeg-*.dll", "libtiff-*.dll", "libwebp-*.dll",
        "libwebpdemux-*.dll", "libwebpmux-*.dll", "libharfbuzz-*.dll", "liblcms2-*.dll",
        "librsvg-*.dll",
    ]
    queue: list[pathlib.Path] = [emacs_bin]
    seen: set[str] = set()
    copied = 0

    for pat in optional_globs:
        for dll in sorted(ucrt_bin.glob(pat)):
            if dll.is_file() and dll.name.lower() not in seen:
                seen.add(dll.name.lower())
                dst = out_bin_dir / dll.name
                shutil.copy2(dll, dst)
                queue.append(dst)
                copied += 1

    # Case-insensitive lookup map of DLLs available in ucrt_bin (ignores Windows System32 DLLs).
    avail = {p.name.lower(): p for p in ucrt_bin.glob("*.dll") if p.is_file()}

    while queue:
        target = queue.pop(0)
        for dll_name in _pe_imported_dlls(target, ucrt_bin):
            low = dll_name.lower()
            if low in seen:
                continue
            src = avail.get(low)
            if src is not None:
                seen.add(low)
                dst = out_bin_dir / src.name
                shutil.copy2(src, dst)
                queue.append(dst)
                copied += 1
    if copied == 0:
        raise RuntimeError(f"Bundled 0 runtime DLLs from {ucrt_bin}; refusing to emit broken Windows monolith")
    return copied


HELPERS = ("cmdproxy", "hexl", "movemail", "rcs2log")
TOOLS = ("emacsclient", "emacsclientw", "etags", "ctags", "ebrowse")


def stage_helpers(prefix: pathlib.Path, stage: pathlib.Path, ext: str) -> pathlib.Path:
    """Stage the programs Emacs runs (libexec) and the ones users run (bin).

    Emacs looks for its helpers in libexec/emacs/VERSION/CONFIGURATION, below
    the directory that holds bin.  On Windows cmdproxy is the shell of every
    M-x shell, compile and terminal, so a bundle without it is broken.
    """
    installed = [d for d in sorted(prefix.glob("libexec/emacs/*/*")) if d.is_dir()]
    if installed:
        rel, sources = installed[-1].relative_to(prefix), [installed[-1], prefix / "bin"]
    else:
        # A build tree; epaths.h has the directory name Emacs was built with.
        epaths = (prefix / "src" / "epaths.h").read_text(encoding="utf-8", errors="replace")
        m = re.search(r'#define PATH_EXEC ".*?(libexec/emacs/[^"]+)"', epaths)
        if not m:
            raise RuntimeError(f"PATH_EXEC not found in {prefix / 'src' / 'epaths.h'}")
        rel, sources = pathlib.Path(m[1]), [prefix / "lib-src", prefix / "nt"]
    dest = stage / rel
    dest.mkdir(parents=True, exist_ok=True)
    for names, target in ((HELPERS, dest), (TOOLS, stage / "bin")):
        for name in names:
            src = next((d / (name + e) for d in sources for e in (ext, "") if (d / (name + e)).is_file()), None)
            if src:
                shutil.copy2(src, target / src.name)
    if platform.system() == "Windows" and not (dest / "cmdproxy.exe").is_file():
        raise FileNotFoundError(f"cmdproxy.exe not found under {prefix}; shells would not start")
    print(f"Bundled helpers in {rel.as_posix()}: {', '.join(sorted(f.name for f in dest.iterdir()))}")
    return dest


def stage_runtime(
    prefix: pathlib.Path,
    daemon_bin: pathlib.Path,
    stage: pathlib.Path,
    ucrt_bin: pathlib.Path | None,
    source_root: pathlib.Path | None = None,
) -> None:
    bin_dir = stage / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    ext = ".exe" if platform.system() == "Windows" else ""

    # Copy emacs binary
    emacs_src = prefix / "bin" / f"emacs{ext}"
    if not emacs_src.exists():
        emacs_src = prefix / "src" / f"emacs{ext}"
    if not emacs_src.exists():
        raise FileNotFoundError(f"Compiled emacs binary not found under {prefix}")
    emacs_dst = bin_dir / f"emacs{ext}"
    shutil.copy2(emacs_src, emacs_dst)
    helpers = stage_helpers(prefix, stage, ext)
    strip_bin: pathlib.Path | str | None = None
    if platform.system() == "Windows":
        if ucrt_bin:
            for cand in ("llvm-strip.exe", "strip.exe"):
                if (ucrt_bin / cand).is_file():
                    strip_bin = ucrt_bin / cand
                    break
    else:
        strip_bin = shutil.which("strip")
    if strip_bin:
        programs = [emacs_dst, *(f for d in (bin_dir, helpers) for f in sorted(d.iterdir()) if f.is_file() and f != emacs_dst)]
        for program in programs:
            if program.read_bytes()[:2] != b"#!":  # rcs2log is a script
                subprocess.call([str(strip_bin), "--strip-debug", str(program)])

    # Copy pre-dumped *.pdmp (make install names it emacs-<fingerprint>.pdmp under libexec/)
    pdmp = matching_pdmp(emacs_dst, prefix)
    shutil.copy2(pdmp, bin_dir / "emacs.pdmp")
    print(f"Bundled pdmp: {pdmp.name} -> bin/emacs.pdmp ({pdmp.stat().st_size / (1024 * 1024):.2f} MiB)")

    # Copy emacs-os-daemon
    shutil.copy2(daemon_bin, bin_dir / f"emacs-os-daemon{ext}")

    # Copy lisp/ and etc/
    share_emacs = prefix / "share" / "emacs"
    lisp_candidates: list[pathlib.Path] = [share_emacs / "lisp"]
    if share_emacs.is_dir():
        lisp_candidates.extend(sorted(share_emacs.glob("*/lisp")))
    if source_root:
        lisp_candidates.append(source_root / "lisp")
    lisp_candidates.append(prefix / "lisp")
    lisp_src = next((p for p in lisp_candidates if p.is_dir() and (p / "emacs-os").is_dir()), None)
    if not lisp_src:
        lisp_src = next((p for p in lisp_candidates if p.is_dir()), None)
    if not lisp_src:
        raise FileNotFoundError(f"lisp/ directory not found under {prefix}")
    shutil.copytree(
        lisp_src,
        stage / "share" / "emacs" / "lisp",
        ignore=shutil.ignore_patterns("*.el~", "#*#", ".#*"),
    )
    eos_dir = stage / "share" / "emacs" / "lisp" / "emacs-os"
    if not any((eos_dir / cand).is_file() for cand in ("emacs-os-boot.el", "emacs-os-boot.el.gz", "emacs-os-boot.elc")):
        raise FileNotFoundError("lisp/emacs-os/emacs-os-boot.el(.gz/.elc) missing from staged monolith")
    # Ensure subdirs.el exists so EMACSLOADPATH discovers all lisp subdirectories portably.
    subdirs_dst = stage / "share" / "emacs" / "lisp" / "subdirs.el"
    if not subdirs_dst.exists():
        subdirs_dst.write_text(
            ";; Automatically generated for portable Emacs OS bundle\n"
            "(if (fboundp 'normal-top-level-add-subdirs-to-load-path)\n"
            "    (normal-top-level-add-subdirs-to-load-path))\n",
            encoding="utf-8",
        )

    etc_candidates: list[pathlib.Path] = [share_emacs / "etc"]
    if share_emacs.is_dir():
        etc_candidates.extend(sorted(share_emacs.glob("*/etc")))
    if source_root:
        etc_candidates.append(source_root / "etc")
    etc_candidates.append(prefix / "etc")
    etc_src = next((p for p in etc_candidates if p.is_dir() and (p / "DOC").exists()), None)
    if not etc_src:
        etc_src = next((p for p in etc_candidates if p.is_dir()), None)
    if etc_src:
        shutil.copytree(etc_src, stage / "share" / "emacs" / "etc")
    # Overlay generated etc/ artifacts (DOC, charsets/) from out-of-tree build dir if present
    if (prefix / "etc").is_dir() and (prefix / "etc").resolve() != (etc_src.resolve() if etc_src else None):
        shutil.copytree(prefix / "etc", stage / "share" / "emacs" / "etc", dirs_exist_ok=True)
    doc_dst = stage / "share" / "emacs" / "etc" / "DOC"
    if not doc_dst.exists() and (prefix / "etc" / "DOC").exists():
        doc_dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(prefix / "etc" / "DOC", doc_dst)

    # Copy Windows runtime DLLs if present
    if platform.system() == "Windows":
        n = collect_windows_dlls(emacs_dst, bin_dir, ucrt_bin)
        print(f"Bundled {n} runtime DLLs from {ucrt_bin}")
    elif platform.system() == "Darwin":
        n = collect_macos_dylibs(emacs_dst, stage / "lib")
        print(f"Bundled {n} non-system macOS dylibs")
    elif platform.system() == "Linux":
        collect_linux_runtime(emacs_dst, stage)
    refuse_host_runtime(bin_dir / f"emacs-os-daemon{ext}")


def refuse_host_runtime(program: pathlib.Path) -> None:
    """Fail when our own PROGRAM needs a C runtime that a clean system may not have, or lacks a random address."""
    data = program.read_bytes()
    if data[:2] == b"MZ" and re.search(rb"vcruntime\d+\.dll", data, re.I):
        raise RuntimeError(f"{program.name} needs vcruntime140.dll, which a clean Windows lacks; build with .cargo/config.toml")
    if data[:4] == b"\x7fELF" and re.search(rb"/ld-(linux|musl)[-\w]*\.so\.\d", data[:4096]):
        raise RuntimeError(f"{program.name} is linked dynamically; build it for a *-linux-musl target")
    if data[:4] == b"\x7fELF" and data[16] != 3:  # ET_DYN
        raise RuntimeError(f"{program.name} always loads at the same address; see emacs-os/scripts/static-pie-cc.sh")


def collect_linux_runtime(emacs_bin: pathlib.Path, stage: pathlib.Path) -> None:
    """Bundle all shared libraries of Emacs, the C library and its loader included, and the data they need."""
    lib = stage / "lib"
    (lib / "gio").mkdir(parents=True)
    out = subprocess.check_output(["ldd", str(emacs_bin)], text=True)
    if "not found" in out:
        raise RuntimeError(f"Emacs lacks libraries here:\n{out}")
    sources = [pathlib.Path(m) for m in re.findall(r"(?:=> )?(/\S+) \(0x", out)]
    for src in sources:
        shutil.copy2(src, lib / src.name)  # under the name that programs ask for
        (lib / src.name).chmod(0o755)
    if not any(p.name.startswith("ld-linux") for p in lib.iterdir()):
        raise RuntimeError("the loader of the C library is missing")

    # GTK ends the program when the settings of its file dialog have no description.
    schemas = stage / "share" / "glib-2.0" / "schemas"
    schemas.mkdir(parents=True)
    for src in pathlib.Path("/usr/share/glib-2.0/schemas").glob("org.gtk.Settings.*.xml"):
        shutil.copy2(src, schemas / src.name)
    compiler = shutil.which("glib-compile-schemas") or next(map(str, pathlib.Path("/usr/lib").glob("*/glib-2.0/glib-compile-schemas")))
    subprocess.check_call([compiler, str(schemas)])
    # The common terminals; their directory differs between releases of Debian and Ubuntu.
    for name in subprocess.check_output(["dpkg", "-L", "ncurses-base"], text=True).splitlines():
        if "/terminfo/" in name and pathlib.Path(name).is_file():
            dst = stage / "share" / "terminfo" / name.split("/terminfo/")[1]
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(name, dst)
    if not (stage / "share" / "terminfo" / "x" / "xterm-256color").is_file():
        raise RuntimeError("the description of xterm-256color is missing")

    licences = copy_licences(sources, stage)
    size = sum(p.stat().st_size for p in lib.iterdir() if p.is_file())
    print(f"Bundled {len(sources)} shared libraries ({size / 1e6:.0f} MB) and {licences} licences")
    collect_linux_web(stage)


def copy_licences(sources: list[pathlib.Path], stage: pathlib.Path) -> int:
    """Add the licences of the packages that SOURCES come from."""
    licenses = stage / "share" / "licenses"
    licenses.mkdir(exist_ok=True)
    for src in sources:
        for path in dict.fromkeys((src, src.resolve(), pathlib.Path(str(src).removeprefix("/usr")))):
            r = subprocess.run(["dpkg", "-S", str(path)], capture_output=True, text=True)
            if r.returncode == 0:
                package = r.stdout.split(":")[0]
                text = pathlib.Path("/usr/share/doc") / package / "copyright"
                if text.is_file():
                    shutil.copy2(text, licenses / f"{package}.txt")
                break
    return len(list(licenses.iterdir()))


def replace_path(library: pathlib.Path, old: str, new: str) -> None:
    """Put the relative path NEW in the place of OLD in LIBRARY, which must keep its size."""
    data, spare = library.read_bytes(), len(old) - len(new)
    if old.encode() not in data or spare < 0 or spare == 1:
        raise RuntimeError(f"{library.name} does not contain {old}, or {new} is too long")
    padded = "./" * (spare // 2) + "/" * (spare % 2) + new
    library.write_bytes(data.replace(old.encode(), padded.encode()))


def collect_linux_web(stage: pathlib.Path) -> None:
    """Bundle WebKitGTK and the web window, see emacs-os/linux/web_start.c."""
    source = pathlib.Path(__file__).resolve().parent.parent / "linux"
    lib, web = stage / "lib", stage / "lib" / "web"
    real, starters, gio = web / "real", web / "exec", web / "gio"
    for d in (real, starters, gio, web / "gst"):
        d.mkdir(parents=True, exist_ok=True)

    def pkg_config(*args: str) -> list[str]:
        return subprocess.check_output(["pkg-config", *args, "webkit2gtk-4.1"], text=True).split()

    harden = ["-O2", "-Wall", "-fPIE", "-fstack-protector-strong", "-D_FORTIFY_SOURCE=2", "-Wl,-z,relro,-z,now", "-s"]
    starter = stage / "bin" / "emacs-os-webview"
    subprocess.check_call(["gcc", *harden, "-static-pie", str(source / "web_start.c"), "-o", str(starter)])
    refuse_host_runtime(starter)
    subprocess.check_call(["gcc", *harden, "-pie", str(source / "web_view.c"), "-o", str(real / "emacs-os-webview"),
                           *pkg_config("--cflags", "--libs")])

    libdir = pathlib.Path(pkg_config("--variable=libdir")[0])
    webkit = libdir / "webkit2gtk-4.1"
    programs = [p for p in sorted(webkit.iterdir()) if p.name.startswith("WebKit") and p.is_file()]
    for p in programs:
        shutil.copy2(p, real / p.name)
        shutil.copy2(starter, starters / p.name)
    shutil.copytree(webkit / "injected-bundle", starters / "injected-bundle", dirs_exist_ok=True)
    tls = libdir / "gio" / "modules" / "libgiognutls.so"
    shutil.copy2(tls, gio / tls.name)
    shutil.copy2("/etc/ssl/certs/ca-certificates.crt", web / "ca-certificates.crt")

    needed: dict[str, pathlib.Path] = {}
    for p in [real / "emacs-os-webview", *programs, *(webkit / "injected-bundle").iterdir(), tls]:
        out = subprocess.check_output(["ldd", str(p)], text=True)
        if "not found" in out:
            raise RuntimeError(f"{p.name} lacks libraries here:\n{out}")
        needed.update({pathlib.Path(m).name: pathlib.Path(m) for m in re.findall(r"(?:=> )?(/\S+) \(0x", out)})
    # These two hold paths of the host; the window runs where the relative ones exist.
    patched = {n: web / n for n in needed if n.startswith(("libwebkit2gtk-4.1.so", "libgnutls.so"))}
    for name, src in needed.items():
        if name.startswith("libEGL.so"):
            continue  # see no_egl.c
        dst = patched.get(name, lib / name)
        if not dst.exists():
            shutil.copy2(src, dst)
            dst.chmod(0o755)
    for name, dst in patched.items():
        if name.startswith("libwebkit"):
            replace_path(dst, str(webkit), "lib/web/exec")
        else:
            replace_path(dst, "/etc/ssl/certs/ca-certificates.crt", "ca.crt")
    subprocess.check_call(["gcc", "-O2", "-Wall", "-fPIC", "-fvisibility=hidden", "-shared", "-s", "-Wl,-soname,libEGL.so.1",
                           str(source / "no_egl.c"), "-o", str(web / "libEGL.so.1")])
    copy_licences([*needed.values(), *programs, tls], stage)
    size = sum(p.stat().st_size for p in web.rglob("*") if p.is_file())
    print(f"Bundled WebKitGTK {' '.join(pkg_config('--modversion'))} with {len(needed)} libraries ({size / 1e6:.0f} MB in lib/web)")


def collect_macos_dylibs(emacs_bin: pathlib.Path, out_lib_dir: pathlib.Path) -> int:
    """Bundle non-system Homebrew/MacPorts dylibs and rewrite load paths via install_name_tool."""
    if not shutil.which("otool") or not shutil.which("install_name_tool"):
        return 0
    out_lib_dir.mkdir(parents=True, exist_ok=True)
    seen: set[str] = set()
    queue: list[pathlib.Path] = [emacs_bin]
    copied = 0

    while queue:
        cur = queue.pop(0)
        try:
            out = subprocess.check_output(["otool", "-L", str(cur)], text=True, errors="ignore")
        except Exception:
            continue
        for line in out.splitlines()[1:]:
            dep = line.strip().split(" (")[0].strip()
            if not dep or dep.startswith("/usr/lib/") or dep.startswith("/System/Library/") or dep.startswith("@"):
                continue
            dep_path = pathlib.Path(dep)
            if not dep_path.is_file():
                continue
            dst = out_lib_dir / dep_path.name
            if dep_path.name not in seen:
                seen.add(dep_path.name)
                shutil.copy2(dep_path, dst)
                dst.chmod(0o755)
                subprocess.call(["install_name_tool", "-id", f"@loader_path/{dep_path.name}", str(dst)])
                queue.append(dst)
                copied += 1
            rel_ref = f"@executable_path/../lib/{dep_path.name}" if cur == emacs_bin else f"@loader_path/{dep_path.name}"
            subprocess.call(["install_name_tool", "-change", dep, rel_ref, str(cur)])
    return copied


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--prefix", required=True, type=pathlib.Path, help="Installed Emacs prefix or build root")
    ap.add_argument("--daemon", required=True, type=pathlib.Path, help="Compiled emacs-os-daemon binary")
    ap.add_argument("--output", required=True, type=pathlib.Path, help="Output single-file executable path")
    ap.add_argument("--cargo-manifest", default=pathlib.Path("emacs-os/Cargo.toml"), type=pathlib.Path)
    ap.add_argument("--ucrt-bin", default=None, type=pathlib.Path)
    ap.add_argument("--source-root", default=None, type=pathlib.Path)
    ap.add_argument("--target", default="", help="Rust target of the launcher; on Linux *-linux-musl, to run on every distribution")
    args = ap.parse_args()

    with tempfile.TemporaryDirectory(prefix="emacs-os-pkg-") as td:
        tmp = pathlib.Path(td)
        stage = tmp / "runtime"
        stage_runtime(args.prefix, args.daemon, stage, args.ucrt_bin, args.source_root)

        bundle_tgz = tmp / "emacs-os-bundle.tar.gz"
        print(f"Creating compressed bundle: {bundle_tgz}")
        with tarfile.open(bundle_tgz, "w:gz", compresslevel=6) as tf:
            for item in sorted(stage.rglob("*")):
                arcname = item.relative_to(stage).as_posix()
                tf.add(item, arcname=arcname, recursive=False)

        size_mb = bundle_tgz.stat().st_size / (1024 * 1024)
        print(f"Bundle created: {size_mb:.2f} MiB (sha256={sha256_file(bundle_tgz)})")

        env = os.environ.copy()
        env["EMACS_OS_BUNDLE_TAR_GZ"] = str(bundle_tgz)
        cmd = [
            "cargo",
            "build",
            "--release",
            "--manifest-path",
            str(args.cargo_manifest),
            "--bin",
            "emacs-os-launcher",
            *(["--target", args.target] if args.target else []),
        ]
        print("Building monolithic launcher:", " ".join(cmd))
        subprocess.check_call(cmd, env=env)

        ext = ".exe" if platform.system() == "Windows" else ""
        built = args.cargo_manifest.parent / "target" / (args.target or "") / "release" / f"emacs-os-launcher{ext}"
        refuse_host_runtime(built)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(built, args.output)
        if platform.system() != "Windows":
            args.output.chmod(0o755)
        digest = sha256_file(args.output)
        out_mb = args.output.stat().st_size / (1024 * 1024)
        print(f"Monolith ready: {args.output} ({out_mb:.2f} MiB) SHA256={digest}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
