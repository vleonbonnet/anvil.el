;;; anvil-stdio-cancel-test.el --- The stdio bridge and cancelled requests -*- lexical-binding: t; -*-

;;; Commentary:

;; A client that gives up waiting for an answer sends
;; notifications/cancelled, and Claude Code, which gives up after 30 s,
;; drops the connection when the answer comes anyway ("Received a
;; response for an unknown message ID").  It then has none of the
;; server's tools, and does not reconnect.  The bridge answers one
;; request at a time, so these tests send a request, its cancellation
;; and a later request at once: the bridge must drop the cancelled
;; answer, announce a list it dropped as changed so that the client
;; lists again, and answer the later request.  They run the real
;; anvil-stdio.sh against tests/anvil-stdio-fake-emacsclient.sh, so
;; they need only bash and coreutils and run on MS-Windows (MSYS2) as
;; well.  Others check the announcements of a changed tool list, after a
;; reply or from the file Emacs keeps its count in while the client
;; sends nothing, the process each request names
;; (`anvil-server-transport-pid'), and which programs a request and the
;; reads of that file start.

;;; Code:

(require 'ert)
(require 'json)
(require 'subr-x)

(defconst anvil-stdio-cancel-test--dir
  (file-name-directory (or load-file-name buffer-file-name))
  "The directory of these tests.")

(defconst anvil-stdio-cancel-test--script
  (expand-file-name "../anvil-stdio.sh" anvil-stdio-cancel-test--dir)
  "The stdio bridge under test.")

(defun anvil-stdio-cancel-test--programs (bash dir)
  "Return an alist of the programs the tests use, as BASH finds them.
DIR is a scratch directory.  The names are bash's own (POSIX names
under MSYS2), so that scripts it runs can start them."
  (let ((probe (expand-file-name "probe.sh" dir)))
    (with-temp-file probe
      (insert "for p in bash base64 sleep timeout rm; do\n"
              "  printf '%s %s\\n' \"$p\" \"$(command -v \"$p\")\"\n"
              "done\n"))
    (with-temp-buffer
      (call-process bash nil t nil probe)
      (delq nil
            (mapcar (lambda (line)
                      (let ((fields (split-string line " " t)))
                        (and (cadr fields) (cons (car fields) (cadr fields)))))
                    (split-string (buffer-string) "\n" t))))))

(defun anvil-stdio-cancel-test--write-script (file bash &rest lines)
  "Write LINES to FILE as an executable script run by BASH."
  (with-temp-file file
    (insert "#!" bash "\n" (string-join lines "\n") "\n"))
  (set-file-modes file #o755))

(defmacro anvil-stdio-cancel-test--with-fake (spec &rest body)
  "Run BODY with a fake emacsclient in a scratch directory.
SPEC is (DIR ENV BASH): DIR is bound to the directory, holding the
fake as `emacsclient', ENV to the environment entries the bridge
needs (the fake's programs, TMPDIR, no timeout supervisor, DIR first
on PATH), and BASH to the bash running the bridge."
  (declare (indent 1))
  (let ((dir (nth 0 spec)) (env (nth 1 spec)) (bash (nth 2 spec)))
    `(let* ((,bash (or (executable-find "bash") (ert-skip "bash unavailable")))
            (,dir (make-temp-file "anvil-stdio-cancel-" t)))
       (unwind-protect
           (let* ((programs (anvil-stdio-cancel-test--programs ,bash ,dir))
                  (,env (list (concat "FAKE_BASE64=" (or (cdr (assoc "base64" programs))
                                                         (ert-skip "base64 unavailable")))
                              (concat "FAKE_SLEEP=" (or (cdr (assoc "sleep" programs))
                                                        (ert-skip "sleep unavailable")))
                              (concat "TMPDIR=" ,dir)
                              "ANVIL_EMACSCLIENT_TIMEOUT=0"
                              (concat "PATH=" ,dir path-separator (getenv "PATH")))))
             (with-temp-buffer
               (insert-file-contents (expand-file-name "anvil-stdio-fake-emacsclient.sh"
                                                       anvil-stdio-cancel-test--dir))
               (goto-char (point-min))
               (delete-region (point) (line-end-position))
               (insert "#!" (cdr (assoc "bash" programs)))
               (write-region nil nil (expand-file-name "emacsclient" ,dir) nil 'silent))
             (set-file-modes (expand-file-name "emacsclient" ,dir) #o755)
             ,@body)
         (delete-directory ,dir t)))))

(defun anvil-stdio-cancel-test--input (&rest messages)
  "Return MESSAGES, JSON-RPC texts, as the lines a client writes."
  (mapconcat (lambda (message) (concat message "\n")) messages ""))

(defun anvil-stdio-cancel-test--cancel (id)
  "Return the notification cancelling request ID, as Claude Code words it."
  (format "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":%s,\"reason\":\"McpError: MCP error -32001: Request timed out\"}}"
          id))

(defun anvil-stdio-cancel-test--request (id method)
  "Return the request ID calling METHOD, as Claude Code words it."
  (format "{\"method\":%S,\"jsonrpc\":\"2.0\",\"id\":%s}" method id))

(defun anvil-stdio-cancel-test--parse (output)
  "Return the messages in OUTPUT, the bridge's lines, parsed."
  (mapcar #'json-read-from-string (split-string output "\n" t)))

(defun anvil-stdio-cancel-test--answer (messages id)
  "Return the answer to request ID among MESSAGES, or nil."
  (seq-find (lambda (message) (equal (alist-get 'id message) id)) messages))

(defun anvil-stdio-cancel-test--methods (messages)
  "Return the methods of the notifications among MESSAGES."
  (delq nil (mapcar (lambda (message) (alist-get 'method message)) messages)))

(defun anvil-stdio-cancel-test--run (env bash input)
  "Run the bridge in ENV with BASH on INPUT, all of it waiting; return its messages."
  (let ((process-environment (append env process-environment)))
    (with-temp-buffer
      (insert input)
      (call-process-region (point-min) (point-max) bash t '(t nil) nil
                           anvil-stdio-cancel-test--script "--server-id=test")
      (anvil-stdio-cancel-test--parse (buffer-string)))))

(ert-deftest anvil-stdio-cancel-test/tools-list-relisted ()
  "A tools/list answer the client cancelled is dropped and the tools announced changed."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let ((messages (anvil-stdio-cancel-test--run
                     env bash
                     (anvil-stdio-cancel-test--input
                      (anvil-stdio-cancel-test--request 1 "tools/list")
                      (anvil-stdio-cancel-test--cancel 1)
                      (anvil-stdio-cancel-test--request 2 "ping")))))
      (should-not (anvil-stdio-cancel-test--answer messages 1))
      (should (anvil-stdio-cancel-test--answer messages 2))
      (should (equal (anvil-stdio-cancel-test--methods messages)
                     '("notifications/tools/list_changed"))))))

(ert-deftest anvil-stdio-cancel-test/resources-list-relisted ()
  "A resources/list answer the client cancelled is dropped and the resources announced changed."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let ((messages (anvil-stdio-cancel-test--run
                     env bash
                     (anvil-stdio-cancel-test--input
                      (anvil-stdio-cancel-test--request 1 "resources/list")
                      (anvil-stdio-cancel-test--cancel 1)
                      (anvil-stdio-cancel-test--request 2 "ping")))))
      (should-not (anvil-stdio-cancel-test--answer messages 1))
      (should (anvil-stdio-cancel-test--answer messages 2))
      (should (equal (anvil-stdio-cancel-test--methods messages)
                     '("notifications/resources/list_changed"))))))

(ert-deftest anvil-stdio-cancel-test/call-dropped ()
  "Any other answer the client cancelled is dropped, an error the bridge makes too."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let ((messages (anvil-stdio-cancel-test--run
                     env bash
                     (anvil-stdio-cancel-test--input
                      (anvil-stdio-cancel-test--request 1 "tools/call")
                      (anvil-stdio-cancel-test--cancel 1)
                      (anvil-stdio-cancel-test--request "\"r-2\"" "fail")
                      (anvil-stdio-cancel-test--cancel "\"r-2\"")
                      (anvil-stdio-cancel-test--request 3 "ping")))))
      (should (equal (mapcar (lambda (message) (alist-get 'id message)) messages)
                     '(3))))))

(ert-deftest anvil-stdio-cancel-test/uncancelled-answered ()
  "Answers the client still waits for are all sent, in order."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let ((messages (anvil-stdio-cancel-test--run
                     env bash
                     (anvil-stdio-cancel-test--input
                      (anvil-stdio-cancel-test--request 1 "tools/list")
                      (anvil-stdio-cancel-test--cancel 7)
                      (anvil-stdio-cancel-test--request 2 "fail")
                      (anvil-stdio-cancel-test--request 3 "ping")))))
      (should (equal (mapcar (lambda (message) (alist-get 'id message)) messages)
                     '(1 2 3)))
      (should (alist-get 'tools (alist-get 'result (car messages))))
      (should (string-match-p "Bridge synthetic error"
                              (alist-get 'message (alist-get 'error (cadr messages))))))))

(ert-deftest anvil-stdio-cancel-test/pipe-left-open ()
  "Over a pipe the client keeps open, the cancellation is seen and the next request answered.
`read -t 0' tells whether a pipe holds input: it must neither miss
the waiting cancellation nor wait for input that is not there."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let* ((process-environment (append (list "FAKE_FIRST_DELAY=1") env process-environment))
           (output (generate-new-buffer " *anvil-stdio-cancel-out*"))
           (errors (generate-new-buffer " *anvil-stdio-cancel-err*"))
           (process (make-process :name "anvil-stdio-cancel" :buffer output
                                  :stderr errors :connection-type 'pipe :noquery t
                                  :command (list bash anvil-stdio-cancel-test--script
                                                 "--server-id=test")))
           (deadline (+ (float-time) 30))
           (messages nil))
      (unwind-protect
          (progn
            (process-send-string
             process
             (anvil-stdio-cancel-test--input
              (anvil-stdio-cancel-test--request 1 "tools/list")
              (anvil-stdio-cancel-test--cancel 1)
              (anvil-stdio-cancel-test--request 2 "ping")))
            ;; The input stays open: the answer to 2 must not wait for more.
            (while (and (< (float-time) deadline)
                        (not (anvil-stdio-cancel-test--answer messages 2)))
              (accept-process-output process 0.1)
              (setq messages (anvil-stdio-cancel-test--parse
                              (with-current-buffer output (buffer-string)))))
            (should (process-live-p process))
            (should (anvil-stdio-cancel-test--answer messages 2))
            (should-not (anvil-stdio-cancel-test--answer messages 1))
            (should (equal (anvil-stdio-cancel-test--methods messages)
                           '("notifications/tools/list_changed")))
            (process-send-eof process)
            (while (and (process-live-p process) (< (float-time) deadline))
              (accept-process-output process 0.1))
            (should-not (process-live-p process)))
        (when (process-live-p process)
          (delete-process process))
        (kill-buffer output)
        (kill-buffer errors)))))

(ert-deftest anvil-stdio-cancel-test/transport-pid ()
  "Each request binds `anvil-server-transport-pid' to the bridge's process.
It is the identifier its parent knows it by, here Emacs: under MSYS2
the Windows one, not the emulation's."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let* ((process-environment (append env process-environment))
           (output (generate-new-buffer " *anvil-stdio-pid-out*"))
           (process (make-process :name "anvil-stdio-pid" :buffer output
                                  :connection-type 'pipe :noquery t
                                  :command (list bash anvil-stdio-cancel-test--script
                                                 "--server-id=test")))
           (pid (process-id process))
           (deadline (+ (float-time) 30)))
      (unwind-protect
          (progn
            (process-send-string process (anvil-stdio-cancel-test--input
                                          (anvil-stdio-cancel-test--request 1 "tools/call")
                                          (anvil-stdio-cancel-test--request 2 "ping")))
            (process-send-eof process)
            (while (and (process-live-p process) (< (float-time) deadline))
              (accept-process-output process 0.1))
            (should-not (process-live-p process))
            (let ((expressions (with-temp-buffer
                                 (insert-file-contents (expand-file-name "expressions" dir))
                                 (split-string (buffer-string) "\n" t))))
              (should (= (length expressions) 2))
              (dolist (expression expressions)
                (should (string-match "(anvil-server-transport-pid \\([0-9]+\\))" expression))
                (should (= (string-to-number (match-string 1 expression)) pid)))))
        (when (process-live-p process)
          (delete-process process))
        (kill-buffer output)))))

