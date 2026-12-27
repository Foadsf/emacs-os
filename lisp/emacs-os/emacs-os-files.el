;;; emacs-os-files.el --- Visual File Explorer, Quick Look, Undo, Recycle Bin -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'emacs-os-theme)
(require 'emacs-os-client)
(require 'emacs-os-notifications)

(defvar-local emacs-os-files-cwd "" "Current relative directory inside user enclave.")
(defvar-local emacs-os-files-entries nil "Current listed directory entries.")
(defvar-local emacs-os-files-marked nil "List of marked relative paths.")

(defvar emacs-os-files-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'emacs-os-files-activate)
    (define-key map (kbd "SPC") #'emacs-os-files-quicklook)
    (define-key map (kbd "m") #'emacs-os-files-toggle-mark)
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
    (define-key map (kbd "/") #'emacs-os-search-files)
    (define-key map (kbd "g") #'emacs-os-files-refresh)
    (define-key map (kbd "<f5>") #'emacs-os-files-refresh)
    map)
  "Keymap for Emacs OS File Explorer (Windows Explorer + macOS Finder shortcuts).")

(define-derived-mode emacs-os-files-mode special-mode "Emacs-OS-Files"
  "Visual File Explorer backed by the enclave daemon."
  (setq truncate-lines t)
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

(defun emacs-os-files-open (&optional rel-dir)
  "Open the visual File Explorer at REL-DIR."
  (interactive)
  (let ((buf (get-buffer-create "*Emacs OS Files*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'emacs-os-files-mode)
        (emacs-os-files-mode))
      (setq emacs-os-files-cwd (or rel-dir "")
            emacs-os-files-marked nil))
    (switch-to-buffer buf)
    (emacs-os-files-refresh)))

(defun emacs-os-files-refresh ()
  "Reload directory listing from daemon."
  (interactive)
  (let* ((res (emacs-os-rpc-safe "fs.list" `((rel_dir . ,emacs-os-files-cwd))))
         (entries (alist-get 'entries res))
         (inhibit-read-only t))
    (setq emacs-os-files-entries entries)
    (setq-local header-line-format
                (propertize
                 (format "  Files  /%s    ·    Enter Open  ·  Space Quick Look  ·  F2 Rename  ·  Del Bin  ·  Backspace Up"
                         emacs-os-files-cwd)
                 'face 'emacs-os-bar-face))
    (erase-buffer)
    (insert (propertize (format "  Enclave Path: /%s (%d items)\n\n"
                                emacs-os-files-cwd (length entries))
                        'face 'emacs-os-subtitle-face))
    (if (null entries)
        (insert (propertize "  (Empty folder)\n" 'face 'emacs-os-muted-face))
      (dolist (e entries)
        (let* ((rel (alist-get 'rel_path e))
               (name (alist-get 'name e))
               (dirp (alist-get 'is_dir e))
               (size (or (alist-get 'size e) 0))
               (marked (member rel emacs-os-files-marked))
               (start (point)))
          (insert (propertize (if marked " [*] " " [ ] ")
                              'face (if marked 'emacs-os-success-face 'emacs-os-muted-face)))
          (insert (propertize (if dirp "[DIR]  " "[FILE] ")
                              'face (if dirp 'emacs-os-accent-face 'emacs-os-muted-face)))
          (insert (propertize (format "%-36s" name)
                              'face (if dirp 'emacs-os-accent-face 'default)))
          (insert (propertize (format "%10s   %s\n"
                                      (if dirp "-" (format "%d B" size))
                                      (or (alist-get 'sync_state e) "local"))
                              'face 'emacs-os-muted-face))
          (put-text-property start (point) 'emacs-os-entry e))))
    (goto-char (point-min))
    (forward-line 2)))

(defun emacs-os-files--entry-at-point ()
  (get-text-property (line-beginning-position) 'emacs-os-entry))

(defun emacs-os-files-activate ()
  "Open directory or file at point."
  (interactive)
  (when-let ((e (emacs-os-files--entry-at-point)))
    (if (alist-get 'is_dir e)
        (progn
          (setq emacs-os-files-cwd (alist-get 'rel_path e))
          (emacs-os-files-refresh))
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

(defun emacs-os-files-quicklook ()
  "Show Quick Look preview panel for item at point."
  (interactive)
  (when-let* ((e (emacs-os-files--entry-at-point))
              (rel (alist-get 'rel_path e))
              (ql (emacs-os-rpc-safe "fs.quicklook" `((rel_path . ,rel)))))
    (let ((buf (get-buffer-create "*Emacs OS Quick Look*")))
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (special-mode)
          (erase-buffer)
          (insert (propertize (format " Quick Look: %s\n" rel) 'face 'emacs-os-title-face))
          (insert (propertize (format " Type: %s   Size: %s bytes\n"
                                      (alist-get 'kind ql) (alist-get 'size ql))
                              'face 'emacs-os-muted-face))
          (when-let ((words (alist-get 'top_words ql)))
            (insert (propertize " Key terms: " 'face 'emacs-os-subtitle-face))
            (insert (mapconcat (lambda (pair) (format "%s(%s)" (car pair) (cadr pair))) words ", ") "\n"))
          (insert (propertize "\n ──────────────────────────────────────────\n" 'face 'emacs-os-muted-face))
          (dolist (ln (alist-get 'preview_lines ql))
            (insert " " ln "\n"))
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
  (let ((targets (or emacs-os-files-marked
                     (when-let ((e (emacs-os-files--entry-at-point)))
                       (list (alist-get 'rel_path e)))))
        (dest (read-string "Destination folder (empty = current): " emacs-os-files-cwd)))
    (dolist (src targets)
      (emacs-os-rpc "fs.copy" `((src . ,src) (dest_dir . ,dest))))
    (emacs-os-notify "Files" "Copy complete" (format "Copied %d item(s)." (length targets)) 'success)
    (emacs-os-files-refresh)))

(defun emacs-os-files-rename ()
  "Rename item at point."
  (interactive)
  (when-let* ((e (emacs-os-files--entry-at-point))
              (rel (alist-get 'rel_path e))
              (new-name (read-string "New name: " (alist-get 'name e))))
    (emacs-os-rpc "fs.rename" `((rel_path . ,rel) (new_name . ,new-name)))
    (emacs-os-files-refresh)))

(defun emacs-os-files-delete ()
  "Move marked/selected item(s) to the Recycle Bin."
  (interactive)
  (let ((targets (or emacs-os-files-marked
                     (when-let ((e (emacs-os-files--entry-at-point)))
                       (list (alist-get 'rel_path e))))))
    (when (and targets (yes-or-no-p (format "Move %d item(s) to Recycle Bin? " (length targets))))
      (dolist (rel targets)
        (emacs-os-rpc "fs.delete_to_bin" `((rel_path . ,rel))))
      (setq emacs-os-files-marked nil)
      (emacs-os-notify "Files" "Moved to Recycle Bin" (format "%d item(s) safely binned." (length targets)) 'info)
      (emacs-os-files-refresh))))

(defun emacs-os-files-zip ()
  "Compress marked/selected items into a ZIP archive."
  (interactive)
  (let ((targets (or emacs-os-files-marked
                     (when-let ((e (emacs-os-files--entry-at-point)))
                       (list (alist-get 'rel_path e)))))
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
        (erase-buffer)
        (insert (propertize " Recycle Bin\n\n" 'face 'emacs-os-title-face))
        (insert-text-button " [Empty Recycle Bin] " 'face 'emacs-os-danger-face
                            'action (lambda (_)
                                      (when (yes-or-no-p "Permanently empty Recycle Bin? ")
                                        (emacs-os-rpc "fs.bin.empty")
                                        (emacs-os-files-bin-open))))
        (insert "\n\n")
        (if (null items)
            (insert (propertize " Recycle Bin is empty.\n" 'face 'emacs-os-muted-face))
          (dolist (it items)
            (let ((bid (alist-get 'id it))
                  (orig (alist-get 'original_rel it)))
              (insert (format "  • %-40s  " orig))
              (insert-text-button "[Restore]" 'face 'emacs-os-button-face
                                  'action (lambda (_)
                                            (emacs-os-rpc "fs.bin.restore" `((id . ,bid)))
                                            (emacs-os-files-bin-open)))
              (insert "\n"))))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(provide 'emacs-os-files)
;;; emacs-os-files.el ends here
