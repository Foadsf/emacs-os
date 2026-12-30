;;; emacs-os-mail.el --- Mail -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The list of messages with a reading pane next to it, or, where there is
;; no room, a reading view of its own.  New messages are written in a normal
;; editor buffer.  Nothing is sent before the user has confirmed recipients
;; and account.

;;; Code:

(require 'cl-lib)
(require 'password-cache)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-notifications)
(require 'emacs-os-files)

(declare-function emacs-os-accounts-open "emacs-os-accounts")
(declare-function emacs-os-cloud-sync-all "emacs-os-accounts")
(declare-function emacs-os-dashboard-refresh "emacs-os-dashboard")

(defconst emacs-os-mail-buffer "*Emacs OS Mail*")
(defconst emacs-os-mail-message-buffer "*Emacs OS Mail Message*")

(defvar emacs-os-mail--folder "Inbox" "Folder shown.")
(defvar emacs-os-mail--query "" "Search shown, or empty.")
(defvar emacs-os-mail--selected nil "Id of the message in the reading pane.")
(defvar emacs-os-mail--messages nil "Messages in the list.")

(defvar emacs-os-mail-mode-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,key . ,command)
                   '(("n" . emacs-os-mail-compose-interactive) ("c" . emacs-os-mail-compose-interactive)
                     ("/" . emacs-os-mail-search-interactive) ("s" . emacs-os-mail-sync-interactive)
                     ("r" . emacs-os-mail-reply) ("<f4>" . emacs-os-mail-reply)
                     ("a" . emacs-os-mail-reply-all) ("f" . emacs-os-mail-forward)
                     ("e" . emacs-os-mail-archive) ("d" . emacs-os-mail-delete)
                     ("<delete>" . emacs-os-mail-delete) ("<deletechar>" . emacs-os-mail-delete)
                     ("*" . emacs-os-mail-toggle-star) ("u" . emacs-os-mail-mark-unread)))
      (define-key map (kbd key) command))
    map)
  "Keys of the list of messages and of the reading view.")

(defun emacs-os-mail--sender (address)
  "Return the name in ADDRESS, or the address itself."
  (let ((address (or address "")))
    (if (string-match "\\`\\s-*\"?\\([^\"<]+?\\)\"?\\s-*<" address)
        (match-string 1 address)
      (string-trim address "[<\s]+" "[>\s]+"))))

