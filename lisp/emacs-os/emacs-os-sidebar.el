;;; emacs-os-sidebar.el --- Navigation rail at the left edge -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The rail names the apps, or shows only their icons in a narrow window.
;; Terminals get it when they are wide enough.

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-state)

(defvar emacs-os-music-status)

(defconst emacs-os-sidebar-buffer "*Emacs OS Rail*"
  "Buffer of the navigation rail.")

(defconst emacs-os-sidebar-sections
  '(("Workspace"
     ("Home"        home      "*Emacs OS Home*"        emacs-os-dashboard-open)
     ("Files"       folder    "*Emacs OS Files*"       emacs-os-files-open)
     ("Tags"        tag       "*Emacs OS Tags*"        emacs-os-tags-open)
     ("Mail"        mail      "*Emacs OS Mail*"        emacs-os-mail-open)
     ("Calendar"    calendar  "*Emacs OS Calendar*"    emacs-os-calendar-open)
     ("Tasks"       tasks     "*Emacs OS Tasks*"       emacs-os-tasks-open)
     ("Notes"       notes     "*Emacs OS Notes*"       emacs-os-notes-open))
    ("Documents"
     ("PDF"         pdf       "*Emacs OS PDF*"         emacs-os-pdf-open)
     ("Office"      office    "*Emacs OS Office*"      emacs-os-office-open)
     ("Pictures"    image     "*Emacs OS Pictures*"    emacs-os-pictures-open)
     ("Music"       music     "*Emacs OS Music*"       emacs-os-music-open))
    ("Tools"
     ("Web"         web       "*Emacs OS Web*"         emacs-os-browser-open)
     ("Cloud Drive" cloud     "*Emacs OS Cloud Drive*" emacs-os-cloud-drive-open)
     ("Terminal"    terminal  "*Emacs OS Terminal*"    emacs-os-terminal-open)
     ("Calculator"  calc      "*Emacs OS Calculator*"  emacs-os-calc-open)
     ("Assistant"   assistant "*Emacs OS Assistant*"   emacs-os-assistant-open)
     ("Accounts"    user      "*Emacs OS Accounts*"    emacs-os-accounts-open)
     ("Settings"    settings  "*Emacs OS Settings*"    emacs-os-settings-open)))
  "Sections of the rail: (LABEL ICON BUFFER COMMAND) items.")

(defun emacs-os-sidebar--compact-p ()
  "Return non-nil when there is room for icons only."
  (and (display-graphic-p)
       (< (/ (frame-inner-width) (emacs-os-ui-factor)) 980)))

(defun emacs-os-sidebar--columns ()
  "Return the width of the rail in columns."
  (cond ((not (display-graphic-p)) 20)
        (t (ceiling (/ (float (emacs-os-ui-px (if (emacs-os-sidebar--compact-p) 52 184)))
                       (frame-char-width))))))

(defun emacs-os-sidebar--fits-p ()
  "Return non-nil when the frame has room for the rail."
  (or (display-graphic-p) (>= (frame-width) 100)))

