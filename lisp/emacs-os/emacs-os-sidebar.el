;;; emacs-os-sidebar.el --- Adaptive Collapsible SVG Left Navigation Rail -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)

(defvar emacs-os-sidebar-visible t
  "Non-nil when the persistent Left Navigation Rail is shown.")

(defconst emacs-os-sidebar-buffer "*Emacs OS Rail*"
  "Dedicated buffer name for the Left Navigation Rail.")

(defconst emacs-os-sidebar-sections
  '(("WORKSPACE"
     ("Home"       home      "*Emacs OS Home*"        emacs-os-dashboard-open)
     ("Files"      folder    "*Emacs OS Files*"       emacs-os-files-open)
     ("Tags"       tag       "*Emacs OS Tags*"        emacs-os-tags-open)
     ("Mail"       mail      "*Emacs OS Mail*"        emacs-os-mail-open)
     ("Calendar"   calendar  "*Emacs OS Calendar*"    emacs-os-calendar-open)
     ("Tasks"      tasks     "*Emacs OS Tasks*"       emacs-os-tasks-open)
     ("Notes"      notes     ".org"                   emacs-os-notes-new))
    ("MEDIA & DOCS"
     ("PDF Studio" pdf       "*Emacs OS PDF*"         emacs-os-pdf-open)
     ("Office"     office    "*Emacs OS Office*"      emacs-os-office-open)
     ("Pictures"   image     "*Emacs OS Pictures*"    emacs-os-pictures-open)
     ("Music"      music     "*Emacs OS Music*"       emacs-os-music-open))
    ("SYSTEM"
     ("Accounts"   user      "*Emacs OS Accounts*"    emacs-os-accounts-open)
     ("Cloud Drive" cloud    "*Emacs OS Cloud Drive*" emacs-os-cloud-drive-open)
     ("Web"        web       "*Emacs OS Browser*"     emacs-os-browser-open)
     ("Terminal"   terminal  "*Emacs OS Terminal*"    emacs-os-terminal-open)
     ("Calculator" calc      "*Emacs OS Calc*"        emacs-os-calc-open)
     ("Assistant"  assistant "*Emacs OS Assistant*"   emacs-os-assistant-open)
     ("Settings"   settings  "*Emacs OS Settings*"    emacs-os-settings-open)))
  "Navigation sections shown in the Left Navigation Rail.")