(defun emacs-os-mail--message (&optional id)
  "Return the message with ID (default: the selected one)."
  (let ((id (or id emacs-os-mail--selected)))
    (seq-find (lambda (m) (equal (alist-get 'id m) id)) emacs-os-mail--messages)))

(defun emacs-os-mail--current ()
  "Return the message commands act on, or tell the user to select one."
  (or (and (equal (buffer-name) emacs-os-mail-buffer)
           (let ((item (emacs-os-ui-item))) (and (consp item) item)))
      (emacs-os-mail--message)
      (user-error "Select a message first")))

(defun emacs-os-mail-open (&optional folder)
  "Show the messages in FOLDER."
  (interactive)
  (when (stringp folder)
    (setq emacs-os-mail--folder folder emacs-os-mail--query ""))
  (emacs-os-ui-show emacs-os-mail-buffer #'emacs-os-mail-render
                    :keymap emacs-os-mail-mode-map
                    :companion (list emacs-os-mail-message-buffer #'emacs-os-mail--render-message
                                    :min 48 :max 120 :pane 54 :share 0.42 :below 32 :below-share 0.45))
  (emacs-os-ui-first-item))

(defun emacs-os-mail--refresh ()
  "Fill the visible mail views again."
  (dolist (name (list emacs-os-mail-buffer emacs-os-mail-message-buffer))
    (when (get-buffer-window name) (emacs-os-ui-render name))))

(defun emacs-os-mail-render ()
  "Fill the list of messages."
  (let* ((search (not (string-empty-p emacs-os-mail--query)))
         (messages (emacs-os-rpc "mail.list" `((folder . ,(if search "All" emacs-os-mail--folder))
                                               (query . ,emacs-os-mail--query))))
         (unread (seq-count (lambda (m) (alist-get 'unread m)) messages))
         (two-lines (< (emacs-os-ui-window-width) 76)))
    (setq emacs-os-mail--messages messages)
    (emacs-os-ui-insert-header
     'mail "Mail" (format "%s, %d %s%s" (if search (format "Search for “%s”" emacs-os-mail--query) emacs-os-mail--folder)
                          (length messages) (if (= (length messages) 1) "message" "messages")
                          (if (> unread 0) (format ", %d unread" unread) "")))
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "New" 'mail #'emacs-os-mail-compose-interactive :primary t :key "n")
     (emacs-os-ui-pill "Search" 'search #'emacs-os-mail-search-interactive :key "/")
     (emacs-os-ui-pill "Get mail" nil #'emacs-os-mail-sync-interactive :key "s"))
    (insert "\n")
    (emacs-os-ui-insert-pills
     (mapcar (lambda (folder)
               (emacs-os-ui-pill folder nil (lambda () (emacs-os-mail-open folder))
                                 :primary (and (not search) (equal folder emacs-os-mail--folder))))
             '("Inbox" "Starred" "Drafts" "Sent" "Archive" "Trash"))
     (and search (emacs-os-ui-pill "End search" nil (lambda () (emacs-os-mail-open "Inbox")))))
    (insert "\n")
    (if (null messages)
        (cond
         (search (emacs-os-ui-insert-empty 'search "Nothing found" "Try fewer words, or from:name, subject:word, is:unread, date:7d."))
         ((equal emacs-os-mail--folder "Inbox")
          (emacs-os-ui-insert-empty 'mail "No messages in the Inbox"
                                    "Add a mail account, or get mail from the accounts you have."
                                    (emacs-os-ui-pill "Accounts" 'user #'emacs-os-accounts-open)))
         (t (emacs-os-ui-insert-empty 'mail (format "No messages in %s" emacs-os-mail--folder) "")))
      (dolist (m messages)
        (emacs-os-mail--insert-message m two-lines)))))

(defun emacs-os-mail--insert-message (m two-lines)
  "Insert the row of message M, or two rows if TWO-LINES."
  (let* ((id (alist-get 'id m))
         (unread (alist-get 'unread m))
         (outgoing (member (alist-get 'folder m) '("Drafts" "Sent")))
         (who (if outgoing
                  (concat "To: " (if (alist-get 'to m) (mapconcat #'emacs-os-mail--sender (alist-get 'to m) ", ") "nobody yet"))
                (emacs-os-mail--sender (alist-get 'from m))))
         (subject (let ((s (alist-get 'subject m))) (if (member s '(nil "")) "(no subject)" s)))
         (marks (concat (if (alist-get 'starred m) "★ " "") (if (alist-get 'attachments m) "+ " "")))
         (selected (and (emacs-os-ui-companion-p) (equal id emacs-os-mail--selected)))
         (open (lambda () (emacs-os-mail-show id)))
         (bold (and unread '(:weight bold))))
    (if two-lines
        (progn
          (emacs-os-ui-insert-row
           `((,(if unread "●" "") :width 1 :face emacs-os-accent-face)
             (,who :flex 1 :face ,bold)
             (,(emacs-os-ui-when (alist-get 'received_at m)) :width 11 :align right :face emacs-os-muted-face))
           :action open :id id :data m :selected selected)
          (emacs-os-ui-insert-row
           `(("" :width 1) (,(concat marks subject) :flex 1 :face ,(if unread nil 'emacs-os-muted-face)))
           :action open :selected selected :continued t))
      (emacs-os-ui-insert-row
       `((,(if unread "●" "") :width 1 :face emacs-os-accent-face)
         (,who :width 24 :face ,bold)
         (,(concat marks subject) :flex 1 :face ,bold)
         (,(emacs-os-ui-when (alist-get 'received_at m)) :width 11 :align right :face emacs-os-muted-face))
       :action open :id id :data m :selected selected))))

(defun emacs-os-mail-show (id)
  "Show message ID in the reading pane or view; drafts open for editing."
  (let ((m (emacs-os-mail--message id)))
    (setq emacs-os-mail--selected id)
    (cond
     ((equal (alist-get 'folder m) "Drafts") (emacs-os-mail--edit-draft m))
     (t
      (when (alist-get 'unread m)
        (emacs-os-rpc-safe "mail.set_flags" `((id . ,id) (unread . :false))))
      (if (emacs-os-ui-companion-p)
          (emacs-os-mail--refresh)
        (emacs-os-ui-show emacs-os-mail-message-buffer #'emacs-os-mail--render-message
                          :keymap emacs-os-mail-mode-map :max-width 110))))))

(defun emacs-os-mail--render-message ()
  "Fill the reading pane."
  (let ((m (emacs-os-mail--message)))
    (if (null m)
        (emacs-os-ui-insert-empty 'mail "No message selected" "Select a message to read it here.")
      (let* ((id (alist-get 'id m)) (trash (equal (alist-get 'folder m) "Trash"))
             (do (lambda (command) (lambda () (emacs-os-mail--with id command)))))
        (insert "\n" (propertize (if (string-empty-p (or (alist-get 'subject m) "")) "(no subject)" (alist-get 'subject m))
                                 'face '(:weight semi-bold :height 1.3))
                "\n\n")
        (emacs-os-ui-insert-fields
         (delq nil (list (cons "From" (or (alist-get 'from m) ""))
                         (cons "To" (string-join (alist-get 'to m) ", "))
                         (and (alist-get 'cc m) (cons "Cc" (string-join (alist-get 'cc m) ", ")))
                         (cons "Date" (emacs-os-ui-when (alist-get 'received_at m) t)))))
        (insert "\n")
        (emacs-os-ui-insert-pills
         (unless (emacs-os-mail--list-visible-p) (emacs-os-ui-pill "Back" nil #'emacs-os-mail-open :key "q"))
         (emacs-os-ui-pill "Reply" 'mail (funcall do #'emacs-os-mail-reply) :key "r")
         (when (or (alist-get 'cc m) (length> (alist-get 'to m) 1))
           (emacs-os-ui-pill "Reply all" nil (funcall do #'emacs-os-mail-reply-all) :key "a"))
         (emacs-os-ui-pill "Forward" nil (funcall do #'emacs-os-mail-forward) :key "f")
         (emacs-os-ui-pill (if (alist-get 'starred m) "Remove star" "Star") 'star (funcall do #'emacs-os-mail-toggle-star))
         (if trash
             (emacs-os-ui-pill "Move to Inbox" nil (lambda () (emacs-os-mail--move id "Inbox")))
           (emacs-os-ui-pill "Archive" 'archive (funcall do #'emacs-os-mail-archive) :key "e"))
         (emacs-os-ui-pill (if trash "Delete for good" "Delete") 'trash (funcall do #'emacs-os-mail-delete) :danger trash))
        (when (alist-get 'attachments m)
          (insert "\n")
          (emacs-os-ui-insert-pills
           (mapcar (lambda (a)
                     (let ((name (alist-get 'name a)))
                       (emacs-os-ui-pill (format "%s  (%s)" name (emacs-os-files--human-size (alist-get 'size_bytes a)))
                                         'paperclip (lambda () (emacs-os-mail--save-attachment id name)))))
                   (alist-get 'attachments m))))
        (insert "\n")
        (emacs-os-ui-insert-rule)
        (insert "\n")
        (emacs-os-ui-insert-prose (or (alist-get 'body m) ""))))))

(defun emacs-os-mail--list-visible-p ()
  "Return non-nil if the list of messages is on the screen."
  (get-buffer-window emacs-os-mail-buffer))

(defun emacs-os-mail--with (id command)
  "Call COMMAND for message ID, from whatever view."
  (setq emacs-os-mail--selected id)
  (with-current-buffer (or (get-buffer emacs-os-mail-message-buffer) (current-buffer))
    (funcall command)))

(defun emacs-os-mail--save-attachment (id name)
  "Save attachment NAME of message ID into the workspace."
  (let* ((folder (emacs-os-files-pick-folder (format "Save %s to: " name)))
         (dest (emacs-os-files--join folder name)))
    (when (or (not (file-exists-p (emacs-os--enclave-abs-path dest)))
              (yes-or-no-p (format "%s exists already. Replace it? " dest)))
      (emacs-os-rpc "mail.save_attachment" `((id . ,id) (attachment . ,name) (dest_rel . ,dest)))
      (emacs-os-notify "Mail" "Attachment saved" dest 'success))))

(defun emacs-os-mail--gone (id)
  "Show the message after ID, which left the folder."
  (let* ((ids (mapcar (lambda (m) (alist-get 'id m)) emacs-os-mail--messages))
         (next (or (cadr (member id ids)) (cadr (member id (reverse ids))))))
    (setq emacs-os-mail--selected (and (get-buffer-window emacs-os-mail-buffer) next))
    (if (get-buffer-window emacs-os-mail-buffer)
        (emacs-os-mail--refresh)
      (emacs-os-mail-open))))

(defun emacs-os-mail--move (id folder)
  "Move message ID to FOLDER."
  (emacs-os-rpc "mail.move" `((id . ,id) (folder . ,folder)))
  (emacs-os-mail--gone id)
  (message "Moved to %s." folder))

(defun emacs-os-mail-archive ()
  "Move the message to the Archive."
  (interactive)
  (emacs-os-mail--move (alist-get 'id (emacs-os-mail--current)) "Archive"))

(defun emacs-os-mail-delete ()
  "Move the message to the Trash; delete it for good when it is there."
  (interactive)
  (let* ((m (emacs-os-mail--current)) (id (alist-get 'id m)) (trash (equal (alist-get 'folder m) "Trash")))
    (when (or (not trash) (yes-or-no-p "Delete this message for good? "))
      (emacs-os-rpc "mail.delete" `((id . ,id)))
      (emacs-os-mail--gone id)
      (message (if trash "Deleted." "Moved to Trash.")))))

(defun emacs-os-mail-toggle-star ()
  "Add or remove the star of the message."
  (interactive)
  (let ((m (emacs-os-mail--current)))
    (emacs-os-rpc "mail.set_flags" `((id . ,(alist-get 'id m)) (starred . ,(if (alist-get 'starred m) :false t))))
    (emacs-os-mail--reload)))

(defun emacs-os-mail-mark-unread ()
  "Mark the message as unread."
  (interactive)
  (let ((m (emacs-os-mail--current)))
    (emacs-os-rpc "mail.set_flags" `((id . ,(alist-get 'id m)) (unread . t)))
    (emacs-os-mail--reload)))

(defun emacs-os-mail--reload ()
  "Read the messages again and fill the views."
  (setq emacs-os-mail--messages
        (emacs-os-rpc "mail.list" `((folder . ,(if (string-empty-p emacs-os-mail--query) emacs-os-mail--folder "All"))
                                    (query . ,emacs-os-mail--query))))
  (emacs-os-mail--refresh))

(defun emacs-os-mail-search-interactive ()
  "Search all folders; words, from:, subject:, is:unread, has:attachment, date:7d."
  (interactive)
  (setq emacs-os-mail--query
        (string-trim (read-string "Search mail (words, from:name, is:unread, has:attachment, date:7d): "
                                  emacs-os-mail--query)))
  (emacs-os-mail-open))

;; Writing

(defvar-local emacs-os-mail--draft nil "Id of the draft in this buffer.")
(defvar-local emacs-os-mail--reply-to "" "Message-ID this answers.")
(defvar-local emacs-os-mail--attachments nil "Names of the attachments the draft has.")
(defvar-local emacs-os-mail--new-files nil "Workspace files to attach.")
(defvar-local emacs-os-mail--attachments-from nil "Id of the message to take the attachments from.")
(defvar-local emacs-os-mail--fields nil "Alist of field names and markers.")

(defvar emacs-os-mail-compose-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-<return>") #'emacs-os-mail-send)
    (define-key map (kbd "C-c C-c") #'emacs-os-mail-send)
    (define-key map (kbd "C-s") #'emacs-os-mail-save-draft)
    (define-key map (kbd "s-s") #'emacs-os-mail-save-draft)
    (define-key map (kbd "C-x C-s") #'emacs-os-mail-save-draft)
    (define-key map (kbd "TAB") #'emacs-os-mail-next-field)
    (define-key map (kbd "<backtab>") #'emacs-os-mail-previous-field)
    (define-key map (kbd "RET") #'emacs-os-mail-return)
    map)
  "Keys while writing a message.")

(define-derived-mode emacs-os-mail-compose-mode text-mode "Message"
  "Mode for writing a message."
  (setq-local word-wrap t truncate-lines nil left-margin-width 2 right-margin-width 2
              header-line-format nil)
  (buffer-face-set 'variable-pitch)
  (add-hook 'kill-buffer-query-functions #'emacs-os-mail--keep-draft nil t))

(defun emacs-os-mail--fixed (string)
  "Return STRING so that it cannot be edited, but text can be added after it."
  (propertize string 'read-only t 'rear-nonsticky t 'front-sticky '(read-only)))

(cl-defun emacs-os-mail-compose (&key to cc subject body files reply-to draft attachments attachments-from)
  "Write a message TO and CC lists of addresses with SUBJECT and BODY.
Attach workspace FILES.  REPLY-TO is the Message-ID it answers.  DRAFT is
the id of a draft it replaces, ATTACHMENTS the names of those to take from
the message ATTACHMENTS-FROM."
  (let ((buf (generate-new-buffer (if (member subject '(nil "")) "New message" subject))))
    (with-current-buffer buf
      (emacs-os-mail-compose-mode)
      (setq emacs-os-mail--draft draft
            emacs-os-mail--reply-to (or reply-to "")
            emacs-os-mail--attachments attachments
            emacs-os-mail--attachments-from attachments-from
            emacs-os-mail--new-files files))
    (emacs-os-ui-visit buf)
    (emacs-os-mail--fill to cc subject body)
    (set-buffer-modified-p (and files t))
    (emacs-os-mail--go-to (cond ((null to) 'to) ((member subject '(nil "")) 'subject) (t 'body)))
    buf))

(defun emacs-os-mail--fill (to cc subject body)
  "Fill the form with TO, CC, SUBJECT and BODY."
  (let ((inhibit-read-only t) (start (point-min)))
    (erase-buffer)
    (insert "\n")
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "Send" 'mail #'emacs-os-mail-send :primary t :key (if (display-graphic-p) "Ctrl+Enter" "C-c C-c"))
     (emacs-os-ui-pill "Save draft" nil #'emacs-os-mail-save-draft :key "Ctrl+S")
     (emacs-os-ui-pill "Attach" 'paperclip #'emacs-os-mail-attach)
     (emacs-os-ui-pill "Discard" 'trash #'emacs-os-mail-discard :danger t))
    (insert "\n")
    (add-text-properties start (point) '(read-only t front-sticky (read-only)))
    (setq emacs-os-mail--fields nil)
    (pcase-dolist (`(,key ,label ,value) `((to "To" ,(string-join to ", ")) (cc "Cc" ,(string-join cc ", "))
                                           (subject "Subject" ,(or subject ""))))
      (insert (emacs-os-mail--fixed (concat (propertize label 'face 'emacs-os-muted-face) (emacs-os-ui--space-to 12))))
      (push (cons key (copy-marker (point))) emacs-os-mail--fields)
      (insert value (emacs-os-mail--fixed "\n")))
    (setq start (point))
    (when (or emacs-os-mail--attachments emacs-os-mail--new-files)
      (insert "\n")
      (emacs-os-ui-insert-pills
       (mapcar (lambda (name)
                 (emacs-os-ui-pill (concat (file-name-nondirectory name) "  ×") 'paperclip
                                   (lambda ()
                                     (setq emacs-os-mail--attachments (remove name emacs-os-mail--attachments)
                                           emacs-os-mail--new-files (remove name emacs-os-mail--new-files))
                                     (emacs-os-mail--refill))))
               (append emacs-os-mail--attachments emacs-os-mail--new-files))))
    (emacs-os-ui-insert-rule)
    (add-text-properties start (point) '(read-only t rear-nonsticky t front-sticky (read-only)))
    (push (cons 'body (copy-marker (point))) emacs-os-mail--fields)
    (setq emacs-os-mail--fields (nreverse emacs-os-mail--fields))
    (insert (or body ""))
    (setq buffer-undo-list nil)))

(defun emacs-os-mail--refill ()
  "Draw the form again after a change of the attachments."
  (emacs-os-mail--fill (emacs-os-mail--addresses 'to) (emacs-os-mail--addresses 'cc)
                       (emacs-os-mail--field 'subject) (emacs-os-mail--field 'body))
  (set-buffer-modified-p t)
  (emacs-os-mail--go-to 'body))

(defun emacs-os-mail--field (key)
  "Return the text in field KEY."
  (save-excursion
    (goto-char (alist-get key emacs-os-mail--fields))
    (buffer-substring-no-properties (point) (if (eq key 'body) (point-max) (line-end-position)))))

(defun emacs-os-mail--addresses (key)
  "Return the addresses in field KEY as a list."
  (let ((text (emacs-os-mail--field key)) (start 0) (quoted nil) (out nil))
    ;; A comma inside quotes is part of a name.
    (dotimes (i (length text))
      (pcase (aref text i)
        (?\" (setq quoted (not quoted)))
        ((or ?, ?\;) (unless quoted
                       (push (substring text start i) out)
                       (setq start (1+ i))))))
    (push (substring text start) out)
    (seq-remove #'string-empty-p (mapcar #'string-trim (nreverse out)))))

(defun emacs-os-mail--go-to (key)
  "Go to the end of field KEY, or the start of the body."
  (goto-char (alist-get key emacs-os-mail--fields))
  (unless (eq key 'body) (end-of-line)))

(defun emacs-os-mail--step (n)
  "Go N fields on."
  (let* ((here (or (seq-position emacs-os-mail--fields nil
                                 (lambda (field _) (> (cdr field) (point))))
                   (length emacs-os-mail--fields)))
         (target (+ (1- here) n)))
    (when (<= 0 target (1- (length emacs-os-mail--fields)))
      (emacs-os-mail--go-to (car (nth target emacs-os-mail--fields))))))

(defun emacs-os-mail--in-body-p ()
  "Return non-nil when point is in the text of the message."
  (>= (point) (alist-get 'body emacs-os-mail--fields)))

(defun emacs-os-mail-next-field ()
  "Go to the next field; in the text, indent."
  (interactive)
  (if (emacs-os-mail--in-body-p) (tab-to-tab-stop) (emacs-os-mail--step 1)))

(defun emacs-os-mail-previous-field ()
  "Go to the field before this one."
  (interactive)
  (emacs-os-mail--step -1))

(defun emacs-os-mail-return ()
  "Start a new line; in the fields above the text, go to the next one."
  (interactive)
  (cond ((emacs-os-mail--in-body-p) (newline))
        ((button-at (point)) (push-button (point)))
        (t (emacs-os-mail--step 1))))

(defun emacs-os-mail-attach ()
  "Attach a file."
  (interactive)
  (when-let* ((file (emacs-os-files-pick "Attach: ")))
    (setq emacs-os-mail--new-files (append emacs-os-mail--new-files (list file)))
    (emacs-os-mail--refill)))

(defun emacs-os-mail--save ()
  "Save the draft in this buffer and return it."
  (let ((draft (emacs-os-rpc
                "mail.draft.save"
                `((id . ,(or emacs-os-mail--draft ""))
                  (to . ,(vconcat (emacs-os-mail--addresses 'to)))
                  (cc . ,(vconcat (emacs-os-mail--addresses 'cc)))
                  (subject . ,(emacs-os-mail--field 'subject))
                  (body . ,(emacs-os-mail--field 'body))
                  (in_reply_to . ,emacs-os-mail--reply-to)
                  (attach_files . ,(vconcat emacs-os-mail--new-files))
                  (keep_attachments . ,(vconcat emacs-os-mail--attachments))
                  ,@(and emacs-os-mail--attachments-from
                         `((attachments_from . ,emacs-os-mail--attachments-from)))))))
    (setq emacs-os-mail--draft (alist-get 'id draft)
          emacs-os-mail--attachments (mapcar (lambda (a) (alist-get 'name a)) (alist-get 'attachments draft))
          emacs-os-mail--attachments-from nil
          emacs-os-mail--new-files nil)
    (set-buffer-modified-p nil)
    draft))

(defun emacs-os-mail-save-draft ()
  "Save the message as a draft."
  (interactive)
  (emacs-os-mail--save)
  (message "Saved in Drafts."))

(defun emacs-os-mail--keep-draft ()
  "Save an unfinished message as a draft before its buffer goes away."
  (when (and (buffer-modified-p) emacs-os-mail--fields)
    (emacs-os-mail--save)
    (message "Your message is in Drafts."))
  t)

(defun emacs-os-mail--close ()
  "Put this message away and show the list."
  (set-buffer-modified-p nil)
  (let ((buf (current-buffer)))
    (emacs-os-mail-open)
    (kill-buffer buf)))

(defun emacs-os-mail-discard ()
  "Throw this message away."
  (interactive)
  (when (yes-or-no-p "Discard this message? ")
    (when emacs-os-mail--draft
      ;; Once into the Trash, once for good.
      (dotimes (_ 2) (emacs-os-rpc-safe "mail.delete" `((id . ,emacs-os-mail--draft)))))
    (emacs-os-mail--close)))

(defun emacs-os-mail--senders ()
  "Return the accounts that can send, as (ADDRESS METHOD . PARAMS)."
  (append
   (mapcar (lambda (a) `(,(alist-get 'email a) "mail.send_smtp" (account_id . ,(alist-get 'id a))))
           (emacs-os-rpc "mail.accounts.list"))
   (mapcar (lambda (a) `(,(alist-get 'email a) "cloud.mail.send" (provider . ,(alist-get 'provider a))))
           (seq-filter (lambda (a) (alist-get 'can_sync a))
                       (alist-get 'accounts (emacs-os-rpc "auth.status"))))))

(defun emacs-os-mail--password (email)
  "Return the password of mail account EMAIL; ask unless it is remembered."
  (password-read (format "Mail password for %s: " email) (concat "emacs-os-mail:" email)))

(defun emacs-os-mail-send ()
  "Send this message, after asking."
  (interactive)
  (let ((to (append (emacs-os-mail--addresses 'to) (emacs-os-mail--addresses 'cc)))
        (senders (emacs-os-mail--senders)))
    (unless to (emacs-os-mail--go-to 'to) (user-error "Who should get it? Fill in To"))
    (when-let* ((bad (seq-find (lambda (a) (not (string-match-p "[^ @<]+@[^ @>]+" a))) to)))
      (user-error "%s is not a mail address" bad))
    (emacs-os-mail--save)
    (if (null senders)
        (progn
          (message "Saved in Drafts. Add a mail account to send it.")
          (emacs-os-accounts-open))
      (let* ((sender (if (cdr senders)
                         (emacs-os-ui-choose "Send from: " (mapcar (lambda (s) (cons (car s) s)) senders))
                       (car senders)))
             (subject (emacs-os-mail--field 'subject))
             (compose (current-buffer))
             (email (car sender)))
        (when (yes-or-no-p (format "Send %s to %s from %s? "
                                   (if (string-empty-p subject) "this message, without a subject," (format "“%s”" subject))
                                   (string-join to ", ") email))
          (let* ((smtp (equal (cadr sender) "mail.send_smtp"))
                 (password (and smtp (emacs-os-mail--password email))))
            (emacs-os-ui-async
             "Sending" (cadr sender)
             `(,(cddr sender) (id . ,emacs-os-mail--draft) (confirmed . t)
               ,@(and smtp `((password . ,password))))
             (lambda (_)
               (when smtp (password-cache-add (concat "emacs-os-mail:" email) password))
               (emacs-os-notify "Mail" "Sent" subject 'success)
               (when (buffer-live-p compose)
                 (if (get-buffer-window compose)
                     (with-selected-window (get-buffer-window compose) (emacs-os-mail--close))
                   (with-current-buffer compose (set-buffer-modified-p nil))
                   (kill-buffer compose))))
             (lambda (text)
               (emacs-os-notify "Mail" "Not sent" (concat text " The message is in Drafts.") 'error)))))))))

(defun emacs-os-mail-compose-interactive ()
  "Write a new message."
  (interactive)
  (emacs-os-mail-compose))

(defun emacs-os-mail--edit-draft (m)
  "Go on writing draft M."
  (emacs-os-mail-compose :to (alist-get 'to m) :cc (alist-get 'cc m) :subject (alist-get 'subject m)
                         :body (alist-get 'body m) :draft (alist-get 'id m)
                         :reply-to (alist-get 'in_reply_to m)
                         :attachments (mapcar (lambda (a) (alist-get 'name a)) (alist-get 'attachments m))))

(defun emacs-os-mail--quote (m)
  "Return the text of M as a quotation."
  (format "\n\nOn %s, %s wrote:\n%s\n" (emacs-os-ui-when (alist-get 'received_at m) t)
          (emacs-os-mail--sender (alist-get 'from m))
          (mapconcat (lambda (line) (concat "> " line))
                     (split-string (string-trim-right (or (alist-get 'body m) "")) "\n") "\n")))

(defun emacs-os-mail--prefixed (prefix subject)
  "Return SUBJECT with PREFIX, once."
  (let ((subject (or subject "")))
    (if (string-prefix-p prefix subject t) subject (concat prefix " " subject))))

(defun emacs-os-mail-reply (&optional all)
  "Answer the message; its other recipients get the answer too if ALL."
  (interactive)
  (let* ((m (emacs-os-mail--current))
         (own (mapcar (lambda (s) (downcase (car s))) (emacs-os-mail--senders)))
         (others (and all
                      (seq-remove (lambda (a) (seq-some (lambda (o) (string-search o (downcase a))) own))
                                  (append (alist-get 'to m) (alist-get 'cc m))))))
    (emacs-os-mail-compose :to (list (alist-get 'from m)) :cc others
                           :subject (emacs-os-mail--prefixed "Re:" (alist-get 'subject m))
                           :body (emacs-os-mail--quote m)
                           :reply-to (alist-get 'message_id m))))

(defun emacs-os-mail-reply-all ()
  "Answer the message to all of its recipients."
  (interactive)
  (emacs-os-mail-reply t))

(defun emacs-os-mail-forward ()
  "Forward the message with its attachments."
  (interactive)
  (let ((m (emacs-os-mail--current)))
    (emacs-os-mail-compose
     :subject (emacs-os-mail--prefixed "Fwd:" (alist-get 'subject m))
     :body (format "\n\n---------- Forwarded message ----------\nFrom: %s\nDate: %s\nSubject: %s\nTo: %s\n\n%s"
                   (alist-get 'from m) (emacs-os-ui-when (alist-get 'received_at m) t) (alist-get 'subject m)
                   (string-join (alist-get 'to m) ", ") (or (alist-get 'body m) ""))
     :attachments (mapcar (lambda (a) (alist-get 'name a)) (alist-get 'attachments m))
     :attachments-from (alist-get 'id m))))

;; Accounts of mail servers

(defun emacs-os-mail-account-setup ()
  "Add an account of a mail server (IMAP and SMTP)."
  (interactive)
  (let* ((email (or (emacs-os-ui-read "Mail address: ") (user-error "No address given")))
         (domain (or (cadr (split-string email "@")) (user-error "%s is not a mail address" email)))
         (imap (read-string "Server for incoming mail (IMAP): " (concat "imap." domain)))
         (imap-port (read-number "Its port (TLS): " 993))
         (smtp (read-string "Server for outgoing mail (SMTP): " (concat "smtp." domain)))
         (smtp-port (read-number "Its port (465 for TLS, 587 for STARTTLS): " 465))
         (user (read-string "User name: " email)))
    (emacs-os-rpc "mail.accounts.save"
                  `((account . ((id . ,email) (label . ,email) (email . ,email)
                                (imap_host . ,imap) (imap_port . ,imap-port)
                                (smtp_host . ,smtp) (smtp_port . ,smtp-port)
                                (username . ,user) (keyring_key . "")))))
    (message "Added %s. Its password is asked for when it is needed, and never saved." email)
    (when (derived-mode-p 'emacs-os-view-mode) (emacs-os-ui-refresh))))

(defun emacs-os-mail-sync-interactive ()
  "Get new mail from all accounts."
  (interactive)
  (let ((servers (emacs-os-rpc "mail.accounts.list"))
        (clouds (seq-filter (lambda (a) (alist-get 'can_sync a)) (alist-get 'accounts (emacs-os-rpc "auth.status")))))
    (if (not (or servers clouds))
        (progn (message "Add an account first.") (emacs-os-accounts-open))
      (dolist (a clouds) (emacs-os-cloud-sync-all (alist-get 'provider a)))
      (dolist (a servers)
        (let* ((email (alist-get 'email a)) (key (concat "emacs-os-mail:" email))
               (password (emacs-os-mail--password email)))
          (emacs-os-ui-async
           (format "Getting mail for %s" email) "mail.sync_imap"
           `((account_id . ,(alist-get 'id a)) (password . ,password) (limit . 50))
           (lambda (result)
             (password-cache-add key password)
             (when (get-buffer-window emacs-os-mail-buffer) (emacs-os-mail--reload))
             (message "%s: %s new messages." email (alist-get 'imported result)))
           (lambda (text)
             (password-cache-remove key)
             (emacs-os-notify "Mail" (format "No mail from %s" email) text 'error))))))))

(provide 'emacs-os-mail)
;;; emacs-os-mail.el ends here
