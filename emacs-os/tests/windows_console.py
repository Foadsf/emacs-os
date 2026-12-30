#!/usr/bin/env python3
"""Use the Windows file in a console: what stands on its screen, and which text arrives from its input.

    windows_console.py EXE

The app runs with a hidden console of its own.  A second process joins that console, reads the characters
on its screen, and puts key events into its input, as Windows Terminal does when text is pasted.
"""
from __future__ import annotations

import ctypes
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time

# The rail is shown again, so its window is new; then the text beside it changes, once for each redisplay.
LISP = r"""
(defvar console-test-report (getenv "EMACS_OS_TEST_REPORT"))
(defun console-test-say (text)
  (let ((coding-system-for-write 'utf-8-unix)) (write-region (concat text "\n") nil console-test-report t 'quiet)))
(defun console-test-text (string)
  (with-current-buffer (get-buffer-create "*typed*") (erase-buffer) (insert string) (goto-char (point-min))))
(defvar console-test-steps
  (list (lambda ()
          (console-test-text "start\n")
          (switch-to-buffer "*typed*")
          (local-set-key (kbd "M-f") (lambda () (interactive) (insert "<M-f>")))
          (when (get-buffer-window emacs-os-sidebar-buffer) (emacs-os-sidebar-toggle)))
        #'emacs-os-sidebar-toggle
        (lambda () (console-test-text "a\nb\nc\nd\ne\nf\ng\nh\n"))
        (lambda () (console-test-text "beside the rail\n\n\n\n\n\n\n\n\n"))
        (lambda () (console-test-say (format "SCREEN %dx%d" (frame-width) (frame-height))))
        (lambda () (when (file-exists-p (concat console-test-report ".seen")) (console-test-text "") (console-test-say "TYPE") t))
        (lambda ()
          (when (or (string-suffix-p "END" (buffer-string)) (file-exists-p (concat console-test-report ".late")))
            (console-test-say (concat "TYPED " (buffer-string)))
            (kill-emacs)))))
(defun console-test-step ()
  (condition-case err
      (let ((n (length console-test-steps)))
        ;; The last two steps wait for something.
        (when (or (funcall (car console-test-steps)) (> n 2)) (pop console-test-steps)))
    (error (console-test-say (format "ERROR %S" err)) (kill-emacs))))
(run-with-timer 4 1 #'console-test-step)
"""

RAIL = ["Emacs OS", "", "Workspace", "Home", "Files", "Tags", "Mail", "Calendar", "Tasks", "Notes"]
BORDER = "\u2502"
ALT = 2
OEM_1, SCAN_OEM_1, KEY_F, SCAN_F = 0xBA, 0x1A, 0x46, 0x21
# Name, text, key code, scan code, modifiers, what must arrive.
KEYS = [
    ("characters without a key code", "Gr\u00fc\u00dfe \u00e9 \u65e5\u672c \u0100 \u2500 ", 0, 0, 0, None),
    ("a character beyond the BMP", "\U0001f600 ", 0, 0, 0, None),
    ("a key that types \u00fc", "\u00fc ", OEM_1, SCAN_OEM_1, 0, None),
    ("Alt and a letter on a Cyrillic layout", "\u0430", KEY_F, SCAN_F, ALT, "<M-f>"),
    ("ASCII", " END", 0, 0, 0, None),
]


def in_console(pid: int, action: str) -> None:
    """In a process of its own, for a process has only one console: print the screen of PID, or type KEYS."""
    from ctypes import wintypes as w

    class Info(ctypes.Structure):
        _fields_ = [("size", w._COORD), ("cursor", w._COORD), ("attributes", w.WORD), ("window", w._SMALL_RECT), ("largest", w._COORD)]

    class Key(ctypes.Structure):
        _fields_ = [("down", w.BOOL), ("repeat", w.WORD), ("key", w.WORD), ("scan", w.WORD), ("char", w.WORD), ("state", w.DWORD)]

    class Record(ctypes.Structure):
        _fields_ = [("type", w.WORD), ("key", Key)]

    k = ctypes.WinDLL("kernel32", use_last_error=True)
    k.CreateFileW.restype = w.HANDLE
    k.FreeConsole()
    if not k.AttachConsole(pid):
        raise ctypes.WinError(ctypes.get_last_error())
    handle = w.HANDLE(k.CreateFileW("CONOUT$" if action == "screen" else "CONIN$", 0xC0000000, 3, None, 3, 0, None))
    done = w.DWORD()
    if action == "screen":
        info, rows = Info(), []
        if not k.GetConsoleScreenBufferInfo(handle, ctypes.byref(info)):
            raise ctypes.WinError(ctypes.get_last_error())
        for y in range(info.window.Top, info.window.Bottom + 1):
            row = ctypes.create_unicode_buffer(info.size.X + 1)
            k.ReadConsoleOutputCharacterW(handle, row, info.size.X, w._COORD(0, y), ctypes.byref(done))
            rows.append(row.value.rstrip())
        print(json.dumps(rows))
        return
    for _, text, key, scan, state, _ in KEYS:
        units = text.encode("utf-16-le")
        for i in range(0, len(units), 2):
            for down in (1, 0):
                record = Record(1, Key(down, 1, key, scan, units[i] | units[i + 1] << 8, state))
                if not k.WriteConsoleInputW(handle, ctypes.byref(record), 1, ctypes.byref(done)):
                    raise ctypes.WinError(ctypes.get_last_error())


