;;; anvil-org-tasks-test.el --- Tests for anvil-org-tasks -*- lexical-binding: t; -*-

;;; Commentary:

;; The rules are tested on the search itself.  The tests of the tool as
;; clients call it start the REPL of `anvil-offload' and need
;; ANVIL_SLOW_TESTS=1.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'anvil-server)
(require 'anvil-org-tasks)

(defconst anvil-org-tasks-test--keywords '((sequence "TODO" "NEXT" "|" "DONE" "CANCELED"))
  "Value of `org-todo-keywords' for the tests.")

(defmacro anvil-org-tasks-test--with-files (contents &rest body)
  "Run BODY with `anvil-org-allowed-files' naming files of CONTENTS, a list of texts.
The files are 1.org, 2.org and so on, in the order of CONTENTS."
  (declare (indent 1))
  `(let* ((dir (file-name-as-directory (file-truename (make-temp-file "anvil-org-tasks-" t))))
          (n 0)
          (anvil-org-allowed-files
           (mapcar (lambda (text)
                     (let ((file (expand-file-name (format "%d.org" (cl-incf n)) dir))
                           (coding-system-for-write 'utf-8-unix))
                       (write-region text nil file nil 'silent)
                       file))
                   ,contents))
          (anvil-org-allowed-files-enabled t)
          (org-todo-keywords anvil-org-tasks-test--keywords)
          (org-id-track-globally nil)
          (org-id-locations nil))
     (unwind-protect
         (progn ,@body)
       (delete-directory dir t))))

(defun anvil-org-tasks-test--task (title id &rest properties)
  "Return the text of a heading TITLE with ID and PROPERTIES, a list of lines."
  (concat "* " title "\n:PROPERTIES:\n"
          (and id (format ":ID: %s\n" id))
          (mapconcat (lambda (line) (concat line "\n")) properties "")
          ":END:\n"))

(defun anvil-org-tasks-test--ready ()
  "Return the ready tasks, a list of alists."
  (json-parse-string (anvil-org-tasks--search anvil-org-allowed-files org-todo-keywords)
                     :object-type 'alist :array-type 'list))

(defun anvil-org-tasks-test--ready-ids ()
  "Return the IDs of the ready tasks."
  (mapcar (lambda (task) (alist-get 'id task)) (anvil-org-tasks-test--ready)))

;;;; The rules

(ert-deftest anvil-org-tasks-test-rules ()
  "A ready task has an ID, waits in a state, is free, and depends on done tasks."
  (anvil-org-tasks-test--with-files
      (list (concat
             (anvil-org-tasks-test--task "TODO Free" "free")
             (anvil-org-tasks-test--task "NEXT Empty owner" "empty-owner" ":OWNER:")
             (anvil-org-tasks-test--task "TODO Owned" "owned" ":OWNER: someone")
             (anvil-org-tasks-test--task "DONE Finished" "finished")
             (anvil-org-tasks-test--task "CANCELED Dropped" "dropped")
             (anvil-org-tasks-test--task "A note" "note")
             (anvil-org-tasks-test--task "TODO No ID" nil ":OWNER:")
             "* TODO No properties\n"))
    (should (equal (anvil-org-tasks-test--ready-ids) '("free" "empty-owner")))))

(ert-deftest anvil-org-tasks-test-dependencies ()
  "Every task that DEPENDS links to must be done, in whatever file it is."
  (anvil-org-tasks-test--with-files
      (list (concat
             (anvil-org-tasks-test--task "TODO a" "one-done" ":DEPENDS: [[id:finished][Finished]]")
             (anvil-org-tasks-test--task "TODO b" "bare-link" ":DEPENDS: [[id:finished]]")
             (anvil-org-tasks-test--task "TODO c" "both-done"
                                         ":DEPENDS: [[id:finished][Finished]], [[id:dropped][Dropped]]")
             (anvil-org-tasks-test--task "TODO d" "one-of-two" ":DEPENDS: [[id:finished][F]] [[id:open][O]]")
             (anvil-org-tasks-test--task "TODO e" "two-lines" ":DEPENDS: [[id:finished][F]]"
                                         ":DEPENDS+: [[id:open][O]]")
             (anvil-org-tasks-test--task "TODO f" "unknown" ":DEPENDS: [[id:nowhere][Gone]]")
             (anvil-org-tasks-test--task "TODO g" "on-a-note" ":DEPENDS: [[id:note][Note]]"))
            (concat
             (anvil-org-tasks-test--task "DONE Finished" "finished")
             (anvil-org-tasks-test--task "CANCELED Dropped" "dropped")
             (anvil-org-tasks-test--task "TODO Open" "open" ":OWNER: someone")
             (anvil-org-tasks-test--task "Note" "note")))
    (should (equal (anvil-org-tasks-test--ready-ids) '("one-done" "bare-link" "both-done")))))

(ert-deftest anvil-org-tasks-test-states-of-each-file ()
  "A state is done as the file that holds the task says, not the one that links to it."
  (anvil-org-tasks-test--with-files
      (list (concat "#+TODO: OPEN | SHIPPED\n"
                    (anvil-org-tasks-test--task "OPEN a" "own-words" ":DEPENDS: [[id:finished][F]]")
                    (anvil-org-tasks-test--task "SHIPPED b" "shipped"))
            (concat (anvil-org-tasks-test--task "DONE Finished" "finished")
                    (anvil-org-tasks-test--task "TODO c" "on-shipped" ":DEPENDS: [[id:shipped][S]]")))
    (should (equal (anvil-org-tasks-test--ready-ids) '("own-words" "on-shipped")))))

(ert-deftest anvil-org-tasks-test-answer ()
  "Tasks come by file and line, with the headline alone."
  (anvil-org-tasks-test--with-files
      (list (concat "#+title: é\n\n" (anvil-org-tasks-test--task "NEXT [#A] Écrire *la* suite :tag:" "a")
                    "text\n\n*" (anvil-org-tasks-test--task "TODO done is a word here" "b"))
            (anvil-org-tasks-test--task "TODO Other" "c"))
    (setq anvil-org-allowed-files
          (append (reverse anvil-org-allowed-files) (list (expand-file-name "gone.org" dir))))
    (let ((first (expand-file-name "1.org" dir)))
      (should (equal (anvil-org-tasks-test--ready)
                     `(((id . "a") (file . ,first) (line . 3)
                        (headline . "Écrire *la* suite") (state . "NEXT"))
                       ((id . "b") (file . ,first) (line . 9)
                        (headline . "done is a word here") (state . "TODO"))
                       ((id . "c") (file . ,(expand-file-name "2.org" dir)) (line . 1)
                        (headline . "Other") (state . "TODO"))))))))

