;;; emacs-os-apps.el --- Built-in productivity & digital-life apps -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'calendar)
(require 'eww)
(require 'emacs-os-theme)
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

(defun emacs-os-mail-open (&optional draft-subject)
  "Open Mail Hub / Draft Composer (never auto-sends)."
  (interactive)
  (let ((buf (get-buffer-create "*Emacs OS Mail*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert (propertize "\n  Mail & Messaging Hub\n\n  " 'face 'emacs-os-title-face))
        (insert-text-button " Compose Draft " 'face 'emacs-os-button-face
                            'action (lambda (_)
                                      (compose-mail nil (or draft-subject ""))))
        (insert "  ")
        (insert-text-button " Open Webmail " 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-open-url "https://outlook.live.com/mail/")))
        (insert "\n\n")
        (insert (propertize "  Supports standard IMAP/SMTP/JMAP, OAuth2 webmail, and safe local drafts.\n"
                            'face 'emacs-os-muted-face))
        (when draft-subject
          (insert (propertize (format "\n  Staged draft ready: %s\n" draft-subject)
                              'face 'emacs-os-success-face)))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(defun emacs-os-calendar-open ()
  "Open Calendar with ISO week numbers."
  (interactive)
  (setq calendar-week-start-day 1
        calendar-intermonth-text
        '(propertize
          (format "%2d"
                  (car (calendar-iso-from-absolute
                        (calendar-absolute-from-gregorian (list month day year)))))
          'font-lock-face 'emacs-os-accent-face))
  (calendar))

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
          (insert (propertize (format "  ▸ %s (%s)  —  %s\n"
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