(define-derived-mode emacs-os-sidebar-mode special-mode "Rail"
  "Left navigation rail mode."
  (setq truncate-lines t
        cursor-type nil
        mode-line-format nil
        header-line-format nil)
  (emacs-os-ui-setup-buffer 'bg-alt))

(defun emacs-os-sidebar--compact-p ()
  "Return non-nil when the frame is narrow enough to collapse the rail to icon-only mode."
  (and (display-graphic-p)
       (< (frame-inner-width) 980)))

(defun emacs-os-sidebar--active-buffer-name ()
  "Return the buffer name of the primary non-side window."
  (let ((main (cl-find-if (lambda (w) (not (window-parameter w 'window-side)))
                          (window-list))))
    (if main (buffer-name (window-buffer main)) (buffer-name))))

(defun emacs-os-sidebar-sync-width ()
  "Adapt sidebar window width smoothly between compact icon rail (6 cols) and full rail (23 cols)."
  (when-let ((win (get-buffer-window emacs-os-sidebar-buffer)))
    (let* ((compact (emacs-os-sidebar--compact-p))
           (target (if compact 6 23))
           (delta (- target (window-total-width win))))
      (when (/= delta 0)
        (let ((window-size-fixed nil)
              (window-min-width 5))
          (window-preserve-size win t nil)
          (ignore-errors (window-resize win delta t))
          (window-preserve-size win t t)))
      (emacs-os-sidebar-refresh))))

(defun emacs-os-sidebar-refresh ()
  "Render the adaptive Left Navigation Rail with crisp SVG icons and active highlight."
  (when-let ((buf (get-buffer emacs-os-sidebar-buffer)))
    (let* ((active-name (emacs-os-sidebar--active-buffer-name))
           (compact (emacs-os-sidebar--compact-p))
           (music (when (emacs-os-daemon-ready-p) (emacs-os-rpc-safe "music.status")))
           (auth (when (emacs-os-daemon-ready-p) (emacs-os-rpc-safe "auth.status")))
           (active-sess (alist-get 'active_session auth))
           (cloud-accts (append (alist-get 'accounts auth) nil)))
      (with-current-buffer buf
        (unless (derived-mode-p 'emacs-os-sidebar-mode)
          (emacs-os-sidebar-mode))
        (when (display-graphic-p)
          (setq-local face-remapping-alist nil)
          (variable-pitch-mode 1)
          (setq-local left-margin-width (if compact 0 1)
                      right-margin-width (if compact 0 1))
          (face-remap-add-relative 'default :background (emacs-os-color 'bg-alt)))
        (let ((inhibit-read-only t))
          (erase-buffer)
          (if compact
              (insert "\n  "
                      (emacs-os-svg-icon-string 'logo (emacs-os-color 'amber) 20 "✦")
                      "\n\n")
            (insert "\n  "
                    (emacs-os-svg-icon-string 'logo (emacs-os-color 'amber) 19 "✦")
                    "  "
                    (propertize "Emacs OS" 'face '(:weight semi-bold :height 1.18))
                    "\n")
            (insert "  "
                    (propertize (format "v%s  ·  %s"
                                        (if (fboundp 'emacs-os-version) (emacs-os-version) "0.5.0")
                                        (symbol-name emacs-os-current-theme))
                                'face 'emacs-os-muted-face)
                    "\n\n"))
          (dolist (sec emacs-os-sidebar-sections)
            (unless compact
              (insert "  "
                      (propertize (car sec) 'face '(:height 0.76 :weight semi-bold :inherit emacs-os-muted-face))
                      "\n"))
            (dolist (item (cdr sec))
              (pcase-let* ((`(,label ,icon ,match-buf ,fn) item)
                           (is-act (and active-name (string-match-p (regexp-quote match-buf) active-name)))
                           (col (if is-act (emacs-os-color 'amber) (emacs-os-color 'muted)))
                           (face (if is-act 'emacs-os-sidebar-active-face 'emacs-os-sidebar-face))
                           (prefix (if is-act (propertize "▎" 'face 'emacs-os-amber-face) " "))
                           (btn-action (lambda (_)
                                         (emacs-os-ui-safe-invoke
                                          (lambda ()
                                            (emacs-os-ui-clear-workspace)
                                            (when (fboundp fn) (call-interactively fn))
                                            (emacs-os-sidebar-refresh))))))
                (insert prefix " ")
                (insert-text-button
                 (if compact
                     (emacs-os-svg-icon-string icon col 17 "•")
                   (concat (emacs-os-svg-icon-string icon col 15 "•")
                           "  "
                           (format "%-14s" label)))
                 'face face
                 'follow-link t
                 'help-echo label
                 'action btn-action)
                (insert "\n")))
            (insert "\n"))
          (unless compact
            (when (and music (member (alist-get 'state music) '("playing" "paused")))
              (let* ((cur (alist-get 'current music))
                     (st (alist-get 'state music))
                     (title (or (alist-get 'title cur) "Track")))
                (insert "  " (propertize (format "NOW PLAYING (%s)" st) 'face '(:height 0.74 :weight semi-bold :inherit emacs-os-amber-face)) "\n")
                (insert "  ")
                (insert-text-button
                 (concat (emacs-os-svg-icon-string 'music (emacs-os-color 'amber) 14 "♪")
                         " "
                         (truncate-string-to-width title 15 nil nil "…"))
                 'face 'emacs-os-sidebar-active-face
                 'follow-link t
                 'action (lambda (_)
                           (emacs-os-ui-safe-invoke
                            (lambda ()
                              (emacs-os-ui-clear-workspace)
                              (when (fboundp 'emacs-os-music-open) (emacs-os-music-open))))))
                (insert "\n\n")))
            (let* ((acct-label (or (alist-get 'account active-sess) "local@workspace"))
                   (connected (> (length cloud-accts) 0)))
              (insert "  " (propertize (if connected "CLOUD ENCLAVE" "LOCAL ENCLAVE")
                                       'face `(:height 0.72 :weight semi-bold :inherit ,(if connected 'emacs-os-success-face 'emacs-os-muted-face)))
                      "\n  ")
              (insert-text-button
               (concat (emacs-os-svg-icon-string (if connected 'cloud 'user)
                                                 (emacs-os-color (if connected 'success 'muted)) 13 "@")
                       " "
                       (truncate-string-to-width acct-label 16 nil nil "…"))
               'face 'emacs-os-muted-face
               'follow-link t
               'help-echo "Manage Accounts & Sign-In"
               'action (lambda (_)
                         (emacs-os-ui-safe-invoke
                          (lambda ()
                            (emacs-os-ui-clear-workspace)
                            (when (fboundp 'emacs-os-accounts-open) (emacs-os-accounts-open))))))
              (insert "\n")))
          (goto-char (point-min)))))))

(defun emacs-os-sidebar-open ()
  "Show the adaptive Left Navigation Rail side window."
  (interactive)
  (setq emacs-os-sidebar-visible t)
  (let* ((buf (get-buffer-create emacs-os-sidebar-buffer))
         (w (if (emacs-os-sidebar--compact-p) 6 23))
         (win (display-buffer-in-side-window
               buf `((side . left)
                     (slot . 0)
                     (window-width . ,w)
                     (preserve-size . (t . nil))
                     (window-parameters . ((no-delete-other-windows . t)))))))
    (when (window-live-p win)
      (set-window-dedicated-p win t))
    (emacs-os-sidebar-refresh)))

(defun emacs-os-sidebar-toggle ()
  "Toggle visibility of the Left Navigation Rail (Ctrl+B / Cmd+B)."
  (interactive)
  (if-let ((win (get-buffer-window emacs-os-sidebar-buffer)))
      (progn
        (delete-window win)
        (setq emacs-os-sidebar-visible nil))
    (emacs-os-sidebar-open)))

(provide 'emacs-os-sidebar)
;;; emacs-os-sidebar.el ends here
