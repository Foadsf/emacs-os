#!/usr/bin/env python3
"""Cross-compile Universal 2 macOS binaries (arm64 + x86_64) on Linux CI runners.

Uses the FLOSS zero-Mac-runner pipeline inspired by floss-macos-gui-mwe:
- Pinned Zig 0.16.0 (C cross-compiler + libSystem.B.dylib stubs, MIT)
- cargo-zigbuild (Rust cross-compilation for aarch64-apple-darwin & x86_64-apple-darwin)
- Pure-Python macho.py Universal 2 lipo + portability audit
- Pinned rcodesign 0.29.0 (ad-hoc code signing for Apple Silicon on Linux, MPL-2.0)
- Pinned GNU Emacs 30.2 for macOS 11 and later (GPL-3.0-or-later): the self-contained Emacs.app that
  https://github.com/jimeh/emacs-builds builds from the unchanged emacs-30.2 tag. The C changes of
  this fork concern Windows; the shell is Lisp and runs on that Emacs as it is.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import pathlib
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "emacs-os" / "macos"))
import macho  # noqa: E402

ZIG_URL = "https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz"
ZIG_SHA256 = "70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00"
ZIG_BIN_REL = "zig-x86_64-linux-0.16.0/zig"

RCODESIGN_URL = "https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign%2F0.29.0/apple-codesign-0.29.0-x86_64-unknown-linux-musl.tar.gz"
RCODESIGN_SHA256 = "dbe85cedd8ee4217b64e9a0e4c2aef92ab8bcaaa41f20bde99781ff02e600002"
RCODESIGN_BIN_REL = "apple-codesign-0.29.0-x86_64-unknown-linux-musl/rcodesign"

EMACS_URL = "https://github.com/jimeh/emacs-builds/releases/download/Emacs-30.2/Emacs.2025-08-14.636f166.emacs-30-2.macOS-11.{}.dmg"
EMACS_SHA256 = {
    "arm64": "34d1d37106244828edc3c23d12dd43e578d3caa4b0e52fda0add138757094255",
    "x86_64": "09e7342e57b34686c8b2afaf3891fdde0e986c1e16bb57ebc633312ea3987765",
}
# Parts of Emacs.app that Emacs OS does without: the compiler for Lisp (the
# other platforms have none either), what it compiled in advance, the C sources
# and the manuals.  Lisp that is dumped with Emacs needs its compiled files.
EMACS_DROP = ("Contents/Frameworks/gcc/", "Contents/Resources/src/", "Contents/Resources/info/",
              "Contents/Resources/man/", "Contents/Resources/include/")
EMACS_NATIVE_LISP = "Contents/Frameworks/native-lisp/"
EMACS_NEEDED = ("Contents/Info.plist", "Contents/MacOS/Emacs", "Contents/MacOS/libexec/Emacs.pdmp",
                "Contents/Resources/lisp/simple.elc", "Contents/Resources/etc/charsets/8859-2.map")
MACH_O_MAGIC = (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe")


def sha256_file(p: pathlib.Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def fetch(url: str, expected_sha: str, cache_dir: pathlib.Path) -> pathlib.Path:
    cache_dir.mkdir(parents=True, exist_ok=True)
    archive = cache_dir / pathlib.Path(url).name
    for attempt in range(1, 6):
        if archive.is_file():
            break
        print(f"Downloading {url} ...")
        part = archive.with_name(archive.name + ".part")
        try:
            urllib.request.urlretrieve(url, part)
            part.replace(archive)
        except OSError as e:  # also HTTP errors such as 503, and broken connections
            if attempt == 5:
                raise
            print(f"  {e}; trying again")
            time.sleep(5 * attempt)
    actual = sha256_file(archive)
    if actual.lower() != expected_sha.lower():
        archive.unlink(missing_ok=True)
        raise RuntimeError(f"SHA-256 mismatch for {archive.name}: expected {expected_sha}, got {actual}")
    return archive


def fetch_and_extract(url: str, expected_sha: str, cache_dir: pathlib.Path, bin_rel: str) -> pathlib.Path:
    bin_path = cache_dir / bin_rel
    if bin_path.is_file():
        return bin_path
    archive = fetch(url, expected_sha, cache_dir)
    with tarfile.open(archive, "r:*") as tf:
        tf.extractall(cache_dir)
    bin_path.chmod(0o755)
    return bin_path


def run(cmd: list[str], env: dict[str, str] | None = None, cwd: pathlib.Path | None = None) -> None:
    print("+", " ".join(cmd))
    subprocess.check_call(cmd, env=env, cwd=cwd)


def keep_in_app(rel: str) -> bool:
    """Whether the file REL of Emacs.app goes into the bundle."""
    if rel.startswith(EMACS_NATIVE_LISP):
        return "/preloaded/" in rel
    return not rel.startswith(EMACS_DROP)


def stage_emacs_app(arch: str, tools_dir: pathlib.Path, stage: pathlib.Path) -> None:
    """Put the Emacs.app for ARCH, without the parts that are not needed, into STAGE.

    The programs in it stay byte for byte as they are, so that their signatures stay valid.
    """
    dmg = fetch(EMACS_URL.format(arch), EMACS_SHA256[arch], tools_dir)
    out = tools_dir / f"emacs-app-{arch}"
    if out.exists():
        shutil.rmtree(out)
    # 7-Zip refuses the link to /Applications beside the app.
    subprocess.check_call(["7z", "x", "-y", "-bso0", "-bsp0", "-xr!Applications", f"-o{out}", str(dmg)])
    app = next((p for p in out.rglob("Emacs.app") if p.is_dir()), None)
    if app is None:
        raise RuntimeError(f"no Emacs.app in {dmg.name}")
    dest = stage / "Emacs.app"
    for src in sorted(app.rglob("*")):
        rel = src.relative_to(app).as_posix()
        # 7-Zip shows extended attributes as extra files "name:attribute".
        if src.is_dir() or ":" in src.name or not keep_in_app(rel):
            continue
        target = dest / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, target)  # a link becomes the file that it names
        with target.open("rb") as f:
            head = f.read(4)
        target.chmod(0o755 if head in MACH_O_MAGIC or head[:2] == b"#!" else 0o644)
    missing = [n for n in EMACS_NEEDED if not (dest / n).is_file()]
    if missing:
        raise RuntimeError(f"Emacs.app for {arch} lacks {missing}")
    if not any((dest / EMACS_NATIVE_LISP).rglob("*.eln")):
        raise RuntimeError(f"Emacs.app for {arch} lacks the compiled Lisp of its dump")
    archs = [s.arch for s in macho.slices((dest / "Contents/MacOS/Emacs").read_bytes())]
    if archs != [arch]:
        raise RuntimeError(f"Emacs for {arch} is built for {archs}")
    size = sum(p.stat().st_size for p in dest.rglob("*") if p.is_file())
    print(f"Bundled Emacs.app ({arch}): {size / 1e6:.0f} MB")
    shutil.rmtree(out)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--version", default="dev")
    ap.add_argument("--out-dir", type=pathlib.Path, default=ROOT / "dist")
    ap.add_argument("--tools-dir", type=pathlib.Path, default=ROOT / "dist" / ".macos-tools")
    args = ap.parse_args()

    zig = fetch_and_extract(ZIG_URL, ZIG_SHA256, args.tools_dir, ZIG_BIN_REL)
    rcodesign = fetch_and_extract(RCODESIGN_URL, RCODESIGN_SHA256, args.tools_dir, RCODESIGN_BIN_REL)
    args.out_dir.mkdir(parents=True, exist_ok=True)

    env = os.environ.copy()
    env["PATH"] = f"{zig.parent}:{rcodesign.parent}:{env.get('PATH', '')}"
    existing_rf = env.get("RUSTFLAGS", "").strip()
    env["RUSTFLAGS"] = f"{existing_rf} -C link-arg=-Wl,-headerpad_max_install_names".strip()

    # 1. Cross-compile SDK-free native macOS AppKit + WKWebView helper (arm64 + x86_64) via zig cc.
    wv_src = ROOT / "emacs-os" / "macos" / "webview_helper.c"
    wv_slices: dict[str, pathlib.Path] = {}
    for arch, zig_target in [("arm64", "aarch64-macos.12.0"), ("x86_64", "x86_64-macos.12.0")]:
        out_wv = args.tools_dir / f"emacs-os-webview-{arch}"
        run(
            [
                str(zig), "cc", "-target", zig_target, "-O2",
                "-Wl,-headerpad_max_install_names",
                "-o", str(out_wv), str(wv_src),
            ],
            env=env,
        )
        probs = macho.audit(out_wv, allowed=("/usr/lib/libSystem.B.dylib",))
        if probs:
            raise RuntimeError(f"Mach-O portability audit failed for {out_wv}: {probs}")
        print(f"Audited {out_wv.name}: {macho.describe(out_wv)}")
        wv_slices[arch] = out_wv

    # 2. Cross-compile Rust daemon (arm64 + x86_64) via cargo-zigbuild.
    daemon_slices: dict[str, pathlib.Path] = {}
    for arch, rust_target in [("arm64", "aarch64-apple-darwin"), ("x86_64", "x86_64-apple-darwin")]:
        run(
            [
                "cargo", "zigbuild", "--release",
                "--manifest-path", str(ROOT / "emacs-os" / "Cargo.toml"),
                "--target", rust_target,
                "--bin", "emacs-os-daemon",
            ],
            env=env,
        )
        d_bin = ROOT / "emacs-os" / "target" / rust_target / "release" / "emacs-os-daemon"
        probs = macho.audit(d_bin)
        if probs:
            raise RuntimeError(f"Mach-O portability audit failed for {d_bin}: {probs}")
        print(f"Audited {d_bin.name} ({arch}): {macho.describe(d_bin)}")
        daemon_slices[arch] = d_bin

    # 3. Cross-compile portable macOS monolith launchers embedding Emacs.app + shell + daemon + WKWebView helper.
    launcher_slices: list[pathlib.Path] = []
    for arch, rust_target in [("arm64", "aarch64-apple-darwin"), ("x86_64", "x86_64-apple-darwin")]:
        stage = args.tools_dir / f"stage-{arch}"
        if stage.exists():
            shutil.rmtree(stage)
        (stage / "bin").mkdir(parents=True)
        shutil.copy2(daemon_slices[arch], stage / "bin" / "emacs-os-daemon")
        shutil.copy2(wv_slices[arch], stage / "bin" / "emacs-os-webview")
        shutil.copytree(ROOT / "lisp" / "emacs-os", stage / "share" / "emacs" / "lisp" / "emacs-os")
        stage_emacs_app(arch, args.tools_dir, stage)

        bundle_tgz = args.tools_dir / f"macos-bundle-{arch}.tar.gz"
        with tarfile.open(bundle_tgz, "w:gz", compresslevel=6) as tf:
            for item in sorted(stage.rglob("*")):
                tf.add(item, arcname=item.relative_to(stage).as_posix(), recursive=False)

        l_env = env.copy()
        l_env["EMACS_OS_BUNDLE_TAR_GZ"] = str(bundle_tgz)
        run(
            [
                "cargo", "zigbuild", "--release",
                "--manifest-path", str(ROOT / "emacs-os" / "Cargo.toml"),
                "--target", rust_target,
                "--bin", "emacs-os-launcher",
            ],
            env=l_env,
        )
        built = ROOT / "emacs-os" / "target" / rust_target / "release" / "emacs-os-launcher"
        out_thin = args.out_dir / f"emacs-os-{args.version}-macos-{arch}"
        shutil.copy2(built, out_thin)
        out_thin.chmod(0o755)
        probs = macho.audit(out_thin)
        if probs:
            raise RuntimeError(f"Mach-O portability audit failed for {out_thin}: {probs}")
        launcher_slices.append(out_thin)

    # 4. Merge unsigned thin slices into Universal 2 fat Mach-O, then ad-hoc sign all three.
    out_univ = args.out_dir / f"emacs-os-{args.version}-macos-universal"
    macho.lipo(launcher_slices, out_univ)
    out_univ.chmod(0o755)
    for target_bin in [*launcher_slices, out_univ]:
        run([str(rcodesign), "sign", "--binary-identifier", "org.emacs-os.app", str(target_bin)], env=env)
        probs = macho.audit(target_bin)
        if probs:
            raise RuntimeError(f"Post-sign Mach-O audit failed for {target_bin}: {probs}")
        print(f"Signed & audited {target_bin.name}:\n{macho.describe(target_bin)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