(defun anvil-stdio-cancel-test--sequence (messages)
  "Return MESSAGES as a list of answered ids and notification methods, in order."
  (mapcar (lambda (message) (or (alist-get 'id message) (alist-get 'method message)))
          messages))

(ert-deftest anvil-stdio-cancel-test/tools-changed-announced ()
  "Once the tool list's count moves past the one last listed, the tools are announced changed once."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let ((messages (anvil-stdio-cancel-test--run
                     (cons "FAKE_TOOLS_COUNTS=0 0 1 1" env) bash
                     (anvil-stdio-cancel-test--input
                      (anvil-stdio-cancel-test--request 1 "tools/list")
                      (anvil-stdio-cancel-test--request 2 "ping")
                      (anvil-stdio-cancel-test--request 3 "tools/call")
                      (anvil-stdio-cancel-test--request 4 "ping")))))
      (should (equal (anvil-stdio-cancel-test--sequence messages)
                     '(1 2 3 "notifications/tools/list_changed" 4)))
      ;; The count line is not part of the answer.
      (should (alist-get 'tools (alist-get 'result (car messages)))))))

(ert-deftest anvil-stdio-cancel-test/tools-changed-after-relisting ()
  "A list taken after an announcement sets the count later changes are measured from."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let ((messages (anvil-stdio-cancel-test--run
                     (cons "FAKE_TOOLS_COUNTS=0 1 1 1 2" env) bash
                     (anvil-stdio-cancel-test--input
                      (anvil-stdio-cancel-test--request 1 "tools/list")
                      (anvil-stdio-cancel-test--request 2 "ping")
                      (anvil-stdio-cancel-test--request 3 "tools/list")
                      (anvil-stdio-cancel-test--request 4 "ping")
                      (anvil-stdio-cancel-test--request 5 "ping")))))
      (should (equal (anvil-stdio-cancel-test--sequence messages)
                     '(1 2 "notifications/tools/list_changed" 3 4 5
                         "notifications/tools/list_changed"))))))

