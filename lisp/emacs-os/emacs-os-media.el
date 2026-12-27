;;; emacs-os-media.el --- DNR-Parity PDF Studio, Office, Pictures, Music, Tags, Metadata & Editor -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Complete digital-life media, document, and tagging suite:
;; - Tags & File Labeling (TMSU-style SQLite tags + boolean/numeric queries)
;; - File Metadata Inspector, Editor, Stripper & Backup Undo
;; - PDF Reader & Page Editor (SVG high-DPI white/dark paper, search, rotate,
;;   delete, reorder, extract, append, merge PDFs + images, undo/redo, save)
;; - Office Viewer (Excel/ODS multi-sheet grid with live sum/avg & A1 jump,
;;   Word DOCX & PowerPoint PPTX reader + PDF export)
;; - Picture Viewer & Editor (folder nav, GUI image + TUI preview, crop,
;;   resize, rotate, flip, grayscale, brightness/contrast, undo/redo, save-as)
;; - Gapless Background Music Player (DNR-style album art + live 24-bar
;;   equalizer + scrubber + playlist + global hotkeys)
;; - Modern Code Editor helpers (Outline jump Alt+F1, Go to line:col Ctrl+L,
;;   Toggle comment Ctrl+/, Expand/Shrink selection Alt+Up/Down)

;;; Code:

