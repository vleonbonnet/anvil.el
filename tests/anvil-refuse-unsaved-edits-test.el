;;; anvil-refuse-unsaved-edits-test.el --- Tools leave files with unsaved edits alone -*- lexical-binding: t; -*-

;;; Commentary:

;; With `anvil-disk-refuse-unsaved-edits', a tool that would write a
;; file whose buffer has unsaved edits reports an error and changes
;; neither the file nor the buffer.  The tools run as a client calls
;; them, with string arguments.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'anvil-file)
(require 'anvil-data)
(require 'anvil-sexp)
(require 'anvil-treesit-backend)

(defconst anvil-refuse-unsaved-edits-test--tools
  '((".txt" "one\ntwo\n"
     (anvil-file--tool-replace-string "one" "ONE")
     (anvil-file--tool-replace-regexp "o.e" "ONE")
     (anvil-file--tool-insert-at-line "1" "zero")
     (anvil-file--tool-delete-lines "1" "1")
     (anvil-file--tool-append "three\n")
     (anvil-file--tool-create "new\n" "1")
     (anvil-file--tool-batch "[{\"op\":\"replace\",\"old\":\"one\",\"new\":\"ONE\"}]")
     (anvil-file--tool-ensure-import "import x"))
    (".json" "{\n  \"a\": \"1\"\n}\n"
     (anvil-file--tool-json-object-add "[[\"b\",\"2\"]]")
     (anvil-data--tool-set-path "a" "\"2\"" "t")
     (anvil-data--tool-delete-path "a" "t"))
    (".ts" "const a = {ja: \"x\"};\n"
     (anvil-file--tool-code-add-field-by-map "ja" "en" "{\"x\":\"y\"}" nil nil nil "t")))
  "Files as (SUFFIX TEXT TOOL...), each TOOL a handler and its arguments after the path.")

(defmacro anvil-refuse-unsaved-edits-test--with-visited (file suffix text &rest body)
  "Run BODY with FILE bound to a visited temporary file, SUFFIX its end, TEXT its text."
  (declare (indent 3))
  `(let* ((,file (make-temp-file "anvil-refuse-" nil ,suffix ,text))
          (buffer (find-file-noselect ,file)))
     (unwind-protect
         (progn ,@body)
       (with-current-buffer buffer (set-buffer-modified-p nil))
       (kill-buffer buffer)
       (delete-file ,file))))

