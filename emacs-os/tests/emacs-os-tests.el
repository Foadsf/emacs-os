;;; emacs-os-tests.el --- ERT test suite for Emacs OS -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)

(let* ((this-dir (file-name-directory (or load-file-name buffer-file-name)))
       (repo-root (expand-file-name "../.." this-dir))
       (eos-lisp (expand-file-name "lisp/emacs-os" repo-root)))
  (add-to-list 'load-path eos-lisp))

(require 'emacs-os-boot)

(ert-deftest emacs-os-test-c-primitives ()
  "Verify surgical C-core primitives are compiled into this GNU Emacs binary."
  (should (fboundp 'emacs-os-version))
  (should (string= (emacs-os-version) "0.2.5"))
  (should (fboundp 'emacs-os-runtime-info))
  (let ((info (emacs-os-runtime-info)))
    (should (equal (alist-get 'version info) "0.2.5"))))

(ert-deftest emacs-os-test-themes-and-night-light ()
  "Verify all 4 themes and Night Light toggle cleanly without errors."
  (dolist (th '(obsidian alabaster nordic high-contrast))
    (emacs-os-apply-theme th)
    (should (eq emacs-os-current-theme th)))
  (let ((before emacs-os-night-light-enabled))
    (emacs-os-toggle-night-light)
    (should (eq emacs-os-night-light-enabled (not before)))
    (emacs-os-toggle-night-light)))

(ert-deftest emacs-os-test-win10-macos-keybindings ()
  "Verify Windows 10 and macOS muscle-memory bindings in default CUA profile and Emacs restore."
  (emacs-os-apply-keymap-profile 'cua)
  (should (eq emacs-os-keymap-profile 'cua))
  (should delete-selection-mode)
  (should (eq (global-key-binding (kbd "C-a")) #'mark-whole-buffer))
  (should (eq (global-key-binding (kbd "s-a")) #'mark-whole-buffer))
  (should (eq (global-key-binding (kbd "C-z")) #'undo))
  (should (eq (global-key-binding (kbd "s-z")) #'undo))
  (should (eq (global-key-binding (kbd "C-y")) #'undo-redo))
  (should (eq (global-key-binding (kbd "C-S-z")) #'undo-redo))
  (should (eq (global-key-binding (kbd "s-Z")) #'undo-redo))
  (should (eq (global-key-binding (kbd "C-s")) #'save-buffer))
  (should (eq (global-key-binding (kbd "s-s")) #'save-buffer))
  (should (eq (global-key-binding (kbd "C-o")) #'find-file))
  (should (eq (global-key-binding (kbd "s-o")) #'find-file))
  (should (eq (global-key-binding (kbd "C-w")) #'emacs-os-close-current))
  (should (eq (global-key-binding (kbd "s-w")) #'emacs-os-close-current))
  (should (eq (global-key-binding (kbd "C-k")) #'emacs-os-palette-open))
  (should (eq (global-key-binding (kbd "s-k")) #'emacs-os-palette-open))
  (should (eq (global-key-binding (kbd "C-,")) #'emacs-os-settings-open))
  (should (eq (global-key-binding (kbd "s-,")) #'emacs-os-settings-open))
  (emacs-os-apply-keymap-profile 'emacs)
  (should (eq (global-key-binding (kbd "C-a")) #'move-beginning-of-line))
  (should (eq (global-key-binding (kbd "C-k")) #'kill-line))
  (emacs-os-apply-keymap-profile 'cua))

(ert-deftest emacs-os-test-notifications ()
  "Verify notifications record, unread counter, and Focus Assist."
  (setq emacs-os-notifications nil
        emacs-os-focus-assist nil)
  (emacs-os-notify "TestApp" "Build Done" "All checks green" 'success)
  (should (= (emacs-os-unread-notification-count) 1))
  (emacs-os-notifications-open)
  (should (= (emacs-os-unread-notification-count) 0))
  (emacs-os-notifications-clear-all)
  (should (null emacs-os-notifications)))

(ert-deftest emacs-os-test-live-daemon-rpc ()
  "Verify live loopback authenticated JSON-RPC round-trip against emacs-os-daemon."
  (skip-unless (emacs-os--find-daemon-binary))
  (let ((tmp (make-temp-file "emacs-os-ert-" t)))
    (unwind-protect
        (let ((process-environment (cons (concat "EMACS_OS_DATA=" tmp) process-environment)))
          (emacs-os-daemon-stop)
          (should (emacs-os-daemon-start))
          (should (emacs-os-daemon-ready-p))
          (let ((health (emacs-os-rpc "system.health")))
            (should (eq (alist-get 'ok health) t)))
          (let ((calc (emacs-os-rpc "calc.eval" '((expression . "12.5 A/dm2 to mA/cm2")))))
            (should (< (abs (- (alist-get 'value calc) 125.0)) 1e-6)))
          (let ((card (emacs-os-rpc "tasks.create" '((title . "ERT Task") (bucket . "Inbox")))))
            (should (equal (alist-get 'title card) "ERT Task")))
          (let ((buf (emacs-os-dashboard-render)))
            (should (buffer-live-p buf))
            (with-current-buffer buf
              (should (string-match-p "Tasks (" (buffer-string))))))
      (emacs-os-daemon-stop)
      (delete-directory tmp t))))

(provide 'emacs-os-tests)
;;; emacs-os-tests.el ends here
