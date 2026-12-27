;;; emacs-os-theme.el --- Minimal, refined GUI and TUI theme engine for Emacs OS -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Cohesive light, dark, nordic, and high-contrast palettes with clean visual
;; hierarchy, Night Light warm-tint shifting, display scaling, smooth scrolling,
;; native right-click context menus, and clutter-free GUI/TUI chrome.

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
     . ((bg . "#0d1117") (bg-alt . "#131922") (surface . "#171f2b")
        (border . "#263244") (fg . "#e6edf3") (muted . "#7d8896")
        (accent . "#6cb6ff") (accent-fg . "#0b1017") (teal . "#39d0c0")
        (success . "#3fb950") (warning . "#d29922") (danger . "#f85149")
        (selection . "#1f3552") (night-bg . "#16130f") (night-fg . "#f2e5d0")))
    (alabaster
     . ((bg . "#faf9f5") (bg-alt . "#f1efe9") (surface . "#ffffff")
        (border . "#dcd8ce") (fg . "#1a222d") (muted . "#637282")
        (accent . "#14497a") (accent-fg . "#ffffff") (teal . "#0c7a6b")
        (success . "#1a7f37") (warning . "#b86e18") (danger . "#cf222e")
        (selection . "#dce9f8") (night-bg . "#f6efe2") (night-fg . "#2d2217")))
    (nordic
     . ((bg . "#1a202b") (bg-alt . "#212936") (surface . "#273142")
        (border . "#374459") (fg . "#eceff4") (muted . "#919db0")
        (accent . "#88c0d0") (accent-fg . "#161c26") (teal . "#8fbcbb")
        (success . "#a3be8c") (warning . "#ebcb8b") (danger . "#bf616a")
        (selection . "#314157") (night-bg . "#211e18") (night-fg . "#f3e8d7")))
    (high-contrast
     . ((bg . "#000000") (bg-alt . "#0f0f0f") (surface . "#161616")
        (border . "#ffffff") (fg . "#ffffff") (muted . "#cccccc")
        (accent . "#00ffff") (accent-fg . "#000000") (teal . "#00ff99")
        (success . "#00ff00") (warning . "#ffff00") (danger . "#ff5555")
        (selection . "#333366") (night-bg . "#0c0a00") (night-fg . "#fff3cc"))))
  "Semantic color palettes for Emacs OS themes.")

