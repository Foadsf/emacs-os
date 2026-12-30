#!/usr/bin/env python3
"""Exchange small and large texts with another program on X11 (needs xclip): x11_clipboard.py EXE"""
from __future__ import annotations

import os
import pathlib
import re
import subprocess
import sys
import tempfile

PASTES = (20, 300_000, 1_000_000, 5_000_000)

LISP = r'''
(run-with-timer 4 nil (lambda ()
  (defun say (f &rest a) (write-region (concat (apply #'format f a) "\n") nil "@out@" t 'quiet))
  (defun sh (command)
    (let* ((process-connection-type nil)  ; a terminal would end xclip when sh ends
           (p (start-process-shell-command "sh" (generate-new-buffer "sh") command)) (n 0))
      (while (and (process-live-p p) (< (setq n (1+ n)) 300)) (sit-for 0.1))
      (with-current-buffer (process-buffer p) (car (split-string (buffer-string) "\n")))))
  (defun offer (file) (sh (format "xclip -i -selection clipboard %s >/dev/null 2>&1; sleep 0.3" file)))
  (condition-case e
      (progn
        (dolist (n '(@pastes@))
          (let ((file (format "@tmp@/%d.txt" n)))
            (offer file)
            (say "paste %d: %s" n
                 (with-temp-buffer
                   (yank)
                   (let ((got (buffer-string)))
                     (erase-buffer)
                     (insert-file-contents file)
                     (if (equal got (buffer-string)) "same" (format "%d characters" (length got))))))))
        ;; A program that does not answer.
        (offer "@tmp@/20.txt")
        (sh "pkill -STOP -x xclip")
        (let ((start (float-time)))
          (ignore-errors (gui-selection-value))
          (say "silent: %d" (- (float-time) start)))
        (sh "pkill -KILL -x xclip")
        (dolist (n '(5000000 20000000))
          (gui-set-selection 'CLIPBOARD (make-string n ?x))
          (say "copy %d: %s" n (sh "timeout 20 xclip -o -selection clipboard 2>/dev/null | wc -c"))))
    (error (say "ERROR %S" e)))
  (say "END")
  (kill-emacs)))
'''


def main() -> int:
    exe = str(pathlib.Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix="emacs-os-clipboard-") as d:
        tmp = pathlib.Path(d)
        for n in PASTES:
            (tmp / f"{n}.txt").write_text(("äbc " * n)[:n], encoding="utf-8")
        script, out = tmp / "test.el", tmp / "out.txt"
        script.write_text(LISP.replace("@out@", str(out)).replace("@tmp@", d).replace("@pastes@", " ".join(map(str, PASTES))))
        env = {k: v for k, v in os.environ.items() if k != "WAYLAND_DISPLAY"}
        p = subprocess.Popen([exe, "--gui", "-l", str(script)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                             env={**env, "EMACS_OS_DATA": str(tmp / "data"), "LANG": "en_US.UTF-8"})
        try:
            log, _ = p.communicate(timeout=120)
        except subprocess.TimeoutExpired:
            p.kill()
            log = "it hangs"
        text = out.read_text() if out.exists() else "NO REPORT"
    print(text, f"exit {p.returncode}", log, sep="\n")
    silent = re.search(r"^silent: (\d+)$", text, re.M)
    ok = {
        "every text arrives": all(f"paste {n}: same\n" in text for n in PASTES),
        "a silent program does not hold up Emacs OS": bool(silent) and int(silent[1]) <= 15,
        "a large copy arrives": "copy 5000000: 5000000\n" in text,
        "a copy that X cannot carry is declined": "copy 20000000: 0\n" in text,
        "Emacs OS keeps running": text.endswith("END\n") and p.returncode == 0,
    }
    for what, passed in ok.items():
        print("ok  " if passed else "FAIL", what)
    return 0 if all(ok.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
