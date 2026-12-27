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
(defvar emacs-os--toast-frame nil "Floating GUI child-frame toast overlay.")
(defvar emacs-os--toast-timer nil "Auto-dismiss timer for toast child-frame.")

(defun emacs-os--hide-toast-frame ()
  "Dismiss floating GUI toast child-frame if visible."
  (when (and emacs-os--toast-frame (frame-live-p emacs-os--toast-frame))
    (make-frame-invisible emacs-os--toast-frame)))

(defun emacs-os--show-toast-hud (app title body level)
  "Display a non-focus-stealing floating toast child-frame in GUI mode."
  (when (and (display-graphic-p) (not noninteractive))
    (let* ((buf (get-buffer-create " *emacs-os-toast*"))
           (accent-face (pcase level
                          ('error 'emacs-os-danger-face)
                          ('warning 'emacs-os-warning-face)
                          ('success 'emacs-os-success-face)
                          (_ 'emacs-os-accent-face)))
           (bg (emacs-os-color 'surface))
           (border (emacs-os-color 'accent)))
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (erase-buffer)
          (setq-local mode-line-format nil
                      header-line-format nil
                      cursor-type nil)
          (insert (propertize (format " %s  •  %s\n" app title) 'face accent-face))
          (insert (propertize (format " %s" (truncate-string-to-width body 46 nil nil "..."))
                              'face 'emacs-os-muted-face))))
      (unless (and emacs-os--toast-frame (frame-live-p emacs-os--toast-frame))
        (setq emacs-os--toast-frame
              (make-frame `((parent-frame . ,(selected-frame))
                            (no-accept-focus . t)
                            (no-focus-on-map . t)
                            (minibuffer . nil)
                            (undecorated . t)
                            (width . 50)
                            (height . 3)
                            (internal-border-width . 2)
                            (left-fringe . 0)
                            (right-fringe . 0)
                            (vertical-scroll-bars . nil)
                            (menu-bar-lines . 0)
                            (tool-bar-lines . 0)
                            (tab-bar-lines . 0)
                            (visibility . nil)))))
      (modify-frame-parameters
       emacs-os--toast-frame
       `((background-color . ,bg)
         (internal-border-color . ,border)
         (top . 42)
         (left . ,(- (frame-pixel-width) 440))))
      (set-window-buffer (frame-root-window emacs-os--toast-frame) buf)
      (make-frame-visible emacs-os--toast-frame)
      (when emacs-os--toast-timer (cancel-timer emacs-os--toast-timer))
      (setq emacs-os--toast-timer (run-at-time 4 nil #'emacs-os--hide-toast-frame)))))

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
      (emacs-os--show-toast-hud app title body level)
      (let ((prefix (pcase level
                      ('error "[!]")
                      ('warning "[~]")
                      ('success "[+]")
                      (_ "[i]"))))
        (message "%s %s: %s - %s" prefix app title body)))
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
