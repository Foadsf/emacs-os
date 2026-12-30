;;; emacs-os-media.el --- Tags, documents, pictures and music -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Tags and metadata of files, and the views for PDF, office documents,
;; pictures and music.  Each of these starts with a list of the files it can
;; show.  At the end, commands for the editor.

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-notifications)
(require 'emacs-os-files)

(declare-function hexl-find-file "hexl")

(defconst emacs-os-media-extensions
  '((pdf "pdf")
    (office "xlsx" "xlsm" "xlsb" "xls" "ods" "docx" "pptx")
    (image "png" "jpg" "jpeg" "gif" "webp" "bmp" "ico" "tif" "tiff" "qoi" "svg")
    (music "mp3" "flac" "ogg" "wav" "m4a" "aac" "opus" "aif" "aiff")
    (archive "zip"))
  "File name extensions by kind.")

(defun emacs-os-media--kind (rel)
  "Return the kind of file REL, or nil."
  (let ((ext (downcase (or (file-name-extension rel) ""))))
    (car (seq-find (lambda (k) (member ext (cdr k))) emacs-os-media-extensions))))

(defun emacs-os-open-enclave-file (rel)
  "Open workspace file REL in the view for its kind."
  (pcase (emacs-os-media--kind rel)
    ('pdf (emacs-os-pdf-open rel))
    ('office (emacs-os-office-open rel))
    ('image (emacs-os-pictures-open rel))
    ('music (emacs-os-music-open rel))
    ('archive (emacs-os-archive-open rel))
    (_ (let ((look (emacs-os-rpc-safe "fs.quicklook" `((rel_path . ,rel)))))
         (if (not (string-prefix-p "[Binary " (or (car (alist-get 'preview_lines look)) "")))
             (emacs-os-files-open-path rel)
           (when (yes-or-no-p (format "There is no view for %s. Show its bytes? " (file-name-nondirectory rel)))
             (select-window (emacs-os-ui-main-window))
             (emacs-os-ui--close-companion (selected-window))
             (hexl-find-file (emacs-os--enclave-abs-path rel))))))))

(defconst emacs-os-media-companion
  '("*Emacs OS Preview*" emacs-os-media--render-preview
    :follow t :min 56 :max 110 :pane 46 :share 0.45 :below 30 :below-share 0.45)
  "Preview of the current file of a list.")

(defun emacs-os-media--render-preview ()
  "Fill the preview."
  (emacs-os-files-insert-preview (emacs-os-ui-followed)))

(defun emacs-os-media--insert-library (kind open empty)
  "Insert the list of all files of KIND; OPEN shows one.
EMPTY is the text for an empty list."
  (let* ((extensions (alist-get kind emacs-os-media-extensions))
         (files (sort (mapcan (lambda (ext)
                                (emacs-os-rpc "fs.find" `((query . ,(concat "type:file ext:" ext)) (limit . 500))))
                              extensions)
                      (lambda (a b) (string-greaterp (alist-get 'modified a) (alist-get 'modified b))))))
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "Add a file from this computer" 'folder
                       (lambda ()
                         (funcall open (car (emacs-os-files-import
                                             "" (emacs-os-files--read-computer-file "Add file: " extensions)))))
                       :primary (null files)))
    (insert "\n")
    (if (null files)
        (emacs-os-ui-insert-note empty)
      (emacs-os-ui-insert-columns
       '(("Name" :flex 3) ("Folder" :flex 2 :from 70) ("Modified" :width 13 :from 56) ("Size" :width 9 :align right)))
      (dolist (f files)
        (let* ((rel (alist-get 'rel_path f)) (dir (emacs-os-files--parent rel)))
          (emacs-os-ui-insert-row
           `((,(alist-get 'name f) :flex 3 :icon ,(emacs-os-files--icon-for rel nil))
             (,dir :flex 2 :from 70 :face emacs-os-muted-face)
             (,(emacs-os-ui-when (alist-get 'modified f)) :width 13 :from 56 :face emacs-os-muted-face)
             (,(emacs-os-files--human-size (alist-get 'size f)) :width 9 :align right :face emacs-os-muted-face))
           :id rel :data f :action (lambda () (funcall open rel))))))))

;; ---------------------------------------------------------------------------
;; Archives
;; ---------------------------------------------------------------------------

(defun emacs-os-archive-open (rel)
  "Show what is in the archive REL."
  (emacs-os-ui-drawer
   "*Emacs OS Archive*"
   (lambda ()
     (let ((entries (emacs-os-rpc "archive.list" `((rel_path . ,rel))))
           (dest (file-name-sans-extension rel)))
       (emacs-os-ui-insert-header 'archive (file-name-nondirectory rel) (format "%d entries" (length entries)))
       (emacs-os-ui-insert-pills
        (emacs-os-ui-pill "Extract all" 'folder
                          (lambda ()
                            (when (file-exists-p (emacs-os--enclave-abs-path dest)) (user-error "%s exists already" dest))
                            (emacs-os-rpc "archive.unzip" `((rel_path . ,rel) (dest_dir . ,dest)))
                            (emacs-os-ui-back)
                            (emacs-os-files-open dest))
                          :primary t)
        (emacs-os-ui-pill "Close" nil #'emacs-os-ui-back :key "q"))
       (insert "\n")
       (dolist (e (seq-take entries 500))
         (emacs-os-ui-insert-row
          `((,(alist-get 'name e) :flex 1 :icon ,(emacs-os-files--icon-for (alist-get 'name e) (alist-get 'is_dir e)))
            (,(if (alist-get 'is_dir e) "" (emacs-os-files--human-size (alist-get 'size e)))
             :width 9 :align right :face emacs-os-muted-face))))))
   :width 56))

;; ---------------------------------------------------------------------------
;; Tags
;; ---------------------------------------------------------------------------

(defvar emacs-os-tags--query "" "Query shown in the tags view.")

(defvar emacs-os-tags-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "/" #'emacs-os-tags-query-interactive)
    (define-key map "+" #'emacs-os-tags-tag-file-interactive)
    map)
  "Keys of the tags view.")

(defun emacs-os-tags-open (&optional query)
  "Show the tags and the files that match QUERY."
  (interactive)
  (setq emacs-os-tags--query (or query ""))
  (emacs-os-ui-show "*Emacs OS Tags*" #'emacs-os-tags--render :keymap emacs-os-tags-mode-map
                    :companion '("*Emacs OS Tagged Files*" emacs-os-tags--render-files :min 50 :max 100 :pane 50 :share 0.42)))

(defun emacs-os-tags--render ()
  "Fill the tags view."
  (let ((tags (emacs-os-rpc "tags.list")) (query emacs-os-tags--query))
    (emacs-os-ui-insert-header 'tag "Tags" "Labels on files, with values if you like: boat, year=2026")
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "Find by tags" 'search #'emacs-os-tags-query-interactive :primary t :key "/")
     (emacs-os-ui-pill "Tag a file" 'tag #'emacs-os-tags-tag-file-interactive :key "+"))
    (insert "\n")
    (if (null tags)
        (emacs-os-ui-insert-empty 'tag "No tags yet" "Tag a file here, or select files in Files and press t.")
      (emacs-os-ui-insert-pills
       (mapcar (lambda (tag)
                 (let ((name (alist-get 'tag tag)))
                   (emacs-os-ui-pill (format "%s  %d" name (alist-get 'file_count tag)) nil
                                     (lambda () (emacs-os-tags-open (unless (equal name query) name)))
                                     :primary (equal name query))))
               tags)))
    (when (and tags (not (emacs-os-ui-companion-p)))
      (emacs-os-tags--insert-files query tags))))

(defun emacs-os-tags--render-files ()
  "Fill the pane with the files that match, or all that have a tag."
  (emacs-os-tags--insert-files emacs-os-tags--query (emacs-os-rpc "tags.list")))

(defun emacs-os-tags--insert-files (query tags)
  "Insert the files that match QUERY, or if it is empty those with any of TAGS."
  (let* ((all (string-empty-p query))
         (files (if all
                    (seq-uniq (mapcan (lambda (tag) (append (emacs-os-rpc-safe "tags.query" `((query . ,(alist-get 'tag tag)))) nil))
                                      (seq-take tags 40)))
                  (emacs-os-rpc "tags.query" `((query . ,query))))))
    (emacs-os-ui-insert-heading (if all "Files with tags" query) (format (if (= (length files) 1) "%d file" "%d files") (length files)))
    (insert "\n")
    (unless files (emacs-os-ui-insert-note (if all "None yet." "No file has these tags.")))
    (dolist (rel files)
      (emacs-os-ui-insert-row
       `((,(file-name-nondirectory rel) :flex 2 :icon ,(emacs-os-files--icon-for rel nil))
         (,(emacs-os-files--parent rel) :flex 1 :from 60 :face emacs-os-muted-face))
       :id rel :data rel :action (lambda () (emacs-os-open-enclave-file rel))
       :controls (list (emacs-os-ui-link "Change tags"
                                         (lambda ()
                                           (emacs-os-tags-tag-file-interactive (list rel))
                                           (emacs-os-ui-render "*Emacs OS Tags*")
                                           (when (get-buffer-window "*Emacs OS Tagged Files*")
                                             (emacs-os-ui-render "*Emacs OS Tagged Files*")))))))))

(defun emacs-os-tags-query-interactive ()
  "Find files by their tags."
  (interactive)
  (when-let* ((query (emacs-os-ui-read "Tags (boat and year > 2020, not draft): " emacs-os-tags--query)))
    (emacs-os-tags-open query)))

(defun emacs-os-tags-tag-file-interactive (&optional files)
  "Add tags to FILES or remove some; without FILES, ask for one."
  (interactive)
  (let* ((files (or files (list (or (emacs-os-files-pick "Tag file: ") (user-error "No file chosen")))))
         (state (emacs-os-rpc "tags.get" `((files . ,(vconcat files)))))
         (have (append (alist-get 'common state) (alist-get 'partial state)))
         (known (mapcar (lambda (tag) (alist-get 'tag tag)) (emacs-os-rpc-safe "tags.list")))
         (answer (completing-read-multiple
                  (format "Tags, separated by commas; -tag removes one%s: "
                          (if have (format " (now: %s)" (string-join have ", ")) ""))
                  (append known (mapcar (lambda (tag) (concat "-" tag)) have))))
         (words (seq-remove #'string-empty-p (mapcar #'string-trim answer)))
         (off (mapcar (lambda (w) (substring w 1)) (seq-filter (lambda (w) (string-prefix-p "-" w)) words)))
         (on (seq-remove (lambda (w) (string-prefix-p "-" w)) words)))
    (when on (emacs-os-rpc "tags.add" `((files . ,(vconcat files)) (tags . ,(vconcat on)))))
    (when off (emacs-os-rpc "tags.remove" `((files . ,(vconcat files)) (tags . ,(vconcat off)))))
    (when (get-buffer-window "*Emacs OS Tags*") (emacs-os-ui-render "*Emacs OS Tags*"))
    (when words (message "Changed the tags of %s." (emacs-os-files--count files)))))

;; ---------------------------------------------------------------------------
;; Metadata
;; ---------------------------------------------------------------------------

(defun emacs-os-metadata-open (rel)
  "Show the metadata of workspace file REL."
  (interactive (list (or (emacs-os-files-pick "Metadata of file: ") (user-error "No file chosen"))))
  (emacs-os-ui-drawer "*Emacs OS Metadata*" (lambda () (emacs-os-metadata--render rel)) :width 58))

(defun emacs-os-metadata--render (rel)
  "Fill the drawer with the metadata of REL."
  (let ((report (emacs-os-rpc "metadata.inspect" `((rel_path . ,rel)))) (view (current-buffer)))
    (emacs-os-ui-insert-header 'file (file-name-nondirectory rel)
                               (format "%s, %s" (alist-get 'format report)
                                       (emacs-os-files--human-size (alist-get 'size_bytes report))))
    (emacs-os-ui-insert-pills
     (and (alist-get 'editable report)
          (list
           (emacs-os-ui-pill "Change a field" nil
                             (lambda ()
                               (let* ((key (completing-read "Field: " (append (mapcar (lambda (f) (symbol-name (car f)))
                                                                                      (alist-get 'fields report))
                                                                              '("Title" "Author" "Comment"))))
                                      (value (read-string (format "%s (empty to remove it): " key)
                                                          (let ((old (alist-get (intern key) (alist-get 'fields report))))
                                                            (and old (format "%s" old))))))
                                 (emacs-os-rpc "metadata.set" `((rel_path . ,rel) (key . ,key) (value . ,value)))
                                 (emacs-os-ui-render view)))
                             :primary t)
           (emacs-os-ui-pill "Remove all" 'trash
                             (lambda ()
                               (when (yes-or-no-p (format "Remove the metadata of %s? " rel))
                                 (let ((r (emacs-os-rpc "metadata.strip" `((rel_path . ,rel)))))
                                   (emacs-os-ui-render view)
                                   (message "Removed %s fields." (alist-get 'stripped r))))))))
     (and (alist-get 'has_backup report)
          (emacs-os-ui-pill "Undo changes" 'history
                            (lambda ()
                              (emacs-os-rpc "metadata.undo" `((rel_path . ,rel)))
                              (emacs-os-ui-render view))))
     (emacs-os-ui-pill "Close" nil #'emacs-os-ui-back :key "q"))
    (insert "\n")
    (if (alist-get 'fields report)
        (emacs-os-ui-insert-fields (alist-get 'fields report))
      (emacs-os-ui-insert-note "This file has no metadata."))
    (insert "\n")
    (emacs-os-ui-insert-note (format "SHA-256 starts with %s" (alist-get 'sha256_prefix report)))))

;; ---------------------------------------------------------------------------
;; PDF
;; ---------------------------------------------------------------------------

(defvar emacs-os-pdf--rel nil "PDF shown, or nil for the list.")
(defvar emacs-os-pdf--page 1)
(defvar emacs-os-pdf--total 1)
(defvar emacs-os-pdf--dark nil "Non-nil for light text on dark paper.")
(defvar emacs-os-pdf--zoom 1.0 "Width of the page relative to the window.")
(defvar emacs-os-pdf--organize nil "Non-nil to show the list of pages.")

(defvar emacs-os-pdf-mode-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,key . ,command)
                   '(("n" . emacs-os-pdf-next-page) ("<next>" . emacs-os-pdf-scroll-down) ("SPC" . emacs-os-pdf-scroll-down)
                     ("<right>" . emacs-os-pdf-next-page) ("<left>" . emacs-os-pdf-prev-page)
                     ("p" . emacs-os-pdf-prev-page) ("<prior>" . emacs-os-pdf-scroll-up)
                     ("C-l" . emacs-os-pdf-goto-page) ("/" . emacs-os-pdf-search) ("C-f" . emacs-os-pdf-search)
                     ("<f7>" . emacs-os-pdf-search) ("<f8>" . emacs-os-pdf-toggle-dark) ("d" . emacs-os-pdf-toggle-dark)
                     ("<f4>" . emacs-os-pdf-toggle-editor) ("e" . emacs-os-pdf-toggle-editor)
                     ("+" . emacs-os-pdf-zoom-in) ("=" . emacs-os-pdf-zoom-in) ("-" . emacs-os-pdf-zoom-out)
                     ("r" . emacs-os-pdf-rotate-current) ("D" . emacs-os-pdf-delete-current)
                     ("u" . emacs-os-pdf-undo) ("C-z" . emacs-os-pdf-undo) ("s-z" . emacs-os-pdf-undo)
                     ("C-y" . emacs-os-pdf-redo) ("S" . emacs-os-pdf-save) ("C-s" . emacs-os-pdf-save)
                     ("s-s" . emacs-os-pdf-save)))
      (define-key map (kbd key) command))
    map)
  "Keys of the PDF view.")

(defun emacs-os-pdf-open (&optional rel)
  "Show PDF REL, or the list of PDFs."
  (interactive)
  (setq emacs-os-pdf--rel rel emacs-os-pdf--page 1 emacs-os-pdf--organize nil emacs-os-pdf--zoom 1.0)
  (emacs-os-pdf--show))

(defun emacs-os-pdf--show ()
  "Show the PDF view."
  (emacs-os-ui-show "*Emacs OS PDF*" #'emacs-os-pdf-render :keymap emacs-os-pdf-mode-map
                    :tall (and emacs-os-pdf--rel t)
                    :companion (unless emacs-os-pdf--rel emacs-os-media-companion)))

(defun emacs-os-pdf--redraw ()
  "Fill the PDF view again and go to its top."
  (emacs-os-ui-render "*Emacs OS PDF*")
  (when (equal (buffer-name) "*Emacs OS PDF*")
    (goto-char (point-min))
    (set-window-start nil (point-min))
    (set-window-vscroll nil 0 t)))

(defun emacs-os-pdf-render ()
  "Fill the PDF view."
  (if (null emacs-os-pdf--rel)
      (progn
        (emacs-os-ui-insert-header 'pdf "PDF" "Read PDFs; rotate, reorder, extract and merge their pages")
        (emacs-os-media--insert-library 'pdf #'emacs-os-pdf-open "There are no PDF files in the workspace yet."))
    (let* ((rel emacs-os-pdf--rel)
           (info (emacs-os-rpc "pdf.inspect" `((rel_path . ,rel))))
           (total (max 1 (or (alist-get 'page_count info) 1))))
      (setq emacs-os-pdf--total total
            emacs-os-pdf--page (max 1 (min emacs-os-pdf--page total)))
      (emacs-os-ui-insert-header
       'pdf (file-name-nondirectory rel)
       (concat (let ((beside (if emacs-os-pdf--organize 1 (emacs-os-pdf--beside))))
                 (if (> beside 1) (format "Pages %d to %d of %d" emacs-os-pdf--page (+ emacs-os-pdf--page beside -1) total)
                   (format "Page %d of %d" emacs-os-pdf--page total)))
               (if (alist-get 'dirty info) ", changes not saved" "")))
      (emacs-os-ui-insert-pills
       (emacs-os-ui-pill "All PDFs" nil (lambda () (emacs-os-pdf-open)))
       (unless emacs-os-pdf--organize
         (list (emacs-os-ui-pill "Previous" nil #'emacs-os-pdf-prev-page :key "p")
               (emacs-os-ui-pill "Next" nil #'emacs-os-pdf-next-page :key "n")
               (emacs-os-ui-pill "Go to" nil #'emacs-os-pdf-goto-page)
               (emacs-os-ui-pill "Find" 'search #'emacs-os-pdf-search :key "/")
               (and (display-graphic-p)
                    (list (emacs-os-ui-pill "−" nil #'emacs-os-pdf-zoom-out)
                          (emacs-os-ui-pill "+" nil #'emacs-os-pdf-zoom-in)
                          (emacs-os-ui-pill "Dark paper" nil #'emacs-os-pdf-toggle-dark :primary emacs-os-pdf--dark)))))
       (emacs-os-ui-pill (if emacs-os-pdf--organize "Read" "Pages") nil #'emacs-os-pdf-toggle-editor :key "F4")
       (and (alist-get 'can_undo info) (emacs-os-ui-pill "Undo" 'history #'emacs-os-pdf-undo :key "u"))
       (and (alist-get 'dirty info) (emacs-os-ui-pill "Save" nil #'emacs-os-pdf-save :primary t :key "Ctrl+S")))
      (insert "\n")
      (when (alist-get 'is_signed info)
        (emacs-os-ui-insert-note "This document is signed. Saving changes makes the signature invalid." 'emacs-os-warning-face)
        (insert "\n"))
      (if emacs-os-pdf--organize
          (emacs-os-pdf--render-pages info)
        (emacs-os-pdf--render-page)))))

(defun emacs-os-pdf--beside ()
  "Return how many pages the window can show side by side."
  (if (and (display-graphic-p) (<= emacs-os-pdf--zoom 1.0))
      (max 1 (min 3 (- emacs-os-pdf--total emacs-os-pdf--page -1)
                  (/ (emacs-os-ui-window-pixels (emacs-os-ui--window)) (emacs-os-ui-px 590))))
    1))

(defun emacs-os-pdf--render-page ()
  "Insert the current page, and the next ones beside it if there is room."
  (let* ((window (emacs-os-ui--window)) (beside (emacs-os-pdf--beside)) (gap (emacs-os-ui-px 14))
         (width (round (* emacs-os-pdf--zoom
                          (min (/ (- (emacs-os-ui-window-pixels window) (* gap (1- beside))) beside) (emacs-os-ui-px 900)))))
         (load (lambda (n) (emacs-os-rpc "pdf.page" `((rel_path . ,emacs-os-pdf--rel) (page . ,n)
                                                      (dark_paper . ,(if emacs-os-pdf--dark t :false))
                                                      (width_px . ,(if (display-graphic-p) width 0))))))
         (page (funcall load emacs-os-pdf--page))
         (file (alist-get 'render_path page)))
    (cond
     ((and (display-graphic-p) (equal (alist-get 'render_kind page) "png") (file-readable-p file))
      ;; Without an ascent, pages of different heights begin at the same height.
      (insert-image (create-image file 'png nil :scale 1 :width width :ascent 0) (or (alist-get 'text page) " "))
      (dotimes (i (1- beside))
        (let* ((next (funcall load (+ emacs-os-pdf--page i 1))) (file (alist-get 'render_path next)))
          (when (and file (equal (alist-get 'render_kind next) "png") (file-readable-p file))
            (insert (propertize " " 'display `(space :width (,gap))))
            (insert-image (create-image file 'png nil :scale 1 :width width :ascent 0) (or (alist-get 'text next) " ")))))
      (insert "\n"))
     (t
      (when (display-graphic-p)
        (emacs-os-ui-insert-note "This page cannot be drawn; here is its text.")
        (insert "\n"))
      (insert (let ((text (string-trim-right (or (alist-get 'text page) ""))))
                (if (string-empty-p text) "(This page has no text.)" text))
              "\n")))))

(defun emacs-os-pdf--render-pages (info)
  "Insert the list of the pages in INFO, with what can be done to them."
  (emacs-os-ui-insert-pills
   (emacs-os-ui-pill "Append another PDF" nil #'emacs-os-pdf-append-interactive)
   (emacs-os-ui-pill "Merge files" 'pdf #'emacs-os-pdf-merge-interactive))
  (insert "\n")
  (dolist (page (alist-get 'pages info))
    (let ((n (alist-get 'page page)) (rotation (or (alist-get 'rotation page) 0)))
      (emacs-os-ui-insert-row
       `((,(format "Page %d" n) :width 9 :face (:weight semi-bold))
         (,(if (= rotation 0) "" (format "%d°" rotation)) :width 5 :face emacs-os-muted-face)
         (,(or (alist-get 'snippet page) "") :flex 1 :from 90 :face emacs-os-muted-face))
       :id n :data page
       :action (lambda () (setq emacs-os-pdf--page n emacs-os-pdf--organize nil) (emacs-os-pdf--redraw))
       :controls
       (list (emacs-os-ui-link "Rotate" (lambda () (emacs-os-pdf--edit "rotate" `(pages . [,n]) '(degrees . 90))))
             (and (> n 1) (emacs-os-ui-link "Up" (lambda () (emacs-os-pdf--edit "move" `(from . ,n) `(to . ,(1- n))))))
             (and (< n emacs-os-pdf--total)
                  (emacs-os-ui-link "Down" (lambda () (emacs-os-pdf--edit "move" `(from . ,n) `(to . ,(1+ n))))))
             (emacs-os-ui-link "Extract"
                               (lambda ()
                                 (when-let* ((name (emacs-os-ui-read "Save the page as: " (format "%s-page-%d.pdf" (file-name-sans-extension emacs-os-pdf--rel) n))))
                                   (emacs-os-pdf--edit "extract" `(pages . [,n]) `(dest_rel . ,name))
                                   (message "Saved %s." name))))
             (and (> emacs-os-pdf--total 1)
                  (emacs-os-ui-link "Delete" (lambda () (emacs-os-pdf--edit "delete" `(pages . [,n]))) :danger t)))))))

(defun emacs-os-pdf--edit (op &rest arguments)
  "Do OP with ARGUMENTS to the PDF and show the result."
  (emacs-os-rpc "pdf.edit" `((rel_path . ,(or emacs-os-pdf--rel (user-error "Open a PDF first"))) (op . ,op) ,@arguments))
  (emacs-os-ui-render "*Emacs OS PDF*"))

(defun emacs-os-pdf--go (page)
  "Show PAGE."
  (if (<= 1 page emacs-os-pdf--total)
      (progn (setq emacs-os-pdf--page page) (emacs-os-pdf--redraw))
    (message (if (< page 1) "This is the first page." "This is the last page."))))

(defun emacs-os-pdf-next-page () "Show the next page." (interactive) (emacs-os-pdf--go (1+ emacs-os-pdf--page)))
(defun emacs-os-pdf-prev-page () "Show the page before." (interactive) (emacs-os-pdf--go (1- emacs-os-pdf--page)))
(defun emacs-os-pdf-goto-page (n) "Show page N." (interactive "nGo to page: ") (emacs-os-pdf--go n))

(defun emacs-os-pdf-scroll-down ()
  "Scroll on, and at the end of the page go to the next one."
  (interactive)
  (condition-case nil
      (if (pos-visible-in-window-p (point-max)) (emacs-os-pdf-next-page)
        (let ((before (list (window-start) (window-vscroll nil t))))
          (scroll-up)
          (when (equal before (list (window-start) (window-vscroll nil t))) (emacs-os-pdf-next-page))))
    (end-of-buffer (emacs-os-pdf-next-page))))

(defun emacs-os-pdf-scroll-up ()
  "Scroll back, and at the start of the page go to the one before."
  (interactive)
  (condition-case nil
      (if (and (= (window-start) (point-min)) (= (window-vscroll nil t) 0)) (emacs-os-pdf-prev-page) (scroll-down))
    (beginning-of-buffer (emacs-os-pdf-prev-page))))

(defun emacs-os-pdf-toggle-dark ()
  "Switch between white and dark paper."
  (interactive)
  (setq emacs-os-pdf--dark (not emacs-os-pdf--dark))
  (emacs-os-ui-render "*Emacs OS PDF*"))

(defun emacs-os-pdf-toggle-editor ()
  "Switch between reading and the list of pages."
  (interactive)
  (unless emacs-os-pdf--rel (user-error "Open a PDF first"))
  (setq emacs-os-pdf--organize (not emacs-os-pdf--organize))
  (emacs-os-pdf--redraw))

(defun emacs-os-pdf-zoom-in ()
  "Show the page larger."
  (interactive)
  (setq emacs-os-pdf--zoom (min 2.5 (+ emacs-os-pdf--zoom 0.15)))
  (emacs-os-ui-render "*Emacs OS PDF*"))

(defun emacs-os-pdf-zoom-out ()
  "Show the page smaller."
  (interactive)
  (setq emacs-os-pdf--zoom (max 0.4 (- emacs-os-pdf--zoom 0.15)))
  (emacs-os-ui-render "*Emacs OS PDF*"))

(defun emacs-os-pdf-rotate-current ()
  "Rotate this page to the right."
  (interactive)
  (emacs-os-pdf--edit "rotate" `(pages . [,emacs-os-pdf--page]) '(degrees . 90)))

(defun emacs-os-pdf-delete-current ()
  "Delete this page."
  (interactive)
  (when (yes-or-no-p (format "Delete page %d? " emacs-os-pdf--page))
    (emacs-os-pdf--edit "delete" `(pages . [,emacs-os-pdf--page]))))

(defun emacs-os-pdf-undo () "Undo the last change of the PDF." (interactive) (emacs-os-pdf--edit "undo"))
(defun emacs-os-pdf-redo () "Redo the change of the PDF that was undone." (interactive) (emacs-os-pdf--edit "redo"))

(defun emacs-os-pdf-save ()
  "Save the changes of the PDF."
  (interactive)
  (emacs-os-pdf--edit "save")
  (message "Saved %s." emacs-os-pdf--rel))

(defun emacs-os-pdf-append-interactive ()
  "Add the pages of another PDF at the end."
  (interactive)
  (when-let* ((other (emacs-os-files-pick "Append PDF: " '("pdf"))))
    (emacs-os-pdf--edit "append" `(other_rel . ,other))))

(defun emacs-os-pdf-merge-interactive ()
  "Merge PDF files and pictures into a new PDF."
  (interactive)
  (let* ((extensions '("pdf" "png" "jpg" "jpeg"))
         (files (sort (emacs-os-files-find-by-extension extensions) #'string-lessp)) (chosen nil) (more t))
    (unless files (user-error "There are no PDF files or pictures in the workspace"))
    (while more
      (let ((next (emacs-os-ui-choose
                   (if chosen (format "%d chosen; next: " (length chosen)) "First file: ")
                   (append (and chosen '(("Done" . done))) (seq-difference files chosen)))))
        (if (or (null next) (eq next 'done)) (setq more nil) (push next chosen))
        (when (length= chosen (length files)) (setq more nil))))
    (when chosen
      (let ((dest (or (emacs-os-ui-read "Save as: " "merged.pdf") (user-error "No name given"))))
        (emacs-os-rpc "pdf.merge" `((sources . ,(vconcat (reverse chosen))) (dest_rel . ,dest)))
        (emacs-os-pdf-open dest)))))

(defun emacs-os-pdf-search (query)
  "Find QUERY in the PDF."
  (interactive "sFind in this PDF: ")
  (let ((hits (emacs-os-rpc "pdf.search" `((rel_path . ,(or emacs-os-pdf--rel (user-error "Open a PDF first"))) (query . ,query)))))
    (if (null hits)
        (message "%s is not in this PDF." query)
      (when-let* ((page (emacs-os-ui-choose
                         (format "Found %d: " (length hits))
                         (mapcar (lambda (h) (cons (format "Page %d: %s" (alist-get 'page h) (alist-get 'snippet h)) (alist-get 'page h)))
                                 hits))))
        (setq emacs-os-pdf--organize nil)
        (emacs-os-pdf--go page)))))

;; ---------------------------------------------------------------------------
;; Office documents
;; ---------------------------------------------------------------------------

(defvar emacs-os-office--rel nil "Document shown, or nil for the list.")
(defvar emacs-os-office--sheet nil "Sheet shown.")
(defvar emacs-os-office--row 0 "First row shown.")
(defvar emacs-os-office--column 0 "First column shown.")

(defvar emacs-os-office-mode-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,key . ,command)
                   '(("/" . emacs-os-office-search) ("C-f" . emacs-os-office-search) ("C-l" . emacs-os-office-goto)
                     ("<next>" . emacs-os-office-page-down) ("<prior>" . emacs-os-office-page-up)))
      (define-key map (kbd key) command))
    map)
  "Keys of the office view.")

(defun emacs-os-office-open (&optional rel sheet)
  "Show SHEET of document REL, or the list of documents."
  (interactive)
  (setq emacs-os-office--rel rel emacs-os-office--sheet sheet emacs-os-office--row 0 emacs-os-office--column 0)
  (emacs-os-ui-show "*Emacs OS Office*" #'emacs-os-office--render :keymap emacs-os-office-mode-map
                    ;; A sheet uses the whole width, a text is read in lines that are not too long.
                    :max-width (unless (or (null rel) (emacs-os-office--spreadsheet-p)) 110)
                    :companion (unless rel emacs-os-media-companion)))

(defun emacs-os-office--spreadsheet-p ()
  "Return non-nil if the document is a spreadsheet."
  (and emacs-os-office--rel
       (member (downcase (or (file-name-extension emacs-os-office--rel) "")) '("xlsx" "xlsm" "xlsb" "xls" "ods"))))

(defun emacs-os-office--render ()
  "Fill the office view."
  (cond
   ((null emacs-os-office--rel)
    (emacs-os-ui-insert-header 'office "Office" "Read Word, Excel and PowerPoint documents")
    (emacs-os-media--insert-library 'office #'emacs-os-office-open "There are no office documents in the workspace yet."))
   ((emacs-os-office--spreadsheet-p) (emacs-os-office--render-sheet))
   (t (emacs-os-office--render-document))))

(defun emacs-os-office--render-document ()
  "Insert a text document or presentation."
  (let* ((rel emacs-os-office--rel)
         (doc (emacs-os-rpc "office.doc.inspect" `((rel_path . ,rel))))
         (slides (equal (alist-get 'kind doc) "pptx")) (pages (alist-get 'pages doc)))
    (emacs-os-ui-insert-header 'office (file-name-nondirectory rel)
                               (if slides (format "%d slides, text only" (length pages)) "Text only"))
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "All documents" nil (lambda () (emacs-os-office-open)))
     (emacs-os-ui-pill "Save text as PDF" 'pdf
                       (lambda ()
                         (when-let* ((dest (emacs-os-ui-read "Save as: " (concat (file-name-sans-extension rel) ".pdf"))))
                           (emacs-os-rpc "office.doc.export_pdf" `((rel_path . ,rel) (dest_rel . ,dest)))
                           (emacs-os-pdf-open dest)))))
    (dolist (page pages)
      (emacs-os-ui-insert-heading (let ((heading (or (alist-get 'heading page) "")))
                                    (if slides (format "%d. %s" (alist-get 'index page) heading) heading)))
      (dolist (line (alist-get 'lines page)) (insert line "\n")))))

(defun emacs-os-office--render-sheet ()
  "Insert a part of a sheet."
  (let* ((rel emacs-os-office--rel) (width (1- (emacs-os-ui-window-width)))
         (columns (max 1 (floor (/ (- width 6) 15.0))))
         (rows (max 12 (- (window-body-height (emacs-os-ui--window)) 14)))
         (view (emacs-os-rpc "office.excel.inspect"
                             `((rel_path . ,rel) (start_row . ,emacs-os-office--row) (start_col . ,emacs-os-office--column)
                               (max_rows . ,rows) (max_cols . ,columns)
                               ,@(and emacs-os-office--sheet `((sheet . ,emacs-os-office--sheet))))))
         (sheet (alist-get 'sheet view))
         (info (seq-find (lambda (s) (equal (alist-get 'name s) sheet)) (alist-get 'sheets view)))
         (count (or (alist-get 'range_count view) 0)))
    (emacs-os-ui-insert-header
     'office (file-name-nondirectory rel)
     (concat (format "%s, %d rows, %d columns" sheet (or (alist-get 'rows info) 0) (or (alist-get 'cols info) 0))
             (if (> count 0) (format ".  Shown here: sum %.6g, average %.6g" (alist-get 'range_sum view) (or (alist-get 'range_avg view) 0)) "")))
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "All documents" nil (lambda () (emacs-os-office-open)))
     (emacs-os-ui-pill "Find" 'search #'emacs-os-office-search :key "/")
     (emacs-os-ui-pill "Go to cell" nil #'emacs-os-office-goto)
     (and (> emacs-os-office--row 0) (emacs-os-ui-pill "Up" nil #'emacs-os-office-page-up))
     (and (< (+ emacs-os-office--row rows) (or (alist-get 'rows info) 0)) (emacs-os-ui-pill "Down" nil #'emacs-os-office-page-down))
     (and (> emacs-os-office--column 0)
          (emacs-os-ui-pill "Left" nil (lambda () (emacs-os-office--move emacs-os-office--row (- emacs-os-office--column columns)))))
     (and (< (+ emacs-os-office--column columns) (or (alist-get 'cols info) 0))
          (emacs-os-ui-pill "Right" nil (lambda () (emacs-os-office--move emacs-os-office--row (+ emacs-os-office--column columns))))))
    (when (length> (alist-get 'sheets view) 1)
      (insert "\n")
      (emacs-os-ui-insert-pills
       (mapcar (lambda (s)
                 (let ((name (alist-get 'name s)))
                   (emacs-os-ui-pill name nil (lambda () (emacs-os-office-open rel name)) :primary (equal name sheet))))
               (alist-get 'sheets view))))
    (insert "\n")
    (emacs-os-ui-insert-columns
     (cons '("" :width 4) (mapcar (lambda (h) (list h :width 13)) (alist-get 'headers view))))
    (dolist (row (alist-get 'rows view))
      (emacs-os-ui-insert-row
       (cons (list (format "%s" (or (alist-get 'row (car row)) "")) :width 4 :face 'emacs-os-muted-face)
             (mapcar (lambda (cell)
                       (list (or (alist-get 'display cell) "") :width 13 :align (and (alist-get 'numeric cell) 'right)))
                     row))
       :data row))))

(defun emacs-os-office--move (row column)
  "Show the sheet from ROW and COLUMN on."
  (setq emacs-os-office--row (max 0 row) emacs-os-office--column (max 0 column))
  (emacs-os-ui-render "*Emacs OS Office*"))

(defun emacs-os-office-page-down ()
  "Scroll on."
  (interactive)
  (if (emacs-os-office--spreadsheet-p)
      (emacs-os-office--move (+ emacs-os-office--row (max 12 (- (window-body-height) 14))) emacs-os-office--column)
    (scroll-up-command)))

(defun emacs-os-office-page-up ()
  "Scroll back."
  (interactive)
  (if (emacs-os-office--spreadsheet-p)
      (emacs-os-office--move (- emacs-os-office--row (max 12 (- (window-body-height) 14))) emacs-os-office--column)
    (scroll-down-command)))

(defun emacs-os-office--parse-cell (cell)
  "Return the (ROW . COLUMN) of CELL, like B12, counted from 0."
  (unless (string-match "\\`\\s-*\\([A-Za-z]\\{1,3\\}\\)\\([0-9]+\\)\\s-*\\'" cell)
    (user-error "Write the cell like B12"))
  (let ((column 0) (row (string-to-number (match-string 2 cell))))
    (seq-doseq (c (upcase (match-string 1 cell))) (setq column (+ (* 26 column) (- c 64))))
    (cons (max 0 (1- row)) (1- column))))

(defun emacs-os-office-goto (cell)
  "Show CELL."
  (interactive "sGo to cell (like B12): ")
  (unless (emacs-os-office--spreadsheet-p) (user-error "Open a spreadsheet first"))
  (pcase-let ((`(,row . ,column) (emacs-os-office--parse-cell cell)))
    (emacs-os-office--move row column)))

(defun emacs-os-office-search (query)
  "Find QUERY in the document."
  (interactive "sFind: ")
  (if (not (emacs-os-office--spreadsheet-p))
      (let ((place (save-excursion (goto-char (point-min)) (search-forward query nil t))))
        (if place (goto-char place) (message "%s is not here." query)))
    (let ((hits (emacs-os-rpc "office.excel.search" `((rel_path . ,emacs-os-office--rel) (query . ,query)))))
      (if (null hits)
          (message "%s is not in this document." query)
        (when-let* ((hit (emacs-os-ui-choose
                          (format "Found %d: " (length hits))
                          (mapcar (lambda (h) (cons (format "%s %s: %s" (alist-get 'sheet h) (alist-get 'a1 h) (alist-get 'value h)) h)) hits))))
          (setq emacs-os-office--sheet (alist-get 'sheet hit))
          (emacs-os-office-goto (alist-get 'a1 hit)))))))

;; ---------------------------------------------------------------------------
;; Pictures
;; ---------------------------------------------------------------------------

(defvar emacs-os-pic--rel nil "Picture shown, or nil for the list.")
(defvar emacs-os-pic--info nil "What is known about it.")

(defvar emacs-os-pictures-mode-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,key . ,command)
                   '(("n" . emacs-os-pictures-next) ("<right>" . emacs-os-pictures-next) ("SPC" . emacs-os-pictures-next)
                     ("p" . emacs-os-pictures-previous) ("<left>" . emacs-os-pictures-previous)
                     ("r" . emacs-os-pictures-rotate) ("u" . emacs-os-pictures-undo) ("C-z" . emacs-os-pictures-undo)
                     ("s-z" . emacs-os-pictures-undo) ("C-s" . emacs-os-pictures-save) ("s-s" . emacs-os-pictures-save)))
      (define-key map (kbd key) command))
    map)
  "Keys of the picture view.")

(defun emacs-os-pictures-open (&optional rel)
  "Show picture REL, or the list of pictures."
  (interactive)
  (setq emacs-os-pic--rel rel)
  (emacs-os-ui-show "*Emacs OS Pictures*" #'emacs-os-pictures-render :keymap emacs-os-pictures-mode-map
                    :tall (and rel t)
                    :companion (unless rel emacs-os-media-companion)))

(defun emacs-os-pictures-render ()
  "Fill the picture view."
  (if (null emacs-os-pic--rel)
      (progn
        (emacs-os-ui-insert-header 'image "Pictures" "Look at pictures, crop, rotate and convert them")
        (emacs-os-media--insert-library 'image #'emacs-os-pictures-open "There are no pictures in the workspace yet."))
    (let* ((window (emacs-os-ui--window))
           (info (emacs-os-rpc "pictures.inspect"
                               `((rel_path . ,emacs-os-pic--rel)
                                 ,@(unless (display-graphic-p)
                                     `((tui_cols . ,(max 16 (- (window-body-width window) 2)))
                                       (tui_rows . ,(max 8 (- (window-body-height window) 9))))))))
           (vector (alist-get 'is_svg info)) (count (length (alist-get 'siblings info))))
      (setq emacs-os-pic--info info)
      (emacs-os-ui-insert-header
       'image (alist-get 'name info)
       (concat (format "%s, %d × %d, %s" (alist-get 'format info) (alist-get 'width info) (alist-get 'height info)
                       (emacs-os-files--human-size (alist-get 'size_bytes info)))
               (if (> count 1) (format ", %d of %d in this folder" (1+ (or (alist-get 'sibling_index info) 0)) count) "")
               (if (alist-get 'dirty info) ", changes not saved" "")))
      (emacs-os-ui-insert-pills
       (emacs-os-ui-pill "All pictures" nil (lambda () (emacs-os-pictures-open)))
       (and (> count 1)
            (list (emacs-os-ui-pill "Previous" nil #'emacs-os-pictures-previous :key "p")
                  (emacs-os-ui-pill "Next" nil #'emacs-os-pictures-next :key "n")))
       (unless vector
         (list (emacs-os-ui-pill "Rotate" nil #'emacs-os-pictures-rotate :key "r")
               (emacs-os-ui-pill "Flip" nil (lambda () (emacs-os-pictures-do-edit "flip_h")))
               (emacs-os-ui-pill "Crop" nil #'emacs-os-pictures-crop)
               (emacs-os-ui-pill "Resize" nil #'emacs-os-pictures-resize)
               (emacs-os-ui-pill "Gray" nil (lambda () (emacs-os-pictures-do-edit "grayscale")))
               (emacs-os-ui-pill "Brighter" nil (lambda () (emacs-os-pictures-do-edit "brighten" '((delta . 15)))))
               (emacs-os-ui-pill "Darker" nil (lambda () (emacs-os-pictures-do-edit "brighten" '((delta . -15)))))
               (and (alist-get 'can_undo info) (emacs-os-ui-pill "Undo" 'history #'emacs-os-pictures-undo :key "u"))
               (emacs-os-ui-pill "Save as" nil #'emacs-os-pictures-save-as)
               (and (alist-get 'dirty info) (emacs-os-ui-pill "Save" nil #'emacs-os-pictures-save :primary t :key "Ctrl+S")))))
      (insert "\n")
      (let ((file (alist-get 'preview_path info)))
        (if (and (display-graphic-p) file (file-readable-p file))
            (progn
              (insert-image (create-image file nil nil :scale 1
                                          :max-width (max 100 (- (window-body-width window t) 12))
                                          :max-height (max 160 (- (window-body-height window t) (emacs-os-ui-px 190)))))
              (insert "\n"))
          (if vector
              (emacs-os-ui-insert-note "Drawings (SVG) are only shown in the window version of Emacs OS.")
            (emacs-os-pictures--insert-blocks (alist-get 'tui_pixels info))))))))

(defun emacs-os-pictures--insert-blocks (rows)
  "Insert the picture with half blocks for a terminal.
ROWS are lines of pixels, each a string of six hexadecimal digits per
pixel; two of them make a line of text."
  (while rows
    (let ((top (pop rows)) (bottom (or (car rows) "")) (i 0))
      (pop rows)
      (while (< i (length top))
        (insert (propertize "▀" 'face
                            `(:foreground ,(concat "#" (substring top i (+ i 6)))
                              ,@(and (> (length bottom) i)
                                     `(:background ,(concat "#" (substring bottom i (+ i 6))))))))
        (setq i (+ i 6)))
      (insert "\n"))))

(defun emacs-os-pictures-do-edit (op &optional arguments)
  "Do OP with ARGUMENTS to the picture and show the result."
  (emacs-os-rpc "pictures.edit" (append `((rel_path . ,(or emacs-os-pic--rel (user-error "Open a picture first"))) (op . ,op)) arguments))
  (emacs-os-ui-render "*Emacs OS Pictures*"))

(defun emacs-os-pictures-rotate () "Rotate the picture to the right." (interactive) (emacs-os-pictures-do-edit "rotate" '((degrees . 90))))
(defun emacs-os-pictures-undo () "Undo the last change of the picture." (interactive) (emacs-os-pictures-do-edit "undo"))

(defun emacs-os-pictures-save ()
  "Save the changes of the picture."
  (interactive)
  (emacs-os-pictures-do-edit "save")
  (message "Saved %s." emacs-os-pic--rel))

(defun emacs-os-pictures-save-as ()
  "Save the picture under another name, in the format of its extension."
  (interactive)
  (when-let* ((dest (emacs-os-ui-read "Save as (.png, .jpg, .webp ...): " (file-name-sans-extension emacs-os-pic--rel))))
    (unless (eq (emacs-os-media--kind dest) 'image) (user-error "End the name with .png, .jpg or .webp"))
    (when (or (not (file-exists-p (emacs-os--enclave-abs-path dest))) (yes-or-no-p (format "%s exists already. Replace it? " dest)))
      (emacs-os-pictures-do-edit "save_as" `((dest_rel . ,dest)))
      (message "Saved %s." dest))))

(defun emacs-os-pictures-resize ()
  "Change the size of the picture; the height follows the width."
  (interactive)
  (let* ((w (alist-get 'width emacs-os-pic--info)) (h (alist-get 'height emacs-os-pic--info))
         (width (read-number "New width in pixels: " w)))
    (unless (< 0 width 20001) (user-error "The width must be between 1 and 20000"))
    (emacs-os-pictures-do-edit "resize" `((width . ,(round width)) (height . ,(max 1 (round (/ (* (float h) width) w))))))))

(defun emacs-os-pictures-crop ()
  "Cut off a part of the picture at each side."
  (interactive)
  (let* ((w (alist-get 'width emacs-os-pic--info)) (h (alist-get 'height emacs-os-pic--info))
         (cut (mapcar (lambda (side) (max 0 (round (read-number (format "Cut off at the %s, in pixels of %d × %d: " side w h) 0))))
                      '("left" "right" "top" "bottom")))
         (width (- w (nth 0 cut) (nth 1 cut))) (height (- h (nth 2 cut) (nth 3 cut))))
    (unless (and (> width 0) (> height 0)) (user-error "Nothing would be left"))
    (emacs-os-pictures-do-edit "crop" `((x . ,(nth 0 cut)) (y . ,(nth 2 cut)) (width . ,width) (height . ,height)))))

(defun emacs-os-pictures-step (n)
  "Show the picture N further in this folder."
  (let ((all (alist-get 'siblings emacs-os-pic--info)))
    (when (length> all 1)
      (setq emacs-os-pic--rel (nth (mod (+ (or (alist-get 'sibling_index emacs-os-pic--info) 0) n) (length all)) all))
      (emacs-os-ui-render "*Emacs OS Pictures*"))))

(defun emacs-os-pictures-next () "Show the next picture." (interactive) (emacs-os-pictures-step 1))
(defun emacs-os-pictures-previous () "Show the picture before." (interactive) (emacs-os-pictures-step -1))

;; ---------------------------------------------------------------------------
;; Music
;; ---------------------------------------------------------------------------

(defvar emacs-os-music-status nil "What the player reported last.")
(defvar emacs-os-music-refresh-timer nil "Timer that follows the player while it plays.")

(defvar emacs-os-music-mode-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,key . ,command)
                   '(("SPC" . emacs-os-music-toggle) ("n" . emacs-os-music-next) ("p" . emacs-os-music-prev)
                     ("C-<right>" . emacs-os-music-next) ("C-<left>" . emacs-os-music-prev)
                     ("<right>" . emacs-os-music-forward) ("<left>" . emacs-os-music-rewind)
                     ("+" . emacs-os-music-louder) ("=" . emacs-os-music-louder) ("-" . emacs-os-music-quieter)
                     ("<f8>" . emacs-os-music-cycle-order) ("o" . emacs-os-music-pick-file)))
      (define-key map (kbd key) command))
    map)
  "Keys of the music player.")

(defconst emacs-os-music--orders
  '(("in_order" . "In order") ("repeat_all" . "Repeat all") ("repeat_one" . "Repeat one") ("shuffle" . "Shuffle"))
  "What the orders are called.")

(defun emacs-os-music-open (&optional rel)
  "Show the music player; play REL if given."
  (interactive)
  (setq emacs-os-music-status
        (if rel (emacs-os-rpc "music.play" `((rel_path . ,rel))) (emacs-os-rpc "music.status")))
  (emacs-os-ui-show "*Emacs OS Music*" #'emacs-os-music-render
                    :keymap emacs-os-music-mode-map
                    :companion '("*Emacs OS Queue*" emacs-os-music--render-queue :min 58 :max 120 :pane 44 :share 0.5))
  (emacs-os-music--follow))

(defun emacs-os-music--playing-p ()
  "Return non-nil while music plays."
  (equal (alist-get 'state emacs-os-music-status) "playing"))

(defun emacs-os-music--update (status)
  "Show STATUS."
  (let ((track (alist-get 'index emacs-os-music-status)))
    (setq emacs-os-music-status status)
    (when (get-buffer-window "*Emacs OS Music*") (emacs-os-ui-render "*Emacs OS Music*"))
    (when (and (get-buffer-window "*Emacs OS Queue*") (not (eql track (alist-get 'index status))))
      (emacs-os-ui-render "*Emacs OS Queue*"))
    (force-mode-line-update t)
    (emacs-os-music--follow)))

(defun emacs-os-music--follow ()
  "Ask for the state of the player every second as long as it plays."
  (when emacs-os-music-refresh-timer (cancel-timer emacs-os-music-refresh-timer))
  (setq emacs-os-music-refresh-timer
        (and (emacs-os-music--playing-p)
             (run-at-time 1 nil (lambda ()
                                  (emacs-os-rpc-async "music.status" nil #'emacs-os-music--update))))))

(defun emacs-os-music--do (method &optional params)
  "Call METHOD with PARAMS and show the new state."
  (emacs-os-music--update (emacs-os-rpc method params)))

(defun emacs-os-music--clock (seconds)
  "Return SECONDS as minutes and seconds."
  (let ((s (truncate (or seconds 0)))) (format "%d:%02d" (/ s 60) (mod s 60))))

(defun emacs-os-music-render ()
  "Fill the player."
  (let* ((status emacs-os-music-status) (track (alist-get 'current status)) (playing (emacs-os-music--playing-p))
         (position (float (or (alist-get 'position_sec status) 0))) (duration (float (or (alist-get 'duration_sec status) 0)))
         (volume (or (alist-get 'volume status) 80))
         (order (or (cdr (assoc (alist-get 'order status) emacs-os-music--orders)) "In order")))
    (emacs-os-ui-insert-header 'music "Music" nil)
    (if (null track)
        (emacs-os-media--insert-library 'music #'emacs-os-music-open
                                        "There is no music in the workspace yet. MP3, FLAC, OGG, WAV, AAC, ALAC and Opus files can be played.")
      (if (emacs-os-svg-available-p)
          (insert (emacs-os-ui-button
                   (or (alist-get 'title track) "Track") #'emacs-os-music-toggle 'pointer 'hand
                   'help-echo (if playing "Pause" "Play")
                   'display (emacs-os-ui-music-card
                             (alist-get 'title track) (alist-get 'artist track)
                             (format "%s, %.1f kHz" (alist-get 'codec track) (/ (or (alist-get 'sample_rate track) 44100) 1000.0))
                             position duration (alist-get 'spectrum status) playing volume order))
                  "\n\n")
        (insert (propertize (or (alist-get 'title track) "Track") 'face 'emacs-os-amber-face) "\n"
                (propertize (or (alist-get 'artist track) "") 'face 'emacs-os-muted-face) "\n\n"
                (emacs-os-ui-size-bar (if (> duration 0) (/ position duration) 0) (min 50 (- (emacs-os-ui-window-width) 2))) "\n"
                (propertize (format "%s of %s, volume %d%%" (emacs-os-music--clock position) (emacs-os-music--clock duration) volume)
                            'face 'emacs-os-muted-face)
                "\n\n"))
      (emacs-os-ui-insert-pills
       (emacs-os-ui-pill "Previous" nil #'emacs-os-music-prev :key "p")
       (emacs-os-ui-pill (if playing "Pause" "Play") nil #'emacs-os-music-toggle :primary t :key "Space")
       (emacs-os-ui-pill "Next" nil #'emacs-os-music-next :key "n")
       (emacs-os-ui-pill "Quieter" nil #'emacs-os-music-quieter :key "-")
       (emacs-os-ui-pill "Louder" nil #'emacs-os-music-louder :key "+")
       (emacs-os-ui-pill order nil #'emacs-os-music-cycle-order :key "F8")
       (emacs-os-ui-pill "Play a file" 'folder #'emacs-os-music-pick-file :key "o"))
      (unless (emacs-os-ui-companion-p) (emacs-os-music--insert-queue)))))

(defun emacs-os-music--render-queue ()
  "Fill the pane with the queue."
  (emacs-os-music--insert-queue))

(defun emacs-os-music--insert-queue ()
  "Insert the queue."
  (let ((queue (alist-get 'queue emacs-os-music-status)) (current (alist-get 'index emacs-os-music-status)) (i 0))
    (emacs-os-ui-insert-heading "Queue" (format (if (length= queue 1) "%d track" "%d tracks") (length queue)))
    (insert "\n")
    (unless queue
      (emacs-os-ui-insert-note "Play a file, and the others in its folder follow."))
    (dolist (track queue)
      (let ((n i))
        (emacs-os-ui-insert-row
         `((,(number-to-string (1+ n)) :width 3 :face emacs-os-muted-face)
           (,(or (alist-get 'title track) "Track") :flex 3)
           (,(or (alist-get 'artist track) "") :flex 2 :from 60 :face emacs-os-muted-face)
           (,(emacs-os-music--clock (alist-get 'duration_sec track)) :width 6 :align right :face emacs-os-muted-face))
         :id n :data track :selected (eql n current)
         :action (lambda ()
                   (emacs-os-music--do "music.select" `((index . ,n)))
                   (when (get-buffer-window "*Emacs OS Queue*") (emacs-os-ui-render "*Emacs OS Queue*")))))
      (setq i (1+ i)))))

(defun emacs-os-music-pick-file ()
  "Choose a file to play."
  (interactive)
  (when-let* ((file (emacs-os-files-pick "Play: " (alist-get 'music emacs-os-media-extensions))))
    (emacs-os-music-open file)))

(defun emacs-os-music-toggle ()
  "Play or pause; without music, choose some."
  (interactive)
  (if (alist-get 'current (emacs-os-rpc "music.status"))
      (emacs-os-music--do "music.toggle")
    (emacs-os-music-pick-file)))

(defun emacs-os-music--step (method)
  "Call METHOD to go to another track, if there is a queue."
  (if (alist-get 'queue (emacs-os-rpc "music.status"))
      (emacs-os-music--do method)
    (message "Nothing is playing.")))

(defun emacs-os-music-next () "Play the next track." (interactive) (emacs-os-music--step "music.next"))
(defun emacs-os-music-prev () "Play the track before." (interactive) (emacs-os-music--step "music.prev"))
(defun emacs-os-music-seek (seconds) "Go SECONDS on." (interactive "nSeconds: ") (emacs-os-music--do "music.seek" `((delta_sec . ,seconds))))
(defun emacs-os-music-forward () "Go 10 seconds on." (interactive) (emacs-os-music-seek 10))
(defun emacs-os-music-rewind () "Go 10 seconds back." (interactive) (emacs-os-music-seek -10))
(defun emacs-os-music-cycle-order () "Change the order of the tracks." (interactive) (emacs-os-music--do "music.order"))

(defun emacs-os-music-volume-delta (delta)
  "Change the volume by DELTA percent."
  (interactive "nChange volume by: ")
  (emacs-os-music--do "music.volume"
                      `((volume . ,(max 0 (min 100 (+ (or (alist-get 'volume emacs-os-music-status) 80) delta)))))))

(defun emacs-os-music-louder () "Play louder." (interactive) (emacs-os-music-volume-delta 10))
(defun emacs-os-music-quieter () "Play more quietly." (interactive) (emacs-os-music-volume-delta -10))

(defun emacs-os-music-modeline-segment ()
  "Return what is playing, for the status line."
  (when (member (alist-get 'state emacs-os-music-status) '("playing" "paused"))
    (propertize (format "   %s %s  %s" (if (emacs-os-music--playing-p) "♪" "Paused:")
                        (truncate-string-to-width (or (alist-get 'title (alist-get 'current emacs-os-music-status)) "Track") 24 nil nil "…")
                        (emacs-os-music--clock (alist-get 'position_sec emacs-os-music-status)))
                'face 'emacs-os-amber-face)))

;; ---------------------------------------------------------------------------
;; Editor
;; ---------------------------------------------------------------------------

(defun emacs-os-editor-goto-line-col (spec)
  "Go to SPEC, a line or line:column."
  (interactive "sGo to line (or line:column): ")
  (unless (string-match "\\`\\s-*\\([0-9]+\\)\\(?:[:,]\\([0-9]+\\)\\)?\\s-*\\'" spec)
    (user-error "Write the place like 120 or 120:5"))
  (let ((line (string-to-number (match-string 1 spec)))
        (column (if (match-string 2 spec) (string-to-number (match-string 2 spec)) 1)))
    (push-mark nil t)
    (goto-char (point-min))
    (forward-line (max 0 (1- line)))
    (move-to-column (max 0 (1- column)))))

(defun emacs-os-editor-toggle-comment ()
  "Comment or uncomment the selected lines, or this one."
  (interactive)
  (cond (buffer-read-only (message "Nothing to comment here."))
        ((not comment-start) (message "This kind of text has no comments."))
        ((use-region-p) (comment-or-uncomment-region (region-beginning) (region-end)))
        (t (comment-line 1))))

(defun emacs-os-editor-outline ()
  "Go to a heading or definition in this text."
  (interactive)
  (condition-case nil
      (call-interactively #'imenu)
    (imenu-unavailable (message "This text has no outline."))
    (user-error (message "This text has no outline."))))

(defun emacs-os-editor-expand-selection ()
  "Select the word here, or more around what is selected."
  (interactive)
  (if (not (use-region-p))
      (when-let* ((bounds (or (bounds-of-thing-at-point 'symbol) (bounds-of-thing-at-point 'line))))
        (goto-char (car bounds))
        (push-mark (cdr bounds) t t))
    (let ((start (region-beginning)) (end (region-end)))
      (condition-case nil
          (progn
            (goto-char start)
            (backward-up-list 1 t t)
            (let ((open (point)))
              (forward-sexp 1)
              (push-mark (max end (point)) t t)
              (goto-char open)))
        (error (let ((lines (cons (progn (goto-char start) (line-beginning-position))
                                  (progn (goto-char end) (if (bolp) (point) (line-beginning-position 2))))))
                 (if (and (= (car lines) start) (= (cdr lines) end))
                     (progn (push-mark (point-max) t t) (goto-char (point-min)))
                   (push-mark (cdr lines) t t)
                   (goto-char (car lines)))))))))

(provide 'emacs-os-media)
;;; emacs-os-media.el ends here
