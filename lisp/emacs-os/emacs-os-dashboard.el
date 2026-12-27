;;; emacs-os-dashboard.el --- Responsive GUI/TUI Home Dashboard & 7 Live Widgets -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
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
    (define-key map (kbd "T") #'emacs-os-cycle-theme)
    map)
  "Keymap for the Emacs OS Home Dashboard.")

(define-derived-mode emacs-os-dashboard-mode special-mode "Emacs-OS-Home"
  "Interactive visual workspace dashboard with 7 live widgets."
  (setq truncate-lines t
        cursor-type nil)
  (setq-local header-line-format
              (propertize "  EMACS OS  |  [k] Palette  [f] Files  [t] Tasks  [b] Web  [x] Terminal  [a] Assistant  [T] Theme  [g] Refresh"
                          'face 'emacs-os-bar-face)))

(defun emacs-os--pad-str (s width)
  "Pad or truncate string S to exact display WIDTH."
  (let ((len (length s)))
    (cond
     ((< len width) (concat s (make-string (- width len) ?\s)))
     ((> len width) (concat (substring s 0 (max 0 (- width 3))) "..."))
     (t s))))

(defun emacs-os--build-card-lines (title body-lines width)
  "Return a list of strings forming a bordered card of total WIDTH."
  (let* ((inner (- width 4))
         (hdr (concat "╭─ " title " " (make-string (max 1 (- width (length title) 5)) ?─) "╮"))
         (bot (concat "╰" (make-string (- width 2) ?─) "╯")))
    (append
     (list (propertize hdr 'face 'emacs-os-card-header-face))
     (mapcar (lambda (ln)
               (concat (propertize "│ " 'face 'emacs-os-muted-face)
                       (propertize (emacs-os--pad-str ln inner) 'face 'emacs-os-card-face)
                       (propertize " │" 'face 'emacs-os-muted-face)))
             body-lines)
     (list (propertize bot 'face 'emacs-os-muted-face)))))

(defun emacs-os--insert-card-pair (left-title left-lines right-title right-lines)
  "Insert two cards side by side sized dynamically to the active window width."
  (let* ((avail (max 60 (window-body-width)))
         (two-col (>= avail 88))
         (w (if two-col (min 48 (max 38 (/ (- avail 7) 2))) (min 68 (- avail 4))))
         (h (max (length left-lines) (length right-lines) 3))
         (l-pad (append left-lines (make-list (max 0 (- h (length left-lines))) "")))
         (r-pad (append right-lines (make-list (max 0 (- h (length right-lines))) ""))))
    (if two-col
        (let ((lc (emacs-os--build-card-lines left-title l-pad w))
              (rc (emacs-os--build-card-lines right-title r-pad w)))
          (cl-mapc (lambda (a b) (insert "  " a "  " b "\n")) lc rc)
          (insert "\n"))
      (dolist (ln (emacs-os--build-card-lines left-title left-lines w))
        (insert "  " ln "\n"))
      (insert "\n")
      (dolist (ln (emacs-os--build-card-lines right-title right-lines w))
        (insert "  " ln "\n"))
      (insert "\n"))))

