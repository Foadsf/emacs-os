;;; emacs-os-state.el --- Settings that survive a restart -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The user's choices (theme, zoom, key profile, ...) live in one small file
;; in the portable data directory, next to the workspaces.

;;; Code:

(require 'cl-lib)

(defvar emacs-os-state nil
  "Alist of saved settings.")

(defvar emacs-os-state--loaded nil)

(defun emacs-os-state-file ()
  "Return the name of the settings file, or nil without a data directory."
  (let ((dir (getenv "EMACS_OS_DATA")))
    (and dir (not (string-empty-p dir))
         (expand-file-name "settings.eld" dir))))

(defun emacs-os-state-load ()
  "Read the saved settings."
  (setq emacs-os-state--loaded t
        emacs-os-state
        (let ((file (emacs-os-state-file)))
          (when (and file (file-readable-p file))
            (let ((data (ignore-errors
                          (with-temp-buffer
                            (insert-file-contents file)
                            (read (current-buffer))))))
              (and (listp data) (cl-every #'consp data) data))))))

(defun emacs-os-state-get (key &optional default)
  "Return the saved value of KEY, or DEFAULT if there is none."
  (unless emacs-os-state--loaded (emacs-os-state-load))
  (let ((cell (assq key emacs-os-state)))
    (if cell (cdr cell) default)))

(defun emacs-os-state-put (key value)
  "Save VALUE as the value of KEY."
  (unless emacs-os-state--loaded (emacs-os-state-load))
  (unless (and (assq key emacs-os-state)
               (equal (cdr (assq key emacs-os-state)) value))
    (setf (alist-get key emacs-os-state) value)
    (when-let* ((file (emacs-os-state-file)))
      (with-demoted-errors "Cannot save settings: %S"
        (make-directory (file-name-directory file) t)
        (let ((tmp (concat file ".new"))
              (coding-system-for-write 'utf-8-unix)
              (print-length nil)
              (print-level nil))
          (with-temp-file tmp (prin1 emacs-os-state (current-buffer)))
          (rename-file tmp file t)))))
  value)

(provide 'emacs-os-state)
;;; emacs-os-state.el ends here
