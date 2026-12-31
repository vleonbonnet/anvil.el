;;; anvil-org-tasks.el --- Find Org tasks that can start -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Valentin Leon

;; This file is part of anvil.el.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Two tools for agents that share the work of Org files.  A task is a
;; heading with an ID and a TODO state.  Its OWNER property names who
;; works on it, and its DEPENDS property links to the tasks that must be
;; done before it.
;;
;; - `org-find-ready-tasks'  — the tasks that nobody owns and that wait
;;   for no other.
;; - `org-get-task-location' — the file, line and outline path of one.
;;
;; The first reads every allowed file, which takes seconds on a large
;; collection.  It runs in the REPL of `anvil-offload', and the answer is
;; deferred when the transport allows it, so that Emacs stays free.
;;
;; Enable with (add-to-list \='anvil-optional-modules \='org-tasks).

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'org)
(require 'subr-x)
(require 'anvil-server)
(require 'anvil-offload)
(require 'anvil-org)

(defgroup anvil-org-tasks nil
  "Find Org tasks that can start."
  :group 'anvil-org
  :prefix "anvil-org-tasks-")

(defcustom anvil-org-tasks-timeout 120
  "Seconds after which a search for ready tasks is given up."
  :type 'natnum
  :group 'anvil-org-tasks)

;;;; The search, in the subprocess

(defun anvil-org-tasks--dependencies (value)
  "Return the IDs that the links of VALUE, a DEPENDS property, point to."
  (let ((start 0)
        ids)
    (while (and value (string-match "\\[\\[id:\\([^]]+\\)\\]" value start))
      (push (match-string 1 value) ids)
      (setq start (match-end 0)))
    (nreverse ids)))

(defun anvil-org-tasks--in-buffer (file)
  "Return the headings with an ID in this buffer, which holds the text of FILE.
Each is a plist: `:done' tells whether the state is one of the done
states of FILE, `:owner' and `:depends' are the properties, and `:task'
is what the tool answers."
  (let ((case-fold-search t)
        (line 1)
        (counted (point-min))
        heading tasks)
    (goto-char (point-min))
    (while (re-search-forward "^[ \t]*:ID\\+?:" nil t)
      (let ((found (point)))
        (when (and (ignore-errors (org-back-to-heading t))
                   (not (eql (point) heading)))
          (setq heading (point))
          (when-let* ((id (org-entry-get nil "ID")))
            (setq line (+ line (count-lines counted heading))
                  counted heading)
            (let ((state (org-get-todo-state)))
              (push (list :id id
                          :done (and state (member state org-done-keywords) t)
                          :owner (org-entry-get nil "OWNER")
                          :depends (org-entry-get nil "DEPENDS")
                          :task `((id . ,id)
                                  (file . ,file)
                                  (line . ,line)
                                  (headline . ,(org-get-heading t t t t))
                                  (state . ,state)))
                    tasks))))
        (goto-char found)))
    (nreverse tasks)))

(defun anvil-org-tasks--in-file (file)
  "Return the headings of FILE that have an ID; see `anvil-org-tasks--in-buffer'."
  (with-temp-buffer
    ;; The REPL reads everything as UTF-8 with LF, which leaves the CR of
    ;; a DOS file in its keywords and properties.
    (let ((coding-system-for-read nil))
      (insert-file-contents file))
    (when (let ((case-fold-search t))
            (re-search-forward "^[ \t]*:ID\\+?:" nil t))
      (let ((org-inhibit-startup t)
            (org-mode-hook nil))
        (org-mode))
      (anvil-org-tasks--in-buffer file))))

(defun anvil-org-tasks--search (files keywords)
  "Return the ready tasks of FILES as JSON text.
KEYWORDS is the value of `org-todo-keywords' for files that set none."
  (let ((org-todo-keywords keywords)
        (done (make-hash-table :test 'equal))
        tasks)
    (dolist (file (sort (delete-dups (mapcar #'expand-file-name files)) #'string<))
      (when (file-exists-p file)
        (dolist (task (anvil-org-tasks--in-file file))
          (puthash (plist-get task :id) (plist-get task :done) done)
          (push task tasks))))
    (json-encode
     (vconcat
      (cl-loop for task in (nreverse tasks)
               when (and (alist-get 'state (plist-get task :task))
                         (not (plist-get task :done))
                         (string-empty-p (or (plist-get task :owner) ""))
                         (cl-every (lambda (id) (gethash id done))
                                   (anvil-org-tasks--dependencies (plist-get task :depends))))
               collect (plist-get task :task))))))

;;;; The tools

(defun anvil-org-tasks--files ()
  "Return the Org files that tools may read."
  (if (or anvil-org-allowed-files anvil-org-allowed-files-enabled)
      anvil-org-allowed-files
    (org-agenda-files t)))

(defun anvil-org-tasks--answer (future)
  "Return the answer of FUTURE, or nil while there is none.
Past `anvil-org-tasks-timeout', stop its REPL and signal an error."
  (cond
   ((eq (anvil-future-status future) 'done)
    (anvil-future-value future))
   ((anvil-future-done-p future)
    (anvil-server-tool-throw
     (format "Search for ready tasks failed: %s" (anvil-future-error future))))
   ((> (anvil-future-elapsed future) anvil-org-tasks-timeout)
    (anvil-future-kill future)
    (anvil-server-tool-throw
     (format "Search for ready tasks took more than %d seconds" anvil-org-tasks-timeout)))))

(defun anvil-org-tasks--find-ready ()
  "Return the tasks ready to be picked up.

MCP Parameters: none"
  (let ((future (anvil-offload
                 `(anvil-org-tasks--search ',(anvil-org-tasks--files)
                                           ',(default-value 'org-todo-keywords))
                 :require 'anvil-org-tasks
                 :load-path (mapcar (lambda (library)
                                      (file-name-directory (locate-library library)))
                                    '("org" "anvil-org-tasks")))))
    (if (anvil-server-can-defer-p)
        (anvil-server-defer (lambda () (anvil-org-tasks--answer future))
                            :seconds (+ anvil-org-tasks-timeout 10)
                            ;; Others may share the REPL: let it finish.
                            :cancel (lambda () (anvil-future-cancel future)))
      (anvil-future-await future (1+ anvil-org-tasks-timeout))
      (anvil-org-tasks--answer future))))

(defun anvil-org-tasks--location (uuid)
  "Return where the heading with the ID UUID is, as JSON text.

MCP Parameters:
  uuid - UUID (or org://UUID citation URI) from headline's ID property"
  (unless (stringp uuid)
    (anvil-org--tool-validation-error
     "Parameter uuid must be a string, got: %S (type: %s)"
     uuid (type-of uuid)))
  (let* ((id (string-remove-prefix "org://" uuid))
         (file (anvil-org--find-allowed-file-with-id id)))
    (with-temp-buffer
      (insert-file-contents file)
      (let ((org-inhibit-startup t)
            (org-mode-hook nil))
        (org-mode))
      (goto-char (or (org-find-property "ID" id)
                     (anvil-org--id-not-found-error id)))
      (json-encode
       `((file . ,file)
         (line . ,(line-number-at-pos))
         (headline-path . ,(string-join (org-get-outline-path t) "/")))))))

;;;; Module

(defun anvil-org-tasks-enable ()
  "Register the task tools."
  (anvil-server-register-tool
   #'anvil-org-tasks--find-ready
   :id "org-find-ready-tasks"
   :intent '(org-read)
   :layer 'core
   :description
   "Return the Org tasks that can start now.  A task is ready when it
has an :ID:, is in a TODO state that is not a done state, has an empty
:OWNER:, and each task its :DEPENDS: links to with [[id:UUID][...]] is
in a done state.  A dependency that no file holds keeps its task out.

Parameters: none.

Returns a JSON array, possibly empty, sorted by file and line, of:
  id       - UUID from the heading's :ID: property
  file     - Absolute path of the Org file
  line     - 1-based line number of the headline
  headline - Headline text (no TODO state or tags)
  state    - Current TODO state"
   :read-only t
   :server-id anvil-org--server-id)
  (anvil-server-register-tool
   #'anvil-org-tasks--location
   :id "org-get-task-location"
   :intent '(org-read)
   :layer 'core
   :description
   "Find a headline by its ID, the raw UUID or an org://UUID citation: returns its file, 1-based line and outline path."
   :read-only t
   :server-id anvil-org--server-id))

(defun anvil-org-tasks-disable ()
  "Unregister the task tools."
  (dolist (id '("org-find-ready-tasks" "org-get-task-location"))
    (anvil-server-unregister-tool id anvil-org--server-id)))

(provide 'anvil-org-tasks)
;;; anvil-org-tasks.el ends here
