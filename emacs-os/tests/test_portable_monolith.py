#!/usr/bin/env python3
"""Verify single-file monolithic binary runs with a bare OS PATH (zero host toolchain)."""
from __future__ import annotations

import os
import pathlib
import platform
import signal
import subprocess
import sys
import tempfile


def run(cmd: list[str], env: dict[str, str], timeout: int) -> subprocess.CompletedProcess[str]:
    """Like subprocess.run, but a hanging program and all that it started end after TIMEOUT seconds.

    The output goes to files: a pipe stays open as long as a program that CMD left behind.
    """
    with tempfile.TemporaryFile("w+", encoding="utf-8", errors="replace") as out, tempfile.TemporaryFile("w+", encoding="utf-8", errors="replace") as err:
        p = subprocess.Popen(cmd, env=env, stdin=subprocess.DEVNULL, stdout=out, stderr=err, start_new_session=os.name != "nt")
        try:
            rc = p.wait(timeout)
        except subprocess.TimeoutExpired:
            if os.name == "nt":
                subprocess.run(["taskkill", "/F", "/T", "/PID", str(p.pid)], capture_output=True)
            else:
                os.killpg(p.pid, signal.SIGKILL)
            p.wait()
            rc = -1
            print(f"FAIL: no end after {timeout} s: {' '.join(cmd)[:200]}")
        for f in (out, err):
            f.seek(0)
        return subprocess.CompletedProcess(cmd, rc, out.read(), err.read())


def main() -> int:
    exe = pathlib.Path(sys.argv[1]).resolve()
    if platform.system() == "Windows":
        env = {
            "SystemRoot": os.environ["SystemRoot"],
            "SYSTEMDRIVE": os.environ.get("SYSTEMDRIVE", "C:"),
            "PATH": r"C:\Windows\System32;C:\Windows",
            "TEMP": os.environ["TEMP"],
            "TMP": os.environ["TMP"],
            "USERPROFILE": os.environ["USERPROFILE"],
            "LOCALAPPDATA": os.environ.get("LOCALAPPDATA", os.environ["TEMP"]),
        }
    else:
        env = {"PATH": "/usr/bin:/bin", "HOME": os.environ.get("HOME", "/tmp")}

    with tempfile.TemporaryDirectory(prefix="emacs-os-clean-") as td:
        env["EMACS_OS_DATA"] = td
        r1 = run([str(exe), "--print-version"], env, 30)
        print("PRINT-VERSION rc=", r1.returncode, "out=", r1.stdout.strip())
        if r1.returncode != 0 or not r1.stdout.strip():
            return 1

        r2 = run([str(exe), "--selftest"], env, 60)
        print("SELFTEST rc=", r2.returncode)
        print(r2.stdout.strip())
        if r2.stderr.strip():
            print("STDERR:", r2.stderr.strip())
        if r2.returncode != 0:
            return 1

        out_file = pathlib.Path(td) / "probe.txt"
        eval_expr = (
            "(condition-case err "
            "(progn "
            "(require 'gnutls) "
            "(require 'emacs-os-boot) "
            "(emacs-os-start) "
            "(let ((h (emacs-os-rpc \"system.health\"))) "
            f"(write-region (format \"PORTABLE_OK ver=%s pdmp=%S gnutls=%S sqlite=%S daemon=%S buf=%s keys=%S\\n\" "
            "(if (fboundp 'emacs-os-version) (emacs-os-version) emacs-os-daemon-version) (not (null (and (fboundp 'pdumper-stats) (pdumper-stats)))) "
            "(gnutls-available-p) (sqlite-available-p) (alist-get 'ok h) (buffer-name) emacs-os-keymap-profile) "
            f"nil \"{out_file.as_posix()}\")) "
            "(emacs-os-daemon-stop)) "
            f"(error (write-region (format \"PROBE_ERR: %S\\n\" err) nil \"{out_file.as_posix()}\")))"
        )
        r3 = run([str(exe), "-Q", "--batch", "--eval", eval_expr], env, 60)
        print("CLEAN_BATCH rc=", r3.returncode)
        if r3.stderr.strip():
            print("BATCH_STDERR:", r3.stderr.strip())
        if "Loading loadup.el" in (r3.stdout + r3.stderr):
            print("FAIL: monolith booted undumped via loadup.el (missing emacs.pdmp)!")
            return 1
        if not out_file.exists():
            print("FAIL: probe output file was not written under bare PATH!")
            return 1
        txt = out_file.read_text(encoding="utf-8").strip()
        print("PROBE:", txt)
        if not txt.startswith("PORTABLE_OK") or "pdmp=t" not in txt or "buf=*Emacs OS Home*" not in txt:
            print("FAIL: expected pdmp=t and buf=*Emacs OS Home*!")
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
