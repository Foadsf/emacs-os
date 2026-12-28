;;; emacs-os-keys.el --- Keyboard shortcuts -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; One table is the source of both the key bindings and the list that F1
;; shows, so the two cannot disagree.  The default profile has the shortcuts
;; people know from Windows and, with Cmd, from macOS.

;;; Code:

(require 'cl-lib)
(require 'cua-base)
(require 'delsel)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-state)
(require 'emacs-os-files)
(require 'emacs-os-workspaces)
(require 'emacs-os-media)

(defvar viper-inhibit-startup-message)
(defvar viper-expert-level)
(defvar viper-mode)
(declare-function viper-mode "viper")
(declare-function viper-go-away "viper")
(declare-function emacs-os-dashboard-open "emacs-os-dashboard")

(defconst emacs-os-keymap-profiles
  '((cua . "Windows and macOS") (emacs . "Emacs") (modal . "Vi"))
  "Keyboard profiles and what they are called.")

(defvar emacs-os-keymap-profile 'cua
  "Active keyboard profile, a key of `emacs-os-keymap-profiles'.")

(defconst emacs-os-shortcuts-sections
  '(("Essentials"
     ("C-k" "s-k" emacs-os-palette-open "Search files, apps and commands")
     ("C-c" "s-c" nil "Copy")
     ("C-x" "s-x" nil "Cut")
     ("C-v" "s-v" nil "Paste")
     ("C-S-v" "s-V" emacs-os-clipboard-open "Clipboard history" window)
     ("C-a" "s-a" mark-whole-buffer "Select all")
     ("C-z" "s-z" undo "Undo")
     ("C-y" "s-Z" undo-redo "Redo")
     ("C-f" "s-f" isearch-forward "Find")
     ("C-h" "M-s-f" query-replace "Replace")
     ("<escape>" "<escape>" emacs-os-smart-escape "Cancel, or close the drawer")
     ("M-<left>" "M-<left>" emacs-os-ui-back "Back"))
    ("Files"
     ("C-n" "s-n" emacs-os-notes-new "New note")
     ("C-o" "s-o" emacs-os-open-file "Open a file")
     ("C-p" "s-p" emacs-os-search-files "Search in the text of all files")
     ("C-s" "s-s" save-buffer "Save")
     ("C-S-s" "s-S" write-file "Save as" window)
     ("C-w" "s-w" emacs-os-close-current "Close")
     ("C-q" "s-q" save-buffers-kill-terminal "Quit"))
    ("Editor"
     ("C-/" "s-/" emacs-os-editor-toggle-comment "Comment lines" window)
     ("C-l" "s-l" emacs-os-editor-goto-line-col "Go to line")
     ("M-<f1>" "M-<f1>" emacs-os-editor-outline "Outline")
     ("M-<up>" "M-<up>" emacs-os-editor-expand-selection "Select more"))
    ("Windows and desktops"
     ("C-b" "s-b" emacs-os-sidebar-toggle "Show or hide the rail")
     ("C-<tab>" "C-<tab>" emacs-os-quick-switcher "Switch to another window" window)
     ("C-t" "s-t" emacs-os-new-workspace "New desktop")
     ("M-1" "s-1" emacs-os-desktop-by-key "Desktop 1 (to 8)")
     ("C-M-<left>" "C-M-<left>" emacs-os-tile-left "Left half")
     ("C-M-<right>" "C-M-<right>" emacs-os-tile-right "Right half")
     ("C-M-<up>" "C-M-<up>" emacs-os-tile-focus "Only this window")
     ("C-M-<down>" "C-M-<down>" emacs-os-tile-restore "Arrangement before")
     ("C-M-3" "C-M-3" emacs-os-tile-thirds "Three columns" window)
     ("C-M-4" "C-M-4" emacs-os-tile-quarters "Four quarters" window)
     ("<f11>" "C-s-f" emacs-os-toggle-fullscreen "Full screen" window))
    ("System"
     ("<f1>" "s-?" emacs-os-shortcuts-open "This list")
     ("C-," "s-," emacs-os-settings-open "Settings" window)
     ("C-M-a" "C-M-a" emacs-os-notifications-open "Notifications")
     ("C-M-c" "C-M-c" emacs-os-assistant-open "Assistant")
     ("C-=" "s-=" emacs-os-scale-increase "Larger" window)
     ("C--" "s--" emacs-os-scale-decrease "Smaller" window)
     ("C-0" "s-0" emacs-os-scale-reset "Normal size" window)
     ("C-<f11>" "C-<f11>" emacs-os-music-open "Music")
     ("S-<f11>" "S-<f11>" emacs-os-music-toggle "Play or pause")
     ("M-<f11>" "M-<f11>" emacs-os-music-next "Next track"))
    ("In every profile"
     ("C-c k" "C-c k" emacs-os-palette-open "Search")
     ("C-c h" "C-c h" emacs-os-dashboard-open "Home")
     ("C-c f" "C-c f" emacs-os-files-open "Files")
     ("C-c t" "C-c t" emacs-os-tasks-open "Tasks")
     ("C-c s" "C-c s" emacs-os-settings-open "Settings")))
  "Shortcuts: (KEY MAC-KEY COMMAND TEXT [window]).
The command is nil where a mode handles the key.  `window' marks keys that
terminals cannot send.")

(defconst emacs-os-keys--more
  '(("C-S-z" . undo-redo) ("C-S-p" . emacs-os-palette-open) ("s-P" . emacs-os-palette-open)
    ("s-c" . kill-ring-save) ("s-x" . kill-region) ("s-v" . yank)
    ("C-+" . emacs-os-scale-increase) ("s-+" . emacs-os-scale-increase) ("M-<f4>" . save-buffers-kill-terminal)
    ;; What terminals send for Ctrl+/ and the like.
    ("C-_" . emacs-os-editor-toggle-comment))
  "Further keys of the default profile, which the list does not mention.")

(defvar emacs-os-keys--originals nil
  "Alist of the keys that were changed and what they did before.")

(defun emacs-os-keys--bind (key command)
  "Let KEY run COMMAND everywhere, and remember what it did before."
  (unless (assoc key emacs-os-keys--originals)
    (push (cons key (keymap-global-lookup key)) emacs-os-keys--originals))
  (keymap-global-set key command))

(defun emacs-os-keys--restore ()
  "Give all changed keys back what they did before."
  (pcase-dolist (`(,key . ,command) emacs-os-keys--originals)
    (if command (keymap-global-set key command) (keymap-global-unset key)))
  (setq emacs-os-keys--originals nil))

(defun emacs-os-desktop-by-key ()
  "Switch to the desktop with the number of the key."
  (interactive)
  (emacs-os-switch-workspace (- (event-basic-type last-command-event) ?0)))

(defun emacs-os-open-file ()
  "Choose a file of the workspace and open it."
  (interactive)
  (when-let* ((file (emacs-os-files-pick "Open: ")))
    (emacs-os-open-enclave-file file)))

(defun emacs-os--kill-file ()
  "Close the current file or text; ask first if it has changes to save."
  (when (and buffer-file-name (buffer-modified-p))
    (pcase (emacs-os-ui-choose (format "Save the changes to %s? " (file-name-nondirectory buffer-file-name))
                               '(("Save" . save) ("Do not save" . discard)))
      ('save (save-buffer))
      ('discard (set-buffer-modified-p nil))))
  (kill-buffer (current-buffer)))

(defun emacs-os-close-current ()
  "Close this file, view, drawer or window."
  (interactive)
  (let ((window (selected-window)))
    (cond
     ((minibufferp) (abort-recursive-edit))
     ((eq (window-parameter window 'window-side) 'right) (emacs-os-ui-back))
     ((or (window-parameter window 'window-side) (window-parameter window 'emacs-os-companion))
      (select-window (emacs-os-ui-main-window)))
     ((not (derived-mode-p 'emacs-os-view-mode))
      (when (emacs-os--kill-file)
        (emacs-os-ui-visit (window-buffer (emacs-os-ui-main-window)))))
     ((cdr (seq-remove (lambda (w) (or (window-parameter w 'window-side) (window-parameter w 'emacs-os-companion)))
                       (window-list nil 'nomini)))
      (emacs-os-ui--close-companion window)
      (delete-window window))
     ((equal (buffer-name) "*Emacs OS Home*") (message "This is Home. Ctrl+Q quits."))
     (t (emacs-os-ui-back)))))

(defun emacs-os-smart-escape ()
  "Give up a prompt, a selection or a drawer."
  (interactive)
  (cond ((> (minibuffer-depth) 0) (abort-recursive-edit))
        ((use-region-p) (deactivate-mark))
        ((get-window-with-predicate (lambda (w) (eq (window-parameter w 'window-side) 'right)))
         (delete-window (get-window-with-predicate (lambda (w) (eq (window-parameter w 'window-side) 'right))))
         (select-window (emacs-os-ui-main-window)))
        (t (keyboard-quit))))

(defun emacs-os-keys--terminal-escape (_map)
  "Return the Escape key if it was pressed alone, else the prefix ESC."
  (if (and (equal (this-single-command-keys) [?\e]) (sit-for 0.05 t))
      [escape]
    emacs-os-keys--escape-map))

(defvar emacs-os-keys--escape-map nil "What terminals decode after ESC.")

(defun emacs-os-keys--setup-terminal ()
  "Tell the Escape key from sequences that start with it."
  (unless (or (display-graphic-p) emacs-os-keys--escape-map)
    (setq emacs-os-keys--escape-map (or (lookup-key input-decode-map [?\e]) (make-sparse-keymap)))
    (define-key input-decode-map [?\e]
                `(menu-item "" ,emacs-os-keys--escape-map :filter emacs-os-keys--terminal-escape))))

(defun emacs-os-apply-keymap-profile (profile)
  "Use keyboard PROFILE."
  (unless (assq profile emacs-os-keymap-profiles) (setq profile 'cua))
  (setq emacs-os-keymap-profile profile)
  (emacs-os-state-put 'keyboard profile)
  (emacs-os-keys--restore)
  (when (bound-and-true-p viper-mode) (viper-go-away))
  (cua-mode (if (eq profile 'cua) 1 -1))
  (delete-selection-mode (if (eq profile 'emacs) -1 1))
  (pcase-dolist (`(,section . ,rows) emacs-os-shortcuts-sections)
    (pcase-dolist (`(,key ,mac-key ,command . ,_) rows)
      (when (and command
                 (or (eq profile 'cua) (equal section "In every profile")
                     ;; Function keys and the keys with several modifiers do
                     ;; not get in the way of the other profiles.
                     (string-match-p "<f[0-9]+>\\|\\`C-M-\\|\\`C-<tab>" key)))
        (emacs-os-keys--bind key command)
        (when (string-match-p "s-" mac-key) (emacs-os-keys--bind mac-key command)))))
  (pcase profile
    ('cua
     (setq cua-keep-region-after-copy t shift-select-mode t)
     (pcase-dolist (`(,key . ,command) emacs-os-keys--more) (emacs-os-keys--bind key command))
     (dotimes (i 7)
       (emacs-os-keys--bind (format "M-%d" (+ i 2)) #'emacs-os-desktop-by-key)
       (emacs-os-keys--bind (format "s-%d" (+ i 2)) #'emacs-os-desktop-by-key))
     (keymap-set minibuffer-local-map "<escape>" #'abort-recursive-edit)
     (keymap-set isearch-mode-map "C-f" #'isearch-repeat-forward)
     (keymap-set isearch-mode-map "<escape>" #'isearch-abort)
     (emacs-os-keys--setup-terminal))
    ('modal
     ;; Viper asks whether it may start, unless this is set before it loads.
     (defvar viper-mode)
     (setq viper-mode t)
     (require 'viper)
     (setq viper-inhibit-startup-message t viper-expert-level 5)
     (viper-mode)))
  (force-mode-line-update t))

(defun emacs-os-select-keymap-profile (profile)
  "Choose keyboard PROFILE."
  (interactive (list (emacs-os-ui-choose "Keyboard: " (mapcar (lambda (p) (cons (cdr p) (car p))) emacs-os-keymap-profiles))))
  (emacs-os-apply-keymap-profile profile)
  (message "Keyboard: %s" (alist-get profile emacs-os-keymap-profiles)))

(defun emacs-os-keys-text (key)
  "Return how KEY, like C-S-v, is written on the keyboard."
  (let ((mac (eq system-type 'darwin)) (case-fold-search nil))
    (mapconcat
     (lambda (stroke)
       (let ((out "") (rest stroke))
         (while (string-match "\\`\\([CMSs]\\)-\\(.+\\)" rest)
           (setq out (concat out (pcase (match-string 1 rest)
                                   ("C" "Ctrl+") ("M" (if mac "Opt+" "Alt+")) ("S" "Shift+") ("s" "Cmd+")))
                 rest (match-string 2 rest)))
         (when (string-match-p "\\`[A-Z]\\'" rest) (setq out (concat out "Shift+")))
         (concat out (pcase rest
                       ("<escape>" "Esc") ("<left>" "Left") ("<right>" "Right") ("<up>" "Up") ("<down>" "Down") ("<tab>" "Tab")
                       (_ (upcase (string-trim rest "<" ">")))))))
     (split-string key " ") " ")))

(defun emacs-os-shortcuts-open ()
  "Show the keyboard shortcuts."
  (interactive)
  (emacs-os-ui-drawer "*Emacs OS Shortcuts*" #'emacs-os-shortcuts--render :width 50))

(defun emacs-os-shortcuts--render ()
  "Fill the list of shortcuts."
  (emacs-os-ui-insert-header 'keyboard "Keyboard shortcuts"
                             (format "Profile: %s" (alist-get emacs-os-keymap-profile emacs-os-keymap-profiles)))
  (emacs-os-ui-insert-pills
   (emacs-os-ui-pill "Close" nil #'emacs-os-ui-back :key "Esc"))
  (pcase-dolist (`(,section . ,rows) emacs-os-shortcuts-sections)
    (let ((shown (seq-filter
                  (lambda (row)
                    (and (or (display-graphic-p) (not (memq 'window row)))
                         ;; Only what works in this profile.
                         (or (eq emacs-os-keymap-profile 'cua)
                             (and (nth 2 row) (eq (keymap-global-lookup (car row)) (nth 2 row))))))
                  rows)))
      (when shown
        (emacs-os-ui-insert-heading section)
        (emacs-os-ui-insert-fields
         (mapcar (lambda (row)
                   (cons (nth 3 row)
                         (propertize (emacs-os-keys-text (nth (if (eq system-type 'darwin) 1 0) row)) 'face '(:weight semi-bold))))
                 shown)))))
  (insert "\n")
  (emacs-os-ui-insert-note "In lists: arrows move, Enter opens, Tab goes to the next button, q goes back."))

(provide 'emacs-os-keys)
;;; emacs-os-keys.el ends here
