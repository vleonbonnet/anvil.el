;;; anvil-babel.el --- Run Org Babel blocks in worker Emacs daemons -*- lexical-binding: t; -*-

;; Copyright (C) 2026 zawatton

;; This file is part of anvil.el.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; A Babel block runs on the thread that called it: a shell recipe
;; that builds for three minutes freezes Emacs for three minutes.
;; This module runs such blocks in a worker: a headless Emacs daemon
;; that loads the user's own init file, so the block goes through the
;; same Org, the same executors and the same configuration as it
;; would in this Emacs.
;;
;; A call asks for a worker by passing the parameter
;; `anvil-babel-request' returns to `org-babel-execute-src-block',
;; optionally with a function called with the outcome once the block's
;; results are in.  `anvil-babel-mode'
;; installs the advice that honours it.  An eligible block (see
;; `anvil-babel-eligible-p') is sent to a worker and the call returns
;; nil at once; any other block runs here as usual.  The parameter
;; rides in PARAMS, so it survives advice that defers the call and
;; runs it again later.
;;
;; With `anvil-babel-route-commands', the commands that execute a block
;; or a `#+call:' line ask for a worker themselves.
;;
;; The worker gets this buffer's text, unsaved edits included, and
;; this Emacs's environment, runs `org-babel-execute-src-block' at the
;; same position, and records the arguments Org hands
;; `org-babel-insert-result' and `org-babel-eval-error-notify' instead
;; of acting on them.  This Emacs replays those calls at a marker on
;; the block and runs `org-babel-after-execute-hook', which is what
;; the tail of `org-babel-execute-src-block' does.
;;
;; A worker knows it is one through `anvil-role', which the user's
;; init sets from the daemon name (see `anvil-babel-daemon-prefix')
;; before anything else, so that packages which sync, schedule or own
;; shared state can skip themselves there.  Workers exit without
;; running `kill-emacs-hook': they hold no state worth saving, and
;; the main Emacs owns every shared history, cache and lock file.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'server)

(declare-function org-babel-get-src-block-info "ob-core" (&optional no-eval datum))
(declare-function org-babel-merge-params "ob-core" (&rest alists))
(declare-function org-babel-execute-src-block "ob-core" (&optional arg info params executor-type))
(declare-function org-babel-insert-result "ob-core" (result &optional result-params info hash lang exec-time))
(declare-function org-babel-eval-error-notify "ob-eval" (exit-code stderr))
(defvar org-babel-after-execute-hook)
(defvar org-babel-error-buffer-name)
(defvar org-confirm-babel-evaluate)

(defgroup anvil-babel nil
  "Run Org Babel blocks in worker Emacs daemons."
  :group 'anvil
  :prefix "anvil-babel-")

;;;###autoload
(defvar anvil-role nil
  "What this Emacs is to Anvil: nil for the user's Emacs, `babel' for a worker.
A worker is started as `emacs --fg-daemon=NAME', NAME beginning with
`anvil-babel-daemon-prefix'.  The user's init sets this variable from
`daemonp' before anything else loads, since packages that sync,
schedule or write shared state test it to skip themselves in a
worker.")

(defcustom anvil-babel-daemon-prefix "anvil-babel-"
  "Prefix of the daemon name of every Babel worker.
The user's init recognises a worker by it to set `anvil-role'."
  :type 'string)

