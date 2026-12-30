;;; windows_terminal.el --- Use the terminal like a person -*- lexical-binding: t; -*-

;; Loaded into the running app by windows_terminal.ps1.  Keys go through the
;; command loop, and what the window shows is compared with what it should.
;; At the end `vim' runs in the terminal and the app is told to quit.

;;; Code:

(defvar terminal-test-report (getenv "EMACS_OS_TEST_REPORT"))
(defvar terminal-test-vim (getenv "EMACS_OS_TEST_VIM"))
(defvar terminal-test-since nil "When the current step began.")
(defvar terminal-test-size nil "Size of the terminal as Emacs knows it.")
(defvar terminal-test-killed nil "Seconds it took to close the terminal while `vim' ran.")

(defun terminal-test-say (format &rest arguments)
  "Add a line made of FORMAT and ARGUMENTS to the report."
  (write-region (concat (apply #'format format arguments) "\n") nil terminal-test-report t 'quiet))

(defun terminal-test-type (&rest keys)
  "Type KEYS: strings, and symbols for keys without a character."
  (dolist (k keys)
    (setq unread-command-events (append unread-command-events (if (stringp k) (append k nil) (list k))))))

(defun terminal-test-shown ()
  "Return the text in the window of the terminal, without spaces at the end of lines."
  (if-let* ((window (get-buffer-window "*Emacs OS Terminal*")))
      (with-selected-window window
        (replace-regexp-in-string " +$" "" (buffer-substring-no-properties (window-start) (window-end nil t))))
    ""))

(defun terminal-test-file (name)
  "Return the text in the workspace file NAME."
  (let ((file (expand-file-name name (emacs-os-workspace-root))) (coding-system-for-read 'utf-8-unix))
    (if (file-exists-p file) (with-temp-buffer (insert-file-contents file) (buffer-string)) "")))

(defun terminal-test-color (text)
  "Return the foreground color of TEXT, which a program printed last."
  (with-current-buffer "*Emacs OS Terminal*"
    (save-excursion
      (goto-char (point-max))
      (and (search-backward text nil t)
           (plist-get (car (get-text-property (point) 'font-lock-face)) :foreground)))))

(defun terminal-test-start-vim ()
  "Type the command that starts `vim'."
  (terminal-test-type (format "& '%s' -u NONE -N +'set nu ls=2' note.txt\r" terminal-test-vim)))

;; A long path wraps, so the prompt can take several lines.
;; Each step: a name, what to do, and what must become true (a text in the window, or a function).
(defvar terminal-test-steps
  `(("prompt" emacs-os-terminal-open "files>$")
    ("colors and UTF-8"
     ,(lambda () (terminal-test-type "[Console]::Write([char]27 + '[38;2;1;2;3m' + [char]0xfc + [char]0x2500 + 'rgb' + [char]27 + '[0m')\r"))
     ,(lambda () (and (string-match-p "^ü─rgb" (terminal-test-shown)) (equal (terminal-test-color "ü─rgb") "#010203"))))
    ("vim fills the window" terminal-test-start-vim "\\` *1 *\n~\\(?:.*\n\\)+note\\.txt")
    ("typing in vim" ,(lambda () (terminal-test-type "iGrüße" 'return "aus vim" 'escape)) "\\` *1 Grüße\n *2 aus vim\n~")
    ("a smaller window" ,(lambda () (select-window (prog1 (selected-window) (split-window-below)))
                           (terminal-test-type 'escape))
     ,(lambda ()
        (with-current-buffer "*Emacs OS Terminal*" (setq terminal-test-size (format "%dx%d" term-width term-height)))
        (string-match-p "\\` *1 Grüße\n *2 aus vim\n~\\(?:.*\n\\)+note\\.txt" (terminal-test-shown))))
    ("vim knows the size" ,(lambda () (terminal-test-type ":call writefile([&columns . 'x' . &lines], 'size.txt')\r"))
     ,(lambda () (equal (string-trim (terminal-test-file "size.txt")) terminal-test-size)))
    ("a larger window" ,(lambda () (delete-other-windows-vertically) (terminal-test-type 'escape))
     ,(lambda () (string-match-p "\\` *1 Grüße\n *2 aus vim\n~\\(?:.*\n\\)+note\\.txt" (terminal-test-shown))))
    ("leaving vim" ,(lambda () (terminal-test-type 'escape ":wq\r"))
     ,(lambda () (and (equal (terminal-test-file "note.txt") "Grüße\naus vim\n")
                      (string-match-p "^ü─rgb\\(?:.*\n\\)*.*files>$" (terminal-test-shown)))))
    ("Ctrl+C" ,(lambda () (terminal-test-type "ping -t 127.0.0.1\r")
                 (run-with-timer 4 nil #'terminal-test-type "\C-c\C-c"))
     "^Control-C\n\\(?:.*\n\\)*.*files>$")
    ("the end of the shell" ,(lambda () (terminal-test-type "exit\r")) "^Process .* finished")
    ("a second terminal" emacs-os-terminal-open "\\`[^>]*files>$")
    ("vim again" terminal-test-start-vim "\\` *1 Grüße\n")
    ("closing the terminal while vim runs"
     ,(lambda () (let ((start (float-time)) (kill-buffer-query-functions nil))
                   (kill-buffer "*Emacs OS Terminal*")
                   (setq terminal-test-killed (- (float-time) start))))
     ,(lambda ()
        (terminal-test-say "     it took %.2f s" terminal-test-killed)
        (or (and (< terminal-test-killed 2) (not (get-process "Emacs OS Terminal"))) (error "Too slow, or still there"))))
    ("a third terminal" emacs-os-terminal-open "\\`[^>]*files>$")
    ("vim for quitting" terminal-test-start-vim "\\` *1 Grüße\n"))
  "What is left to do.")

(defun terminal-test-step ()
  "Do the next step, or look whether the current one is done."
  (pcase-let ((`(,name ,action ,wanted) (car terminal-test-steps)))
    (condition-case err
        (cond ((null name)
               (cancel-function-timers #'terminal-test-step)
               ;; Time for windows_terminal.ps1 to see what runs.
               (terminal-test-say "QUIT window=%s" window-system)
               (run-with-timer 6 nil #'kill-emacs))
              ((null terminal-test-since)
               (setq terminal-test-since (float-time))
               (funcall action))
              ((if (stringp wanted) (string-match-p wanted (terminal-test-shown)) (funcall wanted))
               (terminal-test-say "ok   %s (%.1f s)" name (- (float-time) terminal-test-since))
               (setq terminal-test-since nil)
               (pop terminal-test-steps))
              ((> (- (float-time) terminal-test-since) 40)
               (error "Not seen in 40 s; size %s, the window shows:\n%s" terminal-test-size (terminal-test-shown))))
      (error (terminal-test-say "FAIL %s: %s" name (error-message-string err))
             (setq terminal-test-steps nil)))))

(run-with-timer 4 0.2 #'terminal-test-step)

;;; windows_terminal.el ends here