(defun emacs-os--insert-app-dock ()
  "Insert clickable quick-launch app pills across two balanced rows."
  (dolist (row '((("Search (Ctrl+K)" . emacs-os-palette-open)
                  ("Files" . emacs-os-files-open)
                  ("Tasks" . emacs-os-tasks-open)
                  ("Notes" . emacs-os-notes-new)
                  ("Mail" . emacs-os-mail-open)
                  ("Calendar" . emacs-os-calendar-open)
                  ("Browser" . emacs-os-browser-open))
                 (("Terminal" . emacs-os-terminal-open)
                  ("Calc" . emacs-os-calc-open)
                  ("Clipboard" . emacs-os-clipboard-open)
                  ("App Store" . emacs-os-store-open)
                  ("Task Manager" . emacs-os-taskman-open)
                  ("Diagnostics" . emacs-os-diagnostics-open)
                  ("Settings" . emacs-os-settings-open))))
    (insert "  ")
    (dolist (spec row)
      (insert-text-button (format " %s " (car spec))
                          'face 'emacs-os-button-face
                          'action (lambda (_) (when (fboundp (cdr spec)) (funcall (cdr spec)))))
      (insert " "))
    (insert "\n"))
  (insert "\n"))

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
             (mail (emacs-os-rpc-safe "mail.list"))
             (events (emacs-os-rpc-safe "calendar.list"))
             (sync (emacs-os-rpc-safe "sync.status"))
             (widgets (emacs-os-rpc-safe "widgets.get"))
             (open-tasks (cl-remove-if (lambda (c) (equal (alist-get 'bucket c) "Done")) tasks))
             (unread-mail (length (cl-remove-if-not (lambda (m) (alist-get 'unread m)) mail)))
             (note-widget (cl-find-if (lambda (w) (equal (alist-get 'kind w) "note")) widgets))
             (note-txt (or (alist-get 'note_text note-widget) "Capture quick thoughts inside your enclave.")))
        (erase-buffer)
        (insert "\n")
        (insert (propertize (format "  Welcome back, %s   " user-name) 'face 'emacs-os-title-face))
        (dolist (th '(obsidian alabaster nordic high-contrast))
          (insert-text-button (format " %s " th)
                              'face (if (eq emacs-os-current-theme th)
                                        'emacs-os-bar-active-face
                                      'emacs-os-button-face)
                              'action (let ((target th))
                                        (lambda (_)
                                          (emacs-os-apply-theme target)
                                          (emacs-os-dashboard-render))))
          (insert " "))
        (insert "\n")
        (insert (propertize (format "  Emacs OS %s  |  %s  |  ISO Week W%s  |  %s  |  Sync: %s\n\n"
                                    (if (fboundp 'emacs-os-version) (emacs-os-version) "0.2.0")
                                    (if (display-graphic-p) "GUI" "TUI")
                                    (format-time-string "%V")
                                    (format-time-string "%A, %d %B %Y  %H:%M")
                                    (or (alist-get 'state sync) "local"))
                            'face 'emacs-os-muted-face))

        (emacs-os--insert-app-dock)

        ;; Row 1: Clock & Calendar | Kanban Tasks
        (emacs-os--insert-card-pair
         "Clock & Calendar"
         (list (format "Time: %s  (ISO W%s)" (format-time-string "%H:%M:%S %z") (format-time-string "%V"))
               (format "Date: %s" (format-time-string "%A, %d %B %Y"))
               (format "Agenda: %d scheduled event(s)" (length events)))
         (format "Kanban Tasks (%d open)" (length open-tasks))
         (if (null open-tasks)
             '("All caught up! No pending tasks.")
           (mapcar (lambda (c)
                     (format "[%s] %s" (alist-get 'bucket c) (alist-get 'title c)))
                   (seq-take open-tasks 3))))

        ;; Row 2: Mail & Comms | Quick Scratch Note
        (emacs-os--insert-card-pair
         (format "Mail & Messages (%d unread)" unread-mail)
         (if (null mail)
             '("Inbox empty. Drafts stay local until sent.")
           (mapcar (lambda (m)
                     (format "%s %s" (if (alist-get 'unread m) "*" " ") (alist-get 'subject m)))
                   (seq-take mail 3)))
         "Quick Note"
         (seq-take (split-string note-txt "\n") 3))

        ;; Row 3: Weather | Workspace System Telemetry
        (emacs-os--insert-card-pair
         "Weather (Bright Sky / DWD)"
         '("Privacy-preserving weather (0.01 deg, no key)."
           "Use Command Palette -> Weather to refresh."
           "Honors workspace policy weather=block.")
         "Workspace System"
         (if metrics
             (list (format "Daemon PID: %s  Uptime: %ss  Apps: %s"
                           (alist-get 'daemon_pid metrics)
                           (alist-get 'uptime_seconds metrics)
                           (alist-get 'managed_processes metrics))
                   (format "Enclave Disk: %.1f KB"
                           (/ (float (or (alist-get 'workspace_bytes metrics) 0)) 1024.0))
                   (format "Target: %s / %s"
                           (alist-get 'platform metrics)
                           (alist-get 'arch metrics)))
           '("Standalone Emacs mode (daemon offline).")))

        (insert "  ")
        (insert-text-button " Edit Note " 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-dashboard-edit-note)))
        (insert " ")
        (insert-text-button " Weather " 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-weather-refresh)))
        (insert " ")
        (insert-text-button " Assistant (Ctrl+Alt+C) " 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-assistant-open)))
        (insert " ")
        (insert-text-button " Shortcuts (Ctrl+Alt+/) " 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-shortcuts-open)))
        (insert "\n")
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
