#!/usr/bin/env python3
"""Start the macOS or Linux file as a window and in a terminal, and keep what it shows: screens.py EXE OUT_DIR"""
from __future__ import annotations

import os
import pathlib
import pty
import re
import select
import signal
import subprocess
import sys
import tempfile
import time

MAC = sys.platform == "darwin"
SHOOT = ('"/usr/sbin/screencapture" nil nil nil "-x"' if MAC else '"import" nil nil nil "-window" "root"')

VIEWS = {"home": "emacs-os-dashboard-open", "files": "emacs-os-files-open", "mail": "emacs-os-mail-open",
         "calendar": "emacs-os-calendar-open", "settings": "emacs-os-settings-open"}


def lisp(out: pathlib.Path, body: str) -> str:
    """Lisp that runs BODY once the shell is up, writes the result to OUT, and ends Emacs."""
    return (f'(run-with-timer 4 nil (lambda () (write-region (condition-case e (progn {body}) '
            f'(error (format "ERROR %S" e))) nil "{out}") (kill-emacs)))')


def window(exe: str, out: pathlib.Path, env: dict[str, str]) -> bool:
    report = out / "window.txt"
    shots = "".join(f'({cmd}) (sit-for 1.5) (call-process {SHOOT} "{out / view}.png")'
                    for view, cmd in VIEWS.items())
    body = (f'(let ((home (buffer-name (window-buffer (selected-window)))) (focus (frame-focus-state))) {shots}'
            '(format "STARTED system=%s window=%s display=%s buffer=%s size=%sx%s font=%s focus=%s" system-type window-system (frame-parameter nil (quote display)) home '
            '(frame-pixel-width) (frame-pixel-height) (face-attribute (quote default) :family) focus))')
    p = subprocess.Popen([exe, "--gui", "--eval", lisp(report, body)], env=env,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    try:
        log, _ = p.communicate(timeout=90)
    except subprocess.TimeoutExpired:
        p.kill()
        log, _ = p.communicate()
    text = report.read_text() if report.is_file() else "NO REPORT"
    print("WINDOW:", text, "\n", log)
    size = re.search(r"size=(\d+)x", text)
    if MAC:
        right = "window=ns" in text and "focus=t" in text
    else:  # on a screen of 1280 pixels
        right = f"window=pgtk display={env.get('WAYLAND_DISPLAY') or env.get('DISPLAY')}" in text and bool(size) and int(size[1]) > 1100
    return text.startswith("STARTED") and right and "Emacs OS Home" in text


def terminal(exe: str, out: pathlib.Path, env: dict[str, str]) -> bool:
    report = out / "terminal.txt"
    body = ('(redisplay t) (format "STARTED system=%s window=%s buffer=%s size=%sx%s colors=%s" system-type window-system '
            '(buffer-name (window-buffer (selected-window))) (frame-width) (frame-height) (display-color-cells))')
    pid, fd = pty.fork()
    if pid == 0:
        os.environ.clear()
        os.environ.update(env, TERM="xterm-256color", LINES="40", COLUMNS="120")
        os.execv(exe, [exe, "--tui", "--eval", lisp(report, body)])
    seen, end, status = b"", time.time() + 40, None
    while time.time() < end:
        if select.select([fd], [], [], 0.5)[0]:
            try:
                seen += os.read(fd, 65536)
            except OSError:
                break
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            break
    else:
        os.kill(pid, signal.SIGKILL)
    (out / "terminal.raw").write_bytes(seen)
    text = report.read_text() if report.is_file() else "NO REPORT"
    print("TERMINAL:", text, f"({len(seen)} bytes drawn)")
    if not text.startswith("STARTED"):
        print(seen[-2000:].decode("utf-8", "replace"))
    return text.startswith("STARTED") and "Emacs OS Home" in text and len(seen) > 1000


def main() -> int:
    exe, out = str(pathlib.Path(sys.argv[1]).resolve()), pathlib.Path(sys.argv[2]).resolve()
    out.mkdir(parents=True, exist_ok=True)
    env = {"PATH": "/usr/bin:/bin", "HOME": os.environ["HOME"], "LANG": "en_US.UTF-8", "TMPDIR": os.environ.get("TMPDIR", "/tmp")}
    env.update({k: os.environ[k] for k in ("DISPLAY", "XAUTHORITY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR") if k in os.environ})
    ok = []
    for run in (window, terminal):
        with tempfile.TemporaryDirectory(prefix="emacs-os-screens-") as data:
            ok.append(run(exe, out, {**env, "EMACS_OS_DATA": data}))
    return 0 if all(ok) else 1


if __name__ == "__main__":
    sys.exit(main())
