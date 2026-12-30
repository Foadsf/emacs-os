;;; emacs-os-accounts.el --- Accounts, sync and cloud files -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Sign-in to Microsoft and Google in a window of Emacs OS, never in the
;; browser of the computer.  Terminals use a code that is entered on another
;; device.  Below it, what is connected and what can be done with it.

;;; Code:

(require 'cl-lib)
(require 'wid-edit)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-notifications)
(require 'emacs-os-files)

(declare-function emacs-os-open-url "emacs-os-apps")
(declare-function emacs-os-mail-account-setup "emacs-os-mail")
(declare-function emacs-os-mail-sync-interactive "emacs-os-mail")
(declare-function emacs-os-session-signin-interactive "emacs-os-session")
(declare-function emacs-os-session-signout "emacs-os-session")
(declare-function emacs-os-session-lock "emacs-os-session")

(defconst emacs-os-accounts-buffer "*Emacs OS Accounts*")

(defvar emacs-os-auth--poll-timer nil "Timer that waits for the end of a sign-in.")
(defvar emacs-os-auth--active-flow nil "Sign-in in progress.")
(defvar emacs-os-auth--google-webview nil "Google sign-in without API access, in progress.")
(defvar emacs-os-auth--email "" "Address typed in the form.")
(defvar emacs-os-auth--provider-override nil "Provider chosen by hand.")
(defvar emacs-os-auth--remember nil "Non-nil to keep the workspace after signing out.")
(defvar-local emacs-os-auth--email-widget nil "Field for the address.")

(defun emacs-os-auth--name (provider)
  "Return what PROVIDER is called."
  (pcase provider ("microsoft" "Microsoft") ("google" "Google") (_ "your provider")))

(defun emacs-os-auth--detect-provider (email)
  "Return the provider of EMAIL, unless one was chosen by hand."
  (or emacs-os-auth--provider-override
      (if (string-match-p "@\\(?:gmail\\|googlemail\\)\\.com\\'" (downcase (string-trim (or email ""))))
          "google"
        "microsoft")))

(defun emacs-os-auth--current-email ()
  "Return the address in the form."
  (string-trim (or emacs-os-auth--email "")))

(defun emacs-os-accounts-open ()
  "Show the accounts."
  (interactive)
  (emacs-os-ui-show emacs-os-accounts-buffer #'emacs-os-accounts-render
                    :companion '("*Emacs OS Connected*" emacs-os-accounts--render-status :min 58 :max 90 :pane 54 :share 0.5))
  (emacs-os-auth--focus))

(defun emacs-os-accounts--redraw ()
  "Fill the visible account views again."
  (dolist (name (list emacs-os-accounts-buffer "*Emacs OS Connected*"))
    (when (get-buffer-window name) (emacs-os-ui-render name))))

(defun emacs-os-auth--focus ()
  "Go to the field for the address."
  (when (and emacs-os-auth--email-widget (widget-field-start emacs-os-auth--email-widget))
    (goto-char (widget-field-end emacs-os-auth--email-widget))
    (setq cursor-type (if (display-graphic-p) 'bar t))))

(defun emacs-os-accounts-render ()
  "Fill the sign-in form."
  (let* ((provider (emacs-os-auth--detect-provider emacs-os-auth--email))
         (name (emacs-os-auth--name provider))
         (flow emacs-os-auth--active-flow))
    (emacs-os-ui-insert-header 'user "Accounts" "Sign in for mail, calendar, tasks and cloud files")
    (cond
     (flow (emacs-os-auth--insert-flow flow))
     (emacs-os-auth--google-webview (emacs-os-auth--insert-google-window))
     (t
      (insert (propertize "Mail address" 'face 'emacs-os-subtitle-face) "\n")
      (setq emacs-os-auth--email-widget
            (widget-create 'editable-field
                           ;; The size counts spaces, which are narrow in this font.
                           :size (round (min 44 (- (emacs-os-ui-window-width) 4))
                                        (emacs-os-ui-string-width " "))
                           :format "%v" :value emacs-os-auth--email
                           :notify (lambda (w &rest _) (setq emacs-os-auth--email (string-trim (widget-value w))))
                           :action (lambda (&rest _) (emacs-os-auth-submit-inline))))
      (insert "\n\n")
      (emacs-os-ui-insert-pills
       (mapcar (lambda (p)
                 (emacs-os-ui-pill (emacs-os-auth--name p) (if (equal p "google") 'web 'cloud)
                                   (lambda () (setq emacs-os-auth--provider-override p) (emacs-os-accounts--redraw))
                                   :primary (equal p provider)))
               '("microsoft" "google")))
      (insert "\n")
      (emacs-os-ui-insert-check "Keep this workspace on this computer after signing out" emacs-os-auth--remember
                                (lambda () (setq emacs-os-auth--remember (not emacs-os-auth--remember)) (emacs-os-accounts--redraw)))
      (emacs-os-ui-insert-note
       (if emacs-os-auth--remember "Its files, mail and sign-in stay until you delete them."
         "Everything in it is deleted when you sign out."))
      (insert "\n")
      (emacs-os-ui-insert-pills
       (emacs-os-ui-pill (format "Sign in with %s" name) nil #'emacs-os-auth-submit-inline :primary t :key "Enter")
       (and (display-graphic-p)
            (emacs-os-ui-pill "Use a code instead" nil (lambda () (emacs-os-oauth-login-device provider)))))
      (insert "\n")
      (emacs-os-ui-insert-note
       (if (display-graphic-p)
           "The sign-in page opens in a window of Emacs OS, not in your browser."
         "You get a code to enter on another device, such as your phone."))))
    (emacs-os-ui-insert-heading "Other mail")
    (insert "\n")
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "Add a mail server (IMAP)" 'mail #'emacs-os-mail-account-setup)
     (emacs-os-ui-pill (format "Own client ID for %s" name) 'settings (lambda () (emacs-os-oauth-configure provider))))
    (unless (emacs-os-ui-companion-p) (emacs-os-accounts--render-status))
    ;; The field is the only text that can be edited.
    (setq buffer-read-only nil)
    (widget-setup)))

(defun emacs-os-auth--insert-flow (flow)
  "Insert the state of the sign-in FLOW."
  (let ((code (alist-get 'user_code flow)) (address (alist-get 'verification_uri flow))
        (name (emacs-os-auth--name (alist-get 'provider flow))))
    (setq emacs-os-auth--email-widget nil)
    (insert (propertize (format "Waiting for %s" name) 'face 'emacs-os-subtitle-face) "\n\n")
    (if (member code '(nil ""))
        (emacs-os-ui-insert-note "Finish signing in in the window that opened.")
      (insert "Open  " (propertize (or address "") 'face 'emacs-os-accent-face) "  on any device and enter the code\n\n"
              (propertize code 'face '(:height 1.8 :weight bold)) "\n\n"))
    (emacs-os-ui-insert-pills
     (and code (not (string-empty-p code))
          (emacs-os-ui-pill "Copy the code" 'clipboard (lambda () (kill-new code) (message "Copied.")) :primary t))
     (emacs-os-ui-pill "Cancel" nil (lambda () (emacs-os-oauth-cancel (alist-get 'flow_id flow)))))))

(defun emacs-os-auth--insert-google-window ()
  "Insert what to do while the Google page is open."
  (let ((email (alist-get 'email emacs-os-auth--google-webview)) (id (alist-get 'webview_id emacs-os-auth--google-webview)))
    (setq emacs-os-auth--email-widget nil)
    (insert (propertize "Sign in on the Google page" 'face 'emacs-os-subtitle-face) "\n\n")
    (emacs-os-ui-insert-note
     (format "Sign in as %s in the window that opened, then choose Done. This connects the web pages of Gmail, Calendar and Drive. To get mail and events into Emacs OS itself, Google asks for your own client ID." email))
    (insert "\n")
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "Done" 'check (lambda () (emacs-os-auth--complete-google-webview email id)) :primary t)
     (emacs-os-ui-pill "Cancel" nil (lambda ()
                                      (emacs-os-rpc-safe "webview.close" `((id . ,id)))
                                      (setq emacs-os-auth--google-webview nil)
                                      (emacs-os-accounts--redraw))))))

(defun emacs-os-accounts--render-status ()
  "Insert what is connected."
  (let* ((status (emacs-os-rpc "auth.status")) (active (alist-get 'active_session status))
         (accounts (alist-get 'accounts status)) (servers (emacs-os-rpc-safe "mail.accounts.list")))
    (emacs-os-ui-insert-heading "Connected")
    (unless (or accounts servers)
      (emacs-os-ui-insert-note "Nothing yet."))
    (dolist (a accounts)
      (let* ((provider (alist-get 'provider a)) (sync (alist-get 'can_sync a)) (microsoft (equal provider "microsoft")))
        (insert "\n" (propertize (emacs-os-auth--name provider) 'face '(:weight semi-bold)) "   "
                (propertize (alist-get 'email a) 'face 'emacs-os-success-face) "\n")
        (emacs-os-ui-insert-note (if sync "Mail, calendar, tasks and files can be synced."
                                   "Web pages only; syncing needs your own client ID."))
        (insert "\n")
        (emacs-os-ui-insert-pills
         (and sync (emacs-os-ui-pill "Sync now" 'cloud (lambda () (emacs-os-cloud-sync-all provider)) :primary t))
         (and sync (emacs-os-ui-pill (if microsoft "OneDrive" "Google Drive") 'folder (lambda () (emacs-os-cloud-drive-open provider))))
         (and (display-graphic-p)
              (mapcar (lambda (page) (emacs-os-ui-pill (car page) 'web (lambda () (emacs-os-open-url (cdr page)))))
                      (if microsoft
                          '(("Outlook" . "https://outlook.office.com/mail/") ("Teams" . "https://teams.microsoft.com/"))
                        '(("Gmail" . "https://mail.google.com/") ("Drive" . "https://drive.google.com/")))))
         (emacs-os-ui-pill "Disconnect" nil (lambda () (emacs-os-oauth-disconnect provider)) :danger t))))
    (dolist (s servers)
      (insert "\n" (propertize "Mail server" 'face '(:weight semi-bold)) "   "
              (propertize (alist-get 'email s) 'face 'emacs-os-success-face) "\n")
      (emacs-os-ui-insert-note (format "%s, %s" (alist-get 'imap_host s) (alist-get 'smtp_host s))))
    (when servers
      (insert "\n")
      (emacs-os-ui-insert-pills (emacs-os-ui-pill "Get mail" 'mail #'emacs-os-mail-sync-interactive)))
    (emacs-os-ui-insert-heading "This workspace")
    (insert "\n")
    (emacs-os-ui-insert-fields
     `(("Name" . ,(or (alist-get 'display_name active) ""))
       ("Account" . ,(or (alist-get 'account active) ""))
       ("When you sign out" . ,(if (alist-get 'remember active) "its files are kept" "everything is deleted"))))
    (insert "\n")
    (emacs-os-ui-insert-pills
     (emacs-os-ui-pill "Switch workspace" 'user #'emacs-os-session-signin-interactive)
     (emacs-os-ui-pill "Lock" 'lock #'emacs-os-session-lock)
     (emacs-os-ui-pill "Sign out" nil #'emacs-os-session-signout :danger t))))

;; Signing in

(defun emacs-os-auth-submit-inline ()
  "Sign in with the address in the form."
  (interactive)
  (let* ((email (emacs-os-auth--current-email)) (provider (emacs-os-auth--detect-provider email)))
    (cond ((not (display-graphic-p)) (emacs-os-oauth-login-device provider))
          ((and (not (string-empty-p email)) (not (string-match-p "\\`[^ @]+@[^ @]+\\.[^ @]+\\'" email)))
           (message "%s is not a mail address." email))
          (t (emacs-os-oauth-login provider email emacs-os-auth--remember)))))

(defun emacs-os-oauth-login (provider &optional email remember)
  "Sign in with PROVIDER as EMAIL; REMEMBER the workspace afterwards."
  (interactive (list (emacs-os-ui-choose "Sign in with: " '(("Microsoft" . "microsoft") ("Google" . "google")))))
  (let ((rect (emacs-os-ui-frame-embed-rect 520 680)) (keep (if remember t :false))
        (hint (and email (string-search "@" email) email)))
    (condition-case err
        (progn
          (setq emacs-os-auth--active-flow
                (emacs-os-rpc "auth.oauth.start_embedded"
                              `((provider . ,provider) (open_embedded . t) (remember . ,keep)
                                ,@(and hint `((login_hint . ,hint))) ,@rect)))
          (emacs-os-accounts-open)
          (emacs-os-auth--start-poller (alist-get 'flow_id emacs-os-auth--active-flow) remember))
      (emacs-os-rpc-error
       (if (not (equal provider "google"))
           ;; A Linux build without the web engine may have no program for the page.  A code needs none.
           (if (eq system-type 'gnu/linux)
               (emacs-os-oauth-login-device provider)
             (emacs-os-notify "Accounts" "Sign-in did not start" (emacs-os-error-text err) 'error))
         ;; Without a client ID, Google still offers its web pages.
         (let ((email (or hint (emacs-os-ui-read "Google address: ") (user-error "No address given"))))
           (setq emacs-os-auth--google-webview
                 `((email . ,email) (remember . ,remember)
                   (webview_id . ,(alist-get 'id (emacs-os-rpc "auth.webview.start_google"
                                                               `((email . ,email) (remember . ,keep) ,@rect))))))
           (emacs-os-accounts-open)))))))

(defun emacs-os-auth--complete-google-webview (email id)
  "Connect EMAIL, which signed in on the Google page in window ID."
  (let ((keep (if (alist-get 'remember emacs-os-auth--google-webview) t :false)))
    (emacs-os-rpc "auth.webview.complete_google" `((email . ,email) (webview_id . ,id) (remember . ,keep)))
    (setq emacs-os-auth--google-webview nil)
    (emacs-os-notify "Accounts" "Google is connected" email 'success)
    (emacs-os-accounts--redraw)))

(defun emacs-os-oauth-login-device (provider)
  "Sign in with PROVIDER by a code that is entered on another device."
  (interactive (list (emacs-os-ui-choose "Sign in with: " '(("Microsoft" . "microsoft") ("Google" . "google")))))
  (emacs-os-ui-async
   "Asking for a code" "auth.oauth.start_device" `((provider . ,provider))
   (lambda (flow)
     (setq emacs-os-auth--active-flow flow)
     (emacs-os-accounts-open)
     (emacs-os-auth--start-poller (alist-get 'flow_id flow) emacs-os-auth--remember))
   (lambda (text) (emacs-os-notify "Accounts" "No code" text 'error))))

(defun emacs-os-auth--start-poller (flow-id remember)
  "Wait for the end of sign-in FLOW-ID; REMEMBER is kept with it."
  (emacs-os-auth--stop-poller)
  (setq emacs-os-auth--poll-timer
        (run-at-time
         2 nil
         (lambda ()
           (emacs-os-rpc-async
            "auth.oauth.poll" `((flow_id . ,flow-id) (remember . ,(if remember t :false)))
            (lambda (flow)
              (when emacs-os-auth--active-flow
                (pcase (alist-get 'state flow)
                  ("completed" (emacs-os-auth--ended "Signed in" flow 'success))
                  ((or "error" "expired" "cancelled") (emacs-os-auth--ended "Not signed in" flow 'warning))
                  (_ (emacs-os-auth--start-poller flow-id remember)))))
            (lambda (text) (emacs-os-auth--ended "Not signed in" `((message . ,text)) 'error)))))))

(defun emacs-os-auth--stop-poller ()
  "Stop waiting for a sign-in."
  (when emacs-os-auth--poll-timer (cancel-timer emacs-os-auth--poll-timer))
  (setq emacs-os-auth--poll-timer nil))

(defun emacs-os-auth--ended (title flow level)
  "Tell with TITLE and LEVEL how the sign-in FLOW ended."
  (emacs-os-auth--stop-poller)
  (setq emacs-os-auth--active-flow nil)
  (emacs-os-notify "Accounts" title (or (alist-get 'message flow) "") level)
  (emacs-os-accounts--redraw))

(defun emacs-os-oauth-cancel (flow-id)
  "Give up sign-in FLOW-ID."
  (emacs-os-auth--stop-poller)
  (setq emacs-os-auth--active-flow nil)
  (emacs-os-rpc-safe "auth.oauth.cancel" `((flow_id . ,flow-id)))
  (emacs-os-accounts--redraw))

(defun emacs-os-oauth-configure (provider)
  "Use an own client ID for PROVIDER."
  (interactive (list (emacs-os-ui-choose "Provider: " '(("Microsoft" . "microsoft") ("Google" . "google")))))
  (let* ((name (emacs-os-auth--name provider))
         (id (or (emacs-os-ui-read (format "Client ID of your %s app: " name)) (user-error "No client ID given")))
         (tenant (if (equal provider "microsoft") (read-string "Tenant (common, organizations, consumers or an ID): " "common") ""))
         (secret (if (equal provider "google") (read-passwd "Client secret (empty if it has none): ") "")))
    (emacs-os-rpc "auth.providers.save"
                  `((provider . ,provider) (client_id . ,id) (client_secret . ,secret) (tenant . ,tenant)))
    (message "%s will use your client ID." name)
    (emacs-os-accounts--redraw)))

(defun emacs-os-oauth-disconnect (provider)
  "Disconnect PROVIDER."
  (interactive (list (emacs-os-ui-choose "Disconnect: " '(("Microsoft" . "microsoft") ("Google" . "google")))))
  (when (yes-or-no-p (format "Disconnect %s? What was synced stays. " (emacs-os-auth--name provider)))
    (emacs-os-rpc "auth.oauth.disconnect" `((provider . ,provider)))
    (emacs-os-accounts--redraw)
    (message "Disconnected %s." (emacs-os-auth--name provider))))

;; Syncing

(defun emacs-os-cloud--account (prompt)
  "Return a provider that can be synced; ask with PROMPT if there are several."
  (let ((accounts (seq-filter (lambda (a) (alist-get 'can_sync a)) (alist-get 'accounts (emacs-os-rpc "auth.status")))))
    (cond ((null accounts) nil)
          ((cdr accounts)
           (emacs-os-ui-choose prompt (mapcar (lambda (a) (cons (format "%s (%s)" (emacs-os-auth--name (alist-get 'provider a)) (alist-get 'email a))
                                                                (alist-get 'provider a)))
                                              accounts)))
          (t (alist-get 'provider (car accounts))))))

(defun emacs-os-cloud-sync-all (&optional provider)
  "Get mail, events and tasks from PROVIDER."
  (interactive)
  (let ((provider (or provider (emacs-os-cloud--account "Sync: "))))
    (if (null provider)
        (progn (message "Connect a Microsoft or Google account first.") (emacs-os-accounts-open))
      (emacs-os-ui-async
       (format "Syncing %s" (emacs-os-auth--name provider)) "cloud.sync_all" `((provider . ,provider))
       (lambda (report)
         (emacs-os-ui-refresh-all)
         (let ((warnings (alist-get 'warnings report)))
           (emacs-os-notify "Sync" (format "%s is up to date" (emacs-os-auth--name provider))
                            (concat (format "%s new messages, %s events, %s tasks." (alist-get 'mail_synced report)
                                            (alist-get 'calendar_synced report) (alist-get 'tasks_synced report))
                                    (if warnings (concat " " (string-join warnings " ")) ""))
                            (if warnings 'warning 'success))))))))

;; Cloud files

(defvar emacs-os-cloud--provider nil "Provider whose files are shown.")
(defvar emacs-os-cloud--path nil "Folders down to the one shown, innermost first: (ID . NAME).")
(defvar emacs-os-cloud--items nil "Files in it, `loading', or the text of an error.")

(defun emacs-os-cloud-drive-open (&optional provider)
  "Show the cloud files of PROVIDER."
  (interactive)
  (setq emacs-os-cloud--provider (or provider (emacs-os-cloud--account "Cloud files of: "))
        emacs-os-cloud--path nil)
  (emacs-os-cloud--load))

(defun emacs-os-cloud--load ()
  "Get the files of the current folder and show them."
  (let ((provider emacs-os-cloud--provider) (path emacs-os-cloud--path))
    (setq emacs-os-cloud--items 'loading)
    (emacs-os-ui-show "*Emacs OS Cloud Drive*" #'emacs-os-cloud--render
                      :companion (and provider '("*Emacs OS Cloud File*" emacs-os-cloud--render-item
                                                 :follow t :min 60 :max 110 :pane 44 :pane-max 90 :share 0.55)))
    (when provider
      (cl-flet ((finish (items)
                  (when (and (equal provider emacs-os-cloud--provider) (eq path emacs-os-cloud--path))
                    (setq emacs-os-cloud--items items)
                    (emacs-os-ui-render "*Emacs OS Cloud Drive*"))))
        (emacs-os-ui-async "Loading files" "cloud.drive.list"
                           `((provider . ,provider) ,@(and path `((folder_id . ,(caar path)))))
                           #'finish #'finish)))))

(defun emacs-os-cloud--render-item ()
  "Fill the pane with the current cloud file."
  (let ((item (emacs-os-ui-followed)))
    (if (not (consp item))
        (emacs-os-ui-insert-empty 'cloud "Cloud file" "Select a file to see more about it.")
      (let ((id (alist-get 'id item)) (name (alist-get 'name item)) (dirp (alist-get 'is_folder item)))
        (emacs-os-ui-insert-header (car (emacs-os-files--icon-for name dirp)) name
                                   (concat (if dirp "Folder" (emacs-os-files--human-size (alist-get 'size item)))
                                           ", " (emacs-os-ui-when (alist-get 'modified item) t)))
        (unless dirp
          (emacs-os-ui-insert-pills
           (emacs-os-ui-pill "Copy to the workspace" 'folder (lambda () (emacs-os-cloud--download id name)) :primary t)))))))

(defun emacs-os-cloud--render ()
  "Fill the list of cloud files."
  (let ((provider emacs-os-cloud--provider) (items emacs-os-cloud--items))
    (emacs-os-ui-insert-header
     'cloud (pcase provider ("microsoft" "OneDrive") ("google" "Google Drive") (_ "Cloud Drive"))
     (string-join (cons "Files" (reverse (mapcar #'cdr emacs-os-cloud--path))) "  ›  "))
    (if (null provider)
        (emacs-os-ui-insert-empty 'cloud "No cloud files yet" "Connect a Microsoft account, or Google with your own client ID."
                                  (emacs-os-ui-pill "Accounts" 'user #'emacs-os-accounts-open :primary t))
      (emacs-os-ui-insert-pills
       (and emacs-os-cloud--path (emacs-os-ui-pill "Up" nil (lambda () (pop emacs-os-cloud--path) (emacs-os-cloud--load))))
       (emacs-os-ui-pill "Upload a file" nil #'emacs-os-cloud--upload)
       (emacs-os-ui-pill "Reload" nil #'emacs-os-cloud--load)
       (emacs-os-ui-pill "Accounts" 'user #'emacs-os-accounts-open))
      (insert "\n")
      (cond
       ((eq items 'loading) (emacs-os-ui-insert-note "Loading..."))
       ((stringp items) (emacs-os-ui-insert-empty 'warning "The files could not be loaded" items))
       ((null items) (emacs-os-ui-insert-note "This folder is empty."))
       (t (dolist (item items)
            (let ((id (alist-get 'id item)) (name (alist-get 'name item)) (dirp (alist-get 'is_folder item)))
              (emacs-os-ui-insert-row
               `((,name :flex 1 :icon ,(emacs-os-files--icon-for name dirp))
                 (,(emacs-os-ui-when (alist-get 'modified item)) :width 13 :from 60 :face emacs-os-muted-face)
                 (,(if dirp "" (emacs-os-files--human-size (alist-get 'size item))) :width 9 :align right :face emacs-os-muted-face))
               :id id :data item
               :action (lambda ()
                         (if dirp
                             (progn (push (cons id name) emacs-os-cloud--path) (emacs-os-cloud--load))
                           (emacs-os-cloud--download id name)))))))))))

(defun emacs-os-cloud--download (id name)
  "Copy cloud file ID called NAME into the workspace."
  (let ((dest (emacs-os-files--join (emacs-os-files-pick-folder (format "Copy %s to: " name)) name)))
    (when (or (not (file-exists-p (emacs-os--enclave-abs-path dest))) (yes-or-no-p (format "%s exists already. Replace it? " dest)))
      (emacs-os-ui-async (format "Copying %s" name) "cloud.drive.download"
                         `((provider . ,emacs-os-cloud--provider) (item_id . ,id) (dest_rel . ,dest))
                         (lambda (_) (emacs-os-notify "Cloud Drive" "Copied to the workspace" dest 'success))))))

(defun emacs-os-cloud--upload ()
  "Copy a workspace file to the top folder of the cloud files."
  (interactive)
  (when-let* ((file (emacs-os-files-pick "Upload: ")))
    (let ((name (file-name-nondirectory file)))
      (when (yes-or-no-p (format "Upload %s to %s? " name (emacs-os-auth--name emacs-os-cloud--provider)))
        (emacs-os-ui-async (format "Uploading %s" name) "cloud.drive.upload"
                           `((provider . ,emacs-os-cloud--provider) (rel_path . ,file) (remote_name . ,name))
                           (lambda (_)
                             (emacs-os-notify "Cloud Drive" "Uploaded" name 'success)
                             (emacs-os-cloud--load)))))))

(provide 'emacs-os-accounts)
;;; emacs-os-accounts.el ends here
