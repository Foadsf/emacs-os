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
  (should (string= (emacs-os-version) "0.5.0"))
  (should (fboundp 'emacs-os-runtime-info))
  (let ((info (emacs-os-runtime-info)))
    (should (equal (alist-get 'version info) "0.5.0"))))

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
  "Verify Windows 10, macOS, and DNR ergonomic bindings in default CUA profile."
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
  (should (eq (global-key-binding (kbd "C-b")) #'emacs-os-sidebar-toggle))
  (should (eq (global-key-binding (kbd "s-b")) #'emacs-os-sidebar-toggle))
  (should (eq (global-key-binding (kbd "C-/")) #'emacs-os-editor-toggle-comment))
  (should (eq (global-key-binding (kbd "C-l")) #'emacs-os-editor-goto-line-col))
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
  "Verify live loopback authenticated JSON-RPC round-trip including DNR-parity engines."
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
          ;; Tags CRUD + boolean/comparison query
          (emacs-os-rpc "tags.add" '((files . ["README.org"]) (tags . ["boat" "year=2026"])))
          (let ((hits (emacs-os-rpc "tags.query" '((query . "boat and year > 2020")))))
            (should (member "README.org" (append hits nil))))
          ;; Mail draft + search
          (let ((d (emacs-os-rpc "mail.draft.create"
                                 '((to . ["marit@example.org"])
                                   (subject . "Harbour schedule")
                                   (body . "High tide at 06:12")))))
            (should (equal (alist-get 'folder d) "Drafts"))
            (let ((mh (emacs-os-rpc "mail.search" '((query . "subject:harbour")))))
              (should (>= (length mh) 1))))
          ;; Music status
          (let ((ms (emacs-os-rpc "music.status")))
            (should (equal (alist-get 'state ms) "stopped")))
          ;; Fast file find
          (let ((ff (emacs-os-rpc "fs.find" '((query . "type:file")))))
            (should (listp (append ff nil))))
          ;; OAuth2 providers & accounts status (Microsoft + Google presets)
          (let ((provs (emacs-os-rpc "auth.providers.list")))
            (should (cl-some (lambda (p) (equal (alist-get 'provider p) "microsoft")) (append provs nil)))
            (should (cl-some (lambda (p) (equal (alist-get 'provider p) "google")) (append provs nil))))
          (let ((ast (emacs-os-rpc "auth.status")))
            (should (alist-get 'active_session ast)))
          ;; Dashboard, Accounts inline widget, Mail, Calendar & Files responsive views
          (let ((buf (emacs-os-dashboard-render)))
            (should (buffer-live-p buf))
            (with-current-buffer buf
              (should (string-match-p "Good " (buffer-string)))))
          (should (memq (emacs-os-ui-breakpoint) '(compact standard wide)))
          (emacs-os-accounts-open)
          (should (get-buffer "*Emacs OS Accounts*"))
          (with-current-buffer "*Emacs OS Accounts*"
            (should (string-match-p "Zero host browser" (buffer-string)))
            (should (widgetp emacs-os-auth--email-widget)))
          (should (equal (emacs-os-auth--detect-provider "ada@gmail.com") "google"))
          (should (equal (emacs-os-auth--detect-provider "ada@contoso.com") "microsoft"))
          (emacs-os-calendar-open)
          (should (get-buffer "*Emacs OS Calendar*"))
          (emacs-os-mail-open)
          (should (get-buffer "*Emacs OS Mail*")))
      (emacs-os-daemon-stop)
      (delete-directory tmp t))))

(provide 'emacs-os-tests)
;;; emacs-os-tests.el ends here
