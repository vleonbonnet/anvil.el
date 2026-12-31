;;; anvil-claude-code-test.el --- Tests for anvil-claude-code -*- lexical-binding: t; -*-

;;; Commentary:

;; Every test writes the configuration of a home directory of its own.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'anvil-server)
(require 'anvil-claude-code)

(defvar anvil-claude-code-test--file nil
  "Configuration file of the running test.")

(defmacro anvil-claude-code-test--with-config (text &rest body)
  "Run BODY with a configuration file holding TEXT, or none when TEXT is nil."
  (declare (indent 1))
  `(let* ((home (file-name-as-directory (file-truename (make-temp-file "anvil-claude-code-" t))))
          (anvil-claude-code-test--file (expand-file-name ".claude.json" home))
          (anvil-claude-code-config-file anvil-claude-code-test--file)
          (anvil-claude-code-servers '(("tools" . "emacs-eval") ("eval" . "anvil")))
          (inhibit-message t))
     (unwind-protect
         (progn
           (when ,text
             (anvil-claude-code-test--write ,text))
           ,@body)
       (delete-directory home t))))

(defun anvil-claude-code-test--write (text)
  "Write TEXT to the configuration file, readable by the user only."
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region text nil anvil-claude-code-test--file nil 'silent))
  (set-file-modes anvil-claude-code-test--file #o600))

(defun anvil-claude-code-test--text ()
  "Return the text of the configuration file."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents anvil-claude-code-test--file))
    (buffer-string)))

(defun anvil-claude-code-test--servers ()
  "Return the servers of the configuration file, as an alist."
  (alist-get 'mcpServers (json-parse-string (anvil-claude-code-test--text) :object-type 'alist)))

(defun anvil-claude-code-test--files ()
  "Return the names of the files beside the configuration, it included."
  (directory-files (file-name-directory anvil-claude-code-test--file) nil "[^.]"))

(defconst anvil-claude-code-test--bridge
  (expand-file-name "anvil-stdio.sh" (file-name-directory (locate-library "anvil-server")))
  "The bridge the entries name.")

(ert-deftest anvil-claude-code-test-registers ()
  "Each server becomes an entry running the bridge with its server ID."
  (anvil-claude-code-test--with-config "{\"numStartups\": 3}"
    (should (anvil-claude-code-register))
    (should (equal (anvil-claude-code-test--servers)
                   `((tools (command . "bash")
                            (args . [,anvil-claude-code-test--bridge "--server-id=emacs-eval"]))
                     (eval (command . "bash")
                           (args . [,anvil-claude-code-test--bridge "--server-id=anvil"])))))))

(ert-deftest anvil-claude-code-test-second-time-writes-nothing ()
  "Once the entries are there, the file is left alone."
  (anvil-claude-code-test--with-config "{}"
    (should (anvil-claude-code-register))
    (let ((text (anvil-claude-code-test--text)))
      (set-file-times anvil-claude-code-test--file (time-subtract nil 100))
      (let ((stamp (anvil-claude-code--stamp anvil-claude-code-test--file)))
        (should-not (anvil-claude-code-register))
        (should (equal (anvil-claude-code--stamp anvil-claude-code-test--file) stamp))
        (should (equal (anvil-claude-code-test--text) text))))))

(ert-deftest anvil-claude-code-test-second-time-needs-no-lock ()
  "Once the entries are there, a lock of Claude Code delays nothing."
  (anvil-claude-code-test--with-config "{}"
    (should (anvil-claude-code-register))
    (make-directory (concat anvil-claude-code-test--file ".lock"))
    (let ((timers (length timer-list)))
      (should-not (anvil-claude-code-register))
      (should (= (length timer-list) timers)))))

