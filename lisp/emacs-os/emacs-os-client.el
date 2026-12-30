;;; emacs-os-client.el --- JSON-RPC client for the Emacs OS service -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Starts `emacs-os-daemon' and talks to it over a loopback socket with the
;; token it hands out at start.
;;
;; `emacs-os-rpc' waits for the answer and signals `emacs-os-rpc-error' when
;; there is none; it is for local data, which takes milliseconds.  Anything
;; that waits for a server on the Internet goes through `emacs-os-rpc-async',
;; so that Emacs stays usable meanwhile.

;;; Code:

(require 'cl-lib)
(require 'json)

(defvar emacs-os-daemon-process nil "Running service process.")
(defvar emacs-os-daemon-port nil "Loopback port of the service.")
(defvar emacs-os-daemon-token nil "Token that authenticates requests.")
(defvar emacs-os-daemon-version nil "Version the service reported.")
(defvar emacs-os-rpc-seq 0 "Request counter.")

(defvar emacs-os-rpc-timeout 20
  "Seconds to wait for the answer to a request about local data.")

(define-error 'emacs-os-rpc-error "The Emacs OS service")
(define-error 'emacs-os-locked "The workspace is locked" 'emacs-os-rpc-error)

(defun emacs-os--find-daemon-binary ()
  "Locate the bundled or local `emacs-os-daemon' executable."
  (let* ((name (concat "emacs-os-daemon" (if (eq system-type 'windows-nt) ".exe" "")))
         (root (getenv "EMACS_OS_ROOT")))
    (cl-find-if
     (lambda (p) (and p (file-executable-p p) (not (file-directory-p p))))
     (list (getenv "EMACS_OS_DAEMON_BIN")
           (and root (expand-file-name (concat "bin/" name) root))
           (and root (expand-file-name name root))
           (expand-file-name name invocation-directory)
           (expand-file-name (concat "../emacs-os/target/release/" name) invocation-directory)
           (expand-file-name (concat "../emacs-os/target/debug/" name) invocation-directory)
           (executable-find name)))))

(defun emacs-os-daemon-start ()
  "Start the service if it is not running.  Return non-nil if it runs."
  (interactive)
  (or (emacs-os-daemon-ready-p)
      (when-let* ((bin (emacs-os--find-daemon-binary)))
        (let* ((buf (get-buffer-create " *emacs-os-daemon*"))
               (data-dir (getenv "EMACS_OS_DATA"))
               (process-connection-type nil)
               (proc nil)
               (deadline (+ (float-time) 15.0)))
          (emacs-os-daemon-stop)
          (with-current-buffer buf (erase-buffer))
          (setq proc (make-process
                      :name "emacs-os-daemon" :buffer buf :noquery t
                      :coding 'utf-8 :sentinel #'ignore
                      :stderr (get-buffer-create " *emacs-os-daemon-errors*")
                      :command `(,bin "--parent-pid" ,(number-to-string (emacs-pid))
                                      ,@(when (and data-dir (not (string-empty-p data-dir)))
                                          (list "--data-dir" data-dir))))
                emacs-os-daemon-process proc)
          (when-let* ((err (get-buffer-process " *emacs-os-daemon-errors*")))
            (set-process-query-on-exit-flag err nil))
          ;; It prints one line of JSON as soon as it accepts connections.
          (while (and (not emacs-os-daemon-port)
                      (process-live-p proc)
                      (< (float-time) deadline))
            (accept-process-output proc 0.05)
            (with-current-buffer buf
              (goto-char (point-min))
              (when (re-search-forward "^{.*}$" nil t)
                (let ((hello (ignore-errors
                               (json-parse-string (match-string 0) :object-type 'alist))))
                  (setq emacs-os-daemon-port (alist-get 'port hello)
                        emacs-os-daemon-token (alist-get 'token hello)
                        emacs-os-daemon-version (alist-get 'version hello))))))
          (emacs-os-daemon-ready-p)))))

(defun emacs-os-daemon-stop ()
  "Stop the service.
At the end of its input it closes the web windows and wipes what they stored."
  (interactive)
  (when (process-live-p emacs-os-daemon-process)
    (let ((deadline (+ (float-time) 3.0)))
      (ignore-errors (process-send-eof emacs-os-daemon-process))
      (while (and (process-live-p emacs-os-daemon-process) (< (float-time) deadline))
        (accept-process-output emacs-os-daemon-process 0.05)))
    (delete-process emacs-os-daemon-process))
  (setq emacs-os-daemon-process nil
        emacs-os-daemon-port nil
        emacs-os-daemon-token nil))

(defun emacs-os-daemon-ready-p ()
  "Return non-nil when the service is running."
  (and (process-live-p emacs-os-daemon-process)
       emacs-os-daemon-port
       emacs-os-daemon-token
       t))

(defun emacs-os-rpc--send (method params sentinel)
  "Send a request for METHOD with PARAMS.  Return the connection.
SENTINEL is its sentinel; the answer accumulates in its buffer."
  (unless (or (emacs-os-daemon-ready-p) (emacs-os-daemon-start))
    (signal 'emacs-os-rpc-error '("did not start")))
  (let* ((payload (json-serialize
                   `((jsonrpc . "2.0")
                     (id . ,(cl-incf emacs-os-rpc-seq))
                     (method . ,method)
                     (params . ,(or params (make-hash-table))))))
         (buf (generate-new-buffer " *emacs-os-rpc*" t))
         (proc nil))
    (with-current-buffer buf (set-buffer-multibyte nil))
    (condition-case err
        (setq proc (make-network-process
                    :name "emacs-os-rpc" :buffer buf
                    :host "127.0.0.1" :service emacs-os-daemon-port
                    :coding 'binary :noquery t :sentinel sentinel))
      (error (kill-buffer buf)
             (signal 'emacs-os-rpc-error (list (error-message-string err)))))
    (process-send-string
     proc
     (concat (format (concat "POST /rpc HTTP/1.1\r\n"
                             "Host: 127.0.0.1:%d\r\n"
                             "Content-Type: application/json; charset=utf-8\r\n"
                             "X-EmacsOS-Token: %s\r\n"
                             "Content-Length: %d\r\n"
                             "Connection: close\r\n\r\n")
                     emacs-os-daemon-port emacs-os-daemon-token (string-bytes payload))
             payload))
    proc))

(defun emacs-os-rpc--complete-p (buf)
  "Return non-nil when BUF holds a complete answer."
  (with-current-buffer buf
    (goto-char (point-min))
    (when (re-search-forward "^content-length: *\\([0-9]+\\)" nil t)
      (let ((size (string-to-number (match-string 1))))
        (when (search-forward "\r\n\r\n" nil t)
          (>= (- (point-max) (point)) size))))))

(defun emacs-os-rpc--result (buf)
  "Return the result in the answer in BUF, or signal the error in it."
  (unless (emacs-os-rpc--complete-p buf)
    (signal 'emacs-os-rpc-error
            (list (if (emacs-os-daemon-ready-p) "did not answer" "stopped"))))
  (let* ((answer (with-current-buffer buf
                   (goto-char (point-min))
                   (search-forward "\r\n\r\n")
                   (json-parse-string
                    (decode-coding-string (buffer-substring (point) (point-max)) 'utf-8)
                    :object-type 'alist :array-type 'list
                    :null-object nil :false-object nil)))
         (err (alist-get 'error answer)))
    (cond ((null err) (alist-get 'result answer))
          ((eql (alist-get 'code err) -32002) (signal 'emacs-os-locked nil))
          (t (signal 'emacs-os-rpc-error
                     (list (or (alist-get 'message err) (format "%s" err))))))))

(defun emacs-os-rpc (method &optional params)
  "Return the result of METHOD called with the alist PARAMS.
Signal `emacs-os-rpc-error' if it fails, `emacs-os-locked' while the
workspace is locked."
  (let* ((proc (emacs-os-rpc--send method params #'ignore))
         (buf (process-buffer proc))
         (deadline (+ (float-time) emacs-os-rpc-timeout)))
    (unwind-protect
        (progn
          ;; Only this process, and with a number no timers either: nothing else
          ;; may run in the middle of a view that is being filled, or it is
          ;; filled a second time inside the first.
          (while (and (not (emacs-os-rpc--complete-p buf))
                      (process-live-p proc)
                      (< (float-time) deadline))
            (accept-process-output proc 0.05 nil 1))
          (accept-process-output proc 0 nil 1)
          (emacs-os-rpc--result buf))
      (delete-process proc)
      (kill-buffer buf))))

(defun emacs-os-rpc-safe (method &optional params fallback)
  "Like `emacs-os-rpc' with METHOD and PARAMS, but return FALLBACK on failure.
Only for what a view can do without."
  (condition-case nil
      (emacs-os-rpc method params)
    (emacs-os-rpc-error fallback)))

(defun emacs-os-rpc-async (method params done &optional failed)
  "Call METHOD with PARAMS and return at once.
Later call DONE with the result, or FAILED with a message."
  (let ((origin (current-buffer)))
    (cl-flet ((finish (fn arg)
                (when fn
                  (with-current-buffer (if (buffer-live-p origin) origin (current-buffer))
                    (funcall fn arg)))))
      (condition-case err
          (emacs-os-rpc--send
           method params
           (lambda (proc _event)
             (unless (process-live-p proc)
               (let ((buf (process-buffer proc)))
                 (when (buffer-live-p buf)
                   (let ((outcome (condition-case err
                                      (cons 'ok (emacs-os-rpc--result buf))
                                    (error (cons 'failed (emacs-os-error-text err))))))
                     (kill-buffer buf)
                     (if (eq (car outcome) 'ok)
                         (finish done (cdr outcome))
                       (finish failed (cdr outcome)))))))))
        (error (finish failed (emacs-os-error-text err))
               nil)))))

(defun emacs-os-error-text (err)
  "Return what to tell the user about the error ERR."
  (cond ((and (eq (car err) 'emacs-os-rpc-error)
              (member (cadr err) '("did not start" "did not answer" "stopped")))
         (format "The Emacs OS service %s." (cadr err)))
        ((and (eq (car err) 'emacs-os-rpc-error) (stringp (cadr err)))
         (cadr err))
        (t (error-message-string err))))

(add-hook 'kill-emacs-hook #'emacs-os-daemon-stop)

(provide 'emacs-os-client)
;;; emacs-os-client.el ends here
