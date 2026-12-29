;;; anvil-literal-case-test.el --- ERT for the case of literal text -*- lexical-binding: t; -*-

;;; Commentary:

;; Searches ignore case by default in Emacs.  Tools that take the exact
;; text to change searched that way, so asked for "foo" they changed
;; "Foo" too, or instead, and reported success.
;;
;; These tests run each tool that edits a file by literal text on a file
;; that also holds the text in another case.

;;; Code:

(require 'ert)
(require 'anvil)
(require 'anvil-org)
(require 'anvil-file)
(require 'anvil-sexp)

(defun anvil-literal-case-test--after (content edit)
  "Return the text of a temp file holding CONTENT once EDIT ran on it.
EDIT is called with the file's path."
  (let ((path (make-temp-file "anvil-literal-case-test" nil ".org" content)))
    (unwind-protect
        (progn
          (funcall edit path)
          (with-temp-buffer
            (insert-file-contents path)
            (buffer-string)))
      (delete-file path))))

(ert-deftest anvil-literal-case-test-org-edit-body ()
  "`org-edit-body' replaces the text it counted."
  (let ((drawer ":PROPERTIES:\n:ID:       id-a\n:END:\n"))
    (pcase-dolist (`(,body ,replace-all ,expected)
                   '(("Foo one\nfoo two\n" nil "Foo one\nNEW two\n")
                     ("Foo one\nfoo two\nfoo three\n" t
                      "Foo one\nNEW two\nNEW three\n")))
      (should
       (equal (concat "* A\n" drawer expected)
              (anvil-literal-case-test--after
               (concat "* A\n" drawer body)
               (lambda (path)
                 (let ((anvil-org-allowed-files (list path))
                       (anvil-org-allowed-files-enabled t)
                       (org-id-track-globally nil))
                   (anvil-org--tool-edit-body
                    (concat "org-headline://" path "#A")
                    "foo" "NEW" replace-all)))))))))

(ert-deftest anvil-literal-case-test-replace-string ()
  "`anvil-file-replace-string' replaces the exact text only."
  (dolist (max-count '(nil 1))
    (should (equal "Foo\nNEW\n"
                   (anvil-literal-case-test--after
                    "Foo\nfoo\n"
                    (lambda (path)
                      (let ((result (anvil-file-replace-string
                                     path "foo" "NEW" max-count)))
                        (should (= 1 (plist-get result :replaced)))))))))
  (should (equal "Foo\n"
                 (anvil-literal-case-test--after
                  "Foo\n"
                  (lambda (path)
                    (should-error
                     (anvil-file-replace-string path "foo" "NEW")))))))

(ert-deftest anvil-literal-case-test-batch-replace ()
  "The replace operation of `anvil-file-batch' replaces the exact text only."
  (dolist (limit '(nil 1))
    (should (equal "Foo\nNEW\n"
                   (anvil-literal-case-test--after
                    "Foo\nfoo\n"
                    (lambda (path)
                      (anvil-file-batch
                       path `(((op . "replace") (old . "foo") (new . "NEW")
                               (max-count . ,limit))))))))))

(ert-deftest anvil-literal-case-test-ensure-import ()
  "A line in another case is not the import that was asked for."
  (should (equal "import React\nimport react\n"
                 (anvil-literal-case-test--after
                  "import React\n"
                  (lambda (path)
                    (anvil-file-ensure-import path "import react"))))))

(ert-deftest anvil-literal-case-test-json-overwrite ()
  "Overwriting a JSON key leaves the key in another case alone."
  (should (equal "{\n  \"Foo\": \"1\",\n  \"foo\": \"new\"\n}\n"
                 (anvil-literal-case-test--after
                  "{\n  \"Foo\": \"1\",\n  \"foo\": \"2\"\n}\n"
                  (lambda (path)
                    (anvil-json-object-add
                     path '(("foo" . "new")) '(:on-duplicate overwrite)))))))

(ert-deftest anvil-literal-case-test-add-field ()
  "Fields in another case are neither looked up, present nor overwritten."
  (let ((spec '(:lookup-key "ja" :add-key "en" :map (("x" . "X") ("y" . "Y"))
                            :apply t)))
    (should (equal "{ JA: \"x\", ja: \"y\", en: \"Y\" }\n"
                   (anvil-literal-case-test--after
                    "{ JA: \"x\", ja: \"y\" }\n"
                    (lambda (path) (anvil-code-add-field-by-map path spec)))))
    (should (equal "{ ja: \"y\", EN: \"Z\", en: \"Y\" }\n"
                   (anvil-literal-case-test--after
                    "{ ja: \"y\", EN: \"Z\" }\n"
                    (lambda (path) (anvil-code-add-field-by-map path spec)))))
    (should (equal "{ ja: \"y\", EN: \"Z\", en: \"Y\" }\n"
                   (anvil-literal-case-test--after
                    "{ ja: \"y\", EN: \"Z\", en: \"old\" }\n"
                    (lambda (path)
                      (anvil-code-add-field-by-map
                       path (append '(:on-existing overwrite) spec))))))))

(ert-deftest anvil-literal-case-test-add-field-scope-ignores-case ()
  "The scope is a regexp, which matches as regexps do in Emacs."
  (should (equal "Labels = { ja: \"y\", en: \"Y\" }\n"
                 (anvil-literal-case-test--after
                  "Labels = { ja: \"y\" }\n"
                  (lambda (path)
                    (anvil-code-add-field-by-map
                     path '(:lookup-key "ja" :add-key "en" :map (("y" . "Y"))
                                        :scope-regex "labels = .*" :apply t)))))))

(ert-deftest anvil-literal-case-test-symbol-references ()
  "References to a Lisp symbol leave out the symbol in another case."
  (anvil-literal-case-test--after
   "(defun foo () 1)\n(defun Foo () (foo))\n(Foo)\n"
   (lambda (path)
     (should (equal '((defun-name . 8) (call . 33))
                    (mapcar (lambda (ref)
                              (cons (plist-get ref :kind)
                                    (plist-get ref :start)))
                            (anvil-sexp--scan-symbol-refs path "foo")))))))

(provide 'anvil-literal-case-test)
;;; anvil-literal-case-test.el ends here
