;;; emacs-os-keys.el --- Adaptive CUA / Emacs / Modal keybindings & cheat sheet -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cua-base)
(require 'emacs-os-theme)
(require 'emacs-os-workspaces)

(defvar emacs-os-keymap-profile 'cua
  "Active ergonomic keybinding profile: `cua' (intuitive default), `emacs', or `modal'.")

(defconst emacs-os-shortcuts-table
  '(("Ctrl+K / C-c k"     . "Open Unified Command Palette & Search")
    ("Ctrl+Alt+C"         . "Open Natural-Language Assistant Drawer")
    ("Ctrl+Alt+A"         . "Open Action Center (Notifications)")
    ("Ctrl+Alt+/"         . "Open This Keyboard Shortcuts Sheet")
    ("Ctrl+Shift+V"       . "Open Smart Clipboard History")
    ("Alt+1 .. Alt+8"     . "Switch Virtual Desktop / Workspace 1..8")
    ("Ctrl+Tab"           . "Quick Window / App Switcher")
    ("Ctrl+Alt+Left/Right". "Tile Left / Right Halves")
    ("Ctrl+Alt+Up"        . "Maximize Active Window (Focus)")
    ("Ctrl+Alt+Down"      . "Restore Previous Tiling Layout")
    ("Ctrl+Alt+3 / 4"     . "Tile Thirds / 2x2 Quarters")
    ("Ctrl+= / - / 0"     . "Zoom Display Scale In / Out / Reset")
    ("F11"                . "Toggle Fullscreen Mode")
    ("C-c h"              . "Return to Home Dashboard"))
  "Canonical single-source shortcuts reference table.")

(defun emacs-os-apply-keymap-profile (profile)
  "Activate ergonomic keybinding PROFILE (`cua', `emacs', or `modal')."
  (setq emacs-os-keymap-profile profile)
  (pcase profile
    ('cua
     (cua-mode 1)
     (setq cua-keep-region-after-copy t)
     (global-set-key (kbd "C-s") #'save-buffer)
     (global-set-key (kbd "C-f") #'isearch-forward)
     (global-set-key (kbd "C-k") #'emacs-os-palette-open))
    ('emacs
     (cua-mode -1)
     (global-set-key (kbd "C-s") #'isearch-forward)
     (global-set-key (kbd "C-f") #'forward-char)
     (global-set-key (kbd "C-k") #'kill-line))
    ('modal
     (cua-mode -1)
     (global-set-key (kbd "C-k") #'emacs-os-palette-open)))

  ;; Universal OS-level bindings available across all profiles (GUI + TUI safe)
  (global-set-key (kbd "C-c k") #'emacs-os-palette-open)
  (global-set-key (kbd "C-c h") #'emacs-os-dashboard-open)
  (global-set-key (kbd "C-c f") #'emacs-os-files-open)
  (global-set-key (kbd "C-c t") #'emacs-os-tasks-open)
  (global-set-key (kbd "C-M-c") #'emacs-os-assistant-open)
  (global-set-key (kbd "C-M-a") #'emacs-os-notifications-open)
  (global-set-key (kbd "C-M-/") #'emacs-os-shortcuts-open)
  (global-set-key (kbd "C-S-v") #'emacs-os-clipboard-open)
  (global-set-key (kbd "C-S-p") #'emacs-os-palette-open)
  (global-set-key (kbd "<C-tab>") #'emacs-os-quick-switcher)
  (global-set-key (kbd "<f11>") #'emacs-os-toggle-fullscreen)
  (global-set-key (kbd "C-M-<left>") #'emacs-os-tile-halves)
  (global-set-key (kbd "C-M-<right>") #'emacs-os-tile-halves)
  (global-set-key (kbd "C-M-<up>") #'emacs-os-tile-focus)
  (global-set-key (kbd "C-M-<down>") #'emacs-os-tile-restore)
  (global-set-key (kbd "C-M-3") #'emacs-os-tile-thirds)
  (global-set-key (kbd "C-M-4") #'emacs-os-tile-quarters)
  (global-set-key (kbd "C-=") #'emacs-os-scale-increase)
  (global-set-key (kbd "C--") #'emacs-os-scale-decrease)
  (global-set-key (kbd "C-0") #'emacs-os-scale-reset)
  (dotimes (i 8)
    (let ((n (1+ i)))
      (global-set-key (kbd (format "M-%d" n))
                      (lambda () (interactive) (emacs-os-switch-workspace n)))))
  (force-mode-line-update t))

(defun emacs-os-select-keymap-profile (profile)
  "Interactively switch keybinding profile."
  (interactive
   (list (intern (completing-read "Keybinding profile: " '("cua" "emacs" "modal") nil t))))
  (emacs-os-apply-keymap-profile profile)
  (message "Keybinding profile switched to: %s" profile))

(defun emacs-os-shortcuts-open ()
  "Display the interactive Keyboard Shortcuts cheat sheet."
  (interactive)
  (let ((buf (get-buffer-create "*Emacs OS Shortcuts*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize "\n  Emacs OS Keyboard Shortcuts\n\n" 'face 'emacs-os-title-face))
        (insert (propertize (format "  Active Profile: %s\n\n" emacs-os-keymap-profile)
                            'face 'emacs-os-subtitle-face))
        (dolist (row emacs-os-shortcuts-table)
          (insert "  "
                  (propertize (format "%-22s" (car row)) 'face 'emacs-os-kbd-face)
                  "  "
                  (cdr row) "\n"))
        (goto-char (point-min))))
    (display-buffer-in-side-window buf '((side . right) (window-width . 56)))))

(provide 'emacs-os-keys)
;;; emacs-os-keys.el ends here
