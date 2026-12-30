;;; emacs-os-dashboard.el --- Home -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-state)
(require 'emacs-os-files)
(require 'emacs-os-calendar)
(require 'emacs-os-media)

(declare-function emacs-os-palette-open "emacs-os-palette")
(declare-function emacs-os-tasks-open "emacs-os-apps")
(declare-function emacs-os-notes-new "emacs-os-apps")
(declare-function emacs-os-mail-open "emacs-os-mail")
(declare-function emacs-os-accounts-open "emacs-os-accounts")
(declare-function emacs-os-assistant-open "emacs-os-assistant")
(declare-function emacs-os-shortcuts-open "emacs-os-keys")

(defconst emacs-os-home-buffer "*Emacs OS Home*")

(defvar emacs-os-weather nil "Weather report shown on Home, `loading', or the text of an error.")

(defvar emacs-os-dashboard-mode-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,key . ,command)
                   '(("f" . emacs-os-files-open) ("t" . emacs-os-tasks-open) ("n" . emacs-os-notes-new)
                     ("c" . emacs-os-calc-open) ("d" . emacs-os-calendar-open) ("w" . emacs-os-weather-refresh)
                     ("b" . emacs-os-browser-open) ("m" . emacs-os-mail-open) ("p" . emacs-os-pdf-open)
                     ("i" . emacs-os-pictures-open) ("u" . emacs-os-music-open) ("l" . emacs-os-tags-open)
                     ("o" . emacs-os-office-open) ("a" . emacs-os-assistant-open) ("A" . emacs-os-accounts-open)
                     ("s" . emacs-os-settings-open) ("x" . emacs-os-terminal-open) ("/" . emacs-os-palette-open)
                     ("k" . emacs-os-palette-open) ("T" . emacs-os-cycle-theme) ("?" . emacs-os-shortcuts-open)))
      (define-key map (kbd key) command))
    map)
  "Keys of Home.")