(require 'cl-lib)
(require 'imenu)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-notifications)

;; ---------------------------------------------------------------------------
;; 1. Tags & File Labeling (TMSU-style)
;; ---------------------------------------------------------------------------

(defun emacs-os-tags-open (&optional initial-query)
  "Open the File Tags & Labeling Explorer."
  (interactive)
  (let* ((tags (emacs-os-rpc-safe "tags.list"))
         (matches (when (and initial-query (not (string-empty-p initial-query)))
                    (emacs-os-rpc-safe "tags.query" `((query . ,initial-query)))))
         (buf (get-buffer-create "*Emacs OS Tags*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (emacs-os-ui-setup-buffer)
        (setq-local header-line-format nil)
        (erase-buffer)
        (insert "\n  "
                (emacs-os-svg-icon-string 'tag (emacs-os-color 'amber) 20 "#")
                "  "
                (propertize "Tags & Labels" 'face 'emacs-os-title-face)
                "\n  "
                (propertize "TMSU-style key & key=value tags with boolean and numeric queries (e.g. boat and year > 2020)\n\n  "
                            'face 'emacs-os-muted-face))
        (emacs-os-ui-insert-pill "Query Tags" 'search #'emacs-os-tags-query-interactive t "/")
        (insert " ")
        (emacs-os-ui-insert-pill "Tag File" 'tag #'emacs-os-tags-tag-file-interactive nil "+")
        (insert " ")
        (emacs-os-ui-insert-pill "Refresh" nil #'emacs-os-tags-open nil "g")
        (insert "\n\n")

        (when (and initial-query (not (string-empty-p initial-query)))
          (insert "  " (propertize (format "Query: %s  (%d match%s)\n\n"
                                           initial-query (length matches)
                                           (if (= (length matches) 1) "" "es"))
                                   'face 'emacs-os-amber-face))
          (if (null matches)
              (insert "  " (propertize "No files match this tag query.\n\n" 'face 'emacs-os-muted-face))
            (dolist (rel matches)
              (insert "  " (emacs-os-svg-icon-string 'file (emacs-os-color 'accent) 15 "•") "  ")
              (insert-text-button rel 'face 'emacs-os-accent-face 'follow-link t
                                  'action (lambda (_) (emacs-os-open-enclave-file rel)))
              (insert "\n"))
            (insert "\n")))

        (insert "  " (propertize (format "All Tags (%d)\n\n" (length tags)) 'face 'emacs-os-subtitle-face))
        (if (null tags)
            (insert "  " (propertize "No tags yet. Press t in Files or click [Tag File] above to label any file.\n"
                                     'face 'emacs-os-muted-face))
          (dolist (tg tags)
            (let ((label (alist-get 'tag tg))
                  (cnt (alist-get 'file_count tg)))
              (insert "  ")
              (insert-text-button (format " #%s (%d) " label cnt)
                                  'face 'emacs-os-tag-chip-face
                                  'follow-link t
                                  'action (lambda (_) (emacs-os-tags-open label)))
              (insert "\n"))))
        (goto-char (point-min))))
    (switch-to-buffer buf)
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))

(defun emacs-os-tags-query-interactive ()
  "Run a boolean/comparison tag query."
  (interactive)
  (let ((q (read-string "Tag query (e.g. boat and year > 2020, not draft): ")))
    (when (not (string-empty-p (string-trim q)))
      (emacs-os-tags-open q))))

(defun emacs-os-tags-tag-file-interactive (&optional files)
  "Add or remove tags on FILES (defaults to prompting for a workspace path)."
  (interactive)
  (let* ((targets (or files (list (read-string "Workspace relative file path: "))))
         (state (emacs-os-rpc-safe "tags.get" `((files . ,(vconcat targets)))))
         (cur (append (alist-get 'common state) (alist-get 'partial state)))
         (prompt (format "Tags to add (space-separated, e.g. boat year=2026; current: %s): "
                         (if cur (string-join cur ", ") "none")))
         (raw (read-string prompt)))
    (when (not (string-empty-p (string-trim raw)))
      (let* ((parts (split-string raw "[ \t,]+" t))
             (to-rem (cl-remove-if-not (lambda (s) (string-prefix-p "-" s)) parts))
             (to-add (cl-remove-if (lambda (s) (string-prefix-p "-" s)) parts)))
        (when to-add
          (emacs-os-rpc "tags.add" `((files . ,(vconcat targets)) (tags . ,(vconcat to-add)))))
        (when to-rem
          (emacs-os-rpc "tags.remove"
                        `((files . ,(vconcat targets))
                          (tags . ,(vconcat (mapcar (lambda (s) (substring s 1)) to-rem))))))
        (emacs-os-notify "Tags" "Updated labels" (format "%d file(s) updated." (length targets)) 'success)))))

;; ---------------------------------------------------------------------------
;; 2. File Metadata Inspector, Editor, Stripper & Undo
;; ---------------------------------------------------------------------------

(defun emacs-os-metadata-open (rel-path)
  "Inspect, edit, strip, or undo metadata for REL-PATH."
  (interactive "sWorkspace file path for metadata: ")
  (let* ((rep (emacs-os-rpc "metadata.inspect" `((rel_path . ,rel-path))))
         (fields (alist-get 'fields rep))
         (buf (get-buffer-create "*Emacs OS Metadata*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (emacs-os-ui-setup-buffer)
        (setq-local header-line-format nil)
        (erase-buffer)
        (insert "\n  "
                (emacs-os-svg-icon-string 'file (emacs-os-color 'amber) 20 "i")
                "  "
                (propertize (format "Metadata: %s" rel-path) 'face 'emacs-os-title-face)
                "\n  "
                (propertize (format "Format: %s  ·  Size: %s B  ·  SHA-256: %s...  ·  Backup: %s\n\n  "
                                    (alist-get 'format rep)
                                    (alist-get 'size_bytes rep)
                                    (alist-get 'sha256_prefix rep)
                                    (if (alist-get 'has_backup rep) "Available (_original)" "None"))
                            'face 'emacs-os-muted-face))
        (emacs-os-ui-insert-pill "Set Field" nil
                                 (lambda ()
                                   (let ((k (read-string "Metadata key (e.g. Author, Title, Comment): "))
                                         (v (read-string "Value (empty to clear): ")))
                                     (emacs-os-rpc "metadata.set" `((rel_path . ,rel-path) (key . ,k) (value . ,v)))
                                     (emacs-os-metadata-open rel-path)))
                                 t "e")
        (insert " ")
        (emacs-os-ui-insert-pill "Strip Metadata" nil
                                 (lambda ()
                                   (when (yes-or-no-p (format "Strip metadata from %s (keeps _original backup)? " rel-path))
                                     (let ((r (emacs-os-rpc "metadata.strip" `((rel_path . ,rel-path)))))
                                       (emacs-os-notify "Metadata" "Stripped"
                                                        (format "Removed %s item(s) safely." (alist-get 'stripped r)) 'info)
                                       (emacs-os-metadata-open rel-path))))
                                 nil "s")
        (insert " ")
        (emacs-os-ui-insert-pill "Undo (_original)" nil
                                 (lambda ()
                                   (emacs-os-rpc "metadata.undo" `((rel_path . ,rel-path)))
                                   (emacs-os-metadata-open rel-path))
                                 nil "u")
        (insert "\n\n")
        (dolist (pair fields)
          (insert "  "
                  (propertize (format "%-24s" (format "%s" (car pair))) 'face 'emacs-os-muted-face)
                  "  "
                  (propertize (format "%s" (cdr pair)) 'face 'default)
                  "\n"))
        (goto-char (point-min))))
    (display-buffer-in-side-window buf '((side . right) (window-width . 58)))))

;; ---------------------------------------------------------------------------
;; 3. PDF Studio: Reader & Page Editor
;; ---------------------------------------------------------------------------

(defvar-local emacs-os-pdf--rel nil)
(defvar-local emacs-os-pdf--page 1)
(defvar-local emacs-os-pdf--total 1)
(defvar-local emacs-os-pdf--dark nil)
(defvar-local emacs-os-pdf--zoom 1.0)
(defvar-local emacs-os-pdf--edit-grid nil)

(defvar emacs-os-pdf-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "n") #'emacs-os-pdf-next-page)
    (define-key map (kbd "<next>") #'emacs-os-pdf-next-page)
    (define-key map (kbd "SPC") #'emacs-os-pdf-next-page)
    (define-key map (kbd "p") #'emacs-os-pdf-prev-page)
    (define-key map (kbd "<prior>") #'emacs-os-pdf-prev-page)
    (define-key map (kbd "g") #'emacs-os-pdf-goto-page)
    (define-key map (kbd "C-l") #'emacs-os-pdf-goto-page)
    (define-key map (kbd "/") #'emacs-os-pdf-search)
    (define-key map (kbd "<f7>") #'emacs-os-pdf-search)
    (define-key map (kbd "<f8>") #'emacs-os-pdf-toggle-dark)
    (define-key map (kbd "d") #'emacs-os-pdf-toggle-dark)
    (define-key map (kbd "<f4>") #'emacs-os-pdf-toggle-editor)
    (define-key map (kbd "e") #'emacs-os-pdf-toggle-editor)
    (define-key map (kbd "+") #'emacs-os-pdf-zoom-in)
    (define-key map (kbd "-") #'emacs-os-pdf-zoom-out)
    (define-key map (kbd "r") #'emacs-os-pdf-rotate-current)
    (define-key map (kbd "D") #'emacs-os-pdf-delete-current)
    (define-key map (kbd "u") #'emacs-os-pdf-undo)
    (define-key map (kbd "S") #'emacs-os-pdf-save)
    map)
  "Keymap for Emacs OS PDF Studio.")

(define-derived-mode emacs-os-pdf-mode special-mode "PDF"
  "PDF Reader & Page Editor."
  (setq truncate-lines nil
        cursor-type nil)
  (emacs-os-ui-setup-buffer))

(defun emacs-os-pdf-open (&optional rel-path)
  "Open PDF Studio on REL-PATH (or pick a workspace PDF)."
  (interactive)
  (let* ((pick (or rel-path
                   (let* ((found (emacs-os-rpc-safe "fs.find" '((query . "ext:pdf") (limit . 50))))
                          (paths (mapcar (lambda (x) (alist-get 'rel_path x)) found)))
                     (if paths
                         (completing-read "Open PDF: " paths nil nil)
                       (read-string "Workspace PDF relative path: ")))))
         (buf (get-buffer-create "*Emacs OS PDF*")))
    (switch-to-buffer buf)
    (unless (derived-mode-p 'emacs-os-pdf-mode) (emacs-os-pdf-mode))
    (setq emacs-os-pdf--rel pick
          emacs-os-pdf--page 1
          emacs-os-pdf--edit-grid nil)
    (emacs-os-pdf-render)
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))

(defun emacs-os-pdf-render ()
  "Render active PDF page visually (SVG paper in GUI, clean text in TUI) or Page Editor grid."
  (when (and emacs-os-pdf--rel (not (string-empty-p emacs-os-pdf--rel)))
    (let* ((ins (condition-case err
                    (emacs-os-rpc "pdf.inspect" `((rel_path . ,emacs-os-pdf--rel)))
                  (error (list (cons 'error (error-message-string err))))))
           (inhibit-read-only t))
      (setq-local header-line-format nil)
      (erase-buffer)
      (if-let ((err (alist-get 'error ins)))
          (insert "\n  " (propertize "PDF Studio\n\n" 'face 'emacs-os-title-face)
                  "  " (propertize (format "Unable to open '%s': %s\n\n  " emacs-os-pdf--rel err) 'face 'emacs-os-muted-face)
                  (progn (emacs-os-ui-insert-pill "Merge PDFs / Images" 'pdf #'emacs-os-pdf-merge-interactive t) ""))
        (setq emacs-os-pdf--total (max 1 (or (alist-get 'page_count ins) 1))
              emacs-os-pdf--page (min emacs-os-pdf--page emacs-os-pdf--total))
        (insert "\n  "
                (emacs-os-svg-icon-string 'pdf (emacs-os-color 'amber) 20 "P")
                "  "
                (propertize (or (alist-get 'title ins) emacs-os-pdf--rel) 'face 'emacs-os-title-face)
                "   "
                (propertize (format "Page %d of %d  ·  %d%%  %s"
                                    emacs-os-pdf--page emacs-os-pdf--total
                                    (round (* emacs-os-pdf--zoom 100))
                                    (if (alist-get 'dirty ins) "● Unsaved" ""))
                            'face 'emacs-os-muted-face)
                "\n")
        (when (alist-get 'is_signed ins)
          (insert "  " (propertize "Warning: Document contains a digital signature; saving changes invalidates signatures.\n"
                                   'face 'emacs-os-warning-face)))
        (insert "\n")
        (if emacs-os-pdf--edit-grid
            ;; Visual All-Pages Editor Grid
            (progn
              (insert "  " (propertize "Page Editor Mode (rotate, delete, reorder, extract, append, merge)\n\n"
                                       'face 'emacs-os-amber-face))
              (dolist (pg (alist-get 'pages ins))
                (let ((pnum (alist-get 'page pg))
                      (rot (alist-get 'rotation pg))
                      (snip (alist-get 'snippet pg)))
                  (insert (format "  Page %-3d [%3d°]  %-44s  "
                                  pnum rot (truncate-string-to-width (or snip "(artwork)") 42 nil nil "…")))
                  (emacs-os-ui-insert-pill "Rotate +90" nil
                                           (lambda ()
                                             (emacs-os-rpc "pdf.edit" `((rel_path . ,emacs-os-pdf--rel) (op . "rotate") (pages . [,pnum]) (degrees . 90)))
                                             (emacs-os-pdf-render)))
                  (insert " ")
                  (emacs-os-ui-insert-pill "Extract" nil
                                           (lambda ()
                                             (let ((dst (read-string "Save extracted page as: " (format "page-%d.pdf" pnum))))
                                               (emacs-os-rpc "pdf.edit" `((rel_path . ,emacs-os-pdf--rel) (op . "extract") (pages . [,pnum]) (dest_rel . ,dst)))
                                               (emacs-os-notify "PDF Studio" "Extracted" dst 'success))))
                  (insert " ")
                  (emacs-os-ui-insert-pill "Delete" nil
                                           (lambda ()
                                             (emacs-os-rpc "pdf.edit" `((rel_path . ,emacs-os-pdf--rel) (op . "delete") (pages . [,pnum])))
                                             (emacs-os-pdf-render)))
                  (insert "\n")))
              (insert "\n  ")
              (emacs-os-ui-insert-pill "Reorder Page" nil #'emacs-os-pdf-reorder-interactive)
              (insert " ")
              (emacs-os-ui-insert-pill "Append PDF" nil #'emacs-os-pdf-append-interactive)
              (insert " ")
              (emacs-os-ui-insert-pill "Merge PDFs/Images" nil #'emacs-os-pdf-merge-interactive)
              (insert " ")
              (emacs-os-ui-insert-pill "Undo" nil #'emacs-os-pdf-undo)
              (insert " ")
              (emacs-os-ui-insert-pill "Save PDF" nil #'emacs-os-pdf-save t)
              (insert "\n\n"))
          ;; Visual Page Reader Mode
          (let ((pv (emacs-os-rpc "pdf.page"
                                  `((rel_path . ,emacs-os-pdf--rel)
                                    (page . ,emacs-os-pdf--page)
                                    (dark_paper . ,(if emacs-os-pdf--dark t :false))
                                    (zoom . ,emacs-os-pdf--zoom)))))
            (if (and (emacs-os-svg-available-p) (file-readable-p (alist-get 'render_path pv)))
                (progn
                  (insert "     ")
                  (insert-image (create-image (alist-get 'render_path pv) 'svg nil :ascent 'center))
                  (insert "\n\n"))
              (insert (propertize (or (alist-get 'text pv) "(No extractable text)") 'face 'default) "\n\n"))))
        ;; DNR-style bottom keycap bar
        (emacs-os-ui-insert-keycap-bar
         `(("p" "Prev" ,#'emacs-os-pdf-prev-page)
           ("n" "Next" ,#'emacs-os-pdf-next-page)
           ("Ctrl+L" "Go to" ,#'emacs-os-pdf-goto-page)
           ("F4" ,(if emacs-os-pdf--edit-grid "View Page" "Edit Pages") ,#'emacs-os-pdf-toggle-editor)
           ("F7" "Find" ,#'emacs-os-pdf-search)
           ("F8" ,(if emacs-os-pdf--dark "White Paper" "Dark Paper") ,#'emacs-os-pdf-toggle-dark)
           ("S" "Save" ,#'emacs-os-pdf-save)))
        (goto-char (point-min))))))

(defun emacs-os-pdf-next-page () (interactive) (setq emacs-os-pdf--page (min emacs-os-pdf--total (1+ emacs-os-pdf--page))) (emacs-os-pdf-render))
(defun emacs-os-pdf-prev-page () (interactive) (setq emacs-os-pdf--page (max 1 (1- emacs-os-pdf--page))) (emacs-os-pdf-render))
(defun emacs-os-pdf-goto-page (n) (interactive "nGo to page: ") (setq emacs-os-pdf--page (max 1 (min emacs-os-pdf--total n))) (emacs-os-pdf-render))
(defun emacs-os-pdf-toggle-dark () (interactive) (setq emacs-os-pdf--dark (not emacs-os-pdf--dark)) (emacs-os-pdf-render))
(defun emacs-os-pdf-toggle-editor () (interactive) (setq emacs-os-pdf--edit-grid (not emacs-os-pdf--edit-grid)) (emacs-os-pdf-render))
(defun emacs-os-pdf-zoom-in () (interactive) (setq emacs-os-pdf--zoom (min 1.8 (+ emacs-os-pdf--zoom 0.15))) (emacs-os-pdf-render))
(defun emacs-os-pdf-zoom-out () (interactive) (setq emacs-os-pdf--zoom (max 0.6 (- emacs-os-pdf--zoom 0.15))) (emacs-os-pdf-render))
(defun emacs-os-pdf-rotate-current () (interactive) (emacs-os-rpc "pdf.edit" `((rel_path . ,emacs-os-pdf--rel) (op . "rotate") (pages . [,emacs-os-pdf--page]) (degrees . 90))) (emacs-os-pdf-render))
(defun emacs-os-pdf-delete-current () (interactive) (when (yes-or-no-p (format "Delete page %d? " emacs-os-pdf--page)) (emacs-os-rpc "pdf.edit" `((rel_path . ,emacs-os-pdf--rel) (op . "delete") (pages . [,emacs-os-pdf--page]))) (emacs-os-pdf-render)))
(defun emacs-os-pdf-undo () (interactive) (emacs-os-rpc "pdf.edit" `((rel_path . ,emacs-os-pdf--rel) (op . "undo"))) (emacs-os-pdf-render))
(defun emacs-os-pdf-save () (interactive) (emacs-os-rpc "pdf.edit" `((rel_path . ,emacs-os-pdf--rel) (op . "save"))) (emacs-os-notify "PDF Studio" "Saved" emacs-os-pdf--rel 'success) (emacs-os-pdf-render))

(defun emacs-os-pdf-reorder-interactive (from to)
  (interactive "nMove page number: \nnTo position: ")
  (emacs-os-rpc "pdf.edit" `((rel_path . ,emacs-os-pdf--rel) (op . "move") (from . ,from) (to . ,to)))
  (emacs-os-pdf-render))

(defun emacs-os-pdf-append-interactive (other)
  (interactive "sWorkspace PDF to append: ")
  (emacs-os-rpc "pdf.edit" `((rel_path . ,emacs-os-pdf--rel) (op . "append") (other_rel . ,other)))
  (emacs-os-pdf-render))

(defun emacs-os-pdf-merge-interactive ()
  (interactive)
  (let* ((raw (read-string "Comma-separated PDF/PNG/JPEG paths to merge: "))
         (srcs (mapcar #'string-trim (split-string raw "," t)))
         (dst (read-string "Output merged PDF path: " "merged.pdf"))
         (res (emacs-os-rpc "pdf.merge" `((sources . ,(vconcat srcs)) (dest_rel . ,dst)))))
    (emacs-os-notify "PDF Studio" "Merged PDF Created"
                     (format "%s (%s pages)" dst (alist-get 'pages res)) 'success)
    (emacs-os-pdf-open dst)))

(defun emacs-os-pdf-search (query)
  (interactive "sFind in PDF: ")
  (let ((hits (emacs-os-rpc-safe "pdf.search" `((rel_path . ,emacs-os-pdf--rel) (query . ,query)))))
    (if (null hits)
        (message "No matches for '%s'." query)
      (let* ((choices (mapcar (lambda (h) (cons (format "Page %d: %s" (alist-get 'page h) (alist-get 'snippet h)) (alist-get 'page h))) hits))
             (pick (completing-read "Matches: " (mapcar #'car choices) nil t)))
        (when-let ((p (cdr (assoc pick choices))))
          (setq emacs-os-pdf--page p)
          (emacs-os-pdf-render))))))

;; ---------------------------------------------------------------------------
;; 4. Office Reader (Excel/ODS Grid + Word DOCX + PowerPoint PPTX + PDF Export)
;; ---------------------------------------------------------------------------

(defun emacs-os-office-open (&optional rel-path sheet)
  "Open Word, Excel, or PowerPoint file REL-PATH without Office installed."
  (interactive)
  (let* ((pick (or rel-path
                   (let* ((found (emacs-os-rpc-safe "fs.find" '((query . "") (limit . 200))))
                          (paths (cl-remove-if-not
                                  (lambda (p) (string-match-p "\\.\\(xlsx\\|xlsb\\|xls\\|ods\\|docx\\|pptx\\)$" (downcase p)))
                                  (mapcar (lambda (x) (alist-get 'rel_path x)) found))))
                     (if paths
                         (completing-read "Open Office file: " paths nil nil)
                       (read-string "Workspace Office file path (.xlsx/.docx/.pptx): ")))))
         (ext (downcase (or (file-name-extension pick) "")))
         (buf (get-buffer-create "*Emacs OS Office*")))
    (switch-to-buffer buf)
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (emacs-os-ui-setup-buffer)
        (setq-local header-line-format nil)
        (erase-buffer)
        (insert "\n  "
                (emacs-os-svg-icon-string 'office (emacs-os-color 'teal) 20 "X")
                "  "
                (propertize (format "Office: %s" pick) 'face 'emacs-os-title-face)
                "\n\n")
        (cond
         ((member ext '("xlsx" "xlsm" "xlsb" "xls" "ods"))
          (let ((view (emacs-os-rpc "office.excel.inspect"
                                    `((rel_path . ,pick)
                                      ,@(when sheet `((sheet . ,sheet)))))))
            ;; Sheet tabs
            (insert "  ")
            (dolist (sh (alist-get 'sheets view))
              (let ((sname (alist-get 'name sh)))
                (emacs-os-ui-insert-pill (format "%s (%dx%d)" sname (alist-get 'rows sh) (alist-get 'cols sh))
                                         nil
                                         (lambda () (emacs-os-office-open pick sname))
                                         (equal sname (alist-get 'sheet view)))
                (insert " ")))
            (insert "\n  "
                    (propertize (format "Sheet: %s  ·  Numeric cells: %s  ·  Sum: %.4g%s\n\n"
                                        (alist-get 'sheet view)
                                        (alist-get 'range_count view)
                                        (or (alist-get 'range_sum view) 0.0)
                                        (if-let ((avg (alist-get 'range_avg view))) (format "  ·  Avg: %.4g" avg) ""))
                                'face 'emacs-os-amber-face))
            ;; Monospace aligned grid
            (let ((hdrs (alist-get 'headers view)))
              (insert (propertize (concat "  Row  │ " (mapconcat (lambda (h) (format "%-14s" h)) hdrs " │ ") "\n")
                                  'face '(fixed-pitch emacs-os-muted-face)))
              (insert (propertize (concat "  ─────┼─" (mapconcat (lambda (_) "──────────────") hdrs "─┼─") "\n")
                                  'face '(fixed-pitch emacs-os-card-border-face)))
              (dolist (row (alist-get 'rows view))
                (let ((rnum (or (alist-get 'row (car row)) 0)))
                  (insert (propertize (format "  %4d │ " rnum) 'face '(fixed-pitch emacs-os-muted-face)))
                  (insert (propertize (mapconcat (lambda (c)
                                                   (format "%-14s" (truncate-string-to-width (or (alist-get 'display c) "") 13 nil nil "…")))
                                                 row " │ ")
                                      'face 'fixed-pitch))
                  (insert "\n"))))))
         (t
          (let ((doc (emacs-os-rpc "office.doc.inspect" `((rel_path . ,pick)))))
            (insert "  ")
            (emacs-os-ui-insert-pill "Export as PDF" 'pdf
                                     (lambda ()
                                       (let* ((dst (concat (file-name-sans-extension pick) ".pdf"))
                                              (r (emacs-os-rpc "office.doc.export_pdf" `((rel_path . ,pick) (dest_rel . ,dst)))))
                                         (emacs-os-notify "Office" "Exported PDF"
                                                          (format "%s (%s pages)" dst (alist-get 'pages r)) 'success)
                                         (emacs-os-pdf-open dst)))
                                     t)
            (insert "\n\n")
            (dolist (pg (alist-get 'pages doc))
              (insert "  " (propertize (format "%s %d: %s\n"
                                               (if (equal (alist-get 'kind doc) "pptx") "Slide" "Page")
                                               (alist-get 'index pg)
                                               (alist-get 'heading pg))
                                       'face 'emacs-os-subtitle-face))
              (dolist (ln (alist-get 'lines pg))
                (insert "    " ln "\n"))
              (insert "\n")))))
        (goto-char (point-min))))
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))

;; ---------------------------------------------------------------------------
;; 5. Picture Viewer & Editor
;; ---------------------------------------------------------------------------

(defvar-local emacs-os-pic--rel nil)
(defvar-local emacs-os-pic--siblings nil)
(defvar-local emacs-os-pic--idx 0)

(defun emacs-os-pictures-open (&optional rel-path)
  "Open Picture Viewer & Editor on REL-PATH."
  (interactive)
  (let* ((pick (or rel-path
                   (let* ((found (emacs-os-rpc-safe "fs.find" '((query . "") (limit . 200))))
                          (paths (cl-remove-if-not
                                  (lambda (p) (string-match-p "\\.\\(png\\|jpe?g\\|gif\\|webp\\|bmp\\|ico\\|tiff?\\|qoi\\|svg\\)$" (downcase p)))
                                  (mapcar (lambda (x) (alist-get 'rel_path x)) found))))
                     (if paths
                         (completing-read "Open Picture: " paths nil nil)
                       (read-string "Workspace image relative path: ")))))
         (buf (get-buffer-create "*Emacs OS Pictures*")))
    (switch-to-buffer buf)
    (special-mode)
    (setq-local cursor-type nil)
    (emacs-os-ui-setup-buffer)
    (setq emacs-os-pic--rel pick)
    (emacs-os-pictures-render)
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))

(defun emacs-os-pictures-render ()
  "Render active picture (GUI image or TUI half-block) and built-in editing controls."
  (when (and emacs-os-pic--rel (not (string-empty-p emacs-os-pic--rel)))
    (let* ((info (condition-case err
                     (emacs-os-rpc "pictures.inspect" `((rel_path . ,emacs-os-pic--rel) (tui_cols . 60)))
                   (error (list (cons 'error (error-message-string err))))))
           (inhibit-read-only t))
      (setq-local header-line-format nil)
      (erase-buffer)
      (if-let ((err (alist-get 'error info)))
          (insert "\n  " (propertize "Pictures Studio\n\n" 'face 'emacs-os-title-face)
                  "  " (propertize (format "%s\n" err) 'face 'emacs-os-muted-face))
        (setq emacs-os-pic--siblings (append (alist-get 'siblings info) nil)
              emacs-os-pic--idx (or (alist-get 'sibling_index info) 0))
        (insert "\n  "
                (emacs-os-svg-icon-string 'image (emacs-os-color 'amber) 20 "I")
                "  "
                (propertize (alist-get 'name info) 'face 'emacs-os-title-face)
                "   "
                (propertize (format "%s  ·  %dx%d  ·  %d B  ·  %d/%d  %s"
                                    (alist-get 'format info)
                                    (alist-get 'width info)
                                    (alist-get 'height info)
                                    (alist-get 'size_bytes info)
                                    (1+ emacs-os-pic--idx)
                                    (max 1 (length emacs-os-pic--siblings))
                                    (if (alist-get 'dirty info) "● Unsaved" ""))
                            'face 'emacs-os-muted-face)
                "\n\n  ")
        ;; Edit toolbar pills
        (emacs-os-ui-insert-pill "Prev" nil (lambda () (emacs-os-pictures-step -1)))
        (insert " ")
        (emacs-os-ui-insert-pill "Next" nil (lambda () (emacs-os-pictures-step 1)))
        (insert " ")
        (emacs-os-ui-insert-pill "Rotate 90" nil (lambda () (emacs-os-pictures-do-edit "rotate" '((degrees . 90)))))
        (insert " ")
        (emacs-os-ui-insert-pill "Flip H" nil (lambda () (emacs-os-pictures-do-edit "flip_h")))
        (insert " ")
        (emacs-os-ui-insert-pill "Grayscale" nil (lambda () (emacs-os-pictures-do-edit "grayscale")))
        (insert " ")
        (emacs-os-ui-insert-pill "Brighter" nil (lambda () (emacs-os-pictures-do-edit "brighten" '((delta . 15)))))
        (insert " ")
        (emacs-os-ui-insert-pill "Resize" nil
                                 (lambda ()
                                   (let ((w (read-number "New width: " (alist-get 'width info)))
                                         (h (read-number "New height: " (alist-get 'height info))))
                                     (emacs-os-pictures-do-edit "resize" `((width . ,w) (height . ,h))))))
        (insert " ")
        (emacs-os-ui-insert-pill "Crop" nil
                                 (lambda ()
                                   (let ((x (read-number "Crop X: " 0))
                                         (y (read-number "Crop Y: " 0))
                                         (w (read-number "Crop Width: " (/ (alist-get 'width info) 2)))
                                         (h (read-number "Crop Height: " (/ (alist-get 'height info) 2))))
                                     (emacs-os-pictures-do-edit "crop" `((x . ,x) (y . ,y) (width . ,w) (height . ,h))))))
        (insert " ")
        (emacs-os-ui-insert-pill "Undo" nil (lambda () (emacs-os-pictures-do-edit "undo")))
        (insert " ")
        (emacs-os-ui-insert-pill "Save" nil (lambda () (emacs-os-pictures-do-edit "save") (emacs-os-notify "Pictures" "Saved" emacs-os-pic--rel 'success)) t)
        (insert " ")
        (emacs-os-ui-insert-pill "Save As" nil
                                 (lambda ()
                                   (let ((dst (read-string "Save As (e.g. converted.webp / .jpg / .png): ")))
                                     (emacs-os-pictures-do-edit "save_as" `((dest_rel . ,dst)))
                                     (emacs-os-notify "Pictures" "Converted & Saved" dst 'success))))
        (insert "\n\n  ")
        (let ((pp (alist-get 'preview_path info)))
          (if (and (display-graphic-p) (display-images-p) pp (file-readable-p pp))
              (insert-image (create-image pp nil nil :max-width 860 :max-height 520))
            (dolist (ln (alist-get 'tui_halfblock info))
              (insert "  " (propertize ln 'face 'fixed-pitch) "\n"))))
        (insert "\n")
        (goto-char (point-min))))))

(defun emacs-os-pictures-do-edit (op &optional extra)
  (emacs-os-rpc "pictures.edit" (append `((rel_path . ,emacs-os-pic--rel) (op . ,op)) extra))
  (emacs-os-pictures-render))

(defun emacs-os-pictures-step (delta)
  (when (> (length emacs-os-pic--siblings) 1)
    (let ((n (mod (+ emacs-os-pic--idx delta) (length emacs-os-pic--siblings))))
      (setq emacs-os-pic--rel (nth n emacs-os-pic--siblings))
      (emacs-os-pictures-render))))

;; ---------------------------------------------------------------------------
;; 6. Gapless Background Music Player (DNR Night Watch Aesthetic)
;; ---------------------------------------------------------------------------

(defvar emacs-os-music-refresh-timer nil)

(defvar emacs-os-music-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "SPC") #'emacs-os-music-toggle)
    (define-key map (kbd "C-<left>") #'emacs-os-music-prev)
    (define-key map (kbd "C-<right>") #'emacs-os-music-next)
    (define-key map (kbd "<left>") (lambda () (interactive) (emacs-os-music-seek -10)))
    (define-key map (kbd "<right>") (lambda () (interactive) (emacs-os-music-seek 10)))
    (define-key map (kbd "+") (lambda () (interactive) (emacs-os-music-volume-delta 10)))
    (define-key map (kbd "=") (lambda () (interactive) (emacs-os-music-volume-delta 10)))
    (define-key map (kbd "-") (lambda () (interactive) (emacs-os-music-volume-delta -10)))
    (define-key map (kbd "<f8>") #'emacs-os-music-cycle-order)
    (define-key map (kbd "g") #'emacs-os-music-render)
    map)
  "Keymap for Emacs OS Music Player.")

(define-derived-mode emacs-os-music-mode special-mode "Music"
  "Gapless background music player."
  (setq truncate-lines t
        cursor-type nil)
  (emacs-os-ui-setup-buffer))

(defun emacs-os-music-open (&optional play-rel)
  "Open the responsive 2-Pane Music Studio (Deck Left + Queue Right on >= 1000px)."
  (interactive)
  (when (and play-rel (not (string-empty-p play-rel)))
    (emacs-os-rpc "music.play" `((rel_path . ,play-rel))))
  (let* ((deck-buf (get-buffer-create "*Emacs OS Music*"))
         (queue-buf (get-buffer-create "*Emacs OS Music Queue*"))
         (split-p (>= (emacs-os-ui-workspace-px) 1000)))
    (if split-p
        (emacs-os-ui-split-master-detail deck-buf queue-buf 0.36)
      (emacs-os-ui-clear-workspace)
      (switch-to-buffer deck-buf))
    (with-current-buffer deck-buf
      (unless (derived-mode-p 'emacs-os-music-mode) (emacs-os-music-mode)))
    (emacs-os-music-render)
    (emacs-os-ui-register-responsive "*Emacs OS Music*" #'emacs-os-music-open)
    (when emacs-os-music-refresh-timer (cancel-timer emacs-os-music-refresh-timer))
    (setq emacs-os-music-refresh-timer
          (run-at-time 1.2 1.2
                       (lambda ()
                         (when (get-buffer-window "*Emacs OS Music*")
                           (emacs-os-music-render))
                         (force-mode-line-update t))))
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))

(defun emacs-os-music--insert-queue (queue idx)
  "Insert the numbered playlist queue with active highlight into current buffer."
  (insert "  " (propertize "Playlist Queue\n\n" 'face 'emacs-os-subtitle-face))
  (if (null queue)
      (progn
        (insert "  " (propertize "Queue is empty. Press Enter on any MP3/FLAC/WAV/OGG/M4A file in Files, or click below.\n\n  "
                                 'face 'emacs-os-muted-face))
        (emacs-os-ui-insert-pill "Open Audio File" 'music #'emacs-os-music-pick-file t)
        (insert "\n\n"))
    (let ((i 0))
      (dolist (tr queue)
        (let* ((active-p (= i idx))
               (tr-idx i)
               (td (float (or (alist-get 'duration_sec tr) 0)))
               (tstr (format "%d:%02d" (/ (truncate td) 60) (mod (truncate td) 60)))
               (row-txt (concat (format " %s %2d  " (if active-p "ılı" "   ") (1+ i))
                                (truncate-string-to-width (or (alist-get 'title tr) "Track") 34 nil nil "…")
                                (propertize " " 'display '(space :align-to 44))
                                (truncate-string-to-width (or (alist-get 'artist tr) "") 22 nil nil "…")
                                (propertize " " 'display '(space :align-to 68))
                                tstr
                                " ")))
          (insert "  ")
          (insert-text-button row-txt
                              'face (if active-p 'emacs-os-active-row-face 'default)
                              'follow-link t
                              'action (lambda (_)
                                        (emacs-os-rpc "music.select" `((index . ,tr-idx)))
                                        (emacs-os-music-render)))
          (insert "\n"))
        (setq i (1+ i))))
    (insert "\n")))

(defun emacs-os-music-render ()
  "Render the responsive 2-pane Music Studio (SVG album art & equalizer left, playlist queue right)."
  (when-let ((buf (get-buffer "*Emacs OS Music*")))
    (let* ((st (emacs-os-rpc-safe "music.status"))
           (state (or (alist-get 'state st) "stopped"))
           (cur (alist-get 'current st))
           (queue (append (alist-get 'queue st) nil))
           (idx (or (alist-get 'index st) 0))
           (pos (float (or (alist-get 'position_sec st) 0)))
           (dur (float (or (alist-get 'duration_sec st) 0)))
           (vol (or (alist-get 'volume st) 80))
           (ord (or (alist-get 'order st) "in_order"))
           (spec (append (alist-get 'spectrum st) nil))
           (qbuf (get-buffer "*Emacs OS Music Queue*"))
           (split-p (and qbuf (get-buffer-window qbuf))))
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (setq-local header-line-format nil)
          (erase-buffer)
          (insert "\n  "
                  (emacs-os-svg-icon-string 'music (emacs-os-color 'amber) 20 "♪")
                  "  "
                  (propertize "Music" 'face 'emacs-os-title-face)
                  "   "
                  (propertize (format "%d track%s" (length queue) (if (= (length queue) 1) "" "s"))
                              'face 'emacs-os-muted-face)
                  "\n\n  ")
          (if (emacs-os-svg-available-p)
              (let* ((title (or (alist-get 'title cur) "No Track Playing"))
                     (artist (or (alist-get 'artist cur) "Open a song in Files or click Pick Track"))
                     (meta (if cur
                               (format "%s · %.1f kHz" (alist-get 'codec cur) (/ (float (or (alist-get 'sample_rate cur) 44100)) 1000.0))
                             "MP3 · FLAC · OGG · WAV · AAC · ALAC · Opus"))
                     (svg (emacs-os-ui-music-card-svg title artist meta pos dur spec (equal state "playing") vol ord)))
                (emacs-os-ui-insert-svg-button svg #'emacs-os-music-toggle "Click to Play / Pause")
                (insert "\n\n"))
            (insert (propertize (format "  ♪ %s - %s [%s | %d%% | %s]\n\n"
                                        (or (alist-get 'title cur) "Stopped")
                                        (or (alist-get 'artist cur) "")
                                        state vol ord)
                                'face 'emacs-os-amber-face)))
          (unless split-p
            (emacs-os-music--insert-queue queue idx))
          (emacs-os-ui-insert-keycap-bar
           `(("Space" ,(if (equal state "playing") "Pause" "Play") ,#'emacs-os-music-toggle)
             ("Prev" "Prev" ,#'emacs-os-music-prev)
             ("Next" "Next" ,#'emacs-os-music-next)
             ("+" "Vol+" ,(lambda () (emacs-os-music-volume-delta 10)))
             ("-" "Vol-" ,(lambda () (emacs-os-music-volume-delta -10)))
             ("F8" ,(format "%s" ord) ,#'emacs-os-music-cycle-order)
             ("Open" "Pick Track" ,#'emacs-os-music-pick-file)))
          (goto-char (point-min))))
      (when split-p
        (with-current-buffer qbuf
          (let ((inhibit-read-only t))
            (special-mode)
            (setq-local cursor-type nil header-line-format nil)
            (emacs-os-ui-setup-buffer 'bg-alt)
            (erase-buffer)
            (insert "\n")
            (emacs-os-music--insert-queue queue idx)
            (goto-char (point-min))))))))

(defun emacs-os-music-pick-file ()
  (interactive)
  (let* ((found (emacs-os-rpc-safe "fs.find" '((query . "") (limit . 200))))
         (paths (cl-remove-if-not
                 (lambda (p) (string-match-p "\\.\\(mp3\\|flac\\|ogg\\|wav\\|m4a\\|aac\\|opus\\|aiff?\\)$" (downcase p)))
                 (mapcar (lambda (x) (alist-get 'rel_path x)) found)))
         (pick (if paths
                   (completing-read "Play audio file: " paths nil nil)
                 (read-string "Workspace audio relative path: "))))
    (when (not (string-empty-p pick))
      (emacs-os-music-open pick))))

(defun emacs-os-music-toggle () (interactive) (emacs-os-rpc-safe "music.toggle") (emacs-os-music-render) (force-mode-line-update t))
(defun emacs-os-music-next () (interactive) (emacs-os-rpc-safe "music.next") (emacs-os-music-render) (force-mode-line-update t))
(defun emacs-os-music-prev () (interactive) (emacs-os-rpc-safe "music.prev") (emacs-os-music-render) (force-mode-line-update t))
(defun emacs-os-music-seek (sec) (interactive "nSeek seconds: ") (emacs-os-rpc-safe "music.seek" `((delta_sec . ,sec))) (emacs-os-music-render))
(defun emacs-os-music-cycle-order () (interactive) (emacs-os-rpc-safe "music.order") (emacs-os-music-render))
(defun emacs-os-music-volume-delta (delta)
  (interactive "nVolume delta: ")
  (let* ((st (emacs-os-rpc-safe "music.status"))
         (cur (or (alist-get 'volume st) 80))
         (next (max 0 (min 100 (+ cur delta)))))
    (emacs-os-rpc-safe "music.volume" `((volume . ,next)))
    (emacs-os-music-render)))

(defun emacs-os-music-modeline-segment ()
  "Return compact Now Playing badge for the global status bar when active."
  (when (and (boundp 'emacs-os-daemon-ready) emacs-os-daemon-ready)
    (let* ((st (emacs-os-rpc-safe "music.status"))
           (state (alist-get 'state st)))
      (when (member state '("playing" "paused"))
        (let* ((cur (alist-get 'current st))
               (title (or (alist-get 'title cur) "Track"))
               (pos (truncate (or (alist-get 'position_sec st) 0)))
               (dur (truncate (or (alist-get 'duration_sec st) 0))))
          (propertize (format "  %s %s (%d:%02d/%d:%02d)  "
                              (if (equal state "playing") "♪" "⏸")
                              (truncate-string-to-width title 20 nil nil "…")
                              (/ pos 60) (mod pos 60) (/ dur 60) (mod dur 60))
                      'face 'emacs-os-amber-face))))))

;; ---------------------------------------------------------------------------
;; 7. Smart File Dispatch & Code Editor Ergonomics (DNR Editor Parity)
;; ---------------------------------------------------------------------------

(defun emacs-os-open-enclave-file (rel-path)
  "Open workspace file REL-PATH in the best built-in Emacs OS studio."
  (let ((ext (downcase (or (file-name-extension rel-path) ""))))
    (cond
     ((string= ext "pdf") (emacs-os-pdf-open rel-path))
     ((member ext '("xlsx" "xlsm" "xlsb" "xls" "ods" "docx" "pptx"))
      (emacs-os-office-open rel-path))
     ((member ext '("png" "jpg" "jpeg" "gif" "webp" "bmp" "ico" "tiff" "tif" "qoi" "svg"))
      (emacs-os-pictures-open rel-path))
     ((member ext '("mp3" "flac" "ogg" "wav" "m4a" "aac" "opus" "aiff" "aif"))
      (emacs-os-music-open rel-path))
     (t
      (when (fboundp 'emacs-os-files-open-path)
        (emacs-os-files-open-path rel-path))))))

(defun emacs-os-editor-goto-line-col (spec)
  "Go to LINE or LINE:COL (DNR Ctrl+L style, e.g. `120:5')."
  (interactive "sGo to line or line:col: ")
  (let* ((parts (split-string (string-trim spec) ":"))
         (ln (string-to-number (or (car parts) "1")))
         (col (if (cadr parts) (max 0 (1- (string-to-number (cadr parts)))) 0)))
    (goto-char (point-min))
    (forward-line (max 0 (1- ln)))
    (move-to-column col)))

(defun emacs-os-editor-toggle-comment ()
  "Toggle comment on current line or selected region (Ctrl+/)."
  (interactive)
  (if (use-region-p)
      (comment-or-uncomment-region (region-beginning) (region-end))
    (comment-or-uncomment-region (line-beginning-position) (line-end-position))))

(defun emacs-os-editor-outline ()
  "Jump to function, class, or heading definition in current buffer (Alt+F1)."
  (interactive)
  (call-interactively #'imenu))

(defun emacs-os-editor-expand-selection ()
  "Incrementally expand selection around point (Alt+Up)."
  (interactive)
  (if (not (use-region-p))
      (let ((bounds (or (bounds-of-thing-at-point 'symbol)
                        (bounds-of-thing-at-point 'word))))
        (if bounds
            (progn (goto-char (car bounds)) (push-mark (cdr bounds) t t))
          (mark-sexp)))
    (condition-case nil
        (let ((beg (region-beginning))
              (end (region-end)))
          (goto-char beg)
          (backward-up-list 1)
          (let ((new-beg (point)))
            (forward-sexp 1)
            (let ((new-end (point)))
              (goto-char new-beg)
              (push-mark (max end new-end) t t))))
      (error (mark-paragraph)))))

(provide 'emacs-os-media)
;;; emacs-os-media.el ends here