(ert-deftest anvil-claude-code-test-moved-bridge ()
  "An entry with another path is replaced; other servers stay."
  (anvil-claude-code-test--with-config
      "{\"mcpServers\": {\"other\": {\"command\": \"x\"}, \"tools\": {\"command\": \"bash\", \"args\": [\"/old/anvil-stdio.sh\", \"--server-id=emacs-eval\"]}}}"
    (should (anvil-claude-code-register))
    (let ((servers (anvil-claude-code-test--servers)))
      (should (equal (mapcar #'car servers) '(other tools eval)))
      (should (equal (alist-get 'other servers) '((command . "x"))))
      (should (equal (aref (alist-get 'args (alist-get 'tools servers)) 0)
                     anvil-claude-code-test--bridge)))))

(ert-deftest anvil-claude-code-test-keeps-other-text ()
  "The text around the entries stays, to the byte."
  (let ((before "{\r\n  \"cost\": 0.10,\n  \"big\": 12345678901234567890,\n  \"half\": \"cut \\ud83d\",\n  \"text\": \"a } \\\" { \\\\\",\n  \"é\": [1, {\"mcpServers\": {}}, null, -1.5e+3],\n")
        (after "\n  \"empty\": {},\n  \"last\": false\n}\n"))
    (anvil-claude-code-test--with-config (concat before "  \"mcpServers\": {},"  after)
      (should (anvil-claude-code-register))
      (let ((text (anvil-claude-code-test--text)))
        (should (string-prefix-p (concat before "  \"mcpServers\": {\"tools\":{") text))
        (should (string-suffix-p (concat "}}," after) text))))))

(ert-deftest anvil-claude-code-test-no-file ()
  "Without a configuration, the new one is the user's alone."
  (dolist (text '(nil "" "\n"))
    (anvil-claude-code-test--with-config text
      (should (anvil-claude-code-register))
      (should (= 2 (length (anvil-claude-code-test--servers))))
      (unless (eq system-type 'windows-nt)
        (should (= (file-modes anvil-claude-code-test--file) #o600))))))

(ert-deftest anvil-claude-code-test-keeps-modes ()
  "The file and its backup keep the file's modes, and nothing else is left."
  (skip-unless (not (eq system-type 'windows-nt)))
  (dolist (modes '(#o600 #o640))
    (anvil-claude-code-test--with-config "{\"a\": 1}"
      (set-file-modes anvil-claude-code-test--file modes)
      (should (anvil-claude-code-register))
      (should (equal (anvil-claude-code-test--files) '(".claude.json" ".claude.json.bak")))
      (should (= (file-modes anvil-claude-code-test--file) modes))
      (should (= (file-modes (concat anvil-claude-code-test--file ".bak")) modes))
      (let ((anvil-claude-code-test--file (concat anvil-claude-code-test--file ".bak")))
        (should (equal (anvil-claude-code-test--text) "{\"a\": 1}"))))))

(ert-deftest anvil-claude-code-test-replaces-in-one-step ()
  "The file is whole at every moment: a finished one takes its place."
  (anvil-claude-code-test--with-config "{\"a\": 1}"
    (let ((rename (symbol-function 'rename-file))
          seen)
      (cl-letf (((symbol-function 'rename-file)
                 (lambda (new file &rest args)
                   (push (list (anvil-claude-code-test--text)
                               (let ((anvil-claude-code-test--file new))
                                 (length (anvil-claude-code-test--servers))))
                         seen)
                   (apply rename new file args))))
        (should (anvil-claude-code-register)))
      (should (equal seen '(("{\"a\": 1}" 2)))))))

(ert-deftest anvil-claude-code-test-keeps-change-made-meanwhile ()
  "What another program writes during the update stays."
  (dolist (first '("{\"a\": 1}" nil))
    (anvil-claude-code-test--with-config first
      (let ((modes (symbol-function 'make-temp-file))
            (writes 0))
        (cl-letf (((symbol-function 'make-temp-file)
                   (lambda (&rest args)
                     (prog1 (apply modes args)
                       (when (< (cl-incf writes) 3)
                         (anvil-claude-code-test--write (format "{\"a\": 1, \"new\": %d}" (* 100 writes))))))))
          (should (anvil-claude-code-register)))
        (should (= writes 3))
        (should (string-prefix-p "{\"a\": 1, \"new\": 200,\"mcpServers\":" (anvil-claude-code-test--text)))
        (should (= 2 (length (anvil-claude-code-test--servers))))))))

(ert-deftest anvil-claude-code-test-broken-file-left-alone ()
  "A file that is not one JSON object is not written."
  (dolist (text '("{\"a\": 1" "{\"a\": 1}}" "[]" "{\"mcpServers\": null}" "{\"a\" 1}" "{\"a\": \"" "{\"a\": }"))
    (ert-info (text)
      (anvil-claude-code-test--with-config text
        (should-error (anvil-claude-code-register))
        (should (equal (anvil-claude-code-test--text) text))
        (should (equal (anvil-claude-code-test--files) '(".claude.json")))))))

(ert-deftest anvil-claude-code-test-follows-link ()
  "A configuration kept elsewhere stays a link."
  (skip-unless (not (eq system-type 'windows-nt)))
  (anvil-claude-code-test--with-config "{}"
    (let* ((target (concat home "dotfiles.json")))
      (rename-file anvil-claude-code-test--file target)
      (make-symbolic-link target anvil-claude-code-test--file)
      (should (anvil-claude-code-register))
      (should (equal (file-symlink-p anvil-claude-code-test--file) target))
      (should (= 2 (length (anvil-claude-code-test--servers)))))))

;;;; The lock

(ert-deftest anvil-claude-code-test-waits-for-lock ()
  "While Claude Code holds its lock nothing is written; the update follows."
  (anvil-claude-code-test--with-config "{\"a\": 1}"
    (let ((lock (concat anvil-claude-code-test--file ".lock"))
          (timers timer-list))
      (make-directory lock)
      (should-not (anvil-claude-code-register))
      (should (equal (anvil-claude-code-test--text) "{\"a\": 1}"))
      (should (file-directory-p lock))
      (anvil-claude-code-test--write "{\"a\": 2}")
      (delete-directory lock)
      (with-timeout (10 (ert-fail "The update did not follow"))
        (while (not (string-match-p "mcpServers" (anvil-claude-code-test--text)))
          (accept-process-output nil 0.05)))
      (should (string-prefix-p "{\"a\": 2,\"mcpServers\":" (anvil-claude-code-test--text)))
      (should-not (file-exists-p lock))
      (should-not (cl-set-difference timer-list timers)))))

(ert-deftest anvil-claude-code-test-gives-up-on-lock ()
  "A lock held for long ends the tries with an error."
  (anvil-claude-code-test--with-config "{}"
    (make-directory (concat anvil-claude-code-test--file ".lock"))
    (should-error (anvil-claude-code--register 1))
    (should (equal (anvil-claude-code-test--text) "{}"))))

(ert-deftest anvil-claude-code-test-takes-over-stale-lock ()
  "A lock left by a program that died does not stop the update."
  (anvil-claude-code-test--with-config "{}"
    (let ((lock (concat anvil-claude-code-test--file ".lock")))
      (make-directory lock)
      (set-file-times lock (time-subtract nil 60))
      (should (anvil-claude-code-register))
      (should-not (file-exists-p lock)))))

(ert-deftest anvil-claude-code-test-holds-lock-while-writing ()
  "The update holds the lock, and releases it after an error too."
  (anvil-claude-code-test--with-config "{}"
    (let ((lock (concat anvil-claude-code-test--file ".lock"))
          held)
      (cl-letf (((symbol-function 'rename-file)
                 (lambda (&rest _)
                   (setq held (file-directory-p lock))
                   (error "Disk full"))))
        (should-error (anvil-claude-code-register)))
      (should held)
      (should-not (file-exists-p lock))
      (should (equal (anvil-claude-code-test--text) "{}"))
      (should (equal (anvil-claude-code-test--files) '(".claude.json" ".claude.json.bak"))))))

(ert-deftest anvil-claude-code-test-module ()
  "The module registers the servers when `anvil-enable' loads it, and is optional."
  (require 'anvil)
  (should-not (memq 'claude-code (default-value 'anvil-modules)))
  (should-not (memq 'claude-code (default-value 'anvil-optional-modules)))
  (anvil-claude-code-test--with-config "{}"
    (let ((anvil-modules nil)
          (anvil-optional-modules '(claude-code))
          (anvil--loaded-modules nil)
          (anvil--enabled nil))
      (anvil-enable)
      (should (= 2 (length (anvil-claude-code-test--servers)))))))

(provide 'anvil-claude-code-test)
;;; anvil-claude-code-test.el ends here
