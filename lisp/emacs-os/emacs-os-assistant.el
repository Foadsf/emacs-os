;;; emacs-os-assistant.el --- Assistant -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Understands a few kinds of requests by itself; others go to a language
;; model, if EMACS_OS_LLM_URL names one.  It changes nothing before the user
;; has confirmed it.

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-notifications)
(require 'emacs-os-palette)

(declare-function emacs-os-mail-compose "emacs-os-mail")
(declare-function emacs-os-open-enclave-file "emacs-os-media")

(defconst emacs-os-assistant-buffer "*Emacs OS Assistant*")

(defvar emacs-os-assistant--talk nil
  "What was said, newest first: (WHO TEXT PENDING).")

(defvar emacs-os-assistant-map
  (let ((map (make-sparse-keymap)))
    (define-key map "n" #'emacs-os-assistant-ask)
    (define-key map "a" #'emacs-os-assistant-ask)
    map)
  "Keys of the assistant.")

(defun emacs-os-assistant-open ()
  "Show the assistant and ask what to do."
  (interactive)
  (emacs-os-ui-drawer emacs-os-assistant-buffer #'emacs-os-assistant--render :width 52 :keymap emacs-os-assistant-map)
  (call-interactively #'emacs-os-assistant-ask))

(defun emacs-os-assistant--render ()
  "Fill the assistant."
  (emacs-os-ui-insert-header 'assistant "Assistant" "It asks before it changes anything")
  (emacs-os-ui-insert-pills
   (emacs-os-ui-pill "Ask" 'assistant #'emacs-os-assistant-ask :primary t :key "a")
   (and emacs-os-assistant--talk
        (emacs-os-ui-pill "Clear" nil (lambda () (setq emacs-os-assistant--talk nil) (emacs-os-ui-refresh))))
   (emacs-os-ui-pill "Close" nil #'emacs-os-ui-back :key "q"))
  (insert "\n")
  (if (null emacs-os-assistant--talk)
      (dolist (example '("add task Call the harbour office" "find report" "open calendar" "100 km/h to m/s" "draft mail Minutes of the meeting"))
        (emacs-os-ui-insert-row `((,example :flex 1 :icon (assistant muted "·")))
                                :id example :action (lambda () (emacs-os-assistant-ask example))))
    (dolist (entry emacs-os-assistant--talk)
      (pcase-let ((`(,who ,text ,pending) entry))
        (insert (propertize (if (eq who 'user) "You" "Assistant") 'face (if (eq who 'user) 'emacs-os-accent-face 'emacs-os-amber-face)) "\n")
        (emacs-os-ui-insert-prose text)
        (when pending
          (insert "\n")
          (emacs-os-ui-insert-pills
           (emacs-os-ui-pill "Yes" 'check (lambda () (emacs-os-assistant--confirm entry)) :primary t)
           (emacs-os-ui-pill "No" nil (lambda () (setf (nth 2 entry) nil) (emacs-os-ui-render emacs-os-assistant-buffer)))))
        (insert "\n")))))

(defun emacs-os-assistant--say (who text &optional pending)
  "Add TEXT by WHO, with the action PENDING for confirmation."
  (push (list who text pending) emacs-os-assistant--talk)
  (when (get-buffer-window emacs-os-assistant-buffer) (emacs-os-ui-render emacs-os-assistant-buffer)))

(defun emacs-os-assistant--confirm (entry)
  "Do what is pending in ENTRY."
  (let* ((pending (nth 2 entry)) (subject (alist-get 'subject (alist-get 'payload pending))))
    (setf (nth 2 entry) nil)
    (let ((result (emacs-os-rpc "assistant.confirm" `((confirm_id . ,(alist-get 'confirm_id pending))))))
      (pcase (alist-get 'kind result)
        ("draft_mail" (emacs-os-ui-render emacs-os-assistant-buffer)
                      (emacs-os-mail-compose :subject (or subject "")))
        ("create_task" (emacs-os-assistant--say 'assistant "Done. The task is in the Inbox of Tasks.")
                       (when (get-buffer-window "*Emacs OS Tasks*") (emacs-os-ui-render "*Emacs OS Tasks*")))
        (_ (emacs-os-assistant--say 'assistant "Done."))))))

(defun emacs-os-assistant-ask (query)
  "Ask the assistant QUERY."
  (interactive "sAsk: ")
  (unless (string-blank-p query)
    (emacs-os-assistant--say 'user query)
    (emacs-os-ui-async
     "Assistant" "assistant.query" `((query . ,query))
     (lambda (answer)
       (let ((action (alist-get 'action answer)))
         (emacs-os-assistant--say 'assistant (or (emacs-os-assistant--act action) (alist-get 'reply answer) "")
                                  (alist-get 'pending_confirmation answer))))
     (lambda (text) (emacs-os-assistant--say 'assistant text)))))

(defconst emacs-os-assistant--names
  '(("explorer" . "Files") ("finder" . "Files") ("documents" . "Files") ("kanban" . "Tasks") ("board" . "Tasks") ("todo" . "Tasks")
    ("email" . "Mail") ("inbox" . "Mail") ("agenda" . "Calendar") ("browser" . "Web") ("internet" . "Web") ("shell" . "Terminal")
    ("calc" . "Calculator") ("clipboard" . "Clipboard history") ("store" . "App Catalog") ("apps" . "App Catalog")
    ("dashboard" . "Home") ("photos" . "Pictures") ("images" . "Pictures") ("office" . "Office documents")
    ("excel" . "Office documents") ("word" . "Office documents") ("onedrive" . "Cloud Drive") ("shortcuts" . "Keyboard shortcuts"))
  "Other names of apps.")

(defun emacs-os-assistant--act (action)
  "Do ACTION, which only shows something.  Return an answer if it failed."
  (pcase (alist-get 'type action)
    ("switch_workspace" (emacs-os-switch-workspace (alist-get 'index action)) nil)
    ("toggle_night_light" (emacs-os-toggle-night-light) nil)
    ("cycle_theme" (emacs-os-cycle-theme) nil)
    ("search"
     (let ((hits (emacs-os-rpc "search.query" `((query . ,(alist-get 'query action)) (limit . 20)))))
       (if (null hits) (format "No file contains “%s”." (alist-get 'query action))
         (run-at-time 0 nil #'emacs-os-search-files (alist-get 'query action))
         nil)))
    ("open_app"
     (let* ((name (string-remove-prefix "the " (downcase (or (alist-get 'app action) ""))))
            (name (or (cdr (assoc name emacs-os-assistant--names)) name))
            (command (cdr (assoc-string name emacs-os-palette-commands t))))
       (if (null command) (format "There is no app called “%s”." name)
         (run-at-time 0 nil (lambda ()
                              (select-window (emacs-os-ui-main-window))
                              (emacs-os-ui-run command)))
         nil)))))

(provide 'emacs-os-assistant)
;;; emacs-os-assistant.el ends here
