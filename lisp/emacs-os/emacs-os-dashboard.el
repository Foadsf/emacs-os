;;; emacs-os-dashboard.el --- Flagship Modern SVG & Proportional Home Dashboard -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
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
    (define-key map (kbd "p") #'emacs-os-pdf-open)
    (define-key map (kbd "i") #'emacs-os-pictures-open)
    (define-key map (kbd "u") #'emacs-os-music-open)
    (define-key map (kbd "l") #'emacs-os-tags-open)
    (define-key map (kbd "o") #'emacs-os-office-open)
    (define-key map (kbd "a") #'emacs-os-assistant-open)
    (define-key map (kbd "A") #'emacs-os-accounts-open)
    (define-key map (kbd "s") #'emacs-os-settings-open)
    (define-key map (kbd "x") #'emacs-os-terminal-open)
    (define-key map (kbd "k") #'emacs-os-palette-open)
    (define-key map (kbd "/") #'emacs-os-palette-open)
    (define-key map (kbd "T") #'emacs-os-cycle-theme)
    (define-key map (kbd "?") #'emacs-os-shortcuts-open)
    map)
  "Keymap for the Emacs OS Home Dashboard.")

(define-derived-mode emacs-os-dashboard-mode special-mode "Home"
  "Calm, modern visual workspace dashboard across GUI and TUI."
  (setq truncate-lines t
        cursor-type nil)
  (setq-local header-line-format nil)
  (emacs-os-ui-setup-buffer))

(defun emacs-os--greeting ()
  "Return a natural time-of-day greeting."
  (let ((hr (string-to-number (format-time-string "%H"))))
    (cond
     ((< hr 12) "Good morning")
     ((< hr 18) "Good afternoon")
     (t "Good evening"))))

(defun emacs-os--pad-str (s width)
  "Pad or truncate string S to exact display WIDTH (TUI fallback)."
  (let ((len (string-width s)))
    (cond
     ((< len width) (concat s (make-string (- width len) ?\s)))
     ((> len width) (concat (truncate-string-to-width s (max 0 (- width 1))) "…"))
     (t s))))

(defun emacs-os--build-tui-card (title body-lines width)
  "Return crisp single-border rounded card lines of exact WIDTH for TUI frames."
  (let* ((inner (- width 6))
         (rule-len (max 1 (- width (string-width title) 5)))
         (top (concat (propertize "╭─ " 'face 'emacs-os-card-border-face)
                      (propertize title 'face 'emacs-os-card-header-face)
                      (propertize (concat " " (make-string rule-len ?─) "╮") 'face 'emacs-os-card-border-face)))
         (bot (propertize (concat "╰" (make-string (- width 2) ?─) "╯") 'face 'emacs-os-card-border-face)))
    (append
     (list top)
     (mapcar (lambda (ln)
               (let ((txt (if (consp ln) (car ln) ln))
                     (fc (if (consp ln)
                             (pcase (cdr ln)
                               ('accent 'emacs-os-accent-face)
                               ('amber 'emacs-os-amber-face)
                               ('success 'emacs-os-success-face)
                               ('muted 'emacs-os-muted-face)
                               (_ 'emacs-os-card-face))
                           'emacs-os-card-face)))
                 (concat (propertize "│  " 'face 'emacs-os-card-border-face)
                         (propertize (emacs-os--pad-str txt inner) 'face fc)
                         (propertize "  │" 'face 'emacs-os-card-border-face))))
             body-lines)
     (list bot))))

(defun emacs-os--insert-tui-card-pair (l-title l-lines r-title r-lines)
  "Render a balanced 2-column (or 1-column on narrow TUI) card pair."
  (let* ((avail (max 56 (window-body-width)))
         (two-col (>= avail 82))
         (w (if two-col (min 43 (max 35 (/ (- avail 8) 2))) (min 66 (- avail 4))))
         (h (max (length l-lines) (length r-lines) 3))
         (lp (append l-lines (make-list (max 0 (- h (length l-lines))) "")))
         (rp (append r-lines (make-list (max 0 (- h (length r-lines))) ""))))
    (if two-col
        (cl-mapc (lambda (a b) (insert "  " a "  " b "\n"))
                 (emacs-os--build-tui-card l-title lp w)
                 (emacs-os--build-tui-card r-title rp w))
      (dolist (ln (emacs-os--build-tui-card l-title l-lines w)) (insert "  " ln "\n"))
      (insert "\n")
      (dolist (ln (emacs-os--build-tui-card r-title r-lines w)) (insert "  " ln "\n")))
    (insert "\n")))

(defun emacs-os-dashboard-render ()
  "Render the flagship modern Home Dashboard into `*Emacs OS Home*'."
  (let ((buf (get-buffer-create "*Emacs OS Home*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'emacs-os-dashboard-mode)
        (emacs-os-dashboard-mode))
      (let* ((inhibit-read-only t)
             (session (emacs-os-rpc-safe "session.status"))
             (active (alist-get 'active session))
             (user-name (or (alist-get 'display_name active) "Local User"))
             (tasks (emacs-os-rpc-safe "tasks.list"))
             (mail (emacs-os-rpc-safe "mail.list"))
             (events (emacs-os-rpc-safe "calendar.list"))
             (tags (emacs-os-rpc-safe "tags.list"))
             (music (emacs-os-rpc-safe "music.status"))
             (widgets (emacs-os-rpc-safe "widgets.get"))
             (open-tasks (cl-remove-if (lambda (c) (equal (alist-get 'bucket c) "Done")) tasks))
             (unread-mail (length (cl-remove-if-not (lambda (m) (alist-get 'unread m)) mail)))
             (note-widget (cl-find-if (lambda (w) (equal (alist-get 'kind w) "note")) widgets))
             (note-txt (or (alist-get 'note_text note-widget) "Capture quick thoughts here."))
             (today-lines
              (list (cons (format-time-string "%H:%M  (%A, %d %b)") 'hero)
                    (cons (if (null events)
                              "No events scheduled today."
                            (format "%d event(s) on your calendar" (length events)))
                          'muted)
                    (cons (format "%d file tag(s) indexed  ·  c Calc  ·  w Weather" (length tags)) 'muted)))
             (task-lines
              (if (null open-tasks)
                  (list (cons "All caught up." 'success)
                        (cons "Click this card or press t for Kanban." 'muted))
                (mapcar (lambda (c) (cons (format "• %s" (alist-get 'title c)) 'normal))
                        (seq-take open-tasks 4))))
             (mail-lines
              (if (null mail)
                  (list (cons "Inbox zero." 'success)
                        (cons "Configure IMAP/SMTP or compose draft." 'muted))
                (mapcar (lambda (m)
                          (cons (format "%s %s"
                                        (if (alist-get 'unread m) "●" "○")
                                        (alist-get 'subject m))
                                (if (alist-get 'unread m) 'normal 'muted)))
                        (seq-take mail 4))))
             (media-lines
              (if (and music (member (alist-get 'state music) '("playing" "paused")))
                  (let ((cur (alist-get 'current music)))
                    (list (cons (or (alist-get 'title cur) "Playing Track") 'amber)
                          (cons (or (alist-get 'artist cur) "Music Player") 'muted)
                          (cons (format "State: %s  ·  Vol %s%%  ·  Order: %s"
                                        (alist-get 'state music)
                                        (alist-get 'volume music)
                                        (alist-get 'order music))
                                'muted)))
                (append (mapcar (lambda (ln) (cons ln 'normal))
                                (seq-take (split-string note-txt "\n") 3))
                        (list (cons "Click to edit note or press u for Music." 'muted))))))
        (erase-buffer)
        (insert "\n  "
                (propertize (format "%s, %s" (emacs-os--greeting) user-name) 'face 'emacs-os-title-face)
                "\n  "
                (propertize (format "%s  ·  ISO Week W%s\n\n"
                                    (format-time-string "%A, %d %B %Y  ·  %H:%M")
                                    (format-time-string "%V"))
                            'face 'emacs-os-muted-face))

        (let* ((win-px (if (display-graphic-p) (max 740 (window-body-width nil t)) 760))
               (grid-px (min 920 (- win-px 48)))
               (card-w (/ (- grid-px 18) 2)))
          (insert "  ")
          (emacs-os-ui-insert-spotlight-svg grid-px #'emacs-os-palette-open)
          (insert "\n\n  ")
          ;; Quick Launch Row (crisp SVG pills in GUI, clean buttons in TUI)
          (emacs-os-ui-insert-pill "Files" 'folder #'emacs-os-files-open t)
          (insert " ")
          (emacs-os-ui-insert-pill "Mail" 'mail #'emacs-os-mail-open)
          (insert " ")
          (emacs-os-ui-insert-pill "PDF Studio" 'pdf #'emacs-os-pdf-open)
          (insert " ")
          (emacs-os-ui-insert-pill "Office" 'office #'emacs-os-office-open)
          (insert " ")
          (emacs-os-ui-insert-pill "Pictures" 'image #'emacs-os-pictures-open)
          (insert " ")
          (emacs-os-ui-insert-pill "Music" 'music #'emacs-os-music-open)
          (insert " ")
          (emacs-os-ui-insert-pill "Tags" 'tag #'emacs-os-tags-open)
          (insert " ")
          (emacs-os-ui-insert-pill "New Note" 'notes #'emacs-os-notes-new)
          (insert "\n\n")

          (if (emacs-os-svg-available-p)
              (progn
                ;; Row 1 SVG Cards
                (insert "  ")
                (emacs-os-ui-insert-card-svg
                 "Today" (format-time-string "W%V") 'calendar today-lines card-w 158 'accent #'emacs-os-calendar-open)
                (insert "   ")
                (emacs-os-ui-insert-card-svg
                 "Tasks" (format "%d open" (length open-tasks)) 'tasks task-lines card-w 158 'amber #'emacs-os-tasks-open)
                (insert "\n\n  ")
                ;; Row 2 SVG Cards
                (emacs-os-ui-insert-card-svg
                 "Inbox" (format "%d unread" unread-mail) 'mail mail-lines card-w 158 'accent #'emacs-os-mail-open)
                (insert "   ")
                (emacs-os-ui-insert-card-svg
                 (if (and music (member (alist-get 'state music) '("playing" "paused"))) "Now Playing" "Quick Note")
                 (if (and music (member (alist-get 'state music) '("playing" "paused"))) "LIVE" "Note")
                 (if (and music (member (alist-get 'state music) '("playing" "paused"))) 'music 'notes)
                 media-lines card-w 158 'teal
                 (if (and music (member (alist-get 'state music) '("playing" "paused")))
                     #'emacs-os-music-open
                   #'emacs-os-dashboard-edit-note))
                (insert "\n\n"))
            ;; TUI Clean Unicode Cards
            (emacs-os--insert-tui-card-pair
             "Today" today-lines
             (format "Tasks (%d open)" (length open-tasks)) task-lines)
            (emacs-os--insert-tui-card-pair
             (format "Inbox (%d unread)" unread-mail) mail-lines
             "Quick Note" media-lines)))

        ;; Clean bottom utility bar
        (emacs-os-ui-insert-keycap-bar
         `(("A" "Accounts (MS / Google)" ,#'emacs-os-accounts-open)
           ("F1" "Shortcuts" ,#'emacs-os-shortcuts-open)
           ("Ctrl+B" "Sidebar" ,#'emacs-os-sidebar-toggle)
           ("T" ,(format "Theme: %s" emacs-os-current-theme) ,#'emacs-os-cycle-theme)
           ("w" "Weather" ,#'emacs-os-weather-refresh)
           ("a" "Assistant" ,#'emacs-os-assistant-open)))
        (goto-char (point-min))))
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))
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