(ert-deftest anvil-stdio-cancel-test/tools-changed-needs-a-list ()
  "Nothing is announced before the client listed the tools, nor when a cancelled list moved the count."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let ((messages (anvil-stdio-cancel-test--run
                     (cons "FAKE_TOOLS_COUNTS=3 4 5" env) bash
                     (anvil-stdio-cancel-test--input
                      (anvil-stdio-cancel-test--request 1 "ping")
                      (anvil-stdio-cancel-test--request 2 "tools/list")
                      (anvil-stdio-cancel-test--cancel 2)
                      (anvil-stdio-cancel-test--request 3 "ping")))))
      ;; The cancelled list is announced changed, as before; no count was listed.
      (should (equal (anvil-stdio-cancel-test--sequence messages)
                     '(1 "notifications/tools/list_changed" 3))))))

(defun anvil-stdio-cancel-test--listen (id filter)
  "Return the subscriptions/listen request ID for FILTER, JSON, as the SDK words it."
  (format "{\"jsonrpc\":\"2.0\",\"id\":%s,\"method\":\"subscriptions/listen\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"},\"notifications\":%s}}"
          id filter))

(defun anvil-stdio-cancel-test--subscription (message)
  "Return the subscription id in MESSAGE's `_meta', or nil."
  (alist-get 'io.modelcontextprotocol/subscriptionId
             (alist-get '_meta (alist-get 'params message))))

(ert-deftest anvil-stdio-cancel-test/listen-acknowledged ()
  "A subscription is acknowledged for the lists it follows, and its announcements name it."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let* ((messages (anvil-stdio-cancel-test--run
                      (cons "FAKE_TOOLS_COUNTS=0 1" env) bash
                      (anvil-stdio-cancel-test--input
                       (anvil-stdio-cancel-test--listen
                        "\"listen:0\"" "{\"toolsListChanged\":true,\"promptsListChanged\":true}")
                       (anvil-stdio-cancel-test--request 1 "tools/list")
                       (anvil-stdio-cancel-test--request 2 "ping"))))
           (ack (car messages))
           (changed (car (last messages))))
      (should (equal (anvil-stdio-cancel-test--sequence messages)
                     '("notifications/subscriptions/acknowledged" 1 2
                       "notifications/tools/list_changed")))
      (should (equal (anvil-stdio-cancel-test--subscription ack) "listen:0"))
      (should (equal (alist-get 'notifications (alist-get 'params ack))
                     '((toolsListChanged . t))))
      (should (equal (anvil-stdio-cancel-test--subscription changed) "listen:0"))
      ;; Emacs never saw the subscription request.
      (should-not (string-search "subscriptions/listen"
                                 (with-temp-buffer
                                   (insert-file-contents (expand-file-name "requests" dir))
                                   (buffer-string)))))))

