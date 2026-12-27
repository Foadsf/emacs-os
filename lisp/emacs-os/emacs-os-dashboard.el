;;; emacs-os-dashboard.el --- Calm, minimal GUI/TUI Home Dashboard -*- lexical-binding: t; -*-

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
    (define-key map (kbd "w") #'emacs-os-weather-refresh)
    (define-key map (kbd "b") #'emacs-os-browser-open)
    (define-key map (kbd "m") #'emacs-os-mail-open)
    (define-key map (kbd "a") #'emacs-os-assistant-open)
    (define-key map (kbd "s") #'emacs-os-settings-open)
    (define-key map (kbd "x") #'emacs-os-terminal-open)
    (define-key map (kbd "k") #'emacs-os-palette-open)
    (define-key map (kbd "/") #'emacs-os-palette-open)
    (define-key map (kbd "T") #'emacs-os-cycle-theme)
    (define-key map (kbd "?") #'emacs-os-shortcuts-open)
    map)
  "Keymap for the Emacs OS Home Dashboard.")

(define-derived-mode emacs-os-dashboard-mode special-mode "Home"
  "Calm, minimal visual workspace dashboard across GUI and TUI."
  (setq truncate-lines t
        cursor-type nil)
  ;; Keep Home clean: no duplicate header-line under the top tab-bar.
  (setq-local header-line-format nil))

(defun emacs-os--greeting ()
  "Return a natural time-of-day greeting."
  (let ((hr (string-to-number (format-time-string "%H"))))
    (cond
     ((< hr 12) "Good morning")
     ((< hr 18) "Good afternoon")
     (t "Good evening"))))

(defun emacs-os--pad-str (s width)
  "Pad or truncate string S to exact display WIDTH."
  (let ((len (string-width s)))
    (cond
     ((< len width) (concat s (make-string (- width len) ?\s)))
     ((> len width) (concat (truncate-string-to-width s (max 0 (- width 1))) "…"))
     (t s))))

(defun emacs-os--build-card-lines (title body-lines width)
  "Return clean, single-border rounded card lines of exact WIDTH."
  (let* ((inner (- width 6))
         (rule-len (max 1 (- width (string-width title) 5)))
         (top (concat (propertize "╭─ " 'face 'emacs-os-card-border-face)
                      (propertize title 'face 'emacs-os-card-header-face)
                      (propertize (concat " " (make-string rule-len ?─) "╮") 'face 'emacs-os-card-border-face)))
         (bot (propertize (concat "╰" (make-string (- width 2) ?─) "╯") 'face 'emacs-os-card-border-face)))
    (append
     (list top)
     (mapcar (lambda (ln)
               (let ((txt (if (stringp ln) ln (car ln)))
                     (fc (if (consp ln) (cdr ln) 'emacs-os-card-face)))
                 (concat (propertize "│  " 'face 'emacs-os-card-border-face)
                         (propertize (emacs-os--pad-str txt inner) 'face fc)
                         (propertize "  │" 'face 'emacs-os-card-border-face))))
             body-lines)
     (list bot))))

(defun emacs-os--grid-metrics ()
  "Compute responsive `(two-col card-w grid-w)' for the active window width."
  (let* ((avail (max 60 (window-body-width)))
         (two-col (>= avail 82))
         (card-w (if two-col (min 43 (max 36 (/ (- avail 8) 2))) (min 68 (- avail 4))))
         (grid-w (if two-col (+ (* 2 card-w) 2) card-w)))
    (list two-col card-w grid-w)))

(defun emacs-os--insert-card-pair (left-title left-lines right-title right-lines)
  "Insert two balanced cards sized dynamically to the active window width."
  (pcase-let* ((`(,two-col ,w ,_grid) (emacs-os--grid-metrics))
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

(defun emacs-os--insert-spotlight-bar (grid-w)
  "Insert a clean Spotlight-style search pill aligned to GRID-W."
  (let* ((bar-w (max 48 (- grid-w 4)))
         (left-txt "  Search apps, files, tasks, or commands…")
         (right-txt "Ctrl+K / Cmd+K  ")
         (gap (max 2 (- bar-w (string-width left-txt) (string-width right-txt))))
         (label (concat left-txt (make-string gap ?\s) right-txt)))
    (insert "  ")
    (insert-text-button label
                        'face 'emacs-os-search-face
                        'action (lambda (_) (emacs-os-palette-open)))
    (insert "\n\n")))

(defun emacs-os--insert-primary-dock ()
  "Insert a single uncluttered row of essential daily apps."
  (insert "  ")
  (dolist (spec '(("Files" . emacs-os-files-open)
                  ("Notes" . emacs-os-notes-new)
                  ("Tasks" . emacs-os-tasks-open)
                  ("Mail" . emacs-os-mail-open)
                  ("Calendar" . emacs-os-calendar-open)
                  ("Browser" . emacs-os-browser-open)
                  ("Terminal" . emacs-os-terminal-open)
                  ("Settings" . emacs-os-settings-open)))
    (insert-text-button (format " %s " (car spec))
                        'face 'emacs-os-button-face
                        'action (lambda (_) (when (fboundp (cdr spec)) (funcall (cdr spec)))))
    (insert " "))
  (insert "\n\n"))

(defun emacs-os-dashboard-render ()
  "Render the calm, minimal Home Dashboard into `*Emacs OS Home*'."
  (let ((buf (get-buffer-create "*Emacs OS Home*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'emacs-os-dashboard-mode)
        (emacs-os-dashboard-mode))
      (let* ((inhibit-read-only t)
             (grid-w (nth 2 (emacs-os--grid-metrics)))
             (session (emacs-os-rpc-safe "session.status"))
             (active (alist-get 'active session))
             (user-name (or (alist-get 'display_name active) "Local User"))
             (tasks (emacs-os-rpc-safe "tasks.list"))
             (mail (emacs-os-rpc-safe "mail.list"))
             (events (emacs-os-rpc-safe "calendar.list"))
             (widgets (emacs-os-rpc-safe "widgets.get"))
             (open-tasks (cl-remove-if (lambda (c) (equal (alist-get 'bucket c) "Done")) tasks))
             (unread-mail (length (cl-remove-if-not (lambda (m) (alist-get 'unread m)) mail)))
             (note-widget (cl-find-if (lambda (w) (equal (alist-get 'kind w) "note")) widgets))
             (note-txt (or (alist-get 'note_text note-widget) "Capture quick thoughts here.")))
        (erase-buffer)
        (insert "\n")
        (insert "  " (propertize (format "%s, %s" (emacs-os--greeting) user-name)
                                 'face 'emacs-os-title-face)
                "\n")
        (insert "  " (propertize (format "%s  ·  ISO Week W%s\n\n"
                                         (format-time-string "%A, %d %B %Y  ·  %H:%M")
                                         (format-time-string "%V"))
                                 'face 'emacs-os-muted-face))

        (emacs-os--insert-spotlight-bar grid-w)
        (emacs-os--insert-primary-dock)

        ;; Row 1: Today & Schedule | Tasks
        (emacs-os--insert-card-pair
         "Today"
         (list (cons (format-time-string "%H:%M  (%A, %d %b)") 'emacs-os-accent-face)
               (cons (if (null events)
                         "No events scheduled today."
                       (format "%d event(s) on your calendar" (length events)))
                     'emacs-os-muted-face)
               (cons "c Calculator  ·  w Weather" 'emacs-os-muted-face))
         (format "Tasks (%d open)" (length open-tasks))
         (if (null open-tasks)
             (list (cons "All caught up." 'emacs-os-success-face)
                   (cons "Press t to open your Kanban board." 'emacs-os-muted-face))
           (mapcar (lambda (c)
                     (cons (format "● %s" (alist-get 'title c)) 'emacs-os-card-face))
                   (seq-take open-tasks 3))))

        ;; Row 2: Inbox & Notes | Quick Note
        (emacs-os--insert-card-pair
         (format "Inbox (%d unread)" unread-mail)
         (if (null mail)
             (list (cons "Inbox zero." 'emacs-os-success-face)
                   (cons "Press m to compose or check mail." 'emacs-os-muted-face))
           (mapcar (lambda (m)
                     (cons (format "%s %s"
                                   (if (alist-get 'unread m) "●" "○")
                                   (alist-get 'subject m))
                           (if (alist-get 'unread m) 'emacs-os-card-face 'emacs-os-muted-face)))
                   (seq-take mail 3)))
         "Quick Note"
         (mapcar (lambda (ln) (cons ln 'emacs-os-card-face))
                 (seq-take (split-string note-txt "\n") 3)))

        ;; Subtle footer utility links (no button soup)
        (insert "  ")
        (insert-text-button "Edit Note" 'face 'emacs-os-muted-face
                            'action (lambda (_) (emacs-os-dashboard-edit-note)))
        (insert (propertize "   ·   " 'face 'emacs-os-muted-face))
        (insert-text-button "Weather" 'face 'emacs-os-muted-face
                            'action (lambda (_) (emacs-os-weather-refresh)))
        (insert (propertize "   ·   " 'face 'emacs-os-muted-face))
        (insert-text-button (format "Theme: %s" emacs-os-current-theme)
                            'face 'emacs-os-muted-face
                            'action (lambda (_) (emacs-os-cycle-theme)))
        (insert (propertize "   ·   " 'face 'emacs-os-muted-face))
        (insert-text-button "Assistant" 'face 'emacs-os-muted-face
                            'action (lambda (_) (emacs-os-assistant-open)))
        (insert (propertize "   ·   " 'face 'emacs-os-muted-face))
        (insert-text-button "Shortcuts (F1)" 'face 'emacs-os-muted-face
                            'action (lambda (_) (emacs-os-shortcuts-open)))
        (insert "\n")
        (goto-char (point-min))))
    buf))

(defvar-local emacs-os--last-render-width nil)

(defun emacs-os--dashboard-on-resize (frame)
  "Re-render Home Dashboard smoothly when FRAME width changes."
  (when-let* ((buf (get-buffer "*Emacs OS Home*"))
              (win (get-buffer-window buf frame)))
    (let ((w (window-body-width win)))
      (with-current-buffer buf
        (unless (equal w emacs-os--last-render-width)
          (setq emacs-os--last-render-width w)
          (with-selected-window win
            (emacs-os-dashboard-render)))))))

(defun emacs-os-dashboard-open ()
  "Switch to the Emacs OS Home Dashboard."
  (interactive)
  (add-hook 'window-size-change-functions #'emacs-os--dashboard-on-resize)
  (let ((buf (emacs-os-dashboard-render)))
    (switch-to-buffer buf)))

(defun emacs-os-dashboard-refresh ()
  "Refresh all live widgets on the Home Dashboard."
  (interactive)
  (emacs-os-dashboard-render)
  (message "Refreshed."))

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
