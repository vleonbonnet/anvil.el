;;; anvil-claude-code.el --- Register Anvil's servers with Claude Code -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Valentin Leon

;; This file is part of anvil.el.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Claude Code reads the MCP servers of a user from `~/.claude.json',
;; where an entry names the stdio bridge by its path.  The path changes
;; when Anvil moves, so this optional module writes the entries again
;; whenever `anvil-enable' finds them missing or out of date:
;;
;;   (add-to-list 'anvil-optional-modules 'claude-code)
;;
;; Claude Code keeps its own state in the same file and saves it while
;; it runs.  So only the text of the entries changes here, a new file
;; replaces the old one in a single step with its modes, and the write
;; happens under the lock Claude Code takes for its own.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defgroup anvil-claude-code nil
  "Register Anvil's servers with Claude Code."
  :group 'anvil
  :prefix "anvil-claude-code-")

(defcustom anvil-claude-code-servers
  '(("anvil" . "anvil") ("anvil-emacs-eval" . "emacs-eval"))
  "Servers registered with Claude Code, each (NAME . SERVER-ID).
NAME is what Claude Code calls the server, and so the prefix of its
tools there.  SERVER-ID is the Anvil server it reaches."
  :type '(alist :key-type (string :tag "Name") :value-type (string :tag "Server ID")))

(defcustom anvil-claude-code-config-file "~/.claude.json"
  "File where Claude Code keeps the MCP servers of the user.
Claude Code looks for it elsewhere when CLAUDE_CONFIG_DIR is set."
  :type 'file)

(defconst anvil-claude-code--lock-stale 10
  "Seconds after which Claude Code takes over a lock nobody touched.")

(defconst anvil-claude-code--syntax-table
  (let ((table (make-syntax-table)))
    (modify-syntax-entry ?\" "\"" table)
    (modify-syntax-entry ?\\ "\\" table)
    (modify-syntax-entry ?{ "(}" table)
    (modify-syntax-entry ?} "){" table)
    (modify-syntax-entry ?\[ "(]" table)
    (modify-syntax-entry ?\] ")[" table)
    table)
  "Syntax of JSON text, enough to move over its values.")

;;;; The entries

(defun anvil-claude-code--json (value)
  "Return VALUE as JSON text."
  (let ((text (json-serialize value)))
    (if (multibyte-string-p text) text (decode-coding-string text 'utf-8))))

(defun anvil-claude-code--entries ()
  "Return the entries to register, each (NAME . VALUE).
VALUE is an object that `json-serialize' takes."
  (let* ((library (locate-library "anvil-server"))
         (bridge (and library (expand-file-name "anvil-stdio.sh" (file-name-directory library)))))
    (unless (and bridge (file-exists-p bridge))
      (error "The stdio bridge anvil-stdio.sh is not beside anvil-server.el"))
    (mapcar (lambda (server)
              (cons (car server)
                    `((command . "bash")
                      (args . ,(vector bridge (concat "--server-id=" (cdr server)))))))
            anvil-claude-code-servers)))

;;;; Editing JSON text

;; Parsing the file and printing it again would change text that is
;; Claude Code's, and fails on half of a surrogate pair, which a prompt
;; cut in the middle of an emoji leaves in its history.

(defun anvil-claude-code--skip-value ()
  "Move over the JSON value at point."
  (if (memq (char-after) '(?\" ?{ ?\[))
      (goto-char (or (scan-sexps (point) 1) (point-max)))
    (when (zerop (skip-chars-forward "-+.0-9A-Za-z"))
      (error "No JSON value at position %d" (point)))))

(defun anvil-claude-code--find-member (key)
  "Return the bounds of KEY's value in the JSON object at point, or nil.
Move point to the brace closing the object."
  (let ((name (anvil-claude-code--json key))
        bounds)
    (unless (eq (char-after) ?{)
      (error "No JSON object at position %d" (point)))
    (forward-char)
    (skip-chars-forward " \t\r\n")
    (while (eq (char-after) ?\")
      (let ((start (point)))
        (anvil-claude-code--skip-value)
        (let ((found (equal (buffer-substring-no-properties start (point)) name)))
          (skip-chars-forward " \t\r\n")
          (unless (eq (char-after) ?:)
            (error "No colon at position %d" (point)))
          (forward-char)
          (skip-chars-forward " \t\r\n")
          (let ((value (point)))
            (anvil-claude-code--skip-value)
            (when found
              (setq bounds (cons value (point)))))))
      (skip-chars-forward " \t\r\n")
      (when (eq (char-after) ?,)
        (forward-char)
        (skip-chars-forward " \t\r\n")))
    (unless (eq (char-after) ?})
      (error "The JSON object does not end at position %d" (point)))
    bounds))

(defun anvil-claude-code--set-member (key text)
  "Give KEY the JSON TEXT as its value in the JSON object at point.
Return the position of the value."
  (let ((bounds (anvil-claude-code--find-member key)))
    (if bounds
        (progn (delete-region (car bounds) (cdr bounds))
               (goto-char (car bounds)))
      (skip-chars-backward " \t\r\n")
      (unless (eq (char-before) ?{)
        (insert ","))
      (insert (anvil-claude-code--json key) ":"))
    (prog1 (point)
      (insert text))))

(defun anvil-claude-code--current-p (bounds value)
  "Return non-nil when the entry at BOUNDS runs the same command as VALUE."
  (when-let* ((bounds)
              (entry (ignore-errors
                       (json-parse-string (buffer-substring-no-properties (car bounds) (cdr bounds))
                                          :object-type 'alist))))
    (and (equal (alist-get 'command entry) (alist-get 'command value))
         (equal (alist-get 'args entry) (alist-get 'args value)))))

(defun anvil-claude-code--update-buffer (entries)
  "Register ENTRIES in the configuration text of this buffer.
Return non-nil when the text changed."
  (with-syntax-table anvil-claude-code--syntax-table
    (let ((parse-sexp-ignore-comments nil)
          changed)
      (goto-char (point-min))
      (skip-chars-forward " \t\r\n")
      (when (eobp)
        (save-excursion (insert "{}\n")))
      (let* ((root (point))
             (servers (car (anvil-claude-code--find-member "mcpServers"))))
        ;; A file that is not whole JSON is left alone.
        (forward-char)
        (skip-chars-forward " \t\r\n")
        (unless (eobp)
          (error "Text follows the JSON object at position %d" (point)))
        (pcase-dolist (`(,name . ,value) entries)
          (unless servers
            (goto-char root)
            (setq servers (anvil-claude-code--set-member "mcpServers" "{}")))
          (goto-char servers)
          (unless (anvil-claude-code--current-p (anvil-claude-code--find-member name) value)
            (goto-char servers)
            (anvil-claude-code--set-member name (anvil-claude-code--json value))
            (setq changed t))))
      changed)))

;;;; Writing the file

(defun anvil-claude-code--stamp (file)
  "Return what changes in FILE's attributes when another program writes it."
  (when-let* ((attributes (file-attributes file)))
    (list (file-attribute-modification-time attributes)
          (file-attribute-size attributes)
          (file-attribute-inode-number attributes))))

(defun anvil-claude-code--read (file)
  "Insert the bytes of FILE that UTF-8 decodes, every other byte and line end kept."
  (when (file-exists-p file)
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents file))))

(defun anvil-claude-code--update-file (file entries)
  "Register ENTRIES in FILE; return non-nil when that changed it.
Another program that writes FILE meanwhile keeps its change: the update
starts over from the new text."
  (let ((tries 5)
        (result 'again))
    (while (eq result 'again)
      (when (zerop tries)
        (error "%s keeps changing" file))
      (setq tries (1- tries)
            result (anvil-claude-code--update-file-once file entries)))
    result))

(defun anvil-claude-code--update-file-once (file entries)
  "Register ENTRIES in FILE; return non-nil when that changed it.
Return `again', and leave FILE alone, when another program wrote it
meanwhile."
  (let ((stamp (anvil-claude-code--stamp file)))
    (with-temp-buffer
      (anvil-claude-code--read file)
      (when (anvil-claude-code--update-buffer entries)
        ;; Only the user may read it, as Claude Code has it: it holds account details.
        (let ((new (make-temp-file (concat file ".anvil-"))))
          (unwind-protect
              (progn
                (let ((coding-system-for-write 'utf-8-unix))
                  (write-region nil nil new nil 'silent))
                (when stamp
                  (set-file-modes new (file-modes file))
                  (copy-file file (concat file ".bak") t))
                (if (not (equal stamp (anvil-claude-code--stamp file)))
                    'again
                  (rename-file new file t)
                  t))
            (when (file-exists-p new)
              (delete-file new))))))))

(defun anvil-claude-code--lock (file)
  "Lock FILE as Claude Code does to save it; return non-nil once locked.
The lock is the directory FILE.lock.  One left by a program that died is
taken over, as Claude Code does."
  (let ((lock (concat file ".lock")))
    (cl-flet ((take () (condition-case nil
                           (progn (make-directory lock) t)
                         (file-already-exists nil))))
      (or (take)
          (when-let* ((attributes (file-attributes lock))
                      ((> (float-time (time-since (file-attribute-modification-time attributes)))
                          anvil-claude-code--lock-stale)))
            (ignore-errors (delete-directory lock))
            (take))))))

(defun anvil-claude-code--registered-p (file entries)
  "Return non-nil when FILE holds ENTRIES already."
  (with-temp-buffer
    (anvil-claude-code--read file)
    (not (anvil-claude-code--update-buffer entries))))

(defun anvil-claude-code--register (tries)
  "Register the servers, trying again each second while the file is locked.
Give up after TRIES tries."
  (let ((file (file-truename anvil-claude-code-config-file))
        (entries (anvil-claude-code--entries)))
    (cond
     ((anvil-claude-code--registered-p file entries) nil)
     ((anvil-claude-code--lock file)
      (unwind-protect
          (when (anvil-claude-code--update-file file entries)
            (message "Anvil: registered with Claude Code in %s" anvil-claude-code-config-file)
            t)
        (ignore-errors (delete-directory (concat file ".lock")))))
     ((> tries 1)
      (run-with-timer 1 nil #'anvil-claude-code--retry (1- tries))
      nil)
     (t (error "Another program keeps %s locked" anvil-claude-code-config-file)))))

(defun anvil-claude-code--retry (tries)
  "Call `anvil-claude-code--register' with TRIES from a timer."
  (condition-case err
      (anvil-claude-code--register tries)
    (error (message "Anvil: registration with Claude Code failed: %s"
                    (error-message-string err)))))

;;;###autoload
(defun anvil-claude-code-register ()
  "Register `anvil-claude-code-servers' with Claude Code.
Change `anvil-claude-code-config-file' only when an entry is missing or
runs another command, and keep its previous text in a file named with
`.bak' added.  Return non-nil when it changed.  A Claude Code session
sees the servers once it restarts."
  (interactive)
  (anvil-claude-code--register 30))

(defun anvil-claude-code-enable ()
  "Register Anvil's servers with Claude Code, for `anvil-optional-modules'."
  (anvil-claude-code-register))

(provide 'anvil-claude-code)
;;; anvil-claude-code.el ends here
