;;; emacs-os-calendar.el --- Calendar and agenda -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'calendar)
(require 'cal-iso)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-notifications)
(require 'emacs-os-files)

(declare-function emacs-os-cloud-sync-all "emacs-os-accounts")
(declare-function emacs-os-accounts-open "emacs-os-accounts")

(defvar emacs-os-calendar--offset 0 "Months between the first one shown and this one.")
(defvar emacs-os-calendar--day nil "Selected day as YYYY-MM-DD; nil for today.")
(defvar emacs-os-calendar--events nil "All events, in the order of their time.")

(defconst emacs-os-calendar-buffer "*Emacs OS Calendar*")

(defvar emacs-os-calendar-mode-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,key . ,command)
                   '(("n" . emacs-os-calendar-new-event) ("<prior>" . emacs-os-calendar-previous)
                     ("<next>" . emacs-os-calendar-next) ("t" . emacs-os-calendar-today)
                     ("i" . emacs-os-calendar-import) ("s" . emacs-os-calendar-sync)))
      (define-key map (kbd key) command))
    map)
  "Keys of the calendar.")

(defun emacs-os-calendar--local-day (iso)
  "Return the local day of the time ISO as YYYY-MM-DD."
  (let ((iso (or iso "")))
    (if (length> iso 10)
        (or (ignore-errors
              (format-time-string "%F" (encode-time (decoded-time-set-defaults (iso8601-parse iso) 0))))
            (substring iso 0 10))
      iso)))

(defun emacs-os-calendar--today ()
  "Return today as YYYY-MM-DD."
  (format-time-string "%F"))