(defun emacs-os-dashboard-open ()
  "Show Home."
  (interactive)
  (emacs-os-ui-show emacs-os-home-buffer #'emacs-os-dashboard--fill
                    :keymap emacs-os-dashboard-mode-map :tall t)
  (when (and (null emacs-os-weather) (emacs-os-state-get 'weather-place))
    (emacs-os-weather-refresh)))

(defun emacs-os-dashboard-render ()
  "Fill Home and return its buffer."
  (let ((buf (emacs-os-ui--setup-view emacs-os-home-buffer #'emacs-os-dashboard--fill nil)))
    (emacs-os-ui-render buf)
    buf))

(defun emacs-os-dashboard-refresh ()
  "Fill Home again."
  (interactive)
  (emacs-os-dashboard-render))

(defun emacs-os--greeting ()
  "Return a greeting for this time of the day."
  (let ((hour (string-to-number (format-time-string "%H"))))
    (cond ((< hour 5) "Good night") ((< hour 12) "Good morning") ((< hour 18) "Good afternoon") (t "Good evening"))))

(defun emacs-os-dashboard--insert-search (low)
  "Insert the search field, without a line below it if the window is LOW."
  (let ((text "Search files, apps and commands") (width (min 100 (1- (emacs-os-ui-window-width)))))
    (insert
     (if (emacs-os-svg-available-p)
         (let ((w (floor (* width emacs-os-ui--unit))))
           (emacs-os-ui-button
            text #'emacs-os-palette-open 'pointer 'hand 'help-echo "Ctrl+K"
            'display
            (emacs-os-ui-svg
             w 42
             (concat (format "<rect x='0.75' y='0.75' width='%s' height='40.5' rx='10' fill='%s' stroke='%s'/>"
                             (- w 1.5) (emacs-os-color 'surface) (emacs-os-color 'border))
                     (emacs-os-ui--svg-icon 'search 13 12 18 (emacs-os-color 'amber))
                     (emacs-os-ui--svg-text 42 26 text 13 (emacs-os-color 'muted))
                     (emacs-os-ui--svg-text (- w 14) 26 "Ctrl+K" 11.5 (emacs-os-color 'muted) nil "end")))))
       (emacs-os-ui-button (concat " " (string-pad (emacs-os-ui-truncate text (- width 10)) (- width 9)) "Ctrl+K ")
                           #'emacs-os-palette-open 'face 'emacs-os-search-face))
     (if low "\n" "\n\n"))
    (when (and low (display-graphic-p)) (emacs-os-ui--insert-gap 10))))

(defun emacs-os-dashboard--problem (err)
  "Return card lines that say that ERR happened."
  (list (cons "This could not be loaded." 'danger) (cons (emacs-os-error-text err) 'muted)))

(defmacro emacs-os-dashboard--lines (&rest body)
  "Return the card lines from BODY, or the problem it ran into."
  (declare (indent 0))
  `(condition-case err (progn ,@body)
     (emacs-os-locked (signal 'emacs-os-locked nil))
     (emacs-os-rpc-error (emacs-os-dashboard--problem err))))

(defun emacs-os-dashboard--month ()
  "Return this month as card lines, a small table with the days that have events."
  (pcase-let* ((`(,month ,today ,year) (calendar-current-date))
               (days (calendar-last-day-of-month month year))
               (day (- 1 (mod (+ (calendar-day-of-week (list month 1 year)) 6) 7)))
               (busy (mapcar (lambda (e) (emacs-os-calendar--local-day (alist-get 'start_iso e))) emacs-os-calendar--events))
               (lines nil))
    (while (<= day days)
      (push (vconcat
             (list (cons (number-to-string (car (calendar-iso-from-absolute
                                                 (calendar-absolute-from-gregorian (list month (max day 1) year)))))
                         'muted))
             (mapcar (lambda (i)
                       (let ((d (+ day i)))
                         (when (<= 1 d days)
                           (cons (number-to-string d)
                                 (cond ((= d today) 'amber)
                                       ((member (format "%04d-%02d-%02d" year month d) busy) 'accent)
                                       (t 'normal))))))
                     (number-sequence 0 6)))
            lines)
      (setq day (+ day 7)))
    (cons (vconcat (mapcar (lambda (name) (cons name 'muted)) '("Wk" "Mo" "Tu" "We" "Th" "Fr" "Sa" "Su")))
          (nreverse lines))))

(defun emacs-os-dashboard--today ()
  "Return the card about today."
  (let ((today (format-time-string "%F")) (count 0))
    (list :title "Today" :icon 'calendar :accent 'accent :action #'emacs-os-calendar-open
          :lines (emacs-os-dashboard--lines
                   (let* ((events (emacs-os-calendar--load))
                          (now (seq-filter (lambda (e) (equal (emacs-os-calendar--local-day (alist-get 'start_iso e)) today)) events))
                          (next (seq-filter (lambda (e) (string-greaterp (emacs-os-calendar--local-day (alist-get 'start_iso e)) today)) events)))
                     (setq count (length now))
                     (append (list (cons (format-time-string "%a %d %b") 'hero))
                             (mapcar (lambda (e) (cons (format "%s  %s" (emacs-os-calendar--span e) (alist-get 'title e)) 'normal))
                                     (seq-take now 6))
                             (unless now (list (cons "Nothing planned today" 'muted)))
                             (mapcar (lambda (e) (cons (format "%s  %s" (emacs-os-ui-when (emacs-os-calendar--local-day (alist-get 'start_iso e))) (alist-get 'title e))
                                                       'muted))
                                     (seq-take next 6)))))
          :more (cons "" (emacs-os-dashboard--month))
          :badge (if (> count 0) (format (if (= count 1) "%d event" "%d events") count) (format-time-string "Week %V")))))

(defun emacs-os-dashboard--tasks ()
  "Return the card about tasks."
  (let ((open nil))
    (list :title "Tasks" :icon 'tasks :accent 'amber :action #'emacs-os-tasks-open
          :lines (emacs-os-dashboard--lines
                   (setq open (seq-remove (lambda (c) (equal (alist-get 'bucket c) "Done")) (emacs-os-rpc "tasks.list")))
                   (if open (mapcar (lambda (c) (cons (alist-get 'title c) 'normal)) (seq-take open 12))
                     (list (cons "All tasks are done." 'success))))
          :badge (and open (format "%d open" (length open))))))

(defun emacs-os-dashboard--mail ()
  "Return the card about mail."
  (let ((unread 0))
    (list :title "Mail" :icon 'mail :accent 'accent :action #'emacs-os-mail-open
          :lines (emacs-os-dashboard--lines
                   (let ((inbox (emacs-os-rpc "mail.list" '((folder . "Inbox")))))
                     (setq unread (seq-count (lambda (m) (alist-get 'unread m)) inbox))
                     (if inbox
                         (mapcar (lambda (m) (cons (concat (if (alist-get 'unread m) "● " "") (alist-get 'subject m))
                                                   (if (alist-get 'unread m) 'normal 'muted)))
                                 (seq-take inbox 12))
                       (list (cons "No messages in the Inbox" 'muted)))))
          :badge (and (> unread 0) (format "%d unread" unread)))))

(defun emacs-os-dashboard--files ()
  "Return the card about files."
  (let ((count nil))
    (list :title "Files" :icon 'folder :accent 'accent :action #'emacs-os-files-open
          :lines (emacs-os-dashboard--lines
                   (let ((files (alist-get 'entries (emacs-os-rpc "fs.list" '((rel_dir . ""))))))
                     (setq count (length files))
                     (if files
                         (mapcar (lambda (e) (cons (alist-get 'name e) 'normal))
                                 (seq-take (sort (copy-sequence files)
                                                 (lambda (a b) (string-greaterp (alist-get 'modified a) (alist-get 'modified b))))
                                           12))
                       (list (cons "No files yet" 'muted)))))
          :badge (and count (format (if (= count 1) "%d item" "%d items") count)))))

(defun emacs-os-dashboard--weather ()
  "Return the card about the weather."
  (let ((place (emacs-os-state-get 'weather-place)))
    (list :title "Weather" :icon 'weather :accent 'teal
          :action (if place #'emacs-os-weather-refresh #'emacs-os-weather-set-place)
          :badge (and place (alist-get 'name place))
          :lines (cond ((null place) (list (cons "Choose a place to see its weather." 'muted)))
                       ((stringp emacs-os-weather) (list (cons "Not available" 'warning) (cons emacs-os-weather 'muted)))
                       ((consp emacs-os-weather)
                        (list (cons (format "%.0f °C" (alist-get 'temp_c emacs-os-weather)) 'hero)
                              (cons (format "%s, wind %.0f km/h" (upcase-initials (alist-get 'condition emacs-os-weather)) (alist-get 'wind_kmh emacs-os-weather)) 'normal)
                              (cons (format "%s, %s" (emacs-os-ui-when (alist-get 'fetched_at emacs-os-weather)) (alist-get 'source emacs-os-weather)) 'muted)))
                       (t (list (cons "Loading..." 'muted)))))))

(defun emacs-os-dashboard--note ()
  "Return the card with the note, or with the music that plays."
  (if (member (alist-get 'state emacs-os-music-status) '("playing" "paused"))
      (let ((track (alist-get 'current emacs-os-music-status)))
        (list :title "Music" :icon 'music :accent 'coral :action #'emacs-os-music-open
              :badge (capitalize (alist-get 'state emacs-os-music-status))
              :lines (list (cons (or (alist-get 'title track) "Track") 'amber) (cons (or (alist-get 'artist track) "") 'muted))))
    (list :title "Quick note" :icon 'notes :accent 'teal :action #'emacs-os-dashboard-edit-note
          :lines (emacs-os-dashboard--lines
                   (let ((text (string-trim (or (alist-get 'note_text (emacs-os-dashboard--note-widget)) ""))))
                     (if (string-empty-p text) (list (cons "Write something down here." 'muted))
                       (mapcar (lambda (line) (cons line 'normal)) (seq-take (emacs-os-dashboard--wrap text) 12))))))))

(defun emacs-os-dashboard--wrap (text)
  "Return TEXT as lines short enough for a card."
  (with-temp-buffer
    (insert text)
    (let ((fill-column 44)) (fill-region (point-min) (point-max)))
    (split-string (buffer-string) "\n" t)))

(defun emacs-os-dashboard--note-widget ()
  "Return the stored note."
  (seq-find (lambda (w) (equal (alist-get 'kind w) "note")) (emacs-os-rpc "widgets.get")))

(defun emacs-os-dashboard--fill ()
  "Fill Home."
  (let* ((active (alist-get 'active (emacs-os-rpc "session.status"))) (name (alist-get 'display_name active)))
    (when (alist-get 'locked active) (signal 'emacs-os-locked nil))
    (let ((low (< (emacs-os-ui-window-height) 28)))
      (insert "\n" (propertize (if (member name '(nil "Local User")) (emacs-os--greeting) (format "%s, %s" (emacs-os--greeting) name))
                               'face 'emacs-os-title-face)
              (if low "   " "\n")
              (propertize (format-time-string (if low "%A, %d %B" "%A, %d %B %Y, week %V")) 'face 'emacs-os-muted-face)
              (if low "\n" "\n\n"))
      (emacs-os-dashboard--insert-search low)
      ;; In a low window the rail and the keys have to do, so that the cards fit.
      (unless low
        (emacs-os-ui-insert-pills
         (emacs-os-ui-pill "New note" 'notes #'emacs-os-notes-new :key "n")
         (emacs-os-ui-pill "Files" 'folder #'emacs-os-files-open :key "f")
         (emacs-os-ui-pill "Mail" 'mail #'emacs-os-mail-open :key "m")
         (emacs-os-ui-pill "Assistant" 'assistant #'emacs-os-assistant-open :key "a")
         (emacs-os-ui-pill "Accounts" 'user #'emacs-os-accounts-open :key "A")
         (emacs-os-ui-pill "Shortcuts" 'keyboard #'emacs-os-shortcuts-open :key "F1"))
        (insert "\n")))
    (emacs-os-ui-insert-cards
     (list (emacs-os-dashboard--today) (emacs-os-dashboard--tasks) (emacs-os-dashboard--mail)
           (emacs-os-dashboard--files) (emacs-os-dashboard--weather) (emacs-os-dashboard--note)))))

(defun emacs-os-dashboard-edit-note ()
  "Edit the quick note."
  (interactive)
  (let* ((widgets (emacs-os-rpc "widgets.get"))
         (note (seq-find (lambda (w) (equal (alist-get 'kind w) "note")) widgets))
         (text (read-string "Quick note: " (alist-get 'note_text note))))
    (if note
        (setf (alist-get 'note_text note) text)
      (push `((id . "w-note") (kind . "note") (title . "Quick note") (enabled . t) (order . 5) (note_text . ,text)) widgets))
    ;; The list came with nil for null and false; send only what is set.
    (emacs-os-rpc "widgets.save"
                  `((widgets . ,(vconcat (mapcar (lambda (w)
                                                   (append (seq-filter #'cdr (seq-remove (lambda (c) (eq (car c) 'enabled)) w))
                                                           `((enabled . ,(if (alist-get 'enabled w) t :false)))))
                                                 widgets)))))
    (emacs-os-dashboard-render)))

;; Weather

(defun emacs-os-weather-set-place ()
  "Choose the place for the weather."
  (interactive)
  (when-let* ((name (emacs-os-ui-read "Weather for (town): " (alist-get 'name (emacs-os-state-get 'weather-place)))))
    (emacs-os-ui-async
     (format "Looking for %s" name) "widgets.places" `((name . ,name))
     (lambda (places)
       (if (null places)
           (message "No place called %s was found." name)
         (let ((place (if (cdr places)
                          (emacs-os-ui-choose "Which one? " (mapcar (lambda (p) (cons (format "%s, %s" (alist-get 'name p) (alist-get 'region p)) p)) places))
                        (car places))))
           (emacs-os-state-put 'weather-place place)
           (setq emacs-os-weather nil)
           (emacs-os-weather-refresh)))))))

(defun emacs-os-weather-refresh ()
  "Get the weather."
  (interactive)
  (let ((place (emacs-os-state-get 'weather-place)))
    (if (null place)
        (emacs-os-weather-set-place)
      (setq emacs-os-weather 'loading)
      (cl-flet ((finish (result)
                  (setq emacs-os-weather result)
                  (when (get-buffer-window emacs-os-home-buffer) (emacs-os-ui-render emacs-os-home-buffer))))
        (emacs-os-rpc-async "widgets.weather"
                            `((lat . ,(alist-get 'lat place)) (lon . ,(alist-get 'lon place)) (location . ,(alist-get 'name place)))
                            #'finish #'finish)))))

(provide 'emacs-os-dashboard)
;;; emacs-os-dashboard.el ends here
