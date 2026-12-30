;;; emacs-os-boot.el --- Start Emacs OS -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

;; The Emacs in the macOS bundle can compile Lisp to machine code, but the
;; bundle has no compiler for it.  Say so before anything else is loaded.
(defvar native-comp-jit-compilation)
(defvar native-comp-enable-subr-trampolines)
(when (featurep 'native-compile)
  (setq native-comp-jit-compilation nil
        native-comp-enable-subr-trampolines nil))

;; The launcher sets these for the libraries in the Linux bundle, which have
;; read them by now.  Programs that start from here belong to the host.
(when (and (eq system-type 'gnu/linux) (equal (getenv "GDK_PIXBUF_MODULE_FILE") "/dev/null"))
  (dolist (name '("GDK_PIXBUF_MODULE_FILE" "GTK_IM_MODULE_FILE" "GIO_MODULE_DIR" "GSETTINGS_SCHEMA_DIR"))
    (setenv name nil)))

(require 'cl-lib)
(require 'emacs-os-state)
(require 'emacs-os-theme)
(require 'emacs-os-client)
(require 'emacs-os-ui)
(require 'emacs-os-notifications)
(require 'emacs-os-workspaces)
(require 'emacs-os-sidebar)
(require 'emacs-os-files)
(require 'emacs-os-media)
(require 'emacs-os-mail)
(require 'emacs-os-calendar)
(require 'emacs-os-session)
(require 'emacs-os-accounts)
(require 'emacs-os-apps)
(require 'emacs-os-palette)
(require 'emacs-os-assistant)
(require 'emacs-os-dashboard)
(require 'emacs-os-keys)

(defvar emacs-os-booted nil "Non-nil once Emacs OS has started.")
(defvar emacs-os-recovery-timer nil "Timer that keeps copies of unsaved text.")

(defun emacs-os--before-exit ()
  "Keep unsaved text before Emacs OS ends."
  (emacs-os-recovery-autosave)
  t)

(defun emacs-os-start ()
  "Start the shell in this frame."
  (interactive)
  ;; Neither the empty buffer of Emacs nor its greeting is shown on the way.
  (advice-add 'display-startup-echo-area-message :override #'ignore)
  (let ((inhibit-redisplay t)) (emacs-os--start))
  (redisplay t)
  (message nil))

(defun emacs-os--start ()
  "Set up the shell and open Home, or the lock screen."
  (unless emacs-os-booted
    (setq emacs-os-booted t
          emacs-os-focus-assist (emacs-os-state-get 'do-not-disturb))
    (emacs-os-configure-chrome)
    (emacs-os-daemon-start)
    (emacs-os-workspaces-init)
    (emacs-os-apply-keymap-profile (emacs-os-state-get 'keyboard 'cua))
    (add-hook 'kill-emacs-query-functions #'emacs-os--before-exit)
    (setq emacs-os-recovery-timer (run-with-idle-timer 10 t #'emacs-os-recovery-autosave))
    (let ((active (alist-get 'active (emacs-os-rpc-safe "session.status"))))
      (when-let* ((root (alist-get 'workspace_root active)))
        (setq-default default-directory (file-name-as-directory root))
        (with-current-buffer "*scratch*" (setq default-directory (default-value 'default-directory))))
      (if (alist-get 'locked active)
          (emacs-os-lock-show)
        (when (and (emacs-os-sidebar--wanted-p) (emacs-os-sidebar--fits-p))
          (emacs-os-sidebar-open))
        (emacs-os-dashboard-open)
        (when (emacs-os-rpc-safe "recovery.list_drafts")
          (emacs-os-notify "Recovery" "Some text was not saved last time" "Look for Recovery in Search (Ctrl+K)." 'warning))))
    (when (emacs-os-daemon-ready-p) (emacs-os-session-apply-policy))
    ;; A program that does not hand over its clipboard must not hold up this one.
    (when (boundp 'pgtk-selection-timeout) (setq pgtk-selection-timeout 10000))
    ;; A program that macOS starts from a terminal does not get the keyboard by itself.
    (when (eq window-system 'ns) (select-frame-set-input-focus (selected-frame)))))

(provide 'emacs-os-boot)
;;; emacs-os-boot.el ends here
