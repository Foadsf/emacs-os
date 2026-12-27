;;; emacs-os-dashboard.el --- Responsive 1/2/3-Column Centered Bento Home Dashboard -*- lexical-binding: t; -*-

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
  "Responsive bento-grid Home Dashboard across compact, standard, and widescreen layouts."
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

(defun emacs-os--render-svg-card-grid (cards cols container-w pad-str)
  "Render CARDS (list of plists) in a true responsive 1/2/3-column grid inside CONTAINER-W."
  (let* ((gap 18)
         (card-w (/ (- container-w (* gap (max 0 (1- cols)))) cols))
         (card-h 168)
         (i 0))
    (while (< i (length cards))
      (insert pad-str)
      (dotimes (col cols)
        (when-let ((c (nth (+ i col) cards)))
          (when (> col 0)
            (insert (propertize " " 'display `(space :width (,gap)))))
          (emacs-os-ui-insert-card-svg
           (plist-get c :title)
           (plist-get c :badge)
           (plist-get c :icon)
           (plist-get c :lines)
           card-w card-h
           (plist-get c :accent)
           (plist-get c :action))))
      (insert "\n\n")
      (setq i (+ i cols)))))

(defun emacs-os-dashboard-render ()
  "Render the responsive centered 1/2/3-column Home Dashboard into `*Emacs OS Home*'."
  (let ((buf (get-buffer-create "*Emacs OS Home*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'emacs-os-dashboard-mode)
        (emacs-os-dashboard-mode))
      (let* ((inhibit-read-only t)
             (spec (emacs-os-ui-container-spec 1260))
             (cols (plist-get spec :cols))
             (grid-px (plist-get spec :width))
             (pad (emacs-os-ui-pad-string (plist-get spec :pad-px)))
             (auth (emacs-os-rpc-safe "auth.status"))
             (active (alist-get 'active_session auth))
             (accts (append (alist-get 'accounts auth) nil))
             (user-name (or (alist-get 'display_name active) "Local User"))
             (user-email (or (alist-get 'account active) "local@workspace"))
             (tasks (emacs-os-rpc-safe "tasks.list"))
             (mail (emacs-os-rpc-safe "mail.list"))
             (events (emacs-os-rpc-safe "calendar.list"))
             (tags (emacs-os-rpc-safe "tags.list"))
             (files-res (emacs-os-rpc-safe "fs.list" '((rel_dir . ""))))
             (files (append (alist-get 'entries files-res) nil))
             (music (emacs-os-rpc-safe "music.status"))
             (widgets (emacs-os-rpc-safe "widgets.get"))
             (open-tasks (cl-remove-if (lambda (c) (equal (alist-get 'bucket c) "Done")) tasks))
             (unread-mail (length (cl-remove-if-not (lambda (m) (alist-get 'unread m)) mail)))
             (note-widget (cl-find-if (lambda (w) (equal (alist-get 'kind w) "note")) widgets))
             (note-txt (or (alist-get 'note_text note-widget) "Capture quick thoughts here."))
             (today-lines
              (list (cons (format-time-string "%H:%M  (%a %d %b)") 'hero)
                    (cons (if (null events)
                              "No events scheduled today."
                            (format "%d upcoming calendar event(s)" (length events)))
                          'muted)
                    (cons (format "ISO Week W%s  ·  Click to open Calendar" (format-time-string "%V")) 'muted)))
             (task-lines
              (if (null open-tasks)
                  (list (cons "All caught up." 'success)
                        (cons "Click to open Kanban board or press t." 'muted))
                (mapcar (lambda (c) (cons (format "• %s" (alist-get 'title c)) 'normal))
                        (seq-take open-tasks 4))))
             (mail-lines
              (if (null mail)
                  (list (cons "Inbox zero." 'success)
                        (cons "Connect Microsoft, Google, or IMAP mail." 'muted))
                (mapcar (lambda (m)
                          (cons (format "%s %s"
                                        (if (alist-get 'unread m) "●" "○")
                                        (alist-get 'subject m))
                                (if (alist-get 'unread m) 'normal 'muted)))
                        (seq-take mail 4))))
             (account-lines
              (if accts
                  (append
                   (list (cons (format "Active: %s" user-email) 'success))
                   (mapcar (lambda (a)
                             (cons (format "• %s: %s" (capitalize (alist-get 'provider a)) (alist-get 'email a)) 'normal))
                           (seq-take accts 2))
                   (list (cons "Isolated enclave WebView & vault active" 'muted)))
                (list (cons (format "Enclave: %s" user-email) 'normal)
                      (cons "Sign in with Microsoft or Google" 'amber)
                      (cons "Runs inside Emacs OS (zero host browser)" 'muted)
                      (cons "Click card or press A to open Sign-In" 'muted))))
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
                        (list (cons "Click to edit note or press u for Music" 'muted)))))
             (files-lines
              (if files
                  (append
                   (mapcar (lambda (e)
                             (cons (format "%s %s"
                                           (if (alist-get 'is_dir e) "▸" "·")
                                           (alist-get 'name e))
                                   (if (alist-get 'is_dir e) 'accent 'normal)))
                           (seq-take files 3))
                   (list (cons (format "%d item(s)  ·  %d tag(s) indexed" (length files) (length tags)) 'muted)))
                (list (cons "Clean workspace enclave ready." 'normal)
                      (cons (format "%d tag(s) indexed" (length tags)) 'muted)
                      (cons "Click to open File Explorer & Inspector" 'muted))))
             (cards
              (list
               (list :title "Today" :badge (format-time-string "W%V") :icon 'calendar
                     :lines today-lines :accent 'accent :action #'emacs-os-calendar-open)
               (list :title "Tasks" :badge (format "%d open" (length open-tasks)) :icon 'tasks
                     :lines task-lines :accent 'amber :action #'emacs-os-tasks-open)
               (list :title "Inbox" :badge (format "%d unread" unread-mail) :icon 'mail
                     :lines mail-lines :accent 'accent :action #'emacs-os-mail-open)
               (list :title "Account & Enclave"
                     :badge (if accts (format "%d linked" (length accts)) "Sign In")
                     :icon 'cloud :lines account-lines :accent (if accts 'success 'amber)
                     :action #'emacs-os-accounts-open)
               (list :title (if (and music (member (alist-get 'state music) '("playing" "paused"))) "Now Playing" "Quick Note")
                     :badge (if (and music (member (alist-get 'state music) '("playing" "paused"))) "LIVE" "Note")
                     :icon (if (and music (member (alist-get 'state music) '("playing" "paused"))) 'music 'notes)
                     :lines media-lines :accent 'teal
                     :action (if (and music (member (alist-get 'state music) '("playing" "paused")))
                                 #'emacs-os-music-open
                               #'emacs-os-dashboard-edit-note))
               (list :title "Files & Tags" :badge (format "%d items" (length files)) :icon 'folder
                     :lines files-lines :accent 'accent :action #'emacs-os-files-open))))

        (erase-buffer)
        (insert "\n" pad
                (propertize (format "%s, %s" (emacs-os--greeting) user-name) 'face 'emacs-os-title-face)
                "\n" pad
                (propertize (format "%s  ·  ISO Week W%s  ·  %s layout\n\n"
                                    (format-time-string "%A, %d %B %Y  ·  %H:%M")
                                    (format-time-string "%V")
                                    (pcase cols (3 "3-col wide") (2 "2-col standard") (_ "1-col compact")))
                            'face 'emacs-os-muted-face))

        (insert pad)
        (emacs-os-ui-insert-spotlight-svg grid-px #'emacs-os-palette-open)
        (insert "\n\n" pad)

        (emacs-os-ui-insert-pill "Files" 'folder #'emacs-os-files-open t)
        (insert " ")
        (emacs-os-ui-insert-pill "Mail" 'mail #'emacs-os-mail-open)
        (insert " ")
        (emacs-os-ui-insert-pill "Accounts" 'cloud #'emacs-os-accounts-open)
        (insert " ")
        (emacs-os-ui-insert-pill "PDF Studio" 'pdf #'emacs-os-pdf-open)
        (insert " ")
        (emacs-os-ui-insert-pill "Office" 'office #'emacs-os-office-open)
        (insert " ")
        (emacs-os-ui-insert-pill "Pictures" 'image #'emacs-os-pictures-open)
        (insert " ")
        (emacs-os-ui-insert-pill "Music" 'music #'emacs-os-music-open)
        (insert " ")
        (emacs-os-ui-insert-pill "New Note" 'notes #'emacs-os-notes-new)
        (insert "\n\n")

        (if (emacs-os-svg-available-p)
            (emacs-os--render-svg-card-grid cards cols grid-px pad)
          (emacs-os--insert-tui-card-pair
           "Today" today-lines
           (format "Tasks (%d open)" (length open-tasks)) task-lines)
          (emacs-os--insert-tui-card-pair
           (format "Inbox (%d unread)" unread-mail) mail-lines
           "Account & Enclave" account-lines))

        (insert pad)
        (dolist (it `(("A" "Sign In / Accounts" ,#'emacs-os-accounts-open)
                      ("F1" "Shortcuts" ,#'emacs-os-shortcuts-open)
                      ("Ctrl+B" "Sidebar" ,#'emacs-os-sidebar-toggle)
                      ("T" ,(format "Theme: %s" emacs-os-current-theme) ,#'emacs-os-cycle-theme)
                      ("w" "Weather" ,#'emacs-os-weather-refresh)
                      ("a" "Assistant" ,#'emacs-os-assistant-open)))
          (pcase-let ((`(,key ,label ,fn) it))
            (emacs-os-ui-insert-pill label nil fn nil key)
            (insert " ")))
        (insert "\n")
        (goto-char (point-min))))
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))
    buf))

(defun emacs-os-dashboard-open ()
  "Switch to the Emacs OS Home Dashboard."
  (interactive)
  (emacs-os-ui-clear-workspace)
  (emacs-os-ui-register-responsive "*Emacs OS Home*" #'emacs-os-dashboard-render)
  (let ((buf (emacs-os-dashboard-render)))
    (switch-to-buffer buf)
    (when (fboundp 'emacs-os-sidebar-refresh)
      (emacs-os-sidebar-refresh))))

(defun emacs-os-dashboard-refresh ()
  "Refresh all live widgets on the Home Dashboard."
  (interactive)
  (emacs-os-dashboard-render)
  (message "Dashboard refreshed."))

(defun emacs-os-dashboard-edit-note ()
  "Edit the Dashboard Quick Note widget."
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
  "Fetch live local weather (Open-Meteo, no API key) and display it cleanly."
  (interactive)
  (let* ((city (read-string "Weather city (e.g. Amsterdam, London, Tokyo): " "Amsterdam"))
         (res (condition-case err
                  (emacs-os-rpc "weather.fetch" `((city . ,city)))
                (error (list (cons 'error (error-message-string err)))))))
    (if-let ((e (alist-get 'error res)))
        (message "Weather unavailable: %s" e)
      (message "Weather in %s: %s°C, %s (wind %s km/h)"
               (alist-get 'city res)
               (alist-get 'temperature_c res)
               (alist-get 'condition res)
               (alist-get 'wind_kmh res)))))

(provide 'emacs-os-dashboard)
;;; emacs-os-dashboard.el ends here
