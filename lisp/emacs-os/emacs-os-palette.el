;;; emacs-os-palette.el --- Unified Ctrl+K Command Palette & FTS5 Search -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'emacs-os-client)
(require 'emacs-os-theme)
(require 'emacs-os-workspaces)

(defconst emacs-os-palette-commands
  '(("App: Home Dashboard" . emacs-os-dashboard-open)
    ("App: File Explorer & Quick Look" . emacs-os-files-open)
    ("App: Kanban Tasks Board" . emacs-os-tasks-open)
    ("App: New Note / Editor" . emacs-os-notes-new)
    ("App: Mail & Composer" . emacs-os-mail-open)
    ("App: Calendar & ISO Week" . emacs-os-calendar-open)
    ("App: Web Browser & Web Apps" . emacs-os-browser-open)
    ("App: Interactive Terminal" . emacs-os-terminal-open)
    ("App: Calculator & Unit Converter" . emacs-os-calc-open)
    ("App: Smart Clipboard History" . emacs-os-clipboard-open)
    ("App: Portable App Store" . emacs-os-store-open)
    ("App: Task Manager" . emacs-os-taskman-open)
    ("App: Event & Diagnostics Viewer" . emacs-os-diagnostics-open)
    ("App: Settings & Accounts" . emacs-os-settings-open)
    ("App: Action Center (Notifications)" . emacs-os-notifications-open)
    ("App: Natural-Language Assistant" . emacs-os-assistant-open)
    ("Search: Full-Text File Search (FTS5)" . emacs-os-search-files)
    ("Workspace: New Virtual Desktop" . emacs-os-new-workspace)
    ("Workspace: Switch Window/App" . emacs-os-quick-switcher)
    ("Layout: Tile Left / Right Halves" . emacs-os-tile-halves)
    ("Layout: Tile Three Columns" . emacs-os-tile-thirds)
    ("Layout: Tile 2x2 Quarters" . emacs-os-tile-quarters)
    ("Layout: Maximize Focus" . emacs-os-tile-focus)
    ("Layout: Restore Previous Layout" . emacs-os-tile-restore)
    ("Display: Cycle Theme (Obsidian/Alabaster/Nordic/HC)" . emacs-os-cycle-theme)
    ("Display: Toggle Night Light" . emacs-os-toggle-night-light)
    ("Display: Toggle Fullscreen" . emacs-os-toggle-fullscreen)
    ("Keys: Switch Keybinding Profile (CUA/Emacs/Vim)" . emacs-os-select-keymap-profile)
    ("Keys: Show Shortcuts Cheat Sheet" . emacs-os-shortcuts-open)
    ("Session: Lock Workspace" . emacs-os-session-lock)
    ("Session: Sign Out (Ephemeral Wipe)" . emacs-os-session-signout))
  "Catalog of unified palette actions.")

(defun emacs-os-palette-open ()
  "Open the unified Ctrl+K command palette across apps, commands, tasks, and buffers."
  (interactive)
  (let* ((buf-items (mapcar (lambda (b)
                              (cons (format "Window: %s" (buffer-name b))
                                    (lambda () (switch-to-buffer b))))
                            (cl-remove-if (lambda (b) (string-prefix-p " " (buffer-name b)))
                                          (buffer-list))))
         (tasks (emacs-os-rpc-safe "tasks.list"))
         (task-items (mapcar (lambda (c)
                               (cons (format "Task [%s]: %s"
                                             (alist-get 'bucket c)
                                             (alist-get 'title c))
                                     #'emacs-os-tasks-open))
                             tasks))
         (all (append emacs-os-palette-commands task-items buf-items))
         (choice (completing-read "Emacs OS Command Palette (Ctrl+K): "
                                  (mapcar #'car all) nil t)))
    (when-let ((fn (cdr (assoc choice all))))
      (if (commandp fn)
          (call-interactively fn)
        (funcall fn)))))

(defun emacs-os-search-files (&optional initial-query)
  "Search workspace files via SQLite FTS5 BM25 (supports ext: and after: filters)."
  (interactive)
  (let* ((q (or initial-query
                (read-string "Search workspace files (FTS5, e.g. 'roadmap ext:org'): ")))
         (hits (emacs-os-rpc-safe "search.query" `((query . ,q) (limit . 40)))))
    (if (null hits)
        (message "No matching files for '%s'." q)
      (let* ((choices (mapcar (lambda (h)
                                (cons (format "%s  —  %s"
                                              (alist-get 'rel_path h)
                                              (replace-regexp-in-string
                                               "[\r\n]+" " "
                                               (or (alist-get 'snippet h) "")))
                                      (alist-get 'rel_path h)))
                              hits))
             (pick (completing-read (format "FTS5 Results (%d): " (length hits))
                                    (mapcar #'car choices) nil t))
             (rel (cdr (assoc pick choices))))
        (when rel
          (emacs-os-files-open-path rel))))))

(provide 'emacs-os-palette)
;;; emacs-os-palette.el ends here
