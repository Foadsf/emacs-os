;;; emacs-os-files.el --- DNR-Style Dual-Pane File Explorer with SVG Icons, Tags, Preview & Bin -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-notifications)

(defvar-local emacs-os-files-cwd "" "Current relative directory inside user enclave.")
(defvar-local emacs-os-files-entries nil "Current listed directory entries.")
(defvar-local emacs-os-files-marked nil "List of marked relative paths.")
(defvar-local emacs-os-files-tag-cache nil "Cached alist of rel_path -> list of tags.")

(defvar emacs-os-files-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'emacs-os-files-activate)
    (define-key map (kbd "SPC") #'emacs-os-files-quicklook)
    (define-key map (kbd "<f3>") #'emacs-os-files-activate)
    (define-key map (kbd "<f4>") #'emacs-os-files-edit-raw)
    (define-key map (kbd "<f5>") #'emacs-os-files-copy)
    (define-key map (kbd "<f6>") #'emacs-os-files-move)
    (define-key map (kbd "<f7>") #'emacs-os-files-mkdir)
    (define-key map (kbd "<f8>") #'emacs-os-files-delete)
    (define-key map (kbd "<f9>") #'emacs-os-files-toggle-inspector)
    (define-key map (kbd "m") #'emacs-os-files-toggle-mark)
    (define-key map (kbd "t") #'emacs-os-files-tag-selected)
    (define-key map (kbd "i") #'emacs-os-files-metadata-selected)
    (define-key map (kbd "M") #'emacs-os-files-send-by-mail)
    (define-key map (kbd "P") #'emacs-os-files-merge-to-pdf)
    (define-key map (kbd "2") #'emacs-os-files-dual-pane)
    (define-key map (kbd "u") #'emacs-os-files-up-dir)
    (define-key map (kbd "<backspace>") #'emacs-os-files-up-dir)
    (define-key map (kbd "DEL") #'emacs-os-files-up-dir)
    (define-key map (kbd "M-<up>") #'emacs-os-files-up-dir)
    (define-key map (kbd "s-<up>") #'emacs-os-files-up-dir)
    (define-key map (kbd "n") #'emacs-os-files-new-file)
    (define-key map (kbd "+") #'emacs-os-files-mkdir)
    (define-key map (kbd "c") #'emacs-os-files-copy)
    (define-key map (kbd "r") #'emacs-os-files-rename)
    (define-key map (kbd "<f2>") #'emacs-os-files-rename)
    (define-key map (kbd "d") #'emacs-os-files-delete)
    (define-key map (kbd "<delete>") #'emacs-os-files-delete)
    (define-key map (kbd "s-<backspace>") #'emacs-os-files-delete)
    (define-key map (kbd "z") #'emacs-os-files-zip)
    (define-key map (kbd "U") #'emacs-os-files-undo)
    (define-key map (kbd "C-z") #'emacs-os-files-undo)
    (define-key map (kbd "s-z") #'emacs-os-files-undo)
    (define-key map (kbd "b") #'emacs-os-files-bin-open)
    (define-key map (kbd "/") #'emacs-os-files-find-interactive)
    (define-key map (kbd "g") #'emacs-os-files-refresh)
    map)
  "Keymap for Emacs OS File Explorer (Windows Explorer + Finder + DNR F-keys).")

(define-derived-mode emacs-os-files-mode special-mode "Files"
  "Modern File Explorer with SVG icons, inline size bars, tags, preview, and dual pane."
  (setq truncate-lines t
        cursor-type nil)
  (emacs-os-ui-setup-buffer)
  (hl-line-mode 1))

(defun emacs-os--enclave-abs-path (rel)
  "Resolve REL to absolute path inside active session workspace."
  (let* ((st (emacs-os-rpc-safe "session.status"))
         (root (alist-get 'workspace_root (alist-get 'active st))))
    (when root (expand-file-name rel root))))

(defun emacs-os-files-open-path (rel)
  "Open enclave relative file REL in an editor buffer."
  (when-let ((abs (emacs-os--enclave-abs-path rel)))
    (find-file abs)))

(defun emacs-os-files--icon-for (name dirp)
  "Return `(icon-symbol color-key fallback)' for filename NAME."
  (if dirp
      (list 'folder 'accent "▸")
    (let ((ext (downcase (or (file-name-extension name) ""))))
      (cond
       ((string= ext "pdf") (list 'pdf 'coral "P"))
       ((member ext '("png" "jpg" "jpeg" "gif" "webp" "bmp" "ico" "tiff" "svg" "qoi"))
        (list 'image 'teal "I"))
       ((member ext '("mp3" "flac" "ogg" "wav" "m4a" "aac" "opus" "aiff"))
        (list 'music 'amber "♪"))
       ((member ext '("xlsx" "xlsb" "xls" "ods" "docx" "pptx" "csv"))
        (list 'office 'success "X"))
       ((member ext '("zip" "tar" "gz" "7z" "xz"))
        (list 'archive 'warning "Z"))
       ((member ext '("rs" "el" "c" "h" "py" "js" "ts" "go" "json" "yaml" "toml" "sh" "ps1"))
        (list 'code 'accent "<"))
       (t (list 'file 'muted "·"))))))

(defun emacs-os-files--human-size (bytes)
  "Format BYTES into a compact human-readable string."
  (cond
   ((>= bytes (* 1024 1024 1024)) (format "%.1f GB" (/ (float bytes) (* 1024 1024 1024))))
   ((>= bytes (* 1024 1024)) (format "%.1f MB" (/ (float bytes) (* 1024 1024))))
   ((>= bytes 1024) (format "%.1f KB" (/ (float bytes) 1024.0)))
   (t (format "%d B" bytes))))

(defvar emacs-os-files--inspector-timer nil "Debounce timer for live File Inspector pane.")
(defvar emacs-os-files--inspector-visible nil "Non-nil when live File Inspector right pane is open.")

(defun emacs-os-files--render-inspector (&optional entry)
  "Render live Quick Look & Metadata Inspector for ENTRY into `*Emacs OS Inspector*'."
  (when-let ((ibuf (get-buffer "*Emacs OS Inspector*")))
    (when (get-buffer-window ibuf)
      (with-current-buffer ibuf
        (let ((inhibit-read-only t))
          (special-mode)
          (setq-local cursor-type nil header-line-format nil truncate-lines nil word-wrap t)
          (emacs-os-ui-setup-buffer 'bg-alt)
          (erase-buffer)
          (if (null entry)
              (insert "\n\n   "
                      (emacs-os-svg-icon-string 'file (emacs-os-color 'muted) 26 "·")
                      "\n\n   "
                      (propertize "File Inspector\n" 'face 'emacs-os-subtitle-face)
                      "   "
                      (propertize "Select any file or folder to inspect metadata, tags, and live preview." 'face 'emacs-os-muted-face)
                      "\n")
            (let* ((rel (alist-get 'rel_path entry))
                   (name (alist-get 'name entry))
                   (dirp (alist-get 'is_dir entry))
                   (sz (or (alist-get 'size entry) 0))
                   (icon-spec (emacs-os-files--icon-for name dirp))
                   (tag-st (emacs-os-rpc-safe "tags.get" `((files . [,rel]))))
                   (file-tags (alist-get 'common tag-st))
                   (ql (unless dirp (emacs-os-rpc-safe "fs.quicklook" `((rel_path . ,rel))))))
              (insert "\n   "
                      (emacs-os-svg-icon-string (nth 0 icon-spec) (emacs-os-color (nth 1 icon-spec)) 24 (nth 2 icon-spec))
                      "  "
                      (propertize name 'face '(:weight semi-bold :height 1.22))
                      "\n   "
                      (propertize (format "%s  ·  %s\n\n"
                                          (if dirp "Folder" (emacs-os-files--human-size sz))
                                          rel)
                                  'face 'emacs-os-muted-face))
              (insert "   ")
              (emacs-os-ui-insert-pill "Open" nil (lambda () (if dirp (emacs-os-files-open rel) (emacs-os-open-enclave-file rel))) t)
              (insert " ")
              (emacs-os-ui-insert-pill "Tag" 'tag (lambda ()
                                                    (let ((raw (read-string (format "Add tags to %s: " name))))
                                                      (dolist (tg (mapcar #'string-trim (split-string raw "," t)))
                                                        (emacs-os-rpc-safe "tags.add" `((files . [,rel]) (tag . ,tg))))
                                                      (emacs-os-files-refresh))))
              (insert " ")
              (emacs-os-ui-insert-pill "Mail" 'mail (lambda () (emacs-os-mail-compose-interactive nil (format "File: %s" name) "")))
              (insert "\n\n")
              (when file-tags
                (insert "   " (propertize "Tags: " 'face 'emacs-os-muted-face))
                (dolist (tg file-tags)
                  (insert (propertize (format " #%s " tg) 'face 'emacs-os-tag-chip-face) " "))
                (insert "\n\n"))
              (insert "   " (propertize (make-string 40 ?─) 'face 'emacs-os-card-border-face) "\n\n")
              (when ql
                (let ((lines (append (alist-get 'preview_lines ql) nil))
                      (kind (alist-get 'kind ql)))
                  (insert "   " (propertize (format "Preview (%s)\n\n" (or kind "file")) 'face 'emacs-os-subtitle-face))
                  (if (null lines)
                      (insert "   " (propertize "(Binary or empty file)" 'face 'emacs-os-muted-face) "\n")
                    (dolist (ln (seq-take lines 22))
                      (insert "   " (propertize ln 'face 'fixed-pitch) "\n")))))))
          (goto-char (point-min)))))))

(defun emacs-os-files--schedule-inspector ()
  "Live-update the right Inspector pane when moving cursor in `*Emacs OS Files*'."
  (when (and emacs-os-files--inspector-visible
             (derived-mode-p 'emacs-os-files-mode))
    (let ((entry (get-text-property (point) 'emacs-os-entry)))
      (when emacs-os-files--inspector-timer
        (cancel-timer emacs-os-files--inspector-timer))
      (setq emacs-os-files--inspector-timer
            (run-with-idle-timer 0.08 nil
                                 (lambda ()
                                   (setq emacs-os-files--inspector-timer nil)
                                   (emacs-os-files--render-inspector entry)))))))

(defun emacs-os-files-toggle-inspector ()
  "Toggle the right-hand Live File Inspector & Preview pane (F9)."
  (interactive)
  (let ((ibuf (get-buffer-create "*Emacs OS Inspector*")))
    (if-let ((iwin (get-buffer-window ibuf)))
        (progn
          (delete-window iwin)
          (setq emacs-os-files--inspector-visible nil))
      (setq emacs-os-files--inspector-visible t)
      (emacs-os-ui-split-master-detail (current-buffer) ibuf 0.62)
      (emacs-os-files--render-inspector (or (get-text-property (point) 'emacs-os-entry)
                                            (car emacs-os-files-entries))))))

(defun emacs-os-files-open (&optional rel-dir buf-name)
  "Open the responsive File Explorer at REL-DIR (auto-opens Live Inspector on wide >= 1340px)."
  (interactive)
  (let* ((is-primary (or (null buf-name) (equal buf-name "*Emacs OS Files*")))
         (buf (get-buffer-create (or buf-name "*Emacs OS Files*")))
         (wide-p (and is-primary (>= (emacs-os-ui-workspace-px) 1340))))
    (when is-primary
      (if wide-p
          (let ((ibuf (get-buffer-create "*Emacs OS Inspector*")))
            (setq emacs-os-files--inspector-visible t)
            (emacs-os-ui-split-master-detail buf ibuf 0.62))
        (setq emacs-os-files--inspector-visible nil)
        (emacs-os-ui-clear-workspace)
        (switch-to-buffer buf)))
    (unless is-primary (switch-to-buffer buf))
    (with-current-buffer buf
      (unless (derived-mode-p 'emacs-os-files-mode)
        (emacs-os-files-mode))
      (add-hook 'post-command-hook #'emacs-os-files--schedule-inspector nil t)
      (setq emacs-os-files-cwd (or rel-dir "")
            emacs-os-files-marked nil))
    (emacs-os-files-refresh)
    (when wide-p
      (emacs-os-files--render-inspector (car (buffer-local-value 'emacs-os-files-entries buf))))
    (when is-primary
      (emacs-os-ui-register-responsive "*Emacs OS Files*"
                                       (lambda ()
                                         (when (get-buffer "*Emacs OS Files*")
                                           (emacs-os-files-open (buffer-local-value 'emacs-os-files-cwd (get-buffer "*Emacs OS Files*")))))))
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))

(defun emacs-os-files-dual-pane ()
  "Open a DNR-style side-by-side dual-pane File Explorer."
  (interactive)
  (let ((cur-dir emacs-os-files-cwd))
    (split-window-right)
    (other-window 1)
    (emacs-os-files-open cur-dir "*Emacs OS Files (Right)*")
    (other-window -1)))

(defun emacs-os-files-refresh ()
  "Reload directory listing from daemon with SVG icons, size bars, and inline tag chips."
  (interactive)
  (let* ((res (emacs-os-rpc-safe "fs.list" `((rel_dir . ,emacs-os-files-cwd))))
         (entries (alist-get 'entries res))
         (max-sz (max 1 (cl-reduce #'max (mapcar (lambda (e) (or (alist-get 'size e) 0)) entries)
                                   :initial-value 1)))
         (crumbs (if (string-empty-p emacs-os-files-cwd)
                     "/"
                   (concat "/  ›  " (mapconcat #'identity (split-string emacs-os-files-cwd "/" t) "  ›  "))))
         (inhibit-read-only t))
    (setq emacs-os-files-entries entries)
    (setq-local header-line-format nil)
    (erase-buffer)
    (insert "\n  "
            (emacs-os-svg-icon-string 'folder (emacs-os-color 'amber) 20 "▸")
            "  "
            (propertize "Files" 'face 'emacs-os-title-face)
            "   "
            (propertize crumbs 'face 'emacs-os-amber-face)
            "   "
            (propertize (format "(%d items%s)"
                                (length entries)
                                (if emacs-os-files-marked
                                    (format ", %d marked" (length emacs-os-files-marked))
                                  ""))
                        'face 'emacs-os-muted-face)
            "\n\n  ")
    ;; Top clean action pills
    (emacs-os-ui-insert-pill "Up" nil #'emacs-os-files-up-dir)
    (insert " ")
    (emacs-os-ui-insert-pill "Dual Pane" nil #'emacs-os-files-dual-pane nil "2")
    (insert " ")
    (emacs-os-ui-insert-pill "Find" 'search #'emacs-os-files-find-interactive nil "/")
    (insert " ")
    (emacs-os-ui-insert-pill "Tag" 'tag #'emacs-os-files-tag-selected nil "t")
    (insert " ")
    (emacs-os-ui-insert-pill "Metadata" nil #'emacs-os-files-metadata-selected nil "i")
    (insert " ")
    (emacs-os-ui-insert-pill "Send Mail" 'mail #'emacs-os-files-send-by-mail nil "M")
    (insert " ")
    (emacs-os-ui-insert-pill "Recycle Bin" nil #'emacs-os-files-bin-open nil "b")
    (insert "\n\n")

    (insert "  "
            (propertize "   Name" 'face 'emacs-os-muted-face)
            (propertize " " 'display '(space :align-to 38))
            (propertize "Size" 'face 'emacs-os-muted-face)
            (propertize " " 'display '(space :align-to 50))
            (propertize "Scale" 'face 'emacs-os-muted-face)
            (propertize " " 'display '(space :align-to 62))
            (propertize "Tags / Status\n" 'face 'emacs-os-muted-face))
    (insert "  " (propertize (make-string 82 ?─) 'face 'emacs-os-card-border-face) "\n")

    (when (not (string-empty-p emacs-os-files-cwd))
      (let ((start (point)))
        (insert "  " (propertize "   ↑  Parent folder\n" 'face 'emacs-os-muted-face))
        (put-text-property start (point) 'emacs-os-parent t)))

    (if (null entries)
        (insert "\n  " (propertize "(Empty folder - press n for New File or + for New Folder)\n" 'face 'emacs-os-muted-face))
      (dolist (e entries)
        (let* ((rel (alist-get 'rel_path e))
               (name (alist-get 'name e))
               (dirp (alist-get 'is_dir e))
               (size (or (alist-get 'size e) 0))
               (marked (member rel emacs-os-files-marked))
               (icon-spec (emacs-os-files--icon-for name dirp))
               (tag-st (emacs-os-rpc-safe "tags.get" `((files . [,rel]))))
               (file-tags (alist-get 'common tag-st))
               (start (point)))
          (insert "  "
                  (if marked
                      (emacs-os-svg-icon-string 'check (emacs-os-color 'coral) 14 "✓")
                    " ")
                  " "
                  (emacs-os-svg-icon-string (nth 0 icon-spec) (emacs-os-color (nth 1 icon-spec)) 16 (nth 2 icon-spec))
                  "  "
                  (propertize (truncate-string-to-width name 30 nil nil "…")
                              'face (cond (marked 'emacs-os-warning-face)
                                          (dirp '(:weight semi-bold))
                                          (t 'default)))
                  (propertize " " 'display '(space :align-to 38))
                  (propertize (if dirp "-" (emacs-os-files--human-size size))
                              'face 'emacs-os-muted-face)
                  (propertize " " 'display '(space :align-to 50))
                  (if dirp " " (emacs-os-ui-size-bar-string (/ (float (max 1 size)) (float max-sz)) 64))
                  (propertize " " 'display '(space :align-to 62)))
          (if file-tags
              (dolist (tg (seq-take file-tags 3))
                (insert (propertize (format " #%s " tg) 'face 'emacs-os-tag-chip-face) " "))
            (insert (propertize (or (alist-get 'sync_state e) "local") 'face 'emacs-os-muted-face)))
          (insert "\n")
          (put-text-property start (point) 'emacs-os-entry e))))

    (insert "\n")
    ;; DNR-style bottom F-key bar
    (emacs-os-ui-insert-keycap-bar
     `(("F2" "Rename" ,#'emacs-os-files-rename)
       ("F3" "Open" ,#'emacs-os-files-activate)
       ("F4" "Edit" ,#'emacs-os-files-edit-raw)
       ("F5" "Copy" ,#'emacs-os-files-copy)
       ("F6" "Move" ,#'emacs-os-files-move)
       ("F7" "Folder" ,#'emacs-os-files-mkdir)
       ("F8" "Delete" ,#'emacs-os-files-delete)
       ("F9" "Preview" ,#'emacs-os-files-quicklook)))
    (goto-char (point-min))
    (forward-line 7)))

(defun emacs-os-files--entry-at-point ()
  (get-text-property (line-beginning-position) 'emacs-os-entry))

(defun emacs-os-files--targets ()
  (or emacs-os-files-marked
      (when-let ((e (emacs-os-files--entry-at-point)))
        (list (alist-get 'rel_path e)))))

(defun emacs-os-files-activate ()
  "Open directory or file at point in the matching built-in studio (PDF/Office/Pictures/Music/Editor)."
  (interactive)
  (cond
   ((get-text-property (line-beginning-position) 'emacs-os-parent)
    (emacs-os-files-up-dir))
   ((emacs-os-files--entry-at-point)
    (let ((e (emacs-os-files--entry-at-point)))
      (if (alist-get 'is_dir e)
          (progn
            (setq emacs-os-files-cwd (alist-get 'rel_path e))
            (emacs-os-files-refresh))
        (if (fboundp 'emacs-os-open-enclave-file)
            (emacs-os-open-enclave-file (alist-get 'rel_path e))
          (emacs-os-files-open-path (alist-get 'rel_path e))))))))

(defun emacs-os-files-edit-raw ()
  "Open file at point directly in the code/text editor (F4)."
  (interactive)
  (when-let ((e (emacs-os-files--entry-at-point)))
    (unless (alist-get 'is_dir e)
      (emacs-os-files-open-path (alist-get 'rel_path e)))))

(defun emacs-os-files-up-dir ()
  "Navigate to parent folder."
  (interactive)
  (let ((parent (file-name-directory (directory-file-name emacs-os-files-cwd))))
    (setq emacs-os-files-cwd (if (or (null parent) (string= parent "./")) "" (directory-file-name parent)))
    (emacs-os-files-refresh)))

(defun emacs-os-files-toggle-mark ()
  "Mark or unmark item at point for multi-file operations."
  (interactive)
  (when-let ((e (emacs-os-files--entry-at-point)))
    (let ((rel (alist-get 'rel_path e)))
      (if (member rel emacs-os-files-marked)
          (setq emacs-os-files-marked (delete rel emacs-os-files-marked))
        (push rel emacs-os-files-marked))
      (let ((ln (line-number-at-pos)))
        (emacs-os-files-refresh)
        (goto-char (point-min))
        (forward-line (min ln (count-lines (point-min) (point-max))))))))

(defun emacs-os-files-tag-selected ()
  "Tag marked/selected file(s) and refresh inline tag chips."
  (interactive)
  (when-let ((targets (emacs-os-files--targets)))
    (emacs-os-tags-tag-file-interactive targets)
    (emacs-os-files-refresh)))

(defun emacs-os-files-metadata-selected ()
  "Open Metadata Inspector & Editor for file at point."
  (interactive)
  (when-let ((e (emacs-os-files--entry-at-point)))
    (emacs-os-metadata-open (alist-get 'rel_path e))))

(defun emacs-os-files-send-by-mail ()
  "Stage a Mail draft with the marked/selected workspace file(s) attached (DNR Send files by mail)."
  (interactive)
  (when-let ((targets (emacs-os-files--targets)))
    (let* ((to (read-string "Send files to (comma-separated emails): "))
           (subj (read-string "Subject: " (format "Files: %s" (string-join (mapcar #'file-name-nondirectory targets) ", "))))
           (body (read-string "Message: " "Please find the attached file(s).")))
      (emacs-os-rpc "mail.draft.create"
                    `((to . ,(vconcat (mapcar #'string-trim (split-string to "," t))))
                      (subject . ,subj)
                      (body . ,body)
                      (attach_files . ,(vconcat targets))))
      (emacs-os-notify "Mail" "Draft staged with attachments"
                       (format "%d file(s) attached (review before sending)." (length targets)) 'success)
      (when (fboundp 'emacs-os-mail-open) (emacs-os-mail-open "Drafts")))))

(defun emacs-os-files-merge-to-pdf ()
  "Merge marked PDF/image files into one PDF."
  (interactive)
  (when-let ((targets (emacs-os-files--targets)))
    (let* ((dst (read-string "Output merged PDF path: "
                             (if (string-empty-p emacs-os-files-cwd) "merged.pdf" (concat emacs-os-files-cwd "/merged.pdf"))))
           (res (emacs-os-rpc "pdf.merge" `((sources . ,(vconcat targets)) (dest_rel . ,dst)))))
      (emacs-os-notify "PDF Studio" "Merged PDF Created"
                       (format "%s (%s pages)" dst (alist-get 'pages res)) 'success)
      (emacs-os-files-refresh))))

(defun emacs-os-files-find-interactive (query)
  "Fast DNR/`fd`-style file search (supports size:+2M, newer:7d, ext:pdf, type:folder, -exclude*)."
  (interactive "sFind files (e.g. '*.pdf size:+10K -draft*'): ")
  (let ((hits (emacs-os-rpc-safe "fs.find" `((query . ,query) (limit . 80)))))
    (if (null hits)
        (message "No matching files for '%s'." query)
      (let* ((choices (mapcar (lambda (h)
                                (cons (format "%s  (%s)"
                                              (alist-get 'rel_path h)
                                              (if (alist-get 'is_dir h) "folder"
                                                (emacs-os-files--human-size (or (alist-get 'size h) 0))))
                                      (alist-get 'rel_path h)))
                              hits))
             (pick (completing-read (format "Found (%d): " (length hits)) (mapcar #'car choices) nil t)))
        (when-let ((rel (cdr (assoc pick choices))))
          (emacs-os-open-enclave-file rel))))))

(defun emacs-os-files-quicklook ()
  "Show rich Quick Look preview panel (including tags & metadata) for item at point."
  (interactive)
  (when-let* ((e (emacs-os-files--entry-at-point))
              (rel (alist-get 'rel_path e))
              (ql (emacs-os-rpc-safe "fs.quicklook" `((rel_path . ,rel))))
              (tg (emacs-os-rpc-safe "tags.get" `((files . [,rel])))))
    (let ((buf (get-buffer-create "*Emacs OS Quick Look*")))
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (special-mode)
          (emacs-os-ui-setup-buffer)
          (setq-local header-line-format nil)
          (erase-buffer)
          (insert "\n  " (propertize (format "Quick Look: %s\n" rel) 'face 'emacs-os-title-face))
          (insert "  " (propertize (format "Type: %s  ·  Size: %s\n"
                                           (alist-get 'kind ql)
                                           (emacs-os-files--human-size (or (alist-get 'size ql) 0)))
                                   'face 'emacs-os-muted-face))
          (when-let ((tags (alist-get 'common tg)))
            (insert "  Tags: ")
            (dolist (t1 tags) (insert (propertize (format " #%s " t1) 'face 'emacs-os-tag-chip-face) " "))
            (insert "\n"))
          (insert "\n  " (propertize (make-string 46 ?─) 'face 'emacs-os-card-border-face) "\n")
          (dolist (ln (alist-get 'preview_lines ql))
            (insert "  " (propertize ln 'face 'fixed-pitch) "\n"))
          (goto-char (point-min))))
      (display-buffer-in-side-window buf '((side . right) (window-width . 52))))))

(defun emacs-os-files-mkdir (name)
  "Create a new folder inside current directory."
  (interactive "sNew folder name: ")
  (let ((rel (if (string-empty-p emacs-os-files-cwd) name (concat emacs-os-files-cwd "/" name))))
    (emacs-os-rpc "fs.mkdir" `((rel_path . ,rel)))
    (emacs-os-files-refresh)))

(defun emacs-os-files-new-file (name)
  "Create and open a new file in the current directory."
  (interactive "sNew file name: ")
  (let ((rel (if (string-empty-p emacs-os-files-cwd) name (concat emacs-os-files-cwd "/" name))))
    (emacs-os-files-open-path rel)))

(defun emacs-os-files-copy ()
  "Duplicate or copy marked/selected file."
  (interactive)
  (let ((targets (emacs-os-files--targets))
        (dest (read-string "Copy to folder (empty = current): " emacs-os-files-cwd)))
    (dolist (src targets)
      (emacs-os-rpc "fs.copy" `((src . ,src) (dest_dir . ,dest))))
    (emacs-os-notify "Files" "Copy complete" (format "Copied %d item(s)." (length targets)) 'success)
    (emacs-os-files-refresh)))

(defun emacs-os-files-move ()
  "Move marked/selected file(s) to another folder (tags follow automatically)."
  (interactive)
  (let ((targets (emacs-os-files--targets))
        (dest (read-string "Move to folder: " emacs-os-files-cwd)))
    (dolist (src targets)
      (emacs-os-rpc "fs.move" `((src . ,src) (dest_dir . ,dest))))
    (setq emacs-os-files-marked nil)
    (emacs-os-notify "Files" "Move complete" (format "Moved %d item(s) with tags preserved." (length targets)) 'success)
    (emacs-os-files-refresh)))

(defun emacs-os-files-rename ()
  "Rename item at point (tags follow automatically)."
  (interactive)
  (when-let* ((e (emacs-os-files--entry-at-point))
              (rel (alist-get 'rel_path e))
              (new-name (read-string "New name: " (alist-get 'name e))))
    (emacs-os-rpc "fs.rename" `((rel_path . ,rel) (new_name . ,new-name)))
    (emacs-os-files-refresh)))

(defun emacs-os-files-delete ()
  "Move marked/selected item(s) to the Recycle Bin."
  (interactive)
  (let ((targets (emacs-os-files--targets)))
    (when (and targets (yes-or-no-p (format "Move %d item(s) to Recycle Bin? " (length targets))))
      (dolist (rel targets)
        (emacs-os-rpc "fs.delete_to_bin" `((rel_path . ,rel))))
      (setq emacs-os-files-marked nil)
      (emacs-os-notify "Files" "Moved to Recycle Bin" (format "%d item(s) safely binned." (length targets)) 'info)
      (emacs-os-files-refresh))))

(defun emacs-os-files-zip ()
  "Compress marked/selected items into a ZIP archive."
  (interactive)
  (let ((targets (emacs-os-files--targets))
        (zip-name (read-string "Archive filename: " "bundle.zip")))
    (when targets
      (let ((dest (if (string-empty-p emacs-os-files-cwd) zip-name (concat emacs-os-files-cwd "/" zip-name))))
        (emacs-os-rpc "archive.zip" `((sources . ,(vconcat targets)) (dest_zip . ,dest)))
        (emacs-os-notify "Archive" "ZIP Created" dest 'success)
        (emacs-os-files-refresh)))))

(defun emacs-os-files-undo ()
  "Undo the last file operation (up to 30 operations)."
  (interactive)
  (let ((rec (emacs-os-rpc "fs.undo")))
    (emacs-os-notify "Files" "Undo applied" (format "Reverted %s" (alist-get 'kind rec)) 'info)
    (emacs-os-files-refresh)))

(defun emacs-os-files-bin-open ()
  "Open the workspace Recycle Bin."
  (interactive)
  (let ((items (emacs-os-rpc-safe "fs.bin.list"))
        (buf (get-buffer-create "*Emacs OS Recycle Bin*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (emacs-os-ui-setup-buffer)
        (erase-buffer)
        (insert "\n  " (propertize "Recycle Bin\n\n  " 'face 'emacs-os-title-face))
        (emacs-os-ui-insert-pill "Empty Recycle Bin" nil
                                 (lambda ()
                                   (when (yes-or-no-p "Permanently empty Recycle Bin? ")
                                     (emacs-os-rpc "fs.bin.empty")
                                     (emacs-os-files-bin-open))))
        (insert "\n\n")
        (if (null items)
            (insert "  " (propertize "Recycle Bin is empty.\n" 'face 'emacs-os-muted-face))
          (dolist (it items)
            (let ((bid (alist-get 'id it))
                  (orig (alist-get 'original_rel it)))
              (insert (format "  • %-40s  " orig))
              (emacs-os-ui-insert-pill "Restore" nil
                                       (lambda ()
                                         (emacs-os-rpc "fs.bin.restore" `((id . ,bid)))
                                         (emacs-os-files-bin-open)))
              (insert "\n"))))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(provide 'emacs-os-files)
;;; emacs-os-files.el ends here