(ert-deftest anvil-org-tasks-test-none ()
  "Without a ready task the answer is an empty array."
  (anvil-org-tasks-test--with-files (list "" "* TODO x\n")
    (should (equal (anvil-org-tasks--search anvil-org-allowed-files org-todo-keywords) "[]"))))

(ert-deftest anvil-org-tasks-test-id-outside-properties ()
  "An ID counts only in the properties of a heading."
  (anvil-org-tasks-test--with-files
      (list (concat ":PROPERTIES:\n:ID: file\n:END:\n"
                    "* TODO In the text\nsome text\n:ID: text\n"
                    "* TODO In a drawer\n:LOGBOOK:\n:ID: drawer\n:END:\n"
                    "* TODO Lower case\n:properties:\n:id: lower\n:end:\n:ID: again\n"))
    (should (equal (anvil-org-tasks-test--ready-ids) '("lower")))))

(ert-deftest anvil-org-tasks-test-dos-file ()
  "A file with CR LF line ends reads as any other, whatever the default coding."
  (anvil-org-tasks-test--with-files
      (list (string-replace "\n" "\r\n"
                            (concat "#+TODO: OPEN | SHIPPED\n"
                                    (anvil-org-tasks-test--task "SHIPPED a" "a")
                                    (anvil-org-tasks-test--task "OPEN b" "b" ":DEPENDS: [[id:a][A]]" ":OWNER:"))))
    (let ((coding-system-for-read 'utf-8-unix))
      (should (equal (mapcar (lambda (task) (cons (alist-get 'id task) (alist-get 'headline task)))
                             (anvil-org-tasks-test--ready))
                     '(("b" . "b")))))))

(ert-deftest anvil-org-tasks-test-no-hook ()
  "The search runs no hook of the user's Org buffers."
  (let* ((ran 0)
         (org-mode-hook (list (lambda () (cl-incf ran)))))
    (anvil-org-tasks-test--with-files (list (anvil-org-tasks-test--task "TODO a" "a"))
      (should (equal (anvil-org-tasks-test--ready-ids) '("a")))
      (should (= ran 0)))))

;;;; Which files

(ert-deftest anvil-org-tasks-test-files ()
  "The allowed files are searched; the agenda's, when any file is allowed."
  (cl-letf (((symbol-function 'org-agenda-files) (lambda (&rest _) '("agenda.org"))))
    (let ((anvil-org-allowed-files '("a.org"))
          (anvil-org-allowed-files-enabled t))
      (should (equal (anvil-org-tasks--files) '("a.org")))
      (setq anvil-org-allowed-files nil)
      (should-not (anvil-org-tasks--files))
      (setq anvil-org-allowed-files-enabled nil)
      (should (equal (anvil-org-tasks--files) '("agenda.org"))))))

;;;; The tools

(defmacro anvil-org-tasks-test--with-tools (&rest body)
  "Run BODY with the tools registered, and nothing else."
  (declare (indent 0))
  `(let ((anvil-server--tools (make-hash-table :test 'equal))
         (anvil-server--tools-list-cache (make-hash-table :test 'equal))
         (anvil-server--deferred (make-hash-table :test 'equal))
         (anvil-server--running t))
     (anvil-org-tasks-enable)
     ,@body))

(defun anvil-org-tasks-test--call (tool &optional arguments)
  "Return the raw answer to a call of TOOL with ARGUMENTS, an alist."
  (anvil-server-process-jsonrpc
   (json-encode `((jsonrpc . "2.0") (id . 1) (method . "tools/call")
                  (params . ((name . ,tool) (arguments . ,(or arguments (make-hash-table)))))))
   anvil-org--server-id))

(defun anvil-org-tasks-test--result (answer)
  "Return ANSWER's result as (TEXT . IS-ERROR)."
  (let ((result (alist-get 'result (json-parse-string answer :object-type 'alist :false-object nil))))
    (cons (alist-get 'text (aref (alist-get 'content result) 0))
          (alist-get 'isError result))))

(defun anvil-org-tasks-test--job (answer)
  "Return the job of ANSWER, which must be a deferred one."
  (should (string-prefix-p "anvil-deferred:" answer))
  (nth 1 (split-string answer ":")))

(ert-deftest anvil-org-tasks-test-module ()
  "The module adds its two tools and takes them away."
  (require 'anvil)
  (should-not (memq 'org-tasks (append (default-value 'anvil-modules)
                                       (default-value 'anvil-optional-modules))))
  (anvil-org-tasks-test--with-tools
    (let ((tools (anvil-server--get-server-tools anvil-org--server-id)))
      (should (equal (sort (hash-table-keys tools) #'string<)
                     '("org-find-ready-tasks" "org-get-task-location")))
      (anvil-org-tasks-disable)
      (should (= 0 (hash-table-count tools))))))

(ert-deftest anvil-org-tasks-test-client-gets-answer-later ()
  "A client that can wait gets the ready tasks once the subprocess found them."
  (skip-unless (getenv "ANVIL_SLOW_TESTS"))
  (anvil-org-tasks-test--with-tools
    (anvil-org-tasks-test--with-files
        (list "#+TODO: OPEN | SHIPPED\r\n* OPEN É\r\n:PROPERTIES:\r\n:ID: a\r\n:END:\r\n"
              (anvil-org-tasks-test--task "NEXT b" "b")
              (anvil-org-tasks-test--task "CANCELED c" "c"))
      (unwind-protect
          (let* ((job (anvil-org-tasks-test--job
                       (let ((anvil-server-deferrable t))
                         (anvil-org-tasks-test--call "org-find-ready-tasks"))))
                 (answer (anvil-server-deferred-poll job)))
            (should (equal answer "-"))
            (with-timeout (60 (ert-fail "No answer came"))
              (while (equal (setq answer (anvil-server-deferred-poll job)) "-")
                (accept-process-output nil 0.05)))
            (pcase-let ((`(,text . ,failed) (anvil-org-tasks-test--result answer)))
              (should-not failed)
              (should (equal text (anvil-org-tasks--search anvil-org-allowed-files org-todo-keywords)))
              (should (equal (mapcar (lambda (task) (alist-get 'headline task))
                                     (json-parse-string text :object-type 'alist))
                             '("É" "b")))))
        (anvil-offload-stop-repl)))))

(ert-deftest anvil-org-tasks-test-other-client-waits ()
  "A client that cannot take the answer later gets it at once."
  (skip-unless (getenv "ANVIL_SLOW_TESTS"))
  (anvil-org-tasks-test--with-tools
    (anvil-org-tasks-test--with-files (list (anvil-org-tasks-test--task "NEXT b" "b"))
      (unwind-protect
          (should (equal (anvil-org-tasks-test--result (anvil-org-tasks-test--call "org-find-ready-tasks"))
                         (list (anvil-org-tasks--search anvil-org-allowed-files org-todo-keywords))))
        (anvil-offload-stop-repl)))))

(defmacro anvil-org-tasks-test--with-future (&rest body)
  "Run BODY, where the subprocess is only `future', which BODY settles."
  (declare (indent 0))
  `(let ((future (make-anvil-future :id 1 :status 'pending))
         killed)
     (cl-letf (((symbol-function 'anvil-offload) (lambda (&rest _) future))
               ((symbol-function 'anvil-future-kill)
                (lambda (f) (setq killed t) (setf (anvil-future--status f) 'killed))))
       (anvil-org-tasks-test--with-tools
         (let ((job (anvil-org-tasks-test--job
                     (let ((anvil-server-deferrable t))
                       (anvil-org-tasks-test--call "org-find-ready-tasks")))))
           ,@body)))))

(ert-deftest anvil-org-tasks-test-failure-reaches-client ()
  "An error in the subprocess is the tool's."
  (anvil-org-tasks-test--with-future
    (setf (anvil-future--status future) 'error
          (anvil-future--err future) "(file-missing \"x.org\")")
    (pcase-let ((`(,text . ,failed) (anvil-org-tasks-test--result (anvil-server-deferred-poll job))))
      (should failed)
      (should (string-match-p "file-missing" text))
      (should-not killed))))

(ert-deftest anvil-org-tasks-test-gives-up ()
  "A search that takes too long is stopped, and the client told."
  (anvil-org-tasks-test--with-future
    (should (equal (anvil-server-deferred-poll job) "-"))
    (should-not killed)
    (setf (anvil-future--created-at future) (- (float-time) anvil-org-tasks-timeout 1))
    (pcase-let ((`(,text . ,failed) (anvil-org-tasks-test--result (anvil-server-deferred-poll job))))
      (should failed)
      (should (string-match-p "more than 120 seconds" text))
      (should killed))))

(ert-deftest anvil-org-tasks-test-client-gone ()
  "When the client stops waiting the search is forgotten, its REPL left to others."
  (anvil-org-tasks-test--with-future
    (anvil-server-deferred-cancel job)
    (should (eq (anvil-future-status future) 'cancelled))
    (should-not killed)))

(ert-deftest anvil-org-tasks-test-location ()
  "The location of a task is its file, line and outline path."
  (anvil-org-tasks-test--with-tools
    (anvil-org-tasks-test--with-files
        (list "* TODO x\n"
              (concat "text\n* Top\n** TODO [#B] Middle :tag:\n*" (anvil-org-tasks-test--task "TODO Low" "low")
                      "**" (anvil-org-tasks-test--task "NEXT Lower" "lower")))
      (dolist (uuid '("lower" "org://lower"))
        (pcase-let ((`(,text . ,failed)
                     (anvil-org-tasks-test--result
                      (anvil-org-tasks-test--call "org-get-task-location" `((uuid . ,uuid))))))
          (should-not failed)
          (should (equal (json-parse-string text :object-type 'alist)
                         `((file . ,(expand-file-name "2.org" dir)) (line . 8)
                           (headline-path . "Top/Low/Lower"))))))
      (pcase-let ((`(,text . ,failed)
                   (anvil-org-tasks-test--result
                    (anvil-org-tasks-test--call "org-get-task-location" '((uuid . "nowhere"))))))
        (should failed)
        (should (string-match-p "nowhere" text))))))

(provide 'anvil-org-tasks-test)
;;; anvil-org-tasks-test.el ends here
