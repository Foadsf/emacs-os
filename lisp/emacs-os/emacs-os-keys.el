;;; emacs-os-keys.el --- Intuitive Windows 10 & macOS keybindings + Emacs/Modal profiles -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Default `cua' profile matches Windows 10 and Apple macOS muscle memory
;; (both Ctrl and Cmd/Super bindings active out of the box), with 1-click
;; toggle to classic `emacs' or `modal' profiles.

;;; Code:

(require 'cua-base)
(require 'delsel)
(require 'emacs-os-theme)
(require 'emacs-os-workspaces)

(defvar emacs-os-keymap-profile 'cua
  "Active ergonomic keybinding profile: `cua' (Win10/macOS default), `emacs', or `modal'.")

(defconst emacs-os-shortcuts-sections
  '(("Essentials (Windows 10 & macOS)"
     ("Ctrl+K / Cmd+K"       . "Search & Command Palette (Spotlight)")
     ("Ctrl+C / Cmd+C"       . "Copy")
     ("Ctrl+X / Cmd+X"       . "Cut")
     ("Ctrl+V / Cmd+V"       . "Paste")
     ("Ctrl+Shift+V"         . "Clipboard History")
     ("Ctrl+A / Cmd+A"       . "Select All")
     ("Ctrl+Z / Cmd+Z"       . "Undo")
     ("Ctrl+Y / Cmd+Shift+Z" . "Redo")
     ("Ctrl+F / Cmd+F"       . "Find")
     ("Ctrl+H / Cmd+Opt+F"   . "Find & Replace")
     ("Esc"                  . "Cancel / Close Drawer"))
    ("Files, Tabs & Apps"
     ("Ctrl+N / Cmd+N"       . "New Note / Document")
     ("Ctrl+O / Cmd+O"       . "Open File")
     ("Ctrl+P / Cmd+P"       . "Quick Find Workspace File")
     ("Ctrl+S / Cmd+S"       . "Save")
     ("Ctrl+Shift+S"         . "Save As")
     ("Ctrl+W / Cmd+W"       . "Close Current Window / View")
     ("Ctrl+T / Cmd+T"       . "New Virtual Desktop")
     ("Ctrl+, / Cmd+,"       . "Settings")
     ("Ctrl+Q / Cmd+Q"       . "Quit Emacs OS"))
    ("Media, Docs, Editor & Display"
     ("Ctrl+B / Cmd+B"       . "Toggle Left Navigation Rail")
     ("Ctrl+F11 / S-F11"     . "Music Player / Play-Pause")
     ("Alt+F11"              . "Next Music Track")
     ("Ctrl+/"               . "Toggle Line / Region Comment")
     ("Ctrl+L"               . "Go to Line or Line:Col")
     ("Alt+F1"               . "Code Outline / Definitions")
     ("Alt+Up"               . "Expand Semantic Selection")
     ("Alt+1..8 / Cmd+1..8"  . "Switch Virtual Desktop 1..8")
     ("Ctrl+Tab"             . "Switch Open Window / App")
     ("Ctrl+Alt+Left/Right"  . "Tile Left / Right Halves")
     ("Ctrl+Alt+Up / Down"   . "Maximize / Restore Layout")
     ("Ctrl+Alt+3 / 4"       . "Tile Thirds / 2x2 Quarters")
     ("Ctrl+= / - / 0"       . "Zoom In / Out / Reset")
     ("F11 / Cmd+Ctrl+F"     . "Toggle Fullscreen")
     ("Ctrl+Alt+C"           . "Assistant Drawer")
     ("Ctrl+Alt+A"           . "Action Center")
     ("F1 / Ctrl+Alt+/"      . "Keyboard Shortcuts")))
  "Grouped canonical shortcuts reference.")

(defun emacs-os-close-current ()
  "Close the active window or return cleanly to Home Dashboard (Ctrl+W / Cmd+W)."
  (interactive)
  (let ((buf (current-buffer)))
    (cond
     ((window-parameter (selected-window) 'window-side)
      (delete-window (selected-window)))
     ((> (count-windows) 1)
      (delete-window (selected-window)))
     ((string= (buffer-name buf) "*Emacs OS Home*")
      (message "Already on Home Dashboard (use Ctrl+Q / Cmd+Q to quit)."))
     (t
      (when (kill-buffer buf)
        (when (fboundp 'emacs-os-dashboard-open)
          (emacs-os-dashboard-open)))))))

(defun emacs-os-smart-escape ()
  "Single-press Escape: abort prompt, clear selection, or close side drawer."
  (interactive)
  (cond
   ((minibuffer-window-active-p (selected-window))
    (abort-recursive-edit))
   ((use-region-p)
    (deactivate-mark))
   ((window-parameter (selected-window) 'window-side)
    (delete-window (selected-window)))
   (t
    (keyboard-quit))))

(defun emacs-os--bind-macos-super ()
  "Bind macOS Cmd (Super `s-') conventions so Mac users feel immediately at home."
  (global-set-key (kbd "s-c") #'kill-ring-save)
  (global-set-key (kbd "s-x") #'kill-region)
  (global-set-key (kbd "s-v") #'yank)
  (global-set-key (kbd "s-a") #'mark-whole-buffer)
  (global-set-key (kbd "s-z") #'undo)
  (global-set-key (kbd "s-Z") #'undo-redo)
  (global-set-key (kbd "s-s") #'save-buffer)
  (global-set-key (kbd "s-S") #'write-file)
  (global-set-key (kbd "s-o") #'find-file)
  (global-set-key (kbd "s-p") #'emacs-os-search-files)
  (global-set-key (kbd "s-n") #'emacs-os-notes-new)
  (global-set-key (kbd "s-w") #'emacs-os-close-current)
  (global-set-key (kbd "s-t") #'emacs-os-new-workspace)
  (global-set-key (kbd "s-f") #'isearch-forward)
  (global-set-key (kbd "M-s-f") #'query-replace)
  (global-set-key (kbd "s-k") #'emacs-os-palette-open)
  (global-set-key (kbd "s-b") #'emacs-os-sidebar-toggle)
  (global-set-key (kbd "s-/") #'emacs-os-editor-toggle-comment)
  (global-set-key (kbd "s-l") #'emacs-os-editor-goto-line-col)
  (global-set-key (kbd "s-P") #'emacs-os-palette-open)
  (global-set-key (kbd "s-,") #'emacs-os-settings-open)
  (global-set-key (kbd "s-q") #'save-buffers-kill-terminal)
  (global-set-key (kbd "s-=") #'emacs-os-scale-increase)
  (global-set-key (kbd "s--") #'emacs-os-scale-decrease)
  (global-set-key (kbd "s-0") #'emacs-os-scale-reset)
  (global-set-key (kbd "C-s-f") #'emacs-os-toggle-fullscreen)
  (global-set-key (kbd "s-?") #'emacs-os-shortcuts-open)
  (dotimes (i 8)
    (let ((n (1+ i)))
      (global-set-key (kbd (format "s-%d" n))
                      (lambda () (interactive) (emacs-os-switch-workspace n))))))

(defun emacs-os-apply-keymap-profile (profile)
  "Activate ergonomic keybinding PROFILE (`cua', `emacs', or `modal')."
  (setq emacs-os-keymap-profile profile)
  (pcase profile
    ('cua
     (cua-mode 1)
     (delete-selection-mode 1)
     (setq cua-keep-region-after-copy t
           cua-auto-tabify-rectangles nil
           shift-select-mode t)
     ;; Windows 10 & modern desktop standard Ctrl shortcuts
     (global-set-key (kbd "C-a") #'mark-whole-buffer)
     (global-set-key (kbd "C-z") #'undo)
     (global-set-key (kbd "C-y") #'undo-redo)
     (global-set-key (kbd "C-S-z") #'undo-redo)
     (global-set-key (kbd "C-s") #'save-buffer)
     (global-set-key (kbd "C-S-s") #'write-file)
     (global-set-key (kbd "C-o") #'find-file)
     (global-set-key (kbd "C-p") #'emacs-os-search-files)
     (global-set-key (kbd "C-n") #'emacs-os-notes-new)
     (global-set-key (kbd "C-w") #'emacs-os-close-current)
     (global-set-key (kbd "C-t") #'emacs-os-new-workspace)
     (global-set-key (kbd "C-f") #'isearch-forward)
     (global-set-key (kbd "C-h") #'query-replace)
     (global-set-key (kbd "C-k") #'emacs-os-palette-open)
     (global-set-key (kbd "C-b") #'emacs-os-sidebar-toggle)
     (global-set-key (kbd "C-/") #'emacs-os-editor-toggle-comment)
     (global-set-key (kbd "C-l") #'emacs-os-editor-goto-line-col)
     (global-set-key (kbd "C-,") #'emacs-os-settings-open)
     (global-set-key (kbd "C-q") #'save-buffers-kill-terminal)
     (global-set-key (kbd "M-<f4>") #'save-buffers-kill-terminal)
     (global-set-key (kbd "<escape>") #'emacs-os-smart-escape)
     (define-key minibuffer-local-map (kbd "<escape>") #'abort-recursive-edit)
     (define-key minibuffer-local-ns-map (kbd "<escape>") #'abort-recursive-edit)
     (define-key minibuffer-local-completion-map (kbd "<escape>") #'abort-recursive-edit)
     (define-key minibuffer-local-must-match-map (kbd "<escape>") #'abort-recursive-edit)
     (define-key isearch-mode-map (kbd "C-f") #'isearch-repeat-forward)
     (define-key isearch-mode-map (kbd "<escape>") #'isearch-abort)
     (emacs-os--bind-macos-super))
    ('emacs
     (cua-mode -1)
     (delete-selection-mode -1)
     (global-set-key (kbd "C-a") #'move-beginning-of-line)
     (global-set-key (kbd "C-z") #'suspend-frame)
     (global-set-key (kbd "C-y") #'yank)
     (global-set-key (kbd "C-s") #'isearch-forward)
     (global-set-key (kbd "C-o") #'open-line)
     (global-set-key (kbd "C-p") #'previous-line)
     (global-set-key (kbd "C-n") #'next-line)
     (global-set-key (kbd "C-w") #'kill-region)
     (global-set-key (kbd "C-t") #'transpose-chars)
     (global-set-key (kbd "C-f") #'forward-char)
     (global-set-key (kbd "C-h") help-map)
     (global-set-key (kbd "C-k") #'kill-line)
     (global-set-key (kbd "C-q") #'quoted-insert))
    ('modal
     (cua-mode -1)
     (delete-selection-mode 1)
     (global-set-key (kbd "C-k") #'emacs-os-palette-open)
     (global-set-key (kbd "C-b") #'emacs-os-sidebar-toggle)
     (global-set-key (kbd "C-/") #'emacs-os-editor-toggle-comment)
     (global-set-key (kbd "C-l") #'emacs-os-editor-goto-line-col)
     (emacs-os--bind-macos-super)))

  ;; Universal OS-level bindings available across all profiles (GUI + TUI safe)
  (global-set-key (kbd "C-c k") #'emacs-os-palette-open)
  (global-set-key (kbd "C-c h") #'emacs-os-dashboard-open)
  (global-set-key (kbd "C-c f") #'emacs-os-files-open)
  (global-set-key (kbd "C-c t") #'emacs-os-tasks-open)
  (global-set-key (kbd "C-M-c") #'emacs-os-assistant-open)
  (global-set-key (kbd "C-M-a") #'emacs-os-notifications-open)
  (global-set-key (kbd "C-M-/") #'emacs-os-shortcuts-open)
  (global-set-key (kbd "<f1>") #'emacs-os-shortcuts-open)
  (global-set-key (kbd "M-<f1>") #'emacs-os-editor-outline)
  (global-set-key (kbd "M-<up>") #'emacs-os-editor-expand-selection)
  (global-set-key (kbd "C-<f11>") #'emacs-os-music-open)
  (global-set-key (kbd "S-<f11>") #'emacs-os-music-toggle)
  (global-set-key (kbd "M-<f11>") #'emacs-os-music-next)
  (global-set-key (kbd "C-S-v") #'emacs-os-clipboard-open)
  (global-set-key (kbd "C-S-p") #'emacs-os-palette-open)
  (global-set-key (kbd "<C-tab>") #'emacs-os-quick-switcher)
  (global-set-key (kbd "<f11>") #'emacs-os-toggle-fullscreen)
  (global-set-key (kbd "C-M-<left>") #'emacs-os-tile-halves)
  (global-set-key (kbd "C-M-<right>") #'emacs-os-tile-halves)
  (global-set-key (kbd "C-M-<up>") #'emacs-os-tile-focus)
  (global-set-key (kbd "C-M-<down>") #'emacs-os-tile-restore)
  (global-set-key (kbd "C-M-3") #'emacs-os-tile-thirds)
  (global-set-key (kbd "C-M-4") #'emacs-os-tile-quarters)
  (global-set-key (kbd "C-=") #'emacs-os-scale-increase)
  (global-set-key (kbd "C--") #'emacs-os-scale-decrease)
  (global-set-key (kbd "C-0") #'emacs-os-scale-reset)
  (dotimes (i 8)
    (let ((n (1+ i)))
      (global-set-key (kbd (format "M-%d" n))
                      (lambda () (interactive) (emacs-os-switch-workspace n)))))
  (force-mode-line-update t))

(defun emacs-os-select-keymap-profile (profile)
  "Interactively switch keybinding profile."
  (interactive
   (list (intern (completing-read "Keybinding profile (cua = Win10/macOS, emacs, modal): "
                                  '("cua" "emacs" "modal") nil t))))
  (emacs-os-apply-keymap-profile profile)
  (message "Keybinding profile: %s" profile))

(defun emacs-os-shortcuts-open ()
  "Display the clean, grouped Keyboard Shortcuts cheat sheet."
  (interactive)
  (let ((buf (get-buffer-create "*Emacs OS Shortcuts*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (setq-local header-line-format nil)
        (erase-buffer)
        (insert (propertize "\n  Keyboard Shortcuts\n" 'face 'emacs-os-title-face))
        (insert (propertize (format "  Profile: %s   (press Esc or q to close)\n\n"
                                    (if (eq emacs-os-keymap-profile 'cua)
                                        "Windows 10 / macOS (CUA)"
                                      (symbol-name emacs-os-keymap-profile)))
                            'face 'emacs-os-muted-face))
        (dolist (sec emacs-os-shortcuts-sections)
          (insert (propertize (format "  %s\n" (car sec)) 'face 'emacs-os-subtitle-face))
          (dolist (row (cdr sec))
            (insert "    "
                    (propertize (format "%-22s" (car row)) 'face 'emacs-os-kbd-face)
                    "  "
                    (cdr row) "\n"))
          (insert "\n"))
        (goto-char (point-min))))
    (display-buffer-in-side-window buf '((side . right) (window-width . 58)))))

(provide 'emacs-os-keys)
;;; emacs-os-keys.el ends here
