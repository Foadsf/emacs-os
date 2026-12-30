;;; emacs-os-workspaces.el --- Desktops, tiling and the bars -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'tab-bar)
(require 'winner)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-notifications)

(declare-function emacs-os-dashboard-open "emacs-os-dashboard")
(declare-function emacs-os-sidebar-sync-width "emacs-os-sidebar")
(declare-function emacs-os-music-modeline-segment "emacs-os-media")

(defconst emacs-os-max-workspaces 8
  "Maximum number of desktops.")

(defvar emacs-os-bar-timer nil
  "Timer that keeps the clock right.")

(defun emacs-os--iso-week-clock ()
  "Return the alerts, week, date and time for the top bar."
  (let ((alerts (emacs-os-unread-notification-count)))
    (concat
     (when (> alerts 0)
       (propertize (format " %d new " alerts) 'face 'emacs-os-warning-face
                   'keymap (let ((map (make-sparse-keymap)))
                             (define-key map [tab-bar mouse-1] #'emacs-os-notifications-open)
                             map)))
     (when emacs-os-focus-assist
       (propertize " Do not disturb " 'face 'emacs-os-warning-face))
     (propertize (format-time-string
                  (if (< (frame-width) 100) " %a %d %b  %H:%M " " Week %V   %a %d %b   %H:%M  "))
                 'face 'emacs-os-muted-face))))

(defun emacs-os--new-desktop-button ()
  "Return the button that adds a desktop."
  '((add-tab menu-item " + " emacs-os-new-workspace :help "New desktop")))

(defun emacs-os--align-right ()
  "Return the space that moves the clock to the right edge of the top bar."
  (let* ((tab-bar-format (cons 'tab-bar-format-align-right (cdr (memq 'emacs-os--align-right tab-bar-format))))
         (item (car (tab-bar-format-align-right))))
    ;; Emacs draws the bar again when its text changed, and does not look at
    ;; text properties.  In a terminal, where the space has a fixed end, the
    ;; clock would keep its place after a change of the width.
    (unless (display-graphic-p)
      (setf (nth 2 item)
            (propertize (number-to-string (frame-width)) 'display (get-text-property 0 'display (nth 2 item)))))
    (list item)))

(defun emacs-os-workspaces-init ()
  "Set up the top bar with the desktops, and the status line."
  (winner-mode 1)
  (setq tab-bar-show t
        tab-bar-close-button-show nil
        tab-bar-tab-hints t
        tab-bar-auto-width nil
        tab-bar-format '(tab-bar-format-tabs
                         tab-bar-separator
                         emacs-os--new-desktop-button
                         emacs-os--align-right
                         emacs-os--iso-week-clock))
  (tab-bar-mode 1)
  (tab-bar-rename-tab "Home")
  (emacs-os-configure-modeline)
  (when emacs-os-bar-timer (cancel-timer emacs-os-bar-timer))
  (setq emacs-os-bar-timer
        (run-at-time 15 15 (lambda () (force-mode-line-update t)))))

(defun emacs-os--friendly-buffer-label (&optional buffer)
  "Return what to call BUFFER (default: the current one)."
  (let ((name (buffer-name buffer)))
    (if (string-match "\\`\\*Emacs OS \\(.*\\)\\*\\'" name)
        (match-string 1 name)
      name)))

(defun emacs-os-configure-modeline ()
  "Set a calm status line."
  (setq-default
   mode-line-format
   '(" "
     (:eval (propertize (emacs-os--friendly-buffer-label) 'face 'emacs-os-accent-face))
     (:eval (if (and (buffer-modified-p) (not buffer-read-only) (not (derived-mode-p 'comint-mode 'term-mode)))
                (propertize "  ● not saved" 'face 'emacs-os-warning-face)
              ""))
     (:eval (if (and buffer-file-name (mode-line-window-selected-p))
                (propertize "   Ln %l, Col %C" 'face 'emacs-os-muted-face)
              ""))
     (:eval (or (and (fboundp 'emacs-os-music-modeline-segment)
                     (mode-line-window-selected-p)
                     (emacs-os-music-modeline-segment))
                ""))
     mode-line-format-right-align
     (:eval (cond ((or (not (mode-line-window-selected-p)) (< (window-width) 60)) "")
                  (t (propertize "Ctrl+K Search   Ctrl+B Rail   F1 Keys " 'face 'emacs-os-muted-face)))))))

(defun emacs-os-switch-workspace (n)
  "Switch to desktop N, creating it and those before it if needed."
  (interactive "nDesktop (1-8): ")
  (when (<= 1 n emacs-os-max-workspaces)
    (while (< (length (tab-bar-tabs)) n)
      (emacs-os-new-workspace))
    (tab-bar-select-tab n)
    (emacs-os-sidebar-sync-width)
    (emacs-os-ui--resized nil)))