(defcustom anvil-babel-emacs-bin (expand-file-name invocation-name invocation-directory)
  "Emacs binary workers run.
The running Emacs's own binary by default: a worker of another version
would load packages compiled for this one."
  :type 'file)

(defcustom anvil-babel-emacsclient-bin
  (let ((local (expand-file-name
                (if (eq system-type 'windows-nt) "emacsclient.exe" "emacsclient")
                invocation-directory)))
    (if (file-executable-p local) local "emacsclient"))
  "emacsclient binary used to reach workers."
  :type 'file)

(defcustom anvil-babel-spawn-arguments nil
  "Extra command-line arguments for a worker, after `--fg-daemon=NAME'."
  :type '(repeat string))

(defcustom anvil-babel-keep-warm 1
  "Number of idle workers kept running for the next block."
  :type 'natnum)

(defcustom anvil-babel-idle-exit 600
  "Seconds after which an idle worker beyond `anvil-babel-keep-warm' exits."
  :type 'natnum)

(defcustom anvil-babel-start-timeout 180
  "Seconds a worker may take to load its init and answer."
  :type 'natnum)

(defcustom anvil-babel-spawn-functions nil
  "Functions deciding whether a worker may start now.
Each is called with no argument; when any returns nil, no worker starts,
and a block waiting for one waits for the next check, a second later.
For a configuration that must be in a state a worker can load, such as
an init file generated from another that changed since."
  :type 'hook)

(defcustom anvil-babel-config-quiet 600
  "Seconds without a change to a configuration file before a warm worker starts.
The files are those of `anvil-babel-config-files'.  A worker replaced
while they keep changing would be stale again soon.  A block waiting for
a worker starts one at once."
  :type 'natnum)

(defcustom anvil-babel-spawn-failure-limit 2
  "Consecutive workers that may fail to start before queued blocks fail."
  :type 'natnum)

(defcustom anvil-babel-config-files nil
  "Files whose change makes a running worker stale.
A stale worker finishes its block and exits; the next block gets a
fresh one.  Nil means `user-init-file'."
  :type '(repeat file))

(defcustom anvil-babel-local-languages '("emacs-lisp" "elisp")
  "Languages whose blocks always run in this Emacs.
Lisp blocks exist to act on the Emacs that runs them."
  :type '(repeat string))

(defcustom anvil-babel-eligible-functions nil
  "Functions deciding whether a block may run in a worker.
Each is called with the block's INFO and its merged PARAMS; when any
returns nil, the block runs in this Emacs."
  :type 'hook)

(defcustom anvil-babel-route-commands nil
  "When non-nil, a block that a command executes asks for a worker.
The commands are \\[org-ctrl-c-ctrl-c] and `org-babel-execute-maybe' on
a block or a `#+call:' line, and `org-babel-execute-src-block'.  A block
that another one reaches, through `:var', noweb or a library call, asks
for none: its caller waits on its value.  When nil, only code that
passes `anvil-babel-request' gets a worker.  Turning `anvil-babel-mode'
on reads this."
  :type 'boolean)

(defcustom anvil-babel-forbidden-features nil
  "Features a worker must not have loaded once it is ready.
A worker that has loaded one is reported with `display-warning': the
package the feature belongs to escaped its guard on `anvil-role'."
  :type '(repeat symbol))

;;;; Records

(cl-defstruct (anvil-babel--worker (:constructor anvil-babel--worker-create)
                                   (:copier nil))
  "A worker daemon.
STATE is `starting', `ready', `busy' or `stopping'; STARTED is the
`float-time' of its spawn, LAST-USED that of its last block; RUN is the
block it runs; PROBE the liveness probe in flight; DEADLINE the time by
which it must be ready."
  name process server-file state started last-used run probe deadline)

(cl-defstruct (anvil-babel--run (:constructor anvil-babel--run-create)
                                (:copier nil))
  "A block sent to a worker.
MARKER is where its results go; CALLBACK receives the outcome; DIR is
the temporary directory holding the request, the buffer text and the
result; CLIENT is the emacsclient process waiting on the worker;
INTERACTIVE is non-nil when nobody awaits the outcome, so the results
show like those of a block run here; DONE once it finished."
  id label marker callback dir request-file result-file worker client started interactive done)

(defvar anvil-babel--workers nil
  "Workers this Emacs started, newest first.")

(defvar anvil-babel--queue nil
  "Runs waiting for a worker, oldest first.")

(defvar anvil-babel--counter 0
  "Number of workers and runs created, for unique names.")

(defvar anvil-babel--spawn-failures 0
  "Workers that failed to start in a row.")

(defvar anvil-babel--last-failure nil
  "Output of the last worker that died, for diagnosis.")

(defvar anvil-babel-mode)

(defvar anvil-babel--maintain-timer nil
  "Timer running `anvil-babel--maintain'.")

(defvar anvil-babel--worker-buffers (make-hash-table :test #'equal)
  "In a worker, the buffer kept for each file or buffer name it ran blocks of.")

(defvar-local anvil-babel--text-hash nil
  "In a worker, the hash of the text this buffer was made from.")

;;;; Serialization

(defun anvil-babel--plain (object)
  "Return OBJECT with nothing `read' cannot take back.
Strings lose their text properties, markers become positions, buffers
their names; processes, windows, frames and overlays become nil."
  (cond
   ((stringp object) (substring-no-properties object))
   ((markerp object) (marker-position object))
   ((bufferp object) (and (buffer-live-p object) (buffer-name object)))
   ((or (processp object) (windowp object) (framep object) (overlayp object)) nil)
   ((consp object)
    (let (items (tail object))
      (while (consp tail)
        (push (anvil-babel--plain (car tail)) items)
        (setq tail (cdr tail)))
      (nconc (nreverse items) (and tail (anvil-babel--plain tail)))))
   ((and (vectorp object) (not (recordp object)))
    (vconcat (mapcar #'anvil-babel--plain object)))
   (t object)))

(defun anvil-babel--print (object)
  "Return OBJECT printed so that `read' gives it back, or nil when it cannot."
  (let ((print-length nil) (print-level nil) (print-circle t)
        (print-escape-newlines nil) (print-escape-control-characters nil)
        (print-quoted t))
    (let ((text (prin1-to-string object)))
      (and (ignore-errors (equal (car (read-from-string text)) object))
           text))))

(defun anvil-babel--write-file (file text)
  "Write TEXT to FILE in an encoding that keeps every character."
  (let ((coding-system-for-write 'utf-8-emacs-unix))
    (write-region text nil file nil 'silent)))

(defun anvil-babel--read-file (file)
  "Return the object printed in FILE."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-emacs-unix))
      (insert-file-contents file))
    (goto-char (point-min))
    (read (current-buffer))))

;;;; Eligibility

(defun anvil-babel--no-p (value)
  "Return non-nil when header VALUE says no."
  (member value '(nil "no" "nil" no)))

(defun anvil-babel-eligible-p (info params)
  "Return non-nil when the block of INFO with PARAMS may run in a worker.
Never in a worker itself, nor for `anvil-babel-local-languages', a
session, a cached result read from this buffer, an asynchronous
executor that reports back to this Emacs, or a block whose header says
`:anvil-worker no'; then every function of
`anvil-babel-eligible-functions' must agree."
  (let ((merged (org-babel-merge-params (nth 2 info) params)))
    (and (not (eq anvil-role 'babel))
         (not (member (nth 0 info) anvil-babel-local-languages))
         (member (cdr (assq :session merged)) '(nil "none"))
         (not (equal (cdr (assq :cache merged)) "yes"))
         (anvil-babel--no-p (cdr (assq :async merged)))
         (not (and (assq :anvil-worker (nth 2 info))
                   (anvil-babel--no-p (cdr (assq :anvil-worker (nth 2 info))))))
         (run-hook-with-args-until-failure 'anvil-babel-eligible-functions info merged))))

;;;; Advice

;;;###autoload
(defun anvil-babel-request (&optional callback)
  "Return the parameter asking `org-babel-execute-src-block' to use a worker.
Add it to the call's PARAMS.  CALLBACK, when non-nil, is called with
the outcome plist once the block ended, wherever it ran.  The function
travels inside a list: Org calls a parameter whose value is a function
when it merges parameters."
  (cons :anvil-worker (if callback (list :callback callback) t)))

(defun anvil-babel--callback (params)
  "Return the callback of the request in PARAMS, or nil."
  (let ((request (cdr (assq :anvil-worker params))))
    (plist-get (and (consp request) request) :callback)))

(defun anvil-babel-decline (params message)
  "Tell whoever awaits the block called with PARAMS that it will not run.
MESSAGE says why.  For code that puts a call off and then gives it up,
which the callback of `anvil-babel-request' would never learn."
  (when-let* ((callback (anvil-babel--callback params)))
    (funcall callback (list :status 'error :where 'local :error message))))

(defvar anvil-babel--commanded nil
  "Non-nil while a command that may execute a block runs.")

(defvar anvil-babel--reached nil
  "Non-nil while a block runs or its header is read, for the blocks it reaches.")

(defun anvil-babel--command-advice (fn &rest args)
  "Call FN with ARGS; the block it executes asks for a worker."
  (let ((anvil-babel--commanded t))
    (apply fn args)))

(defun anvil-babel--route-advice (fn &optional arg info params executor-type)
  "Around advice adding the request for a worker to a block a command executes.
FN, ARG, INFO, PARAMS and EXECUTOR-TYPE are those of the call."
  (let ((request (and (or anvil-babel--commanded
                          (eq this-command 'org-babel-execute-src-block))
                      (not anvil-babel--reached)
                      (not (assq :anvil-worker params))))
        (anvil-babel--commanded nil)
        (anvil-babel--reached t))
    (funcall fn arg info (if request (cons (anvil-babel-request) params) params)
             executor-type)))

(defun anvil-babel--header-advice (fn &rest args)
  "Call FN with ARGS; a block that the header it reads reaches runs here.
A command may read the header, `:var' values included, before it
executes the block."
  (let ((anvil-babel--reached t))
    (apply fn args)))

(defun anvil-babel--route-commands (on)
  "Have the commands that execute a block ask for a worker when ON is non-nil."
  (pcase-dolist (`(,function . ,advice)
                 '((org-ctrl-c-ctrl-c . anvil-babel--command-advice)
                   (org-babel-execute-maybe . anvil-babel--command-advice)
                   (org-babel-get-src-block-info . anvil-babel--header-advice)))
    (if on
        (advice-add function :around advice)
      (advice-remove function advice)))
  ;; Outermost, so that advice which puts the call off keeps the request with it.
  (if on
      (advice-add 'org-babel-execute-src-block :around #'anvil-babel--route-advice
                  '((depth . -90)))
    (advice-remove 'org-babel-execute-src-block #'anvil-babel--route-advice)))

(defun anvil-babel--execute-advice (fn &optional arg info params executor-type)
  "Around advice for `org-babel-execute-src-block' honouring `:anvil-worker'.
FN, ARG, INFO, PARAMS and EXECUTOR-TYPE are those of the call.  Without
the parameter the call goes through untouched.  With it, see
`anvil-babel-request', an eligible block goes to a worker and nil is
returned; another runs here, and the request's callback receives the
outcome either way."
  (let ((request (assq :anvil-worker params)))
    (if (not request)
        (funcall fn arg info params executor-type)
      (let* ((callback (anvil-babel--callback params))
             (params (assq-delete-all :anvil-worker (copy-sequence params)))
             ;; Without INFO, light info decides: resolving :var here would
             ;; run the blocks it names, then again wherever the block runs.
             (block (if info (copy-tree info) (org-babel-get-src-block-info 'light))))
        (if (and block (anvil-babel-eligible-p block params))
            (progn (anvil-babel--dispatch arg block params executor-type callback)
                   nil)
          (anvil-babel--run-here fn arg info params executor-type callback))))))

(defun anvil-babel--run-here (fn arg info params executor-type callback)
  "Run FN on ARG, INFO, PARAMS and EXECUTOR-TYPE here.
CALLBACK, when non-nil, receives the outcome."
  (condition-case err
      (let ((value (funcall fn arg info params executor-type)))
        (when callback
          (funcall callback (list :status 'done :value value :where 'local)))
        value)
    ((error quit)
     (when callback
       (funcall callback (list :status 'error :where 'local
                               :error (if (eq (car err) 'quit) "Interrupted"
                                        (error-message-string err)))))
     (signal (car err) (cdr err)))))

;;;; Dispatch

(defun anvil-babel--label (info)
  "Return a name for the block of INFO in messages."
  (or (nth 4 info)
      (format "%s block at line %d" (nth 0 info)
              (line-number-at-pos (or (nth 5 info) (point))))))

(defun anvil-babel--request (arg info params executor-type text-file)
  "Return the request for the block at point; write the buffer's text to TEXT-FILE.
ARG, INFO, PARAMS and EXECUTOR-TYPE are those of the call.  The worker
gets the whole text, unsaved edits included, and this Emacs's
environment, prefix argument and directory, so the block sees what it
would see here."
  (save-restriction
    (widen)
    (let ((coding-system-for-write 'utf-8-emacs-unix))
      (write-region (point-min) (point-max) text-file nil 'silent))
    (anvil-babel--plain
     (list :file buffer-file-name :buffer (buffer-name)
           :text-file text-file :text-hash (buffer-hash)
           :directory default-directory :point (point)
           :arg arg :info info :params params
           :executor-type executor-type
           :prefix-arg current-prefix-arg
           :environment process-environment
           :exec-path exec-path))))

(defun anvil-babel--dispatch (arg info params executor-type callback)
  "Send the block at point to a worker; see `anvil-babel--execute-advice'.
ARG, INFO, PARAMS and EXECUTOR-TYPE are those of the call; CALLBACK
receives the outcome."
  (let* ((dir (make-temp-file "anvil-babel-" t))
         (text-file (expand-file-name "text" dir))
         (id (cl-incf anvil-babel--counter))
         (run (anvil-babel--run-create
               :id id :label (anvil-babel--label info)
               :marker (point-marker) :callback callback :dir dir
               :request-file (expand-file-name "request" dir)
               :result-file (expand-file-name "result" dir)
               :started (float-time) :interactive (not callback))))
    (condition-case err
        (anvil-babel--write-file
         (anvil-babel--run-request-file run)
         (or (anvil-babel--print (anvil-babel--request arg info params executor-type text-file))
             (error "Babel block %s has parameters a worker cannot read"
                    (anvil-babel--run-label run))))
      (error (set-marker (anvil-babel--run-marker run) nil)
             (ignore-errors (delete-directory dir t))
             (signal (car err) (cdr err))))
    (setq anvil-babel--queue (append anvil-babel--queue (list run)))
    (message "Babel: %s runs in a worker" (anvil-babel--run-label run))
    (anvil-babel--pump)
    run))

;;;; Workers

(defun anvil-babel--server-file (name)
  "Return the server file of the daemon NAME."
  (expand-file-name name (if server-use-tcp server-auth-dir server-socket-dir)))

(defun anvil-babel--client-command (worker expression)
  "Return the emacsclient command evaluating EXPRESSION in WORKER."
  (append (list anvil-babel-emacsclient-bin
                (if server-use-tcp "-f" "-s")
                (anvil-babel--worker-server-file worker)
                "-e" expression)))

(defun anvil-babel--live-workers ()
  "Return the workers whose daemon still runs."
  (seq-filter (lambda (worker) (process-live-p (anvil-babel--worker-process worker)))
              anvil-babel--workers))

(defun anvil-babel--config-files ()
  "Return the files whose change makes a worker stale."
  (delq nil (or anvil-babel-config-files (list user-init-file))))

(defun anvil-babel--stale-p (worker)
  "Return non-nil when a configuration file changed after WORKER started.
The files are those of `anvil-babel-config-files'."
  (let ((started (anvil-babel--worker-started worker)))
    (seq-some (lambda (file)
                (when-let* ((attributes (file-attributes file)))
                  (> (float-time (file-attribute-modification-time attributes)) started)))
              (anvil-babel--config-files))))

(defun anvil-babel--spawn ()
  "Start a worker daemon and return it."
  (let* ((name (format "%s%d-%d" anvil-babel-daemon-prefix (emacs-pid)
                       (cl-incf anvil-babel--counter)))
         (worker (anvil-babel--worker-create
                  :name name :server-file (anvil-babel--server-file name)
                  :state 'starting :started (float-time)
                  :deadline (+ (float-time) anvil-babel-start-timeout))))
    (setf (anvil-babel--worker-process worker)
          (make-process
           :name name
           :buffer (generate-new-buffer (format " *%s*" name))
           :command (append (list anvil-babel-emacs-bin (concat "--fg-daemon=" name))
                            anvil-babel-spawn-arguments)
           :connection-type 'pipe
           :noquery t
           :filter #'anvil-babel--worker-output
           :sentinel (lambda (process _event)
                       (unless (process-live-p process)
                         (anvil-babel--worker-died worker)))))
    (push worker anvil-babel--workers)
    (anvil-babel--ensure-timer)
    worker))

(defun anvil-babel--worker-output (process output)
  "Keep the last 20000 characters a worker PROCESS printed, OUTPUT the newest."
  (when (buffer-live-p (process-buffer process))
    (with-current-buffer (process-buffer process)
      (goto-char (point-max))
      (insert output)
      (when (> (buffer-size) 40000)
        (delete-region (point-min) (- (point-max) 20000))))))

(defun anvil-babel--output-tail (process)
  "Return the last lines PROCESS wrote."
  (let ((buffer (process-buffer process)))
    (if (buffer-live-p buffer)
        (with-current-buffer buffer
          (string-trim (buffer-substring-no-properties
                        (max (point-min) (- (point-max) 2000)) (point-max))))
      "")))

(defun anvil-babel--worker-died (worker)
  "Forget WORKER, whose daemon exited, failing the block it ran."
  (let* ((process (anvil-babel--worker-process worker))
         (output (anvil-babel--output-tail process))
         (run (anvil-babel--worker-run worker))
         (state (anvil-babel--worker-state worker)))
    (setq anvil-babel--workers (delq worker anvil-babel--workers)
          anvil-babel--last-failure output)
    (when (buffer-live-p (process-buffer process))
      (kill-buffer (process-buffer process)))
    (ignore-errors (delete-file (anvil-babel--worker-server-file worker)))
    (when run
      (setf (anvil-babel--worker-run worker) nil)
      (anvil-babel--finish run (list :status 'error
                                     :error (format "worker %s exited: %s"
                                                    (anvil-babel--worker-name worker)
                                                    (if (string-empty-p output) "no output" output)))))
    (when (eq state 'starting)
      (cl-incf anvil-babel--spawn-failures)
      (when (>= anvil-babel--spawn-failures anvil-babel-spawn-failure-limit)
        (setq anvil-babel--spawn-failures 0)
        (let ((queue anvil-babel--queue))
          (setq anvil-babel--queue nil)
          (dolist (waiting queue)
            (anvil-babel--finish waiting (list :status 'error
                                               :error (format "no worker could start: %s" output)))))))
    (anvil-babel--pump)))

(defun anvil-babel--kill-tree (worker)
  "Kill WORKER's daemon and every process it started."
  (let ((process (anvil-babel--worker-process worker)))
    (when (process-live-p process)
      ;; Our own live process handle: its PID cannot have been reused.
      (let ((pid (process-id process)))
        (if (eq system-type 'windows-nt)
            (call-process "taskkill" nil nil nil "/T" "/F" "/PID" (number-to-string pid))
          (ignore-errors (signal-process (- pid) 'KILL))))
      (when (process-live-p process)
        (delete-process process)))))

(defun anvil-babel--stop (worker)
  "Ask WORKER to exit, killing it when it does not within 15 seconds."
  (unless (eq (anvil-babel--worker-state worker) 'stopping)
    (setf (anvil-babel--worker-state worker) 'stopping)
    (make-process :name (format "%s-exit" (anvil-babel--worker-name worker))
                  :command (anvil-babel--client-command worker "(anvil-babel-worker-exit)")
                  :connection-type 'pipe :noquery t :buffer nil
                  :sentinel #'ignore)
    (run-with-timer 15 nil #'anvil-babel--kill-tree worker)))

(defun anvil-babel--probe (worker)
  "Ask WORKER whether it answers; mark it ready when it does."
  (unless (anvil-babel--worker-probe worker)
    (let ((features anvil-babel-forbidden-features))
      (setf (anvil-babel--worker-probe worker)
            (make-process
             :name (format "%s-probe" (anvil-babel--worker-name worker))
             :buffer (generate-new-buffer " *anvil-babel-probe*")
             :command (anvil-babel--client-command
                       worker (format "(let (loaded) (dolist (feature '%S) (when (featurep feature) (push feature loaded))) loaded)"
                                      features))
             :connection-type 'pipe :noquery t
             :sentinel
             (lambda (process _event)
               (unless (process-live-p process)
                 (setf (anvil-babel--worker-probe worker) nil)
                 (let ((output (with-current-buffer (process-buffer process)
                                 (string-trim (buffer-string)))))
                   (kill-buffer (process-buffer process))
                   (when (and (eql (process-exit-status process) 0)
                              (eq (anvil-babel--worker-state worker) 'starting)
                              (process-live-p (anvil-babel--worker-process worker)))
                     (setf (anvil-babel--worker-state worker) 'ready
                           (anvil-babel--worker-last-used worker) (float-time)
                           anvil-babel--spawn-failures 0)
                     (unless (member output '("" "nil"))
                       (display-warning
                        'anvil-babel
                        (format "Worker %s loaded features it must not: %s"
                                (anvil-babel--worker-name worker) output)))
                     (anvil-babel--pump))))))))))

(defun anvil-babel--check-starting ()
  "Probe starting workers whose server is up; kill those past their deadline."
  (dolist (worker anvil-babel--workers)
    (when (eq (anvil-babel--worker-state worker) 'starting)
      (cond
       ((> (float-time) (anvil-babel--worker-deadline worker))
        (setq anvil-babel--last-failure
              (format "worker %s did not answer within %ds"
                      (anvil-babel--worker-name worker) anvil-babel-start-timeout))
        (anvil-babel--kill-tree worker))
       ((file-exists-p (anvil-babel--worker-server-file worker))
        (anvil-babel--probe worker))))))

(defun anvil-babel--free-worker ()
  "Return a ready worker that is not stale, or nil."
  (seq-find (lambda (worker)
              (and (eq (anvil-babel--worker-state worker) 'ready)
                   (process-live-p (anvil-babel--worker-process worker))
                   (not (anvil-babel--stale-p worker))))
            (reverse anvil-babel--workers)))

(defun anvil-babel--pump ()
  "Hand queued runs to free workers, and start the workers still needed.
Ready workers that are stale, or all of them once `anvil-babel-mode' is
off, exit."
  (dolist (worker anvil-babel--workers)
    (when (and (eq (anvil-babel--worker-state worker) 'ready)
               (or (not anvil-babel-mode) (anvil-babel--stale-p worker)))
      (anvil-babel--stop worker)))
  (let (worker)
    (while (and anvil-babel--queue (setq worker (anvil-babel--free-worker)))
      (anvil-babel--start-run (pop anvil-babel--queue) worker)))
  (when (and anvil-babel-mode anvil-babel--queue (anvil-babel--may-spawn-p))
    (let ((starting (seq-count (lambda (worker) (eq (anvil-babel--worker-state worker) 'starting))
                               anvil-babel--workers)))
      (dotimes (_ (max 0 (- (length anvil-babel--queue) starting)))
        (anvil-babel--spawn)))))

(defun anvil-babel--may-spawn-p ()
  "Return non-nil when a worker may start now.
That is when every function of `anvil-babel-spawn-functions' allows it."
  (run-hook-with-args-until-failure 'anvil-babel-spawn-functions))

(defun anvil-babel--config-quiet-p ()
  "Return non-nil when the configuration stopped changing.
That is when no file of `anvil-babel-config-files' changed in the last
`anvil-babel-config-quiet' seconds."
  (let ((latest (seq-reduce
                 (lambda (latest file)
                   (if-let* ((attributes (file-attributes file)))
                       (max latest (float-time (file-attribute-modification-time attributes)))
                     latest))
                 (anvil-babel--config-files) 0)))
    (> (- (float-time) latest) anvil-babel-config-quiet)))

(defun anvil-babel--start-run (run worker)
  "Have WORKER run RUN."
  (setf (anvil-babel--worker-state worker) 'busy
        (anvil-babel--worker-run worker) run
        (anvil-babel--run-worker run) worker)
  (setf (anvil-babel--run-client run)
        (make-process
         :name (format "anvil-babel-run-%d" (anvil-babel--run-id run))
         :buffer (generate-new-buffer " *anvil-babel-run*")
         :command (anvil-babel--client-command
                   worker (format "(anvil-babel-worker-run %S %S)"
                                  (anvil-babel--run-request-file run)
                                  (anvil-babel--run-result-file run)))
         :connection-type 'pipe :noquery t
         :sentinel (lambda (process _event)
                     (unless (process-live-p process)
                       (anvil-babel--client-done run worker process))))))

(defun anvil-babel--client-done (run worker process)
  "Collect RUN's outcome once WORKER's emacsclient PROCESS exited."
  (let ((output (with-current-buffer (process-buffer process) (string-trim (buffer-string))))
        (result (anvil-babel--run-result-file run)))
    (kill-buffer (process-buffer process))
    (when (eq (anvil-babel--worker-run worker) run)
      (setf (anvil-babel--worker-run worker) nil
            (anvil-babel--worker-last-used worker) (float-time))
      (when (eq (anvil-babel--worker-state worker) 'busy)
        (setf (anvil-babel--worker-state worker) 'ready)))
    (anvil-babel--finish
     run
     (if (and (eql (process-exit-status process) 0) (file-exists-p result))
         (condition-case err (anvil-babel--read-file result)
           (error (list :status 'error
                        :error (format "unreadable outcome: %s" (error-message-string err)))))
       (list :status 'error
             :error (format "worker %s failed: %s" (anvil-babel--worker-name worker)
                            (if (string-empty-p output) "no output" output)))))
    (anvil-babel--pump)))

;;;; Results

(defun anvil-babel--replay-error (exit-code stderr)
  "Show STDERR and EXIT-CODE of a worker's block as `org-babel-eval' does."
  (require 'ob-eval)
  (org-babel-eval-error-notify exit-code stderr)
  (save-excursion
    (when (get-buffer org-babel-error-buffer-name)
      (with-current-buffer org-babel-error-buffer-name
        (unless (derived-mode-p 'compilation-mode)
          (compilation-mode))
        (setq buffer-read-only nil)))))

(defun anvil-babel--apply (outcome marker)
  "Replay OUTCOME's error output and results at MARKER, as Org's tail does."
  (with-current-buffer (marker-buffer marker)
    (save-excursion
      (save-restriction
        (widen)
        (goto-char marker)
        (dolist (notice (plist-get outcome :notify))
          (apply #'anvil-babel--replay-error notice))
        ;; A block that signalled inserts nothing and runs no hook, as here.
        (when (eq (plist-get outcome :status) 'done)
          (when-let* ((args (plist-get outcome :insert)))
            (let ((info (copy-tree (nth 2 args))))
              (when (consp (nthcdr 5 info))
                (setf (nth 5 info) (marker-position marker)))
              (apply #'org-babel-insert-result
                     (append (list (nth 0 args) (nth 1 args) info) (nthcdr 3 args)))))
          (run-hooks 'org-babel-after-execute-hook))))))

(defun anvil-babel--finish (run outcome)
  "Insert RUN's results from OUTCOME, tell its caller, and clean up.
Only the first outcome of a run counts: a cancelled block's worker and
emacsclient both report its end."
  (unless (anvil-babel--run-done run)
    (setf (anvil-babel--run-done run) t)
    (anvil-babel--finish-1 run outcome)))

(defun anvil-babel--finish-1 (run outcome)
  "Do the work of `anvil-babel--finish' for RUN and OUTCOME."
  (setq anvil-babel--queue (delq run anvil-babel--queue))
  (let* ((marker (anvil-babel--run-marker run))
         (seconds (- (float-time) (anvil-babel--run-started run)))
         (status (plist-get outcome :status))
         (error-message (plist-get outcome :error)))
    (when (and marker (buffer-live-p (marker-buffer marker)))
      (condition-case err
          (if (anvil-babel--run-interactive run)
              (anvil-babel--apply outcome marker)
            (save-window-excursion (anvil-babel--apply outcome marker)))
        (error (setq status 'error
                     error-message (format "inserting results failed: %s"
                                           (error-message-string err))))))
    (if (eq status 'done)
        (message "Babel: %s finished in %.1fs" (anvil-babel--run-label run) seconds)
      (message "Babel: %s failed: %s" (anvil-babel--run-label run) error-message))
    (when marker (set-marker marker nil))
    (ignore-errors (delete-directory (anvil-babel--run-dir run) t))
    (when-let* ((callback (anvil-babel--run-callback run)))
      (funcall callback (list :status status :value (plist-get outcome :value)
                              :error error-message :where 'worker :seconds seconds
                              :worker (and (anvil-babel--run-worker run)
                                           (anvil-babel--worker-name
                                            (anvil-babel--run-worker run))))))))

;;;; Worker side

(defun anvil-babel--discard-buffer (buffer)
  "Kill BUFFER, a worker's copy of a file, writing nothing on the way."
  (with-current-buffer buffer
    (set-buffer-modified-p nil)
    (setq buffer-file-name nil buffer-file-truename nil))
  (let ((kill-buffer-hook nil) (kill-buffer-query-functions nil))
    (kill-buffer buffer)))

(defun anvil-babel--worker-buffer (request)
  "Return the worker's buffer holding the text of REQUEST.
One buffer is kept per file and remade when the text changed, set up as
visiting the file opens it, so local variables and modes match."
  (let* ((key (or (plist-get request :file) (plist-get request :buffer)))
         (hash (plist-get request :text-hash))
         (buffer (gethash key anvil-babel--worker-buffers)))
    (unless (and (buffer-live-p buffer)
                 (equal (buffer-local-value 'anvil-babel--text-hash buffer) hash))
      (when (buffer-live-p buffer)
        (anvil-babel--discard-buffer buffer))
      (setq buffer (generate-new-buffer (format " *anvil-babel %s*" (file-name-nondirectory key))))
      (with-current-buffer buffer
        (let ((coding-system-for-read 'utf-8-emacs-unix))
          (insert-file-contents (plist-get request :text-file)))
        (setq default-directory (plist-get request :directory))
        (when-let* ((file (plist-get request :file)))
          (setq buffer-file-name file
                buffer-file-truename (abbreviate-file-name (file-truename file))))
        (set-buffer-modified-p nil)
        (setq-local create-lockfiles nil)
        (let ((enable-local-variables :safe) (create-lockfiles nil))
          (normal-mode t))
        (setq-local buffer-auto-save-file-name nil
                    create-lockfiles nil
                    anvil-babel--text-hash hash))
      (puthash key buffer anvil-babel--worker-buffers))
    buffer))

(defun anvil-babel--worker-execute (request)
  "Run the block REQUEST names; return its outcome plist."
  (let* ((info (plist-get request :info))
         (target (nth 5 info))
         insert notify)
    (condition-case err
        (let ((value
               (with-current-buffer (anvil-babel--worker-buffer request)
                 (save-excursion
                   (save-restriction
                     (widen)
                     (goto-char (plist-get request :point))
                     (let ((process-environment (plist-get request :environment))
                           (exec-path (plist-get request :exec-path))
                           (default-directory (plist-get request :directory))
                           (current-prefix-arg (plist-get request :prefix-arg))
                           (org-confirm-babel-evaluate nil)
                           (org-babel-after-execute-hook nil))
                       (cl-letf (((symbol-function 'org-babel-insert-result)
                                  (lambda (&rest args)
                                    (when (equal (nth 5 (nth 2 args)) target)
                                      (setq insert (anvil-babel--plain args)))
                                    nil))
                                 ((symbol-function 'org-babel-eval-error-notify)
                                  (lambda (exit-code stderr)
                                    (push (list exit-code (substring-no-properties stderr)) notify))))
                         (org-babel-execute-src-block
                          (plist-get request :arg) info (plist-get request :params)
                          (plist-get request :executor-type)))))))))
          (list :status 'done :insert insert :notify (nreverse notify)
                :value (anvil-babel--plain value)))
      (error (list :status 'error :error (error-message-string err)
                   :notify (nreverse notify))))))

;;;###autoload
(defun anvil-babel-worker-run (request-file result-file)
  "Run the block described in REQUEST-FILE and write its outcome to RESULT-FILE.
Called through emacsclient in a worker; return t."
  (let* ((outcome (anvil-babel--worker-execute (anvil-babel--read-file request-file)))
         (text (or (anvil-babel--print outcome)
                   ;; A value or table cell `read' cannot take back travels as its printed text.
                   (anvil-babel--print
                    (thread-first outcome
                                  (plist-put :value (format "%S" (plist-get outcome :value)))
                                  (plist-put :insert
                                             (when-let* ((args (plist-get outcome :insert)))
                                               (cons (format "%S" (car args)) (cdr args))))))
                   (anvil-babel--print (list :status 'error :error "the block's outcome cannot be printed")))))
    (anvil-babel--write-file result-file text)
    t))

;;;###autoload
(defun anvil-babel-worker-exit ()
  "Exit this worker soon, without running `kill-emacs-hook'; return t."
  (run-at-time 0 nil (lambda ()
                       (ignore-errors (server-force-stop))
                       (let ((kill-emacs-hook nil))
                         (kill-emacs 0))))
  t)

;;;; Maintenance

(defun anvil-babel--ensure-timer ()
  "Start the timer that watches workers, once."
  (unless (timerp anvil-babel--maintain-timer)
    (setq anvil-babel--maintain-timer (run-with-timer 1 1 #'anvil-babel--maintain))))

(defvar anvil-babel--last-sweep 0
  "`float-time' of the last idle and warm-pool sweep.")

(defun anvil-babel--maintain ()
  "Watch starting workers; once a minute, retire idle ones and keep some warm."
  (condition-case err
      (progn
        (anvil-babel--check-starting)
        ;; Blocks wait while `anvil-babel-spawn-functions' refuse a worker.
        (when anvil-babel--queue
          (anvil-babel--pump))
        (when (> (- (float-time) anvil-babel--last-sweep) 60)
          (setq anvil-babel--last-sweep (float-time))
          (anvil-babel--sweep))
        (when (and (null anvil-babel--workers) (null anvil-babel--queue)
                   (not anvil-babel-mode))
          (cancel-timer anvil-babel--maintain-timer)
          (setq anvil-babel--maintain-timer nil)))
    (error (message "anvil-babel: %s" (error-message-string err)))))

(defun anvil-babel--sweep ()
  "Stop stale and surplus idle workers, and keep `anvil-babel-keep-warm' ready."
  (let ((idle (seq-filter (lambda (worker) (eq (anvil-babel--worker-state worker) 'ready))
                          anvil-babel--workers)))
    (dolist (worker idle)
      (when (anvil-babel--stale-p worker)
        (anvil-babel--stop worker)
        (setq idle (delq worker idle))))
    ;; Oldest-used first, leaving the most recently used ones warm.
    (setq idle (sort idle (lambda (a b) (< (anvil-babel--worker-last-used a)
                                           (anvil-babel--worker-last-used b)))))
    (while (and (> (length idle) anvil-babel-keep-warm)
                (> (- (float-time) (anvil-babel--worker-last-used (car idle)))
                   anvil-babel-idle-exit))
      (anvil-babel--stop (pop idle))))
  (when (and anvil-babel-mode (anvil-babel--config-quiet-p) (anvil-babel--may-spawn-p))
    (let ((warm (seq-count (lambda (worker)
                             (memq (anvil-babel--worker-state worker) '(starting ready)))
                           anvil-babel--workers)))
      (dotimes (_ (max 0 (- anvil-babel-keep-warm warm)))
        (anvil-babel--spawn)))))

(defun anvil-babel--reap-orphans ()
  "Stop workers left by an Emacs that no longer runs.
A worker's name holds the PID of the Emacs that started it; it is asked
to exit through its own server, never killed by PID."
  (let ((dir (if server-use-tcp server-auth-dir server-socket-dir))
        ;; In a remote directory, its host would be asked about the PIDs.
        (default-directory temporary-file-directory)
        (pattern (concat "\\`" (regexp-quote anvil-babel-daemon-prefix) "\\([0-9]+\\)-[0-9]+\\'")))
    (when (file-directory-p dir)
      (dolist (file (directory-files dir t))
        (let ((name (file-name-nondirectory file)))
          (when (and (string-match pattern name)
                     (/= (string-to-number (match-string 1 name)) (emacs-pid))
                     (not (process-attributes (string-to-number (match-string 1 name)))))
            (make-process :name (format "%s-reap" name)
                          :command (list anvil-babel-emacsclient-bin
                                         (if server-use-tcp "-f" "-s") file
                                         "-e" "(anvil-babel-worker-exit)")
                          :connection-type 'pipe :noquery t :buffer nil
                          :sentinel (lambda (process _event)
                                      (unless (or (process-live-p process)
                                                  (eql (process-exit-status process) 0))
                                        ;; Nobody answered: the file is a leftover.
                                        (ignore-errors (delete-file file)))))))))))

(defun anvil-babel--shutdown ()
  "Kill every worker; for `kill-emacs-hook'."
  (dolist (worker anvil-babel--workers)
    (anvil-babel--kill-tree worker)))

;;;; Commands

(defun anvil-babel-runs ()
  "Return the blocks running or waiting, as plists."
  (append
   (delq nil (mapcar (lambda (worker)
                       (when-let* ((run (anvil-babel--worker-run worker)))
                         (list :id (anvil-babel--run-id run) :label (anvil-babel--run-label run)
                               :worker (anvil-babel--worker-name worker)
                               :seconds (- (float-time) (anvil-babel--run-started run)))))
                     anvil-babel--workers))
   (mapcar (lambda (run)
             (list :id (anvil-babel--run-id run) :label (anvil-babel--run-label run)
                   :worker nil :seconds (- (float-time) (anvil-babel--run-started run))))
           anvil-babel--queue)))

(defun anvil-babel-status ()
  "Return the workers and the blocks they run, as plists."
  (list :workers (mapcar (lambda (worker)
                           (list :name (anvil-babel--worker-name worker)
                                 :state (anvil-babel--worker-state worker)
                                 :stale (and (anvil-babel--stale-p worker) t)
                                 :age (- (float-time) (anvil-babel--worker-started worker))))
                         anvil-babel--workers)
        :runs (anvil-babel-runs)
        :last-failure anvil-babel--last-failure))

(defun anvil-babel-cancel (id)
  "Stop the block of run ID, killing the worker that runs it and its processes."
  (interactive
   (let ((runs (anvil-babel-runs)))
     (unless runs (user-error "No Babel block runs in a worker"))
     (let* ((choices (mapcar (lambda (run)
                               (cons (format "%s (%s, %.0fs)" (plist-get run :label)
                                             (or (plist-get run :worker) "waiting")
                                             (plist-get run :seconds))
                                     (plist-get run :id)))
                             runs))
            (choice (completing-read "Cancel block: " choices nil t)))
       (list (cdr (assoc choice choices))))))
  (if-let* ((run (seq-find (lambda (run) (eql (anvil-babel--run-id run) id)) anvil-babel--queue)))
      (anvil-babel--finish run (list :status 'error :error "cancelled"))
    (when-let* ((worker (seq-find (lambda (worker)
                                    (and (anvil-babel--worker-run worker)
                                         (eql (anvil-babel--run-id (anvil-babel--worker-run worker)) id)))
                                  anvil-babel--workers)))
      (let ((run (anvil-babel--worker-run worker)))
        (setf (anvil-babel--worker-run worker) nil)
        (anvil-babel--kill-tree worker)
        (anvil-babel--finish run (list :status 'error :error "cancelled"))))))

;;;###autoload
(define-minor-mode anvil-babel-mode
  "Run Babel blocks that ask for it in worker Emacs daemons.
A call to `org-babel-execute-src-block' whose PARAMS hold
`:anvil-worker' runs in a worker when the block is eligible (see
`anvil-babel-eligible-p'); others run here.  So does a block that a
command executes, with `anvil-babel-route-commands'.  Workers start on demand,
`anvil-babel-keep-warm' of them stay ready, and they exit after
`anvil-babel-idle-exit' idle seconds or when their configuration
changed.  Never enabled in a worker."
  :global t
  :group 'anvil-babel
  (if anvil-babel-mode
      (if (eq anvil-role 'babel)
          (progn (setq anvil-babel-mode nil)
                 (user-error "A Babel worker does not send blocks to workers"))
        (advice-add 'org-babel-execute-src-block :around #'anvil-babel--execute-advice
                    '((depth . 90)))
        (anvil-babel--route-commands anvil-babel-route-commands)
        (add-hook 'kill-emacs-hook #'anvil-babel--shutdown)
        (anvil-babel--reap-orphans)
        ;; The first warm worker starts a minute on, not amid the startup that enabled the mode.
        (setq anvil-babel--last-sweep (float-time))
        (anvil-babel--ensure-timer))
    (advice-remove 'org-babel-execute-src-block #'anvil-babel--execute-advice)
    (anvil-babel--route-commands nil)
    (let ((queue anvil-babel--queue))
      (setq anvil-babel--queue nil)
      (dolist (run queue)
        (anvil-babel--finish run (list :status 'error :error "anvil-babel-mode was turned off"))))
    ;; Busy workers finish their block, then `anvil-babel--pump' stops them.
    (anvil-babel--pump)
    (unless anvil-babel--workers
      (remove-hook 'kill-emacs-hook #'anvil-babel--shutdown))))

(provide 'anvil-babel)
;;; anvil-babel.el ends here
