;;; emacs-os-boot.el --- Entry point for the Emacs OS unified GUI/TUI shell -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)
(require 'emacs-os-graphics)
(require 'emacs-os-client)
(require 'emacs-os-notifications)
(require 'emacs-os-workspaces)
(require 'emacs-os-files)
(require 'emacs-os-apps)
(require 'emacs-os-palette)
(require 'emacs-os-assistant)
(require 'emacs-os-keys)
(require 'emacs-os-dashboard)

(defvar emacs-os-booted nil "Non-nil once Emacs OS shell has started.")
(defvar emacs-os-recovery-timer nil "Periodic timer saving crash-recovery drafts.")

(defun emacs-os--confirm-exit ()
  "Ensure unsaved buffers are noticed before exiting Emacs OS."
  (emacs-os-recovery-autosave)
  t)

(defun emacs-os-start ()
  "Boot the Emacs OS workspace shell across GUI and TUI frames."
  (interactive)
  (unless emacs-os-booted
    (setq emacs-os-booted t)
    (emacs-os-configure-chrome)
    (emacs-os-daemon-start)
    (emacs-os-workspaces-init)
    (emacs-os-apply-keymap-profile emacs-os-keymap-profile)
    (add-hook 'kill-emacs-query-functions #'emacs-os--confirm-exit)
    (when emacs-os-recovery-timer (cancel-timer emacs-os-recovery-timer))
    (setq emacs-os-recovery-timer
          (run-with-idle-timer 10 t #'emacs-os-recovery-autosave))
    (emacs-os-dashboard-open)
    (redisplay t)
    (run-at-time 0.4 nil
                 (lambda ()
                   (emacs-os-notify "Emacs OS" "Workspace Ready"
                                    (format "Running in %s mode. Press Ctrl+K for Command Palette."
                                            (if (display-graphic-p) "GUI" "TUI"))
                                    'success)))))

(provide 'emacs-os-boot)
;;; emacs-os-boot.el ends here