(defun emacs-os-new-workspace (&optional name)
  "Create a desktop called NAME."
  (interactive)
  (if (>= (length (tab-bar-tabs)) emacs-os-max-workspaces)
      (message "%d desktops is the maximum." emacs-os-max-workspaces)
    (select-window (emacs-os-ui-main-window))
    (let ((tab-bar-new-tab-to 'rightmost)
          (tab-bar-new-tab-choice "*Emacs OS Home*"))
      (tab-bar-new-tab))
    (tab-bar-rename-tab (if (and name (not (string-empty-p name))) name
                          (format "Desktop %d" (length (tab-bar-tabs)))))
    (emacs-os-sidebar-sync-width)
    (emacs-os-dashboard-open)))

(defun emacs-os-rename-workspace (name)
  "Call this desktop NAME."
  (interactive "sName of this desktop: ")
  (tab-bar-rename-tab name))

(defun emacs-os-close-workspace ()
  "Close this desktop."
  (interactive)
  (if (= (length (tab-bar-tabs)) 1)
      (message "This is the only desktop.")
    (tab-bar-close-tab)
    (emacs-os-sidebar-sync-width)))

;; Tiling

(defun emacs-os-workspaces--other-buffer ()
  "Return a buffer to show next to the current one."
  (let ((current (window-buffer)))
    (or (seq-find (lambda (b)
                    (and (not (eq b current))
                         (or (buffer-file-name b)
                             (memq (buffer-local-value 'major-mode b) '(emacs-os-view-mode shell-mode)))
                         (not (string-match-p "Rail\\|Inspector\\|Lock\\|Reader\\|Agenda\\|Queue\\|Status"
                                              (buffer-name b)))))
                  (mapcar #'car (window-prev-buffers)))
        (get-buffer "*Emacs OS Home*")
        current)))

(defun emacs-os-workspaces--one-window ()
  "Leave one window beside the rail, and select it."
  (select-window (emacs-os-ui-main-window))
  (emacs-os-ui--close-companion (selected-window))
  (delete-other-windows))

(defun emacs-os-workspaces--tile (layout)
  "Arrange windows as LAYOUT: `left', `right', `thirds' or `quarters'."
  (let ((buffer (window-buffer (emacs-os-ui-main-window))) (windows nil))
    (emacs-os-workspaces--one-window)
    (condition-case nil
        (let ((first (selected-window)) (other (emacs-os-workspaces--other-buffer)))
          (setq windows
                (pcase layout
                  ((or 'left 'right) (list first (split-window-right)))
                  ('thirds (let* ((a (split-window-right)) (b (split-window a nil 'right)))
                             (list first a b)))
                  ('quarters (let ((a (split-window-right)))
                               (list first a (split-window first nil 'below) (split-window a nil 'below))))))
          (balance-windows (window-main-window))
          (when (eq layout 'right) (setq windows (reverse windows)))
          (set-window-buffer (car windows) buffer)
          (dolist (w (cdr windows)) (set-window-buffer w other))
          (select-window (car windows)))
      (error (message "There is no room for more windows.")))
    (emacs-os-ui--resized nil)))

(defun emacs-os-tile-left ()
  "Put this window in the left half."
  (interactive)
  (emacs-os-workspaces--tile 'left))

(defun emacs-os-tile-right ()
  "Put this window in the right half."
  (interactive)
  (emacs-os-workspaces--tile 'right))

(defun emacs-os-tile-thirds ()
  "Show three columns."
  (interactive)
  (emacs-os-workspaces--tile 'thirds))

(defun emacs-os-tile-quarters ()
  "Show two by two windows."
  (interactive)
  (emacs-os-workspaces--tile 'quarters))

(defun emacs-os-tile-focus ()
  "Let this window fill the desktop."
  (interactive)
  (emacs-os-workspaces--one-window)
  (emacs-os-ui--resized nil))

(defun emacs-os-tile-restore ()
  "Go back to the arrangement of windows before this one."
  (interactive)
  (winner-undo)
  (emacs-os-ui--resized nil))

(defun emacs-os-quick-switcher ()
  "Switch to another open window or file."
  (interactive)
  (let* ((bufs (seq-remove
                (lambda (b)
                  (or (eq b (window-buffer (emacs-os-ui-main-window)))
                      (string-match-p "\\` \\|\\`\\*\\(Emacs OS \\(Rail\\|Inspector\\|Lock\\|Mail Message\\|Agenda\\|Queue\\|Account Status\\)\\|Messages\\|Completions\\|Async\\|Warnings\\)"
                                      (buffer-name b))))
                (buffer-list)))
         (names (mapcar (lambda (b) (cons (emacs-os--friendly-buffer-label b) b)) bufs)))
    (if (null names)
        (message "Nothing else is open.")
      (let ((choice (completing-read "Switch to: " (emacs-os-ui-completions (mapcar #'car names)) nil t)))
        (when-let* ((buf (alist-get choice names nil nil #'equal)))
          (emacs-os-ui-visit buf))))))

(defun emacs-os-toggle-fullscreen ()
  "Fill the whole screen, or go back to a window."
  (interactive)
  (if (display-graphic-p)
      (toggle-frame-fullscreen)
    (message "Use the full-screen command of the terminal program.")))

(provide 'emacs-os-workspaces)
;;; emacs-os-workspaces.el ends here
