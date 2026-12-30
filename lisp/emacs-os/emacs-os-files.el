;;; emacs-os-files.el --- File explorer -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Lists the folders of the workspace, in one or two panes, with a preview
;; next to it where there is room.  A click selects a file, a double click or
;; Enter opens it, as in other file managers.

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-state)
(require 'emacs-os-notifications)

(declare-function emacs-os-open-enclave-file "emacs-os-media")
(declare-function emacs-os-tags-tag-file-interactive "emacs-os-media")
(declare-function emacs-os-metadata-open "emacs-os-media")
(declare-function emacs-os-pdf-open "emacs-os-media")
(declare-function emacs-os-mail-compose "emacs-os-mail")

(defconst emacs-os-files-buffer "*Emacs OS Files*")
(defconst emacs-os-files-second-buffer "*Emacs OS Files 2*")

(defvar-local emacs-os-files-cwd "" "Folder shown here, relative to the workspace.")
(defvar-local emacs-os-files-entries nil "Its entries.")
(defvar-local emacs-os-files-marked nil "Marked paths.")
(defvar emacs-os-files--inspected nil "Entry in the preview.")
(defvar emacs-os-files--inspector-timer nil)

;; Paths

(defun emacs-os-workspace-root ()
  "Return the folder with the files of the workspace."
  (let ((session (alist-get 'active (emacs-os-rpc "session.status"))))
    (when (alist-get 'locked session) (signal 'emacs-os-locked nil))
    (file-name-as-directory (alist-get 'workspace_root session))))

(defun emacs-os--enclave-abs-path (rel)
  "Return the absolute name of workspace file REL."
  (expand-file-name rel (emacs-os-workspace-root)))

(defun emacs-os-files-open-path (rel)
  "Open workspace file REL in the editor."
  (let ((file (emacs-os--enclave-abs-path rel)))
    (make-directory (file-name-directory file) t)
    (emacs-os-ui-visit (find-file-noselect file))))

(defun emacs-os-files--join (folder name)
  "Return the path of NAME in FOLDER."
  (if (string-empty-p folder) name (concat folder "/" name)))

(defun emacs-os-files--parent (rel)
  "Return the folder that contains REL."
  (if (string-search "/" rel) (directory-file-name (file-name-directory rel)) ""))

;; Asking for files

(defun emacs-os-policy (key)
  "Return the value of KEY in the policy of this installation."
  (alist-get key (emacs-os-rpc-safe "system.policy.get")))

(defun emacs-os-files-find-by-extension (extensions)
  "Return the paths of all files with one of EXTENSIONS."
  (mapcan (lambda (ext)
            (mapcar (lambda (hit) (alist-get 'rel_path hit))
                    (emacs-os-rpc "fs.find" `((query . ,(format "type:file ext:%s" ext)) (limit . 500)))))
          extensions))

(defun emacs-os-files-pick (prompt &optional extensions)
  "Ask with PROMPT for a workspace file with one of EXTENSIONS.
The first choice is to add one from this computer."
  (let* ((paths (sort (if extensions
                          (emacs-os-files-find-by-extension extensions)
                        (mapcar (lambda (hit) (alist-get 'rel_path hit))
                                (emacs-os-rpc "fs.find" '((query . "type:file") (limit . 500)))))
                      #'string-lessp))
         (choice (emacs-os-ui-choose
                  prompt (append (mapcar (lambda (p) (cons p p)) paths)
                                 '(("Add a file from this computer..." . import))))))
    (if (eq choice 'import)
        (car (emacs-os-files-import "" (emacs-os-files--read-computer-file "Add file: " extensions)))
      choice)))

(defun emacs-os-files--read-computer-file (prompt &optional extensions)
  "Ask with PROMPT for a file outside the workspace, with one of EXTENSIONS."
  (let ((start (file-name-as-directory
                (or (seq-find #'file-directory-p
                              (list (expand-file-name "Downloads" (or (getenv "USERPROFILE") "~")) ))
                    (expand-file-name "~")))))
    (expand-file-name
     (read-file-name prompt start nil t nil
                     (and extensions
                          (lambda (f) (or (file-directory-p f)
                                          (member (downcase (or (file-name-extension f) "")) extensions))))))))

(defun emacs-os-files-pick-folder (prompt &optional default)
  "Ask with PROMPT for a workspace folder; DEFAULT comes first."
  (let* ((folders (mapcar (lambda (hit) (alist-get 'rel_path hit))
                          (emacs-os-rpc "fs.find" '((query . "type:folder") (limit . 500)))))
         (names (seq-uniq (append (and default (list default)) (list "") (sort folders #'string-lessp))))
         (choice (emacs-os-ui-choose
                  prompt (append (mapcar (lambda (f) (cons (if (string-empty-p f) "Files (top folder)" f) f)) names)
                                 '(("New folder..." . new))))))
    (if (eq choice 'new)
        (let ((name (or (emacs-os-ui-read "Name of the new folder: ") (user-error "No name given"))))
          (emacs-os-rpc "fs.mkdir" `((rel_path . ,name)))
          name)
      choice)))

(defun emacs-os-files-import (folder &rest files)
  "Copy FILES of this computer into workspace FOLDER; return their paths."
  (when (equal (emacs-os-policy 'file_import) "block")
    (user-error "The policy of this installation does not allow adding files"))
  (let ((dir (file-name-as-directory (expand-file-name folder (emacs-os-workspace-root)))))
    (make-directory dir t)
    (mapcar (lambda (file)
              (let* ((name (file-name-nondirectory (directory-file-name file)))
                     (target (expand-file-name name dir)) (n 1))
                (while (file-exists-p target)
                  (setq target (expand-file-name
                                (concat (file-name-sans-extension name) (format " (%d)" n)
                                        (file-name-extension name t))
                                dir)
                        n (1+ n)))
                (if (file-directory-p file)
                    (copy-directory file target nil nil t)
                  (copy-file file target))
                (emacs-os-files--join folder (file-name-nondirectory target))))
            files)))

;; The view

(defun emacs-os-files--icon-for (name dirp)
  "Return the icon (NAME COLOR FALLBACK) of file NAME, or a folder if DIRP."
  (let ((ext (downcase (or (file-name-extension name) ""))))
    (cond
     (dirp '(folder accent "▸"))
     ((string= ext "pdf") '(pdf coral "P"))
     ((member ext '("png" "jpg" "jpeg" "gif" "webp" "bmp" "ico" "tif" "tiff" "svg" "qoi")) '(image teal "I"))
     ((member ext '("mp3" "flac" "ogg" "wav" "m4a" "aac" "opus" "aif" "aiff")) '(music amber "♪"))
     ((member ext '("xlsx" "xlsm" "xlsb" "xls" "ods" "docx" "pptx" "csv")) '(office success "X"))
     ((member ext '("zip" "tar" "gz" "7z" "xz")) '(archive warning "Z"))
     ((member ext '("rs" "el" "c" "h" "py" "js" "ts" "go" "json" "yaml" "toml" "sh" "ps1")) '(code accent "<"))
     (t '(file muted "·")))))

(defun emacs-os-files--human-size (bytes)
  "Return BYTES in words."
  (let ((bytes (or bytes 0)))
    (cond ((>= bytes 1073741824) (format "%.1f GB" (/ bytes 1073741824.0)))
          ((>= bytes 1048576) (format "%.1f MB" (/ bytes 1048576.0)))
          ((>= bytes 1024) (format "%.0f KB" (/ bytes 1024.0)))
          (t (format "%d B" bytes)))))

(defun emacs-os-files--tag-string (tags &optional count)
  "Return TAGS (COUNT of them at most) as text."
  (mapconcat (lambda (tag) (concat "#" tag)) (if count (seq-take tags count) tags) "  "))

(defvar emacs-os-files-mode-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,key ,command)
                   '(("RET" emacs-os-files-activate) ("<double-mouse-1>" emacs-os-files-mouse-open)
                     ("C-<mouse-1>" emacs-os-files-mouse-mark) ("C-<down-mouse-1>" ignore)
                     ("SPC" emacs-os-files-quicklook) ("<f3>" emacs-os-files-open-current)
                     ("<f4>" emacs-os-files-edit-raw) ("<f5>" emacs-os-files-copy)
                     ("<f6>" emacs-os-files-move) ("<f7>" emacs-os-files-mkdir)
                     ("<f8>" emacs-os-files-delete) ("<f9>" emacs-os-files-toggle-inspector)
                     ("<f2>" emacs-os-files-rename) ("<delete>" emacs-os-files-delete)
                     ("<deletechar>" emacs-os-files-delete) ("s-<backspace>" emacs-os-files-delete)
                     ("DEL" emacs-os-files-up-dir) ("<backspace>" emacs-os-files-up-dir)
                     ("M-<up>" emacs-os-files-up-dir) ("s-<up>" emacs-os-files-up-dir)
                     ("<insert>" emacs-os-files-toggle-mark) ("m" emacs-os-files-toggle-mark)
                     ("C-a" emacs-os-files-mark-all) ("s-a" emacs-os-files-mark-all)
                     ("t" emacs-os-files-tag-selected) ("i" emacs-os-files-metadata-selected)
                     ("M" emacs-os-files-send-by-mail) ("P" emacs-os-files-merge-to-pdf)
                     ("2" emacs-os-files-dual-pane) ("u" emacs-os-files-up-dir)
                     ("n" emacs-os-files-new-file) ("+" emacs-os-files-mkdir)
                     ("a" emacs-os-files-add) ("e" emacs-os-files-export)
                     ("c" emacs-os-files-copy) ("r" emacs-os-files-rename) ("d" emacs-os-files-delete)
                     ("z" emacs-os-files-zip) ("x" emacs-os-files-unzip)
                     ("U" emacs-os-files-undo) ("C-z" emacs-os-files-undo) ("s-z" emacs-os-files-undo)
                     ("b" emacs-os-files-bin-open) ("/" emacs-os-files-find-interactive)
                     ("g" emacs-os-files-refresh)))
      (define-key map (kbd key) command))
    map)
  "Keys of the file explorer.")

(defconst emacs-os-files--companion
  '("*Emacs OS Inspector*" emacs-os-files--render-inspector :min 72 :max 130 :pane 46 :share 0.62 :below 32 :below-share 0.55)
  "Preview beside or below the files.")

(defun emacs-os-files-open (&optional folder second)
  "Show FOLDER of the workspace, in the SECOND pane if that is non-nil."
  (interactive)
  (let* ((name (if second emacs-os-files-second-buffer emacs-os-files-buffer))
         (buf (get-buffer name)))
    (when (and folder buf)
      (with-current-buffer buf
        (unless (equal emacs-os-files-cwd folder)
          (setq emacs-os-files-cwd folder emacs-os-files-marked nil))))
    (setq buf (emacs-os-ui-show name #'emacs-os-files-render
                                :keymap emacs-os-files-mode-map
                                :companion (and (not second) (emacs-os-state-get 'preview t)
                                                emacs-os-files--companion)))
    (with-current-buffer buf
      (add-hook 'post-command-hook #'emacs-os-files--schedule-inspector nil t)
      (add-hook 'context-menu-functions #'emacs-os-files--context-menu nil t)
      (setq-local dnd-protocol-alist '(("^file:" . emacs-os-files--drop)))
      (when (and folder (not (equal emacs-os-files-cwd folder)))
        (setq emacs-os-files-cwd folder emacs-os-files-marked nil)
        (emacs-os-ui-render)))
    (emacs-os-ui-first-item)
    (emacs-os-files--schedule-inspector)
    buf))

(defun emacs-os-files-refresh ()
  "Read this folder again."
  (interactive)
  (dolist (name (list emacs-os-files-buffer emacs-os-files-second-buffer))
    (when (get-buffer-window name) (emacs-os-ui-render name)))
  (when (derived-mode-p 'emacs-os-view-mode)
    (setq emacs-os-files--inspected nil)
    (emacs-os-files--schedule-inspector)))

(defun emacs-os-files--go (folder &optional from)
  "Show FOLDER here and select the entry FROM."
  (setq emacs-os-files-cwd folder emacs-os-files-marked nil)
  (emacs-os-ui-render)
  (emacs-os-ui-first-item)
  (when from
    (when-let* ((match (save-excursion
                         (goto-char (point-min))
                         (text-property-search-forward 'emacs-os-id from #'equal))))
      (goto-char (prop-match-beginning match)))))

(defun emacs-os-files--insert-path ()
  "Insert the path of this folder; every part of it is a link."
  (let ((rel "") (here (current-buffer)))
    (insert (emacs-os-ui-button "Files" (lambda () (with-current-buffer here (emacs-os-files--go "")))
                                'face (if (string-empty-p emacs-os-files-cwd) 'bold 'emacs-os-accent-face)))
    (dolist (part (split-string emacs-os-files-cwd "/" t))
      (setq rel (emacs-os-files--join rel part))
      (let ((target rel))
        (insert (propertize "  ›  " 'face 'emacs-os-muted-face)
                (emacs-os-ui-button part (lambda () (with-current-buffer here (emacs-os-files--go target)))
                                    'face (if (equal target emacs-os-files-cwd) 'bold 'emacs-os-accent-face)))))
    (insert "\n\n")))

(defun emacs-os-files-render ()
  "Fill the file explorer."
  (let* ((list (condition-case nil
                   (emacs-os-rpc "fs.list" `((rel_dir . ,emacs-os-files-cwd)))
                 (emacs-os-locked (signal 'emacs-os-locked nil))
                 ;; The folder is gone: fall back to the top.
                 (emacs-os-rpc-error (setq emacs-os-files-cwd "")
                                     (emacs-os-rpc "fs.list" '((rel_dir . ""))))))
         (entries (alist-get 'entries list))
         (largest (apply #'max 1 (mapcar (lambda (e) (or (alist-get 'size e) 0)) entries))))
    (setq emacs-os-files-entries entries
          emacs-os-files-marked (seq-filter
                                 (lambda (m) (seq-some (lambda (e) (equal m (alist-get 'rel_path e))) entries))
                                 emacs-os-files-marked))
    (emacs-os-ui-insert-header
     'folder "Files"
     (concat (format (if (= (length entries) 1) "%d item" "%d items") (or (alist-get 'total_seen list) (length entries)))
             (if (alist-get 'truncated list) (format ", the first %d are shown" (length entries)) "")
             (if emacs-os-files-marked (format ", %d selected" (length emacs-os-files-marked)) "")))
    (unless (string-empty-p emacs-os-files-cwd) (emacs-os-files--insert-path))
    (emacs-os-ui-insert-pills
     (unless (string-empty-p emacs-os-files-cwd)
       (emacs-os-ui-pill "Up" nil #'emacs-os-files-up-dir))
     (emacs-os-ui-pill "New folder" 'folder #'emacs-os-files-mkdir)
     (emacs-os-ui-pill "New file" 'file #'emacs-os-files-new-file)
     (emacs-os-ui-pill "Add files" nil #'emacs-os-files-add)
     (emacs-os-ui-pill "Find" 'search #'emacs-os-files-find-interactive :key "/")
     (emacs-os-ui-pill "Two panes" nil #'emacs-os-files-dual-pane :key "2")
     (emacs-os-ui-pill "Recycle Bin" 'trash #'emacs-os-files-bin-open))
    (insert "\n")
    (if (null entries)
        (emacs-os-ui-insert-empty 'folder "This folder is empty"
                                  "Create a file, or add files from this computer. You can also drop them here.")
      (emacs-os-ui-insert-columns
       '(("Name" :flex 5) ("Tags" :flex 2 :from 84) ("Modified" :width 13 :from 66)
         ("" :width 9 :from 100) ("Size" :width 9 :align right :from 44)))
      (dolist (e entries)
        (let* ((rel (alist-get 'rel_path e)) (dirp (alist-get 'is_dir e)) (start (point))
               (marked (member rel emacs-os-files-marked)))
          (emacs-os-ui-insert-row
           `((,(alist-get 'name e) :flex 5
              :icon ,(if marked '(check coral "✓") (emacs-os-files--icon-for (alist-get 'name e) dirp))
              :face ,(cond (marked 'emacs-os-warning-face) (dirp '(:weight semi-bold))))
             (,(emacs-os-files--tag-string (alist-get 'tags e)) :flex 2 :from 84 :face emacs-os-success-face)
             (,(emacs-os-ui-when (alist-get 'modified e)) :width 13 :from 66 :face emacs-os-muted-face)
             (,(if dirp "" (emacs-os-ui-size-bar (/ (float (or (alist-get 'size e) 0)) largest) 8)) :width 9 :from 100)
             (,(if dirp "" (emacs-os-files--human-size (alist-get 'size e)))
              :width 9 :align right :from 44 :face emacs-os-muted-face))
           :id rel :data e)
          (put-text-property start (1- (point)) 'mouse-face 'highlight))))
    (insert "\n")
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "Rename" nil #'emacs-os-files-rename :key "F2")
     (emacs-os-ui-pill "Open" nil #'emacs-os-files-open-current :key "F3")
     (emacs-os-ui-pill "Edit" nil #'emacs-os-files-edit-raw :key "F4")
     (emacs-os-ui-pill "Copy" nil #'emacs-os-files-copy :key "F5")
     (emacs-os-ui-pill "Move" nil #'emacs-os-files-move :key "F6")
     (emacs-os-ui-pill "Delete" nil #'emacs-os-files-delete :key "F8")
     (emacs-os-ui-pill "Preview" nil #'emacs-os-files-toggle-inspector :key "F9")
     (emacs-os-ui-pill "Tag" 'tag #'emacs-os-files-tag-selected :key "t")
     (emacs-os-ui-pill "More" nil #'emacs-os-files-more))))

(defconst emacs-os-files--more
  '(("Select or unselect" . emacs-os-files-toggle-mark)
    ("Select all" . emacs-os-files-mark-all)
    ("Details and metadata" . emacs-os-files-metadata-selected)
    ("Send by mail" . emacs-os-files-send-by-mail)
    ("Save a copy to this computer" . emacs-os-files-export)
    ("Rename several" . emacs-os-files-bulk-rename)
    ("Compress into a ZIP archive" . emacs-os-files-zip)
    ("Extract the ZIP archive" . emacs-os-files-unzip)
    ("Merge into one PDF" . emacs-os-files-merge-to-pdf)
    ("Undo the last change" . emacs-os-files-undo))
  "Further commands of the file explorer.")

(defun emacs-os-files-more ()
  "Choose one of the further commands."
  (interactive)
  (call-interactively (emacs-os-ui-choose "Do: " emacs-os-files--more)))

(defun emacs-os-files--context-menu (menu click)
  "Fill MENU for the entry at CLICK."
  (let ((pos (posn-point (event-start click))) (buf (current-buffer)))
    (when (and pos (get-text-property pos 'emacs-os-item))
      (goto-char pos)
      (emacs-os-ui--mark-item)
      (setq menu (make-sparse-keymap "File"))
      (dolist (item (reverse (append '(("Open" . emacs-os-files-open-current)
                                       ("Edit as text" . emacs-os-files-edit-raw)
                                       ("Preview" . emacs-os-files-quicklook)
                                       ("Rename" . emacs-os-files-rename)
                                       ("Copy to..." . emacs-os-files-copy)
                                       ("Move to..." . emacs-os-files-move)
                                       ("Delete" . emacs-os-files-delete)
                                       ("Tag" . emacs-os-files-tag-selected))
                                     emacs-os-files--more)))
        (let ((command (cdr item)))
          (define-key menu (vector (intern (car item)))
                      `(menu-item ,(car item)
                                  ,(lambda () (interactive)
                                     (with-current-buffer buf (call-interactively command)))))))))
  menu)

;; Preview

(defun emacs-os-files--schedule-inspector ()
  "Show the current entry in the preview, soon."
  (when (emacs-os-ui-companion-p)
    (let ((entry (emacs-os-ui-item)))
      (unless (equal entry emacs-os-files--inspected)
        (setq emacs-os-files--inspected entry)
        (when emacs-os-files--inspector-timer (cancel-timer emacs-os-files--inspector-timer))
        (setq emacs-os-files--inspector-timer
              (run-with-timer 0.12 nil
                              (lambda ()
                                (setq emacs-os-files--inspector-timer nil)
                                (when (get-buffer-window "*Emacs OS Inspector*")
                                  (emacs-os-ui-render "*Emacs OS Inspector*")))))))))

(defun emacs-os-files--render-inspector ()
  "Fill the preview."
  (emacs-os-files-insert-preview emacs-os-files--inspected))

(defun emacs-os-files--insert-look (rel)
  "Insert a picture or the text of file REL, as large as the window allows."
  (let* ((look (emacs-os-rpc-safe "fs.quicklook" `((rel_path . ,rel)))) (kind (alist-get 'kind look))
         (graphic (display-graphic-p)) (window (emacs-os-ui--window))
         (width (max 80 (- (window-body-width window t) 12)))
         (height (max 5 (1- (emacs-os-ui-lines-left))))
         (page (and (equal kind "pdf")
                    (emacs-os-rpc-safe "pdf.page" `((rel_path . ,rel) (page . 1) (dark_paper . :false)
                                                    (width_px . ,(if graphic (min width (emacs-os-ui-px 700)) 0))))))
         (image (cond ((not graphic) nil)
                      ((equal kind "image") (emacs-os--enclave-abs-path rel))
                      ((equal (alist-get 'render_kind page) "png") (alist-get 'render_path page))))
         (pixels (and (not graphic) (equal kind "image") (not (string-suffix-p ".svg" rel t))
                      (alist-get 'tui_pixels (emacs-os-rpc-safe "pictures.inspect" `((rel_path . ,rel) (tui_cols . ,width) (tui_rows . ,height)))))))
    (cond
     ((and image (file-readable-p image))
      (insert-image (create-image image nil nil :scale 1 :max-width width
                                  :max-height (max (emacs-os-ui-px 120) (emacs-os-ui-px (* height emacs-os-ui--line)))))
      (insert "\n"))
     (pixels (emacs-os-pictures--insert-blocks pixels))
     ;; Not the lines of the file, which are the source of the PDF.
     ((equal kind "pdf")
      (let ((text (string-trim (or (alist-get 'text page) ""))))
        (if (string-empty-p text) (emacs-os-ui-insert-note "The first page has no text.")
          (insert text "\n"))))
     ((alist-get 'preview_lines look)
      (dolist (line (alist-get 'preview_lines look))
        (insert (propertize line 'face 'fixed-pitch) "\n")))
     (t (emacs-os-ui-insert-note "Nothing to preview.")))))

(declare-function emacs-os-pictures--insert-blocks "emacs-os-media")

(defun emacs-os-files--insert-folder (rel)
  "Insert what is in folder REL, as far as the window has room."
  (let* ((entries (alist-get 'entries (emacs-os-rpc-safe "fs.list" `((rel_dir . ,rel)))))
         (count (length entries)) (room (max 5 (- (emacs-os-ui-lines-left) 2)))
         (shown (if (<= count room) entries (seq-take entries (1- room)))))
    (if (null entries)
        (emacs-os-ui-insert-note "This folder is empty.")
      (dolist (e shown)
        (let ((dirp (alist-get 'is_dir e)))
          (emacs-os-ui-insert-row
           `((,(alist-get 'name e) :flex 1 :icon ,(emacs-os-files--icon-for (alist-get 'name e) dirp))
             (,(if dirp "" (emacs-os-files--human-size (alist-get 'size e))) :width 9 :align right :face emacs-os-muted-face))
           :action (lambda ()
                     (select-window (emacs-os-ui-main-window))
                     (if dirp (emacs-os-files-open (alist-get 'rel_path e))
                       (emacs-os-open-enclave-file (alist-get 'rel_path e)))))))
      (unless (eq shown entries)
        (emacs-os-ui-insert-note (format "and %d more" (- count (length shown))))))))

(defun emacs-os-files-insert-preview (entry &optional open)
  "Insert what is known about ENTRY, a file or folder of the workspace.
OPEN is called with its path to open it."
  (if (not (consp entry))
      (emacs-os-ui-insert-empty 'file "Preview" "Select a file to see what is in it.")
    (let* ((rel (alist-get 'rel_path entry)) (name (alist-get 'name entry))
           (dirp (alist-get 'is_dir entry)) (icon (emacs-os-files--icon-for name dirp))
           (tags (alist-get 'tags entry)))
      (emacs-os-ui-insert-header (car icon) name
                                 (concat (if dirp "Folder" (emacs-os-files--human-size (alist-get 'size entry)))
                                         ", " (emacs-os-ui-when (alist-get 'modified entry) t)))
      (when tags
        (insert (propertize (emacs-os-files--tag-string tags) 'face 'emacs-os-success-face) "\n\n"))
      (emacs-os-ui-insert-pills
       (emacs-os-ui-pill "Open" nil (lambda ()
                                      (select-window (emacs-os-ui-main-window))
                                      (cond (open (funcall open rel))
                                            (dirp (emacs-os-files-open rel))
                                            (t (emacs-os-open-enclave-file rel))))
                         :primary t)
       (emacs-os-ui-pill "Tag" 'tag (lambda ()
                                      (emacs-os-tags-tag-file-interactive (list rel))
                                      (emacs-os-files-refresh)))
       (unless dirp
         (emacs-os-ui-pill "Mail" 'mail (lambda () (emacs-os-mail-compose :files (list rel)))))
       (unless dirp
         (emacs-os-ui-pill "Details" nil (lambda () (emacs-os-metadata-open rel)))))
      (insert "\n")
      (emacs-os-ui-insert-rule)
      (insert "\n")
      (if dirp (emacs-os-files--insert-folder rel)
        (emacs-os-files--insert-look rel)))))

(defun emacs-os-files-quicklook ()
  "Show the current file in a drawer."
  (interactive)
  (setq emacs-os-files--inspected (emacs-os-files--current))
  (emacs-os-ui-drawer "*Emacs OS Quick Look*" #'emacs-os-files--render-inspector :width 52))

(defun emacs-os-files-toggle-inspector ()
  "Show or hide the preview."
  (interactive)
  (if (and (not (emacs-os-ui-companion-p)) (not (emacs-os-ui-pane-fits-p (cddr emacs-os-files--companion))))
      (emacs-os-files-quicklook)
    (emacs-os-state-put 'preview (not (emacs-os-ui-companion-p)))
    (setq emacs-os-files--inspected nil)
    (let ((current (emacs-os-ui-item)))
      (emacs-os-files-open)
      (when current (emacs-os-files--select (alist-get 'rel_path current))))))

(defun emacs-os-files--select (rel)
  "Go to the entry with path REL."
  (goto-char (point-min))
  (if-let* ((match (text-property-search-forward 'emacs-os-id rel #'equal)))
      (goto-char (prop-match-beginning match))
    (emacs-os-ui-first-item))
  (emacs-os-ui--mark-item)
  (emacs-os-files--schedule-inspector))

;; Commands

(defun emacs-os-files--current ()
  "Return the current entry, or tell the user to select one."
  (let ((entry (emacs-os-ui-item)))
    (if (consp entry) entry (user-error "Select a file first"))))

(defun emacs-os-files--targets ()
  "Return the marked paths, or else the current one."
  (or (reverse emacs-os-files-marked)
      (list (alist-get 'rel_path (emacs-os-files--current)))))

(defun emacs-os-files--count (paths)
  "Say how many PATHS there are, or name the only one."
  (if (length= paths 1) (file-name-nondirectory (car paths)) (format "%d items" (length paths))))

(defun emacs-os-files-open-current ()
  "Open the current file or folder."
  (interactive)
  (let ((e (emacs-os-files--current)))
    (if (alist-get 'is_dir e)
        (emacs-os-files--go (alist-get 'rel_path e))
      (emacs-os-open-enclave-file (alist-get 'rel_path e)))))

(defun emacs-os-files-activate ()
  "Press the button at point, or open the current file or folder."
  (interactive)
  (if (button-at (point))
      (push-button (point))
    (emacs-os-files-open-current)))

(defun emacs-os-files-mouse-open (event)
  "Open the entry that EVENT, a double click, is on."
  (interactive "e")
  (mouse-set-point event)
  (when (consp (get-text-property (line-beginning-position) 'emacs-os-item))
    (emacs-os-files-open-current)))

(defun emacs-os-files-mouse-mark (event)
  "Select or unselect the entry that EVENT is on."
  (interactive "e")
  (mouse-set-point event)
  (when (consp (get-text-property (line-beginning-position) 'emacs-os-item))
    (emacs-os-files-toggle-mark t)))

(defun emacs-os-files-edit-raw ()
  "Open the current file as text."
  (interactive)
  (let ((e (emacs-os-files--current)))
    (if (alist-get 'is_dir e)
        (message "This is a folder.")
      (emacs-os-files-open-path (alist-get 'rel_path e)))))

(defun emacs-os-files-up-dir ()
  "Go to the folder that contains this one."
  (interactive)
  (if (string-empty-p emacs-os-files-cwd)
      (message "This is the top folder.")
    (emacs-os-files--go (emacs-os-files--parent emacs-os-files-cwd) emacs-os-files-cwd)))

(defun emacs-os-files-toggle-mark (&optional stay)
  "Select or unselect the current entry and, unless STAY, go to the next."
  (interactive)
  (let ((rel (alist-get 'rel_path (emacs-os-files--current))))
    (setq emacs-os-files-marked
          (if (member rel emacs-os-files-marked)
              (delete rel emacs-os-files-marked)
            (cons rel emacs-os-files-marked)))
    (emacs-os-ui-render)
    (unless stay (emacs-os-ui-next))))

(defun emacs-os-files-mark-all ()
  "Select everything in this folder, or nothing if everything is."
  (interactive)
  (let ((all (mapcar (lambda (e) (alist-get 'rel_path e)) emacs-os-files-entries)))
    (setq emacs-os-files-marked (unless (length= emacs-os-files-marked (length all)) (reverse all)))
    (emacs-os-ui-render)))

(defun emacs-os-files-dual-pane ()
  "Show two folders side by side, or go back to one."
  (interactive)
  (let ((second (get-buffer-window emacs-os-files-second-buffer))
        (folder emacs-os-files-cwd))
    (if second
        (progn (delete-window second) (emacs-os-files-open))
      (when (< (emacs-os-ui-window-width) 64) (user-error "The window is too narrow for two panes"))
      (let ((first (emacs-os-ui-main-window)))
        (select-window first)
        (emacs-os-ui--close-companion first)
        (select-window (split-window first nil 'right))
        (emacs-os-files-open folder t)
        (select-window first)
        (emacs-os-ui-render)))))

(defun emacs-os-files--other-folder ()
  "Return the folder in the other pane, or this one."
  (let ((other (if (equal (buffer-name) emacs-os-files-second-buffer)
                   emacs-os-files-buffer emacs-os-files-second-buffer)))
    (if (get-buffer-window other)
        (buffer-local-value 'emacs-os-files-cwd (get-buffer other))
      emacs-os-files-cwd)))

(defun emacs-os-files-tag-selected ()
  "Tag the selected files."
  (interactive)
  (emacs-os-tags-tag-file-interactive (emacs-os-files--targets))
  (emacs-os-files-refresh))

(defun emacs-os-files-metadata-selected ()
  "Show the metadata of the current file."
  (interactive)
  (let ((e (emacs-os-files--current)))
    (if (alist-get 'is_dir e)
        (message "Folders have no metadata.")
      (emacs-os-metadata-open (alist-get 'rel_path e)))))

(defun emacs-os-files-send-by-mail ()
  "Write a mail with the selected files attached."
  (interactive)
  (emacs-os-mail-compose :files (emacs-os-files--targets)))

(defun emacs-os-files-merge-to-pdf ()
  "Merge the selected PDF files and pictures into one PDF."
  (interactive)
  (let* ((targets (emacs-os-files--targets))
         (name (or (emacs-os-ui-read "Name of the PDF: " "merged.pdf") (user-error "No name given")))
         (dest (emacs-os-files--join emacs-os-files-cwd (if (string-suffix-p ".pdf" name t) name (concat name ".pdf"))))
         (res (emacs-os-rpc "pdf.merge" `((sources . ,(vconcat targets)) (dest_rel . ,dest)))))
    (emacs-os-files-refresh)
    (emacs-os-notify "Files" "Merged" (format "%s, %s pages" dest (alist-get 'pages res)) 'success)))

(defun emacs-os-files-find-interactive (query)
  "Find files by QUERY: words, *.pdf, size:+2M, newer:7d, type:folder, -word."
  (interactive "sFind files (a word, *.pdf, size:+2M, newer:7d): ")
  (let ((hits (emacs-os-rpc "fs.find" `((query . ,query) (limit . 200)))))
    (if (null hits)
        (message "No file matches %s." query)
      (when-let* ((hit (emacs-os-ui-choose
                        (format "Found %d: " (length hits))
                        (mapcar (lambda (h)
                                  (cons (format "%s   %s" (alist-get 'rel_path h)
                                                (if (alist-get 'is_dir h) "folder"
                                                  (emacs-os-files--human-size (alist-get 'size h))))
                                        h))
                                hits))))
        (if (alist-get 'is_dir hit)
            (emacs-os-files-open (alist-get 'rel_path hit))
          (emacs-os-open-enclave-file (alist-get 'rel_path hit)))))))

(defun emacs-os-files-mkdir (name)
  "Create folder NAME here."
  (interactive "sName of the new folder: ")
  (unless (string-blank-p name)
    (let ((rel (emacs-os-files--join (or emacs-os-files-cwd "") (string-trim name))))
      (emacs-os-rpc "fs.mkdir" `((rel_path . ,rel)))
      (emacs-os-files-refresh)
      (emacs-os-files--select rel))))

(defun emacs-os-files-new-file (name)
  "Create file NAME here and open it."
  (interactive "sName of the new file: ")
  (unless (string-blank-p name)
    (let ((rel (emacs-os-files--join emacs-os-files-cwd (string-trim name))))
      (when (file-exists-p (emacs-os--enclave-abs-path rel))
        (user-error "%s exists already" name))
      (let ((file (emacs-os--enclave-abs-path rel)))
        (write-region "" nil file nil 'silent))
      (emacs-os-open-enclave-file rel))))

(defun emacs-os-files-add ()
  "Copy a file of this computer into this folder."
  (interactive)
  (let ((new (emacs-os-files-import emacs-os-files-cwd (emacs-os-files--read-computer-file "Add file: "))))
    (emacs-os-files-refresh)
    (emacs-os-files--select (car new))))

(defun emacs-os-files--drop (uri _action)
  "Copy the file URI, dropped on the explorer, into this folder."
  (let ((file (dnd-get-local-file-name uri t)))
    (when file
      (let ((new (emacs-os-files-import emacs-os-files-cwd file)))
        (emacs-os-files-refresh)
        (emacs-os-notify "Files" "Added" (car new) 'success)))
    'private))

(declare-function dnd-get-local-file-name "dnd")

(defun emacs-os-files-export ()
  "Save copies of the selected files outside the workspace."
  (interactive)
  (when (equal (emacs-os-policy 'file_export) "block")
    (user-error "The policy of this installation does not allow saving files elsewhere"))
  (let* ((targets (emacs-os-files--targets))
         (dir (read-directory-name "Save to folder: " (expand-file-name "~/") nil t)))
    (dolist (rel targets)
      (let ((from (emacs-os--enclave-abs-path rel))
            (to (expand-file-name (file-name-nondirectory rel) dir)))
        (if (file-directory-p from)
            (copy-directory from to nil nil t)
          (copy-file from to 1))))
    (emacs-os-notify "Files" "Saved a copy" (format "%s in %s" (emacs-os-files--count targets) dir) 'success)))

(defun emacs-os-files--transfer (method verb)
  "Copy or move the selected files with METHOD; VERB describes it."
  (let* ((targets (emacs-os-files--targets))
         (dest (emacs-os-files-pick-folder (format "%s %s to: " verb (emacs-os-files--count targets))
                                           (emacs-os-files--other-folder)))
         (last nil))
    (dolist (src targets)
      (if (and (equal method "fs.move") (equal (emacs-os-files--parent src) dest))
          (message "%s is in this folder already." src)
        (setq last (alist-get 'path (emacs-os-rpc method `((src . ,src) (dest_dir . ,dest)))))))
    (setq emacs-os-files-marked nil)
    (emacs-os-files-refresh)
    (when last
      (message "%s: %s" (if (equal method "fs.move") "Moved" "Copied") (emacs-os-files--count targets)))))

(defun emacs-os-files-copy ()
  "Copy the selected files to a folder."
  (interactive)
  (emacs-os-files--transfer "fs.copy" "Copy"))

(defun emacs-os-files-move ()
  "Move the selected files to a folder."
  (interactive)
  (emacs-os-files--transfer "fs.move" "Move"))

(defun emacs-os-files-rename ()
  "Rename the current file, or the selected ones."
  (interactive)
  (if (length> emacs-os-files-marked 1)
      (emacs-os-files-bulk-rename)
    (let* ((e (emacs-os-files--current))
           (new (emacs-os-ui-read "New name: " (alist-get 'name e))))
      (when (and new (not (equal new (alist-get 'name e))))
        (let ((path (alist-get 'path (emacs-os-rpc "fs.rename" `((rel_path . ,(alist-get 'rel_path e)) (new_name . ,new))))))
          (emacs-os-files-refresh)
          (emacs-os-files--select path))))))

(defun emacs-os-files-bulk-rename ()
  "Replace a part of the names of the selected files."
  (interactive)
  (let* ((targets (emacs-os-files--targets))
         (from (or (emacs-os-ui-read (format "Rename %s; replace: " (emacs-os-files--count targets)))
                   (user-error "Nothing to replace")))
         (to (read-string (format "Replace %s with: " from)))
         (items (delq nil (mapcar (lambda (rel)
                                    (let* ((name (file-name-nondirectory rel)) (new (string-replace from to name)))
                                      (unless (equal name new) `((rel_path . ,rel) (new_name . ,new)))))
                                  targets))))
    (cond ((null items) (message "%s is in none of the names." from))
          ((yes-or-no-p (format "Rename %d: %s to %s? " (length items)
                                (file-name-nondirectory (alist-get 'rel_path (car items)))
                                (alist-get 'new_name (car items))))
           (emacs-os-rpc "fs.bulk_rename" `((items . ,(vconcat items))))
           (setq emacs-os-files-marked nil)
           (emacs-os-files-refresh)))))

(defun emacs-os-files-delete ()
  "Move the selected files to the Recycle Bin."
  (interactive)
  (let ((targets (emacs-os-files--targets)))
    (when (yes-or-no-p (format "Move %s to the Recycle Bin? " (emacs-os-files--count targets)))
      (dolist (rel targets)
        (emacs-os-rpc "fs.delete_to_bin" `((rel_path . ,rel))))
      (setq emacs-os-files-marked nil)
      (emacs-os-files-refresh)
      (message "Moved %s to the Recycle Bin." (emacs-os-files--count targets)))))

(defun emacs-os-files-zip ()
  "Compress the selected files into a ZIP archive."
  (interactive)
  (let* ((targets (emacs-os-files--targets))
         (name (or (emacs-os-ui-read "Name of the archive: "
                                     (concat (file-name-base (car targets)) ".zip"))
                   (user-error "No name given")))
         (dest (emacs-os-files--join emacs-os-files-cwd (if (string-suffix-p ".zip" name t) name (concat name ".zip")))))
    (emacs-os-rpc "archive.zip" `((sources . ,(vconcat targets)) (dest_zip . ,dest)))
    (setq emacs-os-files-marked nil)
    (emacs-os-files-refresh)
    (emacs-os-files--select dest)))

(defun emacs-os-files-unzip ()
  "Extract the current ZIP archive into a folder next to it."
  (interactive)
  (let* ((rel (alist-get 'rel_path (emacs-os-files--current)))
         (dest (file-name-sans-extension rel)))
    (unless (string-suffix-p ".zip" rel t) (user-error "Select a ZIP archive"))
    (when (file-exists-p (emacs-os--enclave-abs-path dest))
      (user-error "%s exists already" dest))
    (let ((n (alist-get 'extracted (emacs-os-rpc "archive.unzip" `((rel_path . ,rel) (dest_dir . ,dest))))))
      (emacs-os-files-refresh)
      (emacs-os-files--select dest)
      (message "Extracted %s files to %s." n dest))))

(defun emacs-os-files-undo ()
  "Undo the last change of files."
  (interactive)
  (let ((record (emacs-os-rpc "fs.undo")))
    (emacs-os-files-refresh)
    (message "Undone: %s" (string-replace "_" " " (or (alist-get 'kind record) "")))))

;; Recycle Bin

(defun emacs-os-files-bin-open ()
  "Show the Recycle Bin."
  (interactive)
  (emacs-os-ui-show "*Emacs OS Recycle Bin*" #'emacs-os-files--render-bin :max-width 130))

(defun emacs-os-files--render-bin ()
  "Fill the Recycle Bin."
  (let ((items (emacs-os-rpc "fs.bin.list")))
    (emacs-os-ui-insert-header 'trash "Recycle Bin" (format (if (= (length items) 1) "%d item" "%d items") (length items)))
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "Files" 'folder #'emacs-os-files-open)
     (and items
          (emacs-os-ui-pill "Empty" nil
                            (lambda ()
                              (when (yes-or-no-p (format "Delete %d items for good? " (length items)))
                                (emacs-os-rpc "fs.bin.empty")
                                (emacs-os-ui-refresh)))
                            :danger t)))
    (if (null items)
        (emacs-os-ui-insert-empty 'trash "The Recycle Bin is empty" "Deleted files stay here until you empty it.")
      (insert "\n")
      (dolist (item items)
        (let ((id (alist-get 'id item)) (name (alist-get 'original_rel item)))
          (emacs-os-ui-insert-row
           `((,name :flex 3 :icon ,(emacs-os-files--icon-for name (alist-get 'is_dir item)))
             (,(emacs-os-ui-when (alist-get 'deleted_at item)) :width 14 :from 60 :face emacs-os-muted-face))
           :id id :data item
           :controls (list (emacs-os-ui-link "Restore" (lambda ()
                                                         (emacs-os-rpc "fs.bin.restore" `((id . ,id)))
                                                         (emacs-os-ui-refresh)
                                                         (message "Restored %s." name))))))))))

(provide 'emacs-os-files)
;;; emacs-os-files.el ends here
