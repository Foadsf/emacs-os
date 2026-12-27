;;; emacs-os-workspaces.el --- Virtual desktops, tiling, and top bar -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Up to 8 virtual desktops (tab-bar backed), window snapping/tiling presets,
;; quick switcher, top workspace bar with ISO week & clock, and session resume.

;;; Code:

(require 'tab-bar)
(require 'winner)
(require 'emacs-os-theme)
(require 'emacs-os-notifications)

(defconst emacs-os-max-workspaces 8
  "Maximum number of virtual desktops.")

(defvar emacs-os-workspace-names
  '("1 Home" "2 Work" "3 Dev" "4 Comms")
  "Default initial virtual desktop labels.")

(defvar emacs-os-bar-timer nil
  "Periodic timer refreshing top workspace clock and status.")

(defun emacs-os--iso-week-clock ()
  "Format ISO week and current clock for the workspace top bar."
  (let ((alerts (emacs-os-unread-notification-count))
        (dnd (if emacs-os-focus-assist " DND" "")))
    (concat
     (propertize " [Ctrl+K Search] " 'face 'emacs-os-kbd-face)
     "  "
     (if (> alerts 0)
         (propertize (format " [%d Alerts] " alerts) 'face 'emacs-os-warning-face)
       (propertize " [0 Alerts] " 'face 'emacs-os-muted-face))
     (propertize dnd 'face 'emacs-os-warning-face)
     "  "
     (propertize (format-time-string "W%V  %a %d %b  %H:%M ") 'face 'emacs-os-accent-face))))

(defun emacs-os-workspaces-init ()
  "Initialize virtual desktops, top bar, mode-line, and layout history."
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

(defun emacs-os-configure-modeline ()
  "Set a sleek, informative bottom status bar."
  (setq-default
   mode-line-format
   '(" "
     (:eval (propertize " EMACS OS " 'face 'emacs-os-bar-active-face))
     "  "
     (:eval (propertize (format "%s" (buffer-name)) 'face 'emacs-os-accent-face))
     "  "
     (:eval (if (buffer-modified-p)
                (propertize "[Unsaved]" 'face 'emacs-os-warning-face)
              (propertize "[Saved]" 'face 'emacs-os-muted-face)))
     "   "
     (:eval (propertize (format "Keys:%s" (if (boundp 'emacs-os-keymap-profile)
                                              emacs-os-keymap-profile
                                            'cua))
                        'face 'emacs-os-kbd-face))
     "   "
     (:eval (propertize (if (display-graphic-p) "GUI" "TUI") 'face 'emacs-os-muted-face))
     "   "
     (:eval (propertize "Ctrl+K:Palette  Alt+1..8:Desktops  Ctrl+Alt+C:Assistant"
                        'face 'emacs-os-muted-face)))))

(defun emacs-os-switch-workspace (n)
  "Switch to virtual desktop N (1..8), creating it if needed."
  (interactive "nWorkspace (1-8): ")
  (when (and (>= n 1) (<= n emacs-os-max-workspaces))
    (while (< (length (tab-bar-tabs)) n)
      (tab-bar-new-tab)
      (tab-bar-rename-tab (format "Desktop %d" (length (tab-bar-tabs)))))
    (tab-bar-select-tab n)
    (message "Workspace %d active" n)))

(defun emacs-os-new-workspace (&optional name)
  "Create a new virtual desktop up to `emacs-os-max-workspaces'."
  (interactive "sWorkspace name (optional): ")
  (if (>= (length (tab-bar-tabs)) emacs-os-max-workspaces)
      (message "Maximum %d workspaces reached." emacs-os-max-workspaces)
    (tab-bar-new-tab)
    (let ((label (if (and name (not (string-empty-p name)))
                     name
                   (format "Desktop %d" (length (tab-bar-tabs))))))
      (tab-bar-rename-tab label)
      (when (fboundp 'emacs-os-dashboard-open)
        (emacs-os-dashboard-open))
      (message "Created workspace: %s" label))))

;; Window Tiling & Snap Presets (GUI + TUI identical behavior)
(defun emacs-os-tile-halves ()
  "Tile frame into clean left/right halves."
  (interactive)
  (delete-other-windows)
  (split-window-right)
  (balance-windows)
  (message "Layout: Left / Right halves"))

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
  (message "Layout: 2x2 Quarters"))

(defun emacs-os-tile-focus ()
  "Maximize the active window (focus mode); use `winner-undo' to restore."
  (interactive)
  (delete-other-windows)
  (message "Layout: Focus (maximized)"))

(defun emacs-os-tile-restore ()
  "Restore previous window tiling layout."
  (interactive)
  (winner-undo)
  (message "Layout restored"))

(defun emacs-os-quick-switcher ()
  "Interactive app/buffer quick switcher (Alt+Tab style)."
  (interactive)
  (let* ((bufs (cl-remove-if
                (lambda (b) (string-prefix-p " " (buffer-name b)))
                (buffer-list)))
         (names (mapcar #'buffer-name bufs))
         (choice (completing-read "Switch to window/app: " names nil t)))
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
