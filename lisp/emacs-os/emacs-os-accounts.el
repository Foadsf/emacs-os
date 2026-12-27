;;; emacs-os-accounts.el --- Microsoft, Google & OIDC Account Sign-In + Cloud Drive Browser -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Complete cloud identity and workspace integration for Emacs OS:
;; - One-click Microsoft (Entra ID / M365 / Outlook / OneDrive) OAuth2 PKCE & TUI Device Code login
;; - One-click Google (Workspace / Gmail / Calendar / Tasks / Drive) OAuth2 PKCE & TUI Device Code login
;; - Custom OpenID Connect / OAuth2 provider support
;; - Live Cloud Sync into native Mail, Calendar, Kanban Tasks, and Cloud Drive Browser
;; - Ephemeral vs Remembered per-account isolated enclaves + Lock / Switch / Sign Out

;;; Code:

(require 'cl-lib)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-notifications)

(defvar emacs-os-auth--poll-timer nil "Active OAuth2 polling timer.")
(defvar emacs-os-auth--active-flow nil "Current pending OAuth2 flow alist.")
(defvar-local emacs-os-cloud--provider "microsoft")
(defvar-local emacs-os-cloud--folder-id nil)

(defun emacs-os-accounts-open ()
  "Open the Accounts & Cloud Sign-In Hub (Microsoft, Google, Custom OIDC, Local Enclaves)."
  (interactive)
  (let* ((status (emacs-os-rpc-safe "auth.status"))
         (active (alist-get 'active_session status))
         (accounts (append (alist-get 'accounts status) nil))
         (providers (append (emacs-os-rpc-safe "auth.providers.list") nil))
         (ms-cfg (cl-find-if (lambda (p) (equal (alist-get 'provider p) "microsoft")) providers))
         (g-cfg (cl-find-if (lambda (p) (equal (alist-get 'provider p) "google")) providers))
         (ms-acc (cl-find-if (lambda (a) (equal (alist-get 'provider a) "microsoft")) accounts))
         (g-acc (cl-find-if (lambda (a) (equal (alist-get 'provider a) "google")) accounts))
         (buf (get-buffer-create "*Emacs OS Accounts*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (setq-local cursor-type nil)
        (emacs-os-ui-setup-buffer)
        (setq-local header-line-format nil)
        (erase-buffer)
        (insert "\n  "
                (emacs-os-svg-icon-string 'user (emacs-os-color 'amber) 20 "@")
                "  "
                (propertize "Accounts & Cloud Sign-In" 'face 'emacs-os-title-face)
                "\n  "
                (propertize (format "Active Enclave: %s (%s)  ·  %d cloud account%s connected\n\n"
                                    (or (alist-get 'display_name active) "Local User")
                                    (or (alist-get 'account active) "local@workspace")
                                    (length accounts)
                                    (if (= (length accounts) 1) "" "s"))
                            'face 'emacs-os-muted-face))

        ;; Active OAuth flow banner (if browser/device login is waiting)
        (when emacs-os-auth--active-flow
          (let ((st (alist-get 'state emacs-os-auth--active-flow))
                (msg (alist-get 'message emacs-os-auth--active-flow))
                (ucode (alist-get 'user_code emacs-os-auth--active-flow))
                (vuri (alist-get 'verification_uri emacs-os-auth--active-flow)))
            (insert "  " (propertize (format "Sign-In In Progress (%s): %s\n" st msg) 'face 'emacs-os-amber-face))
            (when (and ucode (not (string-empty-p ucode)))
              (insert "  " (propertize (format "Device Code: %s   URL: %s\n" ucode (or vuri "")) 'face 'emacs-os-accent-face)))
            (insert "\n")))

        (let* ((grid-px (emacs-os-ui-grid-px))
               (card-w (/ (- grid-px 18) 2))
               (ms-lines
                (if ms-acc
                    (list (cons (format "Connected: %s" (alist-get 'email ms-acc)) 'success)
                          (cons (format "Display: %s" (alist-get 'display_name ms-acc)) 'normal)
                          (cons "Graph Sync: Outlook Mail, Calendar, To Do, OneDrive" 'muted)
                          (cons "Tokens encrypted in enclave vault (DPAPI/sealed)" 'muted))
                  (list (cons "Entra ID, Microsoft 365 & Personal Outlook.com" 'normal)
                        (cons (format "Ready out of the box (tenant: %s)" (or (alist-get 'tenant ms-cfg) "common")) 'success)
                        (cons "Click Sign in with Microsoft (Browser PKCE or TUI Device Code)" 'muted)
                        (cons "Syncs Outlook Mail, Calendar, To Do tasks & OneDrive" 'muted))))
               (g-lines
                (if g-acc
                    (list (cons (format "Connected: %s" (alist-get 'email g-acc)) 'success)
                          (cons (format "Display: %s" (alist-get 'display_name g-acc)) 'normal)
                          (cons "Google APIs: Gmail, Calendar, Tasks, Google Drive" 'muted)
                          (cons "Tokens encrypted in enclave vault (DPAPI/sealed)" 'muted))
                  (list (cons "Google Workspace & Personal Gmail Accounts" 'normal)
                        (cons (if (alist-get 'configured g-cfg)
                                  "Google OAuth Client ID ready for native API sync"
                                "Instant Enclave WebView login ready (or add OAuth Client ID)")
                              (if (alist-get 'configured g-cfg) 'success 'amber))
                        (cons "Supports Isolated WebView, Browser PKCE & TUI Device Code" 'muted)
                        (cons "Access Gmail, Google Calendar, Tasks & Google Drive" 'muted)))))

          (if (emacs-os-svg-available-p)
              (progn
                (insert "  ")
                (emacs-os-ui-insert-card-svg
                 "Microsoft Account"
                 (if ms-acc "Connected" "OAuth2 PKCE")
                 'cloud ms-lines card-w 170 'accent
                 (lambda () (emacs-os-oauth-login "microsoft")))
                (insert "   ")
                (emacs-os-ui-insert-card-svg
                 "Google Account"
                 (if g-acc "Connected" "OAuth2 PKCE")
                 'web g-lines card-w 170 'teal
                 (lambda () (emacs-os-oauth-login "google")))
                (insert "\n\n"))
            (insert "  [Microsoft Account] " (if ms-acc (alist-get 'email ms-acc) "Not connected") "\n"
                    "  [Google Account]    " (if g-acc (alist-get 'email g-acc) "Not connected") "\n\n")))

        ;; Microsoft Controls Row
        (insert "  " (propertize "Microsoft (Entra ID / M365 / Outlook)\n  " 'face 'emacs-os-subtitle-face))
        (emacs-os-ui-insert-pill "Sign in with Microsoft" 'cloud (lambda () (emacs-os-oauth-login "microsoft")) t)
        (insert " ")
        (emacs-os-ui-insert-pill "Device Code (TUI)" nil (lambda () (emacs-os-oauth-login-device "microsoft")))
        (insert " ")
        (emacs-os-ui-insert-pill "Configure Client ID" 'settings (lambda () (emacs-os-oauth-configure "microsoft")))
        (when ms-acc
          (insert " ")
          (emacs-os-ui-insert-pill "Sync All" nil (lambda () (emacs-os-cloud-sync-all "microsoft")))
          (insert " ")
          (emacs-os-ui-insert-pill "OneDrive" 'folder (lambda () (emacs-os-cloud-drive-open "microsoft")))
          (insert " ")
          (emacs-os-ui-insert-pill "Disconnect" nil (lambda () (emacs-os-oauth-disconnect "microsoft"))))
        (insert "\n\n")

        ;; Google Controls Row
        (insert "  " (propertize "Google (Workspace / Gmail / Drive)\n  " 'face 'emacs-os-subtitle-face))
        (emacs-os-ui-insert-pill "Sign in with Google" 'web (lambda () (emacs-os-oauth-login "google")) t)
        (insert " ")
        (emacs-os-ui-insert-pill "Device Code (TUI)" nil (lambda () (emacs-os-oauth-login-device "google")))
        (insert " ")
        (emacs-os-ui-insert-pill "Configure Client ID" 'settings (lambda () (emacs-os-oauth-configure "google")))
        (when g-acc
          (insert " ")
          (emacs-os-ui-insert-pill "Sync All" nil (lambda () (emacs-os-cloud-sync-all "google")))
          (insert " ")
          (emacs-os-ui-insert-pill "Google Drive" 'folder (lambda () (emacs-os-cloud-drive-open "google")))
          (insert " ")
          (emacs-os-ui-insert-pill "Disconnect" nil (lambda () (emacs-os-oauth-disconnect "google"))))
        (insert "\n\n")

        ;; Session & Privacy Controls
        (insert "  " (propertize "Workspace Session & Enclave Privacy\n  " 'face 'emacs-os-subtitle-face))
        (emacs-os-ui-insert-pill "Local / Ephemeral Sign-In" 'user #'emacs-os-session-signin-interactive)
        (insert " ")
        (emacs-os-ui-insert-pill "Lock Workspace" nil #'emacs-os-session-lock)
        (insert " ")
        (emacs-os-ui-insert-pill "Sign Out" nil #'emacs-os-session-signout)
        (insert " ")
        (emacs-os-ui-insert-pill "Refresh" nil #'emacs-os-accounts-open nil "g")
        (insert "\n")
        (goto-char (point-min))))
    (emacs-os-ui-register-responsive "*Emacs OS Accounts*" #'emacs-os-accounts-open)
    (switch-to-buffer buf)
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))

(defun emacs-os-oauth-configure (provider)
  "Configure OAuth2 Client ID (and Tenant or Client Secret) for PROVIDER."
  (interactive (list (completing-read "Provider: " '("microsoft" "google" "oidc") nil t)))
  (let* ((cid (read-string (format "%s OAuth Client ID: " (capitalize provider))))
         (tenant (if (string= provider "microsoft")
                     (read-string "Microsoft Tenant (common / organizations / consumers / tenant-guid): " "common")
                   ""))
         (csec (if (string= provider "google")
                   (read-passwd "Google Desktop Client Secret (optional, Enter to skip): ")
                 ""))
         (extra (when (string= provider "oidc")
                  `((auth_endpoint . ,(read-string "OIDC Authorization URL (https://...): "))
                    (token_endpoint . ,(read-string "OIDC Token URL (https://...): "))
                    (scope . ,(read-string "Scopes: " "openid email profile"))))))
    (when (not (string-empty-p (string-trim cid)))
      (emacs-os-rpc "auth.providers.save"
                    (append `((provider . ,provider)
                              (client_id . ,cid)
                              (client_secret . ,csec)
                              (tenant . ,tenant))
                            extra))
      (emacs-os-notify "Accounts" "Provider configured" (format "%s OAuth2 ready." (capitalize provider)) 'success)
      (emacs-os-accounts-open))))

(defun emacs-os-oauth-login (provider)
  "Start RFC 8252 Loopback PKCE browser login for PROVIDER (`microsoft', `google', or `oidc').
For Google without a custom OAuth Client ID, launches Google sign-in directly in an
isolated enclave WebView without trapping the user in a minibuffer prompt."
  (interactive (list (completing-read "Sign in with: " '("microsoft" "google" "oidc") nil t)))
  (let ((res (condition-case err
                 (emacs-os-rpc "auth.oauth.start_loopback" `((provider . ,provider) (open_browser . t)))
               (error (list (cons 'error (error-message-string err)))))))
    (if-let ((err (alist-get 'error res)))
        (if (string= provider "google")
            (progn
              (emacs-os-notify "Google Account" "Opening Isolated Google Sign-In"
                               "Opened Google login in isolated enclave WebView (or click Configure Client ID for native API sync)."
                               'info)
              (when (fboundp 'emacs-os-open-url)
                (emacs-os-open-url "https://accounts.google.com/")))
          (emacs-os-notify "Accounts" "Configuration needed" err 'warning)
          (message "%s (Click 'Configure Client ID' to set one.)" err))
      (setq emacs-os-auth--active-flow res)
      (emacs-os-notify "Accounts" "Browser Sign-In Opened"
                       (format "Complete %s sign-in in your browser." (capitalize provider)) 'info)
      (emacs-os-accounts-open)
      (emacs-os-auth--start-poller (alist-get 'flow_id res)))))

(defun emacs-os-oauth-login-device (provider)
  "Start RFC 8628 Device Code Flow for PROVIDER (works in pure TUI / SSH sessions)."
  (interactive (list (completing-read "Device Code sign-in with: " '("microsoft" "google") nil t)))
  (let ((res (condition-case err
                 (emacs-os-rpc "auth.oauth.start_device" `((provider . ,provider)))
               (error (list (cons 'error (error-message-string err)))))))
    (if-let ((err (alist-get 'error res)))
        (progn
          (emacs-os-notify "Accounts" "Device Login Error" err 'warning)
          (when (string-match-p "Client ID" err)
            (when (yes-or-no-p (format "Configure %s OAuth Client ID now? " (capitalize provider)))
              (emacs-os-oauth-configure provider))))
      (setq emacs-os-auth--active-flow res)
      (emacs-os-notify "Accounts"
                       (format "Code: %s" (or (alist-get 'user_code res) ""))
                       (or (alist-get 'message res) "Open verification URL and enter code.")
                       'info)
      (emacs-os-accounts-open)
      (emacs-os-auth--start-poller (alist-get 'flow_id res)))))

(defun emacs-os-auth--start-poller (flow-id)
  "Poll daemon until OAuth flow FLOW-ID completes, errors, or expires."
  (when emacs-os-auth--poll-timer (cancel-timer emacs-os-auth--poll-timer))
  (setq emacs-os-auth--poll-timer
        (run-at-time 2 2
                     (lambda ()
                       (let ((st (emacs-os-rpc-safe "auth.oauth.poll" `((flow_id . ,flow-id) (remember . t)))))
                         (when st
                           (setq emacs-os-auth--active-flow st)
                           (pcase (alist-get 'state st)
                             ("completed"
                              (cancel-timer emacs-os-auth--poll-timer)
                              (setq emacs-os-auth--poll-timer nil
                                    emacs-os-auth--active-flow nil)
                              (emacs-os-notify "Accounts" "Signed In" (or (alist-get 'message st) "Connected") 'success)
                              (when (get-buffer "*Emacs OS Accounts*") (emacs-os-accounts-open))
                              (when (fboundp 'emacs-os-dashboard-render) (emacs-os-dashboard-render)))
                             ((or "error" "expired")
                              (cancel-timer emacs-os-auth--poll-timer)
                              (setq emacs-os-auth--poll-timer nil)
                              (emacs-os-notify "Accounts" "Sign-In Failed" (or (alist-get 'message st) "Error") 'warning)
                              (when (get-buffer "*Emacs OS Accounts*") (emacs-os-accounts-open))))))))))

(defun emacs-os-oauth-disconnect (provider)
  "Disconnect PROVIDER and remove its tokens from the enclave vault."
  (interactive (list (completing-read "Disconnect provider: " '("microsoft" "google" "oidc") nil t)))
  (when (yes-or-no-p (format "Disconnect %s account and delete stored tokens? " (capitalize provider)))
    (emacs-os-rpc "auth.oauth.disconnect" `((provider . ,provider)))
    (emacs-os-notify "Accounts" "Disconnected" (capitalize provider) 'info)
    (emacs-os-accounts-open)))

(defun emacs-os-session-signin-interactive ()
  "Switch or sign into a local/ephemeral workspace enclave."
  (interactive)
  (let* ((acct (read-string "Account email or handle: " "guest@workspace"))
         (disp (read-string "Display name: " "Guest User"))
         (rem (yes-or-no-p "Remember this profile on disk (No = ephemeral, wiped on sign-out)? ")))
    (emacs-os-rpc "session.signin" `((account . ,acct) (display_name . ,disp) (remember . ,(if rem t :false))))
    (emacs-os-notify "Session" "Switched Enclave" (format "%s (%s)" disp (if rem "remembered" "ephemeral")) 'success)
    (emacs-os-accounts-open)))

(defun emacs-os-cloud-sync-all (provider)
  "Sync Mail, Calendar, Tasks, and Cloud Drive metadata from PROVIDER (`microsoft' or `google')."
  (interactive (list (completing-read "Sync cloud provider: " '("microsoft" "google") nil t)))
  (let ((rep (condition-case err
                 (emacs-os-rpc "cloud.sync_all" `((provider . ,provider)))
               (error (list (cons 'error (error-message-string err)))))))
    (if-let ((err (alist-get 'error rep)))
        (emacs-os-notify "Cloud Sync" "Sync Failed" err 'warning)
      (emacs-os-notify "Cloud Sync"
                       (format "%s Synced" (capitalize provider))
                       (format "Mail +%s · Calendar +%s · Tasks +%s · Drive %s items"
                               (alist-get 'mail_synced rep)
                               (alist-get 'calendar_synced rep)
                               (alist-get 'tasks_synced rep)
                               (alist-get 'drive_items rep))
                       'success)
      (when (fboundp 'emacs-os-dashboard-render) (emacs-os-dashboard-render)))))

(defun emacs-os-cloud-drive-open (&optional provider folder-id)
  "Browse OneDrive (Microsoft) or Google Drive (Google) inside Emacs OS."
  (interactive)
  (let* ((prov (or provider (completing-read "Cloud Drive: " '("microsoft" "google") nil t)))
         (items (condition-case err
                    (emacs-os-rpc "cloud.drive.list"
                                  `((provider . ,prov)
                                    ,@(when folder-id `((folder_id . ,folder-id)))))
                  (error (list (cons 'error (error-message-string err))))))
         (buf (get-buffer-create "*Emacs OS Cloud Drive*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (special-mode)
        (setq-local cursor-type nil)
        (emacs-os-ui-setup-buffer)
        (setq emacs-os-cloud--provider prov
              emacs-os-cloud--folder-id folder-id)
        (setq-local header-line-format nil)
        (erase-buffer)
        (insert "\n  "
                (emacs-os-svg-icon-string 'cloud (emacs-os-color 'amber) 20 "C")
                "  "
                (propertize (if (string= prov "microsoft") "OneDrive" "Google Drive") 'face 'emacs-os-title-face)
                "\n\n  ")
        (emacs-os-ui-insert-pill "Root" 'folder (lambda () (emacs-os-cloud-drive-open prov nil)))
        (insert " ")
        (emacs-os-ui-insert-pill "Upload Local File" nil
                                 (lambda ()
                                   (let* ((rel (read-string "Workspace file path to upload: "))
                                          (rname (file-name-nondirectory rel)))
                                     (emacs-os-rpc "cloud.drive.upload" `((provider . ,prov) (rel_path . ,rel) (remote_name . ,rname)))
                                     (emacs-os-notify "Cloud Drive" "Uploaded" rname 'success)
                                     (emacs-os-cloud-drive-open prov folder-id)))
                                 t)
        (insert " ")
        (emacs-os-ui-insert-pill "Accounts" 'user #'emacs-os-accounts-open)
        (insert "\n\n")
        (if (and (consp items) (alist-get 'error items))
            (insert "  " (propertize (format "%s\n" (alist-get 'error items)) 'face 'emacs-os-warning-face))
          (dolist (it (append items nil))
            (let ((id (alist-get 'id it))
                  (name (alist-get 'name it))
                  (dirp (alist-get 'is_folder it))
                  (sz (or (alist-get 'size it) 0)))
              (insert "  " (emacs-os-svg-icon-string (if dirp 'folder 'file) (emacs-os-color (if dirp 'accent 'muted)) 16 (if dirp "▸" "·")) "  ")
              (insert-text-button
               (truncate-string-to-width name 40 nil nil "…")
               'face (if dirp '(:weight semi-bold) 'default)
               'follow-link t
               'action (lambda (_)
                         (if dirp
                             (emacs-os-cloud-drive-open prov id)
                           (let ((dst (read-string "Download to workspace path: " name)))
                             (emacs-os-rpc "cloud.drive.download" `((provider . ,prov) (item_id . ,id) (dest_rel . ,dst)))
                             (emacs-os-notify "Cloud Drive" "Downloaded" dst 'success)))))
              (insert (propertize " " 'display '(space :align-to 48))
                      (propertize (if dirp "Folder" (format "%d B" sz)) 'face 'emacs-os-muted-face)
                      "\n"))))
        (goto-char (point-min))))
    (emacs-os-ui-register-responsive "*Emacs OS Accounts*" #'emacs-os-accounts-open)
    (switch-to-buffer buf)
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))

(provide 'emacs-os-accounts)
;;; emacs-os-accounts.el ends here