(defun anvil-refuse-unsaved-edits-test--disk (file)
  "Return the text of FILE on disk."
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(defun anvil-refuse-unsaved-edits-test--each (function)
  "Call FUNCTION with each tool's file, first text and call, a function of no argument."
  (pcase-dolist (`(,suffix ,text . ,tools) anvil-refuse-unsaved-edits-test--tools)
    (dolist (tool tools)
      (ert-info ((symbol-name (car tool)) :prefix "Tool: ")
        (anvil-refuse-unsaved-edits-test--with-visited file suffix text
          (funcall function file text
                   (lambda () (apply (car tool) file (cdr tool)))))))))

(defun anvil-refuse-unsaved-edits-test--type (file)
  "Add an unsaved line to the buffer visiting FILE; return its text."
  (with-current-buffer (find-buffer-visiting file)
    (goto-char (point-max))
    (insert "// typed\n")
    (buffer-string)))

(ert-deftest anvil-refuse-unsaved-edits-test-every-tool-refuses ()
  "No tool writes a file with unsaved edits; file and buffer stay as they were."
  (let ((anvil-disk-refuse-unsaved-edits t))
    (anvil-refuse-unsaved-edits-test--each
     (lambda (file text call)
       (let* ((typed (anvil-refuse-unsaved-edits-test--type file))
              (err (should-error (funcall call) :type 'anvil-server-tool-error)))
         (should (string-match-p "unsaved edits" (cadr err)))
         (should (equal (anvil-refuse-unsaved-edits-test--disk file) text))
         (with-current-buffer (find-buffer-visiting file)
           (should (buffer-modified-p))
           (should (equal (buffer-string) typed))))))))

(ert-deftest anvil-refuse-unsaved-edits-test-clean-buffer-writes ()
  "A clean buffer stops no tool, even one the file changed behind."
  (let ((anvil-disk-refuse-unsaved-edits t))
    (dolist (behind '(nil t))
      (anvil-refuse-unsaved-edits-test--each
       (lambda (file text call)
         (when behind
           (set-file-times file (time-add nil 10)))
         (funcall call)
         (let ((written (anvil-refuse-unsaved-edits-test--disk file)))
           (should-not (equal written text))
           (when (string-suffix-p ".txt" file)
             (with-current-buffer (find-buffer-visiting file)
               (should (equal (buffer-string) written))))))))))

(ert-deftest anvil-refuse-unsaved-edits-test-off-by-default ()
  "By default the tools write the file and leave the buffer's edits alone."
  (should-not (default-value 'anvil-disk-refuse-unsaved-edits))
  (anvil-refuse-unsaved-edits-test--each
   (lambda (file text call)
     (let ((typed (anvil-refuse-unsaved-edits-test--type file)))
       (funcall call)
       (should-not (equal (anvil-refuse-unsaved-edits-test--disk file) text))
       (with-current-buffer (find-buffer-visiting file)
         (should (equal (buffer-string) typed)))))))

(ert-deftest anvil-refuse-unsaved-edits-test-preview-allowed ()
  "A tool that only previews its change is not refused."
  (let ((anvil-disk-refuse-unsaved-edits t))
    (anvil-refuse-unsaved-edits-test--with-visited file ".ts" "const a = {ja: \"x\"};\n"
      (anvil-refuse-unsaved-edits-test--type file)
      (should (string-match-p ":added 1" (anvil-file--tool-code-add-field-by-map
                                          file "ja" "en" "{\"x\":\"y\"}"))))))

(ert-deftest anvil-refuse-unsaved-edits-test-json-writer ()
  "The function that writes JSON for Lisp code refuses too."
  (let ((anvil-disk-refuse-unsaved-edits t))
    (anvil-refuse-unsaved-edits-test--with-visited file ".json" "{}\n"
      (anvil-refuse-unsaved-edits-test--type file)
      (should-error (anvil-data-write-json file '((a . 1))) :type 'user-error)
      (should (equal (anvil-refuse-unsaved-edits-test--disk file) "{}\n")))))

(ert-deftest anvil-refuse-unsaved-edits-test-batch-across-reports-the-file ()
  "A call on several files writes the clean ones and reports the other."
  (let ((anvil-disk-refuse-unsaved-edits t)
        (clean (make-temp-file "anvil-refuse-clean-" nil ".txt" "one\n")))
    (unwind-protect
        (anvil-refuse-unsaved-edits-test--with-visited file ".txt" "one\n"
          (anvil-refuse-unsaved-edits-test--type file)
          (let ((result (anvil-file-batch-across
                         (mapcar (lambda (path)
                                   `((path . ,path)
                                     (operations . (((op . "replace") (old . "one") (new . "ONE"))))))
                                 (list file clean)))))
            (should (= (plist-get result :failed) 1))
            (should (= (plist-get result :succeeded) 1))
            (should (equal (anvil-refuse-unsaved-edits-test--disk file) "one\n"))
            (should (equal (anvil-refuse-unsaved-edits-test--disk clean) "ONE\n"))))
      (delete-file clean))))

(ert-deftest anvil-refuse-unsaved-edits-test-plan-writes-no-file ()
  "A plan over several files writes none when one has unsaved edits."
  (let ((anvil-disk-refuse-unsaved-edits t)
        (clean (make-temp-file "anvil-refuse-clean-" nil ".txt" "one\n")))
    (unwind-protect
        (anvil-refuse-unsaved-edits-test--with-visited file ".txt" "one\n"
          (anvil-refuse-unsaved-edits-test--type file)
          (dolist (apply-plan '(anvil-sexp--apply-plan anvil-treesit-apply-plan))
            (dolist (files (list (list clean file) (list file clean)))
              (let ((plan (list :ops (mapcar (lambda (path)
                                               (list :file path :range '(1 . 4) :replacement "ONE"))
                                             files))))
                (should-error (funcall apply-plan plan) :type 'user-error)
                (should (equal (anvil-refuse-unsaved-edits-test--disk clean) "one\n"))))))
      (delete-file clean))))

(provide 'anvil-refuse-unsaved-edits-test)
;;; anvil-refuse-unsaved-edits-test.el ends here
