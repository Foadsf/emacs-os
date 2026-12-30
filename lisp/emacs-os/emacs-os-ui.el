;;; emacs-os-ui.el --- Views, layout and controls of Emacs OS -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; What all screens are made of, in windows and in terminals.
;;
;; A view is a buffer with a function that fills it.  `emacs-os-ui-show'
;; displays one; `emacs-os-ui-render' fills it again, keeping the place, after
;; a change of its data, its width, the theme or the zoom.  A view may have a
;; companion, a second pane that appears only where there is room for it.  A
;; drawer is a narrow view at the right edge.
;;
;; Widths are in units ("u"), the width of an average character: the views do
;; not deal in pixels.  Text is measured with the font it is shown in, so
;; nothing depends on guesses about letter widths, screen resolution or zoom.
;; Rows of controls wrap; columns of tables give way when space is short.

;;; Code:

(require 'cl-lib)
(require 'button)
(require 'face-remap)
(require 'wid-edit)
(require 'seq)
(require 'iso8601)
(require 'text-property-search)
(require 'emacs-os-theme)
(require 'emacs-os-client)

(declare-function emacs-os-sidebar-refresh "emacs-os-sidebar")
(declare-function emacs-os-lock-show "emacs-os-session")

;; ---------------------------------------------------------------------------
;; Measuring
;; ---------------------------------------------------------------------------

(defun emacs-os-svg-available-p ()
  "Return non-nil when SVG images can be displayed."
  (and (display-graphic-p) (image-type-available-p 'svg)))

(defvar emacs-os-ui--cache (make-hash-table :test 'equal)
  "Images and text widths, which depend on theme, zoom and screen.")

(defun emacs-os-ui-factor ()
  "Return device pixels per logical pixel: screen resolution times zoom."
  (if (display-graphic-p)
      ;; At 100% on a 96 dpi screen the default font is 13.6 pixels high.
      (max 0.5 (/ (float (aref (font-info (face-font 'default)) 2)) 13.6))
    1.0))

(defun emacs-os-ui-px (logical)
  "Return LOGICAL pixels in device pixels."
  (max 1 (round (* logical (emacs-os-ui-factor)))))

(defconst emacs-os-ui--unit 7.0
  "Logical pixels in a unit.")

(defun emacs-os-ui-window-width (&optional window)
  "Return the width of WINDOW in units, of which a line can fill all but one."
  (let ((w (or window (emacs-os-ui--window) (selected-window))))
    (if (display-graphic-p (window-frame w))
        (1+ (floor (/ (emacs-os-ui-window-pixels w) (emacs-os-ui-factor) emacs-os-ui--unit)))
      (window-body-width w))))

(defun emacs-os-ui-window-pixels (window)
  "Return how many pixels a line in WINDOW can fill before it wraps.
Without fringes, Emacs keeps a character free for its continuation mark."
  (- (window-body-width window t) (frame-char-width (window-frame window)) 1))

(defconst emacs-os-ui--line 21.0
  "Logical pixels in a line of a view.")

(defun emacs-os-ui-window-height (&optional window)
  "Return the height of WINDOW in lines of a view."
  (let ((w (or window (emacs-os-ui--window) (selected-window))))
    (if (display-graphic-p (window-frame w))
        (floor (/ (window-body-height w t) (emacs-os-ui-factor) emacs-os-ui--line))
      (window-body-height w))))

(defun emacs-os-ui-lines-left ()
  "Return how many lines of the window are free below point, the end of the view."
  (let ((w (or (emacs-os-ui--window) (selected-window))))
    (- (emacs-os-ui-window-height w)
       (if (display-graphic-p (window-frame w))
           (ceiling (/ (cdr (window-text-pixel-size w (point-min) (point) nil 100000)) (emacs-os-ui-factor) emacs-os-ui--line))
         (count-screen-lines (point-min) (point) nil w)))))

(defun emacs-os-ui--frame-width ()
  "Return the width of the frame in units."
  (if (display-graphic-p)
      (floor (/ (frame-inner-width) (emacs-os-ui-factor) emacs-os-ui--unit))
    (frame-width)))

(defun emacs-os-ui--window ()
  "Return the window that shows the current buffer, if any."
  (if (eq (window-buffer) (current-buffer))
      (selected-window)
    (get-buffer-window (current-buffer) t)))

(defun emacs-os-ui-string-width (string)
  "Return the width of STRING in units, as a view shows it."
  (if (display-graphic-p)
      (let ((s (copy-sequence string)))
        (add-face-text-property 0 (length s) 'variable-pitch t s)
        (/ (string-pixel-width s) (emacs-os-ui-factor) emacs-os-ui--unit))
    (string-width string)))

(defun emacs-os-ui--one-line (string limit)
  "Return the start of STRING on one line, cut far beyond LIMIT characters.
Measuring a very long line takes the display engine minutes."
  (let ((string (or string "")))
    (replace-regexp-in-string "[ \t\r\n]+" " "
                              (substring string 0 (min (length string) (max 1 (ceiling limit)))))))

(defun emacs-os-ui-truncate (string width)
  "Shorten STRING to WIDTH units, with an ellipsis if something is cut."
  (setq string (emacs-os-ui--one-line string (* 8 (max 1 width))))
  (cond ((or (length< string 2) (<= (emacs-os-ui-string-width string) width)) string)
        ((not (display-graphic-p)) (truncate-string-to-width string (max 1 (floor width)) nil nil "…"))
        (t (let ((low 0) (high (min (length string) (ceiling (* 4 width)))))
             (while (< low high)
               (let ((mid (/ (+ low high 1) 2)))
                 (if (<= (emacs-os-ui-string-width (concat (substring string 0 mid) "…")) width)
                     (setq low mid)
                   (setq high (1- mid)))))
             (concat (string-trim-right (substring string 0 low)) "…")))))

(defun emacs-os-ui--space-to (units)
  "Return a space that reaches to column UNITS of the text area."
  (propertize " " 'display
              `(space :align-to ,(if (display-graphic-p)
                                     (list (emacs-os-ui-px (* units emacs-os-ui--unit)))
                                   (round units)))))

;; ---------------------------------------------------------------------------
;; Images
;; ---------------------------------------------------------------------------

(defun emacs-os-ui-xml-escape (s)
  "Escape S for use in SVG text."
  (let ((out (or s "")))
    (dolist (pair '(("&" . "&amp;") ("<" . "&lt;") (">" . "&gt;") ("\"" . "&quot;")) out)
      (setq out (string-replace (car pair) (cdr pair) out)))))

(defun emacs-os-ui--remember (key value)
  "Keep VALUE for KEY in the cache, which starts again when it is full.
A playing track alone makes a new picture every second."
  (when (> (hash-table-count emacs-os-ui--cache) 2000) (clrhash emacs-os-ui--cache))
  (puthash key value emacs-os-ui--cache))

(defun emacs-os-ui-svg (width height body)
  "Return an image of WIDTH by HEIGHT logical pixels that contains BODY."
  (let ((key (list width height body (emacs-os-ui-factor))))
    (or (gethash key emacs-os-ui--cache)
        (emacs-os-ui--remember
         key
         (create-image
          (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' viewBox='0 0 %s %s'>%s</svg>"
                  (emacs-os-ui-px width) (emacs-os-ui-px height) width height body)
          'svg t :ascent 'center :scale 1)))))

(defun emacs-os-ui--text-width (text size &optional bold)
  "Return the width in logical pixels of TEXT in an image.
SIZE is the font size in logical pixels; BOLD means semi-bold."
  (let ((key (list 'text text size bold)))
    (or (gethash key emacs-os-ui--cache)
        (emacs-os-ui--remember
         key
         (let* ((face `(:family ,(emacs-os-ui-font)
                        :height ,(round (* size 7.5 (/ (emacs-os-zoom-percent) 100.0)))
                        :weight ,(if bold 'semi-bold 'normal)))
                ;; The size that Emacs chose for this face is a whole number of
                ;; pixels, and about 5% less than that of the image.
                (font (font-at 0 nil (propertize "x" 'face face))))
           (/ (* (string-pixel-width (propertize text 'face face)) size)
              (float (aref (font-info font) 2))))))))

(defun emacs-os-ui--fit-text (text width size &optional bold)
  "Shorten TEXT to WIDTH logical pixels in font SIZE, BOLD or not."
  (let ((text (emacs-os-ui--one-line text (max 1 width))))
    (if (<= (emacs-os-ui--text-width text size bold) width)
        text
      (let ((low 0) (high (length text)))
        (while (< low high)
          (let ((mid (/ (+ low high 1) 2)))
            (if (<= (emacs-os-ui--text-width (concat (substring text 0 mid) "…") size bold) width)
                (setq low mid)
              (setq high (1- mid)))))
        (concat (string-trim-right (substring text 0 low)) "…")))))

(defun emacs-os-ui--svg-text (x y text size color &optional bold anchor)
  "Return SVG for TEXT at X, Y in font SIZE and COLOR.
BOLD means semi-bold.  ANCHOR is an SVG text-anchor."
  (format "<text x='%s' y='%s' font-family='%s, sans-serif' font-size='%s' font-weight='%s' fill='%s'%s>%s</text>"
          x y (emacs-os-ui-xml-escape (emacs-os-ui-font)) size (if bold 600 400) color
          (if anchor (format " text-anchor='%s'" anchor) "")
          (emacs-os-ui-xml-escape text)))

(defun emacs-os-ui--svg-icon (name x y size color)
  "Return SVG for icon NAME of SIZE at X, Y in COLOR."
  (format "<g transform='translate(%s,%s) scale(%s)' fill='none' stroke='%s' stroke-width='1.9' stroke-linecap='round' stroke-linejoin='round'>%s</g>"
          x y (/ size 24.0) color
          (or (alist-get name emacs-os-svg--icon-paths) "")))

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
    (check    . "<path d='M5 13l4 4L19 7'/>")
    (apps     . "<rect x='4' y='4' width='6.5' height='6.5' rx='1.5'/><rect x='13.5' y='4' width='6.5' height='6.5' rx='1.5'/><rect x='4' y='13.5' width='6.5' height='6.5' rx='1.5'/><rect x='13.5' y='13.5' width='6.5' height='6.5' rx='1.5'/>")
    (activity . "<path d='M3 12h4l3-8 4 16 3-8h4'/>")
    (clipboard . "<rect x='5' y='4.5' width='14' height='16.5' rx='2'/><path d='M9 3h6v4H9z'/>")
    (warning  . "<path d='M12 3.5l9.5 16.5h-19z'/><path d='M12 10v4.5M12 17.2v.1'/>")
    (bell     . "<path d='M6 17V11a6 6 0 0112 0v6l1.5 2h-15z'/><path d='M10 21.5h4'/>")
    (lock     . "<rect x='5' y='11' width='14' height='10' rx='2'/><path d='M8 11V8a4 4 0 018 0v3'/>")
    (keyboard . "<rect x='2.5' y='6' width='19' height='12' rx='2'/><path d='M6 10h.1M10 10h.1M14 10h.1M18 10h.1M8 14h8'/>")
    (trash    . "<path d='M4 7h16M9 7V4h6v3M6 7l1 14h10l1-14M10 11v6M14 11v6'/>")
    (history  . "<path d='M4 12a8 8 0 108-8 8.5 8.5 0 00-6.5 3'/><path d='M5 3v4.5h4.5M12 8v4.5l3 2'/>")
    (weather  . "<circle cx='9' cy='9' r='3.5'/><path d='M9 2.5v1M2.5 9h1M4.4 4.4l.7.7M13.6 4.4l-.7.7'/><path d='M8.5 20h8.5a3.5 3.5 0 00.5-7 5 5 0 00-9.6 1A3 3 0 008.5 20z'/>"))
  "Clean stroke-based SVG icon paths on a 24x24 viewBox.")

(defun emacs-os-svg-icon-string (name &optional color size fallback)
  "Return a string that shows icon NAME, or FALLBACK in a terminal.
COLOR defaults to the muted one, SIZE to 16 logical pixels."
  (let ((color (or color (emacs-os-color 'muted)))
        (size (or size 16))
        (text (or fallback "•")))
    (if (emacs-os-svg-available-p)
        (propertize text 'display
                    (emacs-os-ui-svg size size (emacs-os-ui--svg-icon name 0 0 size color)))
      (propertize text 'face `(:foreground ,color)))))

;; ---------------------------------------------------------------------------
;; Views
;; ---------------------------------------------------------------------------

(defvar-local emacs-os-view-render-function nil
  "Function without arguments that fills this view.")
(defvar-local emacs-os-view-max-width nil
  "Widest useful text width in units; a wider window centers the text.")
(defvar-local emacs-os-view-companion nil
  "Companion pane: a list (NAME RENDER . OPTIONS), or nil.
See `emacs-os-ui-place-pane' for OPTIONS, a plist.  With `:follow' in it
the companion is about the current item of the view.")
(defvar-local emacs-os-view-tall nil
  "Non-nil if this view also depends on the height of its window.")
(defvar-local emacs-os-view--rendered-size nil
  "What `emacs-os-ui--size' returned when this view was filled.")
(defvar-local emacs-os-view--followed nil
  "Item that the companion of this view shows.")
(defvar-local emacs-os-view--background nil)
(defvar-local emacs-os-view--fresh t
  "Non-nil until the view has been filled once.")

(defvar emacs-os-view-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map (make-composed-keymap button-buffer-map special-mode-map))
    (define-key map "g" #'emacs-os-ui-refresh)
    (define-key map "q" #'emacs-os-ui-back)
    (define-key map (kbd "<down>") #'emacs-os-ui-next)
    (define-key map (kbd "<up>") #'emacs-os-ui-previous)
    (define-key map (kbd "<right>") #'forward-button)
    (define-key map (kbd "<left>") #'backward-button)
    (define-key map (kbd "RET") #'emacs-os-ui-push)
    (define-key map (kbd "<home>") #'beginning-of-buffer)
    (define-key map (kbd "<end>") #'end-of-buffer)
    (define-key map (kbd "M-<left>") #'emacs-os-ui-back)
    (define-key map (kbd "C-s") #'emacs-os-ui-nothing-to-save)
    (define-key map [remap undo] #'emacs-os-ui-nothing-to-undo)
    (define-key map [remap query-replace] #'emacs-os-ui-nothing-to-replace)
    (define-key map [remap undo-redo] #'emacs-os-ui-nothing-to-undo)
    map)
  "Keys of all views.")

(define-derived-mode emacs-os-view-mode special-mode "View"
  "Mode of all Emacs OS screens."
  (setq-local truncate-lines nil
              word-wrap t
              truncate-partial-width-windows nil
              cursor-type nil
              cursor-in-non-selected-windows nil
              header-line-format nil
              line-spacing (if (display-graphic-p) 0.18 nil)
              buffer-undo-list t
              left-margin-width 2
              right-margin-width 2
              ;; A margin would scroll a list that just fits.
              scroll-margin 0)
  (buffer-face-set 'variable-pitch)
  (add-hook 'post-command-hook #'emacs-os-ui--show-focus nil t))

(defvar-local emacs-os-view--current nil
  "Overlay over the current item, the one that commands act on.")

(defun emacs-os-ui--mark-item ()
  "Make the item on this line, if there is one, the current one."
  (let ((start (line-beginning-position)))
    (when (get-text-property start 'emacs-os-item)
      (unless emacs-os-view--current
        (setq emacs-os-view--current (make-overlay start start)))
      (move-overlay emacs-os-view--current start (min (point-max) (1+ (line-end-position))))
      (overlay-put emacs-os-view--current 'face
                   (unless (get-text-property start 'emacs-os-selected) 'emacs-os-current-face)))))

(defun emacs-os-ui--show-focus ()
  "Show which item or control has the focus."
  (emacs-os-ui--mark-item)
  (setq cursor-type (and (button-at (point))
                         (not (get-text-property (line-beginning-position) 'emacs-os-item))
                         (not (mouse-event-p last-command-event))
                         (if (display-graphic-p) 'hollow t)))
  (emacs-os-ui--follow-item))

(defvar emacs-os-ui--follow-timer nil)

(defun emacs-os-ui--follow-item ()
  "Show the current item in the companion, soon, if it follows this view."
  (when (plist-get (cddr emacs-os-view-companion) :follow)
    (let ((item (emacs-os-ui-item)) (name (car emacs-os-view-companion)))
      (when (and item (emacs-os-ui-companion-p) (not (equal item emacs-os-view--followed)))
        (setq emacs-os-view--followed item)
        (when emacs-os-ui--follow-timer (cancel-timer emacs-os-ui--follow-timer))
        (setq emacs-os-ui--follow-timer
              (run-with-timer 0.12 nil
                              (lambda ()
                                (setq emacs-os-ui--follow-timer nil)
                                (when (get-buffer-window name) (emacs-os-ui-render name)))))))))

(defun emacs-os-ui-followed ()
  "Return the current item of the view that this buffer is the companion of."
  (when-let* ((window (window-parameter (emacs-os-ui--window) 'emacs-os-companion)))
    (with-current-buffer (window-buffer window)
      (setq emacs-os-view--followed (emacs-os-ui-item)))))

(defun emacs-os-ui-nothing-to-replace ()
  "Say that this view has no text to change."
  (interactive)
  (message "Open a file to replace text in it."))

(defun emacs-os-ui-nothing-to-undo ()
  "Say that this view has nothing to undo."
  (interactive)
  (message "There is nothing to undo here."))

(defun emacs-os-ui-nothing-to-save ()
  "Say that this view has nothing to save."
  (interactive)
  (message "Everything here is saved already."))

(defun emacs-os-ui-push ()
  "Press the control at point, or the first one on the line."
  (interactive)
  (let ((button (or (button-at (point))
                    (save-excursion
                      (forward-line 0)
                      (or (button-at (point))
                          (let ((next (next-button (point))))
                            (and next (<= (button-start next) (line-end-position)) next)))))))
    (if button (push-button (button-start button))
      (message "Nothing to open here."))))

(defun emacs-os-ui--item-p (pos)
  "Return non-nil if an item (a row that does something) starts at POS."
  (get-text-property pos 'emacs-os-item))

(defun emacs-os-ui-next (&optional n)
  "Move down N items; scroll where there are none."
  (interactive "p")
  (let ((n (or n 1)) (start (point)) (step nil))
    (setq step (if (< n 0) -1 1))
    (dotimes (_ (abs n))
      (let ((here (point)) (found nil))
        (while (and (not found) (zerop (forward-line step)) (not (and (> step 0) (eobp))))
          (when (emacs-os-ui--item-p (point)) (setq found t)))
        (unless found (goto-char here))))
    (when (= (point) start)
      (condition-case nil
          (if (> step 0) (scroll-up-line) (scroll-down-line))
        (error nil)))))

(defun emacs-os-ui-previous (&optional n)
  "Move up N items; scroll where there are none."
  (interactive "p")
  (emacs-os-ui-next (- (or n 1))))

(defun emacs-os-ui-item ()
  "Return the data of the current item: on this line, or the last one used."
  (or (get-text-property (line-beginning-position) 'emacs-os-item)
      (and emacs-os-view--current (overlay-buffer emacs-os-view--current)
           (get-text-property (overlay-start emacs-os-view--current) 'emacs-os-item))))

(defun emacs-os-ui-first-item ()
  "Go to the first item of the view in the selected window."
  (goto-char (point-min))
  (while (and (not (emacs-os-ui--item-p (point))) (zerop (forward-line 1)) (not (eobp))))
  (if (emacs-os-ui--item-p (point))
      (progn (emacs-os-ui--mark-item)
             (emacs-os-ui--follow-item))
    (goto-char (point-min))))

(defun emacs-os-ui--set-background (key)
  "Give the current buffer the background of palette KEY."
  (when emacs-os-view--background
    (face-remap-remove-relative emacs-os-view--background))
  (setq emacs-os-view--background
        (and key (face-remap-add-relative 'default :background (emacs-os-color key)))))

(defun emacs-os-ui--set-margins (window)
  "Center the text of the current view in WINDOW.
Text in a companion begins at its left edge, beside or below the view."
  (let* ((char (if (display-graphic-p) (frame-char-width) 1))
         (total (+ (window-body-width window t)
                   (* char (+ (or (car (window-margins window)) 0)
                              (or (cdr (window-margins window)) 0)))))
         (narrow (< (/ total (float char)) 60))
         (margin (if narrow 1 2)) (right margin)
         (pane (window-parameter window 'emacs-os-companion))
         (most (if pane 110 emacs-os-view-max-width))
         (max-px (and most (if (display-graphic-p) (emacs-os-ui-px (* most emacs-os-ui--unit)) most))))
    (when (and max-px (> (- total (* 2 margin char)) max-px))
      (setq right (/ (- total max-px) (if pane 1 2) char))
      (if pane (setq right (- right margin)) (setq margin right)))
    (setq left-margin-width margin right-margin-width right)
    (set-window-margins window margin right)))

(defun emacs-os-ui--place (window)
  "Return what `emacs-os-ui--restore-place' needs for WINDOW."
  (with-current-buffer (window-buffer window)
    (save-excursion
      (let ((point (window-point window)))
        (goto-char point)
        (list window
              (get-text-property (line-beginning-position) 'emacs-os-id)
              (line-number-at-pos point)
              (- point (line-beginning-position))
              (line-number-at-pos (window-start window)))))))

(defun emacs-os-ui--restore-place (place)
  "Go back to PLACE after the buffer was filled again."
  (pcase-let ((`(,window ,id ,line ,column ,start) place))
    (save-excursion
      (goto-char (point-min))
      (forward-line (1- start))
      (set-window-start window (point) t)
      (goto-char (point-min))
      (let ((match (and id (text-property-search-forward 'emacs-os-id id #'equal))))
        (if match
            (goto-char (prop-match-beginning match))
          (goto-char (point-min))
          (forward-line (1- line))))
      (set-window-point window (min (line-end-position) (+ (point) column))))))

(defun emacs-os-ui--size (window)
  "Return the size of WINDOW as far as its view depends on it."
  (cons (window-body-width window t)
        (and (buffer-local-value 'emacs-os-view-tall (window-buffer window)) (window-body-height window t))))

(defun emacs-os-ui-render (&optional buffer)
  "Fill the view in BUFFER (default: the current one) again."
  (when-let* ((buf (get-buffer (or buffer (current-buffer)))))
    (with-current-buffer buf
      (when emacs-os-view-render-function
        (let* ((inhibit-read-only t)
               (inhibit-redisplay t)
               (windows (get-buffer-window-list buf nil t))
               (window (or (emacs-os-ui--window) (selected-window)))
               (places (and (not emacs-os-view--fresh) (mapcar #'emacs-os-ui--place windows)))
               (current (and emacs-os-view--current (overlay-buffer emacs-os-view--current)
                             (get-text-property (overlay-start emacs-os-view--current) 'emacs-os-id))))
          (dolist (w windows) (emacs-os-ui--set-margins w))
          (setq emacs-os-view--rendered-size (emacs-os-ui--size window))
          (setq line-spacing (if (display-graphic-p) 0.18 nil))
          ;; The hooks of a form fail when its fields are gone.
          (let ((inhibit-modification-hooks t))
            (remove-overlays)
            (setq emacs-os-view--current nil)
            (erase-buffer)
            (setq widget-field-list nil widget-field-new nil))
          (condition-case err
              (funcall emacs-os-view-render-function)
            (emacs-os-locked
             (erase-buffer)
             (run-at-time 0 nil #'emacs-os-lock-show))
            (emacs-os-rpc-error
             (erase-buffer)
             (emacs-os-ui-insert-problem err)))
          (setq emacs-os-view--fresh nil)
          (set-buffer-modified-p nil)
          (goto-char (point-min))
          (when current
            (save-excursion
              (when-let* ((match (text-property-search-forward 'emacs-os-id current #'equal)))
                (goto-char (prop-match-beginning match))
                (emacs-os-ui--mark-item))))
          (dolist (w windows)
            (set-window-start w (point-min) t)
            (set-window-point w (point-min)))
          (mapc #'emacs-os-ui--restore-place places)
          (when (eq (window-buffer) buf)
            (goto-char (window-point))))))))

(defun emacs-os-ui-refresh ()
  "Load this view again."
  (interactive)
  (emacs-os-ui-render)
  (when-let* ((companion (emacs-os-ui--companion-window)))
    (emacs-os-ui-render (window-buffer companion))))

(defun emacs-os-ui-refresh-all ()
  "Draw all visible views again, after a change of the theme or zoom."
  (clrhash emacs-os-ui--cache)
  (dolist (w (window-list-1 nil 'nomini t))
    (with-current-buffer (window-buffer w)
      (when (derived-mode-p 'emacs-os-view-mode)
        (when emacs-os-view--background
          (emacs-os-ui--set-background 'bg-alt))
        (emacs-os-ui-render))))
  (when (fboundp 'emacs-os-sidebar-refresh)
    (emacs-os-sidebar-refresh)))

(defun emacs-os-ui-main-window ()
  "Return the window to open views in."
  (let ((ok (lambda (w)
              (not (or (window-parameter w 'window-side)
                       (window-parameter w 'emacs-os-companion)
                       (window-minibuffer-p w))))))
    (cond ((funcall ok (selected-window)) (selected-window))
          ;; From a drawer, the rail or a companion: the last main window.
          ((car (seq-sort-by #'window-use-time #'> (seq-filter ok (window-list)))))
          (t (selected-window)))))

(defun emacs-os-ui--companion-window (&optional window)
  "Return the companion pane of WINDOW (default: the selected one)."
  (let ((w (window-parameter (or window (selected-window)) 'emacs-os-companion-window)))
    (and (window-live-p w) w)))

(defun emacs-os-ui-companion-p ()
  "Return non-nil if the current view has its companion next to it."
  (when-let* ((w (emacs-os-ui--window))) (emacs-os-ui--companion-window w)))

(defun emacs-os-ui--close-companion (window)
  "Remove the companion pane of WINDOW."
  (when-let* ((companion (emacs-os-ui--companion-window window)))
    (ignore-errors (delete-window companion)))
  (set-window-parameter window 'emacs-os-companion-room nil)
  (set-window-parameter window 'emacs-os-companion-window nil))

(defun emacs-os-ui--setup-view (name render background)
  "Return view buffer NAME, filled by RENDER on BACKGROUND."
  (let ((buf (get-buffer-create name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'emacs-os-view-mode)
        (emacs-os-view-mode)
        (emacs-os-ui--set-background background))
      (setq emacs-os-view-render-function render))
    buf))

(defun emacs-os-ui-place-pane (options width height)
  "Return where a companion pane with OPTIONS goes in WIDTH units and HEIGHT lines.
The value is nil if there is no room for it, or a cons of `right' or
`below' and the part of the space that the main view keeps.

In the plist OPTIONS, `:min' and `:max' are the least and the widest useful
width of the main view, `:pane' and `:pane-max' those of the companion, and
`:share' is the part of the width that the main view has in between.  From
the height `:below' on, the companion goes below a view that is narrow, or
taller than wide; the main view then keeps `:below-share'.  Without `:below'
the view shows it as part of its own text."
  (let* ((least (or (plist-get options :min) 56)) (most (or (plist-get options :max) 130))
         (pane (or (plist-get options :pane) 44)) (pane-most (or (plist-get options :pane-max) 110))
         (below (plist-get options :below))
         ;; A line is three units high, or two columns of a terminal.
         (tall (> (* height (if (display-graphic-p) 3 2)) (* 1.1 width)))
         (beside (>= width (+ least pane))))
    (cond
     ((and below (>= height below) (or tall (not beside)))
      (cons 'below (or (plist-get options :below-share) 0.5)))
     (beside
      (let* ((main (max least (min most (- width pane) (* width (or (plist-get options :share) 0.5)))))
             (spare (- width main pane-most)))
        ;; More than the pane can use: the main view first, then both alike.
        (when (> spare 0)
          (let ((more (min spare (max 0 (- most main)))))
            (setq main (+ main more (/ (- spare more) 2.0)))))
        (cons 'right (/ main (float width))))))))

(defun emacs-os-ui--room (window)
  "Return the width in units and the height in lines of WINDOW with its companion."
  (let* ((companion (emacs-os-ui--companion-window window))
         (side (and companion (window-parameter companion 'emacs-os-companion-side)))
         (graphic (display-graphic-p (window-frame window)))
         (unit (if graphic (* (emacs-os-ui-factor) emacs-os-ui--unit) 1))
         (line (if graphic (* (emacs-os-ui-factor) emacs-os-ui--line) 1)))
    ;; Without the margins and the border, and without the status line.
    (cons (- (floor (/ (+ (window-pixel-width window) (if (eq side 'right) (window-pixel-width companion) 0)) unit)) 5)
          (- (floor (/ (+ (window-pixel-height window) (if (eq side 'below) (window-pixel-height companion) 0)) line)) 1))))

(defun emacs-os-ui-pane-fits-p (options)
  "Return non-nil if the main window has room for a companion with OPTIONS."
  (let ((room (emacs-os-ui--room (emacs-os-ui-main-window))))
    (emacs-os-ui-place-pane options (car room) (cdr room))))

(defun emacs-os-ui--resize-main (window size horizontal)
  "Give WINDOW a SIZE in pixels, HORIZONTAL or not, at the cost of its companion."
  (let ((delta (- size (if horizontal (window-pixel-width window) (window-pixel-height window)))))
    (unless (zerop delta)
      (let ((window-combination-resize nil))
        (ignore-errors (window-resize window delta horizontal t t))))))

(defun emacs-os-ui--sync-companion (window)
  "Open, move or close the companion pane of WINDOW, according to its size.
A size that the user gave the panes stays until the room for them changes."
  (let* ((spec (buffer-local-value 'emacs-os-view-companion (window-buffer window)))
         (room (emacs-os-ui--room window))
         (key (list (window-buffer window) (car spec) room))
         (place (and spec (emacs-os-ui-place-pane (cddr spec) (car room) (cdr room))))
         (side (car place)) (horizontal (eq side 'right))
         (companion (emacs-os-ui--companion-window window)))
    (when (and companion (not (eq side (window-parameter companion 'emacs-os-companion-side))))
      (emacs-os-ui--close-companion window)
      (setq companion nil))
    (when place
      (let ((buf (emacs-os-ui--setup-view (nth 0 spec) (nth 1 spec) 'bg-alt))
            (old (and companion (window-parameter window 'emacs-os-companion-room))))
        (with-current-buffer buf (setq emacs-os-view-tall t))
        (unless companion
          (setq companion (let ((window-combination-resize nil) (ignore-window-parameters t))
                            (split-window window nil side)))
          (set-window-parameter window 'emacs-os-companion-window companion)
          (set-window-parameter companion 'emacs-os-companion window)
          (set-window-parameter companion 'emacs-os-companion-side side))
        (unless (equal key old)
          (emacs-os-ui--resize-main
           window
           (round (* (cdr place) (if horizontal (+ (window-pixel-width window) (window-pixel-width companion))
                                   (+ (window-pixel-height window) (window-pixel-height companion)))))
           horizontal)
          (set-window-parameter window 'emacs-os-companion-fit (not horizontal)))
        (unless (eq (window-buffer companion) buf)
          (set-window-dedicated-p companion nil)
          (set-window-buffer companion buf))
        (set-window-dedicated-p companion 'side)))
    (set-window-parameter window 'emacs-os-companion-room key)))

(defun emacs-os-ui--fit-main (window)
  "Make WINDOW as high as its view, with the rest for the companion below it."
  (when (window-parameter window 'emacs-os-companion-fit)
    (set-window-parameter window 'emacs-os-companion-fit nil)
    (when-let* ((companion (emacs-os-ui--companion-window window))
                ((not (buffer-local-value 'emacs-os-view-tall (window-buffer window)))))
      (let* ((total (+ (window-pixel-height window) (window-pixel-height companion)))
             (line (if (display-graphic-p) (emacs-os-ui-px emacs-os-ui--line) 1))
             (text (+ (cdr (window-text-pixel-size window nil nil nil 100000)) (* 2 line))))
        ;; A list for which there is room is not cut either.
        (when (or (< text (window-pixel-height window)) (<= text (* 0.68 total)))
          (emacs-os-ui--resize-main window (max text (round (* 0.33 total))) nil)
          ;; All of it is visible now, also if it was scrolled before.
          (set-window-start window (with-current-buffer (window-buffer window) (point-min)) t))))))

(cl-defun emacs-os-ui-show (name render &key keymap companion max-width tall)
  "Show the view in buffer NAME, which RENDER fills, in the main window.
KEYMAP has keys of its own.  See `emacs-os-view-companion' for COMPANION,
`emacs-os-view-max-width' for MAX-WIDTH and `emacs-os-view-tall' for TALL.
Return the buffer."
  (let* ((window (emacs-os-ui-main-window))
         (buf (emacs-os-ui--setup-view name render nil))
         (other (and (not (eq (window-buffer window) buf)) (window-buffer window))))
    (select-window window)
    (with-current-buffer buf
      (setq emacs-os-view-companion companion
            emacs-os-view-max-width max-width
            emacs-os-view-tall tall)
      (when keymap
        (unless (keymap-parent keymap)
          (set-keymap-parent keymap emacs-os-view-mode-map))
        (use-local-map keymap)))
    (when (and other (with-current-buffer other (not (equal emacs-os-view-companion companion))))
      (emacs-os-ui--close-companion window))
    (switch-to-buffer buf nil t)
    (emacs-os-ui--sync-companion window)
    (with-current-buffer buf
      (emacs-os-ui-render)
      (when (and (plist-get (cddr companion) :follow) (not (emacs-os-ui-item)))
        (emacs-os-ui-first-item)))
    (emacs-os-ui--fit-main window)
    (when-let* ((c (emacs-os-ui--companion-window window)))
      (emacs-os-ui-render (window-buffer c)))
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))
    buf))

(defun emacs-os-ui-render-companion ()
  "Fill the companion of the current view again."
  (when-let* ((c (emacs-os-ui-companion-p)))
    (emacs-os-ui-render (window-buffer c))))

(cl-defun emacs-os-ui-drawer (name render &key (width 46) keymap)
  "Show the view in buffer NAME, which RENDER fills, at the right edge.
WIDTH is in units.  Where that leaves too little for the main view, it
takes the main window instead.  See `emacs-os-ui-show' for KEYMAP."
  (let ((buf (emacs-os-ui--setup-view name render 'bg-alt)))
    (with-current-buffer buf
      (when keymap
        (unless (keymap-parent keymap)
          (set-keymap-parent keymap emacs-os-view-mode-map))
        (use-local-map keymap)))
    (if (< (emacs-os-ui--frame-width) (+ width 66))
        (progn
          (select-window (emacs-os-ui-main-window))
          (emacs-os-ui--close-companion (selected-window))
          (switch-to-buffer buf nil t))
      (let* ((columns (if (display-graphic-p)
                          (/ (emacs-os-ui-px (* width emacs-os-ui--unit)) (frame-char-width))
                        width))
             (old (get-window-with-predicate
                   (lambda (w) (eq (window-parameter w 'window-side) 'right))))
             (window (or old
                         (display-buffer-in-side-window
                          buf `((side . right) (slot . 0) (window-width . ,columns)
                                (preserve-size . (t . nil)))))))
        (set-window-dedicated-p window nil)
        (set-window-buffer window buf)
        (set-window-dedicated-p window 'side)
        (select-window window)))
    (emacs-os-ui-render buf)
    buf))

(defun emacs-os-ui-back ()
  "Close this drawer, or go back to the view before this one."
  (interactive)
  (cond ((eq (window-parameter nil 'window-side) 'right) (delete-window))
        ((window-parameter nil 'window-side))
        (t (let ((window (emacs-os-ui-main-window)))
             (select-window window)
             (emacs-os-ui--close-companion window)
             (unless (switch-to-prev-buffer window)
               (message "This is the first view."))
             (when (derived-mode-p 'emacs-os-view-mode)
               (emacs-os-ui--sync-companion window)
               (emacs-os-ui-refresh))
             (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))))

(defun emacs-os-ui-visit (buffer)
  "Show BUFFER, a view or a file, in the main window."
  (let ((window (emacs-os-ui-main-window)))
    (select-window window)
    (unless (eq (window-buffer window) buffer)
      (emacs-os-ui--close-companion window)
      (switch-to-buffer buffer nil t))
    (when (derived-mode-p 'emacs-os-view-mode)
      (emacs-os-ui--sync-companion window)
      (emacs-os-ui-refresh))
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))

;; Follow changes of the window size, wherever they come from.

(defvar emacs-os-ui--resize-timer nil)

(defun emacs-os-ui--resized (&optional _frame)
  "Schedule drawing the views that have a new width."
  (unless emacs-os-ui--resize-timer
    (setq emacs-os-ui--resize-timer
          (run-with-timer 0.12 nil #'emacs-os-ui--follow-size))))

(defun emacs-os-ui--follow-size ()
  "Draw all views again whose window has another width now.
Behind a prompt no window is opened or closed, since the prompt brings
back the windows that it found.  That follows when it ends."
  (setq emacs-os-ui--resize-timer nil)
  (force-mode-line-update t)
  (let ((prompt (active-minibuffer-window)))
    (if prompt
        (add-hook 'minibuffer-exit-hook #'emacs-os-ui--resized)
      (remove-hook 'minibuffer-exit-hook #'emacs-os-ui--resized)
      (when (fboundp 'emacs-os-sidebar-sync-width) (emacs-os-sidebar-sync-width)))
    (unless prompt
      (dolist (w (window-list nil 'nomini))
        (when (and (window-live-p w)
                   (not (window-parameter w 'window-side)) (not (window-parameter w 'emacs-os-companion))
                   (with-current-buffer (window-buffer w) (derived-mode-p 'emacs-os-view-mode)))
          (emacs-os-ui--sync-companion w))))
    ;; The rail and the main views first: a companion can depend on them.
    (dolist (w (seq-sort-by (lambda (w) (if (window-parameter w 'emacs-os-companion) 1 0)) #'< (window-list nil 'nomini)))
      (when (window-live-p w)
        (with-current-buffer (window-buffer w)
          (when (and (derived-mode-p 'emacs-os-view-mode)
                     ;; A prompt with several lines takes them from the views for a moment.
                     (if prompt (not (eql (car emacs-os-view--rendered-size) (car (emacs-os-ui--size w))))
                       (not (equal emacs-os-view--rendered-size (emacs-os-ui--size w)))))
            (emacs-os-ui-render)
            (emacs-os-ui--fit-main w)
            (when prompt (setq emacs-os-view--rendered-size nil))))))))

(declare-function emacs-os-sidebar-sync-width "emacs-os-sidebar")

(add-hook 'window-size-change-functions #'emacs-os-ui--resized)

;; ---------------------------------------------------------------------------
;; Controls
;; ---------------------------------------------------------------------------

(defun emacs-os-ui-run (action)
  "Run the function or command ACTION of a control.
A prompt that is still open is given up first."
  (if (> (minibuffer-depth) 0)
      (progn (run-at-time 0 nil #'emacs-os-ui-run action)
             (abort-recursive-edit))
    (condition-case err
        (if (commandp action) (call-interactively action) (funcall action))
      (emacs-os-locked (emacs-os-lock-show))
      (emacs-os-rpc-error (message "%s" (emacs-os-error-text err))))))

;; `make-text-button' puts its face over the faces that the text has.  The
;; face of a type is only used where the text has none.
(define-button-type 'emacs-os-ui-control 'face nil 'follow-link t)

(defun emacs-os-ui-button (text action &rest properties)
  "Return TEXT as a button that runs ACTION.
PROPERTIES are further text properties."
  (apply #'make-text-button text nil
         'action (lambda (_) (emacs-os-ui-run action))
         'type 'emacs-os-ui-control
         'mouse-face (unless (plist-get properties 'display) 'highlight)
         'help-echo nil
         properties))

(defun emacs-os-ui-pill (label &optional icon action &rest options)
  "Return a button LABEL with ICON that runs ACTION.
OPTIONS: `:primary' for the main action or the active choice, `:danger'
for one that destroys something, `:key' for the text of its shortcut."
  (let* ((primary (plist-get options :primary))
         (danger (plist-get options :danger))
         (key (plist-get options :key))
         (help (if key (format "%s  (%s)" label key) label)))
    (if (emacs-os-svg-available-p)
        (let* ((bg (emacs-os-color (if primary 'amber 'surface)))
               (fg (emacs-os-color (cond (primary 'amber-fg) (danger 'danger) (t 'fg))))
               (border (emacs-os-color (if primary 'amber 'border)))
               (key-width (if key (+ 10 (emacs-os-ui--text-width key 10.5)) 0))
               (x 11) (parts nil) (w 0))
          (when (and icon (alist-get icon emacs-os-svg--icon-paths))
            (push (emacs-os-ui--svg-icon icon x 7 16 fg) parts)
            (setq x (+ x 22)))
          (push (emacs-os-ui--svg-text x 19.5 label 12.5 fg primary) parts)
          (setq x (+ x (emacs-os-ui--text-width label 12.5 primary)))
          (when key
            (setq x (+ x 8))
            (push (format "<rect x='%s' y='7' width='%s' height='16' rx='4' fill='%s' fill-opacity='%s' stroke='%s' stroke-width='0.8'/>"
                          x key-width (emacs-os-color 'bg-alt) (if primary 0 1) (if primary fg border))
                  parts)
            (push (emacs-os-ui--svg-text (+ x (/ key-width 2.0)) 18.8 key 10.5
                                         (if primary fg (emacs-os-color 'muted)) nil "middle")
                  parts)
            (setq x (+ x key-width -3)))
          (setq w (ceiling (+ x 11)))
          (emacs-os-ui-button
           label action 'help-echo help 'pointer 'hand
           'display (emacs-os-ui-svg
                     w 30
                     (concat (format "<rect x='0.75' y='0.75' width='%s' height='28.5' rx='7' fill='%s' stroke='%s'/>"
                                     (- w 1.5) bg border)
                             (apply #'concat (nreverse parts))))))
      (emacs-os-ui-button
       (concat " " (if key (concat key " ") "") label " ") action
       'help-echo help
       'face (cond (primary 'emacs-os-bar-active-face)
                   (danger '(emacs-os-danger-face emacs-os-button-face))
                   (t 'emacs-os-button-face))))))

(defun emacs-os-ui-link (label action &rest options)
  "Return a small button LABEL that runs ACTION, for use in rows.
With `:danger' in OPTIONS it is one that destroys something."
  (emacs-os-ui-button label action
                      'face (if (plist-get options :danger) 'emacs-os-danger-face 'emacs-os-accent-face)))

(defun emacs-os-ui--pill-width (pill)
  "Return the width of the string PILL in units."
  (let ((image (get-text-property 0 'display pill)))
    (if image
        (/ (car (image-size image t)) (emacs-os-ui-factor) emacs-os-ui--unit)
      (emacs-os-ui-string-width pill))))

(defun emacs-os-ui-insert-pills (&rest pills)
  "Insert a row of PILLS, strings from `emacs-os-ui-pill' or nil.
The row wraps where the window ends."
  (let* ((width (1- (emacs-os-ui-window-width)))
         (gap (if (display-graphic-p) 0.9 1))
         (x 0))
    (dolist (pill (delq nil (flatten-tree pills)))
      (let ((w (emacs-os-ui--pill-width pill)))
        (when (and (> x 0) (> (+ x gap w) width))
          (insert (if (display-graphic-p) (propertize "\n" 'line-spacing 6) "\n"))
          (setq x 0))
        (when (> x 0)
          (insert (if (display-graphic-p)
                      (propertize " " 'display `(space :width (,(emacs-os-ui-px (* gap emacs-os-ui--unit)))))
                    " "))
          (setq x (+ x gap)))
        (insert pill)
        (setq x (+ x w))))
    (insert "\n")))

;; ---------------------------------------------------------------------------
;; Questions
;; ---------------------------------------------------------------------------

(defun emacs-os-ui-completions (names)
  "Return a completion table that shows NAMES in their order."
  (lambda (string predicate action)
    (if (eq action 'metadata)
        '(metadata (display-sort-function . identity) (cycle-sort-function . identity))
      (complete-with-action action names string predicate))))

(defun emacs-os-ui-choose (prompt choices)
  "Ask with PROMPT for one of CHOICES and return its value.
CHOICES are strings, or conses of a string and a value."
  (let ((table nil))
    (dolist (c choices)
      (let* ((name (if (consp c) (car c) c)) (unique name) (n 1))
        (while (assoc unique table)
          (setq unique (format "%s (%d)" name (cl-incf n))))
        (push (cons unique (if (consp c) (cdr c) c)) table)))
    (setq table (nreverse table))
    (cdr (assoc (completing-read prompt (emacs-os-ui-completions (mapcar #'car table)) nil t) table))))

(defun emacs-os-ui-read (prompt &optional initial)
  "Ask for a text with PROMPT, starting with INITIAL; nil if it is empty."
  (let ((text (string-trim (read-string prompt initial))))
    (unless (string-empty-p text) text)))

(defun emacs-os-ui-when (iso &optional long)
  "Return the time ISO in words, short unless LONG."
  (let ((time (and iso (ignore-errors
                         (encode-time (decoded-time-set-defaults (iso8601-parse iso) 0))))))
    (cond ((not time) (or iso ""))
          (long (format-time-string (if (length> iso 10) "%a %d %b %Y, %H:%M" "%a %d %b %Y") time))
          ((equal (format-time-string "%F" time) (format-time-string "%F"))
           (format-time-string (if (length> iso 10) "%H:%M" "today") time))
          ((equal (format-time-string "%Y" time) (format-time-string "%Y"))
           (format-time-string "%d %b" time))
          (t (format-time-string "%d %b %Y" time)))))

;; ---------------------------------------------------------------------------
;; Text blocks
;; ---------------------------------------------------------------------------

(defun emacs-os-ui-insert-header (icon title &optional detail)
  "Insert the head of a view: ICON, TITLE, and DETAIL below it."
  (insert "\n"
          (if (display-graphic-p)
              (concat (emacs-os-svg-icon-string icon (emacs-os-color 'amber) 22) "  ")
            "")
          (propertize (emacs-os-ui-truncate (propertize title 'face 'emacs-os-title-face)
                                            (- (emacs-os-ui-window-width) 6))
                      'face 'emacs-os-title-face)
          "\n")
  (when detail
    (insert (propertize detail 'face 'emacs-os-muted-face) "\n"))
  (insert "\n"))

(defun emacs-os-ui-insert-heading (text &optional detail)
  "Insert the heading TEXT of a section, with a muted DETAIL after it."
  (insert "\n" (propertize text 'face 'emacs-os-subtitle-face)
          (if detail (propertize (concat "   " detail) 'face 'emacs-os-muted-face) "")
          "\n"))

(defun emacs-os-ui-insert-note (text &optional face)
  "Insert paragraph TEXT in FACE (default: muted)."
  (insert (propertize text 'face (or face 'emacs-os-muted-face)) "\n"))

(defun emacs-os-ui-insert-prose (text)
  "Insert TEXT and make the web addresses in it links."
  (let ((start (point)))
    (insert (string-trim-right text) "\n")
    (save-restriction
      (narrow-to-region start (point))
      (goto-char (point-min))
      (while (re-search-forward "https?://[^][ \t\n\"<>(){}]+[^][ \t\n\"<>(){}.,;:!?]" nil t)
        (let ((url (match-string-no-properties 0)))
          (make-text-button (match-beginning 0) (match-end 0)
                            'face 'link 'follow-link t 'help-echo url
                            'action (lambda (_) (emacs-os-open-url url)))))
      (goto-char (point-max)))))

(declare-function emacs-os-open-url "emacs-os-apps")

(defun emacs-os-ui--insert-gap (pixels &optional color width)
  "Insert a line only PIXELS high; with COLOR, WIDTH units of it are filled."
  (insert (propertize " " 'display `(space :width (,(emacs-os-ui-px (* (or width 0.1) emacs-os-ui--unit)))
                                           :height (,(max 1 (emacs-os-ui-px pixels))) :ascent (100))
                      'face (and color `(:background ,color)))
          ;; `line-height' t: the line is as high as the space, not as the font.
          (propertize "\n" 'line-height t 'line-spacing 0)))

(defun emacs-os-ui-insert-rule ()
  "Insert a line across the view."
  (if (display-graphic-p)
      (progn (emacs-os-ui--insert-gap 5)
             (emacs-os-ui--insert-gap 1 (emacs-os-color 'border) (1- (emacs-os-ui-window-width)))
             (emacs-os-ui--insert-gap 7))
    (insert (propertize (make-string (max 1 (1- (emacs-os-ui-window-width))) ?─)
                        'face 'emacs-os-card-border-face)
            "\n")))

(defun emacs-os-ui-insert-empty (icon title text &rest pills)
  "Insert what a view shows when it has nothing: ICON, TITLE, TEXT, PILLS."
  (insert "\n" (emacs-os-svg-icon-string icon (emacs-os-color 'muted) 34 "") "\n"
          (propertize title 'face 'emacs-os-subtitle-face) "\n"
          (propertize text 'face 'emacs-os-muted-face) "\n\n")
  (when pills (emacs-os-ui-insert-pills pills)))

(defun emacs-os-ui-insert-problem (err)
  "Insert the error ERR and a way to try again."
  (emacs-os-ui-insert-empty 'warning "This did not work" (emacs-os-error-text err)
                            (emacs-os-ui-pill "Try again" nil #'emacs-os-ui-refresh :primary t :key "g")))

(defun emacs-os-ui--pieces (text width)
  "Return TEXT in pieces of at most WIDTH units if it is a path without a space.
Such a text does not wrap between its parts by itself."
  (if (or (string-match-p "[ \n]" text) (not (string-match-p "[/\\\\]" text))
          (<= (emacs-os-ui-string-width text) width))
      (list text)
    (let ((pieces nil) (line ""))
      (dolist (part (split-string (replace-regexp-in-string "[/\\\\]" "\\&\n" text) "\n" t))
        (if (or (string-empty-p line) (<= (emacs-os-ui-string-width (concat line part)) width))
            (setq line (concat line part))
          (push line pieces)
          (setq line part)))
      (nreverse (cons line pieces)))))

(defun emacs-os-ui-insert-fields (fields)
  "Insert FIELDS, an alist of names and values, as two columns."
  (let ((width (min 30 (+ 3 (apply #'max 8 (mapcar (lambda (f) (emacs-os-ui-string-width (format "%s" (car f))))
                                                   fields))))))
    (dolist (f fields)
      (let ((start (point)))
        (insert (propertize (emacs-os-ui-truncate (format "%s" (car f)) (- width 2)) 'face 'emacs-os-muted-face)
                (emacs-os-ui--space-to width)
                (string-join (emacs-os-ui--pieces (if (stringp (cdr f)) (cdr f) (format "%s" (cdr f)))
                                                  (- (emacs-os-ui-window-width) width 2))
                             (concat "\n" (emacs-os-ui--space-to width)))
                "\n")
        (put-text-property start (point) 'wrap-prefix (emacs-os-ui--space-to width))))))

;; ---------------------------------------------------------------------------
;; Rows
;; ---------------------------------------------------------------------------

(defun emacs-os-ui--layout-cells (cells width)
  "Return CELLS that fit into WIDTH units, as (CELL START SIZE) lists."
  (let* ((gap 2)
         (cells (seq-filter (lambda (c) (and c (>= width (or (plist-get (cdr c) :from) 0)))) cells))
         (fixed (apply #'+ (mapcar (lambda (c) (or (plist-get (cdr c) :width) 0)) cells)))
         (shares (apply #'+ (mapcar (lambda (c) (if (plist-get (cdr c) :width) 0 (or (plist-get (cdr c) :flex) 1)))
                                    cells)))
         (free (max 0 (- width fixed (* gap (max 0 (1- (length cells)))))))
         (x 0))
    (mapcar (lambda (c)
              (let* ((size (or (plist-get (cdr c) :width)
                               (max 4 (floor (/ (* free (or (plist-get (cdr c) :flex) 1)) (float shares))))))
                     (item (list c x size)))
                (setq x (+ x size gap))
                item))
            cells)))

(cl-defun emacs-os-ui-insert-row (cells &key action id data face selected help controls (tail 0) continued)
  "Insert one line made of CELLS.
A cell is (TEXT . PLIST).  In PLIST, `:width' is a width in units and
`:flex' a share of what the others leave; `:align' may be `right';
`:face' is its face; `:icon' a list (NAME COLOR-KEY FALLBACK); `:from' the
window width in units from which the cell is shown.
ACTION makes the row a control.  ID identifies it when the view is filled
again, DATA is what `emacs-os-ui-item' returns.  SELECTED highlights the
row, FACE is for all of it, HELP its tooltip.  CONTROLS are links or other
buttons at its end; TAIL units are kept free for them, so that the cells of
rows with different controls line up.  CONTINUED means it is a further line of the item above."
  (let* ((start (point))
         (controls (delq nil controls))
         (needed (apply #'+ (mapcar (lambda (p) (+ 2 (emacs-os-ui--pill-width p))) controls)))
         (width (- (emacs-os-ui-window-width) 1 (max tail needed)))
         (row-face (if selected 'emacs-os-active-row-face face)))
    (dolist (layout (emacs-os-ui--layout-cells cells width))
      (pcase-let* ((`((,text . ,options) ,x ,size) layout)
                   (icon (plist-get options :icon))
                   (cell-face (if selected 'emacs-os-active-row-face (plist-get options :face)))
                   (room (if icon (- size 3.2) size))
                   (shown (emacs-os-ui-truncate
                           (if cell-face (propertize (or text "") 'face cell-face) (or text ""))
                           room)))
        (unless (= x 0) (insert (emacs-os-ui--space-to x)))
        (when (eq (plist-get options :align) 'right)
          (insert (emacs-os-ui--space-to (+ x (max 0 (- size (emacs-os-ui-string-width shown)))))))
        (when icon
          (insert (emacs-os-svg-icon-string (nth 0 icon)
                                            (emacs-os-color (if selected 'amber (or (nth 1 icon) 'muted)))
                                            16 (or (nth 2 icon) "•"))
                  (emacs-os-ui--space-to (+ x 3))))
        (insert shown)))
    (when row-face (add-face-text-property start (point) row-face t))
    (when action
      (make-text-button start (point)
                        'action (lambda (_) (emacs-os-ui-run action))
                        'type 'emacs-os-ui-control 'mouse-face 'highlight 'help-echo help))
    (when controls
      ;; From the right, so that the last ones are in one column.
      (let ((x (- (emacs-os-ui-window-width) 1 needed)))
        (dolist (c controls)
          (insert (emacs-os-ui--space-to (+ x 2)) c)
          (setq x (+ x 2 (emacs-os-ui--pill-width c))))))
    (insert "\n")
    (unless continued
      (put-text-property start (point) 'emacs-os-item (or data (and action t)))
      (when id (put-text-property start (point) 'emacs-os-id id)))
    (when selected
      (put-text-property start (point) 'emacs-os-selected t)
      (add-face-text-property (1- (point)) (point) 'emacs-os-active-row-face))))

(defun emacs-os-ui-insert-columns (cells)
  "Insert the titles of table columns, CELLS as in `emacs-os-ui-insert-row'."
  (emacs-os-ui-insert-row
   (mapcar (lambda (c)
             (and c (cons (car c) (append '(:face emacs-os-muted-face) (cdr c)))))
           cells))
  (emacs-os-ui-insert-rule))

(defun emacs-os-ui-insert-check (label checked action)
  "Insert the checkbox LABEL, CHECKED or not, that runs ACTION."
  (insert (emacs-os-ui-button
           (concat (if (emacs-os-svg-available-p)
                       (propertize
                        (if checked "[x]" "[ ]") 'display
                        (emacs-os-ui-svg
                         18 18
                         (concat (format "<rect x='1.5' y='1.5' width='15' height='15' rx='4' fill='%s' stroke='%s' stroke-width='1.3'/>"
                                         (emacs-os-color (if checked 'amber 'surface))
                                         (emacs-os-color (if checked 'amber 'muted)))
                                 (if checked (emacs-os-ui--svg-icon 'check 3 3 12 (emacs-os-color 'amber-fg)) ""))))
                     (if checked "[x]" "[ ]"))
                   "  " label)
           action)
          "\n"))

;; ---------------------------------------------------------------------------
;; Cards
;; ---------------------------------------------------------------------------

(defun emacs-os-ui--line-color (kind)
  "Return the palette key for a card line of KIND."
  (pcase kind
    ((or 'accent 'amber 'success 'muted 'warning 'danger) kind)
    (_ 'fg)))

(defun emacs-os-ui--card-image (card width height)
  "Return the image of CARD, WIDTH by HEIGHT logical pixels."
  (let* ((color (emacs-os-color (or (plist-get card :accent) 'accent)))
         (border (emacs-os-color 'border))
         (well (emacs-os-color 'bg-alt))
         (badge (plist-get card :badge))
         (badge-width (if badge (+ 18 (emacs-os-ui--text-width badge 11 t)) 0))
         (y 70)
         (parts
          (list
           (format "<rect x='0.75' y='0.75' width='%s' height='%s' rx='11' fill='%s' stroke='%s'/>"
                   (- width 1.5) (- height 1.5) (emacs-os-color 'surface) border)
           (format "<circle cx='28' cy='26' r='14' fill='%s'/>" well)
           (emacs-os-ui--svg-icon (plist-get card :icon) 20 18 16 color)
           (emacs-os-ui--svg-text
            51 31 (emacs-os-ui--fit-text (plist-get card :title) (- width 51 badge-width 24) 14 t)
            14 (emacs-os-color 'fg) t)
           (if badge
               (concat (format "<rect x='%s' y='16' width='%s' height='20' rx='10' fill='%s'/>"
                               (- width badge-width 14) badge-width well)
                       (emacs-os-ui--svg-text (- width 14 (/ badge-width 2.0)) 30 badge 11 color t "middle"))
             "")
           (format "<line x1='16' y1='48.5' x2='%s' y2='48.5' stroke='%s'/>" (- width 16) border))))
    (dolist (line (plist-get card :lines))
      (when (and (vectorp line) (< y (- height 6)))
        (dotimes (i (length line))
          (let ((cell (aref line i)))
            (setq parts
                  (nconc parts
                         (list (emacs-os-ui--svg-text
                                (+ 34 (* i 27)) y (or (car-safe cell) cell "") 12
                                (emacs-os-color (emacs-os-ui--line-color (cdr-safe cell)))
                                (memq (cdr-safe cell) '(amber accent)) "end"))))))
        (setq y (+ y 21)))
      (let* ((text (if (consp line) (car line) line))
             (kind (if (consp line) (cdr line) 'normal))
             (hero (eq kind 'hero))
             (size (if hero 21 12.5)))
        (when hero (setq y (+ y 6)))
        (when (and (not (vectorp line)) (< y (- height 6)))
          (setq parts
                (nconc parts
                       (list (emacs-os-ui--svg-text
                              18 y (emacs-os-ui--fit-text text (- width 36) size hero) size
                              (emacs-os-color (emacs-os-ui--line-color kind)) hero))))
          (setq y (+ y (if hero 25 21))))))
    (emacs-os-ui-svg width height (apply #'concat parts))))

(defun emacs-os-ui--card-text (card width count)
  "Return CARD as lines of WIDTH columns, COUNT of them with text, for a terminal."
  (let* ((border (lambda (s) (propertize s 'face 'emacs-os-card-border-face)))
         (badge (if (plist-get card :badge) (format " %s " (plist-get card :badge)) ""))
         (title (emacs-os-ui-truncate (plist-get card :title) (- width 8 (string-width badge))))
         (inner (- width 4)))
    `(,(concat (funcall border "╭─ ") (propertize title 'face 'emacs-os-card-header-face)
               (funcall border (concat " " (make-string (- width (string-width title) (string-width badge) 6) ?─)))
               (propertize badge 'face 'emacs-os-muted-face)
               (funcall border "─╮"))
      ,@(mapcar (lambda (line)
                  (let* ((show (lambda (text kind)
                                 (propertize text 'face `(:foreground ,(emacs-os-color (emacs-os-ui--line-color kind))
                                                          :weight ,(if (memq kind '(hero amber)) 'bold 'normal)))))
                         (text (cond ((vectorp line)
                                      (mapconcat (lambda (cell) (funcall show (format "%3s" (or (car-safe cell) cell "")) (cdr-safe cell)))
                                                 line ""))
                                     ((consp line) (funcall show (emacs-os-ui-truncate (car line) inner) (cdr line)))
                                     (t (funcall show (emacs-os-ui-truncate (or line "") inner) 'normal)))))
                    (concat (funcall border "│ ")
                            text
                            (make-string (- inner (string-width text)) ?\s)
                            (funcall border " │"))))
                (let ((lines (seq-take (plist-get card :lines) count)))
                  (append lines (make-list (- count (length lines)) ""))))
      ,(funcall border (concat "╰" (make-string (- width 2) ?─) "╯")))))

(defun emacs-os-ui--card-frame ()
  "Return how many lines a card needs for its title, its borders and the gap."
  (if (display-graphic-p) 4.0 2))

(defun emacs-os-ui--share-lines (wanted lines)
  "Return how many of LINES each of the rows gets that need WANTED lines.
None gets less than two.  The lowest one grows first."
  (let* ((given (make-list (length wanted) 2)) (spare (- lines (* 2 (length wanted)))) (low t))
    (while (and low (> spare 0))
      (setq low nil)
      (dotimes (i (length given))
        (when (and (< (nth i given) (nth i wanted)) (or (null low) (< (nth i given) (nth low given))))
          (setq low i)))
      (when low
        (cl-incf (nth low given))
        (cl-decf spare)))
    given))

(defun emacs-os-ui-card-grid (needs width height)
  "Return the grid for cards in WIDTH units and HEIGHT lines, (COLUMNS LINES...).
NEEDS has the number of lines that each card has to show; LINES are the
lines to show in each row of cards.  The grid is the one that shows most of
them, fills the space best, and has cards that are neither narrow nor
stretched."
  (let* ((count (length needs)) (total (float (max 1 (apply #'+ needs))))
         (frame (emacs-os-ui--card-frame)) (space (float (max 1 height)))
         (best nil) (best-score nil))
    (dolist (columns (number-sequence 1 count))
      (let ((card (/ (- width (* 2 (1- columns))) (float columns))))
        ;; No holes in the last row.
        (when (and (or (= columns 1) (>= card 28)) (zerop (mod count columns)))
          (let* ((rows (seq-partition needs columns))
                 (frames (* frame (length rows)))
                 (lines (emacs-os-ui--share-lines
                         (mapcar (lambda (row) (min 14 (max 3 (apply #'max row)))) rows)
                         (floor (- height frames))))
                 (shown (apply #'+ (cl-mapcar (lambda (row n) (apply #'+ (mapcar (lambda (need) (min need n)) row)))
                                              rows lines)))
                 (used (+ frames (apply #'+ lines)))
                 (score (+ (* 3 (/ shown total))
                           (min 1 (/ used space))
                           (* -3 (max 0 (/ (- used height) space)))
                           (* -0.0167 (max 0 (- card 80)))
                           (* -0.02 (max 0 (- 36 card))))))
            (when (or (null best) (> score best-score))
              (setq best (cons columns lines) best-score score))))))
    best))

(defun emacs-os-ui-insert-cards (cards)
  "Insert CARDS in the grid that suits the free space of the window.
A card is a plist: `:title', `:badge', `:icon', `:lines' (strings, conses
of a string and its kind, or vectors of such cells for a small table),
`:accent' (a palette key) and `:action'.  `:more' has further lines, shown
if all lines of all cards fit with them."
  (let* ((width (1- (emacs-os-ui-window-width)))
         (gap 2) (height (emacs-os-ui-lines-left))
         (needs (lambda (cards) (mapcar (lambda (c) (length (plist-get c :lines))) cards)))
         (full (mapcar (lambda (c) (plist-put (copy-sequence c) :lines (append (plist-get c :lines) (plist-get c :more)))) cards))
         (grid (emacs-os-ui-card-grid (funcall needs full) width height))
         (cards (if (and (<= (+ (* (emacs-os-ui--card-frame) (length (cdr grid))) (apply #'+ (cdr grid))) height)
                         (cl-every (lambda (row lines) (<= (apply #'max row) lines))
                                   (seq-partition (funcall needs full) (car grid)) (cdr grid)))
                    full
                  (setq grid (emacs-os-ui-card-grid (funcall needs cards) width height))
                  cards))
         (columns (car grid)) (counts (cdr grid))
         (card-width (/ (- width (* gap (1- columns))) (float columns)))
         (graphic (emacs-os-svg-available-p)))
    (dolist (row (seq-partition cards columns))
      (let ((count (pop counts)))
        (if graphic
            (let ((x 0) (height (+ 66 (* 21 count))))
              (dolist (card row)
                (unless (= x 0) (insert (emacs-os-ui--space-to x)))
                (insert (emacs-os-ui-button
                         (string-join (cons (plist-get card :title)
                                            (mapcar (lambda (l) (if (consp l) (car l) (or l "")))
                                                    (seq-remove #'vectorp (plist-get card :lines))))
                                      " | ")
                         (or (plist-get card :action) #'ignore)
                         'pointer (if (plist-get card :action) 'hand 'arrow)
                         'display (emacs-os-ui--card-image
                                   card (floor (* card-width emacs-os-ui--unit)) height)))
                (setq x (+ x card-width gap)))
              (insert (propertize "\n" 'line-spacing 0))
              (when counts (emacs-os-ui--insert-gap 14)))
          (let* ((w (floor card-width))
                 (texts (mapcar (lambda (c) (emacs-os-ui--card-text c w count)) row)))
            (dotimes (i (length (car texts)))
              (let ((first t))
                (cl-mapc (lambda (card text)
                           (unless first (insert (make-string gap ?\s)))
                           (setq first nil)
                           (insert (if (plist-get card :action)
                                       (emacs-os-ui-button (nth i text) (plist-get card :action))
                                     (nth i text))))
                         row texts))
              (insert "\n"))))))))

;; ---------------------------------------------------------------------------
;; Waiting
;; ---------------------------------------------------------------------------

(defvar emacs-os-ui--running nil
  "Calls (METHOD . PARAMS) that are waiting for a server.")

(defun emacs-os-ui-running-p (method)
  "Return non-nil while METHOD waits for a server."
  (assoc method emacs-os-ui--running))

(defun emacs-os-ui-async (what method params done &optional failed)
  "Call METHOD with PARAMS in the background and then DONE with the result.
WHAT describes it, for the messages.  FAILED gets the text of an error;
without it, the error is announced."
  (let ((call (cons method params)))
    (if (member call emacs-os-ui--running)
        (message "%s: still running..." what)
      (push call emacs-os-ui--running)
      (message "%s..." what)
      (cl-flet ((ended ()
                  (setq emacs-os-ui--running (delete call emacs-os-ui--running))
                  (message nil)))
        (emacs-os-rpc-async
         method params
         (lambda (result) (ended) (funcall done result))
         (lambda (text)
           (ended)
           (if failed (funcall failed text)
             (emacs-os-notify what "Did not work" text 'error))))))))

(declare-function emacs-os-notify "emacs-os-notifications")

;; ---------------------------------------------------------------------------
;; Special pictures
;; ---------------------------------------------------------------------------

(defun emacs-os-ui-size-bar (ratio width)
  "Return a bar of WIDTH units that is filled up to RATIO."
  (let ((ratio (max 0.02 (min 1.0 (float ratio)))))
    (if (emacs-os-svg-available-p)
        (let ((w (floor (* width emacs-os-ui--unit))))
          (propertize "-" 'display
                      (emacs-os-ui-svg
                       w 10
                       (format "<rect y='3' width='%s' height='4' rx='2' fill='%s'/><rect y='3' width='%s' height='4' rx='2' fill='%s'/>"
                               w (emacs-os-color 'border) (max 3 (* w ratio)) (emacs-os-color 'muted)))))
      (let ((filled (max 1 (round (* width ratio)))))
        (propertize (concat (make-string filled ?━) (make-string (- width filled) ?─))
                    'face 'emacs-os-muted-face)))))

(defun emacs-os-ui-frame-embed-rect (&optional max-width max-height)
  "Return where on the screen to put a browser window over this frame.
MAX-WIDTH and MAX-HEIGHT are in logical pixels."
  (pcase-let* ((`(,left ,top ,right ,bottom) (frame-edges nil 'inner-edges))
               (w (min (emacs-os-ui-px (or max-width 520)) (- right left 60)))
               (h (min (emacs-os-ui-px (or max-height 680)) (- bottom top 60)))
               (id (or (frame-parameter nil 'outer-window-id) (frame-parameter nil 'window-id) 0)))
    `((parent_hwnd . ,(if (stringp id) (string-to-number id) id))
      (x . ,(+ left (/ (- right left w) 2)))
      (y . ,(+ top (/ (- bottom top h) 2)))
      (width . ,(max 320 w))
      (height . ,(max 320 h)))))

(defun emacs-os-ui-music-card (title artist meta-line pos dur spectrum playing-p volume order)
  "Return the image of the music player.
TITLE, ARTIST and META-LINE describe the track; POS and DUR are seconds;
SPECTRUM is a list of levels; PLAYING-P, VOLUME and ORDER are the state."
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
    (emacs-os-ui-svg w h (format "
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
  <text x='20' y='248' font-family='Segoe UI, Inter, Cantarell, sans-serif' font-size='16' font-weight='600' fill='%s'>%s</text>
  <text x='20' y='268' font-family='Segoe UI, Inter, Cantarell, sans-serif' font-size='12' fill='%s'>%s</text>
  <text x='20' y='285' font-family='Segoe UI, Inter, Cantarell, sans-serif' font-size='11' fill='%s'>%s</text>
  %s
  <rect x='20' y='342' width='270' height='5' rx='2.5' fill='%s'/>
  <rect x='20' y='342' width='%d' height='5' rx='2.5' fill='%s'/>
  <circle cx='%d' cy='344.5' r='5.5' fill='#ffffff' stroke='%s' stroke-width='1.5'/>
  <text x='20' y='362' font-family='Cascadia Mono, monospace' font-size='10.5' fill='%s'>%s</text>
  <text x='290' y='362' text-anchor='end' font-family='Cascadia Mono, monospace' font-size='10.5' fill='%s'>%s</text>
  <circle cx='155' cy='390' r='20' fill='%s'/>
  %s
  <text x='20' y='436' font-family='Segoe UI, Inter, Cantarell, sans-serif' font-size='11' fill='%s'>Order: %s</text>
  %s"
            amber (- w 2) (- h 2) surf bd
            fg (emacs-os-ui-xml-escape (emacs-os-ui--fit-text (or title "Nothing playing") 270 16 t))
            muted (emacs-os-ui-xml-escape (emacs-os-ui--fit-text (or artist "") 270 12))
            muted (emacs-os-ui-xml-escape (or meta-line ""))
            bars-svg bd (max 2 (- scrub-x 20)) amber scrub-x amber
            muted (funcall fmt-t pos) muted (funcall fmt-t dur)
            amber play-glyph muted (emacs-os-ui-xml-escape order) vol-blocks))))

(provide 'emacs-os-ui)
;;; emacs-os-ui.el ends here