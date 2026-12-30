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
                    :tall t
                    :companion '("*Emacs OS Agenda*" emacs-os-calendar--render-agenda
                                 :min 40 :max 200 :pane 44 :pane-max 90 :share 0.66 :below 34 :below-share 0.62)))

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

(defun emacs-os-calendar--month-at (n)
  "Return (MONTH YEAR) of the month N after the first one shown."
  (let* ((now (calendar-current-date))
         (month (+ (* 12 (nth 2 now)) (1- (nth 0 now)) emacs-os-calendar--offset n)))
    (list (1+ (mod month 12)) (/ month 12))))

(defun emacs-os-calendar--select (day)
  "Select DAY, a string YYYY-MM-DD."
  (setq emacs-os-calendar--day day)
  (emacs-os-calendar--redraw))

(defun emacs-os-calendar--insert-large (height)
  "Insert the first month HEIGHT lines high, with the events in its days."
  (pcase-let* ((`(,month ,year) (emacs-os-calendar--month-at 0))
               (days (calendar-last-day-of-month month year))
               (first (mod (+ (calendar-day-of-week (list month 1 year)) 6) 7))
               (weeks (ceiling (+ first days) 7))
               (width (/ (- (emacs-os-ui-window-width) 5) 7.0))
               (width (if (display-graphic-p) width (floor width)))
               ;; The title, the names of the days, and a line between the weeks.
               (rows (max 1 (min 7 (- (floor (- height 3 (if (display-graphic-p) (* 0.7 weeks) weeks)) weeks) 1))))
               (today (emacs-os-calendar--today)) (selected (or emacs-os-calendar--day today))
               (day (- 1 first)))
    (insert (propertize (format "%s %d" (calendar-month-name month) year) 'face 'emacs-os-amber-face) "\n"
            (propertize "Wk" 'face 'emacs-os-muted-face))
    (dotimes (i 7)
      (insert (emacs-os-ui--space-to (+ 4 (* i width)))
              (propertize (nth i (if (>= width 14) '("Monday" "Tuesday" "Wednesday" "Thursday" "Friday" "Saturday" "Sunday")
                                   '("Mon" "Tue" "Wed" "Thu" "Fri" "Sat" "Sun")))
                          'face 'emacs-os-muted-face)))
    (insert "\n")
    (dotimes (_ weeks)
      (emacs-os-ui-insert-rule)
      (let ((week (mapcar (lambda (i)
                            (let ((d (+ day i)))
                              (when (<= 1 d days)
                                (let ((iso (format "%04d-%02d-%02d" year month d)))
                                  (list d iso (seq-filter (lambda (e) (equal (emacs-os-calendar--local-day (alist-get 'start_iso e)) iso))
                                                          emacs-os-calendar--events))))))
                          (number-sequence 0 6))))
        (insert (propertize (number-to-string (car (calendar-iso-from-absolute
                                                    (calendar-absolute-from-gregorian (list month (max day 1) year)))))
                            'face 'emacs-os-muted-face))
        (dotimes (i 7)
          (pcase (nth i week)
            (`(,d ,iso ,_)
             (insert (emacs-os-ui--space-to (+ 4 (* i width)))
                     (emacs-os-ui-button (format " %d " d) (lambda () (emacs-os-calendar--select iso))
                                         'face (cond ((equal iso selected) 'emacs-os-bar-active-face)
                                                     ((equal iso today) 'emacs-os-amber-face)
                                                     (t 'default))
                                         'help-echo iso)))))
        (insert "\n")
        (dotimes (row rows)
          (dotimes (i 7)
            (pcase (nth i week)
              (`(,_ ,iso ,events)
               (when-let* ((event (nth row events)))
                 (insert (emacs-os-ui--space-to (+ 4 (* i width))))
                 (if (and (= row (1- rows)) (length> events rows))
                     (insert (emacs-os-ui-button (emacs-os-ui-truncate (format " +%d more" (- (length events) row)) (- width 1.5))
                                                 (lambda () (emacs-os-calendar--select iso)) 'face 'emacs-os-muted-face))
                   (let ((time (if (length> (alist-get 'start_iso event) 10)
                                   (concat (substring (emacs-os-calendar--span event) 0 5) " ") "")))
                     (insert (emacs-os-ui-button (emacs-os-ui-truncate (concat " " time (alist-get 'title event)) (- width 1.5))
                                                 (lambda () (emacs-os-calendar--show event))
                                                 'face 'emacs-os-accent-face
                                                 'help-echo (concat time (alist-get 'title event))))))))))
          (insert "\n")))
      (setq day (+ day 7)))))

(defun emacs-os-calendar--insert-small (height)
  "Insert as many small months as fit into HEIGHT lines."
  (let* ((busy (mapcar (lambda (e) (emacs-os-calendar--local-day (alist-get 'start_iso e))) emacs-os-calendar--events))
         ;; It mixes the fixed font with that of the view, so measure a line.
         (grid (emacs-os-ui-string-width (nth 1 (apply #'emacs-os-calendar--month
                                                       (append (emacs-os-calendar--month-at 0) (list busy))))))
         (room (- (emacs-os-ui-window-width) 2))
         (across (max 1 (min 4 (floor (+ room 3) (+ grid 3)))))
         ;; Far enough apart to be read as months.
         (gap (if (= across 1) 3 (min 6 (/ (- room (* across grid)) (float (1- across))))))
         (down (if (emacs-os-ui-companion-p) (max 1 (min 3 (floor (1+ height) 9))) 1)))
    (dotimes (row down)
      (let ((months (mapcar (lambda (i)
                              (pcase-let ((`(,month ,year) (emacs-os-calendar--month-at (+ (* row across) i))))
                                (emacs-os-calendar--month month year busy)))
                            (number-sequence 0 (1- across)))))
        (dotimes (line 8)
          (dotimes (i across)
            (unless (= i 0) (insert (emacs-os-ui--space-to (* i (+ grid gap)))))
            (insert (nth line (nth i months))))
          (insert "\n"))
        (insert "\n")))))

(defun emacs-os-calendar-render ()
  "Fill the calendar.
Where there is room it is a month with its events, else small months."
  (emacs-os-calendar--load)
  (emacs-os-ui-insert-header 'calendar "Calendar" (format-time-string "Today is %A, %d %B %Y, week %V"))
  (emacs-os-ui-insert-pills
   (emacs-os-ui-pill "New event" 'calendar #'emacs-os-calendar-new-event :primary t :key "n")
   (emacs-os-ui-pill "Previous" nil #'emacs-os-calendar-previous)
   (emacs-os-ui-pill "Today" nil #'emacs-os-calendar-today :key "t")
   (emacs-os-ui-pill "Next" nil #'emacs-os-calendar-next)
   (emacs-os-ui-pill "Import" nil #'emacs-os-calendar-import)
   (emacs-os-ui-pill "Sync" 'cloud #'emacs-os-calendar-sync :key "s"))
  (insert "\n")
  (let ((height (emacs-os-ui-lines-left)))
    (if (and (emacs-os-ui-companion-p) (>= (emacs-os-ui-window-width) 82) (>= height 20))
        (emacs-os-calendar--insert-large height)
      (emacs-os-calendar--insert-small height)))
  (unless (emacs-os-ui-companion-p)
    (emacs-os-calendar--insert-agenda)))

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
