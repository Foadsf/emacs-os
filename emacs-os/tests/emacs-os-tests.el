;;; emacs-os-tests.el --- Tests of the Emacs OS shell -*- lexical-binding: t; -*-

;; Run with:
;;   EMACS_OS_DAEMON_BIN=.../emacs-os-daemon \
;;     emacs -Q --batch -l emacs-os/tests/emacs-os-tests.el -f ert-run-tests-batch-and-exit
;;
;; Batch mode is a terminal of 80 columns without a screen: the views are
;; filled as in a real terminal, so their text and width can be checked.

(require 'ert)
(require 'cl-lib)

(defconst emacs-os-tests--root
  (expand-file-name "../.." (file-name-directory (or load-file-name buffer-file-name))))

(add-to-list 'load-path (expand-file-name "lisp/emacs-os" emacs-os-tests--root))

(require 'emacs-os-boot)
(require 'button)

;; ---------------------------------------------------------------------------
;; A workspace of its own
;; ---------------------------------------------------------------------------

(defmacro emacs-os-tests--with-service (&rest body)
  "Run BODY with the service on a new, empty data directory."
  (declare (indent 0))
  `(let ((dir (make-temp-file "emacs-os-ert-" t)))
     (skip-unless (emacs-os--find-daemon-binary))
     (unwind-protect
         (with-environment-variables (("EMACS_OS_DATA" dir))
           (emacs-os-daemon-stop)
           (should (emacs-os-daemon-start))
           (should (emacs-os-daemon-ready-p))
           ,@body)
       (emacs-os-daemon-stop)
       (delete-other-windows)
       (delete-directory dir t))))

(defun emacs-os-tests--file (name &optional text)
  "Return the path of workspace file NAME, written with TEXT if given."
  (let ((path (expand-file-name name (emacs-os-workspace-root))))
    (when text
      (make-directory (file-name-directory path) t)
      (with-temp-file path (insert text)))
    path))

;; ---------------------------------------------------------------------------
;; Without the service
;; ---------------------------------------------------------------------------

(ert-deftest emacs-os-test-version ()
  (skip-unless (fboundp 'emacs-os-version)) ; macOS: an unchanged GNU Emacs
  "The C core, the runtime information and the Rust workspace agree."
  (let ((version (with-temp-buffer
                   (insert-file-contents (expand-file-name "emacs-os/Cargo.toml" emacs-os-tests--root))
                   (re-search-forward "^version = \"\\([^\"]+\\)\"")
                   (match-string 1))))
    (should (equal (emacs-os-version) version))
    (should (equal (alist-get 'version (emacs-os-runtime-info)) version))))

(ert-deftest emacs-os-test-themes ()
  "All themes and Night Light can be used."
  (dolist (theme (mapcar #'car emacs-os-theme-names))
    (emacs-os-apply-theme theme)
    (should (eq emacs-os-current-theme theme)))
  (emacs-os-apply-theme 'obsidian)
  (let ((before emacs-os-night-light-enabled))
    (emacs-os-toggle-night-light)
    (should (eq emacs-os-night-light-enabled (not before)))
    (emacs-os-toggle-night-light)))

(ert-deftest emacs-os-test-shortcuts ()
  "Every shortcut in the list of F1 runs what the list says."
  (emacs-os-apply-keymap-profile 'cua)
  (pcase-dolist (`(,_section . ,rows) emacs-os-shortcuts-sections)
    (pcase-dolist (`(,key ,mac-key ,command ,text . ,_) rows)
      (ert-info ((format "%s %s" key text))
        (should (key-valid-p key))
        (should (key-valid-p mac-key))
        (when command
          (should (commandp command))
          (should (eq (keymap-global-lookup key) command))
          (when (string-search "s-" mac-key)
            (should (eq (keymap-global-lookup mac-key) command)))))))
  (should cua-mode)
  (should delete-selection-mode)
  ;; The other profiles give the keys back.
  (emacs-os-apply-keymap-profile 'emacs)
  (should (eq (keymap-global-lookup "C-a") #'move-beginning-of-line))
  (should (eq (keymap-global-lookup "C-k") #'kill-line))
  (should (eq (keymap-global-lookup "C-c k") #'emacs-os-palette-open))
  (emacs-os-apply-keymap-profile 'cua))

(ert-deftest emacs-os-test-palette-commands ()
  "Every entry of the palette is a command."
  (pcase-dolist (`(,title . ,command) emacs-os-palette-commands)
    (ert-info (title) (should (commandp command)))))

(ert-deftest emacs-os-test-notifications ()
  "Notifications are counted until they are looked at."
  (setq emacs-os-notifications nil emacs-os-focus-assist nil)
  (emacs-os-notify "Test" "Done" "All is well" 'success)
  (should (= (emacs-os-unread-notification-count) 1))
  (emacs-os-notifications-open)
  (should (= (emacs-os-unread-notification-count) 0))
  (emacs-os-notifications-clear-all)
  (should (null emacs-os-notifications))
  (delete-other-windows))

(ert-deftest emacs-os-test-long-text-is-cut-quickly ()
  "A cell with a very long text is short, and does not take long.
A copied text of 32 KB once blocked the clipboard view for minutes."
  (let ((start (float-time)))
    (should (<= (emacs-os-ui-string-width (emacs-os-ui-truncate (make-string 1000000 ?x) 40)) 40))
    (should (< (- (float-time) start) 1)))
  (should (equal (emacs-os-ui-truncate "short\ntext" 40) "short text")))

(ert-deftest emacs-os-test-views-follow-the-width-behind-a-prompt ()
  "A view gets its new width while a prompt is open, and the layout after it."
  (unwind-protect
      (cl-letf* ((prompt t) (synced 0)
                 ((symbol-function 'active-minibuffer-window) (lambda () prompt))
                 ((symbol-function 'emacs-os-sidebar-sync-width) (lambda () (cl-incf synced))))
        (emacs-os-ui-show "*Width*" (lambda () (insert (make-string (emacs-os-ui-window-width) ?x))))
        (let ((before (buffer-size)))
          (split-window-right)
          (emacs-os-ui--follow-size)
          (should (< (buffer-size) before))
          (should (= synced 0))
          (should (memq #'emacs-os-ui--resized minibuffer-exit-hook))
          (setq prompt nil)
          (emacs-os-ui--follow-size)
          (should (= synced 1))
          (should-not (memq #'emacs-os-ui--resized minibuffer-exit-hook))))
    (remove-hook 'minibuffer-exit-hook #'emacs-os-ui--resized)
    (delete-other-windows)
    (when (get-buffer "*Width*") (kill-buffer "*Width*"))))

(ert-deftest emacs-os-test-place-of-a-pane ()
  "A pane goes where the shape of the window has room, and nothing is stretched."
  (let ((options '(:min 56 :max 110 :pane 46 :pane-max 90 :share 0.45 :below 30)))
    (should (eq (car (emacs-os-ui-place-pane options 200 40)) 'right))
    (should (eq (car (emacs-os-ui-place-pane options 90 60)) 'below))
    (should (eq (car (emacs-os-ui-place-pane options 110 70)) 'below))
    (should-not (emacs-os-ui-place-pane options 80 24))
    (should-not (emacs-os-ui-place-pane '(:min 56 :pane 46) 80 60))
    (cl-loop
     for width from 40 to 400 by 7 do
     (cl-loop
      for height from 10 to 90 by 5
      for place = (emacs-os-ui-place-pane options width height) do
      (ert-info ((format "%dx%d %S" width height place))
        (when (eq (car place) 'right)
          (let ((main (* width (cdr place))))
            (should (>= (round main) 56))
            (should (>= (round (- width main)) 46))
            ;; Beyond what both can use, both get the same share of it.
            (when (> width 200)
              (should (< (abs (- (- main 110) (- width main 90))) 1.0))))))))))

(ert-deftest emacs-os-test-grid-of-cards ()
  "The cards of Home show all they have as soon as there is room."
  (let ((needs '(3 2 4 6 1 2)))
    (should (= 1 (car (emacs-os-ui-card-grid needs 76 58))))
    (should (= 2 (car (emacs-os-ui-card-grid needs 76 20))))
    (should (= 3 (car (emacs-os-ui-card-grid needs 214 34))))
    (cl-loop
     for width from 30 to 400 by 9 do
     (cl-loop
      for height from 8 to 90 by 3
      for (columns . lines) = (emacs-os-ui-card-grid needs width height) do
      (ert-info ((format "%dx%d %d %S" width height columns lines))
        (should (= (* columns (length lines)) 6))
        (should (or (= columns 1) (>= (/ (- width (* 2 (1- columns))) columns) 28)))
        ;; Never higher than the window, except with the least that a card shows.
        (should (or (<= (+ (* 2 (length lines)) (apply #'+ lines)) height)
                    (cl-every (lambda (n) (= n 2)) lines))))))))

(ert-deftest emacs-os-test-top-bar-follows-the-width ()
  "The text of the top bar changes with the width, or Emacs does not draw it again."
  (let ((tab-bar-format '(tab-bar-format-tabs emacs-os--align-right emacs-os--iso-week-clock)) (width 100))
    (cl-letf (((symbol-function 'frame-width) (lambda (&rest _) width))
              ((symbol-function 'frame-inner-width) (lambda (&rest _) width)))
      (let ((before (nth 2 (car (emacs-os--align-right)))))
        (setq width 140)
        (let ((after (nth 2 (car (emacs-os--align-right)))))
          (should-not (equal before after))
          (should (equal 40 (- (car (plist-get (cdr (get-text-property 0 'display after)) :align-to))
                               (car (plist-get (cdr (get-text-property 0 'display before)) :align-to))))))))))

(ert-deftest emacs-os-test-long-paths-break-at-their-parts ()
  "A path that is too long continues on the next line, and none of it is lost."
  (let ((path "C:\\Users\\someone\\AppData\\Local\\EmacsOS\\data\\users\\files"))
    (should (equal (emacs-os-ui--pieces path 200) (list path)))
    (should (equal (emacs-os-ui--pieces "two words/and more" 5) '("two words/and more")))
    (let ((pieces (emacs-os-ui--pieces path 24)))
      (should (> (length pieces) 1))
      (should (equal (string-join pieces) path))
      (should (cl-every (lambda (p) (<= (string-width p) 24)) pieces)))))

(ert-deftest emacs-os-test-terminal-keys ()
  "Escape and most function keys reach the program in the terminal."
  (should (eq (keymap-lookup term-raw-map "<escape>") #'emacs-os-terminal-escape))
  (should (eq (keymap-lookup term-raw-map "<f10>") #'term-send-function-key))
  (let ((emacs-os-console '(80 . 24)))
    (should (equal (emacs-os-console--send '("\e[12~")) '("\eOQ")))
    (should (equal (emacs-os-console--send '("a\nb\r\n")) '("a\rb\r")))
    (should (equal (emacs-os-console--send '("\n")) '("\n")))))

(ert-deftest emacs-os-test-console-drawing ()
  "What `term.el' lacks is drawn right for the console of Windows."
  (let ((buffer (generate-new-buffer " *console*")) (process nil))
    (cl-flet ((draw (text) (emacs-os-console--draw process text))
              (screen () (split-string (replace-regexp-in-string " +$" "" (buffer-substring-no-properties term-home-marker (point-max)))
                                       "\n")))
      (unwind-protect
          (with-current-buffer buffer
            (term-mode)
            (setq term-width 10 term-height 4 emacs-os-console '(10 . 4))
            (term--reset-scroll-region)
            (setq process (make-pipe-process :name "console" :buffer buffer :noquery t))
            (term-char-mode)
            (advice-add 'term-handle-ansi-escape :before-until #'emacs-os-console--escape)
            (draw "one\r\ntwo\r\nabcdefghij\e[3;3H\e[4X")
            (should (equal (seq-take (screen) 3) '("one" "two" "ab    ghij")))
            (draw "\e[1dX")
            (should (equal (car (screen)) "onX"))
            ;; The other screen, and back to the same place.
            (draw "\e[3;1H\e7\e[47h\e[1;1H\e[44m\e[2J\e[2;4Hvim\e[K")
            (should (equal (seq-take (screen) 2) '("" "   vim")))
            (should (string-search ":background" (format "%S" (get-text-property (save-excursion (goto-char term-home-marker) (search-forward "vim")) 'font-lock-face))))
            (draw "\e[47l\e8\e[0m!")
            (should (equal (seq-take (screen) 3) '("onX" "two" "!b    ghij")))
            (draw "\e[1T")
            (should (equal (seq-take (screen) 4) '("" "onX" "two" "!b    ghij")))
            (draw "\e[2S")
            (should (equal (seq-take (screen) 2) '("two" "!b    ghij")))
            (draw "\e[25l")
            (should-not cursor-type))
        (unless (eq system-type 'windows-nt)
          (advice-remove 'term-handle-ansi-escape #'emacs-os-console--escape))
        (when process (delete-process process))
        (kill-buffer buffer)))))
(ert-deftest emacs-os-test-sign-in-provider ()
  "The provider is guessed from the address."
  (should (equal (emacs-os-auth--detect-provider "ada@gmail.com") "google"))
  (should (equal (emacs-os-auth--detect-provider "ada@contoso.com") "microsoft")))

;; ---------------------------------------------------------------------------
;; With the service
;; ---------------------------------------------------------------------------

(defconst emacs-os-tests--views
  '((emacs-os-dashboard-open . "Good ") (emacs-os-files-open . "README.org") (emacs-os-files-bin-open . "Recycle Bin")
    (emacs-os-tags-open . "boat") (emacs-os-mail-open . "Mail") (emacs-os-calendar-open . "Sea trials")
    (emacs-os-tasks-open . "Repair") (emacs-os-notes-open . "README") (emacs-os-pdf-open . "PDF")
    (emacs-os-office-open . "Office") (emacs-os-pictures-open . "Pictures") (emacs-os-music-open . "Music")
    (emacs-os-browser-open . "Web apps") (emacs-os-cloud-drive-open . "Cloud Drive")
    (emacs-os-accounts-open . "Mail address") (emacs-os-calc-open . "Calculator") (emacs-os-settings-open . "Keyboard")
    (emacs-os-clipboard-open . "Clipboard") (emacs-os-taskman-open . "Task Manager") (emacs-os-store-open . "App Catalog")
    (emacs-os-diagnostics-open . "Diagnostics") (emacs-os-recovery-open . "Recovery")
    (emacs-os-shortcuts-open . "Essentials"))
  "Commands that open a view, and a text that it must show.")

(ert-deftest emacs-os-test-views ()
  "Every view opens, shows its content, and fits into 80 columns."
  (emacs-os-tests--with-service
    (emacs-os-tests--file "README.org" "* Harbour\n")
    (emacs-os-tests--file "A report with a really long name that cannot fit into any column of a list.txt" "x")
    (emacs-os-rpc "tags.add" '((files . ["README.org"]) (tags . ["boat"])))
    (emacs-os-rpc "tasks.create" '((title . "Repair the pier") (bucket . "Inbox")))
    (emacs-os-rpc "calendar.create" `((title . "Sea trials") (start_iso . ,(format-time-string "%F"))))
    (pcase-dolist (`(,command . ,text) emacs-os-tests--views)
      (ert-info ((symbol-name command))
        (delete-other-windows)
        (call-interactively command)
        (let ((shown (window-list nil 'no-mini)))
          (should (seq-some (lambda (w) (with-current-buffer (window-buffer w)
                                          (string-search text (buffer-string))))
                            shown))
          (dolist (w shown)
            (with-current-buffer (window-buffer w)
              (when (and truncate-lines (derived-mode-p 'emacs-os-view-mode))
                (dolist (line (split-string (buffer-string) "\n"))
                  (ert-info (line)
                    (should (<= (string-width line) (window-body-width w)))))))))))))

(ert-deftest emacs-os-test-buttons-of-files ()
  "The buttons under the list act on the current file, not on themselves."
  (emacs-os-tests--with-service
    (emacs-os-tests--file "a.txt" "hello")
    (emacs-os-files-open)
    (emacs-os-ui-first-item)
    (while (not (string-search "a.txt" (thing-at-point 'line))) (forward-line 1))
    (emacs-os-ui--mark-item)
    (goto-char (point-min))
    (let ((button (next-button (point))))
      (while (not (string-search "Open" (button-label button))) (setq button (next-button (button-start button))))
      (goto-char (button-start button))
      (push-button))
    (should (equal (buffer-string) "hello"))
    (kill-buffer)))

(ert-deftest emacs-os-test-closing-a-changed-file ()
  "Closing asks whether to save, and each answer is respected."
  (emacs-os-tests--with-service
    (dolist (answer '(save discard))
      (let ((path (emacs-os-tests--file "note.txt" "old")))
        (find-file path)
        (erase-buffer)
        (insert "new")
        (cl-letf (((symbol-function 'emacs-os-ui-choose) (lambda (&rest _) answer)))
          (should (emacs-os--kill-file)))
        (should-not (find-buffer-visiting path))
        (should (equal (with-temp-buffer (insert-file-contents path) (string-trim (buffer-string)))
                       (if (eq answer 'save) "new" "old")))))))

(ert-deftest emacs-os-test-service ()
  "The parts of the service that the views do not cover."
  (emacs-os-tests--with-service
    (should (eq (alist-get 'ok (emacs-os-rpc "system.health")) t))
    (should (< (abs (- (alist-get 'value (emacs-os-rpc "calc.eval" '((expression . "12.5 A/dm2 to mA/cm2")))) 125.0)) 1e-6))
    (emacs-os-tests--file "README.org" "* Harbour\n")
    (emacs-os-rpc "tags.add" '((files . ["README.org"]) (tags . ["boat" "year=2026"])))
    (should (member "README.org" (append (emacs-os-rpc "tags.query" '((query . "boat and year > 2020"))) nil)))
    (let ((draft (emacs-os-rpc "mail.draft.save" '((to . ["marit@example.org"]) (subject . "Harbour schedule") (body . "High tide")))))
      (should (equal (alist-get 'folder draft) "Drafts")))
    (should (emacs-os-rpc "mail.search" '((query . "subject:harbour"))))
    (should (equal (alist-get 'state (emacs-os-rpc "music.status")) "stopped"))
    (should-error (emacs-os-rpc "no.such.method") :type 'emacs-os-rpc-error)))

(provide 'emacs-os-tests)
;;; emacs-os-tests.el ends here
