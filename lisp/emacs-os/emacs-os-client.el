;;; emacs-os-client.el --- Authenticated JSON-RPC client for emacs-os-daemon -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Manages the embedded zero-dependency Rust daemon lifecycle and sends
;; authenticated loopback JSON-RPC 2.0 requests using the per-launch token.

;;; Code:

(require 'cl-lib)
(require 'json)

(defvar emacs-os-daemon-process nil "Running daemon subprocess.")
(defvar emacs-os-daemon-port nil "Loopback port reported by daemon handshake.")
(defvar emacs-os-daemon-token nil "Per-launch 256-bit auth token.")
(defvar emacs-os-daemon-version nil "Version reported by daemon.")
(defvar emacs-os-rpc-seq 0 "Monotonic JSON-RPC request counter.")

(defun emacs-os--find-daemon-binary ()
  "Locate the bundled or local `emacs-os-daemon' executable."
  (let* ((ext (if (eq system-type 'windows-nt) ".exe" ""))
         (name (concat "emacs-os-daemon" ext))
         (env-bin (getenv "EMACS_OS_DAEMON_BIN"))
         (root (getenv "EMACS_OS_ROOT"))
         (candidates
          (delq nil
                (list env-bin
                      (and root (expand-file-name (concat "bin/" name) root))
                      (and root (expand-file-name name root))
                      (expand-file-name name invocation-directory)
                      (expand-file-name (concat "../emacs-os/target/release/" name) invocation-directory)
                      (expand-file-name (concat "../emacs-os/target/debug/" name) invocation-directory)
                      (executable-find name)))))
    (cl-find-if (lambda (p) (and p (file-executable-p p))) candidates)))

(defun emacs-os-daemon-start ()
  "Start `emacs-os-daemon' if not running and read its JSON handshake."
  (interactive)
  (cond
   ((and emacs-os-daemon-process (process-live-p emacs-os-daemon-process))
    t)
   (t
    (let ((bin (emacs-os--find-daemon-binary)))
      (when bin
        (let* ((buf (get-buffer-create " *emacs-os-daemon*"))
               (data-dir (getenv "EMACS_OS_DATA"))
               (args (append (list "--parent-pid" (number-to-string (emacs-pid)))
                             (when (and data-dir (not (string-empty-p data-dir)))
                               (list "--data-dir" data-dir)))))
          (with-current-buffer buf (erase-buffer))
          (setq emacs-os-daemon-port nil
                emacs-os-daemon-token nil)
          (setq emacs-os-daemon-process
                (apply #'start-process "emacs-os-daemon" buf bin args))
          (set-process-query-on-exit-flag emacs-os-daemon-process nil)
          ;; Wait up to 3 seconds for single-line JSON handshake on stdout.
          (let ((deadline (+ (float-time) 3.0))
                (parsed nil))
            (while (and (not parsed) (< (float-time) deadline)
                        (process-live-p emacs-os-daemon-process))
              (accept-process-output emacs-os-daemon-process 0.05)
              (with-current-buffer buf
                (goto-char (point-min))
                (when (re-search-forward "^\\({.*}\\)$" nil t)
                  (let ((obj (ignore-errors
                               (json-parse-string (match-string 1) :object-type 'alist))))
                    (when (and obj (alist-get 'port obj) (alist-get 'token obj))
                      (setq emacs-os-daemon-port (alist-get 'port obj)
                            emacs-os-daemon-token (alist-get 'token obj)
                            emacs-os-daemon-version (alist-get 'version obj)
                            parsed t))))))
            parsed)))))))

(defun emacs-os-daemon-stop ()
  "Cleanly terminate the background daemon."
  (interactive)
  (when (and emacs-os-daemon-process (process-live-p emacs-os-daemon-process))
    (delete-process emacs-os-daemon-process))
  (setq emacs-os-daemon-process nil
        emacs-os-daemon-port nil
        emacs-os-daemon-token nil))

(defun emacs-os-daemon-ready-p ()
  "Return non-nil when the authenticated loopback daemon is active."
  (and emacs-os-daemon-process
       (process-live-p emacs-os-daemon-process)
       emacs-os-daemon-port
       emacs-os-daemon-token))

(defun emacs-os-rpc (method &optional params)
  "Call JSON-RPC METHOD with PARAMS alist over a direct loopback TCP socket.
Avoids `url.el' proxy and Windows keep-alive stalls; round-trip is <2ms."
  (unless (emacs-os-daemon-ready-p)
    (unless (emacs-os-daemon-start)
      (error "Emacs OS daemon is unavailable")))
  (setq emacs-os-rpc-seq (1+ emacs-os-rpc-seq))
  (let* ((payload (encode-coding-string
                   (json-serialize
                    `((jsonrpc . "2.0")
                      (id . ,emacs-os-rpc-seq)
                      (method . ,method)
                      (params . ,(or params (make-hash-table)))))
                   'utf-8))
         (req (format (concat "POST /rpc HTTP/1.1\r\n"
                              "Host: 127.0.0.1:%d\r\n"
                              "Content-Type: application/json; charset=utf-8\r\n"
                              "X-EmacsOS-Token: %s\r\n"
                              "Content-Length: %d\r\n"
                              "Connection: close\r\n\r\n")
                      emacs-os-daemon-port
                      emacs-os-daemon-token
                      (length payload)))
         (resp-buf (generate-new-buffer " *emacs-os-rpc*"))
         (proc nil))
    (unwind-protect
        (progn
          (with-current-buffer resp-buf
            (set-buffer-multibyte nil))
          (setq proc (make-network-process
                      :name "emacs-os-rpc"
                      :buffer resp-buf
                      :host "127.0.0.1"
                      :service emacs-os-daemon-port
                      :coding 'binary
                      :sentinel #'ignore
                      :noquery t))
          (process-send-string proc (concat req payload))
          (let ((deadline (+ (float-time) 3.0)))
            (while (and (memq (process-status proc) '(open run))
                        (< (float-time) deadline))
              (accept-process-output proc 0.02)))
          (with-current-buffer resp-buf
            (goto-char (point-min))
            (if (re-search-forward "\r?\n\r?\n" nil t)
                (let* ((raw (decode-coding-string
                             (buffer-substring-no-properties (point) (point-max))
                             'utf-8))
                       (obj (json-parse-string raw :object-type 'alist :array-type 'list :null-object nil :false-object nil)))
                  (if-let ((err (alist-get 'error obj)))
                      (error "RPC error %s: %s"
                             (alist-get 'code err)
                             (alist-get 'message err))
                    (alist-get 'result obj)))
              (error "Malformed HTTP response from daemon"))))
      (when (and proc (process-live-p proc))
        (delete-process proc))
      (when (buffer-live-p resp-buf)
        (kill-buffer resp-buf)))))

(defun emacs-os-rpc-safe (method &optional params fallback)
  "Call `emacs-os-rpc' and return FALLBACK on failure."
  (condition-case nil
      (emacs-os-rpc method params)
    (error fallback)))

(add-hook 'kill-emacs-hook #'emacs-os-daemon-stop)

(provide 'emacs-os-client)
;;; emacs-os-client.el ends here