(defface emacs-os-title-face '((t :weight semi-bold :height 1.45))
  "Face for view headlines." :group 'emacs-os-theme)
(defface emacs-os-subtitle-face '((t :weight semi-bold :height 1.0))
  "Face for section subtitles." :group 'emacs-os-theme)
(defface emacs-os-card-face '((t :extend nil))
  "Face for dashboard card body text." :group 'emacs-os-theme)
(defface emacs-os-card-header-face '((t :weight semi-bold))
  "Face for widget card headers." :group 'emacs-os-theme)
(defface emacs-os-card-border-face '((t :slant normal))
  "Face for crisp card borders." :group 'emacs-os-theme)
(defface emacs-os-accent-face '((t :weight semi-bold))
  "Face for primary accents." :group 'emacs-os-theme)
(defface emacs-os-muted-face '((t :slant normal))
  "Face for secondary metadata." :group 'emacs-os-theme)
(defface emacs-os-success-face '((t :weight semi-bold))
  "Face for positive status badges." :group 'emacs-os-theme)
(defface emacs-os-warning-face '((t :weight semi-bold))
  "Face for warnings." :group 'emacs-os-theme)
(defface emacs-os-danger-face '((t :weight semi-bold))
  "Face for errors and destructive actions." :group 'emacs-os-theme)
(defface emacs-os-button-face '((t :weight normal))
  "Face for subtle interactive pills." :group 'emacs-os-theme)
(defface emacs-os-search-face '((t :weight normal))
  "Face for Spotlight search bar pill." :group 'emacs-os-theme)
(defface emacs-os-kbd-face '((t :weight semi-bold))
  "Face for keyboard shortcut badges." :group 'emacs-os-theme)
(defface emacs-os-bar-face '((t :extend t))
  "Face for top workspace bar." :group 'emacs-os-theme)
(defface emacs-os-bar-active-face '((t :weight semi-bold))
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
   (list (intern (completing-read "Theme: "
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
    (set-face-attribute 'fringe nil :background bg :foreground bg)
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
                        :box `(:line-width (6 . 5) :color ,bg-alt))
    (set-face-attribute 'mode-line-inactive nil
                        :background bg :foreground muted
                        :box `(:line-width (6 . 5) :color ,bg))
    (set-face-attribute 'header-line nil
                        :background bg-alt :foreground fg
                        :box `(:line-width (6 . 5) :color ,bg-alt))
    (when (facep 'tab-bar)
      (set-face-attribute 'tab-bar nil :background bg-alt :foreground muted :box nil)
      (set-face-attribute 'tab-bar-tab nil
                          :background surface :foreground fg :weight 'semi-bold
                          :box `(:line-width (8 . 4) :color ,surface))
      (set-face-attribute 'tab-bar-tab-inactive nil
                          :background bg-alt :foreground muted
                          :box `(:line-width (8 . 4) :color ,bg-alt)))
    (set-face-attribute 'minibuffer-prompt nil :foreground accent :weight 'semi-bold)
    (set-face-attribute 'link nil :foreground accent :underline nil)
    (set-face-attribute 'emacs-os-title-face nil :foreground fg :weight 'semi-bold :height 1.45)
    (set-face-attribute 'emacs-os-subtitle-face nil :foreground teal :weight 'semi-bold)
    (set-face-attribute 'emacs-os-card-face nil :background bg :foreground fg)
    (set-face-attribute 'emacs-os-card-header-face nil :background bg :foreground accent :weight 'semi-bold)
    (set-face-attribute 'emacs-os-card-border-face nil :background bg :foreground border)
    (set-face-attribute 'emacs-os-accent-face nil :foreground accent :weight 'semi-bold)
    (set-face-attribute 'emacs-os-muted-face nil :foreground muted)
    (set-face-attribute 'emacs-os-success-face nil :foreground success :weight 'semi-bold)
    (set-face-attribute 'emacs-os-warning-face nil :foreground warning :weight 'semi-bold)
    (set-face-attribute 'emacs-os-danger-face nil :foreground danger :weight 'semi-bold)
    (set-face-attribute 'emacs-os-button-face nil
                        :background surface :foreground fg :weight 'normal
                        :box `(:line-width (6 . 3) :color ,border))
    (set-face-attribute 'emacs-os-search-face nil
                        :background surface :foreground muted :weight 'normal
                        :box `(:line-width (8 . 4) :color ,border))
    (set-face-attribute 'emacs-os-kbd-face nil
                        :background bg-alt :foreground accent :weight 'semi-bold
                        :box `(:line-width (3 . 1) :color ,border))
    (set-face-attribute 'emacs-os-bar-face nil :background bg-alt :foreground fg :extend t)
    (set-face-attribute 'emacs-os-bar-active-face nil :background accent :foreground accent-fg :weight 'semi-bold)))

(defun emacs-os-cycle-theme ()
  "Cycle through available Emacs OS themes."
  (interactive)
  (let* ((order '(obsidian alabaster nordic high-contrast))
         (idx (or (cl-position emacs-os-current-theme order) 0))
         (next (nth (mod (1+ idx) (length order)) order)))
    (emacs-os-apply-theme next)
    (when (get-buffer "*Emacs OS Home*")
      (when (fboundp 'emacs-os-dashboard-render)
        (emacs-os-dashboard-render)))
    (message "Theme: %s" next)))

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
    (let ((base 112))
      (set-face-attribute 'default nil :height (+ base (* emacs-os-scale-step 12)))))
  (message "Display scale: %d%%" (+ 100 (* emacs-os-scale-step 10))))

(defun emacs-os-scale-increase () (interactive) (emacs-os-scale-adjust 1))
(defun emacs-os-scale-decrease () (interactive) (emacs-os-scale-adjust -1))
(defun emacs-os-scale-reset () (interactive) (emacs-os-scale-adjust 0))

(defun emacs-os--apply-modern-typography ()
  "Select a crisp modern monospace font and clean frame sizing in GUI frames."
  (when (display-graphic-p)
    (let ((preferred '("Cascadia Mono" "Cascadia Code" "SF Mono" "JetBrains Mono"
                       "IBM Plex Mono" "Fira Code" "Consolas" "DejaVu Sans Mono")))
      (when-let ((font (cl-find-if (lambda (f) (find-font (font-spec :name f))) preferred)))
        (set-face-attribute 'default nil :family font :height 104)))
    (setq-default line-spacing 0.15
                  cursor-type '(bar . 2))
    (modify-all-frames-parameters '((internal-border-width . 14)
                                    (left-fringe . 6)
                                    (right-fringe . 6)))
    (when (< (frame-width) 94)
      (set-frame-size (selected-frame) 96 32))))

(defun emacs-os-configure-chrome ()
  "Configure calm, clutter-free chrome and natural mouse/scroll UX for GUI and TUI."
  (when (fboundp 'tool-bar-mode) (tool-bar-mode -1))
  (when (fboundp 'scroll-bar-mode) (scroll-bar-mode -1))
  (when (fboundp 'menu-bar-mode) (menu-bar-mode -1))
  (when (and (display-graphic-p) (fboundp 'context-menu-mode))
    (context-menu-mode 1))
  (when (fboundp 'fido-vertical-mode)
    (setq icomplete-prospects-height 10)
    (fido-vertical-mode 1))
  (setq inhibit-startup-screen t
        inhibit-startup-message t
        inhibit-startup-echo-area-message t
        ring-bell-function #'ignore
        use-short-answers t
        scroll-conservatively 101
        scroll-margin 2
        mouse-wheel-progressive-speed nil
        frame-title-format '("Emacs OS")
        window-divider-default-places t
        window-divider-default-right-width 1
        window-divider-default-bottom-width 1)
  (when (fboundp 'window-divider-mode) (window-divider-mode 1))
  (when (and (display-graphic-p) (fboundp 'pixel-scroll-precision-mode))
    (pixel-scroll-precision-mode 1))
  (emacs-os--apply-modern-typography)
  (unless (display-graphic-p)
    (when (fboundp 'xterm-mouse-mode) (xterm-mouse-mode 1))
    (unless standard-display-table
      (setq standard-display-table (make-display-table)))
    (set-display-table-slot standard-display-table 'vertical-border (make-glyph-code ?│)))
  (emacs-os-apply-theme))

(provide 'emacs-os-theme)
;;; emacs-os-theme.el ends here
