;;; emacs-os-apps.el --- Tasks, notes, calculator, web and system -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'eww)
(require 'shell)
(require 'term)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-state)
(require 'emacs-os-notifications)
(require 'emacs-os-workspaces)
(require 'emacs-os-files)
(require 'emacs-os-mail)
(require 'emacs-os-calendar)
(require 'emacs-os-session)

(defvar emacs-os-keymap-profile)
(defvar emacs-os-keymap-profiles)
(declare-function emacs-os-select-keymap-profile "emacs-os-keys")
(declare-function emacs-os-shortcuts-open "emacs-os-keys")
(declare-function emacs-os-accounts-open "emacs-os-accounts")
(declare-function emacs-os-sidebar-toggle "emacs-os-sidebar")
(declare-function emacs-os-weather-set-place "emacs-os-dashboard")
(declare-function emacs-os-version "emacs_os_core.c")

;; ---------------------------------------------------------------------------
;; Tasks
;; ---------------------------------------------------------------------------

(defconst emacs-os-tasks-buckets '("Inbox" "In Progress" "Review" "Done")
  "Columns of the board.")

(defvar emacs-os-tasks-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "n" #'emacs-os-tasks-create-interactive)
    map)
  "Keys of the task board.")

(defun emacs-os-tasks-open ()
  "Show the task board."
  (interactive)
  (emacs-os-ui-show "*Emacs OS Tasks*" #'emacs-os-tasks-render :keymap emacs-os-tasks-mode-map))

(defun emacs-os-tasks--priority-color (priority)
  "Return the palette key for PRIORITY."
  (pcase priority ("urgent" 'danger) ("high" 'warning) ("low" 'muted) (_ 'accent)))

(defun emacs-os-tasks--detail (task)
  "Return the second line about TASK."
  (string-join
   (delq nil (list (unless (equal (alist-get 'priority task) "normal") (capitalize (or (alist-get 'priority task) "")))
                   (and (alist-get 'due_date task) (concat "due " (emacs-os-ui-when (alist-get 'due_date task))))
                   (and (alist-get 'checklist task)
                        (format "%d/%d steps" (seq-count (lambda (c) (alist-get 'done c)) (alist-get 'checklist task))
                                (length (alist-get 'checklist task))))))
   ", "))

(defun emacs-os-tasks--card (task width)
  "Return a button for TASK that is WIDTH units wide."
  (let* ((title (alist-get 'title task)) (detail (emacs-os-tasks--detail task))
         (color (emacs-os-color (emacs-os-tasks--priority-color (alist-get 'priority task))))
         (open (lambda () (emacs-os-tasks-show (alist-get 'id task)))))
    (if (emacs-os-svg-available-p)
        (let ((w (floor (* width emacs-os-ui--unit))))
          (emacs-os-ui-button
           title open 'help-echo title 'pointer 'hand
           'display
           (emacs-os-ui-svg
            w 56
            (concat
             (format "<rect x='0.75' y='0.75' width='%s' height='54.5' rx='8' fill='%s' stroke='%s'/><rect x='0.75' y='10' width='3' height='36' rx='1.5' fill='%s'/>"
                     (- w 1.5) (emacs-os-color 'surface) (emacs-os-color 'border) color)
             (emacs-os-ui--svg-text 14 (if (string-empty-p detail) 33 24)
                                    (emacs-os-ui--fit-text title (- w 26) 12.5) 12.5 (emacs-os-color 'fg))
             (emacs-os-ui--svg-text 14 42 (emacs-os-ui--fit-text detail (- w 26) 11) 11 (emacs-os-color 'muted))))))
      (let ((text (emacs-os-ui-truncate title (- width 2))))
        (concat (propertize (if (equal (alist-get 'priority task) "normal") "·" "!") 'face `(:foreground ,color))
                " " (emacs-os-ui-button text open 'help-echo title))))))

(defun emacs-os-tasks-render ()
  "Fill the task board."
  (let* ((tasks (emacs-os-rpc "tasks.list"))
         (width (1- (emacs-os-ui-window-width)))
         (columns (mapcar (lambda (bucket)
                            (cons bucket (seq-filter (lambda (task) (equal (alist-get 'bucket task) bucket)) tasks)))
                          emacs-os-tasks-buckets))
         (open (seq-count (lambda (task) (not (equal (alist-get 'bucket task) "Done"))) tasks)))
    (emacs-os-ui-insert-header 'tasks "Tasks" (format "%d open, %d done" open (- (length tasks) open)))
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "New task" 'tasks #'emacs-os-tasks-create-interactive :primary t :key "n")
     (and (alist-get "Done" columns nil nil #'equal)
          (emacs-os-ui-pill "Clear done" nil #'emacs-os-tasks-clear-done)))
    (insert "\n")
    (if (< width 84)
        (dolist (column columns)
          (emacs-os-ui-insert-heading (car column) (number-to-string (length (cdr column))))
          (if (cdr column)
              (dolist (task (cdr column))
                (insert (emacs-os-tasks--card task (min width 90)) "\n"))
            (emacs-os-ui-insert-note "Nothing here.")))
      (let* ((gap 2) (w (/ (- width (* 3 gap)) 4.0)) (w (if (display-graphic-p) w (floor w))))
        (dotimes (i 4)
          (let ((column (nth i columns)))
            (unless (= i 0) (insert (emacs-os-ui--space-to (* i (+ w gap)))))
            (insert (propertize (car column) 'face 'emacs-os-subtitle-face)
                    (propertize (format "  %d" (length (cdr column))) 'face 'emacs-os-muted-face))))
        (insert "\n")
        (emacs-os-ui-insert-rule)
        (dotimes (row (apply #'max 1 (mapcar (lambda (c) (length (cdr c))) columns)))
          (dotimes (i 4)
            (when-let* ((task (nth row (cdr (nth i columns)))))
              (unless (= i 0) (insert (emacs-os-ui--space-to (* i (+ w gap)))))
              (insert (emacs-os-tasks--card task w))))
          (insert (if (display-graphic-p) (propertize "\n" 'line-spacing 6) "\n")))))))

(defun emacs-os-tasks--redraw ()
  "Fill the board again if it is visible."
  (when (get-buffer-window "*Emacs OS Tasks*") (emacs-os-ui-render "*Emacs OS Tasks*")))

(defun emacs-os-tasks-create-interactive ()
  "Add a task."
  (interactive)
  (when-let* ((title (emacs-os-ui-read "New task: ")))
    (emacs-os-rpc "tasks.create" `((title . ,title) (bucket . "Inbox") (priority . "normal")))
    (emacs-os-tasks--redraw)
    (message "Added %s." title)))

(defun emacs-os-tasks-clear-done ()
  "Delete the tasks that are done."
  (interactive)
  (let ((done (seq-filter (lambda (task) (equal (alist-get 'bucket task) "Done")) (emacs-os-rpc "tasks.list"))))
    (when (yes-or-no-p (format "Delete %d finished tasks? " (length done)))
      (dolist (task done) (emacs-os-rpc "tasks.delete" `((id . ,(alist-get 'id task)))))
      (emacs-os-tasks--redraw))))

(defun emacs-os-tasks-show (id)
  "Show task ID in a drawer, where it can be changed."
  (emacs-os-ui-drawer "*Emacs OS Task*" (lambda () (emacs-os-tasks--render-task id))))

(defun emacs-os-tasks--render-task (id)
  "Fill the drawer with task ID."
  (let ((task (seq-find (lambda (task) (equal (alist-get 'id task) id)) (emacs-os-rpc "tasks.list"))))
    (if (null task)
        (emacs-os-ui-insert-empty 'tasks "This task is deleted" "" (emacs-os-ui-pill "Close" nil #'emacs-os-ui-back))
      (cl-flet ((change (&rest fields)
                  (emacs-os-rpc "tasks.update" (cons (cons 'id id) fields))
                  (emacs-os-ui-render "*Emacs OS Task*")
                  (emacs-os-tasks--redraw)))
        (insert "\n" (propertize (alist-get 'title task) 'face '(:weight semi-bold :height 1.25)) "\n")
        (unless (string-empty-p (or (alist-get 'description task) ""))
          (insert "\n")
          (emacs-os-ui-insert-prose (alist-get 'description task)))
        (dolist (step (alist-get 'checklist task))
          (insert (if (alist-get 'done step) "[x] " "[ ] ") (alist-get 'text step) "\n"))
        (emacs-os-ui-insert-heading "Status")
        (emacs-os-ui-insert-pills
         (mapcar (lambda (bucket)
                   (emacs-os-ui-pill bucket nil
                                     (lambda ()
                                       (emacs-os-rpc "tasks.move" `((id . ,id) (bucket . ,bucket)))
                                       (emacs-os-ui-render "*Emacs OS Task*")
                                       (emacs-os-tasks--redraw))
                                     :primary (equal bucket (alist-get 'bucket task))))
                 emacs-os-tasks-buckets))
        (emacs-os-ui-insert-heading "Priority")
        (emacs-os-ui-insert-pills
         (mapcar (lambda (p)
                   (emacs-os-ui-pill (capitalize p) nil (lambda () (change (cons 'priority p)))
                                     :primary (equal p (alist-get 'priority task))))
                 '("low" "normal" "high" "urgent")))
        (emacs-os-ui-insert-heading "Due" (if (alist-get 'due_date task) (emacs-os-ui-when (alist-get 'due_date task) t) "no date"))
        (insert "\n")
        (emacs-os-ui-insert-pills
         (emacs-os-ui-pill "Set date" 'calendar
                           (lambda ()
                             (let ((day (string-trim (read-string "Due (YYYY-MM-DD, empty for none): "
                                                                  (or (alist-get 'due_date task) (format-time-string "%F"))))))
                               (unless (or (string-empty-p day) (string-match-p "\\`[0-9]\\{4\\}-[0-9][0-9]-[0-9][0-9]\\'" day))
                                 (user-error "Write the date like 2026-12-31"))
                               (change (cons 'due_date day)))))
         (emacs-os-ui-pill "Edit title" nil
                           (lambda ()
                             (when-let* ((title (emacs-os-ui-read "Title: " (alist-get 'title task))))
                               (change (cons 'title title)))))
         (emacs-os-ui-pill "Edit details" 'notes
                           (lambda () (change (cons 'description (read-string "Details: " (alist-get 'description task))))))
         (emacs-os-ui-pill "Delete" 'trash
                           (lambda ()
                             (when (yes-or-no-p (format "Delete “%s”? " (alist-get 'title task)))
                               (emacs-os-rpc "tasks.delete" `((id . ,id)))
                               (emacs-os-ui-back)
                               (emacs-os-tasks--redraw)))
                           :danger t)
         (emacs-os-ui-pill "Close" nil #'emacs-os-ui-back :key "q"))))))

;; ---------------------------------------------------------------------------
;; Notes
;; ---------------------------------------------------------------------------

(defvar emacs-os-notes-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "n" #'emacs-os-notes-new)
    map)
  "Keys of the list of notes.")

(defun emacs-os-notes-open ()
  "Show the notes."
  (interactive)
  (emacs-os-ui-show "*Emacs OS Notes*" #'emacs-os-notes--render :keymap emacs-os-notes-mode-map :max-width 130)
  (emacs-os-ui-first-item))

(defun emacs-os-notes--render ()
  "Fill the list of notes."
  (let ((notes (sort (mapcan (lambda (ext) (emacs-os-rpc "fs.find" `((query . ,(concat "type:file ext:" ext)) (limit . 500))))
                             '("org" "md" "txt"))
                     (lambda (a b) (string-greaterp (alist-get 'modified a) (alist-get 'modified b))))))
    (emacs-os-ui-insert-header 'notes "Notes" (format (if (= (length notes) 1) "%d note" "%d notes") (length notes)))
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "New note" 'notes #'emacs-os-notes-new :primary t :key "n")
     (emacs-os-ui-pill "Search in notes" 'search #'emacs-os-search-files))
    (insert "\n")
    (if (null notes)
        (emacs-os-ui-insert-empty 'notes "No notes yet" "Notes are plain text files in your workspace.")
      (dolist (note notes)
        (let ((rel (alist-get 'rel_path note)))
          (emacs-os-ui-insert-row
           `((,(file-name-sans-extension (alist-get 'name note)) :flex 3 :icon (notes amber "·"))
             (,(let ((dir (emacs-os-files--parent rel))) (if (string-empty-p dir) "" dir))
              :flex 2 :from 70 :face emacs-os-muted-face)
             (,(emacs-os-ui-when (alist-get 'modified note)) :width 12 :align right :face emacs-os-muted-face))
           :id rel :data note :action (lambda () (emacs-os-files-open-path rel))))))))

(declare-function emacs-os-search-files "emacs-os-palette")

(defun emacs-os-notes-new (title)
  "Start a note called TITLE."
  (interactive (list (read-string "Title of the note: ")))
  (let* ((title (if (string-blank-p title) (format-time-string "Note %Y-%m-%d %H.%M") (string-trim title)))
         (name (string-trim (replace-regexp-in-string "[^[:alnum:] ._-]+" "-" title) "[-. ]+" "[-. ]+"))
         (rel (format "Notes/%s.org" (if (string-empty-p name) "Note" name))))
    (emacs-os-files-open-path rel)
    (when (= (buffer-size) 0)
      (insert "#+TITLE: " title "\n#+DATE: " (format-time-string "%Y-%m-%d") "\n\n")
      (save-buffer))))

;; ---------------------------------------------------------------------------
;; Recovery of unsaved text
;; ---------------------------------------------------------------------------

(defvar-local emacs-os-recovery--tick nil "State of the buffer when it was last kept.")

(defun emacs-os-recovery-id (file)
  "Return the id under which unsaved text of FILE is kept."
  (md5 (encode-coding-string file 'utf-8)))

(defun emacs-os-recovery-autosave ()
  "Keep a copy of the unsaved changes of all files."
  (when (emacs-os-daemon-ready-p)
    (dolist (b (buffer-list))
      (with-current-buffer b
        (when (and buffer-file-name (buffer-modified-p)
                   (not (eql emacs-os-recovery--tick (buffer-chars-modified-tick)))
                   (< (buffer-size) (* 2 1024 1024)))
          (add-hook 'after-save-hook #'emacs-os-recovery--forget nil t)
          (when (emacs-os-rpc-safe "recovery.save_draft"
                                   `((id . ,(emacs-os-recovery-id buffer-file-name))
                                     (title . ,(file-name-nondirectory buffer-file-name))
                                     (target_rel . ,buffer-file-name)
                                     (content . ,(save-restriction
                                                   (widen)
                                                   (buffer-substring-no-properties (point-min) (point-max))))))
            (setq emacs-os-recovery--tick (buffer-chars-modified-tick))))))))

(defun emacs-os-recovery--forget ()
  "Drop the kept copy: the file is saved."
  (setq emacs-os-recovery--tick nil)
  (emacs-os-rpc-safe "recovery.discard_draft" `((id . ,(emacs-os-recovery-id buffer-file-name)))))

(defun emacs-os-recovery-open ()
  "Show the texts that were not saved when Emacs OS ended."
  (interactive)
  (emacs-os-ui-show "*Emacs OS Recovery*" #'emacs-os-recovery--render :max-width 130))

(defun emacs-os-recovery--render ()
  "Fill the list of unsaved texts."
  (let ((drafts (emacs-os-rpc "recovery.list_drafts")))
    (emacs-os-ui-insert-header 'history "Recovery" "Text that was not saved when Emacs OS ended")
    (if (null drafts)
        (emacs-os-ui-insert-empty 'check "Nothing to recover" "While you edit, unsaved changes are kept here every few seconds.")
      (dolist (d drafts)
        (let ((id (alist-get 'id d)) (file (alist-get 'target_rel d)) (title (alist-get 'title d)))
          (emacs-os-ui-insert-row
           `((,title :flex 2 :icon (file muted "·"))
             (,(emacs-os-ui-when (alist-get 'saved_at d) t) :flex 1 :from 60 :face emacs-os-muted-face))
           :id id :data d
           :controls
           (list (emacs-os-ui-link "Restore"
                                   (lambda ()
                                     (emacs-os-ui-visit
                                      (if (and file (file-name-absolute-p file))
                                          (find-file-noselect file)
                                        (generate-new-buffer title)))
                                     (erase-buffer)
                                     (insert (alist-get 'content d))
                                     (message "Restored. Save it to keep it.")))
                 (emacs-os-ui-link "Discard"
                                   (lambda ()
                                     (when (yes-or-no-p (format "Discard the unsaved text of %s? " title))
                                       (emacs-os-rpc "recovery.discard_draft" `((id . ,id)))
                                       (emacs-os-ui-refresh)))
                                   :danger t))))))))

;; ---------------------------------------------------------------------------
;; Calculator
;; ---------------------------------------------------------------------------

(defvar emacs-os-calc--history nil "Results, newest first: (EXPRESSION RESULT NOTE FAILED).")

(defvar emacs-os-calc-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "n" #'emacs-os-calc-eval)
    (dolist (key '("0" "1" "2" "3" "4" "5" "6" "7" "8" "9" "(" "-"))
      (define-key map key #'emacs-os-calc-type))
    map)
  "Keys of the calculator.")

(defun emacs-os-calc-open ()
  "Show the calculator."
  (interactive)
  (emacs-os-ui-show "*Emacs OS Calculator*" #'emacs-os-calc--render :keymap emacs-os-calc-mode-map :max-width 100))

(defun emacs-os-calc--render ()
  "Fill the calculator."
  (emacs-os-ui-insert-header 'calc "Calculator" "Type a calculation, or units to convert")
  (emacs-os-ui-insert-pills
   (emacs-os-ui-pill "Calculate" 'calc #'emacs-os-calc-eval :primary t :key "n")
   (and emacs-os-calc--history
        (emacs-os-ui-pill "Clear" nil (lambda () (setq emacs-os-calc--history nil) (emacs-os-ui-refresh)))))
  (insert "\n")
  (if (null emacs-os-calc--history)
      (progn
        (emacs-os-ui-insert-heading "Examples")
        (dolist (example '("1,250 / 2" "sqrt(144) + 2^3" "100 C to F" "12.5 A/dm2 to mA/cm2" "0.4 um to uin"))
          (emacs-os-ui-insert-row `((,example :flex 1 :icon (calc muted "·")))
                                  :id example :action (lambda () (emacs-os-calc-eval example)))))
    (dolist (h emacs-os-calc--history)
      (pcase-let ((`(,expression ,result ,note ,failed) h))
        (emacs-os-ui-insert-row
         `((,expression :flex 1 :face emacs-os-muted-face)
           (,result :flex 1 :align right :face ,(if failed 'emacs-os-danger-face '(:weight semi-bold))))
         :help "Copy the result"
         :action (lambda ()
                   (unless failed (kill-new result) (message "Copied %s." result))))
        (when note (emacs-os-ui-insert-note note))))))

(defun emacs-os-calc-type ()
  "Start a calculation with the key that was typed."
  (interactive)
  (emacs-os-calc-eval (read-string "Calculate: " (string last-command-event))))

(defun emacs-os-calc-eval (expression)
  "Calculate EXPRESSION."
  (interactive "sCalculate (or convert, like 100 C to F): ")
  (unless (string-blank-p expression)
    (push (condition-case err
              (let ((r (emacs-os-rpc "calc.eval" `((expression . ,expression)))))
                (list expression (alist-get 'formatted r) (alist-get 'note r) nil))
            (emacs-os-rpc-error (list expression (emacs-os-error-text err) nil t)))
          emacs-os-calc--history)
    (setq emacs-os-calc--history (seq-take emacs-os-calc--history 50))
    (if (get-buffer-window "*Emacs OS Calculator*")
        (emacs-os-ui-render "*Emacs OS Calculator*")
      (message "%s = %s" expression (nth 1 (car emacs-os-calc--history))))))

;; ---------------------------------------------------------------------------
;; Web
;; ---------------------------------------------------------------------------

(defun emacs-os-web--backend ()
  "Return what shows web pages here: `xwidget', `window' or `text'."
  (cond ((not (display-graphic-p)) 'text)
        ((featurep 'xwidget-internal) 'xwidget)
        ((or (memq system-type '(windows-nt darwin))
             ;; The Linux files bring a web engine; other builds may not have one.
             (file-executable-p (expand-file-name "bin/emacs-os-webview" (or (getenv "EMACS_OS_ROOT") "/nonexistent"))))
         'window)
        (t 'text)))

(defun emacs-os-open-url (url)
  "Open URL inside Emacs OS."
  (interactive (list (read-string "Web address or search: ")))
  (let ((url (emacs-os-web--address url)))
    (pcase (emacs-os-web--backend)
      ('xwidget (select-window (emacs-os-ui-main-window))
                (xwidget-webkit-browse-url url))
      ('window
       (condition-case err
           (progn (emacs-os-rpc "webview.open" (append `((url . ,url)) (emacs-os-ui-frame-embed-rect 1140 760)))
                  (message "Opened %s." url))
         (emacs-os-rpc-error
          (message "%s Showing it as text." (emacs-os-error-text err))
          (emacs-os-web--text url))))
      (_ (emacs-os-web--text url)))))

(declare-function xwidget-webkit-browse-url "xwidget")

(defun emacs-os-web--address (text)
  "Return the address for TEXT, which may be words to search for."
  (let ((text (string-trim text)))
    (cond ((string-empty-p text) (user-error "No address given"))
          ((string-match-p "\\`[a-z]+://" text) text)
          ((and (string-match-p "\\`[^ ]+\\.[a-z]\\{2,\\}\\(?:[:/].*\\)?\\'" text)) (concat "https://" text))
          (t (concat "https://duckduckgo.com/html/?q=" (url-hexify-string text))))))

(defun emacs-os-web--text (url)
  "Show URL as text."
  (select-window (emacs-os-ui-main-window))
  (emacs-os-ui--close-companion (selected-window))
  (eww url))

(defvar emacs-os-web-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "/" #'emacs-os-open-url)
    (define-key map "o" #'emacs-os-open-url)
    map)
  "Keys of the web view.")

(defun emacs-os-browser-open ()
  "Show the web apps and ask for an address."
  (interactive)
  (emacs-os-ui-show "*Emacs OS Web*" #'emacs-os-web--render :keymap emacs-os-web-mode-map :max-width 130))

(defun emacs-os-web--render ()
  "Fill the web view."
  (let ((apps (emacs-os-rpc "apps.webapps.list")))
    (emacs-os-ui-insert-header
     'web "Web"
     (pcase (emacs-os-web--backend)
       ('text "Pages are shown as text here")
       ('window "Pages open in a window of Emacs OS, apart from your normal browser")
       (_ "Pages open inside Emacs OS")))
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "Go to address or search" 'search #'emacs-os-open-url :primary t :key "/")
     (emacs-os-ui-pill "Add web app" 'web #'emacs-os-web-add))
    (emacs-os-ui-insert-heading "Web apps")
    (insert "\n")
    (if (null apps)
        (emacs-os-ui-insert-note "None. Add the sites you use often.")
      (dolist (app apps)
        (let ((url (alist-get 'url app)) (id (alist-get 'id app)) (name (alist-get 'name app)))
          (emacs-os-ui-insert-row
           `((,name :flex 1 :icon (web accent "·"))
             (,url :flex 2 :from 60 :face emacs-os-muted-face))
           :id id :data app :action (lambda () (emacs-os-open-url url))
           :controls (list (emacs-os-ui-link "Remove"
                                             (lambda ()
                                               (when (yes-or-no-p (format "Remove %s from the list? " name))
                                                 (emacs-os-rpc "apps.webapps.remove" `((id . ,id)))
                                                 (emacs-os-ui-refresh)))))))))))

(defun emacs-os-web-add ()
  "Add a site to the web apps."
  (interactive)
  (let* ((url (emacs-os-web--address (read-string "Address: " "https://")))
         (host (or (url-host (url-generic-parse-url url)) url))
         (name (or (emacs-os-ui-read "Name: " (string-remove-prefix "www." host)) host)))
    (emacs-os-rpc "apps.webapps.add" `((name . ,name) (url . ,url)))
    (emacs-os-ui-refresh)))

;; ---------------------------------------------------------------------------
;; Terminal
;; ---------------------------------------------------------------------------

(defvar explicit-pwsh.exe-args)
(defvar comint-process-echoes)
(defvar explicit-powershell.exe-args)

(defun emacs-os-terminal-open ()
  "Open a terminal in the workspace."
  (interactive)
  (let ((default-directory (emacs-os-workspace-root))
        (name "*Emacs OS Terminal*"))
    (if (process-live-p (get-buffer-process name))
        (emacs-os-ui-visit (get-buffer name))
      (select-window (emacs-os-ui-main-window))
      (emacs-os-ui--close-companion (selected-window))
      (if (eq system-type 'windows-nt)
          (let* ((shell (or (executable-find "pwsh") (executable-find "powershell") (executable-find "cmd")))
                 (explicit-shell-file-name shell)
                 (coding-system-for-read 'utf-8)
                 (coding-system-for-write 'utf-8-unix)
                 (display-buffer-overriding-action '(display-buffer-same-window))
                 ;; Without a console the shell has to be told to use UTF-8.
                 ;; Profiles are written for a console; many end the shell
                 ;; or fail when it reads from a pipe.
                 (args '("-NoLogo" "-NoProfile" "-NoExit" "-Command"
                         "[Console]::OutputEncoding=[Console]::InputEncoding=[Text.UTF8Encoding]::new($false)"))
                 (explicit-pwsh.exe-args args)
                 (explicit-powershell.exe-args args))
            (ignore explicit-pwsh.exe-args explicit-powershell.exe-args)
            (shell name)
            ;; PowerShell repeats what it reads.
            (setq-local comint-process-echoes (and (string-match-p "p\\(wsh\\|owershell\\)" shell) t)))
        (let ((shell (or (getenv "SHELL") (executable-find "bash") "/bin/sh")))
          (set-buffer (make-term "Emacs OS Terminal" shell))
          (term-mode)
          (term-char-mode)
          (switch-to-buffer (current-buffer) nil t)))
      (set-window-margins nil 1 1)
      (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh)))))

;; ---------------------------------------------------------------------------
;; Clipboard
;; ---------------------------------------------------------------------------

(defvar emacs-os-clipboard--origin nil "Buffer to paste into.")

(defun emacs-os-clipboard-capture ()
  "Add the text copied last to the history."
  (when (and (emacs-os-daemon-ready-p) (not (equal (emacs-os-policy 'clipboard_mode) "disabled")))
    (when-let* ((text (ignore-errors (substring-no-properties (current-kill 0 t)))))
      (when (< 0 (length text) 32768)
        (emacs-os-rpc-safe "clipboard.push" `((text . ,text)))))))

(defun emacs-os-clipboard--after-copy (text &rest _)
  "Remember TEXT, which was just copied."
  (when (and (emacs-os-daemon-ready-p) (< 0 (length text) 32768))
    (run-with-idle-timer 0.5 nil #'emacs-os-clipboard-capture)))

(advice-add 'kill-new :after #'emacs-os-clipboard--after-copy)

(defun emacs-os-clipboard-open ()
  "Show what was copied; choose something to paste it."
  (interactive)
  (unless (derived-mode-p 'emacs-os-view-mode)
    (setq emacs-os-clipboard--origin (and (not buffer-read-only) (current-buffer))))
  (emacs-os-clipboard-capture)
  (emacs-os-ui-show "*Emacs OS Clipboard*" #'emacs-os-clipboard--render :max-width 130))

(defun emacs-os-clipboard--use (text)
  "Copy TEXT and paste it where the user came from."
  (kill-new text)
  (if (not (buffer-live-p emacs-os-clipboard--origin))
      (message "Copied.")
    (emacs-os-ui-visit emacs-os-clipboard--origin)
    (barf-if-buffer-read-only)
    (insert text)))

(defun emacs-os-clipboard--render ()
  "Fill the clipboard history."
  (let ((entries (emacs-os-rpc "clipboard.list")))
    (emacs-os-ui-insert-header 'clipboard "Clipboard"
                               (if (buffer-live-p emacs-os-clipboard--origin)
                                   (format "Choose a text to paste it into %s" (buffer-name emacs-os-clipboard--origin))
                                 "The last 25 texts you copied; choose one to copy it again"))
    (if (null entries)
        (emacs-os-ui-insert-empty 'clipboard "Nothing copied yet" "The history is only kept until you sign out or quit.")
      (emacs-os-ui-insert-pills
       (emacs-os-ui-pill "Clear" 'trash (lambda () (emacs-os-rpc "clipboard.clear") (emacs-os-ui-refresh))))
      (insert "\n")
      (dolist (e entries)
        (let ((id (alist-get 'id e)) (text (alist-get 'text e)) (pinned (alist-get 'pinned e)))
          (emacs-os-ui-insert-row
           `((,text :flex 1 :icon ,(if pinned '(star amber "*") '(clipboard muted "·"))))
           :id id :data e :action (lambda () (emacs-os-clipboard--use text))
           :controls (list (emacs-os-ui-link (if pinned "Unpin" "Pin")
                                             (lambda () (emacs-os-rpc "clipboard.pin" `((id . ,id))) (emacs-os-ui-refresh)))
                           (emacs-os-ui-link "Delete"
                                             (lambda () (emacs-os-rpc "clipboard.delete" `((id . ,id))) (emacs-os-ui-refresh))))))))))

;; ---------------------------------------------------------------------------
;; Task Manager
;; ---------------------------------------------------------------------------

(defun emacs-os-taskman-open ()
  "Show what is running and what is open."
  (interactive)
  (emacs-os-ui-show "*Emacs OS Task Manager*" #'emacs-os-taskman--render :max-width 130))

(defun emacs-os-taskman--render ()
  "Fill the Task Manager."
  (let* ((metrics (emacs-os-rpc "system.metrics"))
         (running (seq-filter (lambda (p) (alist-get 'alive p)) (emacs-os-rpc "apps.running")))
         (webs (seq-filter (lambda (w) (alist-get 'alive w)) (emacs-os-rpc-safe "webview.list")))
         (memory (alist-get 'rss (process-attributes (emacs-pid))))
         (uptime (or (alist-get 'uptime_seconds metrics) 0)))
    (emacs-os-ui-insert-header 'activity "Task Manager" nil)
    (emacs-os-ui-insert-fields
     `(("Running for" . ,(format-seconds "%h h %m min" uptime))
       ,@(and memory `(("Memory of Emacs OS" . ,(emacs-os-files--human-size (* 1024 memory)))))
       ("Size of the workspace" . ,(emacs-os-files--human-size (alist-get 'workspace_bytes metrics)))
       ("Processes" . ,(format "%d (Emacs), %s (service)" (emacs-pid) (alist-get 'daemon_pid metrics)))))
    (emacs-os-ui-insert-heading "Programs and web windows")
    (unless (or running webs) (emacs-os-ui-insert-note "None."))
    (dolist (p running)
      (let ((id (alist-get 'app_id p)))
        (emacs-os-ui-insert-row `((,id :flex 1 :icon (apps accent "·")) (,(format "process %s" (alist-get 'pid p)) :width 18 :from 50 :face emacs-os-muted-face))
                                :id id :data p
                                :controls (list (emacs-os-ui-link "End" (lambda () (emacs-os-rpc "apps.stop" `((app_id . ,id))) (emacs-os-ui-refresh))
                                                                  :danger t)))))
    (dolist (w webs)
      (let ((id (alist-get 'id w)))
        (emacs-os-ui-insert-row `((,(or (alist-get 'title w) (alist-get 'url w)) :flex 1 :icon (web accent "·")))
                                :id id :data w
                                :controls (list (emacs-os-ui-link "Close" (lambda () (emacs-os-rpc "webview.close" `((id . ,id))) (emacs-os-ui-refresh)))))))
    (emacs-os-ui-insert-heading "Open files")
    (let ((files (seq-filter #'buffer-file-name (buffer-list))))
      (unless files (emacs-os-ui-insert-note "None."))
      (dolist (b files)
        (emacs-os-ui-insert-row
         `((,(buffer-name b) :flex 1 :icon (file muted "·"))
           (,(if (buffer-modified-p b) "not saved" "") :width 10 :face emacs-os-warning-face)
           (,(emacs-os-files--human-size (buffer-size b)) :width 9 :align right :from 50 :face emacs-os-muted-face))
         :id (buffer-name b) :data b :action (lambda () (emacs-os-ui-visit b))
         :controls (list (emacs-os-ui-link "Close" (lambda () (kill-buffer b) (emacs-os-ui-refresh)))))))))

;; ---------------------------------------------------------------------------
;; App Catalog
;; ---------------------------------------------------------------------------

(defun emacs-os-store-open ()
  "Show the free programs that can be added."
  (interactive)
  (emacs-os-ui-show "*Emacs OS App Catalog*" #'emacs-os-store--render :max-width 130))

(defun emacs-os-store--render ()
  "Fill the App Catalog."
  (let ((catalog (emacs-os-rpc "apps.catalog")) (category nil))
    (emacs-os-ui-insert-header 'apps "App Catalog" "Free programs that need no installation, from the releases of their makers")
    (dolist (app (sort (copy-sequence catalog)
                       (lambda (a b) (string-lessp (alist-get 'category a) (alist-get 'category b)))))
      (unless (equal category (alist-get 'category app))
        (setq category (alist-get 'category app))
        (emacs-os-ui-insert-heading category))
      (let* ((id (alist-get 'id app)) (name (alist-get 'name app))
             (busy (assoc "apps.install" (seq-filter (lambda (c) (equal (alist-get 'app_id (cdr c)) id)) emacs-os-ui--running)))
             (home (alist-get 'homepage app)) (view (current-buffer)))
        (emacs-os-ui-insert-row
         `((,name :width 18 :icon (apps ,(if (alist-get 'path app) 'success 'muted) "·") :face (:weight semi-bold))
           (,(alist-get 'description app) :flex 1 :from 50)
           (,(alist-get 'license app) :width 14 :from 100 :face emacs-os-muted-face))
         :id id :data app :tail 22
         :controls
         (list (cond (busy (propertize "Installing..." 'face 'emacs-os-muted-face))
                     ((alist-get 'path app)
                      (if (alist-get 'gui app)
                          (emacs-os-ui-link "Start" (lambda ()
                                                      (emacs-os-rpc "apps.launch" `((app_id . ,id)))
                                                      (message "Started %s." name)))
                        (propertize "In Terminal" 'face 'emacs-os-muted-face)))
                     ((alist-get 'repo app)
                      (emacs-os-ui-link "Install" (lambda () (emacs-os-store--install id name home view)))))
               (emacs-os-ui-link "Website" (lambda () (emacs-os-open-url home)))))))
    (insert "\n")
    (emacs-os-ui-insert-note "Downloads are checked against the SHA-256 sum that GitHub publishes for them, and kept in the data folder of Emacs OS.")))

(defun emacs-os-store--install (id name home view)
  "Install program ID called NAME from HOME and update VIEW."
  (when (yes-or-no-p (format "Download %s from its GitHub releases and install it (%s)? " name home))
    (emacs-os-ui-async (format "Installing %s" name) "apps.install" `((app_id . ,id))
                       (lambda (_)
                         (emacs-os-ui-render view)
                         (emacs-os-notify "App Catalog" (format "%s is installed" name) "" 'success))
                       (lambda (text)
                         (emacs-os-ui-render view)
                         (emacs-os-notify "App Catalog" (format "%s was not installed" name) text 'error)))
    (emacs-os-ui-render view)))

;; ---------------------------------------------------------------------------
;; Diagnostics
;; ---------------------------------------------------------------------------

(defun emacs-os-diagnostics-open ()
  "Show recent events and problems."
  (interactive)
  (emacs-os-ui-show "*Emacs OS Diagnostics*" #'emacs-os-diagnostics--render))

(defun emacs-os-diagnostics--render ()
  "Fill the list of events."
  (let ((events (reverse (emacs-os-rpc "system.diagnostics.list"))))
    (emacs-os-ui-insert-header 'activity "Diagnostics" "Recent events, without private data")
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "Copy all" 'clipboard
                       (lambda ()
                         (kill-new (mapconcat (lambda (e) (format "%s %s %s: %s" (alist-get 'timestamp e) (alist-get 'level e)
                                                                  (alist-get 'source e) (alist-get 'message e)))
                                              events "\n"))
                         (message "Copied.")))
     (emacs-os-ui-pill "Clear" 'trash (lambda () (emacs-os-rpc "system.diagnostics.clear") (emacs-os-ui-refresh))))
    (insert "\n")
    (if (null events)
        (emacs-os-ui-insert-note "Nothing happened.")
      (dolist (e events)
        (let ((level (or (alist-get 'level e) "info")))
          (emacs-os-ui-insert-row
           `((,(emacs-os-ui-when (alist-get 'timestamp e)) :width 9 :face emacs-os-muted-face)
             (,level :width 9 :face ,(pcase (downcase level) ("error" 'emacs-os-danger-face) ((or "warn" "warning") 'emacs-os-warning-face)
                                            (_ 'emacs-os-muted-face)))
             (,(alist-get 'source e) :width 12 :from 80 :face emacs-os-accent-face)
             (,(alist-get 'message e) :flex 1))
           :id (alist-get 'id e) :data e :action (lambda () (message "%s" (alist-get 'message e)))))))))

;; ---------------------------------------------------------------------------
;; Settings
;; ---------------------------------------------------------------------------

(defvar emacs-os-update--found nil "Result of the last search for an update.")

(defun emacs-os-settings-open ()
  "Show the settings."
  (interactive)
  (emacs-os-ui-show "*Emacs OS Settings*" #'emacs-os-settings--render :max-width 120))

(defun emacs-os-settings--render ()
  "Fill the settings."
  (let* ((status (emacs-os-rpc "session.status"))
         (policy (emacs-os-rpc "system.policy.get"))
         (then (lambda (f) (lambda () (funcall f) (emacs-os-ui-render "*Emacs OS Settings*")))))
    (emacs-os-ui-insert-header 'settings "Settings")
    (emacs-os-ui-insert-heading "Appearance")
    (insert "\n")
    (emacs-os-ui-insert-pills
     (mapcar (lambda (theme)
               (emacs-os-ui-pill (cdr theme) nil (lambda () (emacs-os-apply-theme (car theme)) (message "Theme: %s" (cdr theme)))
                                 :primary (eq (car theme) emacs-os-current-theme)))
             emacs-os-theme-names))
    (insert "\n")
    (emacs-os-ui-insert-check "Night Light: warmer colors for the evening" emacs-os-night-light-enabled #'emacs-os-toggle-night-light)
    (emacs-os-ui-insert-check "Rail with the apps at the left edge" (emacs-os-state-get 'rail t) (funcall then #'emacs-os-sidebar-toggle))
    (when (display-graphic-p)
      (insert "\n")
      (emacs-os-ui-insert-pills
       (emacs-os-ui-pill "Smaller" nil #'emacs-os-scale-decrease :key "Ctrl+-")
       (emacs-os-ui-pill (format "%d%%" (emacs-os-zoom-percent)) nil #'emacs-os-scale-reset)
       (emacs-os-ui-pill "Larger" nil #'emacs-os-scale-increase :key "Ctrl+=")))
    (emacs-os-ui-insert-heading "Keyboard")
    (insert "\n")
    (emacs-os-ui-insert-pills
     (mapcar (lambda (profile)
               (emacs-os-ui-pill (cdr profile) nil (funcall then (lambda () (emacs-os-select-keymap-profile (car profile))))
                                 :primary (eq (car profile) emacs-os-keymap-profile)))
             emacs-os-keymap-profiles)
     (emacs-os-ui-pill "Show shortcuts" 'keyboard #'emacs-os-shortcuts-open :key "F1"))
    (emacs-os-ui-insert-heading "Notifications and weather")
    (insert "\n")
    (emacs-os-ui-insert-check "Do Not Disturb: collect notifications without showing them" emacs-os-focus-assist
                              (funcall then #'emacs-os-toggle-focus-assist))
    (insert "\n")
    (emacs-os-ui-insert-pills (emacs-os-ui-pill "Place for the weather" 'weather #'emacs-os-weather-set-place))
    (emacs-os-ui-insert-heading "Security")
    (insert "\n")
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill (if (alist-get 'has_pin status) "Change or remove PIN" "Set a PIN") 'lock #'emacs-os-session-set-pin)
     (emacs-os-ui-pill "Lock now" nil #'emacs-os-session-lock)
     (emacs-os-ui-pill "Accounts" 'user #'emacs-os-accounts-open))
    (insert "\n")
    (emacs-os-ui-insert-note
     (if (alist-get 'has_pin status)
         "The PIN is asked for after locking and after a restart. It does not encrypt the files."
       "Without a PIN, locking only hides the screen."))
    (emacs-os-ui-insert-heading "About")
    (insert "\n")
    (emacs-os-ui-insert-fields
     `(("Version" . ,(if (fboundp 'emacs-os-version) (emacs-os-version) (or emacs-os-daemon-version "")))
       ("Workspace" . ,(or (alist-get 'account (alist-get 'active status)) ""))
       ("Files are in" . ,(or (alist-get 'workspace_root (alist-get 'active status)) ""))
       ,@(emacs-os-settings--policy-fields policy)))
    (insert "\n")
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "Look for an update" nil #'emacs-os-update-check)
     (emacs-os-ui-pill "Diagnostics" 'activity #'emacs-os-diagnostics-open)
     (emacs-os-ui-pill "Recovery" 'history #'emacs-os-recovery-open))
    (when emacs-os-update--found
      (insert "\n")
      (if (alist-get 'update_available emacs-os-update--found)
          (progn
            (emacs-os-ui-insert-note (format "Version %s is available." (alist-get 'latest_version emacs-os-update--found)) 'emacs-os-success-face)
            (insert "\n")
            (emacs-os-ui-insert-pills
             (emacs-os-ui-pill "Download it" nil #'emacs-os-update-download :primary t)
             (emacs-os-ui-pill "What is new" 'web (lambda () (emacs-os-open-url (alist-get 'release_url emacs-os-update--found))))))
        (emacs-os-ui-insert-note "This is the latest version.")))))

(defun emacs-os-settings--policy-fields (policy)
  "Return the rules in POLICY that restrict something, for the user to know."
  (delq nil
        (list (when (> (or (alist-get 'idle_lock_minutes policy) 0) 0)
                (cons "Policy" (format "locks after %d minutes" (alist-get 'idle_lock_minutes policy))))
              (when (equal (alist-get 'file_import policy) "block") (cons "Policy" "files cannot be added"))
              (when (equal (alist-get 'file_export policy) "block") (cons "Policy" "files cannot be saved elsewhere"))
              (when (equal (alist-get 'weather policy) "block") (cons "Policy" "no weather"))
              (unless (alist-get 'allow_added_webapps policy) (cons "Policy" "web apps cannot be added"))
              (unless (equal (alist-get 'clipboard_mode policy) "bidirectional")
                (cons "Policy" (format "clipboard: %s" (alist-get 'clipboard_mode policy)))))))

(defun emacs-os-update-check ()
  "Look for a newer version."
  (interactive)
  (emacs-os-ui-async "Looking for an update" "system.update.check" nil
                     (lambda (result)
                       (setq emacs-os-update--found result)
                       (if (get-buffer-window "*Emacs OS Settings*")
                           (emacs-os-ui-render "*Emacs OS Settings*")
                         (message "Latest version: %s" (alist-get 'latest_version result))))))

(defun emacs-os-update--asset ()
  "Return the file of the found release for this computer."
  (let ((pattern (pcase system-type
                   ('windows-nt "windows.*\\.exe\\'")
                   ('darwin (if (string-match-p "\\`\\(?:aarch64\\|arm64\\)" system-configuration) "macos.*\\(?:arm64\\|aarch64\\)" "macos.*x86_64"))
                   (_ "linux.*x86_64"))))
    (seq-find (lambda (a) (string-match-p pattern (alist-get 'name a))) (alist-get 'assets emacs-os-update--found))))

(defun emacs-os-update-download ()
  "Download the version that was found and check it."
  (interactive)
  (let ((asset (emacs-os-update--asset))
        (sums (seq-find (lambda (a) (string-match-p "SHA256SUMS" (alist-get 'name a))) (alist-get 'assets emacs-os-update--found))))
    (if (not (and asset sums))
        (progn (message "This release has no file for this computer.")
               (emacs-os-open-url (alist-get 'release_url emacs-os-update--found)))
      (when (yes-or-no-p (format "Download %s (%s)? " (alist-get 'name asset)
                                 (emacs-os-files--human-size (alist-get 'size asset))))
        (emacs-os-ui-async "Downloading the update" "system.update.stage"
                           `((binary_url . ,(alist-get 'browser_download_url asset))
                             (sums_url . ,(alist-get 'browser_download_url sums))
                             (asset_name . ,(alist-get 'name asset)))
                           (lambda (result)
                             (emacs-os-notify "Update" "Downloaded and checked"
                                              (format "To use it, quit Emacs OS and replace the program file with %s."
                                                      (alist-get 'staged_path result))
                                              'success)))))))

(provide 'emacs-os-apps)
;;; emacs-os-apps.el ends here
