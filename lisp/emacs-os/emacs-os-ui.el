;;; emacs-os-ui.el --- Native SVG Vector UI Components & Proportional Shell Toolkit -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Renders crisp, HiDPI native SVG icons, rounded cards, Spotlight search bar,
;; attachment/tag chips, proportional size bars, music album art & spectrum
;; equalizers, and bottom keycap pills via GNU Emacs's built-in `librsvg' in GUI
;; mode, with seamless Unicode fallback in TUI mode.

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)

(defvar emacs-os-ui--svg-cache (make-hash-table :test 'equal)
  "Memoized SVG image descriptors keyed by `(name color size theme)'.")

(defun emacs-os-ui-clear-svg-cache ()
  "Clear cached SVG images after theme change."
  (clrhash emacs-os-ui--svg-cache))

(defun emacs-os-svg-available-p ()
  "Return non-nil when GUI native SVG rendering (`librsvg') is active."
  (and (display-graphic-p)
       (fboundp 'image-type-available-p)
       (image-type-available-p 'svg)))

(defun emacs-os-ui-xml-escape (s)
  "Escape string S for safe SVG text interpolation."
  (let ((out (or s "")))
    (setq out (replace-regexp-in-string "&" "&amp;" out t t))
    (setq out (replace-regexp-in-string "<" "&lt;" out t t))
    (setq out (replace-regexp-in-string ">" "&gt;" out t t))
    (setq out (replace-regexp-in-string "\"" "&quot;" out t t))
    out))

(defun emacs-os-ui-setup-buffer (&optional bg-key)
  "Enable clean proportional UI typography and margins in GUI mode."
  (setq truncate-lines t)
  (when (display-graphic-p)
    (variable-pitch-mode 1)
    (setq-local left-margin-width 1
                right-margin-width 1)
    (when bg-key
      (face-remap-add-relative 'default :background (emacs-os-color bg-key)))))

(defconst emacs-os-svg--icon-paths
  '((logo     . "<circle cx='12' cy='12' r='9'/><path d='M12 5l2.2 4.8L19 12l-4.8 2.2L12 19l-2.2-4.8L5 12l4.8-2.2z'/>")
    (home     . "<path d='M3 10.5L12 3l9 7.5'/><path d='M5 9.5V20h14V9.5'/><path d='M9.5 20v-6h5v6'/>")
    (folder   . "<path d='M3 6.5A1.5 1.5 0 014.5 5h4.3l2 2h8.7A1.5 1.5 0 0121 8.5v9a1.5 1.5 0 01-1.5 1.5h-15A1.5 1.5 0 013 17.5z'/>")
    (file     . "<path d='M6 3h8l5 5v13H6z'/><path d='M14 3v5h5'/>")
    (pdf      . "<path d='M6 3h8l5 5v13H6z'/><path d='M14 3v5h5'/><path d='M9 14h6M9 17h4'/>")
    (image    . "<rect x='3' y='4' width='18' height='16' rx='2'/><circle cx='8.5' cy='9.5' r='1.5'/><path d='M21 16l-5-5-6 6-2-2-5 5'/>")
    (music    . "<path d='M9 18V6l11-2v12'/><circle cx='6.5' cy='18' r='2.5'/><circle cx='17.5' cy='16' r='2.5'/>")
    (mail     . "<rect x='3' y='5' width='18' height='14' rx='2'/><path d='M3 7l9 6 9-6'/>")
    (tag      . "<path d='M20 12.5L12.5 20a1.5 1.5 0 01-2.1 0L4 13.6V4h9.6l6.4 6.4a1.5 1.5 0 010 2.1z'/><circle cx='8.5' cy='8.5' r='1.2'/>")
    (office   . "<rect x='3' y='4' width='18' height='16' rx='2'/><path d='M3 9h18M9 4v16M15 9v11'/>")
    (calendar . "<rect x='3' y='5' width='18' height='16' rx='2'/><path d='M16 3v4M8 3v4M3 10h18'/>")
    (tasks    . "<rect x='4' y='4' width='16' height='16' rx='2'/><path d='M8 12l2.5 2.5L16 9'/>")
    (notes    . "<path d='M5 4h14v12l-4 4H5z'/><path d='M9 9h6M9 13h4'/>")
    (web      . "<circle cx='12' cy='12' r='9'/><path d='M3 12h18M12 3a14 14 0 010 18M12 3a14 14 0 000 18'/>")
    (terminal . "<rect x='3' y='4' width='18' height='16' rx='2'/><path d='M7 9l3 3-3 3M13 15h4'/>")
    (calc     . "<rect x='5' y='3' width='14' height='18' rx='2'/><path d='M8 7h8M8 12h2M12 12h2M16 12h0M8 16h2M12 16h4'/>")
    (assistant . "<path d='M12 3l1.8 5.2L19 10l-5.2 1.8L12 17l-1.8-5.2L5 10l5.2-1.8z'/><path d='M18.5 15l.7 2 2 .7-2 .7-.7 2-.7-2-2-.7 2-.7z'/>")
    (settings . "<circle cx='12' cy='12' r='3'/><path d='M12 2v3M12 19v3M4.9 4.9l2.1 2.1M17 17l2.1 2.1M2 12h3M19 12h3M4.9 19.1L7 17M17 7l2.1-2.1'/>")
    (search   . "<circle cx='10.5' cy='10.5' r='6.5'/><path d='M15.5 15.5L20 20'/>")
    (paperclip . "<path d='M21 11.5l-8.5 8.5a5 5 0 01-7.1-7.1l9.2-9.2a3.3 3.3 0 014.7 4.7l-9.2 9.2a1.7 1.7 0 01-2.4-2.4L16 7'/>")
    (star     . "<path d='M12 3l2.8 5.7 6.2.9-4.5 4.4 1.1 6.2L12 17.2 6.4 20.2l1.1-6.2L3 9.6l6.2-.9z'/>")
    (code     . "<path d='M8 7l-5 5 5 5M16 7l5 5-5 5M14 4l-4 16'/>")
    (archive  . "<rect x='3' y='4' width='18' height='16' rx='2'/><path d='M3 9h18M10 13h4'/>")
    (user     . "<circle cx='12' cy='8' r='4'/><path d='M4 20c1.5-4 5-6 8-6s6.5 2 8 6'/>")
    (cloud    . "<path d='M6.5 19h11a4.5 4.5 0 00.9-8.9A6 6 0 006.8 8.3 4.5 4.5 0 006.5 19z'/>")
    (check    . "<path d='M5 13l4 4L19 7'/>"))
  "Clean stroke-based SVG icon paths on a 24x24 viewBox.")

(defun emacs-os-svg-icon-string (name &optional color size fallback)
  "Return a propertized string displaying crisp SVG icon NAME (or FALLBACK in TUI)."
  (let* ((col (or color (emacs-os-color 'muted)))
         (sz (or size 16))
         (fb (or fallback "*")))
    (if (emacs-os-svg-available-p)
        (let* ((key (list name col sz emacs-os-current-theme))
               (img (or (gethash key emacs-os-ui--svg-cache)
                        (let* ((path (or (alist-get name emacs-os-svg--icon-paths)
                                         (alist-get 'file emacs-os-svg--icon-paths)))
                               (svg (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' viewBox='0 0 24 24' fill='none' stroke='%s' stroke-width='1.9' stroke-linecap='round' stroke-linejoin='round'>%s</svg>"
                                            sz sz col path))
                               (created (create-image svg 'svg t :ascent 'center)))
                          (puthash key created emacs-os-ui--svg-cache)
                          created))))
          (propertize " " 'display img))
      (propertize fb 'face `(:foreground ,col :weight semi-bold)))))

(defvar emacs-os-ui--resize-timer nil
  "Debounce timer for responsive GUI reflow on frame resize/maximize.")

(defvar emacs-os-ui--responsive-registry nil
  "Alist of `(buffer-name . render-fn)' views that auto-reflow on resize.")

(defun emacs-os-ui-safe-invoke (fn)
  "Invoke FN safely from any GUI button, cleanly cancelling any stale minibuffer first.
Prevents `Command attempted to use minibuffer while in minibuffer' lockups."
  (if (> (minibuffer-depth) 0)
      (progn
        (run-at-time 0 nil (lambda ()
                             (if (commandp fn)
                                 (call-interactively fn)
                               (funcall fn))))
        (abort-recursive-edit))
    (if (commandp fn)
        (call-interactively fn)
      (funcall fn))))

(defun emacs-os-ui-workspace-px ()
  "Return total pixel width available for non-side workspace windows."
  (if (display-graphic-p)
      (let* ((frame-px (frame-inner-width))
             (side-w (cl-find-if (lambda (w) (eq (window-parameter w 'window-side) 'left))
                                 (window-list)))
             (side-px (if (window-live-p side-w) (window-pixel-width side-w) 0)))
        (max 480 (- frame-px side-px)))
    (* (max 60 (frame-width)) 9)))

(defun emacs-os-ui-breakpoint ()
  "Return responsive layout breakpoint: `compact' (<920px), `standard' (920..1360px), or `wide' (>1360px)."
  (let ((px (emacs-os-ui-workspace-px)))
    (cond
     ((< px 920) 'compact)
     ((< px 1360) 'standard)
     (t 'wide))))

(defun emacs-os-ui-container-spec (&optional max-px)
  "Compute centered responsive container geometry `(:bp :cols :width :pad-px :avail-px)'."
  (let* ((avail (emacs-os-ui-workspace-px))
         (bp (emacs-os-ui-breakpoint))
         (cap (or max-px 1280))
         (cols (pcase bp ('wide 3) ('standard 2) (_ 1)))
         (usable (max 420 (- avail 56)))
         (width (min cap usable))
         (pad-px (max 24 (/ (- avail width) 2))))
    (list :bp bp :cols cols :width width :pad-px pad-px :avail-px avail)))

(defun emacs-os-ui-pad-string (pad-px)
  "Return a pixel-accurate left margin spacer of PAD-PX pixels (or 2 spaces in TUI)."
  (if (display-graphic-p)
      (propertize " " 'display `(space :width (,(max 16 pad-px))))
    "  "))

(defun emacs-os-ui-grid-px (&optional _win)
  "Compute responsive content grid pixel width (capped cleanly so cards never over-stretch)."
  (plist-get (emacs-os-ui-container-spec 1280) :width))

(defun emacs-os-ui-frame-embed-rect (&optional max-w max-h)
  "Return screen-space embed geometry alist for spawning an in-window WebView centered inside Emacs OS."
  (let* ((pos (frame-position))
         (fx (if (consp pos) (car pos) 120))
         (fy (if (consp pos) (cdr pos) 80))
         (fx (if (consp fx) (cadr fx) (or fx 120)))
         (fy (if (consp fy) (cadr fy) (or fy 80)))
         (fw (if (display-graphic-p) (frame-pixel-width) 1280))
         (fh (if (display-graphic-p) (frame-pixel-height) 800))
         (w (max 420 (min (or max-w 520) (- fw 80))))
         (h (max 520 (min (or max-h 680) (- fh 80))))
         (x (+ fx (/ (- fw w) 2)))
         (y (+ fy (/ (- fh h) 2)))
         (raw-id (or (frame-parameter nil 'outer-window-id)
                     (frame-parameter nil 'window-id)
                     "0"))
         (hwnd (if (stringp raw-id) (string-to-number raw-id) (or raw-id 0))))
    `((parent_hwnd . ,hwnd)
      (x . ,x)
      (y . ,y)
      (width . ,w)
      (height . ,h))))

(defun emacs-os-ui-clear-workspace ()
  "Select main workspace window and delete any stale non-side splits (preserving Left Rail)."
  (let ((mw (cl-find-if (lambda (w) (not (window-parameter w 'window-side)))
                        (window-list))))
    (when (window-live-p mw)
      (select-window mw)
      (dolist (w (window-list))
        (when (and (window-live-p w)
                   (not (eq w mw))
                   (not (window-parameter w 'window-side)))
          (ignore-errors (delete-window w))))
      mw)))

(defun emacs-os-ui-split-master-detail (master-buf detail-buf &optional master-ratio)
  "Arrange MASTER-BUF (left) and DETAIL-BUF (right) side-by-side inside the main workspace.
Returns `(master-win . detail-win)'."
  (let* ((mw (or (emacs-os-ui-clear-workspace) (selected-window)))
         (ratio (or master-ratio 0.44))
         (total-cols (window-total-width mw))
         (left-cols (max 34 (round (* total-cols ratio)))))
    (set-window-buffer mw master-buf)
    (let ((dw (split-window mw left-cols 'right)))
      (when (window-live-p dw)
        (set-window-buffer dw detail-buf))
      (select-window mw)
      (cons mw dw))))

(defun emacs-os-ui-register-responsive (buf-name render-fn)
  "Register BUF-NAME to auto-reflow via RENDER-FN when the frame is resized or maximized."
  (setf (alist-get buf-name emacs-os-ui--responsive-registry nil nil #'equal) render-fn)
  (add-hook 'window-size-change-functions #'emacs-os-ui--schedule-resize))

(defvar emacs-os-ui--last-frame-px nil
  "Last frame inner pixel width observed by the responsive layout engine.")

(defun emacs-os-ui--schedule-resize (_frame)
  "Debounced responsive re-render for sidebar & active Emacs OS views on resize/maximize."
  (when emacs-os-ui--resize-timer
    (cancel-timer emacs-os-ui--resize-timer))
  (setq emacs-os-ui--resize-timer
        (run-with-idle-timer
         0.14 nil
         (lambda ()
           (setq emacs-os-ui--resize-timer nil)
           (let ((cur-frame-px (if (display-graphic-p) (frame-inner-width) (frame-width))))
             (unless (equal cur-frame-px emacs-os-ui--last-frame-px)
               (setq emacs-os-ui--last-frame-px cur-frame-px)
               (when (fboundp 'emacs-os-sidebar-sync-width)
                 (ignore-errors (emacs-os-sidebar-sync-width)))
               (dolist (pair emacs-os-ui--responsive-registry)
                 (when-let* ((buf (get-buffer (car pair)))
                             (win (get-buffer-window buf t)))
                   (with-selected-window win
                     (ignore-errors (funcall (cdr pair))))))))))))

(defun emacs-os-ui-insert-svg-button (svg-str action &optional help-echo)
  "Insert clickable SVG image SVG-STR invoking ACTION cleanly on mouse click or RET."
  (let* ((img (create-image svg-str 'svg t :ascent 'center))
         (map (make-sparse-keymap)))
    (define-key map [mouse-1] (lambda () (interactive) (emacs-os-ui-safe-invoke action)))
    (define-key map (kbd "RET") (lambda () (interactive) (emacs-os-ui-safe-invoke action)))
    (insert (propertize " "
                        'display img
                        'keymap map
                        'mouse-face 'highlight
                        'pointer 'hand
                        'help-echo (or help-echo "Click to open")))))

(defun emacs-os-ui-insert-spotlight-svg (width-px action)
  "Insert a crisp rounded Spotlight search bar SVG pill of WIDTH-PX pixels."
  (if (emacs-os-svg-available-p)
      (let* ((w (max 420 width-px))
             (h 42)
             (surf (emacs-os-color 'surface))
             (bd (emacs-os-color 'border))
             (muted (emacs-os-color 'muted))
             (bg-alt (emacs-os-color 'bg-alt))
             (amber (emacs-os-color 'amber))
             (kx (- w 116))
             (svg (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' viewBox='0 0 %d %d'>
  <rect x='1' y='1' width='%d' height='%d' rx='9' fill='%s' stroke='%s' stroke-width='1.2'/>
  <g transform='translate(14,12) scale(0.75)' fill='none' stroke='%s' stroke-width='2.1' stroke-linecap='round'>
    <circle cx='10.5' cy='10.5' r='6.5'/><path d='M15.5 15.5L20 20'/>
  </g>
  <text x='42' y='26' font-family='Segoe UI, Inter, Helvetica, sans-serif' font-size='13' fill='%s'>Search apps, files, tags, mail, or commands...</text>
  <rect x='%d' y='9' width='102' height='24' rx='6' fill='%s' stroke='%s' stroke-width='1'/>
  <text x='%d' y='25' text-anchor='middle' font-family='Cascadia Mono, SF Mono, monospace' font-size='11' font-weight='600' fill='%s'>Ctrl+K / Cmd+K</text>
</svg>"
                          w h w h (- w 2) (- h 2) surf bd muted muted kx bg-alt bd (+ kx 51) amber)))
        (emacs-os-ui-insert-svg-button svg action "Open Spotlight Command Palette (Ctrl+K)"))
    (insert-text-button "  Search apps, files, tags, mail, or commands...          [Ctrl+K]  "
                        'face 'emacs-os-search-face
                        'action (lambda (_) (funcall action)))))

(defun emacs-os-ui-insert-pill (label icon-name action &optional accent-p keycap)
  "Insert a crisp rounded SVG action pill (or clean text pill in TUI)."
  (if (emacs-os-svg-available-p)
      (let* ((bg (if accent-p (emacs-os-color 'amber) (emacs-os-color 'surface)))
             (fg (if accent-p (emacs-os-color 'amber-fg) (emacs-os-color 'fg)))
             (bd (if accent-p (emacs-os-color 'amber) (emacs-os-color 'border)))
             (kbg (emacs-os-color 'bg-alt))
             (kfg (emacs-os-color 'muted))
             (has-icon (and icon-name (alist-get icon-name emacs-os-svg--icon-paths)))
             (k-w (if keycap (+ 14 (* 7 (length keycap))) 0))
             (l-w (* 8 (length label)))
             (w (+ 24 (if has-icon 20 0) (if keycap (+ k-w 8) 0) l-w))
             (h 30)
             (x-cur 10)
             (parts (list (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' viewBox='0 0 %d %d'>
  <rect x='1' y='1' width='%d' height='%d' rx='7' fill='%s' stroke='%s' stroke-width='1'/>"
                                  w h w h (- w 2) (- h 2) bg bd))))
        (when keycap
          (push (format "<rect x='%d' y='6' width='%d' height='18' rx='4' fill='%s' stroke='%s' stroke-width='0.8'/>
  <text x='%d' y='19' text-anchor='middle' font-family='Cascadia Mono, monospace' font-size='10' font-weight='600' fill='%s'>%s</text>"
                        x-cur k-w kbg bd (+ x-cur (/ k-w 2)) kfg (emacs-os-ui-xml-escape keycap))
                parts)
          (setq x-cur (+ x-cur k-w 8)))
        (when has-icon
          (push (format "<g transform='translate(%d,7) scale(0.66)' fill='none' stroke='%s' stroke-width='2.1' stroke-linecap='round' stroke-linejoin='round'>%s</g>"
                        x-cur fg has-icon)
                parts)
          (setq x-cur (+ x-cur 20)))
        (push (format "<text x='%d' y='19' font-family='Segoe UI, Inter, Helvetica, sans-serif' font-size='12' font-weight='%s' fill='%s'>%s</text></svg>"
                      x-cur (if accent-p "600" "500") fg (emacs-os-ui-xml-escape label))
              parts)
        (emacs-os-ui-insert-svg-button (apply #'concat (nreverse parts)) action label))
    (insert-text-button (if keycap (format " [%s] %s " keycap label) (format " %s " label))
                        'face (if accent-p 'emacs-os-bar-active-face 'emacs-os-button-face)
                        'action (lambda (_) (funcall action)))))

(defun emacs-os-ui-insert-card-svg (title badge icon-name lines width-px height-px &optional accent-key action)
  "Insert a sleek elevated SVG vector card (used on Home Dashboard and hubs)."
  (let* ((w width-px)
         (h height-px)
         (surf (emacs-os-color 'surface))
         (bd (emacs-os-color 'border))
         (fg (emacs-os-color 'fg))
         (muted (emacs-os-color 'muted))
         (acc (emacs-os-color (or accent-key 'accent)))
         (bg-alt (emacs-os-color 'bg-alt))
         (ipath (or (alist-get icon-name emacs-os-svg--icon-paths) ""))
         (parts (list (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' viewBox='0 0 %d %d'>
  <rect x='1' y='1' width='%d' height='%d' rx='11' fill='%s' stroke='%s' stroke-width='1.1'/>
  <circle cx='26' cy='26' r='13' fill='%s' stroke='%s' stroke-width='1'/>
  <g transform='translate(18,18) scale(0.66)' fill='none' stroke='%s' stroke-width='2.1' stroke-linecap='round' stroke-linejoin='round'>%s</g>
  <text x='48' y='30' font-family='Segoe UI, Inter, Helvetica, sans-serif' font-size='14' font-weight='600' fill='%s'>%s</text>"
                              w h w h (- w 2) (- h 2) surf bd bg-alt bd acc ipath fg (emacs-os-ui-xml-escape title)))))
    (when (and badge (not (string-empty-p badge)))
      (let* ((bw (+ 18 (* 7 (length badge))))
             (bx (- w bw 14)))
        (push (format "<rect x='%d' y='15' width='%d' height='21' rx='10' fill='%s' stroke='%s' stroke-width='0.9'/>
  <text x='%d' y='29' text-anchor='middle' font-family='Segoe UI, Inter, sans-serif' font-size='11' font-weight='600' fill='%s'>%s</text>"
                      bx bw bg-alt bd (+ bx (/ bw 2)) acc (emacs-os-ui-xml-escape badge))
              parts)))
    (push (format "<line x1='16' y1='47' x2='%d' y2='47' stroke='%s' stroke-width='0.8'/>" (- w 16) bd) parts)
    (let ((y 69))
      (dolist (ln lines)
        (when (< y (- h 10))
          (let* ((txt (if (consp ln) (car ln) ln))
                 (kind (if (consp ln) (cdr ln) 'normal))
                 (col (pcase kind
                        ('accent acc)
                        ('amber (emacs-os-color 'amber))
                        ('success (emacs-os-color 'success))
                        ('muted muted)
                        (_ fg)))
                 (fw (if (memq kind '(accent amber success)) "600" "400"))
                 (fs (if (eq kind 'hero) 20 12.5))
                 (clean (let ((maxc (max 42 (/ (- w 44) 7))))
                          (if (> (length txt) maxc)
                              (concat (substring txt 0 (- maxc 3)) "...")
                            txt))))
            (push (format "<text x='18' y='%d' font-family='Segoe UI, Inter, Helvetica, sans-serif' font-size='%s' font-weight='%s' fill='%s'>%s</text>"
                          y fs fw col (emacs-os-ui-xml-escape clean))
                  parts)
            (setq y (+ y (if (eq kind 'hero) 28 21)))))))
    (push "</svg>" parts)
    (let ((svg (apply #'concat (nreverse parts))))
      (if action
          (emacs-os-ui-insert-svg-button svg action title)
        (insert-image (create-image svg 'svg t :ascent 'center))))))

(defun emacs-os-ui-size-bar-string (ratio &optional width-px)
  "Return a subtle DNR-style horizontal size bar (SVG in GUI, block in TUI)."
  (let ((r (max 0.02 (min 1.0 (float ratio)))))
    (if (emacs-os-svg-available-p)
        (let* ((w (or width-px 64))
               (fw (max 3 (round (* w r))))
               (svg (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='10' viewBox='0 0 %d 10'>
  <rect x='0' y='3' width='%d' height='4' rx='2' fill='%s'/>
  <rect x='0' y='3' width='%d' height='4' rx='2' fill='%s'/>
</svg>" w w w (emacs-os-color 'border) fw (emacs-os-color 'muted))))
          (propertize " " 'display (create-image svg 'svg t :ascent 'center)))
      (let* ((chars 8)
             (filled (max 1 (round (* chars r)))))
        (propertize (concat (make-string filled ?━) (make-string (- chars filled) ?─))
                    'face 'emacs-os-muted-face)))))

(defun emacs-os-ui-insert-keycap-bar (items)
  "Insert a DNR-style horizontal row of function key pills: ITEMS = ((key label fn) ...)."
  (insert "  ")
  (dolist (it items)
    (pcase-let ((`(,key ,label ,fn) it))
      (emacs-os-ui-insert-pill label nil fn nil key)
      (insert " ")))
  (insert "\n"))

(defun emacs-os-ui-music-card-svg (title artist meta-line pos dur spectrum playing-p volume order)
  "Build the sleek DNR-style Music Player left panel SVG (art + equalizer + scrubber + play button)."
  (let* ((w 310) (h 455)
         (surf (emacs-os-color 'surface))
         (bd (emacs-os-color 'border))
         (fg (emacs-os-color 'fg))
         (muted (emacs-os-color 'muted))
         (amber (emacs-os-color 'amber))
         (amber-fg (emacs-os-color 'amber-fg))
         (coral (emacs-os-color 'coral))
         (pct (if (> dur 0.0) (max 0.0 (min 1.0 (/ pos dur))) 0.0))
         (scrub-x (+ 20 (round (* 270 pct))))
         (fmt-t (lambda (s) (format "%d:%02d" (/ (truncate s) 60) (mod (truncate s) 60))))
         (bars-svg
          (let ((acc "") (i 0))
            (dolist (v (or spectrum (make-list 24 14)))
              (let* ((bh (max 4 (round (* 34 (/ (float (min 100 v)) 100.0)))))
                     (bx (+ 20 (* i 11)))
                     (by (- 332 bh))
                     (col (if (< i 12) coral amber)))
                (setq acc (concat acc (format "<rect x='%d' y='%d' width='7' height='%d' rx='2' fill='%s'/>"
                                              bx by bh col))))
              (setq i (1+ i)))
            acc))
         (play-glyph (if playing-p
                         (format "<rect x='149' y='383' width='4.5' height='14' rx='1' fill='%s'/><rect x='157.5' y='383' width='4.5' height='14' rx='1' fill='%s'/>" amber-fg amber-fg)
                       (format "<polygon points='150,382 164,390 150,398' fill='%s'/>" amber-fg)))
         (vol-blocks
          (let ((acc "") (n (/ volume 10)))
            (dotimes (i 10)
              (setq acc (concat acc (format "<rect x='%d' y='429' width='8' height='6' rx='1.5' fill='%s'/>"
                                            (+ 188 (* i 10)) (if (< i n) amber bd)))))
            acc)))
    (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' viewBox='0 0 %d %d'>
  <defs>
    <linearGradient id='alb' x1='0%%' y1='0%%' x2='100%%' y2='100%%'>
      <stop offset='0%%' stop-color='#2a7fb8'/>
      <stop offset='48%%' stop-color='%s'/>
      <stop offset='100%%' stop-color='#152a42'/>
    </linearGradient>
  </defs>
  <rect x='1' y='1' width='%d' height='%d' rx='12' fill='%s' stroke='%s' stroke-width='1.1'/>
  <rect x='20' y='20' width='270' height='200' rx='8' fill='url(#alb)'/>
  <g transform='translate(125,90) scale(2.5)' fill='none' stroke='#ffffff' stroke-opacity='0.35' stroke-width='1.5'>
    <path d='M9 18V6l11-2v12'/><circle cx='6.5' cy='18' r='2.5'/><circle cx='17.5' cy='16' r='2.5'/>
  </g>
  <text x='20' y='248' font-family='Segoe UI, Inter, sans-serif' font-size='16' font-weight='600' fill='%s'>%s</text>
  <text x='20' y='268' font-family='Segoe UI, Inter, sans-serif' font-size='12' fill='%s'>%s</text>
  <text x='20' y='285' font-family='Segoe UI, Inter, sans-serif' font-size='11' fill='%s'>%s</text>
  %s
  <rect x='20' y='342' width='270' height='5' rx='2.5' fill='%s'/>
  <rect x='20' y='342' width='%d' height='5' rx='2.5' fill='%s'/>
  <circle cx='%d' cy='344.5' r='5.5' fill='#ffffff' stroke='%s' stroke-width='1.5'/>
  <text x='20' y='362' font-family='Cascadia Mono, monospace' font-size='10.5' fill='%s'>%s</text>
  <text x='290' y='362' text-anchor='end' font-family='Cascadia Mono, monospace' font-size='10.5' fill='%s'>%s</text>
  <circle cx='155' cy='390' r='20' fill='%s'/>
  %s
  <text x='20' y='436' font-family='Segoe UI, Inter, sans-serif' font-size='11' fill='%s'>Order: %s</text>
  %s
</svg>"
            w h w h amber (- w 2) (- h 2) surf bd
            fg (emacs-os-ui-xml-escape (truncate-string-to-width (or title "No Track Playing") 30 nil nil "..."))
            muted (emacs-os-ui-xml-escape (truncate-string-to-width (or artist "Open an audio file in Files") 36 nil nil "..."))
            muted (emacs-os-ui-xml-escape (or meta-line "Symphonia built-in decoder"))
            bars-svg bd (max 2 (- scrub-x 20)) amber scrub-x amber
            muted (funcall fmt-t pos) muted (funcall fmt-t dur)
            amber play-glyph muted (emacs-os-ui-xml-escape order) vol-blocks)))

(provide 'emacs-os-ui)
;;; emacs-os-ui.el ends here
