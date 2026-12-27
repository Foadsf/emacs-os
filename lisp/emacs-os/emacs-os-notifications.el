;;; emacs-os-notifications.el --- Action Center and toast notifications -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'emacs-os-theme)

(defvar emacs-os-notifications nil
  "List of notification plists (:id :app :title :body :time :level :read).")

(defvar emacs-os-focus-assist nil
  "Non-nil suppresses transient toast banners while still logging alerts.")

(defvar emacs-os-notification-seq 0)

(defun emacs-os-notify (app title body &optional level)
  "Record a notification from APP with TITLE and BODY, and display a toast."
  (setq emacs-os-notification-seq (1+ emacs-os-notification-seq))
  (let ((item (list :id emacs-os-notification-seq
                    :app app
                    :title title
                    :body body
                    :level (or level 'info)
                    :time (format-time-string "%H:%M")
                    :read nil)))
    (push item emacs-os-notifications)
    (when (> (length emacs-os-notifications) 100)
      (setq emacs-os-notifications (seq-take emacs-os-notifications 100)))
    (unless emacs-os-focus-assist
      (let ((prefix (pcase level
                      ('error "[!]")
                      ('warning "[~]")
                      ('success "[+]")
                      (_ "[i]"))))
        (message "%s %s: %s — %s" prefix app title body)))
    (when (get-buffer "*Emacs OS Notifications*")
      (emacs-os-notifications-render))
    item))

(defun emacs-os-unread-notification-count ()
  "Return count of unread notifications."
  (length (cl-remove-if (lambda (n) (plist-get n :read)) emacs-os-notifications)))

(defun emacs-os-toggle-focus-assist ()
  "Toggle Do Not Disturb / Focus Assist."
  (interactive)
  (setq emacs-os-focus-assist (not emacs-os-focus-assist))
  (message "Focus Assist (Do Not Disturb): %s" (if emacs-os-focus-assist "ON" "OFF"))
  (when (get-buffer "*Emacs OS Notifications*")
    (emacs-os-notifications-render)))

(defun emacs-os-notifications-clear-all ()
  "Clear all notifications in the Action Center."
  (interactive)
  (setq emacs-os-notifications nil)
  (emacs-os-notifications-render)
  (message "All notifications cleared."))

(define-derived-mode emacs-os-notifications-mode special-mode "Emacs-OS-Alerts"
  "Action Center displaying grouped notifications."
  (setq truncate-lines t))

(defun emacs-os-notifications-open ()
  "Open the Action Center side panel."
  (interactive)
  (let ((buf (get-buffer-create "*Emacs OS Notifications*")))
    (with-current-buffer buf
      (emacs-os-notifications-mode)
      (dolist (n emacs-os-notifications)
        (plist-put n :read t)))
    (emacs-os-notifications-render)
    (display-buffer-in-side-window buf '((side . right) (window-width . 44)))
    (select-window (get-buffer-window buf))))

(defun emacs-os-notifications-render ()
  "Render Action Center buffer grouped by app."
  (when-let ((buf (get-buffer "*Emacs OS Notifications*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize " Action Center\n" 'face 'emacs-os-title-face))
        (insert (propertize (format " Focus Assist: %s   "
                                    (if emacs-os-focus-assist "ON (DND)" "OFF"))
                            'face 'emacs-os-muted-face))
        (insert-text-button "[Toggle DND]" 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-toggle-focus-assist)))
        (insert " ")
        (insert-text-button "[Clear All]" 'face 'emacs-os-button-face
                            'action (lambda (_) (emacs-os-notifications-clear-all)))
        (insert "\n\n")
        (if (null emacs-os-notifications)
            (insert (propertize " No active notifications.\n" 'face 'emacs-os-muted-face))
          (let ((groups (seq-group-by (lambda (n) (plist-get n :app)) emacs-os-notifications)))
            (dolist (grp groups)
              (insert (propertize (format " ▸ %s (%d)\n" (car grp) (length (cdr grp)))
                                  'face 'emacs-os-card-header-face))
              (dolist (n (cdr grp))
                (insert (propertize (format "   %s  %s\n"
                                            (plist-get n :time)
                                            (plist-get n :title))
                                    'face 'emacs-os-accent-face))
                (insert (propertize (format "         %s\n" (plist-get n :body))
                                    'face 'emacs-os-muted-face)))
              (insert "\n"))))
        (goto-char (point-min))))))

(provide 'emacs-os-notifications)
;;; emacs-os-notifications.el ends here
