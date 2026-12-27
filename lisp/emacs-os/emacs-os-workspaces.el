;;; emacs-os-workspaces.el --- Virtual desktops, tiling, and minimal chrome bars -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'tab-bar)
(require 'winner)
(require 'emacs-os-theme)
(require 'emacs-os-notifications)

(defconst emacs-os-max-workspaces 8
  "Maximum number of virtual desktops.")

(defvar emacs-os-bar-timer nil
  "Periodic timer refreshing top workspace clock and status.")

(defun emacs-os--iso-week-clock ()
  "Format subtle ISO week, clock, and optional alert badge for the top bar."
  (let ((alerts (emacs-os-unread-notification-count))
        (dnd (if emacs-os-focus-assist " DND " "")))
    (concat
     (when (> alerts 0)
       (propertize (format " ● %d " alerts) 'face 'emacs-os-warning-face))
     (when (not (string-empty-p dnd))
       (propertize dnd 'face 'emacs-os-warning-face))
     (propertize (format-time-string " W%V · %a %d %b · %H:%M  ") 'face 'emacs-os-muted-face))))

(defun emacs-os-workspaces-init ()
  "Initialize virtual desktops, clean top bar, minimal status line, and layout history."
  (winner-mode 1)
  (setq tab-bar-show t
        tab-bar-close-button-show nil
        tab-bar-new-button-show t
        tab-bar-tab-hints t
        tab-bar-auto-width nil
        tab-bar-format '(tab-bar-format-tabs
                         tab-bar-separator
                         tab-bar-format-add-tab
                         tab-bar-format-align-right
                         emacs-os--iso-week-clock))
  (tab-bar-mode 1)
  (tab-bar-rename-tab "Home")
  (emacs-os-configure-modeline)
  (when emacs-os-bar-timer (cancel-timer emacs-os-bar-timer))
  (setq emacs-os-bar-timer
        (run-at-time 15 15 (lambda () (force-mode-line-update t)))))

(defun emacs-os--friendly-buffer-label ()
  "Return a clean human-readable label for the active buffer."
  (let ((name (buffer-name)))
    (cond
     ((string= name "*Emacs OS Home*") "Home")
     ((string-prefix-p "*Emacs OS " name)
      (string-trim-right (substring name 10) "\\*"))
     (t name))))

(defun emacs-os-configure-modeline ()
  "Set a calm, minimal bottom status bar with zero clutter."
  (setq-default
   mode-line-format
   '("  "
     (:eval (propertize (emacs-os--friendly-buffer-label) 'face 'emacs-os-accent-face))
     (:eval (if (and (buffer-modified-p) (not buffer-read-only))
                (propertize "  ●" 'face 'emacs-os-warning-face)
              ""))
     (:eval (or (and (fboundp 'emacs-os-music-modeline-segment)
                     (emacs-os-music-modeline-segment))
                ""))
     "    "
     (:eval (propertize (if (eq (and (boundp 'emacs-os-keymap-profile) emacs-os-keymap-profile) 'cua)
                            "Win/Mac"
                          (format "%s" (or (and (boundp 'emacs-os-keymap-profile) emacs-os-keymap-profile) 'cua)))
                        'face 'emacs-os-muted-face))
     "   "
     (:eval (propertize "Ctrl+K Search  ·  Ctrl+B Sidebar  ·  F1 Shortcuts" 'face 'emacs-os-muted-face)))))

(defun emacs-os-switch-workspace (n)
  "Switch to virtual desktop N (1..8), creating it if needed."
  (interactive "nWorkspace (1-8): ")
  (when (and (>= n 1) (<= n emacs-os-max-workspaces))
    (while (< (length (tab-bar-tabs)) n)
      (tab-bar-new-tab)
      (tab-bar-rename-tab (format "Desktop %d" (length (tab-bar-tabs)))))
    (tab-bar-select-tab n)
    (message "Desktop %d" n)))

(defun emacs-os-new-workspace (&optional name)
  "Create a new virtual desktop up to `emacs-os-max-workspaces'."
  (interactive "sDesktop name (optional): ")
  (if (>= (length (tab-bar-tabs)) emacs-os-max-workspaces)
      (message "Maximum %d desktops reached." emacs-os-max-workspaces)
    (tab-bar-new-tab)
    (let ((label (if (and name (not (string-empty-p name)))
                     name
                   (format "Desktop %d" (length (tab-bar-tabs))))))
      (tab-bar-rename-tab label)
      (when (fboundp 'emacs-os-dashboard-open)
        (emacs-os-dashboard-open))
      (message "New desktop: %s" label))))

;; Window Tiling & Snap Presets (GUI + TUI identical behavior)
(defun emacs-os-tile-halves ()
  "Tile frame into clean left/right halves."
  (interactive)
  (delete-other-windows)
  (split-window-right)
  (balance-windows)
  (message "Layout: Left / Right"))

(defun emacs-os-tile-thirds ()
  "Tile frame into three equal columns."
  (interactive)
  (delete-other-windows)
  (split-window-right)
  (split-window-right)
  (balance-windows)
  (message "Layout: Three columns"))

(defun emacs-os-tile-quarters ()
  "Tile frame into a 2x2 quarter grid."
  (interactive)
  (delete-other-windows)
  (split-window-right)
  (split-window-below)
  (other-window 2)
  (split-window-below)
  (balance-windows)
  (message "Layout: 2x2 Grid"))

(defun emacs-os-tile-focus ()
  "Maximize the active window (focus mode); use Ctrl+Alt+Down to restore."
  (interactive)
  (delete-other-windows)
  (message "Layout: Focus"))

(defun emacs-os-tile-restore ()
  "Restore previous window tiling layout."
  (interactive)
  (winner-undo)
  (message "Layout restored"))

(defun emacs-os-quick-switcher ()
  "Interactive app/window quick switcher (Ctrl+Tab)."
  (interactive)
  (let* ((bufs (cl-remove-if
                (lambda (b) (string-prefix-p " " (buffer-name b)))
                (buffer-list)))
         (names (mapcar #'buffer-name bufs))
         (choice (completing-read "Switch to: " names nil t)))
    (when (and choice (not (string-empty-p choice)))
      (switch-to-buffer choice))))

(defun emacs-os-toggle-fullscreen ()
  "Toggle fullscreen frame mode (GUI)."
  (interactive)
  (if (display-graphic-p)
      (toggle-frame-fullscreen)
    (message "TUI fills terminal natively.")))

(provide 'emacs-os-workspaces)
;;; emacs-os-workspaces.el ends here
