;;; emacs-os-theme.el --- Colors, fonts and zoom of Emacs OS -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Four palettes, the faces that use them, Night Light, zoom, and the
;; settings of Emacs itself that make it calm.  Works in windows and in
;; terminals.

;;; Code:

(require 'color)
(require 'cl-lib)
(require 'hl-line)
(require 'icomplete)
(require 'emacs-os-state)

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
        (selection . "#1e3552")))
    (alabaster
     . ((bg . "#f6f5f0") (bg-alt . "#eceae2") (surface . "#ffffff")
        (surface-hi . "#e5e9f0") (border . "#d5d1c5") (fg . "#16202c")
        (muted . "#5f6e80") (accent . "#15548f") (accent-fg . "#ffffff")
        (amber . "#c88317") (amber-fg . "#ffffff")
        (teal . "#0c7a6b") (coral . "#c94c52")
        (success . "#1a7f37") (warning . "#b86e18") (danger . "#cf222e")
        (selection . "#d7e6f7")))
    (nordic
     . ((bg . "#191f2a") (bg-alt . "#202836") (surface . "#273142")
        (surface-hi . "#313d52") (border . "#39465c") (fg . "#eceff4")
        (muted . "#93a0b4") (accent . "#88c0d0") (accent-fg . "#161c26")
        (amber . "#ebcb8b") (amber-fg . "#191f2a")
        (teal . "#8fbcbb") (coral . "#d08770")
        (success . "#a3be8c") (warning . "#ebcb8b") (danger . "#bf616a")
        (selection . "#314157")))
    (high-contrast
     . ((bg . "#000000") (bg-alt . "#0e0e0e") (surface . "#181818")
        (surface-hi . "#262626") (border . "#ffffff") (fg . "#ffffff")
        (muted . "#d0d0d0") (accent . "#00ffff") (accent-fg . "#000000")
        (amber . "#ffd700") (amber-fg . "#000000")
        (teal . "#00ff99") (coral . "#ff7788")
        (success . "#00ff00") (warning . "#ffff00") (danger . "#ff5555")
        (selection . "#2e3d70"))))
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
(defface emacs-os-current-face '((t :extend t))
  "Face of the item that commands act on." :group 'emacs-os-theme)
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

(defun emacs-os-theme--warm (color)
  "Return COLOR with less blue, for Night Light."
  (pcase-let ((`(,r ,g ,b) (color-name-to-rgb color)))
    (color-rgb-to-hex r (* g 0.91) (* b 0.72) 2)))

(defun emacs-os-color (key)
  "Return the color of KEY in the active palette."
  (let ((color (alist-get key (emacs-os-palette))))
    (if (and color emacs-os-night-light-enabled)
        (emacs-os-theme--warm color)
      color)))

(defun emacs-os-ui-font ()
  "Return the family of the proportional interface font."
  (or emacs-os-ui-font-family "Sans Serif"))

(defun emacs-os-apply-theme (&optional theme)
  "Apply THEME (or active theme) across both GUI and TUI frames."
  (interactive
   (list (intern (completing-read "Theme: "
                                  '("obsidian" "alabaster" "nordic" "high-contrast")
                                  nil t))))
  (when theme
    (setq emacs-os-current-theme theme)
    (emacs-os-state-put 'theme theme))
  (let* ((bg (emacs-os-color 'bg))
         (fg (emacs-os-color 'fg))
         (bg-alt (emacs-os-color 'bg-alt))
         (surface (emacs-os-color 'surface))
         (surface-hi (emacs-os-color 'surface-hi))
         (border (emacs-os-color 'border))
         (muted (emacs-os-color 'muted))
         (accent (emacs-os-color 'accent))
         (amber (emacs-os-color 'amber))
         (amber-fg (emacs-os-color 'amber-fg))
         (teal (emacs-os-color 'teal))
         (success (emacs-os-color 'success))
         (warning (emacs-os-color 'warning))
         (danger (emacs-os-color 'danger))
         (sel (emacs-os-color 'selection))
         (ui-fam (emacs-os-ui-font)))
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
    (set-face-attribute 'emacs-os-active-row-face nil :background surface-hi :foreground amber :weight 'semi-bold :extend t)
    ;; The entry that Enter takes, in the palette and other lists.
    (require 'icomplete)
    (set-face-attribute 'icomplete-selected-match nil :background surface-hi :foreground amber :weight 'semi-bold :extend t)
    (set-face-attribute 'emacs-os-current-face nil :background surface-hi :extend t)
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
  (when (fboundp 'emacs-os-ui-refresh-all)
    (emacs-os-ui-refresh-all)))

(defconst emacs-os-theme-names
  '((obsidian . "Obsidian") (alabaster . "Alabaster")
    (nordic . "Nordic") (high-contrast . "High contrast"))
  "What the themes are called.")

(defun emacs-os-cycle-theme ()
  "Switch to the next theme."
  (interactive)
  (let ((order (mapcar #'car emacs-os-theme-names)))
    (emacs-os-apply-theme (or (cadr (memq emacs-os-current-theme order)) (car order)))
    (message "Theme: %s" (alist-get emacs-os-current-theme emacs-os-theme-names))))

(defun emacs-os-toggle-night-light ()
  "Toggle warm colors for the evening."
  (interactive)
  (setq emacs-os-night-light-enabled (not emacs-os-night-light-enabled))
  (emacs-os-state-put 'night-light emacs-os-night-light-enabled)
  (emacs-os-apply-theme)
  (message "Night Light: %s" (if emacs-os-night-light-enabled "on" "off")))

(defconst emacs-os-theme--base-height 102
  "Height of the default face at 100% zoom, in 1/10 pt.")

(defun emacs-os-zoom-percent ()
  "Return the zoom in percent."
  (+ 100 (* 10 emacs-os-scale-step)))

(defun emacs-os-theme--apply-zoom ()
  "Set the font sizes for the current zoom."
  (when (display-graphic-p)
    (let ((height (/ (* emacs-os-theme--base-height (emacs-os-zoom-percent)) 100)))
      ;; Zooming changes the text, not the size of the window.
      (let ((frame-inhibit-implied-resize t))
        (set-face-attribute 'default nil :height height)
        (set-face-attribute 'fixed-pitch nil :height 1.0)
        (set-face-attribute 'variable-pitch nil :height 1.04)))
    (when (fboundp 'emacs-os-ui-refresh-all)
      (emacs-os-ui-refresh-all))))

(defun emacs-os-scale-adjust (delta)
  "Zoom in by DELTA steps of 10%; 0 goes back to 100%."
  (interactive "nZoom steps: ")
  (if (not (display-graphic-p))
      (message "The terminal program sets the text size.")
    (setq emacs-os-scale-step
          (if (= delta 0) 0 (max -4 (min 10 (+ emacs-os-scale-step delta)))))
    (emacs-os-state-put 'zoom emacs-os-scale-step)
    (emacs-os-theme--apply-zoom)
    (message "Zoom: %d%%" (emacs-os-zoom-percent))))

(defun emacs-os-scale-increase () "Zoom in." (interactive) (emacs-os-scale-adjust 1))
(defun emacs-os-scale-decrease () "Zoom out." (interactive) (emacs-os-scale-adjust -1))
(defun emacs-os-scale-reset () "Reset the zoom to 100%." (interactive) (emacs-os-scale-adjust 0))

(defun emacs-os--apply-modern-typography ()
  "Select crisp proportional UI fonts and monospace code fonts in GUI frames."
  (when (display-graphic-p)
    (let ((mono-pref '("Cascadia Mono" "Cascadia Code" "SF Mono" "JetBrains Mono"
                       "IBM Plex Mono" "Fira Code" "Consolas" "DejaVu Sans Mono"))
          (sans-pref '("Segoe UI Variable Text" "Segoe UI" "SF Pro Text" "Inter"
                       "Cantarell" "Noto Sans" "Helvetica Neue" "DejaVu Sans")))
      (when-let ((mf (cl-find-if (lambda (f) (find-font (font-spec :name f))) mono-pref)))
        (setq emacs-os-mono-font-family mf)
        (set-face-attribute 'default nil :family mf)
        (set-face-attribute 'fixed-pitch nil :family mf))
      (when-let ((sf (cl-find-if (lambda (f) (find-font (font-spec :name f))) sans-pref)))
        (setq emacs-os-ui-font-family sf)
        (set-face-attribute 'variable-pitch nil :family sf)))
    (emacs-os-theme--apply-zoom)
    (setq-default line-spacing 0.16
                  cursor-type '(bar . 2))
    (modify-all-frames-parameters '((internal-border-width . 0)
                                    (left-fringe . 0)
                                    (right-fringe . 0)))
    (emacs-os-theme--place-frame)))

(defun emacs-os-theme--place-frame ()
  "Give the first window a comfortable size that fits its screen."
  ;; Until GTK has reported the first size, showing the tab bar would bring that size back.
  (when (eq window-system 'pgtk) (accept-process-output nil 0.1))
  (let* ((frame (selected-frame))
         (factor (/ (float (aref (font-info (face-font 'default)) 2))
                    (* 13.6 (/ (emacs-os-zoom-percent) 100.0))))
         (area (frame-monitor-workarea))
         (w (min (round (* 1280 factor)) (- (nth 2 area) 80)))
         (h (min (round (* 800 factor)) (- (nth 3 area) 100))))
    (set-frame-size nil w h t)
    (when (eq window-system 'pgtk)     ; once more, if a slow system needed longer
      (run-with-timer 0.5 nil (lambda ()
                                (when (and (frame-live-p frame) (< (frame-pixel-width frame) (* 0.9 w)))
                                  (set-frame-size frame w h t)))))
    (set-frame-position nil
                        (+ (nth 0 area) (max 0 (/ (- (nth 2 area) w) 2)))
                        (+ (nth 1 area) (max 0 (/ (- (nth 3 area) h 40) 2))))))

(defun emacs-os-theme-restore ()
  "Take over the saved theme, Night Light and zoom."
  (setq emacs-os-night-light-enabled (emacs-os-state-get 'night-light)
        emacs-os-scale-step (let ((z (emacs-os-state-get 'zoom 0)))
                              (if (integerp z) (max -4 (min 10 z)) 0)))
  (let ((theme (emacs-os-state-get 'theme)))
    (when (assq theme emacs-os-palettes)
      (setq emacs-os-current-theme theme))))

(defun emacs-os-configure-chrome ()
  "Set up a calm frame without bars and with natural scrolling."
  (emacs-os-theme-restore)
  (when (fboundp 'tool-bar-mode) (tool-bar-mode -1))
  (when (fboundp 'scroll-bar-mode) (scroll-bar-mode -1))
  (when (fboundp 'menu-bar-mode) (menu-bar-mode -1))
  (when (and (display-graphic-p) (fboundp 'context-menu-mode))
    (context-menu-mode 1))
  (setq icomplete-prospects-height 12
        icomplete-compute-delay 0)
  (fido-vertical-mode 1)
  (setq inhibit-startup-screen t
        inhibit-startup-message t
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
    ;; The Windows console reports the mouse itself.
    (unless (eq system-type 'windows-nt) (xterm-mouse-mode 1))
    (unless standard-display-table
      (setq standard-display-table (make-display-table)))
    (set-display-table-slot standard-display-table 'vertical-border (make-glyph-code ?│)))
  (emacs-os-apply-theme))

(provide 'emacs-os-theme)
;;; emacs-os-theme.el ends here
