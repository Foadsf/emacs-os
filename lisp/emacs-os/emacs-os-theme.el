;;; emacs-os-theme.el --- Flagship Night Watch & Paper Chart GUI/TUI theme engine -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Cohesive WCAG-AA palettes (Obsidian Night Watch, Alabaster Paper Chart,
;; Nordic Slate, High Contrast) with proportional sans-serif UI typography
;; in GUI mode, crisp monospace for code/terminal, Night Light shift, display
;; scaling, smooth precision scrolling, and zero visual clutter.

;;; Code:

(require 'cl-lib)
(require 'hl-line)

(defgroup emacs-os-theme nil
  "Visual appearance and theme settings for Emacs OS."
  :group 'emacs-os)

(defvar emacs-os-current-theme 'obsidian
  "Active Emacs OS theme: `obsidian', `alabaster', `nordic', or `high-contrast'.")

(defvar emacs-os-night-light-enabled nil
  "Non-nil when warm Night Light color shift is active.")

(defvar emacs-os-scale-step 0
  "Current display scale offset in steps (-4 to +8).")

(defvar emacs-os-ui-font-family nil
  "Detected proportional sans-serif font family for GUI UI chrome.")

(defvar emacs-os-mono-font-family nil
  "Detected monospace font family for code, terminal, and shortcut badges.")

(defconst emacs-os-palettes
  '((obsidian
     . ((bg . "#0b121b") (bg-alt . "#101926") (surface . "#152030")
        (surface-hi . "#1c2b40") (border . "#243244") (fg . "#e6edf3")
        (muted . "#8797ab") (accent . "#6cb6ff") (accent-fg . "#0b121b")
        (amber . "#e5b54f") (amber-fg . "#111824")
        (teal . "#39d0c0") (coral . "#e88388")
        (success . "#3fb950") (warning . "#e5b54f") (danger . "#f85149")
        (selection . "#1e3552") (night-bg . "#15120e") (night-fg . "#f2e5d0")))
    (alabaster
     . ((bg . "#f6f5f0") (bg-alt . "#eceae2") (surface . "#ffffff")
        (surface-hi . "#e5e9f0") (border . "#d5d1c5") (fg . "#16202c")
        (muted . "#5f6e80") (accent . "#15548f") (accent-fg . "#ffffff")
        (amber . "#c88317") (amber-fg . "#ffffff")
        (teal . "#0c7a6b") (coral . "#c94c52")
        (success . "#1a7f37") (warning . "#b86e18") (danger . "#cf222e")
        (selection . "#d7e6f7") (night-bg . "#f6efe2") (night-fg . "#2d2217")))
    (nordic
     . ((bg . "#191f2a") (bg-alt . "#202836") (surface . "#273142")
        (surface-hi . "#313d52") (border . "#39465c") (fg . "#eceff4")
        (muted . "#93a0b4") (accent . "#88c0d0") (accent-fg . "#161c26")
        (amber . "#ebcb8b") (amber-fg . "#191f2a")
        (teal . "#8fbcbb") (coral . "#d08770")
        (success . "#a3be8c") (warning . "#ebcb8b") (danger . "#bf616a")
        (selection . "#314157") (night-bg . "#211e18") (night-fg . "#f3e8d7")))
    (high-contrast
     . ((bg . "#000000") (bg-alt . "#0e0e0e") (surface . "#181818")
        (surface-hi . "#262626") (border . "#ffffff") (fg . "#ffffff")
        (muted . "#d0d0d0") (accent . "#00ffff") (accent-fg . "#000000")
        (amber . "#ffd700") (amber-fg . "#000000")
        (teal . "#00ff99") (coral . "#ff7788")
        (success . "#00ff00") (warning . "#ffff00") (danger . "#ff5555")
        (selection . "#2e3d70") (night-bg . "#0c0a00") (night-fg . "#fff3cc"))))
  "Semantic color palettes for Emacs OS themes.")

(defface emacs-os-title-face '((t :weight semi-bold :height 1.55))
  "Face for view headlines." :group 'emacs-os-theme)
(defface emacs-os-subtitle-face '((t :weight semi-bold :height 1.05))
  "Face for section subtitles." :group 'emacs-os-theme)
(defface emacs-os-card-face '((t :extend nil))
  "Face for dashboard card body text." :group 'emacs-os-theme)
(defface emacs-os-card-header-face '((t :weight semi-bold))
  "Face for widget card headers." :group 'emacs-os-theme)
(defface emacs-os-card-border-face '((t :slant normal))
  "Face for crisp card borders in TUI." :group 'emacs-os-theme)
(defface emacs-os-accent-face '((t :weight semi-bold))
  "Face for primary accents." :group 'emacs-os-theme)
(defface emacs-os-amber-face '((t :weight semi-bold))
  "Face for warm amber focus highlights." :group 'emacs-os-theme)
(defface emacs-os-active-row-face '((t :weight semi-bold :extend t))
  "Face for Night Watch amber active selection row." :group 'emacs-os-theme)
(defface emacs-os-sidebar-face '((t :extend t))
  "Face for elevated left navigation rail." :group 'emacs-os-theme)
(defface emacs-os-sidebar-active-face '((t :weight semi-bold :extend t))
  "Face for active item in left navigation rail." :group 'emacs-os-theme)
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
(defface emacs-os-tag-chip-face '((t :weight semi-bold :height 0.9))
  "Face for inline file tag chips." :group 'emacs-os-theme)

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
         (surface-hi (alist-get 'surface-hi p))
         (border (alist-get 'border p))
         (muted (alist-get 'muted p))
         (accent (alist-get 'accent p))
         (accent-fg (alist-get 'accent-fg p))
         (amber (alist-get 'amber p))
         (amber-fg (alist-get 'amber-fg p))
         (teal (alist-get 'teal p))
         (success (alist-get 'success p))
         (warning (alist-get 'warning p))
         (danger (alist-get 'danger p))
         (sel (alist-get 'selection p))
         (ui-fam (or emacs-os-ui-font-family (face-attribute 'variable-pitch :family nil 'default))))
    (set-face-attribute 'default nil :background bg :foreground fg)
    (set-face-attribute 'fringe nil :background bg :foreground bg)
    (set-face-attribute 'cursor nil :background amber)
    (set-face-attribute 'region nil :background sel :extend t)
    (when (facep 'hl-line)
      (set-face-attribute 'hl-line nil :background surface-hi :extend t))
    (set-face-attribute 'vertical-border nil :foreground border)
    (when (facep 'window-divider)
      (set-face-attribute 'window-divider nil :foreground border)
      (set-face-attribute 'window-divider-first-pixel nil :foreground border)
      (set-face-attribute 'window-divider-last-pixel nil :foreground border))
    (set-face-attribute 'mode-line nil
                        :background bg-alt :foreground fg
                        :family ui-fam :height 0.94
                        :box `(:line-width (8 . 6) :color ,bg-alt))
    (set-face-attribute 'mode-line-inactive nil
                        :background bg :foreground muted
                        :family ui-fam :height 0.94
                        :box `(:line-width (8 . 6) :color ,bg))
    (set-face-attribute 'header-line nil
                        :background bg-alt :foreground fg
                        :family ui-fam :height 0.96
                        :box `(:line-width (8 . 6) :color ,bg-alt))
    (when (facep 'tab-bar)
      (set-face-attribute 'tab-bar nil :background bg-alt :foreground muted :family ui-fam :height 0.94 :box nil)
      (set-face-attribute 'tab-bar-tab nil
                          :background surface :foreground fg :weight 'semi-bold
                          :box `(:line-width (10 . 5) :color ,surface))
      (set-face-attribute 'tab-bar-tab-inactive nil
                          :background bg-alt :foreground muted
                          :box `(:line-width (10 . 5) :color ,bg-alt)))
    (set-face-attribute 'minibuffer-prompt nil :foreground amber :weight 'semi-bold)
    (set-face-attribute 'link nil :foreground accent :underline nil)
    (set-face-attribute 'emacs-os-title-face nil :foreground fg :weight 'semi-bold :height 1.55)
    (set-face-attribute 'emacs-os-subtitle-face nil :foreground amber :weight 'semi-bold :height 1.04)
    (set-face-attribute 'emacs-os-card-face nil :background bg :foreground fg)
    (set-face-attribute 'emacs-os-card-header-face nil :background bg :foreground accent :weight 'semi-bold)
    (set-face-attribute 'emacs-os-card-border-face nil :background bg :foreground border)
    (set-face-attribute 'emacs-os-accent-face nil :foreground accent :weight 'semi-bold)
    (set-face-attribute 'emacs-os-amber-face nil :foreground amber :weight 'semi-bold)
    (set-face-attribute 'emacs-os-active-row-face nil :background amber :foreground amber-fg :weight 'semi-bold :extend t)
    (set-face-attribute 'emacs-os-sidebar-face nil :background bg-alt :foreground fg :extend t)
    (set-face-attribute 'emacs-os-sidebar-active-face nil :background surface-hi :foreground amber :weight 'semi-bold :extend t)
    (set-face-attribute 'emacs-os-muted-face nil :foreground muted)
    (set-face-attribute 'emacs-os-success-face nil :foreground success :weight 'semi-bold)
    (set-face-attribute 'emacs-os-warning-face nil :foreground warning :weight 'semi-bold)
    (set-face-attribute 'emacs-os-danger-face nil :foreground danger :weight 'semi-bold)
    (set-face-attribute 'emacs-os-button-face nil
                        :background surface :foreground fg :weight 'normal
                        :box `(:line-width (8 . 4) :color ,border))
    (set-face-attribute 'emacs-os-search-face nil
                        :background surface :foreground muted :weight 'normal
                        :box `(:line-width (10 . 5) :color ,border))
    (set-face-attribute 'emacs-os-kbd-face nil
                        :background bg-alt :foreground amber :weight 'semi-bold
                        :box `(:line-width (4 . 2) :color ,border))
    (set-face-attribute 'emacs-os-bar-face nil :background bg-alt :foreground fg :extend t)
    (set-face-attribute 'emacs-os-bar-active-face nil :background amber :foreground amber-fg :weight 'semi-bold)
    (set-face-attribute 'emacs-os-tag-chip-face nil
                        :background surface-hi :foreground teal :weight 'semi-bold
                        :box `(:line-width (4 . 1) :color ,border))
    (when (facep 'widget-field)
      (set-face-attribute 'widget-field nil
                          :background surface :foreground fg
                          :box `(:line-width (6 . 4) :color ,accent)))
    (when (facep 'widget-single-line-field)
      (set-face-attribute 'widget-single-line-field nil
                          :background surface :foreground fg
                          :box `(:line-width (6 . 4) :color ,accent))))
  (when (fboundp 'emacs-os-ui-clear-svg-cache)
    (emacs-os-ui-clear-svg-cache))
  (when (fboundp 'emacs-os-sidebar-refresh)
    (emacs-os-sidebar-refresh)))

(defun emacs-os-cycle-theme ()
  "Cycle through available Emacs OS themes and redraw active views."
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
    (let ((base 106))
      (set-face-attribute 'default nil :height (+ base (* emacs-os-scale-step 12)))
      (set-face-attribute 'variable-pitch nil :height (+ base 4 (* emacs-os-scale-step 12)))))
  (message "Display scale: %d%%" (+ 100 (* emacs-os-scale-step 10))))

(defun emacs-os-scale-increase () (interactive) (emacs-os-scale-adjust 1))
(defun emacs-os-scale-decrease () (interactive) (emacs-os-scale-adjust -1))
(defun emacs-os-scale-reset () (interactive) (emacs-os-scale-adjust 0))

(defun emacs-os--apply-modern-typography ()
  "Select crisp proportional UI fonts and monospace code fonts in GUI frames."
  (when (display-graphic-p)
    (let ((mono-pref '("Cascadia Mono" "Cascadia Code" "SF Mono" "JetBrains Mono"
                       "IBM Plex Mono" "Fira Code" "Consolas" "DejaVu Sans Mono"))
          (sans-pref '("Segoe UI Variable Text" "Segoe UI" "SF Pro Text" "Inter"
                       "Cantarell" "Noto Sans" "Helvetica Neue" "DejaVu Sans")))
      (when-let ((mf (cl-find-if (lambda (f) (find-font (font-spec :name f))) mono-pref)))
        (setq emacs-os-mono-font-family mf)
        (set-face-attribute 'default nil :family mf :height 102)
        (set-face-attribute 'fixed-pitch nil :family mf :height 102))
      (when-let ((sf (cl-find-if (lambda (f) (find-font (font-spec :name f))) sans-pref)))
        (setq emacs-os-ui-font-family sf)
        (set-face-attribute 'variable-pitch nil :family sf :height 106)))
    (setq-default line-spacing 0.16
                  cursor-type '(bar . 2))
    (modify-all-frames-parameters '((internal-border-width . 8)
                                    (left-fringe . 4)
                                    (right-fringe . 4)))
    (when (< (frame-pixel-width) 1180)
      (set-frame-size (selected-frame) 1260 780 t))))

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
        inhibit-startup-echo-area-message (user-login-name)
        initial-scratch-message nil
        enable-recursive-minibuffers t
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