(ert-deftest anvil-stdio-cancel-test/listen-cancelled ()
  "Once the client cancels its subscription, announcements go unsolicited."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let ((messages (anvil-stdio-cancel-test--run
                     (cons "FAKE_TOOLS_COUNTS=0 0 1" env) bash
                     (anvil-stdio-cancel-test--input
                      (anvil-stdio-cancel-test--listen "\"listen:0\"" "{\"toolsListChanged\":true}")
                      (anvil-stdio-cancel-test--request 1 "tools/list")
                      (anvil-stdio-cancel-test--cancel "\"listen:0\"")
                      (anvil-stdio-cancel-test--request 2 "ping")))))
      (should (equal (anvil-stdio-cancel-test--sequence messages)
                     '("notifications/subscriptions/acknowledged" 1 2
                       "notifications/tools/list_changed")))
      (should-not (anvil-stdio-cancel-test--subscription (car (last messages)))))))

(defun anvil-stdio-cancel-test--await (process output predicate)
  "Wait up to 30 s for PREDICATE to hold of the messages PROCESS wrote to OUTPUT.
Return the messages."
  (let ((deadline (+ (float-time) 30))
        (messages nil))
    (while (and (< (float-time) deadline)
                (not (funcall predicate messages)))
      (accept-process-output process 0.05)
      (setq messages (anvil-stdio-cancel-test--parse
                      (with-current-buffer output (buffer-string)))))
    messages))

