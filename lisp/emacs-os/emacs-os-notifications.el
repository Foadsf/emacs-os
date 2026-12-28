;;; emacs-os-notifications.el --- Notifications -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-state)

(defvar emacs-os-notifications nil
  "Notifications, newest first: plists (:id :app :title :body :time :level :read).")
(defvar emacs-os-focus-assist nil
  "Non-nil to collect notifications without showing them.")
(defvar emacs-os-notification-seq 0)
(defvar emacs-os--toast-frame nil "Frame that shows a notification.")
(defvar emacs-os--toast-timer nil "Timer that hides it.")

(defconst emacs-os-notifications-buffer "*Emacs OS Notifications*")

(defun emacs-os-notifications--face (level)
  "Return the face for a notification of LEVEL."
  (pcase level
    ('error 'emacs-os-danger-face)
    ('warning 'emacs-os-warning-face)
    ('success 'emacs-os-success-face)
    (_ 'emacs-os-accent-face)))

(defun emacs-os--hide-toast-frame ()
  "Hide the notification."
  (when (frame-live-p emacs-os--toast-frame)
    (make-frame-invisible emacs-os--toast-frame)))

(defun emacs-os--show-toast (app title body level)
  "Show TITLE and BODY of APP, of importance LEVEL, over the frame."
  (let* ((parent (if (frame-parent) (frame-parent) (selected-frame)))
         (buf (get-buffer-create " *emacs-os-toast*"))
         (width (min 52 (- (frame-width parent) 6))))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (setq-local mode-line-format nil header-line-format nil tab-line-format nil
                    cursor-type nil word-wrap t truncate-lines nil
                    fill-column (- width 4))
        (buffer-face-set 'variable-pitch)
        (insert (propertize (format "%s: %s" app title) 'face (emacs-os-notifications--face level)) "\n"
                (propertize (emacs-os-ui-truncate body (* 3 width)) 'face 'emacs-os-muted-face))))
    (unless (and (frame-live-p emacs-os--toast-frame)
                 (eq (frame-parent emacs-os--toast-frame) parent))
      (when (frame-live-p emacs-os--toast-frame) (delete-frame emacs-os--toast-frame))
      (setq emacs-os--toast-frame
            (let ((after-make-frame-functions nil))
              (make-frame `((parent-frame . ,parent)
                            (no-accept-focus . t) (no-focus-on-map . t)
                            (minibuffer . nil) (undecorated . t) (unsplittable . t)
                            (no-other-frame . t) (desktop-dont-save . t)
                            (width . ,width) (height . 3)
                            (internal-border-width . ,(emacs-os-ui-px 12))
                            (child-frame-border-width . 1)
                            (left-fringe . 0) (right-fringe . 0)
                            (vertical-scroll-bars . nil) (horizontal-scroll-bars . nil)
                            (menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0)
                            (visibility . nil))))))
    (let ((window (frame-root-window emacs-os--toast-frame)))
      (set-window-dedicated-p window nil)
      (set-window-buffer window buf)
      (set-window-margins window 0 0)
      (modify-frame-parameters emacs-os--toast-frame
                               `((background-color . ,(emacs-os-color 'surface))))
      (set-face-background 'internal-border (emacs-os-color 'surface) emacs-os--toast-frame)
      (set-face-background 'child-frame-border (emacs-os-color 'border) emacs-os--toast-frame)
      (set-frame-width emacs-os--toast-frame width)
      (fit-frame-to-buffer emacs-os--toast-frame 8 2 width width)
      (set-frame-position emacs-os--toast-frame
                          (- (frame-pixel-width parent) (frame-pixel-width emacs-os--toast-frame)
                             (emacs-os-ui-px 16))
                          (emacs-os-ui-px 48))
      (make-frame-visible emacs-os--toast-frame))
    (when emacs-os--toast-timer (cancel-timer emacs-os--toast-timer))
    (setq emacs-os--toast-timer (run-at-time 5 nil #'emacs-os--hide-toast-frame))))

(defun emacs-os-notify (app title body &optional level)
  "Tell the user TITLE and BODY on behalf of APP.
LEVEL is `info', `success', `warning' or `error'."
  (let ((item (list :id (cl-incf emacs-os-notification-seq)
                    :app app :title title :body (or body "") :level (or level 'info)
                    :time (format-time-string "%H:%M") :read nil)))
    (push item emacs-os-notifications)
    (setq emacs-os-notifications (seq-take emacs-os-notifications 100))
    (unless emacs-os-focus-assist
      (if (and (display-graphic-p) (not noninteractive))
          (with-demoted-errors "Notification: %S"
            (emacs-os--show-toast app title (or body "") level))
        (message "%s: %s%s" app title (if (member body '(nil "")) "" (concat ". " body)))))
    (when (get-buffer-window emacs-os-notifications-buffer)
      (emacs-os-ui-render emacs-os-notifications-buffer))
    (force-mode-line-update t)
    item))

(defun emacs-os-unread-notification-count ()
  "Return the number of notifications the user has not looked at."
  (seq-count (lambda (n) (not (plist-get n :read))) emacs-os-notifications))

(defun emacs-os-toggle-focus-assist ()
  "Toggle Do Not Disturb."
  (interactive)
  (setq emacs-os-focus-assist (not emacs-os-focus-assist))
  (emacs-os-state-put 'do-not-disturb emacs-os-focus-assist)
  (force-mode-line-update t)
  (if (get-buffer-window emacs-os-notifications-buffer)
      (emacs-os-ui-render emacs-os-notifications-buffer)
    (message "Do Not Disturb: %s" (if emacs-os-focus-assist "on" "off"))))

(defun emacs-os-notifications-clear-all ()
  "Forget all notifications."
  (interactive)
  (setq emacs-os-notifications nil)
  (emacs-os-ui-render emacs-os-notifications-buffer)
  (force-mode-line-update t))

(defun emacs-os-notifications-open ()
  "Show the notifications."
  (interactive)
  (emacs-os-ui-drawer emacs-os-notifications-buffer #'emacs-os-notifications-render)
  (dolist (n emacs-os-notifications) (plist-put n :read t))
  (force-mode-line-update t))

(defun emacs-os-notifications-render ()
  "Fill the list of notifications."
  (emacs-os-ui-insert-header 'bell "Notifications")
  (emacs-os-ui-insert-pills
   (emacs-os-ui-pill "Do Not Disturb" nil #'emacs-os-toggle-focus-assist :primary emacs-os-focus-assist)
   (and emacs-os-notifications (emacs-os-ui-pill "Clear all" nil #'emacs-os-notifications-clear-all))
   (emacs-os-ui-pill "Close" nil #'emacs-os-ui-back :key "q"))
  (if (null emacs-os-notifications)
      (emacs-os-ui-insert-empty 'bell "No notifications" "Finished downloads, sent mail and problems are listed here.")
    (dolist (group (seq-group-by (lambda (n) (plist-get n :app)) emacs-os-notifications))
      (emacs-os-ui-insert-heading (car group))
      (dolist (n (cdr group))
        (insert (propertize (plist-get n :time) 'face 'emacs-os-muted-face) "  "
                (propertize (plist-get n :title)
                            'face (list (if (plist-get n :read) 'default 'bold)
                                        (emacs-os-notifications--face (plist-get n :level))))
                "\n")
        (unless (string-empty-p (plist-get n :body))
          (emacs-os-ui-insert-note (plist-get n :body)))))))

(provide 'emacs-os-notifications)
;;; emacs-os-notifications.el ends here
