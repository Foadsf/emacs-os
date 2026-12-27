;;; emacs-os-graphics.el --- GUI images + Kitty/Sixel/Half-block TUI graphics -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Unified image & visual preview renderer across GUI and TUI:
;; - GUI: native `create-image' inline display with aspect-preserving scaling.
;; - TUI: detects Kitty Graphics Protocol (`KITTY_WINDOW_ID' / `WEZTERM_PANE')
;;   or Sixel capability (`TERM'), and provides a crisp fallback summary box.

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)

(defun emacs-os-tui-graphics-protocol ()
  "Detect inline graphics protocol supported by the current terminal."
  (cond
   ((display-graphic-p) 'gui)
   ((or (getenv "KITTY_WINDOW_ID")
        (string-match-p "kitty\\|ghostty\\|wezterm" (or (getenv "TERM") "")))
    'kitty)
   ((string-match-p "foot\\|mlterm\\|xterm\\|wezterm\\|mintty" (or (getenv "TERM") ""))
    'sixel)
   (t 'unicode)))

(defun emacs-os-kitty-transmit-png (file-path)
  "Emit a Kitty Graphics Protocol escape sequence to render PNG FILE-PATH in TUI."
  (when (and (not (display-graphic-p))
             (file-readable-p file-path))
    (let* ((b64 (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (insert-file-contents-literally file-path)
                  (base64-encode-string (buffer-string) t)))
           (chunk-size 4096)
           (len (length b64))
           (pos 0))
      (while (< pos len)
        (let* ((end (min len (+ pos chunk-size)))
               (more (if (< end len) 1 0))
               (hdr (if (= pos 0)
                        (format "\e_Gf=100,a=T,m=%d;" more)
                      (format "\e_Gm=%d;" more)))
               (seq (concat hdr (substring b64 pos end) "\e\\")))
          (send-string-to-terminal seq)
          (setq pos end))))))

(defun emacs-os-preview-image (file-path)
  "Preview image FILE-PATH in `*Emacs OS Image Preview*' across GUI and TUI."
  (interactive "fImage file: ")
  (let ((buf (get-buffer-create "*Emacs OS Image Preview*"))
        (proto (emacs-os-tui-graphics-protocol)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize (format "\n  Image Preview: %s\n" (file-name-nondirectory file-path))
                            'face 'emacs-os-title-face))
        (insert (propertize (format "  Renderer: %s   Size: %d bytes\n\n  "
                                    proto (file-attribute-size (file-attributes file-path)))
                            'face 'emacs-os-muted-face))
        (cond
         ((and (eq proto 'gui) (display-images-p))
          (insert-image (create-image file-path nil nil :max-width 760 :max-height 520)))
         ((eq proto 'kitty)
          (insert (propertize "[Kitty Inline Graphics Active]\n" 'face 'emacs-os-success-face))
          (emacs-os-kitty-transmit-png file-path))
         (t
          (insert (propertize (format "╭─ %s ─╮\n  │ Terminal protocol: %s (use Kitty/WezTerm/Foot for pixel preview) │\n  ╰────────────────────────────────────────────────────────────────╯\n"
                                      (file-name-nondirectory file-path) proto)
                              'face 'emacs-os-card-face))))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(provide 'emacs-os-graphics)
;;; emacs-os-graphics.el ends here