(defun anvil-stdio-cancel-test--linger (process output seconds)
  "Read what PROCESS writes to OUTPUT for SECONDS; return all its messages."
  (let ((deadline (+ (float-time) seconds)))
    (while (< (float-time) deadline)
      (accept-process-output process 0.05)))
  (anvil-stdio-cancel-test--parse (with-current-buffer output (buffer-string))))

(defmacro anvil-stdio-cancel-test--with-bridge (spec &rest body)
  "Run BODY with a bridge reading a pipe left open, in a scratch directory.
SPEC is (PROCESS OUTPUT DIR ENV): PROCESS is bound to the bridge, run
with ENV entries added to the fake's, OUTPUT to the buffer of its
standard output, and DIR to the directory of the fake.  The bridge
gets the end of its input, then is killed if still running."
  (declare (indent 1))
  (let ((process (nth 0 spec)) (output (nth 1 spec)) (dir (nth 2 spec)) (extra (nth 3 spec)))
    `(anvil-stdio-cancel-test--with-fake (,dir env bash)
       (let* ((process-environment (append ,extra env process-environment))
              (,output (generate-new-buffer " *anvil-stdio-poll-out*"))
              (,process (make-process :name "anvil-stdio-poll" :buffer ,output
                                      :stderr (get-buffer-create " *anvil-stdio-poll-err*")
                                      :sentinel #'ignore
                                      :connection-type 'pipe :noquery t
                                      :command (list bash anvil-stdio-cancel-test--script
                                                     "--server-id=test"))))
         (unwind-protect
             (progn ,@body)
           (when (process-live-p ,process)
             (process-send-eof ,process)
             (let ((deadline (+ (float-time) 5)))
               (while (and (process-live-p ,process) (< (float-time) deadline))
                 (accept-process-output ,process 0.05))))
           (when (process-live-p ,process)
             (delete-process ,process))
           (kill-buffer ,output)
           (kill-buffer " *anvil-stdio-poll-err*"))))))

(defun anvil-stdio-cancel-test--write-count (file count)
  "Write COUNT to FILE, as Emacs writes a tool list's count."
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region (format "%d\n" count) nil file nil 'silent)))

(ert-deftest anvil-stdio-cancel-test/tools-changed-while-idle ()
  "A count that moves in Emacs's file is announced while the client sends nothing.
The client lists the tools once.  Emacs then registers a tool and
writes the count to the file its first reply named, and the bridge
announces the change without waiting for a request.  The first
request alone asks Emacs for the file."
  (let ((count-file nil))
    (anvil-stdio-cancel-test--with-bridge
        (process output dir (list "FAKE_TOOLS_COUNTS=0 1" "ANVIL_TOOLS_POLL_SECONDS=0.1"
                                  (concat "FAKE_TOOLS_FILE="
                                          (setq count-file (make-temp-file "anvil-stdio-count-")))))
      (unwind-protect
          (progn
            (anvil-stdio-cancel-test--write-count count-file 0)
            (process-send-string process (anvil-stdio-cancel-test--input
                                          (anvil-stdio-cancel-test--listen
                                           "\"listen:0\"" "{\"toolsListChanged\":true}")
                                          (anvil-stdio-cancel-test--request 1 "tools/list")))
            (should (anvil-stdio-cancel-test--answer
                     (anvil-stdio-cancel-test--await
                      process output (lambda (messages) (anvil-stdio-cancel-test--answer messages 1)))
                     1))
            ;; Unchanged, the count is not announced.
            (should (equal (anvil-stdio-cancel-test--sequence
                            (anvil-stdio-cancel-test--linger process output 0.5))
                           '("notifications/subscriptions/acknowledged" 1)))
            (anvil-stdio-cancel-test--write-count count-file 1)
            (anvil-stdio-cancel-test--await
             process output (lambda (messages) (cdr (anvil-stdio-cancel-test--methods messages))))
            ;; Once only, however many times the file is read, on the subscription.
            (let ((messages (anvil-stdio-cancel-test--linger process output 0.5)))
              (should (equal (anvil-stdio-cancel-test--sequence messages)
                             '("notifications/subscriptions/acknowledged" 1
                               "notifications/tools/list_changed")))
              (should (equal (anvil-stdio-cancel-test--subscription (car (last messages)))
                             "listen:0")))
            ;; The client lists again; the bridge measures from that count.
            (process-send-string process (anvil-stdio-cancel-test--input
                                          (anvil-stdio-cancel-test--request 2 "tools/list")))
            (anvil-stdio-cancel-test--await
             process output (lambda (messages) (anvil-stdio-cancel-test--answer messages 2)))
            (should (equal (anvil-stdio-cancel-test--sequence
                            (anvil-stdio-cancel-test--linger process output 0.5))
                           '("notifications/subscriptions/acknowledged" 1
                             "notifications/tools/list_changed" 2)))
            (let ((expressions (with-temp-buffer
                                 (insert-file-contents (expand-file-name "expressions" dir))
                                 (split-string (buffer-string) "\n" t))))
              (should (= (length expressions) 2))
              (should (string-search "(anvil-server-tools-line \"test\" t)" (car expressions)))
              (should (string-search "(anvil-server-tools-line \"test\" nil)" (cadr expressions)))))
        (delete-file count-file)))))

(ert-deftest anvil-stdio-cancel-test/line-across-polls ()
  "A request whose line comes in parts, across reads of the count, is answered whole."
  (let ((count-file nil))
    (anvil-stdio-cancel-test--with-bridge
        (process output dir (list "FAKE_TOOLS_COUNTS=0" "ANVIL_TOOLS_POLL_SECONDS=0.1"
                                  (concat "FAKE_TOOLS_FILE="
                                          (setq count-file (make-temp-file "anvil-stdio-count-")))))
      (unwind-protect
          (progn
            (anvil-stdio-cancel-test--write-count count-file 0)
            (process-send-string process (anvil-stdio-cancel-test--input
                                          (anvil-stdio-cancel-test--request 1 "tools/list")))
            (anvil-stdio-cancel-test--await
             process output (lambda (messages) (anvil-stdio-cancel-test--answer messages 1)))
            (process-send-string process "{\"method\":\"ping\",\"jsonrpc\":")
            (anvil-stdio-cancel-test--linger process output 0.5)
            (process-send-string process "\"2.0\",\"id\":2}\n")
            (anvil-stdio-cancel-test--await
             process output (lambda (messages) (anvil-stdio-cancel-test--answer messages 2)))
            (should (equal (anvil-stdio-cancel-test--sequence
                            (anvil-stdio-cancel-test--linger process output 0.3))
                           '(1 2)))
            (should (equal (car (last (with-temp-buffer
                                        (insert-file-contents (expand-file-name "requests" dir))
                                        (split-string (buffer-string) "\n" t))))
                           (anvil-stdio-cancel-test--request 2 "ping"))))
        (delete-file count-file)))))

(ert-deftest anvil-stdio-cancel-test/file-gone-asked-again ()
  "A count file that disappears is asked of Emacs again with the next request."
  (let ((count-file nil))
    (anvil-stdio-cancel-test--with-bridge
        (process output dir (list "FAKE_TOOLS_COUNTS=0" "ANVIL_TOOLS_POLL_SECONDS=0.1"
                                  (concat "FAKE_TOOLS_FILE="
                                          (setq count-file (make-temp-file "anvil-stdio-count-")))))
      (unwind-protect
          (progn
            (anvil-stdio-cancel-test--write-count count-file 0)
            (process-send-string process (anvil-stdio-cancel-test--input
                                          (anvil-stdio-cancel-test--request 1 "tools/list")))
            (anvil-stdio-cancel-test--await
             process output (lambda (messages) (anvil-stdio-cancel-test--answer messages 1)))
            (delete-file count-file)
            (anvil-stdio-cancel-test--linger process output 0.5)
            (process-send-string process (anvil-stdio-cancel-test--input
                                          (anvil-stdio-cancel-test--request 2 "ping")))
            (anvil-stdio-cancel-test--await
             process output (lambda (messages) (anvil-stdio-cancel-test--answer messages 2)))
            (should (equal (anvil-stdio-cancel-test--sequence
                            (anvil-stdio-cancel-test--linger process output 0.3))
                           '(1 2)))
            (let ((expressions (with-temp-buffer
                                 (insert-file-contents (expand-file-name "expressions" dir))
                                 (split-string (buffer-string) "\n" t))))
              (should (= (length expressions) 2))
              (dolist (expression expressions)
                (should (string-search "(anvil-server-tools-line \"test\" t)" expression)))))
        (when (file-exists-p count-file)
          (delete-file count-file))))))

(ert-deftest anvil-stdio-cancel-test/no-file-no-poll ()
  "An Emacs that names no file is asked for one on each request, and nothing is announced."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let ((messages (anvil-stdio-cancel-test--run
                     (append (list "FAKE_TOOLS_COUNTS=0 0" "ANVIL_TOOLS_POLL_SECONDS=0.1") env) bash
                     (anvil-stdio-cancel-test--input
                      (anvil-stdio-cancel-test--request 1 "tools/list")
                      (anvil-stdio-cancel-test--request 2 "ping"))))
          (expressions (with-temp-buffer
                         (insert-file-contents (expand-file-name "expressions" dir))
                         (split-string (buffer-string) "\n" t))))
      (should (equal (anvil-stdio-cancel-test--sequence messages) '(1 2)))
      (should (= (length expressions) 2))
      (dolist (expression expressions)
        (should (string-search "(anvil-server-tools-line \"test\" t)" expression))))))

(ert-deftest anvil-stdio-cancel-test/programs-per-request ()
  "A request starts base64, timeout, emacsclient and base64 again, and no other program.
Starting a program costs about 0.1 s under MSYS2, and the bridge's
command substitutions and pipelines once started a dozen per request.
The bridge runs with a PATH holding only logging wrappers for the
programs it may start, and the fake emacsclient."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let* ((programs (anvil-stdio-cancel-test--programs bash dir))
           (posix-bash (cdr (assoc "bash" programs)))
           (calls (expand-file-name "calls" dir)))
      (unless (cdr (assoc "timeout" programs))
        (ert-skip "timeout unavailable"))
      (dolist (name '("base64" "timeout" "rm"))
        (anvil-stdio-cancel-test--write-script
         (expand-file-name name dir) posix-bash
         (format "printf '%%s\\n' %s >>\"${0%%/*}/calls\"" name)
         (format "exec %s \"$@\"" (cdr (assoc name programs)))))
      (let* ((env (append (list (concat "PATH=" dir) "ANVIL_EMACSCLIENT_TIMEOUT=30")
                          (seq-remove (lambda (entry)
                                        (string-match-p "\\`\\(PATH\\|ANVIL_EMACSCLIENT_TIMEOUT\\)=" entry))
                                      env)))
             (messages (anvil-stdio-cancel-test--run
                        env bash
                        (anvil-stdio-cancel-test--input
                         (anvil-stdio-cancel-test--request 1 "tools/list")
                         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"
                         (anvil-stdio-cancel-test--request 2 "ping")))))
        (should (anvil-stdio-cancel-test--answer messages 1))
        (should (anvil-stdio-cancel-test--answer messages 2))
        (should (equal (with-temp-buffer
                         (insert-file-contents calls)
                         (split-string (buffer-string) "\n" t))
                       (append '("base64")
                               (apply #'append
                                      (make-list 3 '("base64" "timeout" "emacsclient" "base64")))
                               '("rm"))))))))

(ert-deftest anvil-stdio-cancel-test/program-moved ()
  "The bridge goes on once an update removes a program from where it found it.
The base64 found first on PATH deletes itself as it runs, leaving the
one in the next directory."
  (anvil-stdio-cancel-test--with-fake (dir env bash)
    (let* ((programs (anvil-stdio-cancel-test--programs bash dir))
           (posix-bash (cdr (assoc "bash" programs)))
           (old (expand-file-name "base64" dir)))
      (anvil-stdio-cancel-test--write-script
       old posix-bash
       (format "[ $# -gt 0 ] || %s -f \"$0\"" (cdr (assoc "rm" programs)))
       (format "exec %s \"$@\"" (cdr (assoc "base64" programs))))
      (let ((messages (anvil-stdio-cancel-test--run
                       env bash
                       (anvil-stdio-cancel-test--input
                        (anvil-stdio-cancel-test--request 1 "ping")
                        (anvil-stdio-cancel-test--request 2 "ping")))))
        (should-not (file-exists-p old))
        (should (anvil-stdio-cancel-test--answer messages 1))
        (should (anvil-stdio-cancel-test--answer messages 2))))))

(ert-deftest anvil-stdio-cancel-test/polls-start-no-program ()
  "Reading the tool list's count while waiting for the client starts no program.
The bridge waits a second, reading the count about twenty times, then
announces a change; only the request starts programs."
  (let ((count-file (make-temp-file "anvil-stdio-count-")))
    (unwind-protect
        (anvil-stdio-cancel-test--with-fake (dir env bash)
          (let* ((programs (anvil-stdio-cancel-test--programs bash dir))
                 (posix-bash (cdr (assoc "bash" programs)))
                 (calls (expand-file-name "calls" dir)))
            (unless (cdr (assoc "timeout" programs))
              (ert-skip "timeout unavailable"))
            (dolist (name '("base64" "timeout" "rm"))
              (anvil-stdio-cancel-test--write-script
               (expand-file-name name dir) posix-bash
               (format "printf '%%s\\n' %s >>\"${0%%/*}/calls\"" name)
               (format "exec %s \"$@\"" (cdr (assoc name programs)))))
            (anvil-stdio-cancel-test--write-count count-file 0)
            (let* ((process-environment
                    (append (list (concat "PATH=" dir) "ANVIL_EMACSCLIENT_TIMEOUT=30"
                                  "FAKE_TOOLS_COUNTS=0" "ANVIL_TOOLS_POLL_SECONDS=0.05"
                                  (concat "FAKE_TOOLS_FILE=" count-file))
                            env process-environment))
                   (output (generate-new-buffer " *anvil-stdio-programs-out*"))
                   (process (make-process :name "anvil-stdio-programs" :buffer output
                                          :sentinel #'ignore :connection-type 'pipe :noquery t
                                          :command (list bash anvil-stdio-cancel-test--script
                                                         "--server-id=test"))))
              (unwind-protect
                  (progn
                    (process-send-string process (anvil-stdio-cancel-test--input
                                                  (anvil-stdio-cancel-test--request 1 "tools/list")))
                    (anvil-stdio-cancel-test--await
                     process output (lambda (messages) (anvil-stdio-cancel-test--answer messages 1)))
                    (anvil-stdio-cancel-test--linger process output 1)
                    (anvil-stdio-cancel-test--write-count count-file 1)
                    (should (anvil-stdio-cancel-test--methods
                             (anvil-stdio-cancel-test--await
                              process output #'anvil-stdio-cancel-test--methods)))
                    (process-send-eof process)
                    (let ((deadline (+ (float-time) 10)))
                      (while (and (process-live-p process) (< (float-time) deadline))
                        (accept-process-output process 0.05)))
                    (should-not (process-live-p process))
                    (should (equal (with-temp-buffer
                                     (insert-file-contents calls)
                                     (split-string (buffer-string) "\n" t))
                                   '("base64" "base64" "timeout" "emacsclient" "base64" "rm"))))
                (when (process-live-p process)
                  (delete-process process))
                (kill-buffer output)))))
      (delete-file count-file))))

(provide 'anvil-stdio-cancel-test)
;;; anvil-stdio-cancel-test.el ends here
