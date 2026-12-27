#!/usr/bin/env python3
"""Run end-to-end verification checks on a compiled Emacs OS binary."""
from __future__ import annotations

import os
import pathlib
import platform
import subprocess
import sys


def main() -> int:
    root = pathlib.Path(__file__).resolve().parents[2]
    emacs_bin = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else root / "build-win" / "src" / "emacs.exe"
    ext = ".exe" if platform.system() == "Windows" else ""
    daemon_bin = root / "emacs-os" / "target" / "release" / f"emacs-os-daemon{ext}"

    env = os.environ.copy()
    if platform.system() == "Windows" and pathlib.Path(r"C:\msys64\ucrt64\bin").is_dir():
        env["PATH"] = r"C:\msys64\ucrt64\bin;" + env.get("PATH", "")
    if daemon_bin.is_file():
        env["EMACS_OS_DAEMON_BIN"] = str(daemon_bin)

    checks = [
        ("print-version", ["--print-version"]),
        ("version", ["--version"]),
        ("c-primitives", ["-Q", "--batch", "--eval", '(princ (format "VER=%s INFO=%S\\n" (emacs-os-version) (emacs-os-runtime-info)))']),
        ("byte-compile-apps", ["-Q", "--batch", "-L", str(root / "lisp"), "-L", str(root / "lisp" / "emacs-os"), "-f", "batch-byte-compile", str(root / "lisp" / "emacs-os" / "emacs-os-apps.el")]),
        ("ert-suite", ["-Q", "--batch", "-l", str(root / "emacs-os" / "tests" / "emacs-os-tests.el"), "-f", "ert-run-tests-batch-and-exit"]),
    ]

    failures = 0
    for name, args in checks:
        r = subprocess.run([str(emacs_bin)] + args, env=env, capture_output=True, text=True, timeout=90)
        print(f"=== {name} (rc={r.returncode}) ===")
        if r.stdout.strip():
            print("STDOUT:\n" + r.stdout.strip()[:1500])
        if r.stderr.strip():
            print("STDERR:\n" + r.stderr.strip()[:1500])
        if r.returncode != 0:
            failures += 1
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
