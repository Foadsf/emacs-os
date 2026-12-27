;;; emacs-os-assistant.el --- Natural-Language Assistant Drawer -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Side-pane NL Assistant supporting deterministic local intents, optional
;; local/OpenAI-compatible LLM endpoints, and mandatory Preview & Confirm
;; cards before executing any mutating action.

;;; Code:

(require 'emacs-os-theme)
(require 'emacs-os-client)
(require 'emacs-os-notifications)

(defun emacs-os-assistant-open ()
  "Open the Natural-Language Assistant side drawer and prompt for a query."
  (interactive)
  (let ((buf (get-buffer-create "*Emacs OS Assistant*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'special-mode)
        (let ((inhibit-read-only t))
          (special-mode)
          (erase-buffer)
          (insert (propertize "\n  Emacs OS Assistant\n" 'face 'emacs-os-title-face))
          (insert (propertize "  All write actions preview and wait for confirmation.\n\n  "
                              'face 'emacs-os-muted-face))
          (insert-text-button " Ask Assistant " 'face 'emacs-os-button-face
                              'action (lambda (_) (call-interactively #'emacs-os-assistant-ask)))
          (insert "\n\n"))))
    (display-buffer-in-side-window buf '((side . right) (window-width . 48)))
    (select-window (get-buffer-window buf))
    (call-interactively #'emacs-os-assistant-ask)))

(defun emacs-os-assistant-ask (prompt)
  "Send PROMPT to the assistant engine and render reply/confirmation card."
  (interactive "sAsk Emacs OS Assistant: ")
  (when (not (string-empty-p (string-trim prompt)))
    (let* ((resp (emacs-os-rpc-safe "assistant.query" `((query . ,prompt))))
           (reply (or (alist-get 'reply resp) "Assistant daemon unavailable."))
           (action (alist-get 'action resp))
           (pending (alist-get 'pending_confirmation resp))
           (buf (get-buffer-create "*Emacs OS Assistant*")))
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (goto-char (point-max))
          (insert (propertize (format "  You: %s\n" prompt) 'face 'emacs-os-accent-face))
          (insert (format "  OS:  %s\n" reply))
          (when pending
            (let ((cid (alist-get 'confirm_id pending))
                  (summary (alist-get 'summary pending)))
              (insert (propertize (format "  [PREVIEW] %s\n  " summary) 'face 'emacs-os-warning-face))
              (insert-text-button " Confirm & Execute " 'face 'emacs-os-success-face
                                  'action (lambda (_)
                                            (let ((res (emacs-os-rpc "assistant.confirm" `((confirm_id . ,cid)))))
                                              (emacs-os-notify "Assistant" "Action executed" summary 'success)
                                              (when (equal (alist-get 'kind res) "draft_mail")
                                                (emacs-os-mail-open (alist-get 'subject res)))
                                              (when (equal (alist-get 'kind res) "create_task")
                                                (emacs-os-tasks-render)))))
              (insert "\n")))
          (insert "\n")))
      ;; Execute safe non-mutating UI navigation actions immediately.
      (when action
        (pcase (alist-get 'type action)
          ("switch_workspace" (emacs-os-switch-workspace (alist-get 'index action)))
          ("toggle_night_light" (emacs-os-toggle-night-light))
          ("cycle_theme" (emacs-os-cycle-theme))
          ("search" (emacs-os-search-files (alist-get 'query action)))
          ("open_app"
           (pcase (downcase (or (alist-get 'app action) ""))
             ((or "files" "explorer" "finder") (emacs-os-files-open))
             ((or "tasks" "kanban" "board") (emacs-os-tasks-open))
             ((or "mail" "email") (emacs-os-mail-open))
             ((or "calendar" "agenda") (emacs-os-calendar-open))
             ((or "browser" "web") (emacs-os-browser-open))
             ((or "terminal" "shell") (emacs-os-terminal-open))
             ((or "calc" "calculator") (emacs-os-calc-open))
             ((or "clipboard") (emacs-os-clipboard-open))
             ((or "store" "apps") (emacs-os-store-open))
             ((or "settings") (emacs-os-settings-open))
             ((or "home" "dashboard") (emacs-os-dashboard-open))
             (_ nil))))))))

(provide 'emacs-os-assistant)
;;; emacs-os-assistant.el ends here
