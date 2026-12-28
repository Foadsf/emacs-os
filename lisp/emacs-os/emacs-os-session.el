;;; emacs-os-session.el --- Locking and signing out -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'password-cache)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-notifications)
(require 'emacs-os-files)

(declare-function emacs-os-dashboard-open "emacs-os-dashboard")
(declare-function emacs-os-sidebar-open "emacs-os-sidebar")
(declare-function emacs-os-sidebar-sync-width "emacs-os-sidebar")

(defconst emacs-os-lock-buffer "*Emacs OS Lock*")

(defvar emacs-os-lock--windows nil "Windows to return to after unlocking.")
(defvar emacs-os-idle-lock-timer nil "Timer that locks when nobody is there.")

(defun emacs-os-session--active ()
  "Return the active session."
  (alist-get 'active (emacs-os-rpc "session.status")))

(defvar emacs-os-lock-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'emacs-os-session-unlock)
    ;; Nothing else works here: every other key asks for the PIN, too.
    (define-key map [t] #'emacs-os-session-unlock)
    (define-key map (kbd "<mouse-1>") #'emacs-os-lock-click)
    (dolist (event '("<down-mouse-1>" "<mouse-movement>" "<switch-frame>" "<focus-in>" "<focus-out>"
                     "<wheel-up>" "<wheel-down>" "<mouse-3>" "<down-mouse-3>"))
      (define-key map (kbd event) #'ignore))
    (define-key map (kbd "C-q") #'save-buffers-kill-terminal)
    (define-key map (kbd "M-<f4>") #'save-buffers-kill-terminal)
    map)
  "The only keys that work while the workspace is locked.")

(define-minor-mode emacs-os-lock-mode
  "Keep everything but the lock screen out of reach."
  :keymap emacs-os-lock-map)

(defun emacs-os-session-lock ()
  "Lock the workspace."
  (interactive)
  (save-some-buffers t (lambda () (and buffer-file-name (buffer-modified-p))))
  (emacs-os-rpc "session.lock")
  (password-reset)
  (emacs-os-lock-show))

(defun emacs-os-lock-show ()
  "Cover the frame with the lock screen."
  (unless (get-buffer-window emacs-os-lock-buffer)
    (setq emacs-os-lock--windows (current-window-configuration))
    (let ((ignore-window-parameters t))
      (delete-other-windows (emacs-os-ui-main-window)))
    (when (fboundp 'tab-bar-mode) (tab-bar-mode -1))
    (switch-to-buffer (emacs-os-ui--setup-view emacs-os-lock-buffer #'emacs-os-lock--render nil))
    (setq emacs-os-view-max-width 60
          mode-line-format nil)
    (set-window-dedicated-p nil t)
    (emacs-os-lock-mode 1)
    (setq emulation-mode-map-alists
          (cons `((emacs-os-lock-mode . ,emacs-os-lock-map)) emulation-mode-map-alists)))
  (emacs-os-ui-render emacs-os-lock-buffer))

(defun emacs-os-lock--render ()
  "Fill the lock screen."
  (let* ((status (emacs-os-rpc "session.status")) (active (alist-get 'active status)))
    (insert (make-string (max 1 (/ (window-body-height) (if (display-graphic-p) 5 4))) ?\n))
    (insert (emacs-os-svg-icon-string 'lock (emacs-os-color 'amber) 44 "") "\n\n"
            (propertize (format-time-string "%H:%M") 'face '(:height 2.4 :weight light)) "\n"
            (propertize (format-time-string "%A, %d %B") 'face 'emacs-os-muted-face) "\n\n"
            (propertize (or (alist-get 'display_name active) "") 'face 'emacs-os-title-face) "\n"
            (propertize "This workspace is locked." 'face 'emacs-os-muted-face) "\n\n")
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill (if (alist-get 'has_pin status) "Enter PIN" "Unlock") 'lock #'emacs-os-session-unlock
                       :primary t :key "Enter"))
    (unless (alist-get 'has_pin status)
      (insert "\n")
      (emacs-os-ui-insert-note
       "No PIN is set, so anyone at this computer can unlock it. You can set a PIN in Settings."))))

(defun emacs-os-lock-click (event)
  "Unlock when EVENT is a click on the button."
  (interactive "e")
  (let ((pos (posn-point (event-start event))))
    (when (and pos (button-at pos)) (emacs-os-session-unlock))))

(defun emacs-os-session-unlock ()
  "Unlock the workspace, with the PIN if there is one."
  (interactive)
  (let* ((status (emacs-os-rpc "session.status"))
         (pin (if (alist-get 'has_pin status) (read-passwd "PIN: ") "")))
    (condition-case err
        (progn
          (emacs-os-rpc "session.unlock"
                        `((account . ,(or (alist-get 'account (alist-get 'active status)) "")) (pin . ,pin)))
          (emacs-os-lock--leave))
      (emacs-os-rpc-error (message "%s." (emacs-os-error-text err))))))

(defun emacs-os-lock--leave ()
  "Put the lock screen away."
  (when (get-buffer emacs-os-lock-buffer)
    (with-current-buffer emacs-os-lock-buffer (emacs-os-lock-mode -1))
    (setq emulation-mode-map-alists
          (seq-remove (lambda (e) (and (consp e) (assq 'emacs-os-lock-mode e))) emulation-mode-map-alists))
    (tab-bar-mode 1)
    (set-window-dedicated-p nil nil)
    (if emacs-os-lock--windows
        (set-window-configuration emacs-os-lock--windows)
      (emacs-os-dashboard-open))
    (setq emacs-os-lock--windows nil)
    (kill-buffer emacs-os-lock-buffer)
    (emacs-os-sidebar-sync-width)
    (emacs-os-ui-refresh-all)))

(defun emacs-os-session-set-pin ()
  "Set, change or remove the PIN."
  (interactive)
  (let* ((has (alist-get 'has_pin (emacs-os-rpc "session.status")))
         (current (if has (read-passwd "Current PIN: ") ""))
         (new (read-passwd (if has "New PIN (empty to remove it): " "New PIN (at least 4 characters): "))))
    (unless (or (string-empty-p new) (equal new (read-passwd "The same again: ")))
      (user-error "The two were not the same"))
    (if (and (string-empty-p new) (not has))
        (message "No PIN was set.")
      (emacs-os-rpc "session.set_pin" `((current . ,current) (new . ,new)))
      (message (if (string-empty-p new) "The PIN is removed." "The PIN is set."))
      (when (derived-mode-p 'emacs-os-view-mode) (emacs-os-ui-refresh)))))

(defun emacs-os-session--forget-buffers ()
  "Close the files and views of the session that ends."
  (dolist (b (buffer-list))
    (when (or (buffer-file-name b) (buffer-local-value 'emacs-os-view-render-function b)
              (eq (buffer-local-value 'major-mode b) 'emacs-os-mail-compose-mode))
      (unless (string-match-p "Rail" (buffer-name b))
        (with-current-buffer b (set-buffer-modified-p nil))
        (kill-buffer b)))))

(defun emacs-os-session--switched ()
  "Show the workspace that is active now."
  (emacs-os-session--forget-buffers)
  (password-reset)
  (let ((status (emacs-os-rpc "session.status")))
    (cd (alist-get 'workspace_root (alist-get 'active status)))
    (setq-default default-directory default-directory)
    (if (alist-get 'locked (alist-get 'active status))
        (progn (setq emacs-os-lock--windows nil) (emacs-os-lock-show))
      (emacs-os-dashboard-open))))

(defun emacs-os-session-signout ()
  "Sign out of the active workspace."
  (interactive)
  (let* ((active (emacs-os-session--active)) (name (alist-get 'account active)))
    (when (yes-or-no-p
           (if (alist-get 'remember active)
               (format "Sign out of %s? Its files stay on this computer. " name)
             (format "Sign out of %s? ALL its files, mail and notes are deleted, because it is a temporary workspace. " name)))
      (save-some-buffers t (lambda () (and buffer-file-name (buffer-modified-p))))
      (let ((wiped (alist-get 'wiped (emacs-os-rpc "session.signout"))))
        (emacs-os-session--switched)
        (emacs-os-notify "Session" "Signed out"
                         (format (if wiped "The workspace %s was deleted." "The files of %s were kept.") name) 'info)))))

(defun emacs-os-session-signin-interactive ()
  "Open another local workspace, or create one."
  (interactive)
  (let* ((sessions (alist-get 'sessions (emacs-os-rpc "session.status")))
         (choice (emacs-os-ui-choose
                  "Workspace: "
                  (append (mapcar (lambda (s) (cons (format "%s (%s)" (alist-get 'display_name s) (alist-get 'account s)) s))
                                  sessions)
                          '(("New workspace..." . new))))))
    (if (consp choice)
        (emacs-os-rpc "session.switch" `((slot . ,(alist-get 'slot choice))))
      (let* ((name (or (emacs-os-ui-read "Name of the workspace: ") (user-error "No name given")))
             (keep (yes-or-no-p "Keep it after signing out? (No: everything in it is deleted then) ")))
        (emacs-os-rpc "session.signin" `((account . ,name) (display_name . ,name) (remember . ,(if keep t :false))))))
    (emacs-os-session--switched)))

(defun emacs-os-session-apply-policy ()
  "Follow the policy for idle time and the clipboard."
  (let* ((policy (emacs-os-rpc-safe "system.policy.get"))
         (minutes (or (alist-get 'idle_lock_minutes policy) 0)))
    (when emacs-os-idle-lock-timer (cancel-timer emacs-os-idle-lock-timer))
    (setq emacs-os-idle-lock-timer
          (and (> minutes 0)
               (run-with-idle-timer (* 60 minutes) t
                                    (lambda ()
                                      (unless (get-buffer-window emacs-os-lock-buffer) (emacs-os-session-lock))))))
    (unless (equal (or (alist-get 'clipboard_mode policy) "bidirectional") "bidirectional")
      ;; Text stays inside Emacs OS.
      (setq interprogram-cut-function nil
            interprogram-paste-function nil))))

(provide 'emacs-os-session)
;;; emacs-os-session.el ends here