(defun emacs-os-calendar-open ()
  "Show the calendar."
  (interactive)
  (emacs-os-ui-show emacs-os-calendar-buffer #'emacs-os-calendar-render
                    :keymap emacs-os-calendar-mode-map
                    :companion '("*Emacs OS Agenda*" emacs-os-calendar--render-agenda 0.5 104)))

(defun emacs-os-calendar--redraw ()
  "Fill the calendar and the agenda again."
  (when (get-buffer emacs-os-calendar-buffer) (emacs-os-ui-render emacs-os-calendar-buffer))
  (when (get-buffer-window "*Emacs OS Agenda*") (emacs-os-ui-render "*Emacs OS Agenda*")))

(defun emacs-os-calendar--load ()
  "Read the events."
  (setq emacs-os-calendar--events
        (sort (emacs-os-rpc "calendar.list")
              (lambda (a b) (string-lessp (alist-get 'start_iso a) (alist-get 'start_iso b))))))

(defun emacs-os-calendar--month (month year busy)
  "Return the lines of the grid of MONTH in YEAR.
BUSY is a list of days with events."
  (let* ((days (calendar-last-day-of-month month year))
         (first (mod (+ (calendar-day-of-week (list month 1 year)) 6) 7))
         (today (emacs-os-calendar--today))
         (selected (or emacs-os-calendar--day today))
         (lines (list (propertize "Wk  Mo  Tu  We  Th  Fr  Sa  Su " 'face '(emacs-os-muted-face fixed-pitch))
                      (propertize (format "%-31s" (format "%s %d" (calendar-month-name month) year))
                                  'face '(emacs-os-amber-face fixed-pitch))))
         (day (- 1 first)))
    (while (<= day days)
      (let ((line (propertize (format "%2d " (car (calendar-iso-from-absolute
                                                    (calendar-absolute-from-gregorian (list month (max day 1) year)))))
                              'face '(emacs-os-muted-face fixed-pitch))))
        (dotimes (_ 7)
          (setq line
                (concat line
                        (if (not (<= 1 day days))
                            (propertize "    " 'face 'fixed-pitch)
                          (let ((iso (format "%04d-%02d-%02d" year month day)))
                            (concat
                             (propertize " " 'face 'fixed-pitch)
                             (emacs-os-ui-button
                              (format "%2d%s" day (if (member iso busy) "•" " "))
                              (lambda ()
                                (setq emacs-os-calendar--day iso)
                                (emacs-os-calendar--redraw))
                              'face (cond ((equal iso selected) '(emacs-os-bar-active-face fixed-pitch))
                                          ((equal iso today) '(emacs-os-amber-face fixed-pitch))
                                          ((member iso busy) '(emacs-os-accent-face fixed-pitch))
                                          (t 'fixed-pitch))
                              'help-echo iso))))))
          (setq day (1+ day)))
        (push line lines)))
    (while (length< lines 8) (push (propertize (make-string 31 ?\s) 'face 'fixed-pitch) lines))
    (nreverse lines)))

(defun emacs-os-calendar-render ()
  "Fill the calendar."
  (let* ((events (emacs-os-calendar--load))
         (busy (mapcar (lambda (e) (emacs-os-calendar--local-day (alist-get 'start_iso e))) events))
         (now (calendar-current-date))
         (base (+ (* 12 (nth 2 now)) (1- (nth 0 now)) emacs-os-calendar--offset))
         ;; The grid is set in the fixed font, so measure that.
         (grid (if (display-graphic-p)
                   (/ (* 31.0 (string-pixel-width (propertize "0" 'face 'fixed-pitch)))
                      (emacs-os-ui-factor) 7.0)
                 31))
         (side-by-side (>= (emacs-os-ui-window-width) (+ grid grid 6)))
         (months (mapcar (lambda (i)
                           (emacs-os-calendar--month (1+ (mod (+ base i) 12)) (/ (+ base i) 12) busy))
                         (if (or side-by-side (emacs-os-ui-companion-p)) '(0 1) '(0)))))
    (emacs-os-ui-insert-header 'calendar "Calendar" (format-time-string "Today is %A, %d %B %Y, week %V"))
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "New event" 'calendar #'emacs-os-calendar-new-event :primary t :key "n")
     (emacs-os-ui-pill "Previous" nil #'emacs-os-calendar-previous)
     (emacs-os-ui-pill "Today" nil #'emacs-os-calendar-today :key "t")
     (emacs-os-ui-pill "Next" nil #'emacs-os-calendar-next)
     (emacs-os-ui-pill "Import" nil #'emacs-os-calendar-import)
     (emacs-os-ui-pill "Sync" 'cloud #'emacs-os-calendar-sync :key "s"))
    (insert "\n")
    (if side-by-side
        (cl-mapc (lambda (left right)
                   (insert left (emacs-os-ui--space-to (+ grid 5)) right "\n"))
                 (nth 0 months) (nth 1 months))
      (dolist (month months)
        (insert (string-join month "\n") "\n\n")))
    (unless (emacs-os-ui-companion-p)
      (emacs-os-calendar--insert-agenda))))

(defun emacs-os-calendar--render-agenda ()
  "Fill the agenda next to the calendar."
  (emacs-os-calendar--insert-agenda))

(defun emacs-os-calendar--span (event)
  "Return the hours of EVENT."
  (let ((start (alist-get 'start_iso event)) (end (alist-get 'end_iso event)))
    (cl-flet ((clock (iso) (format-time-string
                            "%H:%M" (encode-time (decoded-time-set-defaults (iso8601-parse iso) 0)))))
      (cond ((not (length> start 10)) "All day")
            ((and (length> end 10) (not (equal start end)))
             (concat (clock start) (if (display-graphic-p) "–" "-") (clock end)))
            (t (clock start))))))

(defun emacs-os-calendar--insert-agenda ()
  "Insert the events from the selected day on."
  (let* ((from (or emacs-os-calendar--day (emacs-os-calendar--today)))
         (events (seq-filter (lambda (e) (not (string-lessp (emacs-os-calendar--local-day (alist-get 'start_iso e)) from)))
                             emacs-os-calendar--events))
         (day nil))
    (emacs-os-ui-insert-heading "Agenda" (concat "from " (emacs-os-ui-when from t)))
    (if (null events)
        (emacs-os-ui-insert-empty 'calendar "Nothing planned"
                                  "Add an event, import an .ics file, or sync the calendar of an account.")
      (dolist (e (seq-take events 60))
        (let ((this (emacs-os-calendar--local-day (alist-get 'start_iso e))) (id (alist-get 'id e)))
          (unless (equal this day)
            (setq day this)
            (insert "\n" (propertize (emacs-os-ui-when this t) 'face 'emacs-os-accent-face) "\n"))
          (emacs-os-ui-insert-row
           `((,(emacs-os-calendar--span e) :width 13 :face emacs-os-muted-face)
             (,(alist-get 'title e) :flex 2)
             (,(or (alist-get 'location e) "") :flex 1 :from 70 :face emacs-os-muted-face))
           :id id :data e
           :action (lambda () (emacs-os-calendar--show e))))))))

(defun emacs-os-calendar--show (event)
  "Show the details of EVENT in a drawer."
  (emacs-os-ui-drawer
   "*Emacs OS Event*"
   (lambda ()
     (emacs-os-ui-insert-header 'calendar (alist-get 'title event))
     (emacs-os-ui-insert-fields
      (delq nil
            (list (cons "Day" (emacs-os-ui-when (emacs-os-calendar--local-day (alist-get 'start_iso event)) t))
                  (cons "Time" (emacs-os-calendar--span event))
                  (unless (string-empty-p (or (alist-get 'location event) "")) (cons "Place" (alist-get 'location event)))
                  (unless (string-empty-p (or (alist-get 'organizer event) "")) (cons "Organizer" (alist-get 'organizer event))))))
     (insert "\n")
     (unless (string-empty-p (or (alist-get 'notes event) ""))
       (emacs-os-ui-insert-prose (alist-get 'notes event))
       (insert "\n"))
     (emacs-os-ui-insert-pills
      (emacs-os-ui-pill "Delete" 'trash
                        (lambda ()
                          (when (yes-or-no-p (format "Delete “%s” from this calendar? " (alist-get 'title event)))
                            (emacs-os-rpc "calendar.delete" `((id . ,(alist-get 'id event))))
                            (emacs-os-ui-back)
                            (emacs-os-calendar--redraw)))
                        :danger t)
      (emacs-os-ui-pill "Close" nil #'emacs-os-ui-back :key "q")))))

(defun emacs-os-calendar-previous ()
  "Show the month before."
  (interactive)
  (cl-decf emacs-os-calendar--offset)
  (emacs-os-calendar--redraw))

(defun emacs-os-calendar-next ()
  "Show the month after."
  (interactive)
  (cl-incf emacs-os-calendar--offset)
  (emacs-os-calendar--redraw))

(defun emacs-os-calendar-today ()
  "Show this month and today."
  (interactive)
  (setq emacs-os-calendar--offset 0 emacs-os-calendar--day nil)
  (emacs-os-calendar--redraw))

(defun emacs-os-calendar--read-time (prompt default)
  "Ask with PROMPT for a day, or a day and time, starting with DEFAULT.
Return it in ISO format, with the local offset if it has a time."
  (let ((text (string-trim (read-string prompt default))))
    (cond
     ((string-match "\\`\\([0-9]\\{4\\}-[0-9][0-9]-[0-9][0-9]\\)\\'" text)
      (iso8601-parse-date text)
      text)
     ((string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9][0-9]\\)-\\([0-9][0-9]\\)[ T]+\\([0-9][0-9]?\\):\\([0-9][0-9]\\)\\'" text)
      (cl-flet ((n (i) (string-to-number (match-string i text))))
        (format-time-string "%FT%T%:z" (encode-time (list 0 (n 5) (n 4) (n 3) (n 2) (n 1) nil -1 nil)))))
     (t (user-error "Write the time like 2026-12-31 or 2026-12-31 14:30")))))

(defun emacs-os-calendar-new-event ()
  "Add an event."
  (interactive)
  (let* ((title (or (emacs-os-ui-read "New event: ") (user-error "No title given")))
         (day (or emacs-os-calendar--day (emacs-os-calendar--today)))
         (start (emacs-os-calendar--read-time "Start (leave out the time for a whole day): " (concat day " 09:00")))
         (end (if (length= start 10) start
                (emacs-os-calendar--read-time
                 "End: " (format-time-string "%F %H:%M" (time-add (encode-time (iso8601-parse start)) 3600)))))
         (place (string-trim (read-string "Place (optional): "))))
    (when (string-lessp end start) (user-error "It would end before it starts"))
    (emacs-os-rpc "calendar.create" `((title . ,title) (start_iso . ,start) (end_iso . ,end)
                                      (location . ,place) (notes . "")))
    (setq emacs-os-calendar--day (emacs-os-calendar--local-day start))
    (emacs-os-calendar--redraw)
    (message "Added %s." title)))

(defun emacs-os-calendar-import ()
  "Import the events of an .ics file."
  (interactive)
  (when-let* ((file (emacs-os-files-pick "Import calendar file: " '("ics"))))
    (let* ((text (with-temp-buffer
                   (insert-file-contents (emacs-os--enclave-abs-path file))
                   (buffer-string)))
           (result (emacs-os-rpc "calendar.import_ics" `((ics . ,text))))
           (repeating (or (alist-get 'repeating result) 0)))
      (emacs-os-calendar--redraw)
      (emacs-os-notify "Calendar" (format "Imported %s events" (alist-get 'imported result))
                       (if (> repeating 0)
                           (format "%d of them repeat; only their first date was added." repeating) "")
                       (if (> repeating 0) 'warning 'success)))))

(defun emacs-os-calendar-sync ()
  "Get the events of the connected accounts."
  (interactive)
  (let ((accounts (seq-filter (lambda (a) (alist-get 'can_sync a))
                              (alist-get 'accounts (emacs-os-rpc "auth.status")))))
    (if accounts
        (dolist (a accounts) (emacs-os-cloud-sync-all (alist-get 'provider a)))
      (message "Connect a Microsoft or Google account first.")
      (emacs-os-accounts-open))))

(provide 'emacs-os-calendar)
;;; emacs-os-calendar.el ends here