(defun emacs-os-sidebar--wanted-p ()
  "Return non-nil when the user wants to see the rail."
  (emacs-os-state-get 'rail t))

(defun emacs-os-sidebar--active-buffers ()
  "Return the names of the buffers in the windows of this frame."
  (mapcar (lambda (w) (buffer-name (window-buffer w))) (window-list nil 'nomini)))

(defun emacs-os-sidebar--insert-item (item active compact low)
  "Insert ITEM, highlighted if ACTIVE, with its label unless COMPACT.
LOW means to save height."
  (pcase-let* ((`(,label ,icon ,_ ,command) item)
               (start (point)))
    (insert (if (display-graphic-p)
                (concat (propertize " " 'display `(space :width (,(emacs-os-ui-px (if compact 8 6)))))
                        (emacs-os-svg-icon-string icon (emacs-os-color (if active 'amber 'muted)) 17)
                        (if compact "" (propertize " " 'display `(space :width (,(emacs-os-ui-px 11))))))
              " ")
            (if compact "" label))
    (make-text-button start (point)
                      'face nil 'follow-link t 'mouse-face 'highlight 'help-echo label
                      'action (lambda (_)
                                (select-window (emacs-os-ui-main-window))
                                (emacs-os-ui-run command)))
    (insert (if (display-graphic-p) (propertize "\n" 'line-spacing (cond (low 1) (compact 9) (t 5))) "\n"))
    (put-text-property start (point) 'emacs-os-item item)
    (put-text-property start (point) 'emacs-os-id label)
    (add-face-text-property start (point)
                            (if active 'emacs-os-sidebar-active-face 'emacs-os-sidebar-face)
                            t)))

(defun emacs-os-sidebar--render ()
  "Fill the rail."
  (let* ((compact (emacs-os-sidebar--compact-p))
         (shown (emacs-os-sidebar--active-buffers))
         (session (emacs-os-rpc-safe "session.status"))
         (account (alist-get 'account (alist-get 'active session)))
         (height (/ (window-body-height (emacs-os-ui--window) t) (emacs-os-ui-factor)))
         ;; Without the section titles everything fits on a small screen, and
         ;; without the name and wide lines in a low window too.
         (titles (and (not compact) (> height (if (display-graphic-p) 640 30))))
         (low (< height (cond ((not (display-graphic-p)) 22) (compact 560) (t 450)))))
    (insert (if (and (display-graphic-p) (not low)) "\n" ""))
    (unless (or compact low)
      (insert (if (display-graphic-p) (propertize " " 'display `(space :width (,(emacs-os-ui-px 6)))) " ")
              (propertize "Emacs OS" 'face `(:weight semi-bold :height ,(if (display-graphic-p) 1.2 1.0)
                                             :foreground ,(emacs-os-color 'amber)))
              "\n\n"))
    (dolist (section emacs-os-sidebar-sections)
      (when titles
        (insert (if (display-graphic-p) (propertize " " 'display `(space :width (,(emacs-os-ui-px 6)))) " ")
                (propertize (car section)
                            'face `(:inherit emacs-os-muted-face :height ,(if (display-graphic-p) 0.85 1.0)))
                "\n"))
      (dolist (item (cdr section))
        (emacs-os-sidebar--insert-item item (member (nth 2 item) shown) compact low))
      (when (or titles (and compact (not low))) (insert (propertize "\n" 'face '(:height 0.5)))))
    (unless compact
      (when (member (alist-get 'state emacs-os-music-status) '("playing" "paused"))
        (insert " " (emacs-os-ui-button
                     (concat "♪ " (emacs-os-ui-truncate
                                   (or (alist-get 'title (alist-get 'current emacs-os-music-status)) "Track")
                                   (- (emacs-os-ui-window-width) 4)))
                     'emacs-os-music-open 'face 'emacs-os-amber-face)
                "\n"))
      (when (and account (not (equal account "local@workspace")))
        (insert " " (emacs-os-ui-button
                     (emacs-os-ui-truncate account (- (emacs-os-ui-window-width) 2))
                     'emacs-os-accounts-open 'face 'emacs-os-muted-face 'help-echo account)
                "\n")))))

(defun emacs-os-sidebar-refresh ()
  "Update the highlighted app in the rail."
  (when (get-buffer-window emacs-os-sidebar-buffer)
    (emacs-os-ui-render emacs-os-sidebar-buffer)))

(defun emacs-os-sidebar-sync-width ()
  "Show, hide or resize the rail to suit the width of the frame."
  (let ((window (get-buffer-window emacs-os-sidebar-buffer)))
    (cond
     ((and window (not (emacs-os-sidebar--fits-p))) (delete-window window))
     ((and (not window) (emacs-os-sidebar--wanted-p) (emacs-os-sidebar--fits-p)
           ;; Not over the lock screen.
           (not (get-buffer-window "*Emacs OS Lock*")))
      (emacs-os-sidebar-open))
     (window
      (let ((delta (- (emacs-os-sidebar--columns) (window-total-width window)))
            (window-min-width 4))
        (unless (zerop delta)
          (window-preserve-size window t nil)
          (ignore-errors (window-resize window delta t t))
          (window-preserve-size window t t)))))))

(defun emacs-os-sidebar-open ()
  "Show the rail, if there is room for it."
  (interactive)
  (when (emacs-os-sidebar--fits-p)
    (let* ((buf (emacs-os-ui--setup-view emacs-os-sidebar-buffer #'emacs-os-sidebar--render 'bg-alt))
           (window-min-width 4)
           (window (display-buffer-in-side-window
                    buf `((side . left) (slot . 0)
                          (window-width . ,(emacs-os-sidebar--columns))
                          (preserve-size . (t . nil))
                          (window-parameters . ((no-delete-other-windows . t)
                                                (no-other-window . t)
                                                (mode-line-format . none)))))))
      (when window
        (set-window-dedicated-p window t)
        (emacs-os-ui-render buf)))))

(defun emacs-os-sidebar-toggle ()
  "Show or hide the rail."
  (interactive)
  (if-let* ((window (get-buffer-window emacs-os-sidebar-buffer)))
      (progn (emacs-os-state-put 'rail nil)
             (delete-window window))
    (emacs-os-state-put 'rail t)
    (if (emacs-os-sidebar--fits-p)
        (emacs-os-sidebar-open)
      (message "This terminal is too narrow for the rail; it needs 100 columns."))))

(provide 'emacs-os-sidebar)
;;; emacs-os-sidebar.el ends here
