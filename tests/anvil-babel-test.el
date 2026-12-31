;;; anvil-babel-test.el --- Tests for anvil-babel -*- lexical-binding: t; -*-

;;; Commentary:

;; Unit tests run the worker's side in this Emacs: a block executed
;; through `anvil-babel--worker-execute' and replayed with
;; `anvil-babel--apply' must leave the buffer exactly as running the
;; block directly does.  The integration tests start real worker
;; daemons with `-Q' and a test init, their servers in a temporary
;; directory, and are skipped where `emacsclient' cannot be found.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org)
(require 'ob-shell)
(require 'anvil-babel)

(defconst anvil-babel-test--dir
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory of this file.")

(defmacro anvil-babel-test--with-org (text &rest body)
  "Run BODY in an Org buffer visiting a temporary file holding TEXT."
  (declare (indent 1))
  `(let* ((file (make-temp-file "anvil-babel-test-" nil ".org" ,text))
          (buffer (find-file-noselect file)))
     (unwind-protect
         (with-current-buffer buffer
           (let ((org-confirm-babel-evaluate nil))
             ,@body))
       (with-current-buffer buffer (set-buffer-modified-p nil))
       (kill-buffer buffer)
       (delete-file file))))

(defun anvil-babel-test--goto-block ()
  "Move point into the first source block."
  (goto-char (point-min))
  (re-search-forward "^#\\+begin_src")
  (forward-line 1))

(defun anvil-babel-test--through-worker-code ()
  "Run the block at point as a worker would, then replay it here.
Return the outcome."
  (let* ((dir (make-temp-file "anvil-babel-test-run-" t))
         (text (expand-file-name "text" dir))
         (marker (point-marker))
         (request (car (read-from-string
                        (anvil-babel--print
                         (anvil-babel--request nil (org-babel-get-src-block-info 'light)
                                               nil nil text)))))
         (outcome (let ((anvil-role 'babel))
                    (car (read-from-string
                          (anvil-babel--print (anvil-babel--worker-execute request)))))))
    (anvil-babel--apply outcome marker)
    (delete-directory dir t)
    (clrhash anvil-babel--worker-buffers)
    outcome))

;;;; Eligibility

(ert-deftest anvil-babel-test-eligible-shell ()
  "A plain shell block may run in a worker."
  (should (anvil-babel-eligible-p '("sh" "echo hi" ((:results . "output"))) nil)))

(ert-deftest anvil-babel-test-ineligible-blocks ()
  "Lisp, sessions, cached results, async executors and opted-out blocks run here."
  (should-not (anvil-babel-eligible-p '("emacs-lisp" "1" nil) nil))
  (should-not (anvil-babel-eligible-p '("sh" "x" ((:session . "s"))) nil))
  (should (anvil-babel-eligible-p '("sh" "x" ((:session . "none"))) nil))
  (should-not (anvil-babel-eligible-p '("sh" "x" ((:cache . "yes"))) nil))
  (should-not (anvil-babel-eligible-p '("sh" "x" ((:async . "yes"))) nil))
  (should (anvil-babel-eligible-p '("sh" "x" ((:async . "no"))) nil))
  (should-not (anvil-babel-eligible-p '("sh" "x" ((:anvil-worker . "no"))) nil))
  (should-not (anvil-babel-eligible-p '("sh" "x" nil) '((:session . "s")))))

(ert-deftest anvil-babel-test-ineligible-in-worker ()
  "A worker never sends a block on."
  (let ((anvil-role 'babel))
    (should-not (anvil-babel-eligible-p '("sh" "echo hi" nil) nil))))

(ert-deftest anvil-babel-test-eligible-functions-veto ()
  "Any function of `anvil-babel-eligible-functions' returning nil keeps the block here."
  (let ((anvil-babel-eligible-functions (list (lambda (info _params) (not (equal (nth 1 info) "veto"))))))
    (should (anvil-babel-eligible-p '("sh" "ok" nil) nil))
    (should-not (anvil-babel-eligible-p '("sh" "veto" nil) nil))))

;;;; Serialization

(ert-deftest anvil-babel-test-plain-round-trip ()
  "Requests lose what `read' cannot take back, and read back equal."
  (with-temp-buffer
    (insert "abc")
    (let* ((object (list (propertize "x" 'face 'bold) (copy-marker 2) (current-buffer)
                         (make-overlay 1 2) [1 "y"] '(a . b)))
           (plain (anvil-babel--plain object)))
      (should (equal plain (list "x" 2 (buffer-name) nil [1 "y"] '(a . b))))
      (should-not (text-properties-at 0 (car plain)))
      (should (equal (car (read-from-string (anvil-babel--print plain))) plain)))))

(ert-deftest anvil-babel-test-print-refuses-unreadable ()
  "An object `read' cannot take back prints as nil."
  (with-temp-buffer
    (should-not (anvil-babel--print (list (current-buffer))))))

;;;; Worker side, run here

(ert-deftest anvil-babel-test-worker-results-match-direct-run ()
  "Running through the worker code leaves the text a direct run leaves."
  (let ((text "* Test\n#+name: hello\n#+begin_src sh :results output\necho hi\necho there\n#+end_src\n")
        direct through)
    (anvil-babel-test--with-org text
      (anvil-babel-test--goto-block)
      (org-babel-execute-src-block)
      (setq direct (buffer-string)))
    (anvil-babel-test--with-org text
      (anvil-babel-test--goto-block)
      (let ((outcome (anvil-babel-test--through-worker-code)))
        (should (eq (plist-get outcome :status) 'done))
        (should (equal (plist-get outcome :value) "hi\nthere\n")))
      (setq through (buffer-string)))
    (should (string-match-p "#\\+RESULTS: hello\n: hi\n: there" direct))
    (should (equal through direct))))

(ert-deftest anvil-babel-test-worker-uses-unsaved-text ()
  "The worker runs the buffer's text, not the file's."
  (anvil-babel-test--with-org "#+begin_src sh :results output\necho disk\n#+end_src\n"
    (anvil-babel-test--goto-block)
    (delete-region (line-beginning-position) (line-end-position))
    (insert "echo buffer")
    (let ((outcome (anvil-babel-test--through-worker-code)))
      (should (equal (plist-get outcome :value) "buffer\n")))
    (should (string-match-p "^: buffer$" (buffer-string)))))

(ert-deftest anvil-babel-test-worker-replays-error-output ()
  "A failing command's stderr and exit code are shown here as Org shows them."
  (let ((org-babel-error-buffer-name "*anvil-babel-test errors*"))
    (when (get-buffer org-babel-error-buffer-name)
      (kill-buffer org-babel-error-buffer-name))
    (anvil-babel-test--with-org "#+begin_src sh :results output\necho out\necho oops >&2\nexit 3\n#+end_src\n"
      (anvil-babel-test--goto-block)
      (let ((outcome (anvil-babel-test--through-worker-code)))
        (should (equal (caar (plist-get outcome :notify)) 3))
        (should (string-match-p "oops" (cadar (plist-get outcome :notify))))))
    (with-current-buffer org-babel-error-buffer-name
      (should (string-match-p "oops" (buffer-string)))
      (should (string-match-p "exited with code 3" (buffer-string))))
    (kill-buffer org-babel-error-buffer-name)))

(ert-deftest anvil-babel-test-worker-lisp-error ()
  "A block that signals reports its error and inserts nothing."
  (anvil-babel-test--with-org "#+begin_src nosuchlang\nx\n#+end_src\n"
    (anvil-babel-test--goto-block)
    (let ((before (buffer-string))
          (outcome (anvil-babel-test--through-worker-code)))
      (should (eq (plist-get outcome :status) 'error))
      (should (string-match-p "nosuchlang" (plist-get outcome :error)))
      (should (equal (buffer-string) before)))))

(ert-deftest anvil-babel-test-worker-sees-environment-and-prefix ()
  "The block sees this Emacs's environment and prefix argument."
  (anvil-babel-test--with-org "#+begin_src sh :results output\necho $ANVIL_BABEL_TEST_VAR\n#+end_src\n"
    (anvil-babel-test--goto-block)
    (let* ((process-environment (cons "ANVIL_BABEL_TEST_VAR=from-main" process-environment))
           (outcome (anvil-babel-test--through-worker-code)))
      (should (equal (plist-get outcome :value) "from-main\n")))))

;;;; Advice

(ert-deftest anvil-babel-test-advice-routes-only-on-request ()
  "Only calls with `:anvil-worker' and an eligible block are sent away."
  (let (sent)
    (cl-letf (((symbol-function 'anvil-babel--dispatch)
               (lambda (&rest args) (push args sent) 'run)))
      (anvil-babel-test--with-org "#+begin_src sh :results output\necho hi\n#+end_src\n"
        (anvil-babel-test--goto-block)
        (advice-add 'org-babel-execute-src-block :around #'anvil-babel--execute-advice)
        (unwind-protect
            (progn
              (should (equal (org-babel-execute-src-block) "hi\n"))
              (should-not sent)
              (should-not (org-babel-execute-src-block nil nil '((:anvil-worker . t)))))
          (advice-remove 'org-babel-execute-src-block #'anvil-babel--execute-advice))
        (should (= (length sent) 1))
        (should-not (assq :anvil-worker (nth 2 (car sent))))))))

(ert-deftest anvil-babel-test-advice-local-callback ()
  "A block that runs here still tells the callback its outcome."
  (let (outcome)
    (anvil-babel-test--with-org "#+begin_src emacs-lisp\n(+ 1 2)\n#+end_src\n"
      (anvil-babel-test--goto-block)
      (advice-add 'org-babel-execute-src-block :around #'anvil-babel--execute-advice)
      (unwind-protect
          (should (= 3 (org-babel-execute-src-block
                        nil nil (list (anvil-babel-request (lambda (o) (setq outcome o)))))))
        (advice-remove 'org-babel-execute-src-block #'anvil-babel--execute-advice)))
    (should (eq (plist-get outcome :status) 'done))
    (should (eq (plist-get outcome :where) 'local))
    (should (= (plist-get outcome :value) 3))))

(defun anvil-babel-test--merging-advice (fn &optional arg info params executor-type)
  "Outer advice merging PARAMS as Org does, then calling FN.
ARG, INFO and EXECUTOR-TYPE are those of the call."
  (org-babel-merge-params (nth 2 (or info (org-babel-get-src-block-info 'light))) params)
  (funcall fn arg info params executor-type))

(ert-deftest anvil-babel-test-request-survives-param-merging ()
  "Org calls function-valued parameters when merging; a request's callback is not one."
  (let (outcome)
    (anvil-babel-test--with-org "#+begin_src emacs-lisp\n(+ 1 2)\n#+end_src\n"
      (anvil-babel-test--goto-block)
      (advice-add 'org-babel-execute-src-block :around #'anvil-babel--execute-advice '((depth . 90)))
      (advice-add 'org-babel-execute-src-block :around #'anvil-babel-test--merging-advice)
      (unwind-protect
          (should (= 3 (org-babel-execute-src-block
                        nil nil (list (anvil-babel-request (lambda (o) (setq outcome o)))))))
        (advice-remove 'org-babel-execute-src-block #'anvil-babel-test--merging-advice)
        (advice-remove 'org-babel-execute-src-block #'anvil-babel--execute-advice)))
    (should (= (plist-get outcome :value) 3))))

;;;; Commands

(defmacro anvil-babel-test--with-routing (route text &rest body)
  "Run BODY at the first block of TEXT, `anvil-babel-mode' on.
ROUTE is the value of `anvil-babel-route-commands'.  Blocks that would
go to a worker are only recorded, in `sent', by their code."
  (declare (indent 2))
  `(let* ((server-dir (file-name-as-directory (make-temp-file "anvil-babel-srv-" t)))
          (server-auth-dir server-dir)
          (server-socket-dir server-dir)
          (anvil-babel-keep-warm 0)
          (anvil-babel-route-commands ,route)
          (anvil-babel--workers nil)
          (anvil-babel--queue nil)
          (this-command nil)
          (inhibit-message t)
          sent)
     (cl-letf (((symbol-function 'anvil-babel--dispatch)
                (lambda (_arg info &rest _) (push (string-trim (nth 1 info)) sent))))
       (unwind-protect
           (progn
             (anvil-babel-mode 1)
             (anvil-babel-test--with-org ,text
               (anvil-babel-test--goto-block)
               ,@body))
         (anvil-babel-mode -1)
         (anvil-babel--maintain)
         (delete-directory server-dir t)))))

(defconst anvil-babel-test--shell "#+begin_src sh :results output\necho hi\n#+end_src\n"
  "A block that may run in a worker.")

(ert-deftest anvil-babel-test-commands-ask-for-worker ()
  "Each command that executes a block sends it to a worker."
  (dolist (command '(org-ctrl-c-ctrl-c org-babel-execute-maybe org-babel-execute-src-block))
    (ert-info ((symbol-name command))
      (anvil-babel-test--with-routing t anvil-babel-test--shell
        (let ((this-command command))
          (call-interactively command))
        (should (equal sent '("echo hi")))))))

(ert-deftest anvil-babel-test-call-line-asks-for-worker ()
  "The block a `#+call:' line names goes to a worker too."
  (anvil-babel-test--with-routing t
      (concat "#+name: hello\n" anvil-babel-test--shell "\n#+call: hello()\n")
    (re-search-forward "^#\\+call")
    (let ((this-command 'org-ctrl-c-ctrl-c))
      (org-ctrl-c-ctrl-c))
    (should (equal sent '("echo hi")))))

(ert-deftest anvil-babel-test-plain-call-runs-here ()
  "Lisp code that executes a block gets its value, inside a command too."
  (anvil-babel-test--with-routing t anvil-babel-test--shell
    (let ((this-command 'some-export))
      (should (equal (org-babel-execute-src-block) "hi\n")))
    (should-not sent)))

(ert-deftest anvil-babel-test-commands-run-here-by-default ()
  "Without the option, commands run blocks here and carry no advice."
  (should-not (default-value 'anvil-babel-route-commands))
  (anvil-babel-test--with-routing nil anvil-babel-test--shell
    (should-not (advice-member-p #'anvil-babel--command-advice 'org-ctrl-c-ctrl-c))
    (org-ctrl-c-ctrl-c)
    (should-not sent)
    (should (string-match-p "^: hi$" (buffer-string)))))

(ert-deftest anvil-babel-test-reached-block-gives-its-value ()
  "A block reached from the header of another runs here: that one needs its value."
  (dolist (header '(":var x=hello()" ":var x=(org-sbe \"hello\")"))
    (dolist (command '(org-ctrl-c-ctrl-c org-babel-execute-maybe))
      (ert-info ((format "%s %s" command header))
        (anvil-babel-test--with-routing t
            (concat "#+begin_src emacs-lisp " header "\n(concat \"got \" (string-trim x))\n#+end_src\n\n"
                    "#+name: hello\n" anvil-babel-test--shell)
          (funcall command)
          (should-not sent)
          (should (string-match-p "^: got hi$" (buffer-string))))))))

(ert-deftest anvil-babel-test-routed-block-takes-reached-value ()
  "Only the command's own block goes to a worker, with the values it needs."
  (anvil-babel-test--with-routing t
      (concat "#+name: say\n#+begin_src sh :var x=hello()\necho\n#+end_src\n\n"
              "#+name: hello\n" anvil-babel-test--shell "\n#+call: say()\n")
    (let (values)
      (cl-letf (((symbol-function 'anvil-babel--dispatch)
                 (lambda (_arg info &rest _)
                   (push (cons (nth 1 info) (cdr (assq :var (nth 2 info)))) values))))
        (org-ctrl-c-ctrl-c)
        (should (equal values '(("echo" x . "hi\n"))))
        (re-search-forward "^#\\+call")
        (org-ctrl-c-ctrl-c))
      (should (equal values '(("echo" x . "hi\n") ("echo" x . "hi\n")))))))

(defvar anvil-babel-test--put-off nil
  "Call that `anvil-babel-test--put-off-advice' put off.")

(defun anvil-babel-test--put-off-advice (fn &rest args)
  "Keep the call of FN with ARGS for later."
  (setq anvil-babel-test--put-off (cons fn args))
  nil)

(ert-deftest anvil-babel-test-request-survives-putting-off ()
  "Advice that puts the call off runs it in a worker once the command is over."
  (anvil-babel-test--with-routing t anvil-babel-test--shell
    (advice-add 'org-babel-execute-src-block :around #'anvil-babel-test--put-off-advice)
    (unwind-protect
        (org-ctrl-c-ctrl-c)
      (advice-remove 'org-babel-execute-src-block #'anvil-babel-test--put-off-advice))
    (should-not sent)
    (apply anvil-babel-test--put-off)
    (should (equal sent '("echo hi")))))

(ert-deftest anvil-babel-test-decline-tells-callback ()
  "Whoever awaits a block given up learns why; other calls have nobody to tell."
  (let (outcome)
    (anvil-babel-decline (list '(:results . "output")
                               (anvil-babel-request (lambda (o) (setq outcome o))))
                         "no such package")
    (should (equal outcome '(:status error :where local :error "no such package"))))
  (should-not (anvil-babel-decline (list (anvil-babel-request)) "x"))
  (should-not (anvil-babel-decline '((:results . "output")) "x")))

(ert-deftest anvil-babel-test-mode-off-removes-advice ()
  "Turning the mode off leaves Org as it was, turned on twice too."
  (let ((commands '(org-ctrl-c-ctrl-c org-babel-execute-maybe org-babel-execute-src-block
                                      org-babel-get-src-block-info)))
    (cl-flet ((advice () (mapcar (lambda (command)
                                   (let ((n 0))
                                     (advice-mapc (lambda (&rest _) (cl-incf n)) command)
                                     n))
                                 commands)))
      (let ((before (advice)))
        (anvil-babel-test--with-routing t anvil-babel-test--shell
          (should (equal (advice) (cl-mapcar #'+ before '(1 1 2 1))))
          (anvil-babel-mode 1)
          (should (equal (advice) (cl-mapcar #'+ before '(1 1 2 1))))
          (anvil-babel-mode -1)
          (should (equal (advice) before)))))))

;;;; When workers start

(defmacro anvil-babel-test--with-spawn-stub (&rest body)
  "Run BODY with the mode on and an empty pool.
`anvil-babel--spawn' only counts its calls, in `spawned'."
  (declare (indent 0))
  `(let ((anvil-babel--workers nil)
         (anvil-babel--queue nil)
         (anvil-babel-mode t)
         (spawned 0))
     (cl-letf (((symbol-function 'anvil-babel--spawn) (lambda () (cl-incf spawned) nil)))
       ,@body)))

(ert-deftest anvil-babel-test-spawn-functions-hold-workers ()
  "A queued block starts no worker while a spawn function refuses, and one once it allows."
  (anvil-babel-test--with-spawn-stub
    (let* ((allowed nil)
           (anvil-babel-spawn-functions (list (lambda () allowed))))
      (setq anvil-babel--queue (list (anvil-babel--run-create :id 1 :label "waiting")))
      (anvil-babel--pump)
      (should (= spawned 0))
      (setq allowed t)
      (anvil-babel--pump)
      (should (= spawned 1)))))

(ert-deftest anvil-babel-test-warm-pool-waits-for-quiet-config ()
  "The warm pool starts no worker until the configuration stopped changing."
  (let ((file (make-temp-file "anvil-babel-config-")))
    (unwind-protect
        (anvil-babel-test--with-spawn-stub
          (let ((anvil-babel-config-files (list file))
                (anvil-babel-keep-warm 1)
                (anvil-babel-config-quiet 600)
                (anvil-babel-spawn-functions nil))
            (anvil-babel--sweep)
            (should (= spawned 0))
            (set-file-times file (time-subtract nil 3600))
            (anvil-babel--sweep)
            (should (= spawned 1))
            ;; A refusing spawn function holds the warm pool too.
            (let ((anvil-babel-spawn-functions (list #'ignore)))
              (anvil-babel--sweep)
              (should (= spawned 1)))))
      (delete-file file))))

;;;; Real workers

(defvar anvil-babel-test--server-dir nil
  "Server directory of the integration tests' workers.")

(defun anvil-babel-test--worker-init ()
  "Write the init a test worker loads; return its file."
  (let ((file (make-temp-file "anvil-babel-test-init-" nil ".el")))
    (with-temp-file file
      (prin1 `(progn
                (setq anvil-role 'babel
                      server-auth-dir ,anvil-babel-test--server-dir
                      server-socket-dir ,anvil-babel-test--server-dir)
                (add-to-list 'load-path ,(expand-file-name ".." anvil-babel-test--dir))
                (require 'org)
                (require 'ob-shell)
                (require 'anvil-babel))
             (current-buffer)))
    file))

(defmacro anvil-babel-test--with-workers (&rest body)
  "Run BODY with `anvil-babel-mode' on and workers running `-Q' with a test init."
  (declare (indent 0))
  `(let* ((anvil-babel-test--server-dir (file-name-as-directory (make-temp-file "anvil-babel-srv-" t)))
          (server-auth-dir anvil-babel-test--server-dir)
          (server-socket-dir anvil-babel-test--server-dir)
          (init (anvil-babel-test--worker-init))
          (anvil-babel-spawn-arguments (list "-Q" "-l" init))
          (anvil-babel-config-files (list init))
          (anvil-babel-keep-warm 0)
          (anvil-babel--workers nil)
          (anvil-babel--queue nil)
          (anvil-babel--spawn-failures 0))
     (unwind-protect
         (progn (anvil-babel-mode 1) ,@body)
       (anvil-babel-mode -1)
       (anvil-babel--shutdown)
       (when (timerp anvil-babel--maintain-timer)
         (cancel-timer anvil-babel--maintain-timer)
         (setq anvil-babel--maintain-timer nil))
       (delete-file init)
       (ignore-errors (delete-directory anvil-babel-test--server-dir t)))))

(defun anvil-babel-test--wait (predicate seconds)
  "Process events until PREDICATE holds or SECONDS pass; return its value."
  (let ((deadline (+ (float-time) seconds)) value)
    (while (and (not (setq value (funcall predicate))) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    value))

(defun anvil-babel-test--client-available-p ()
  "Return non-nil when emacsclient can be run."
  (or (file-executable-p anvil-babel-emacsclient-bin)
      (executable-find anvil-babel-emacsclient-bin)))

(ert-deftest anvil-babel-test-real-worker-keeps-emacs-responsive ()
  "A block sleeping in a worker leaves timers running here, then its results land."
  (skip-unless (anvil-babel-test--client-available-p))
  (anvil-babel-test--with-workers
    (anvil-babel-test--with-org "#+name: nap\n#+begin_src sh :results output\nsleep 3\necho rested\n#+end_src\n"
      (anvil-babel-test--goto-block)
      (let ((ticks 0) outcome timer)
        (setq timer (run-with-timer 0.1 0.1 (lambda () (cl-incf ticks))))
        (unwind-protect
            (progn
              (should-not (org-babel-execute-src-block
                           nil nil (list (anvil-babel-request (lambda (o) (setq outcome o))))))
              (should (anvil-babel-test--wait (lambda () outcome) 120)))
          (cancel-timer timer))
        (should (eq (plist-get outcome :status) 'done))
        (should (eq (plist-get outcome :where) 'worker))
        (should (equal (plist-get outcome :value) "rested\n"))
        ;; Three seconds of sleep at ten ticks a second, counting none of the startup.
        (should (> ticks 25))
        (should (string-match-p "#\\+RESULTS: nap\n: rested" (buffer-string)))))))

(ert-deftest anvil-babel-test-real-workers-run-in-parallel ()
  "Two blocks at once get two workers."
  (skip-unless (anvil-babel-test--client-available-p))
  (anvil-babel-test--with-workers
    (anvil-babel-test--with-org "#+begin_src sh :results output\nsleep 2\necho one\n#+end_src\n\n#+begin_src sh :results output\nsleep 2\necho two\n#+end_src\n"
      (let (outcomes)
        (goto-char (point-min))
        (dotimes (_ 2)
          (re-search-forward "^#\\+begin_src")
          (org-babel-execute-src-block nil nil (list (anvil-babel-request (lambda (o) (push o outcomes))))))
        (should (anvil-babel-test--wait (lambda () (= (length outcomes) 2)) 120))
        (should (equal (sort (mapcar (lambda (o) (plist-get o :value)) outcomes) #'string<)
                       '("one\n" "two\n")))
        (should-not (equal (plist-get (car outcomes) :worker) (plist-get (cadr outcomes) :worker)))))))

(ert-deftest anvil-babel-test-real-worker-stale-config ()
  "A worker whose configuration changed exits, and the next block gets a fresh one."
  (skip-unless (anvil-babel-test--client-available-p))
  (anvil-babel-test--with-workers
    (anvil-babel-test--with-org "#+begin_src sh :results output\necho fresh\n#+end_src\n"
      (anvil-babel-test--goto-block)
      (let (first second)
        (org-babel-execute-src-block nil nil (list (anvil-babel-request (lambda (o) (setq first o)))))
        (should (anvil-babel-test--wait (lambda () first) 120))
        (set-file-times (car anvil-babel-config-files) (time-add nil 5))
        (org-babel-execute-src-block nil nil (list (anvil-babel-request (lambda (o) (setq second o)))))
        (should (anvil-babel-test--wait (lambda () second) 120))
        (should (equal (plist-get second :value) "fresh\n"))
        (should-not (equal (plist-get first :worker) (plist-get second :worker)))))))

(ert-deftest anvil-babel-test-real-worker-cancel ()
  "Cancelling a block ends its worker and reports the block cancelled."
  (skip-unless (anvil-babel-test--client-available-p))
  (anvil-babel-test--with-workers
    (anvil-babel-test--with-org "#+begin_src sh :results output\nsleep 60\n#+end_src\n"
      (anvil-babel-test--goto-block)
      (let (outcome)
        (org-babel-execute-src-block nil nil (list (anvil-babel-request (lambda (o) (setq outcome o)))))
        (should (anvil-babel-test--wait (lambda () (plist-get (car (anvil-babel-runs)) :worker)) 120))
        (anvil-babel-cancel (plist-get (car (anvil-babel-runs)) :id))
        (should (anvil-babel-test--wait (lambda () outcome) 30))
        (should (equal (plist-get outcome :error) "cancelled"))
        (should (anvil-babel-test--wait (lambda () (null (anvil-babel--live-workers))) 30))))))

;;;; The org-eval-babel tool

(require 'anvil-org)
(require 'anvil-eval)

(defun anvil-babel-test--job-result (job-id seconds)
  "Wait up to SECONDS for JOB-ID to settle; return `anvil-eval--result' text."
  (anvil-babel-test--wait
   (lambda () (let ((text (anvil-eval--result job-id)))
                (and (not (string-match-p "status: running" text)) text)))
   seconds))

(defun anvil-babel-test--with-tool-file (text fn)
  "Write TEXT to an allowed Org file and call FN with its path."
  (let ((path (make-temp-file "anvil-babel-tool-" nil ".org" text)))
    (unwind-protect
        (let ((anvil-org-allowed-files (list path))
              (anvil-org-allowed-files-enabled t))
          (funcall fn path))
      (when-let* ((buffer (find-buffer-visiting path)))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-file path))))

(ert-deftest anvil-babel-test-tool-local-block-through-deferred-job ()
  "With the mode on, a Lisp block still runs here and its job settles as before."
  (let ((anvil-babel--workers nil) (anvil-babel--queue nil) (anvil-babel-keep-warm 0))
    (unwind-protect
        (progn
          (anvil-babel-mode 1)
          (anvil-babel-test--with-tool-file
           "#+name: sum\n#+begin_src emacs-lisp\n(+ 2 3)\n#+end_src\n"
           (lambda (path)
             (let ((result (anvil-babel-test--job-result
                            (anvil-org--tool-eval-babel nil nil "sum") 30)))
               (should (string-match-p "status: done" result))
               (should (string-match-p ":result 5" result))
               (should (string-match-p ":where local" result))
               (should (string-match-p ":saved t" result))
               (should (string-match-p "#\\+RESULTS: sum\n: 5"
                                       (with-temp-buffer (insert-file-contents path) (buffer-string))))))))
      (anvil-babel-mode -1))))

(ert-deftest anvil-babel-test-tool-shell-block-in-worker ()
  "A shell block run by the tool goes to a worker; its job settles once results are saved."
  (skip-unless (anvil-babel-test--client-available-p))
  (anvil-babel-test--with-workers
    (anvil-babel-test--with-tool-file
     "#+name: greet\n#+begin_src sh :results output\nsleep 1\necho from-worker\n#+end_src\n"
     (lambda (path)
       (let ((job (anvil-org--tool-eval-babel nil nil "greet")))
         (should (string-match-p "status: running" (anvil-eval--result job)))
         (let ((result (anvil-babel-test--job-result job 120)))
           (should (string-match-p "status: done" result))
           (should (string-match-p ":where worker" result))
           (should (string-match-p ":saved t" result))
           (should (string-match-p "#\\+RESULTS: greet\n: from-worker"
                                   (with-temp-buffer (insert-file-contents path) (buffer-string))))))))))

(ert-deftest anvil-eval-test-deferred-job ()
  "A job started for work elsewhere runs until settled, once."
  (let ((job (anvil-eval-job-start "(work)")))
    (should (string-match-p "status: running" (anvil-eval--result job)))
    (anvil-eval-job-settle job 'done '(:value 1))
    (should (string-match-p "status: done" (anvil-eval--result job)))
    (should (string-match-p "(:value 1)" (anvil-eval--result job)))
    (anvil-eval-job-settle job 'error "late")
    (should (string-match-p "status: done" (anvil-eval--result job)))))

(ert-deftest anvil-babel-test-reap-asks-this-machine ()
  "Workers of another running Emacs stay, in a remote `default-directory' too."
  (let* ((dir (make-temp-file "anvil-babel-reap-" t))
         (server-use-tcp nil)
         (server-socket-dir dir)
         (parent (alist-get 'ppid (process-attributes (emacs-pid))))
         reaped)
    (unwind-protect
        (progn
          (write-region "" nil (expand-file-name (format "%s%d-1" anvil-babel-daemon-prefix parent) dir)
                        nil 'silent)
          (cl-letf (((symbol-function 'make-process)
                     (lambda (&rest args) (push (plist-get args :name) reaped))))
            (let ((default-directory "/elsewhere:/")
                  (file-name-handler-alist
                   (list (cons "\\`/elsewhere:"
                               (lambda (operation &rest args)
                                 ;; It runs no such process.
                                 (unless (eq operation 'process-attributes)
                                   (let ((file-name-handler-alist nil))
                                     (apply operation args))))))))
              (anvil-babel--reap-orphans)))
          (should-not reaped))
      (delete-directory dir t))))

(provide 'anvil-babel-test)
;;; anvil-babel-test.el ends here
