;;; emacs-os-console.el --- Full-screen programs on Windows -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Emacs for Windows has no pseudo-terminals, so the service program runs the
;; shell in a console of its own (`--console', see daemon/src/console.rs) and
;; connects it to Emacs through pipes.  `term.el' draws the output.
;;
;; The service program already leaves out what `term.el' would print or misread.
;; What needs the screen to be right is done here, for these buffers only:
;; erasing in the current background color, the other screen, and scrolling.

;;; Code:

(require 'term)
(require 'emacs-os-client)

(defvar term-width)
(defvar term-height)
(defvar term-home-marker)

(defvar-local emacs-os-console nil
  "Size (COLUMNS . ROWS) of the console that this buffer shows, or nil.")

(defvar-local emacs-os-console--newline nil
  "Non-nil if a newline was added to the first screen to begin the other one.")

(defun emacs-os-console-start (program &rest arguments)
  "Run PROGRAM with ARGUMENTS in a console that the current buffer shows.
The buffer must be in the selected window, which gives the size."
  (let ((inhibit-read-only t)
        (service (or (emacs-os--find-daemon-binary) (user-error "The Emacs OS service is missing")))
        (process nil))
    (erase-buffer)
    (term-mode)
    (setq emacs-os-console (cons term-width term-height))
    (let ((process-environment
           (append (list "TERM=xterm-256color" "COLORTERM=truecolor"
                         (format "INSIDE_EMACS=%s,term:%s" emacs-version term-protocol-version))
                   ;; Emacs makes up names like ENU, which `vim' and others take for a language without UTF-8.
                   (let ((case-fold-search nil))
                     (and (string-match-p "\\`[A-Z]\\{3\\}\\'" (or (getenv "LANG") "")) '("LANG=C.UTF-8")))
                   process-environment)))
      (setq process (make-process
                     :name "Emacs OS Terminal" :buffer (current-buffer) :connection-type 'pipe
                     :coding '(binary . utf-8-unix)
                     :filter #'emacs-os-console--draw :sentinel #'emacs-os-console--ended
                     :command `(,service "--console" ,(number-to-string term-width) ,(number-to-string term-height)
                                         ,program ,@arguments))))
    (set-marker (process-mark process) (point-max))
    (add-function :filter-return (local 'window-adjust-process-window-size-function)
                  #'emacs-os-console--resize)
    (term-char-mode)
    process))

(defun emacs-os-console--draw (process output)
  "Draw OUTPUT of PROCESS, which is always UTF-8."
  (let ((locale-coding-system 'utf-8))
    (term-emulate-terminal process output)))

(defun emacs-os-console--ended (process event)
  "Say in its buffer that PROCESS ended with EVENT."
  (when (and (buffer-live-p (process-buffer process)) (not (process-live-p process)))
    (with-current-buffer (process-buffer process)
      ;; The program may have ended while it hid the cursor.
      (kill-local-variable 'cursor-type)
      ;; The console fills the screen with empty lines, below which nobody would see the message.
      (let ((inhibit-read-only t))
        (goto-char (point-max))
        (delete-region (if (re-search-backward "[^ \n]" nil t) (match-end 0) (point-min)) (point-max)))))
  (term-sentinel process event))

(defun emacs-os-console--resize (size)
  "Tell the console that the window has SIZE, (COLUMNS . ROWS), now."
  (let ((process (get-buffer-process (current-buffer))))
    (when (and size (process-live-p process) (not (equal size emacs-os-console)))
      (setq emacs-os-console size)
      (process-send-string process (format "\e[8;%d;%dt" (cdr size) (car size)))))
  size)

(defun emacs-os-console--erase (from to)
  "Erase the columns FROM to TO, exclusive, of the row of the cursor.
Like all terminals of today, leave the current background color there."
  (let* ((column (term-horizontal-column))
         (color (and (/= term-ansi-current-bg-color 0)
                     `(:background ,(term--color-as-hex nil))))
         (to (min to term-width))
         (count (- to from)))
    (when (> count 0)
      (term-move-columns (- from column))
      (if (= to term-width)
          (progn
            (term-erase-in-line 0)
            (when color (save-excursion (term-insert-char ?\s count))))
        (term-delete-chars count)
        (term-insert-spaces count))
      (when color
        (put-text-property (point) (+ (point) count) 'font-lock-face color))
      (setq term-current-column nil)
      (term-move-columns (- column from)))))

