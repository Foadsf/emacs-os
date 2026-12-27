;;; emacs-os-apps.el --- Built-in productivity & digital-life apps -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'calendar)
(require 'eww)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-notifications)
(require 'emacs-os-workspaces)

;; ---------------------------------------------------------------------------
;; 1. Kanban Tasks Board
;; ---------------------------------------------------------------------------

(defun emacs-os-tasks-open ()
  "Open the interactive Kanban Tasks board."
  (interactive)
  (let ((buf (get-buffer-create "*Emacs OS Tasks*")))
    (switch-to-buffer buf)
    (emacs-os-tasks-render)))

(defun emacs-os-tasks-create-interactive ()
  "Prompt to create a new Kanban card."
  (interactive)
  (let* ((title (read-string "Task title: "))
         (bucket (completing-read "Bucket: " '("Inbox" "In Progress" "Review" "Done") nil t nil nil "Inbox"))
         (priority (completing-read "Priority: " '("low" "normal" "high" "urgent") nil t nil nil "normal")))
    (when (not (string-empty-p title))
      (emacs-os-rpc "tasks.create" `((title . ,title) (bucket . ,bucket) (priority . ,priority)))
      (emacs-os-notify "Tasks" "Card created" title 'success)
      (emacs-os-tasks-render))))

(defun emacs-os-tasks-render ()
  "Render the Kanban board columns."
  (when-let ((buf (get-buffer "*Emacs OS Tasks*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t)
            (tasks (emacs-os-rpc-safe "tasks.list")))
        (special-mode)
        (setq-local header-line-format
                    (propertize "  KANBAN TASKS   |   Click [+ New Task] or [Move] / [Done] / [Delete] on any card"
                                'face 'emacs-os-bar-face))
        (erase-buffer)
        (insert (propertize "\n  Kanban Board\n\n  " 'face 'emacs-os-title-face))
        (insert-text-button " + New Task " 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-tasks-create-interactive)))
        (insert "  ")
        (insert-text-button " Refresh " 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-tasks-render)))
        (insert "\n\n")
        (dolist (bucket '("Inbox" "In Progress" "Review" "Done"))
          (let ((cards (cl-remove-if-not (lambda (c) (equal (alist-get 'bucket c) bucket)) tasks)))
            (insert (propertize (format "  ▸ %s (%d)\n" bucket (length cards))
                                'face 'emacs-os-card-header-face))
            (if (null cards)
                (insert (propertize "     (empty)\n" 'face 'emacs-os-muted-face))
              (dolist (c cards)
                (let ((cid (alist-get 'id c))
                      (title (alist-get 'title c))
                      (prio (alist-get 'priority c)))
                  (insert (format "     • %-42s [%s]  " title prio))
                  (insert-text-button "[Move]" 'face 'emacs-os-button-face
                                      'action (lambda (_)
                                                (let ((dst (completing-read "Move to bucket: "
                                                                            '("Inbox" "In Progress" "Review" "Done")
                                                                            nil t)))
                                                  (emacs-os-rpc "tasks.move" `((id . ,cid) (bucket . ,dst)))
                                                  (emacs-os-tasks-render))))
                  (insert " ")
                  (insert-text-button "[Del]" 'face 'emacs-os-danger-face
                                      'action (lambda (_)
                                                (when (yes-or-no-p (format "Delete '%s'? " title))
                                                  (emacs-os-rpc "tasks.delete" `((id . ,cid)))
                                                  (emacs-os-tasks-render))))
                  (insert "\n"))))
            (insert "\n")))
        (goto-char (point-min))))))

;; ---------------------------------------------------------------------------
;; 2. Notes & Crash-Safe Draft Recovery
;; ---------------------------------------------------------------------------

(defun emacs-os-notes-new (&optional title)
  "Create a new Org note inside the user enclave."
  (interactive "sNote title: ")
  (let* ((clean (if (and title (not (string-empty-p title))) title (format-time-string "Note-%Y%m%d-%H%M")))
         (slug (replace-regexp-in-string "[^A-Za-z0-9_-]+" "-" clean))
         (rel (format "%s.org" slug)))
    (emacs-os-files-open-path rel)
    (when (= (buffer-size) 0)
      (insert (format "#+TITLE: %s\n#+DATE: %s\n\n* Notes\n" clean (format-time-string "%Y-%m-%d"))))))

(defun emacs-os-recovery-autosave ()
  "Seal unsaved modified text buffers into enclave recovery drafts."
  (when (emacs-os-daemon-ready-p)
    (dolist (b (buffer-list))
      (with-current-buffer b
        (when (and (buffer-modified-p)
                   (not (string-prefix-p " " (buffer-name b)))
                   (not (string-prefix-p "*" (buffer-name b)))
                   (< (buffer-size) (* 2 1024 1024)))
          (emacs-os-rpc-safe "recovery.save_draft"
                             `((id . ,(md5 (buffer-name b)))
                               (title . ,(buffer-name b))
                               (target_rel . ,(or buffer-file-name ""))
                               (content . ,(buffer-substring-no-properties (point-min) (point-max))))))))))

(defun emacs-os-recovery-open ()
  "List and restore sealed crash-recovery drafts."
  (interactive)
  (let ((drafts (emacs-os-rpc-safe "recovery.list_drafts"))
        (buf (get-buffer-create "*Emacs OS Recovery*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize "\n  Sealed Crash-Recovery Drafts\n\n" 'face 'emacs-os-title-face))
        (if (null drafts)
            (insert (propertize "  No pending unsaved drafts.\n" 'face 'emacs-os-muted-face))
          (dolist (d drafts)
            (let ((did (alist-get 'id d))
                  (title (alist-get 'title d))
                  (content (alist-get 'content d)))
              (insert (format "  • %-36s (%s)  " title (alist-get 'saved_at d)))
              (insert-text-button "[Restore]" 'face 'emacs-os-button-face
                                  'action (lambda (_)
                                            (let ((rb (get-buffer-create (format "*Recovered: %s*" title))))
                                              (with-current-buffer rb
                                                (erase-buffer)
                                                (insert content))
                                              (switch-to-buffer rb))))
              (insert " ")
              (insert-text-button "[Discard]" 'face 'emacs-os-danger-face
                                  'action (lambda (_)
                                            (emacs-os-rpc "recovery.discard_draft" `((id . ,did)))
                                            (emacs-os-recovery-open)))
              (insert "\n"))))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

;; ---------------------------------------------------------------------------
;; 3. Calculator & Engineering Unit Converter
;; ---------------------------------------------------------------------------

(defun emacs-os-calc-open ()
  "Open interactive scientific calculator and engineering unit converter."
  (interactive)
  (let ((buf (get-buffer-create "*Emacs OS Calc*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize "\n  Scientific Calculator & Unit Converter\n" 'face 'emacs-os-title-face))
        (insert (propertize "  Examples: '1,250 / 2', 'sqrt(144) + 2^3', '12.5 A/dm2 to mA/cm2', '0.4 um to uin', '100 C to F'\n\n  "
                            'face 'emacs-os-muted-face))
        (insert-text-button " Evaluate Expression " 'face 'emacs-os-button-face
                            'action (lambda (_) (call-interactively #'emacs-os-calc-eval)))
        (insert "\n\n")
        (goto-char (point-max))))
    (switch-to-buffer buf)
    (call-interactively #'emacs-os-calc-eval)))

(defun emacs-os-calc-eval (expr)
  "Evaluate EXPR via the daemon calculator and append to `*Emacs OS Calc*'."
  (interactive "sExpression or unit conversion: ")
  (when (not (string-empty-p (string-trim expr)))
    (let ((res (condition-case err
                   (emacs-os-rpc "calc.eval" `((expression . ,expr)))
                 (error (list (cons 'error (error-message-string err)))))))
      (when-let ((buf (get-buffer-create "*Emacs OS Calc*")))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (goto-char (point-max))
            (if-let ((e (alist-get 'error res)))
                (insert (propertize (format "  %s  =>  ERROR: %s\n" expr e) 'face 'emacs-os-danger-face))
              (insert (propertize (format "  %s  =  " expr) 'face 'emacs-os-muted-face)
                      (propertize (format "%s\n" (alist-get 'formatted res)) 'face 'emacs-os-success-face))
              (when-let ((note (alist-get 'note res)))
                (insert (propertize (format "     Note: %s\n" note) 'face 'emacs-os-warning-face))))))))))

;; ---------------------------------------------------------------------------
;; 4. Web Browser & Added Web Apps (GUI WebKit xwidget + TUI eww)
;; ---------------------------------------------------------------------------

(defun emacs-os-open-url (url)
  "Open URL inside Emacs OS.
In GUI mode, prefers native xwidget WebKit or the daemon's isolated enclave
WebView app window; falls back seamlessly to built-in `eww' in TUI mode."
  (interactive "sURL (https://...): ")
  (cond
   ((and (display-graphic-p) (fboundp 'xwidget-webkit-browse-url))
    (xwidget-webkit-browse-url url))
   ((and (display-graphic-p) (emacs-os-daemon-ready-p))
    (condition-case nil
        (let ((sess (emacs-os-rpc "webview.open" `((url . ,url)))))
          (emacs-os-notify "WebView" "Opened in isolated enclave"
                           (format "%s (%s)" url (alist-get 'backend sess)) 'info))
      (error (eww url))))
   (t (eww url))))

(defun emacs-os-browser-open ()
  "Open the Web Browser & Added Web Apps launcher."
  (interactive)
  (let ((apps (emacs-os-rpc-safe "apps.webapps.list"))
        (buf (get-buffer-create "*Emacs OS Browser*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize "\n  Web Browser & Web Apps\n" 'face 'emacs-os-title-face))
        (insert (propertize (format "  Engine: %s\n\n  "
                                    (if (and (display-graphic-p) (fboundp 'xwidget-webkit-browse-url))
                                        "Native WebView Xwidget (GUI)"
                                      "Built-in EWW Rich Reader (GUI/TUI)"))
                            'face 'emacs-os-muted-face))
        (insert-text-button " Open URL... " 'face 'emacs-os-button-face
                            'action (lambda (_) (call-interactively #'emacs-os-open-url)))
        (insert "  ")
        (insert-text-button " + Add Web App (https) " 'face 'emacs-os-button-face
                            'action (lambda (_)
                                      (let ((name (read-string "Web app name: "))
                                            (url (read-string "HTTPS URL: " "https://")))
                                        (emacs-os-rpc "apps.webapps.add" `((name . ,name) (url . ,url)))
                                        (emacs-os-browser-open))))
        (insert "\n\n")
        (dolist (a apps)
          (let ((name (alist-get 'name a))
                (url (alist-get 'url a)))
            (insert "  • ")
            (insert-text-button (format "%-22s" name) 'face 'emacs-os-accent-face
                                'action (lambda (_) (emacs-os-open-url url)))
            (insert (propertize (format "  %s\n" url) 'face 'emacs-os-muted-face))))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

;; ---------------------------------------------------------------------------
;; 5. Mail, Calendar, Terminal, Clipboard, TaskMan, Store, Diagnostics, Settings
;; ---------------------------------------------------------------------------

(defvar emacs-os-mail--folder "Inbox" "Active mailbox folder.")
(defvar emacs-os-mail--query "" "Active mail search filter.")
(defvar emacs-os-mail--selected-id nil "Currently viewed message ID.")

(defun emacs-os-mail-open (&optional folder-or-subject)
  "Open the full DNR-parity Email Client (IMAP/SMTP TLS, attachments, search, safe drafts)."
  (interactive)
  (when (member folder-or-subject '("Inbox" "Starred" "Drafts" "Sent" "Archive" "Trash" "All"))
    (setq emacs-os-mail--folder folder-or-subject))
  (let* ((msgs (emacs-os-rpc-safe "mail.list"
                                  `((folder . ,emacs-os-mail--folder)
                                    (query . ,emacs-os-mail--query))))
         (sel (or (cl-find-if (lambda (m) (equal (alist-get 'id m) emacs-os-mail--selected-id)) msgs)
                  (car msgs)))
         (buf (get-buffer-create "*Emacs OS Mail*")))
    (setq emacs-os-mail--selected-id (and sel (alist-get 'id sel)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (setq-local cursor-type nil)
        (emacs-os-ui-setup-buffer)
        (setq-local header-line-format nil)
        (erase-buffer)
        (insert "\n  "
                (emacs-os-svg-icon-string 'mail (emacs-os-color 'amber) 20 "✉")
                "  "
                (propertize "Mail" 'face 'emacs-os-title-face)
                "   "
                (propertize (format "%s  ·  %d message%s%s"
                                    emacs-os-mail--folder
                                    (length msgs)
                                    (if (= (length msgs) 1) "" "s")
                                    (if (string-empty-p emacs-os-mail--query) ""
                                      (format "  ·  Filter: %s" emacs-os-mail--query)))
                            'face 'emacs-os-muted-face)
                "\n\n  ")
        ;; Folder pills
        (dolist (fld '("Inbox" "Starred" "Drafts" "Sent" "Archive" "Trash"))
          (let ((f fld))
            (emacs-os-ui-insert-pill f nil (lambda () (setq emacs-os-mail--folder f) (emacs-os-mail-open))
                                     (equal f emacs-os-mail--folder))
            (insert " ")))
        (insert "\n\n  ")
        ;; Primary actions
        (emacs-os-ui-insert-pill "Compose" 'mail #'emacs-os-mail-compose-interactive t "n")
        (insert " ")
        (emacs-os-ui-insert-pill "Search" 'search #'emacs-os-mail-search-interactive nil "/")
        (insert " ")
        (emacs-os-ui-insert-pill "IMAP/SMTP Account" 'settings #'emacs-os-mail-account-setup)
        (insert " ")
        (emacs-os-ui-insert-pill "Sync IMAP" nil #'emacs-os-mail-sync-interactive)
        (insert " ")
        (emacs-os-ui-insert-pill "Sync MS / Google" 'cloud (lambda () (call-interactively #'emacs-os-cloud-sync-all)))
        (insert "\n\n")

        ;; Message list
        (insert "  " (propertize "Messages\n" 'face 'emacs-os-subtitle-face))
        (if (null msgs)
            (insert "  " (propertize "(No messages in this folder)\n\n" 'face 'emacs-os-muted-face))
          (dolist (m msgs)
            (let* ((mid (alist-get 'id m))
                   (is-sel (equal mid emacs-os-mail--selected-id))
                   (unread (alist-get 'unread m))
                   (starred (alist-get 'starred m))
                   (atts (alist-get 'attachments m))
                   (from (truncate-string-to-width (or (alist-get 'from m) "") 26 nil nil "…"))
                   (subj (truncate-string-to-width (or (alist-get 'subject m) "(No subject)") 42 nil nil "…"))
                   (dt (truncate-string-to-width (or (alist-get 'received_at m) "") 10)))
              (insert "  ")
              (insert-text-button
               (concat (if unread (propertize "● " 'face 'emacs-os-accent-face) "  ")
                       (if starred (propertize "★ " 'face 'emacs-os-amber-face) "  ")
                       from
                       (propertize " " 'display '(space :align-to 34))
                       subj
                       (propertize " " 'display '(space :align-to 74))
                       (if (> (length atts) 0)
                           (emacs-os-svg-icon-string 'paperclip (if is-sel (emacs-os-color 'amber-fg) (emacs-os-color 'muted)) 13 "@")
                         " ")
                       "  "
                       dt
                       " ")
               'face (cond (is-sel 'emacs-os-active-row-face)
                           (unread '(:weight semi-bold))
                           (t 'emacs-os-muted-face))
               'follow-link t
               'action (lambda (_)
                         (setq emacs-os-mail--selected-id mid)
                         (emacs-os-rpc-safe "mail.set_flags" `((id . ,mid) (unread . :false)))
                         (emacs-os-mail-open)))
              (insert "\n"))))
        (insert "\n")

        ;; Selected message reader panel
        (when sel
          (let ((mid (alist-get 'id sel))
                (from (alist-get 'from sel))
                (to (string-join (append (alist-get 'to sel) nil) ", "))
                (subj (alist-get 'subject sel))
                (body (alist-get 'body sel))
                (atts (alist-get 'attachments sel))
                (starred (alist-get 'starred sel)))
            (insert "  " (propertize (make-string 86 ?─) 'face 'emacs-os-card-border-face) "\n\n")
            (insert "  " (propertize (or subj "(No subject)") 'face '(:weight semi-bold :height 1.25)) "\n")
            (insert "  " (propertize (format "From: %s\n" from) 'face 'emacs-os-muted-face))
            (insert "  " (propertize (format "To:   %s\n" to) 'face 'emacs-os-muted-face))
            (when (> (length atts) 0)
              (insert "\n  ")
              (dolist (att (append atts nil))
                (let ((aname (alist-get 'name att))
                      (asz (or (alist-get 'size_bytes att) 0)))
                  (emacs-os-ui-insert-pill
                   (format "%s (%d B)" aname asz) 'paperclip
                   (lambda ()
                     (let ((dst (read-string "Save attachment to workspace path: " aname)))
                       (emacs-os-rpc "mail.save_attachment" `((id . ,mid) (attachment . ,aname) (dest_rel . ,dst)))
                       (emacs-os-notify "Mail" "Attachment saved" dst 'success))))
                  (insert " ")))
              (insert "\n"))
            (insert "\n  " (replace-regexp-in-string "\n" "\n  " (or body "")) "\n\n")
            ;; Message actions (DNR keycap bar)
            (emacs-os-ui-insert-keycap-bar
             `(("F4" "Reply" ,(lambda () (emacs-os-mail-compose-interactive (list from) (concat "Re: " subj) (format "\n\n> %s" (replace-regexp-in-string "\n" "\n> " (or body ""))))))
               ("F2" "Forward" ,(lambda () (emacs-os-mail-compose-interactive nil (concat "Fwd: " subj) (format "\n\n--- Forwarded ---\n%s" (or body "")))))
               ("s" ,(if starred "Unstar" "Star") ,(lambda () (emacs-os-rpc "mail.set_flags" `((id . ,mid) (starred . ,(if starred :false t)))) (emacs-os-mail-open)))
               ("F6" "Archive" ,(lambda () (emacs-os-rpc "mail.move" `((id . ,mid) (folder . "Archive"))) (emacs-os-mail-open)))
               ("F8" "Trash" ,(lambda () (emacs-os-rpc "mail.delete" `((id . ,mid))) (setq emacs-os-mail--selected-id nil) (emacs-os-mail-open)))))))
        (goto-char (point-min))))
    (switch-to-buffer buf)
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))

(defun emacs-os-mail-compose-interactive (&optional init-to init-subj init-body)
  "Stage a new mail draft (with optional attachments; never auto-sent)."
  (interactive)
  (let* ((to-raw (read-string "To (comma-separated): " (if init-to (string-join init-to ", ") "")))
         (subj (read-string "Subject: " (or init-subj "")))
         (body (read-string "Body: " (or init-body "")))
         (att-raw (read-string "Attach workspace file(s) (comma-separated, optional): "))
         (to-vec (vconcat (mapcar #'string-trim (split-string to-raw "," t))))
         (att-vec (vconcat (mapcar #'string-trim (split-string att-raw "," t)))))
    (emacs-os-rpc "mail.draft.create"
                  `((to . ,to-vec) (subject . ,subj) (body . ,body) (attach_files . ,att-vec)))
    (emacs-os-notify "Mail" "Draft saved" subj 'success)
    (setq emacs-os-mail--folder "Drafts")
    (emacs-os-mail-open)))

(defun emacs-os-mail-search-interactive ()
  "Search messages using DNR/IMAP grammar (`from:`, `subject:`, `is:unread`, `is:starred`, `has:attachment`, `date:7d`)."
  (interactive)
  (setq emacs-os-mail--query (read-string "Mail search (empty clears): " emacs-os-mail--query))
  (setq emacs-os-mail--folder "All")
  (emacs-os-mail-open))

(defun emacs-os-mail-account-setup ()
  "Configure a real TLS IMAP/SMTP account (passwords are never saved in plaintext)."
  (interactive)
  (let* ((email (read-string "Email address: "))
         (imap (read-string "IMAP host (TLS 993): " "imap.example.org"))
         (smtp (read-string "SMTP host (TLS 465): " "smtp.example.org"))
         (user (read-string "Username: " email)))
    (emacs-os-rpc "mail.accounts.save"
                  `((account . ((id . ,email) (label . ,email) (email . ,email)
                                (imap_host . ,imap) (imap_port . 993)
                                (smtp_host . ,smtp) (smtp_port . 465)
                                (username . ,user) (keyring_key . ,(concat "emacs-os:" email))))))
    (emacs-os-notify "Mail" "Account configured" email 'success)))

(defun emacs-os-mail-sync-interactive ()
  "Sync configured IMAP account over TLS (prompts securely for password)."
  (interactive)
  (let ((accs (emacs-os-rpc-safe "mail.accounts.list")))
    (if (null accs)
        (progn (message "No IMAP account configured yet.") (emacs-os-mail-account-setup))
      (let* ((email (completing-read "Sync account: " (mapcar (lambda (a) (alist-get 'email a)) accs) nil t))
             (pw (read-passwd (format "IMAP password for %s: " email)))
             (res (emacs-os-rpc "mail.sync_imap" `((account_id . ,email) (password . ,pw) (limit . 25)))))
        (emacs-os-notify "Mail" "IMAP Synced" (format "Imported %s message(s)." (alist-get 'imported res)) 'success)
        (emacs-os-mail-open "Inbox")))))

(defun emacs-os-calendar-open ()
  "Open Calendar with ISO week numbers cleanly in the main workspace (no stuck bottom split)."
  (interactive)
  (setq calendar-week-start-day 1
        calendar-intermonth-text
        '(propertize
          (format "%2d"
                  (car (calendar-iso-from-absolute
                        (calendar-absolute-from-gregorian (list month day year)))))
          'font-lock-face 'emacs-os-accent-face))
  (let ((display-buffer-alist
         '(("\\*Calendar\\*" (display-buffer-same-window)))))
    (calendar))
  (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh)))

(defun emacs-os-terminal-open ()
  "Open an interactive terminal shell inside Emacs OS."
  (interactive)
  (if (eq system-type 'windows-nt)
      (let ((explicit-shell-file-name
             (or (executable-find "pwsh")
                 (executable-find "powershell")
                 (executable-find "cmd"))))
        (shell "*Emacs OS Terminal*"))
    (let ((sh (or (getenv "SHELL") (executable-find "zsh") (executable-find "bash") "/bin/sh")))
      (ansi-term sh "Emacs OS Terminal"))))

(defun emacs-os-clipboard-capture ()
  "Push latest kill-ring item into workspace Smart Clipboard history."
  (when (and kill-ring (emacs-os-daemon-ready-p))
    (let ((txt (substring-no-properties (car kill-ring))))
      (when (and (> (length txt) 0) (< (length txt) 32768))
        (emacs-os-rpc-safe "clipboard.push" `((text . ,txt)))))))

(defun emacs-os-clipboard-open ()
  "Open Smart Clipboard History (25 entries, pin/delete/paste)."
  (interactive)
  (emacs-os-clipboard-capture)
  (let ((entries (emacs-os-rpc-safe "clipboard.list"))
        (buf (get-buffer-create "*Emacs OS Clipboard*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize "\n  Smart Clipboard History (in-memory, wiped on sign-out)\n\n  "
                            'face 'emacs-os-title-face))
        (insert-text-button " Clear All " 'face 'emacs-os-danger-face
                            'action (lambda (_) (emacs-os-rpc "clipboard.clear") (emacs-os-clipboard-open)))
        (insert "\n\n")
        (if (null entries)
            (insert (propertize "  Clipboard history is empty.\n" 'face 'emacs-os-muted-face))
          (dolist (e entries)
            (let* ((cid (alist-get 'id e))
                   (txt (alist-get 'text e))
                   (pinned (alist-get 'pinned e))
                   (preview (truncate-string-to-width
                             (replace-regexp-in-string "[\r\n]+" " " txt) 56 nil nil "...")))
              (insert (propertize (if pinned "  [PIN] " "  [   ] ") 'face 'emacs-os-warning-face))
              (insert (format "%-58s  " preview))
              (insert-text-button "[Copy]" 'face 'emacs-os-button-face
                                  'action (lambda (_) (kill-new txt) (message "Copied to clipboard.")))
              (insert " ")
              (insert-text-button "[Pin]" 'face 'emacs-os-button-face
                                  'action (lambda (_) (emacs-os-rpc "clipboard.pin" `((id . ,cid))) (emacs-os-clipboard-open)))
              (insert " ")
              (insert-text-button "[Del]" 'face 'emacs-os-danger-face
                                  'action (lambda (_) (emacs-os-rpc "clipboard.delete" `((id . ,cid))) (emacs-os-clipboard-open)))
              (insert "\n"))))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(defun emacs-os-taskman-open ()
  "Open Workspace Task Manager (workspace-scoped processes and metrics)."
  (interactive)
  (let ((metrics (emacs-os-rpc-safe "system.metrics"))
        (running (emacs-os-rpc-safe "apps.running"))
        (buf (get-buffer-create "*Emacs OS Task Manager*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize "\n  Workspace Task Manager\n\n" 'face 'emacs-os-title-face))
        (when metrics
          (insert (format "  Emacs PID: %d   Daemon PID: %s   Uptime: %ss   Enclave Size: %.1f KB\n\n"
                          (emacs-pid)
                          (alist-get 'daemon_pid metrics)
                          (alist-get 'uptime_seconds metrics)
                          (/ (float (or (alist-get 'workspace_bytes metrics) 0)) 1024.0))))
        (insert (propertize "  Managed Portable Apps:\n" 'face 'emacs-os-subtitle-face))
        (if (null running)
            (insert (propertize "   (No external managed apps running)\n" 'face 'emacs-os-muted-face))
          (dolist (p running)
            (let ((aid (alist-get 'app_id p)))
              (insert (format "   • %-20s PID=%s alive=%s  " aid (alist-get 'pid p) (alist-get 'alive p)))
              (insert-text-button "[End Task]" 'face 'emacs-os-danger-face
                                  'action (lambda (_) (emacs-os-rpc "apps.stop" `((app_id . ,aid))) (emacs-os-taskman-open)))
              (insert "\n"))))
        (insert (propertize "\n  Open Workspace Buffers:\n" 'face 'emacs-os-subtitle-face))
        (dolist (b (cl-remove-if (lambda (x) (string-prefix-p " " (buffer-name x))) (buffer-list)))
          (insert (format "   • %-34s %8d chars\n" (buffer-name b) (buffer-size b))))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(defun emacs-os-store-open ()
  "Open the Portable FLOSS App Store (SHA-256 verified downloads)."
  (interactive)
  (let ((catalog (emacs-os-rpc-safe "apps.catalog"))
        (buf (get-buffer-create "*Emacs OS App Store*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize "\n  Portable App Store (SHA-256 Verified FLOSS Catalog)\n\n" 'face 'emacs-os-title-face))
        (dolist (a catalog)
          (insert (propertize (format "  ▸ %s (%s)  -  %s\n"
                                      (alist-get 'name a) (alist-get 'version a) (alist-get 'category a))
                              'face 'emacs-os-card-header-face))
          (insert (propertize (format "    %s | License: %s | %s\n\n"
                                      (alist-get 'description a) (alist-get 'license a) (alist-get 'homepage a))
                              'face 'emacs-os-muted-face)))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(defun emacs-os-diagnostics-open ()
  "Open the redacted Event & Diagnostics Viewer."
  (interactive)
  (let ((logs (emacs-os-rpc-safe "system.diagnostics.list"))
        (buf (get-buffer-create "*Emacs OS Diagnostics*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize "\n  Event & Diagnostics Viewer (Redacted)\n\n" 'face 'emacs-os-title-face))
        (dolist (l logs)
          (insert (format "  [%s] %-6s %-10s %s\n"
                          (alist-get 'timestamp l)
                          (upcase (or (alist-get 'level l) "INFO"))
                          (alist-get 'source l)
                          (alist-get 'message l))))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(defun emacs-os-session-lock ()
  "Lock the active user workspace."
  (interactive)
  (emacs-os-rpc-safe "session.lock")
  (let ((buf (get-buffer-create "*Emacs OS Lock Screen*")))
    (delete-other-windows)
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize "\n\n   Workspace Locked\n\n   " 'face 'emacs-os-title-face))
        (insert-text-button " Unlock Workspace " 'face 'emacs-os-button-face
                            'action (lambda (_)
                                      (let ((acct (read-string "Confirm account (e.g. local@workspace): ")))
                                        (emacs-os-rpc "session.unlock" `((account . ,acct)))
                                        (emacs-os-dashboard-open))))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(defun emacs-os-session-signout ()
  "Sign out of the active user session (ephemeral sessions are wiped)."
  (interactive)
  (when (yes-or-no-p "Sign out of current workspace session? ")
    (let ((res (emacs-os-rpc-safe "session.signout")))
      (emacs-os-notify "Session" "Signed out"
                       (if (alist-get 'wiped res) "Ephemeral session wiped cleanly." "Remembered profile preserved.")
                       'info))))

(defun emacs-os-settings-open ()
  "Open Settings, Personalization, Policy, and Updates."
  (interactive)
  (let ((pol (emacs-os-rpc-safe "system.policy.get"))
        (buf (get-buffer-create "*Emacs OS Settings*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize "\n  Emacs OS Settings\n\n" 'face 'emacs-os-title-face))
        (insert (format "  Theme: %s   Night Light: %s   Keybinding Profile: %s\n\n  "
                        emacs-os-current-theme
                        (if emacs-os-night-light-enabled "ON" "OFF")
                        (if (boundp 'emacs-os-keymap-profile) emacs-os-keymap-profile 'cua)))
        (insert-text-button " Cycle Theme " 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-cycle-theme) (emacs-os-settings-open)))
        (insert "  ")
        (insert-text-button " Microsoft / Google Accounts " 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-accounts-open)))
        (insert "  ")
        (insert-text-button " Toggle Night Light " 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-toggle-night-light) (emacs-os-settings-open)))
        (insert "  ")
        (insert-text-button " Keybinding Profile " 'face 'emacs-os-button-face
                            'action (lambda (_) (call-interactively #'emacs-os-select-keymap-profile) (emacs-os-settings-open)))
        (insert "  ")
        (insert-text-button " Check Updates " 'face 'emacs-os-button-face
                            'action (lambda (_)
                                      (let ((u (emacs-os-rpc-safe "system.update.check")))
                                        (emacs-os-notify "Updates" "Release Check"
                                                         (if u (format "Current %s, Latest %s"
                                                                       (alist-get 'current_version u)
                                                                       (alist-get 'latest_version u))
                                                           "Offline or no release published yet.")
                                                         'info))))
        (insert "\n\n")
        (insert (propertize "  Active Workspace Policy (policy.json):\n" 'face 'emacs-os-subtitle-face))
        (dolist (kv pol)
          (insert (format "   • %-24s : %s\n" (car kv) (cdr kv))))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(provide 'emacs-os-apps)
;;; emacs-os-apps.el ends here