def join(pid: int, action: str) -> str:
    return subprocess.run([sys.executable, __file__, "--in-console", str(pid), action], check=True, stdout=subprocess.PIPE,
                          text=True, creationflags=subprocess.CREATE_NO_WINDOW, timeout=60).stdout


def main() -> int:
    if sys.argv[1] == "--in-console":
        in_console(int(sys.argv[2]), sys.argv[3])
        return 0
    sys.stdout.reconfigure(encoding="utf-8")
    bad = []

    def check(name: str, ok: bool, detail: str) -> None:
        print(f"{'ok  ' if ok else 'FAIL'} {name}{'' if ok else ': ' + detail}")
        if not ok:
            bad.append(name)

    folder = pathlib.Path(tempfile.mkdtemp(prefix="emacs-os-console-"))
    report, script = folder / "report.txt", folder / "test.el"
    script.write_text(LISP, encoding="utf-8")
    env = dict(os.environ, EMACS_OS_DATA=str(folder / "data"), EMACS_OS_TEST_REPORT=report.as_posix(), COLUMNS="120", LINES="40")
    hidden = subprocess.STARTUPINFO(dwFlags=subprocess.STARTF_USESHOWWINDOW, wShowWindow=0)
    app = subprocess.Popen([str(pathlib.Path(sys.argv[1]).resolve()), "--tui", "-l", str(script)], env=env, startupinfo=hidden,
                           creationflags=subprocess.CREATE_NEW_CONSOLE)

    def wait(mark: str, seconds: float) -> str | None:
        """The text after MARK in the report, or None when the app ends or SECONDS pass without it."""
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            running = app.poll() is None
            text = report.read_text(encoding="utf-8") if report.exists() else ""
            for line in text.splitlines():
                if line.startswith(mark):
                    return line[len(mark):].strip(" ")
            if not running:
                return None
            time.sleep(0.2)
        return None

    try:
        size = wait("SCREEN", 90)
        if size is None:
            check("start", False, report.read_text(encoding="utf-8") if report.exists() else f"no report, exit code {app.poll()}")
            return 1
        time.sleep(0.5)
        rows = json.loads(join(app.pid, "screen"))
        shown = "\n".join(rows[:14])
        rail = [r[:20] for r in rows[1:1 + len(RAIL)]]
        check(f"the text beside the rail ({size})", rows[1][20:].strip() == "beside the rail", f"the screen shows\n{shown}")
        check("the rail stays when the text beside it changes", all(r.endswith(BORDER) and r[:19].strip() == name for r, name in zip(rail, RAIL)),
              f"the screen shows\n{shown}")
        pathlib.Path(f"{report}.seen").touch()
        if wait("TYPE", 20) is None:
            check("typing", False, "the app is not ready for it")
            return 1
        join(app.pid, "type")
        typed = wait("TYPED", 10)
        if typed is None:
            pathlib.Path(f"{report}.late").touch()
            typed = wait("TYPED", 10) or ""
        rest = typed
        for name, text, _, _, _, wanted in KEYS:
            wanted = (wanted or text).strip(" ")
            found = wanted in rest
            check(name, found, f"{ascii(wanted)} is not in {ascii(rest)}")
            rest = rest.partition(wanted)[2] if found else rest
        check("nothing else arrives", typed == "".join(w or t for _, t, _, _, _, w in KEYS), ascii(typed))
        try:
            check("quitting", app.wait(20) == 0, f"exit code {app.returncode}")
        except subprocess.TimeoutExpired:
            check("quitting", False, "still there after 20 s")
    finally:
        if app.poll() is None:
            subprocess.run(["taskkill", "/F", "/T", "/PID", str(app.pid)], capture_output=True)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