(defun emacs-os-console--other-screen (on)
  "Show the second screen if ON is non-nil, else the first one again."
  (unless (eq on (and (term-using-alternate-sub-buffer) t))
    (if on
        (let ((row (term-current-row)) (column (term-horizontal-column)))
          (setq emacs-os-console--newline (not (eq (char-before (point-max)) ?\n)))
          (term-switch-to-alternate-sub-buffer t)
          (term-goto row column))
      (when emacs-os-console--newline
        ;; Otherwise the first screen would come back a line higher.
        (delete-region (1- term-home-marker) term-home-marker))
      (term-switch-to-alternate-sub-buffer nil))))

(defun emacs-os-console--escape (_process params char)
  "Handle the control sequence with PARAMS that ends in CHAR.
Return nil to leave it to `term-handle-ansi-escape'."
  (when emacs-os-console
    (let* ((kind (or (car params) 0)) (count (max 1 kind))
           (colored (/= term-ansi-current-bg-color 0)))
      (term-handle-deferred-scroll)
      (let ((row (term-current-row)) (column (term-horizontal-column)))
        (pcase char
          (?d (term-goto (1- (min count term-height)) column) t)
          (?X (emacs-os-console--erase column (+ column count)) t)
          ((and ?K (guard (or colored (/= kind 0))))
           (emacs-os-console--erase (if (= kind 0) column 0) (if (= kind 1) (1+ column) term-width))
           t)
          ((and ?J (guard colored))
           (unless (= kind 1) (term-erase-in-display kind))
           (dotimes (i term-height)
             (when (pcase kind (0 (> i row)) (1 (< i row)) (_ t))
               (term-goto i 0)
               (emacs-os-console--erase 0 term-width)))
           (term-goto row column)
           (pcase kind
             (0 (emacs-os-console--erase column term-width))
             (1 (emacs-os-console--erase 0 (1+ column))))
           t)
          (?S (term-goto term-scroll-end 0)
              (dotimes (_ (min count term-height)) (term-down 1 t))
              (term-handle-deferred-scroll)
              (term-goto row column)
              t)
          (?T (term-goto term-scroll-start 0)
              (term-insert-lines (min count (- (1+ term-scroll-end) term-scroll-start)))
              (term-goto row column)
              t)
          ((or ?h ?l)
           (pcase kind
             (25 (setq-local cursor-type (and (eq char ?h) (default-value 'cursor-type))) t)
             (47 (emacs-os-console--other-screen (eq char ?h)) t))))))))

(defun emacs-os-console--send (arguments)
  "Return ARGUMENTS of `term-send-raw-string' as a console expects them."
  (let ((keys (car arguments)))
    (cond ((not emacs-os-console) arguments)
          ;; F1 to F4.
          ((string-match "\\`\e\\[1\\([1-4]\\)~\\'" keys)
           (list (format "\eO%c" (+ ?O (string-to-number (match-string 1 keys))))))
          ;; Lines of pasted text end like lines that are typed.
          ((length> keys 1) (list (replace-regexp-in-string "\r?\n" "\r" keys t t)))
          (t arguments))))

(when (eq system-type 'windows-nt)
  (advice-add 'term-handle-ansi-escape :before-until #'emacs-os-console--escape)
  (advice-add 'term-send-raw-string :filter-args #'emacs-os-console--send))

(provide 'emacs-os-console)
;;; emacs-os-console.el ends here
