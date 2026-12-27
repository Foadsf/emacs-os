;;; emacs-os-theme.el --- Aesthetic GUI and TUI theme engine for Emacs OS -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Provides cohesive light, dark, nordic, and high-contrast palettes,
;; Night Light warm-tint shifting, display scaling, and crisp GUI/TUI chrome.

;;; Code:

(require 'cl-lib)
(require 'hl-line)

(defgroup emacs-os-theme nil
  "Visual appearance and theme settings for Emacs OS."
  :group 'emacs-os)

(defvar emacs-os-current-theme 'obsidian
  "Active Emacs OS theme symbol: `obsidian', `alabaster', `nordic', or `high-contrast'.")

(defvar emacs-os-night-light-enabled nil
  "Non-nil when warm Night Light color shift is active.")

(defvar emacs-os-scale-step 0
  "Current display scale offset in steps (-4 to +8).")

(defconst emacs-os-palettes
  '((obsidian
     . ((bg . "#0f141c") (bg-alt . "#161d29") (surface . "#1c2534")
        (border . "#2c384d") (fg . "#e6edf3") (muted . "#8b949e")
        (accent . "#58a6ff") (accent-fg . "#0b111a") (teal . "#2dd4bf")
        (success . "#3fb950") (warning . "#d29922") (danger . "#f85149")
        (selection . "#22344d") (night-bg . "#171410") (night-fg . "#f2e5d0")))
    (alabaster
     . ((bg . "#f7f6f2") (bg-alt . "#eeece6") (surface . "#ffffff")
        (border . "#d4d0c5") (fg . "#1b2430") (muted . "#5b6e82")
        (accent . "#123a63") (accent-fg . "#ffffff") (teal . "#0c7a6b")
        (success . "#1a7f37") (warning . "#b86e18") (danger . "#cf222e")
        (selection . "#dbe8f5") (night-bg . "#f6efe2") (night-fg . "#2d2217")))
    (nordic
     . ((bg . "#1b212c") (bg-alt . "#232b38") (surface . "#2a3444")
        (border . "#3b475c") (fg . "#eceff4") (muted . "#9aa5b8")
        (accent . "#88c0d0") (accent-fg . "#161c26") (teal . "#8fbcbb")
        (success . "#a3be8c") (warning . "#ebcb8b") (danger . "#bf616a")
        (selection . "#334257") (night-bg . "#211e18") (night-fg . "#f3e8d7")))
    (high-contrast
     . ((bg . "#000000") (bg-alt . "#111111") (surface . "#181818")
        (border . "#ffffff") (fg . "#ffffff") (muted . "#cccccc")
        (accent . "#00ffff") (accent-fg . "#000000") (teal . "#00ff99")
        (success . "#00ff00") (warning . "#ffff00") (danger . "#ff5555")
        (selection . "#333366") (night-bg . "#0c0a00") (night-fg . "#fff3cc"))))
  "Semantic color palettes for Emacs OS themes.")

(defface emacs-os-title-face '((t :weight bold :height 1.35))
  "Face for view headlines." :group 'emacs-os-theme)
(defface emacs-os-subtitle-face '((t :weight semi-bold :height 1.05))
  "Face for section subtitles." :group 'emacs-os-theme)
(defface emacs-os-card-face '((t :extend t))
  "Face for dashboard widget cards." :group 'emacs-os-theme)
(defface emacs-os-card-header-face '((t :weight bold))
  "Face for widget card headers." :group 'emacs-os-theme)
(defface emacs-os-accent-face '((t :weight bold))
  "Face for primary accents." :group 'emacs-os-theme)
(defface emacs-os-muted-face '((t :slant normal))
  "Face for secondary metadata." :group 'emacs-os-theme)
(defface emacs-os-success-face '((t :weight bold))
  "Face for positive status badges." :group 'emacs-os-theme)
(defface emacs-os-warning-face '((t :weight bold))
  "Face for warnings." :group 'emacs-os-theme)
(defface emacs-os-danger-face '((t :weight bold))
  "Face for errors and destructive actions." :group 'emacs-os-theme)
(defface emacs-os-button-face '((t :weight semi-bold))
  "Face for interactive clickable pills." :group 'emacs-os-theme)
(defface emacs-os-kbd-face '((t :weight bold))
  "Face for keyboard shortcut badges." :group 'emacs-os-theme)
(defface emacs-os-bar-face '((t :extend t))
  "Face for top workspace bar." :group 'emacs-os-theme)
(defface emacs-os-bar-active-face '((t :weight bold))
  "Face for active workspace tab pill." :group 'emacs-os-theme)

(defun emacs-os-palette (&optional theme)
  "Return palette alist for THEME (defaults to `emacs-os-current-theme')."
  (or (alist-get (or theme emacs-os-current-theme) emacs-os-palettes)
      (alist-get 'obsidian emacs-os-palettes)))

(defun emacs-os-color (key)
  "Lookup semantic color KEY in the active palette."
  (alist-get key (emacs-os-palette)))

(defun emacs-os-apply-theme (&optional theme)
  "Apply THEME (or active theme) across both GUI and TUI frames."
  (interactive
   (list (intern (completing-read "Emacs OS Theme: "
                                  '("obsidian" "alabaster" "nordic" "high-contrast")
                                  nil t))))
  (when theme
    (setq emacs-os-current-theme theme))
  (let* ((p (emacs-os-palette))
         (bg (if emacs-os-night-light-enabled (alist-get 'night-bg p) (alist-get 'bg p)))
         (fg (if emacs-os-night-light-enabled (alist-get 'night-fg p) (alist-get 'fg p)))
         (bg-alt (alist-get 'bg-alt p))
         (surface (alist-get 'surface p))
         (border (alist-get 'border p))
         (muted (alist-get 'muted p))
         (accent (alist-get 'accent p))
         (accent-fg (alist-get 'accent-fg p))
         (teal (alist-get 'teal p))
         (success (alist-get 'success p))
         (warning (alist-get 'warning p))
         (danger (alist-get 'danger p))
         (sel (alist-get 'selection p)))
    (set-face-attribute 'default nil :background bg :foreground fg)
    (set-face-attribute 'fringe nil :background bg :foreground muted)
    (set-face-attribute 'cursor nil :background accent)
    (set-face-attribute 'region nil :background sel :extend t)
    (when (facep 'hl-line)
      (set-face-attribute 'hl-line nil :background bg-alt :extend t))
    (set-face-attribute 'vertical-border nil :foreground border)
    (when (facep 'window-divider)
      (set-face-attribute 'window-divider nil :foreground border)
      (set-face-attribute 'window-divider-first-pixel nil :foreground border)
      (set-face-attribute 'window-divider-last-pixel nil :foreground border))
    (set-face-attribute 'mode-line nil
                        :background bg-alt :foreground fg
                        :box `(:line-width (4 . 4) :color ,bg-alt))
    (set-face-attribute 'mode-line-inactive nil
                        :background bg :foreground muted
                        :box `(:line-width (4 . 4) :color ,bg))
    (set-face-attribute 'header-line nil
                        :background bg-alt :foreground fg
                        :box `(:line-width (6 . 4) :color ,bg-alt))
    (when (facep 'tab-bar)
      (set-face-attribute 'tab-bar nil :background bg-alt :foreground muted :box nil)
      (set-face-attribute 'tab-bar-tab nil
                          :background accent :foreground accent-fg :weight 'bold
                          :box `(:line-width (6 . 3) :color ,accent))
      (set-face-attribute 'tab-bar-tab-inactive nil
                          :background surface :foreground fg
                          :box `(:line-width (6 . 3) :color ,surface)))
    (set-face-attribute 'minibuffer-prompt nil :foreground accent :weight 'bold)
    (set-face-attribute 'link nil :foreground accent :underline t)
    (set-face-attribute 'emacs-os-title-face nil :foreground fg :weight 'bold :height 1.35)
    (set-face-attribute 'emacs-os-subtitle-face nil :foreground teal :weight 'semi-bold)
    (set-face-attribute 'emacs-os-card-face nil :background surface :foreground fg :extend t)
    (set-face-attribute 'emacs-os-card-header-face nil :background surface :foreground accent :weight 'bold)
    (set-face-attribute 'emacs-os-accent-face nil :foreground accent :weight 'bold)
    (set-face-attribute 'emacs-os-muted-face nil :foreground muted)
    (set-face-attribute 'emacs-os-success-face nil :foreground success :weight 'bold)
    (set-face-attribute 'emacs-os-warning-face nil :foreground warning :weight 'bold)
    (set-face-attribute 'emacs-os-danger-face nil :foreground danger :weight 'bold)
    (set-face-attribute 'emacs-os-button-face nil
                        :background surface :foreground accent :weight 'semi-bold
                        :box `(:line-width (4 . 2) :color ,border))
    (set-face-attribute 'emacs-os-kbd-face nil
                        :background bg-alt :foreground teal :weight 'bold
                        :box `(:line-width (2 . 1) :color ,border))
    (set-face-attribute 'emacs-os-bar-face nil :background bg-alt :foreground fg :extend t)
    (set-face-attribute 'emacs-os-bar-active-face nil :background accent :foreground accent-fg :weight 'bold)))

(defun emacs-os-cycle-theme ()
  "Cycle through available Emacs OS themes."
  (interactive)
  (let* ((order '(obsidian alabaster nordic high-contrast))
         (idx (or (cl-position emacs-os-current-theme order) 0))
         (next (nth (mod (1+ idx) (length order)) order)))
    (emacs-os-apply-theme next)
    (message "Emacs OS theme: %s" next)))

(defun emacs-os-toggle-night-light ()
  "Toggle warm Night Light color filter."
  (interactive)
  (setq emacs-os-night-light-enabled (not emacs-os-night-light-enabled))
  (emacs-os-apply-theme)
  (message "Night Light: %s" (if emacs-os-night-light-enabled "ON" "OFF")))

(defun emacs-os-scale-adjust (delta)
  "Adjust global GUI text scale by DELTA steps (0 resets)."
  (interactive "nScale delta: ")
  (setq emacs-os-scale-step
        (if (= delta 0) 0 (max -4 (min 8 (+ emacs-os-scale-step delta)))))
  (when (display-graphic-p)
    (let ((base 110))
      (set-face-attribute 'default nil :height (+ base (* emacs-os-scale-step 12)))))
  (message "Display scale: %d%%" (+ 100 (* emacs-os-scale-step 10))))

(defun emacs-os-scale-increase () (interactive) (emacs-os-scale-adjust 1))
(defun emacs-os-scale-decrease () (interactive) (emacs-os-scale-adjust -1))
(defun emacs-os-scale-reset () (interactive) (emacs-os-scale-adjust 0))

(defun emacs-os--apply-modern-typography ()
  "Select a crisp modern monospace font when running in GUI frames."
  (when (display-graphic-p)
    (let ((preferred '("Cascadia Code" "JetBrains Mono" "Fira Code" "SF Mono"
                       "IBM Plex Mono" "Consolas" "DejaVu Sans Mono")))
      (when-let ((font (cl-find-if (lambda (f) (find-font (font-spec :name f))) preferred)))
        (set-face-attribute 'default nil :family font :height 112)))
    (setq-default line-spacing 0.16)
    (modify-all-frames-parameters '((internal-border-width . 14)
                                    (left-fringe . 8)
                                    (right-fringe . 8)))))

(defun emacs-os-configure-chrome ()
  "Configure clean, clutter-free chrome for both GUI and TUI frames."
  (when (fboundp 'tool-bar-mode) (tool-bar-mode -1))
  (when (fboundp 'scroll-bar-mode) (scroll-bar-mode -1))
  (when (fboundp 'menu-bar-mode) (menu-bar-mode -1))
  (setq inhibit-startup-screen t
        inhibit-startup-message t
        inhibit-startup-echo-area-message t
        ring-bell-function #'ignore
        use-short-answers t
        frame-title-format '("Emacs OS  -  %b")
        window-divider-default-places t
        window-divider-default-right-width 2
        window-divider-default-bottom-width 2)
  (when (fboundp 'window-divider-mode) (window-divider-mode 1))
  (when (and (display-graphic-p) (fboundp 'pixel-scroll-precision-mode))
    (pixel-scroll-precision-mode 1))
  (emacs-os--apply-modern-typography)
  (unless (display-graphic-p)
    (when (fboundp 'xterm-mouse-mode) (xterm-mouse-mode 1))
    ;; Crisp Unicode vertical separator in TUI frames.
    (unless standard-display-table
      (setq standard-display-table (make-display-table)))
    (set-display-table-slot standard-display-table 'vertical-border (make-glyph-code ?│)))
  (emacs-os-apply-theme))

(provide 'emacs-os-theme)
;;; emacs-os-theme.el ends here
