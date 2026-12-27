;;; emacs-os-dashboard.el --- Unified GUI/TUI Home Dashboard & Widgets -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'emacs-os-theme)
(require 'emacs-os-client)

(defvar emacs-os-dashboard-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "g") #'emacs-os-dashboard-refresh)
    (define-key map (kbd "f") #'emacs-os-files-open)
    (define-key map (kbd "t") #'emacs-os-tasks-open)
    (define-key map (kbd "n") #'emacs-os-notes-new)
    (define-key map (kbd "c") #'emacs-os-calc-open)
    (define-key map (kbd "b") #'emacs-os-browser-open)
    (define-key map (kbd "m") #'emacs-os-mail-open)
    (define-key map (kbd "a") #'emacs-os-assistant-open)
    (define-key map (kbd "s") #'emacs-os-settings-open)
    (define-key map (kbd "p") #'emacs-os-store-open)
    (define-key map (kbd "x") #'emacs-os-terminal-open)
    (define-key map (kbd "k") #'emacs-os-palette-open)
    map)
  "Keymap for the Emacs OS Home Dashboard.")

(define-derived-mode emacs-os-dashboard-mode special-mode "Emacs-OS-Home"
  "Interactive visual workspace dashboard with 7 live widgets."
  (setq truncate-lines nil
        cursor-type nil)
  (setq-local header-line-format
              (propertize "  EMACS OS HOME   |   [k] Command Palette   [f] Files   [t] Tasks   [b] Web   [x] Terminal   [a] Assistant   [g] Refresh"
                          'face 'emacs-os-bar-face)))

(defun emacs-os--insert-card (title lines &optional action-label action-fn)
  "Insert a clean bordered widget card suitable for both GUI and TUI."
  (let* ((w 68)
         (top (concat "  ╭─ " title " " (make-string (max 2 (- w (length title) 4)) ?─) "╮\n"))
         (bot (concat "  ╰" (make-string w ?─) "╯\n")))
    (insert (propertize top 'face 'emacs-os-card-header-face))
    (dolist (ln lines)
      (let* ((padded (if (< (length ln) (- w 2))
                         (concat ln (make-string (- w 2 (length ln)) ?\s))
                       (substring ln 0 (- w 2)))))
        (insert (propertize "  │ " 'face 'emacs-os-muted-face)
                (propertize padded 'face 'emacs-os-card-face)
                (propertize " │\n" 'face 'emacs-os-muted-face))))
    (when (and action-label action-fn)
      (insert (propertize "  │ " 'face 'emacs-os-muted-face))
      (insert-text-button (format "[ %s ]" action-label)
                          'face 'emacs-os-button-face
                          'action (lambda (_) (funcall action-fn)))
      (insert "\n"))
    (insert (propertize bot 'face 'emacs-os-muted-face))))

(defun emacs-os--insert-app-dock ()
  "Insert clickable quick-launch app pills."
  (insert "  ")
  (dolist (spec '(("Search (Ctrl+K)" . emacs-os-palette-open)
                  ("Files" . emacs-os-files-open)
                  ("Tasks" . emacs-os-tasks-open)
                  ("Notes" . emacs-os-notes-new)
                  ("Mail" . emacs-os-mail-open)
                  ("Calendar" . emacs-os-calendar-open)
                  ("Browser" . emacs-os-browser-open)
                  ("Terminal" . emacs-os-terminal-open)
                  ("Calc" . emacs-os-calc-open)
                  ("Clipboard" . emacs-os-clipboard-open)
                  ("Store" . emacs-os-store-open)
                  ("TaskMan" . emacs-os-taskman-open)
                  ("Settings" . emacs-os-settings-open)))
    (insert-text-button (format " %s " (car spec))
                        'face 'emacs-os-button-face
                        'action (lambda (_) (when (fboundp (cdr spec)) (funcall (cdr spec)))))
    (insert " "))
  (insert "\n\n"))

(defun emacs-os-dashboard-render ()
  "Render the 7 live widgets and quick launcher into `*Emacs OS Home*'."
  (let ((buf (get-buffer-create "*Emacs OS Home*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'emacs-os-dashboard-mode)
        (emacs-os-dashboard-mode))
      (let* ((inhibit-read-only t)
             (session (emacs-os-rpc-safe "session.status"))
             (active (alist-get 'active session))
             (user-name (or (alist-get 'display_name active) "Local User"))
             (metrics (emacs-os-rpc-safe "system.metrics"))
             (tasks (emacs-os-rpc-safe "tasks.list"))
             (widgets (emacs-os-rpc-safe "widgets.get"))
             (drafts (emacs-os-rpc-safe "recovery.list_drafts"))
             (open-tasks (cl-remove-if (lambda (c) (equal (alist-get 'bucket c) "Done")) tasks))
             (note-widget (cl-find-if (lambda (w) (equal (alist-get 'kind w) "note")) widgets))
             (note-txt (or (alist-get 'note_text note-widget) "Click Edit Note to jot down a scratch note.")))
        (erase-buffer)
        (insert "\n")
        (insert (propertize (format "  Welcome back, %s\n" user-name) 'face 'emacs-os-title-face))
        (insert (propertize (format "  Emacs OS %s  |  %s mode  |  ISO Week %s  |  %s\n\n"
                                    (if (fboundp 'emacs-os-version) (emacs-os-version) "0.1.0")
                                    (if (display-graphic-p) "GUI" "TUI")
                                    (format-time-string "%V")
                                    (format-time-string "%A, %d %B %Y  %H:%M"))
                            'face 'emacs-os-muted-face))

        (emacs-os--insert-app-dock)

        (when (> (length drafts) 0)
          (emacs-os--insert-card
           (format "Crash Recovery (%d unsaved draft%s)" (length drafts) (if (= (length drafts) 1) "" "s"))
           (mapcar (lambda (d) (format "• %s (%s)" (alist-get 'title d) (alist-get 'saved_at d)))
                   (seq-take drafts 3))
           "Recover Drafts"
           #'emacs-os-recovery-open))

        ;; 1. Clock & Calendar Widget
        (emacs-os--insert-card
         "Clock & Calendar"
         (list (format "Time: %s    ISO Week: W%s" (format-time-string "%H:%M:%S %Z") (format-time-string "%V"))
               (format "Date: %s" (format-time-string "%A, %d %B %Y")))
         "Open Calendar"
         #'emacs-os-calendar-open)

        ;; 2. Tasks Kanban Widget
        (emacs-os--insert-card
         (format "Kanban Tasks (%d open)" (length open-tasks))
         (if (null open-tasks)
             '("All caught up! No pending tasks.")
           (mapcar (lambda (c)
                     (format "[%s] %s (%s)"
                             (alist-get 'bucket c)
                             (alist-get 'title c)
                             (alist-get 'priority c)))
                   (seq-take open-tasks 4)))
         "Open Kanban Board"
         #'emacs-os-tasks-open)

        ;; 3. Quick Scratch Note Widget
        (emacs-os--insert-card
         "Quick Note"
         (seq-take (split-string note-txt "\n") 3)
         "Edit Scratch Note"
         #'emacs-os-dashboard-edit-note)

        ;; 4. Mail & Comms Widget
        (emacs-os--insert-card
         "Mail & Messages"
         '("Unified native composer + webmail/IMAP/Graph ready."
           "Drafts stay local until you explicitly send.")
         "Open Mail"
         #'emacs-os-mail-open)

        ;; 5. Weather Widget
        (emacs-os--insert-card
         "Weather (Bright Sky / DWD)"
         '("Privacy-preserving weather (0.01 deg rounding, no API key)."
           "Click Fetch Weather to refresh for your chosen city.")
         "Fetch Weather"
         #'emacs-os-weather-refresh)

        ;; 6. Workspace System Telemetry Widget (scoped strictly to this workspace)
        (emacs-os--insert-card
         "Workspace System"
         (if metrics
             (list (format "Daemon PID: %s   Uptime: %ss   Managed Apps: %s"
                           (alist-get 'daemon_pid metrics)
                           (alist-get 'uptime_seconds metrics)
                           (alist-get 'managed_processes metrics))
                   (format "Enclave Disk: %.1f KB   Platform: %s/%s"
                           (/ (float (or (alist-get 'workspace_bytes metrics) 0)) 1024.0)
                           (alist-get 'platform metrics)
                           (alist-get 'arch metrics)))
           '("Daemon offline (standalone Emacs mode)."))
         "Open Task Manager"
         #'emacs-os-taskman-open)

        (goto-char (point-min))))
    buf))

(defun emacs-os-dashboard-open ()
  "Switch to the Emacs OS Home Dashboard."
  (interactive)
  (let ((buf (emacs-os-dashboard-render)))
    (switch-to-buffer buf)))

(defun emacs-os-dashboard-refresh ()
  "Refresh all live widgets on the Home Dashboard."
  (interactive)
  (emacs-os-dashboard-render)
  (message "Dashboard refreshed."))

(defun emacs-os-dashboard-edit-note ()
  "Edit the Quick Note widget and persist it to the enclave."
  (interactive)
  (let* ((widgets (emacs-os-rpc-safe "widgets.get"))
         (note-w (cl-find-if (lambda (w) (equal (alist-get 'kind w) "note")) widgets))
         (cur (or (alist-get 'note_text note-w) ""))
         (updated (read-string "Quick Note: " cur)))
    (when note-w
      (setf (alist-get 'note_text note-w) updated)
      (emacs-os-rpc-safe "widgets.save" `((widgets . ,(vconcat widgets)))))
    (emacs-os-dashboard-render)))

(defun emacs-os-weather-refresh ()
  "Fetch live weather from daemon and show it via notification."
  (interactive)
  (let ((rep (emacs-os-rpc-safe "widgets.weather"
                                '((lat . 52.37) (lon . 4.90) (location . "Amsterdam")))))
    (if rep
        (emacs-os-notify "Weather"
                         (format "%s: %.1f C" (alist-get 'location rep) (alist-get 'temp_c rep))
                         (format "%s, wind %.1f km/h (%s)"
                                 (alist-get 'condition rep)
                                 (alist-get 'wind_kmh rep)
                                 (alist-get 'source rep))
                         'info)
      (emacs-os-notify "Weather" "Unavailable" "Offline or blocked by workspace policy." 'warning))))

(provide 'emacs-os-dashboard)
;;; emacs-os-dashboard.el ends here
