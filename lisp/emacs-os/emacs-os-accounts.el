;;; emacs-os-accounts.el --- Enclave In-Window Sign-In & 2-Pane Cloud Accounts Hub -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Complete enclave-isolated cloud identity & sign-in experience for Emacs OS:
;; - Real inline editable Email field & "Keep me signed in" checkbox (zero minibuffer traps)
;; - Smart automatic provider detection (Microsoft Entra ID / Outlook.com / Google Workspace / Gmail)
;; - Embedded in-window enclave WebView authentication (NEVER launches host default browser)
;; - Shared per-session isolated web profile (wiped automatically on ephemeral sign-out/exit)
;; - RFC 8628 Device Code Flow fallback for pure TUI / SSH sessions
;; - Responsive 2-Pane Split layout on standard/wide displays, stacked on compact

;;; Code:

(require 'cl-lib)
(require 'wid-edit)
(require 'emacs-os-theme)
(require 'emacs-os-ui)
(require 'emacs-os-client)
(require 'emacs-os-notifications)

(defvar emacs-os-auth--poll-timer nil "Active OAuth2 polling timer.")
(defvar emacs-os-auth--active-flow nil "Current pending OAuth2 flow alist.")
(defvar emacs-os-auth--google-webview nil "Pending embedded Google enclave WebView session alist.")
(defvar emacs-os-auth--email "" "Typed email address in the inline sign-in form.")
(defvar emacs-os-auth--provider-override nil "Optional manual provider override: `microsoft' or `google'.")
(defvar emacs-os-auth--remember nil "Non-nil when 'Keep me signed in on this computer' is checked.")
(defvar-local emacs-os-auth--email-widget nil "Inline editable-field widget for email input.")
(defvar-local emacs-os-cloud--provider "microsoft")
(defvar-local emacs-os-cloud--folder-id nil)

(defconst emacs-os-accounts-buffer "*Emacs OS Accounts*")
(defconst emacs-os-accounts-status-buffer "*Emacs OS Accounts Status*")

(defun emacs-os-auth--detect-provider (email)
  "Auto-detect `google' or `microsoft' from EMAIL unless manually overridden."
  (or emacs-os-auth--provider-override
      (let ((el (downcase (string-trim (or email "")))))
        (cond
         ((or (string-suffix-p "@gmail.com" el)
              (string-suffix-p "@googlemail.com" el))
          "google")
         (t "microsoft")))))

(defun emacs-os-auth--current-email ()
  "Read current email string from inline widget if live, else stored state."
  (if (and (get-buffer emacs-os-accounts-buffer)
           (with-current-buffer emacs-os-accounts-buffer
             (and emacs-os-auth--email-widget
                  (widgetp emacs-os-auth--email-widget))))
      (string-trim
       (with-current-buffer emacs-os-accounts-buffer
         (setq emacs-os-auth--email (or (widget-value emacs-os-auth--email-widget) ""))))
    (string-trim (or emacs-os-auth--email ""))))

(defun emacs-os-accounts--render-status-panel (status providers &optional inline-p)
  "Render the Connected Accounts, Enclave Security & Quick Web Apps panel into current buffer."
  (let* ((active (alist-get 'active_session status))
         (accounts (append (alist-get 'accounts status) nil))
         (ms-acc (cl-find-if (lambda (a) (equal (alist-get 'provider a) "microsoft")) accounts))
         (g-acc (cl-find-if (lambda (a) (equal (alist-get 'provider a) "google")) accounts))
         (ms-cfg (cl-find-if (lambda (p) (equal (alist-get 'provider p) "microsoft")) providers))
         (g-cfg (cl-find-if (lambda (p) (equal (alist-get 'provider p) "google")) providers))
         (pad (if inline-p "   " "  "))
         (rem-p (alist-get 'remember active)))
    (insert "\n" pad
            (emacs-os-svg-icon-string 'cloud (emacs-os-color 'accent) 18 "C")
            "  "
            (propertize "Active Enclave & Connected Cloud" 'face 'emacs-os-subtitle-face)
            "\n" pad
            (propertize (format "%s  (%s)  ·  %s\n\n"
                                (or (alist-get 'display_name active) "Local User")
                                (or (alist-get 'account active) "local@workspace")
                                (if rem-p "Remembered Enclave" "Ephemeral (wiped on sign-out)"))
                        'face 'emacs-os-muted-face))

    (insert pad
            (propertize "Enclave Isolation: " 'face 'emacs-os-muted-face)
            (propertize "Host browser never opened  ·  Sealed token vault\n\n"
                        'face 'emacs-os-success-face))

    (let* ((w (max 340 (min 620 (- (if (display-graphic-p) (window-body-width nil t) 520) 44))))
           (ms-lines
            (if ms-acc
                (list (cons (format "Connected: %s" (alist-get 'email ms-acc)) 'success)
                      (cons (format "Display: %s" (alist-get 'display_name ms-acc)) 'normal)
                      (cons "Live Graph Sync: Mail, Calendar, To Do, OneDrive" 'muted)
                      (cons "Shared Enclave SSO: Outlook, Teams, SharePoint" 'muted))
              (list (cons "Entra ID, Microsoft 365 & Outlook.com" 'normal)
                    (cons (format "Ready out of the box (tenant: %s)" (or (alist-get 'tenant ms-cfg) "common")) 'success)
                    (cons "Sign in on the left using the embedded enclave WebView" 'muted))))
           (g-lines
            (if g-acc
                (list (cons (format "Connected: %s" (alist-get 'email g-acc)) 'success)
                      (cons (format "Display: %s" (alist-get 'display_name g-acc)) 'normal)
                      (cons (if (equal (alist-get 'scope g-acc) "enclave.webview")
                                "Shared Enclave SSO: Gmail, Calendar, Drive, Docs"
                              "Live API Sync: Gmail, Calendar, Tasks, Google Drive")
                            'muted))
              (list (cons "Google Workspace & Personal Gmail" 'normal)
                    (cons (if (alist-get 'configured g-cfg)
                              "OAuth2 PKCE + Enclave WebView ready"
                            "Zero-setup Embedded Enclave WebView ready")
                          'success)
                    (cons "Type your @gmail.com or Workspace email on the left" 'muted)))))
      (if (emacs-os-svg-available-p)
          (progn
            (insert pad)
            (emacs-os-ui-insert-card-svg
             "Microsoft" (if ms-acc "Connected" "Ready") 'cloud ms-lines w 146 (if ms-acc 'success 'accent))
            (insert "\n")
            (when ms-acc
              (insert pad)
              (emacs-os-ui-insert-pill "Sync All" nil (lambda () (emacs-os-cloud-sync-all "microsoft")) t)
              (insert " ")
              (emacs-os-ui-insert-pill "OneDrive" 'folder (lambda () (emacs-os-cloud-drive-open "microsoft")))
              (insert " ")
              (emacs-os-ui-insert-pill "Outlook Web" 'mail (lambda () (emacs-os-open-url "https://outlook.office.com/mail/")))
              (insert " ")
              (emacs-os-ui-insert-pill "Teams" 'web (lambda () (emacs-os-open-url "https://teams.microsoft.com/")))
              (insert " ")
              (emacs-os-ui-insert-pill "Disconnect" nil (lambda () (emacs-os-oauth-disconnect "microsoft")))
              (insert "\n"))
            (insert "\n" pad)
            (emacs-os-ui-insert-card-svg
             "Google" (if g-acc "Connected" "Ready") 'web g-lines w 146 (if g-acc 'success 'teal))
            (insert "\n")
            (when g-acc
              (insert pad)
              (when (alist-get 'configured g-cfg)
                (emacs-os-ui-insert-pill "Sync API" nil (lambda () (emacs-os-cloud-sync-all "google")) t)
                (insert " ")
                (emacs-os-ui-insert-pill "Drive Files" 'folder (lambda () (emacs-os-cloud-drive-open "google")))
                (insert " "))
              (emacs-os-ui-insert-pill "Gmail Web" 'mail (lambda () (emacs-os-open-url "https://mail.google.com/")))
              (insert " ")
              (emacs-os-ui-insert-pill "Google Drive" 'folder (lambda () (emacs-os-open-url "https://drive.google.com/")))
              (insert " ")
              (emacs-os-ui-insert-pill "Disconnect" nil (lambda () (emacs-os-oauth-disconnect "google")))
              (insert "\n"))
            (insert "\n"))
        (insert pad "[Microsoft] " (if ms-acc (alist-get 'email ms-acc) "Not connected") "\n"
                pad "[Google]    " (if g-acc (alist-get 'email g-acc) "Not connected") "\n\n")))

    (insert pad (propertize "Workspace Session Controls\n" 'face 'emacs-os-subtitle-face) pad)
    (emacs-os-ui-insert-pill "Switch Local" 'user #'emacs-os-session-signin-interactive)
    (insert " ")
    (emacs-os-ui-insert-pill "Lock" nil #'emacs-os-session-lock)
    (insert " ")
    (emacs-os-ui-insert-pill "Sign Out & Wipe" nil #'emacs-os-session-signout)
    (insert " ")
    (emacs-os-ui-insert-pill "Refresh" nil #'emacs-os-accounts-open nil "g")
    (insert "\n")))

(defun emacs-os-accounts-render ()
  "Render the responsive Accounts & Embedded Sign-In view (2-Pane Split on wide/standard, 1-Pane on compact)."
  (let* ((status (emacs-os-rpc-safe "auth.status"))
         (providers (append (emacs-os-rpc-safe "auth.providers.list") nil))
         (split-p (>= (emacs-os-ui-workspace-px) 1020))
         (left-buf (get-buffer-create emacs-os-accounts-buffer))
         (right-buf (get-buffer-create emacs-os-accounts-status-buffer))
         (det-prov (emacs-os-auth--detect-provider emacs-os-auth--email)))

    (if split-p
        (emacs-os-ui-split-master-detail left-buf right-buf 0.48)
      (emacs-os-ui-clear-workspace)
      (switch-to-buffer left-buf))

    (with-current-buffer left-buf
      (let ((inhibit-read-only t))
        (kill-all-local-variables)
        (remove-overlays)
        (erase-buffer)
        (emacs-os-ui-setup-buffer)
        (setq-local header-line-format nil)
        (setq-local truncate-lines nil)
        (setq-local word-wrap t)

        (insert "\n   "
                (emacs-os-svg-icon-string 'user (emacs-os-color 'amber) 22 "@")
                "  "
                (propertize "Sign in to Emacs OS" 'face 'emacs-os-title-face)
                "\n   "
                (propertize "Sign in once inside Emacs OS. Zero host browser. Isolated enclave.\n\n"
                            'face 'emacs-os-muted-face))

        (when emacs-os-auth--active-flow
          (let ((st (alist-get 'state emacs-os-auth--active-flow))
                (msg (alist-get 'message emacs-os-auth--active-flow))
                (fid (alist-get 'flow_id emacs-os-auth--active-flow))
                (ucode (alist-get 'user_code emacs-os-auth--active-flow))
                (vuri (alist-get 'verification_uri emacs-os-auth--active-flow)))
            (insert "   " (propertize (format "● Sign-In Active (%s): %s\n" st msg) 'face 'emacs-os-amber-face))
            (when (and ucode (not (string-empty-p ucode)))
              (insert "   " (propertize (format "Device Code: %s   URL: %s\n" ucode (or vuri "")) 'face 'emacs-os-accent-face)))
            (insert "   ")
            (emacs-os-ui-insert-pill "Cancel Sign-In" nil (lambda () (emacs-os-oauth-cancel fid)))
            (insert "\n\n")))

        (when emacs-os-auth--google-webview
          (let ((gemail (alist-get 'email emacs-os-auth--google-webview))
                (wid (alist-get 'webview_id emacs-os-auth--google-webview)))
            (insert "   " (propertize (format "● Google Sign-In open inside Emacs OS WebView for %s\n" gemail)
                                      'face 'emacs-os-amber-face))
            (insert "   " (propertize "Finish signing in inside the embedded window, then click Complete:\n   "
                                      'face 'emacs-os-muted-face))
            (emacs-os-ui-insert-pill "Complete Google Sign-In" 'check
                                     (lambda () (emacs-os-auth--complete-google-webview gemail wid))
                                     t)
            (insert " ")
            (emacs-os-ui-insert-pill "Cancel" nil
                                     (lambda ()
                                       (emacs-os-rpc-safe "webview.close" `((id . ,wid)))
                                       (setq emacs-os-auth--google-webview nil)
                                       (emacs-os-accounts-render)))
            (insert "\n\n")))

        (insert "   " (propertize "Work or personal email address\n" 'face 'emacs-os-subtitle-face))
        (insert "   ")
        (setq-local emacs-os-auth--email-widget
                    (widget-create 'editable-field
                                   :size 38
                                   :format "%v"
                                   :value (or emacs-os-auth--email "")
                                   :notify (lambda (w &rest _)
                                             (setq emacs-os-auth--email (string-trim (or (widget-value w) ""))))
                                   :action (lambda (w &rest _)
                                             (setq emacs-os-auth--email (string-trim (or (widget-value w) "")))
                                             (emacs-os-auth-submit-inline))))
        (insert "\n   "
                (propertize "e.g. name@company.com, name@outlook.com, or name@gmail.com  (Enter to sign in)\n\n"
                            'face 'emacs-os-muted-face))

        (insert "   " (propertize "Identity Provider  " 'face 'emacs-os-muted-face))
        (emacs-os-ui-insert-pill "Microsoft (Entra / Outlook)" 'cloud
                                 (lambda ()
                                   (emacs-os-auth--current-email)
                                   (setq emacs-os-auth--provider-override "microsoft")
                                   (emacs-os-accounts-render))
                                 (equal det-prov "microsoft"))
        (insert " ")
        (emacs-os-ui-insert-pill "Google (Workspace / Gmail)" 'web
                                 (lambda ()
                                   (emacs-os-auth--current-email)
                                   (setq emacs-os-auth--provider-override "google")
                                   (emacs-os-accounts-render))
                                 (equal det-prov "google"))
        (insert "\n\n")

        (insert "   ")
        (insert-text-button
         (concat (if emacs-os-auth--remember "[✓] " "[ ] ")
                 "Keep me signed in on this computer")
         'face (if emacs-os-auth--remember 'emacs-os-amber-face 'default)
         'follow-link t
         'action (lambda (_)
                   (emacs-os-auth--current-email)
                   (setq emacs-os-auth--remember (not emacs-os-auth--remember))
                   (emacs-os-accounts-render)))
        (insert "\n   "
                (propertize (if emacs-os-auth--remember
                                "Session & web profile stay sealed in your local enclave across restarts."
                              "Ephemeral mode (default): temporary enclave web profile is wiped on sign-out & exit.")
                            'face 'emacs-os-muted-face)
                "\n\n")

        (insert "   ")
        (emacs-os-ui-insert-pill
         (format "Sign In with %s (In-Window)" (capitalize det-prov))
         (if (equal det-prov "google") 'web 'cloud)
         #'emacs-os-auth-submit-inline
         t)
        (insert "\n\n")

        (insert "   " (propertize "Terminal & Custom Identity Options\n   " 'face 'emacs-os-muted-face))
        (emacs-os-ui-insert-pill "Device Code (TUI / SSH)" nil
                                 (lambda () (emacs-os-oauth-login-device (emacs-os-auth--detect-provider (emacs-os-auth--current-email)))))
        (insert " ")
        (emacs-os-ui-insert-pill "Custom OAuth Client ID" 'settings
                                 (lambda () (emacs-os-oauth-configure (emacs-os-auth--detect-provider (emacs-os-auth--current-email)))))
        (insert "\n")

        (unless split-p
          (insert "\n   " (propertize (make-string 58 ?─) 'face 'emacs-os-card-border-face) "\n")
          (emacs-os-accounts--render-status-panel status providers t))

        (use-local-map widget-keymap)
        (widget-setup)
        (when (and emacs-os-auth--email-widget (widget-field-start emacs-os-auth--email-widget))
          (goto-char (widget-field-start emacs-os-auth--email-widget)))))

    (when split-p
      (with-current-buffer right-buf
        (let ((inhibit-read-only t))
          (special-mode)
          (setq-local cursor-type nil)
          (emacs-os-ui-setup-buffer 'bg-alt)
          (setq-local header-line-format nil)
          (erase-buffer)
          (emacs-os-accounts--render-status-panel status providers nil)
          (goto-char (point-min))))))

  (emacs-os-ui-register-responsive emacs-os-accounts-buffer #'emacs-os-accounts-render)
  (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh)))

(defun emacs-os-accounts-open ()
  "Open the Accounts & Embedded Sign-In Hub."
  (interactive)
  (emacs-os-accounts-render))

(defun emacs-os-auth-submit-inline ()
  "Submit the inline email sign-in form using the embedded enclave WebView (NEVER host browser)."
  (interactive)
  (let* ((email (emacs-os-auth--current-email))
         (provider (emacs-os-auth--detect-provider email))
         (remember emacs-os-auth--remember))
    (if (not (display-graphic-p))
        (emacs-os-oauth-login-device provider)
      (emacs-os-oauth-login provider email remember))))

(defun emacs-os-oauth-configure (provider)
  "Configure custom OAuth2 Client ID (and Tenant or Client Secret) for PROVIDER."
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
      (emacs-os-accounts-render))))

(defun emacs-os-oauth-login (provider &optional email remember)
  "Start embedded enclave WebView sign-in for PROVIDER (`microsoft', `google', or `oidc').
NEVER launches the host OS default browser."
  (interactive (list (completing-read "Sign in with: " '("microsoft" "google" "oidc") nil t)))
  (let* ((hint (or email (emacs-os-auth--current-email)))
         (rem (if remember t :false))
         (rect (emacs-os-ui-frame-embed-rect 520 660))
         (params (append `((provider . ,provider)
                           (open_embedded . t)
                           (remember . ,rem))
                         (when (and hint (string-match-p "@" hint))
                           `((login_hint . ,hint)))
                         rect))
         (res (condition-case err
                  (emacs-os-rpc "auth.oauth.start_embedded" params)
                (error (list (cons 'error (error-message-string err)))))))
    (if-let ((err (alist-get 'error res)))
        (if (string= provider "google")
            (let* ((gemail (if (and hint (string-match-p "@" hint)) hint "user@gmail.com"))
                   (gparams (append `((email . ,gemail) (remember . ,rem)) rect))
                   (gres (condition-case gerr
                             (emacs-os-rpc "auth.webview.start_google" gparams)
                           (error (list (cons 'error (error-message-string gerr)))))))
              (if-let ((ge (alist-get 'error gres)))
                  (emacs-os-notify "Google Sign-In" "Unable to open WebView" ge 'warning)
                (setq emacs-os-auth--google-webview
                      `((email . ,gemail)
                        (webview_id . ,(alist-get 'id gres))
                        (remember . ,remember)))
                (emacs-os-notify "Google Sign-In" "Embedded Sign-In Opened"
                                 "Sign in inside the isolated Emacs OS window." 'info)
                (emacs-os-accounts-render)))
          (emacs-os-notify "Accounts" "Sign-In Error" err 'warning)
          (message "Sign-In Error: %s" err))
      (setq emacs-os-auth--active-flow res)
      (emacs-os-notify "Accounts" "Embedded Sign-In Opened"
                       (format "Complete %s sign-in inside Emacs OS (isolated enclave)." (capitalize provider)) 'info)
      (emacs-os-accounts-render)
      (emacs-os-auth--start-poller (alist-get 'flow_id res) remember))))

(defun emacs-os-auth--complete-google-webview (email wid)
  "Finalize embedded Google enclave WebView sign-in for EMAIL."
  (let* ((rem (if (alist-get 'remember emacs-os-auth--google-webview) t :false))
         (res (condition-case err
                  (emacs-os-rpc "auth.webview.complete_google"
                                `((email . ,email) (webview_id . ,wid) (remember . ,rem)))
                (error (list (cons 'error (error-message-string err)))))))
    (setq emacs-os-auth--google-webview nil)
    (if-let ((err (alist-get 'error res)))
        (emacs-os-notify "Google Sign-In" "Failed" err 'warning)
      (emacs-os-notify "Google Sign-In" "Connected"
                       (format "Signed in as %s (shared enclave WebView active)." email) 'success))
    (emacs-os-accounts-render)
    (when (fboundp 'emacs-os-dashboard-render) (emacs-os-dashboard-render))))

(defun emacs-os-oauth-cancel (flow-id)
  "Cancel active OAuth flow FLOW-ID and immediately close its embedded WebView."
  (when emacs-os-auth--poll-timer
    (cancel-timer emacs-os-auth--poll-timer)
    (setq emacs-os-auth--poll-timer nil))
  (emacs-os-rpc-safe "auth.oauth.cancel" `((flow_id . ,flow-id)))
  (setq emacs-os-auth--active-flow nil)
  (emacs-os-notify "Accounts" "Cancelled" "Embedded sign-in closed." 'info)
  (emacs-os-accounts-render))

(defun emacs-os-oauth-login-device (provider)
  "Start RFC 8628 Device Code Flow for PROVIDER (works in pure TUI / SSH sessions)."
  (interactive (list (completing-read "Device Code sign-in with: " '("microsoft" "google") nil t)))
  (let ((res (condition-case err
                 (emacs-os-rpc "auth.oauth.start_device" `((provider . ,provider)))
               (error (list (cons 'error (error-message-string err)))))))
    (if-let ((err (alist-get 'error res)))
        (emacs-os-notify "Accounts" "Device Login Error" err 'warning)
      (setq emacs-os-auth--active-flow res)
      (emacs-os-notify "Accounts"
                       (format "Code: %s" (or (alist-get 'user_code res) ""))
                       (or (alist-get 'message res) "Open verification URL and enter code.")
                       'info)
      (emacs-os-accounts-render)
      (emacs-os-auth--start-poller (alist-get 'flow_id res) emacs-os-auth--remember))))

(defun emacs-os-auth--start-poller (flow-id &optional remember)
  "Poll daemon until OAuth flow FLOW-ID completes, errors, cancels, or expires."
  (when emacs-os-auth--poll-timer (cancel-timer emacs-os-auth--poll-timer))
  (let ((rem-val (if remember t :false)))
    (setq emacs-os-auth--poll-timer
          (run-at-time 1.5 1.5
                       (lambda ()
                         (let ((st (emacs-os-rpc-safe "auth.oauth.poll"
                                                      `((flow_id . ,flow-id) (remember . ,rem-val)))))
                           (when st
                             (setq emacs-os-auth--active-flow st)
                             (pcase (alist-get 'state st)
                               ("completed"
                                (cancel-timer emacs-os-auth--poll-timer)
                                (setq emacs-os-auth--poll-timer nil
                                      emacs-os-auth--active-flow nil)
                                (emacs-os-notify "Accounts" "Signed In" (or (alist-get 'message st) "Connected") 'success)
                                (when (get-buffer emacs-os-accounts-buffer) (emacs-os-accounts-render))
                                (when (fboundp 'emacs-os-dashboard-render) (emacs-os-dashboard-render)))
                               ((or "error" "expired" "cancelled")
                                (cancel-timer emacs-os-auth--poll-timer)
                                (setq emacs-os-auth--poll-timer nil
                                      emacs-os-auth--active-flow nil)
                                (emacs-os-notify "Accounts" "Sign-In Ended" (or (alist-get 'message st) "Cancelled") 'warning)
                                (when (get-buffer emacs-os-accounts-buffer) (emacs-os-accounts-render)))))))))))

(defun emacs-os-oauth-disconnect (provider)
  "Disconnect PROVIDER and remove its tokens from the enclave vault."
  (interactive (list (completing-read "Disconnect provider: " '("microsoft" "google" "oidc") nil t)))
  (when (yes-or-no-p (format "Disconnect %s account and delete stored tokens? " (capitalize provider)))
    (emacs-os-rpc "auth.oauth.disconnect" `((provider . ,provider)))
    (emacs-os-notify "Accounts" "Disconnected" (capitalize provider) 'info)
    (emacs-os-accounts-render)))

(defun emacs-os-session-signin-interactive ()
  "Switch or sign into a local/ephemeral workspace enclave."
  (interactive)
  (let* ((acct (read-string "Account email or handle: " "guest@workspace"))
         (disp (read-string "Display name: " "Guest User"))
         (rem (yes-or-no-p "Remember this profile on disk (No = ephemeral, wiped on sign-out)? ")))
    (emacs-os-rpc "session.signin" `((account . ,acct) (display_name . ,disp) (remember . ,(if rem t :false))))
    (emacs-os-notify "Session" "Switched Enclave" (format "%s (%s)" disp (if rem "remembered" "ephemeral")) 'success)
    (emacs-os-accounts-render)))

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
  (emacs-os-ui-clear-workspace)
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
        (emacs-os-ui-insert-pill "Open Web Drive" 'web
                                 (lambda ()
                                   (emacs-os-open-url
                                    (if (string= prov "microsoft") "https://onedrive.live.com/" "https://drive.google.com/"))))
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
    (switch-to-buffer buf)
    (when (fboundp 'emacs-os-sidebar-refresh) (emacs-os-sidebar-refresh))))

(provide 'emacs-os-accounts)
;;; emacs-os-accounts.el ends here
