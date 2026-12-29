;;; anvil-org-empty-heading-body-test.el --- ERT for empty heading body handling -*- lexical-binding: t; -*-

;;; Commentary:

;; Tests for org-edit-body and related functions when a heading has no body.

;;; Code:

(require 'ert)
(require 'json)
(require 'anvil)
(require 'anvil-org)

(defun anvil-org-empty-test--with-temp-org (content fn)
  "Write CONTENT to a temporary Org file and call FN with its path."
  (let ((path (make-temp-file "anvil-org-empty-test-" nil ".org")))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region content nil path nil 'silent))
          (funcall fn path))
      (when (file-exists-p path)
        (delete-file path)))))

(defun anvil-org-empty-test--read (path)
  "Return PATH's contents as a UTF-8 string."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8))
      (insert-file-contents path))
    (buffer-string)))

;; Test 1: Empty heading followed by a sibling
(ert-deftest anvil-org-empty-heading-test-add-to-empty-with-sibling ()
  "Adding text to empty heading with following sibling should not affect sibling."
  (anvil-org-empty-test--with-temp-org
   "* A
:DRAWER:
value
:END:

* B
Body of B
"
   (lambda (path)
     (let ((anvil-org-allowed-files (list path))
           (anvil-org-allowed-files-enabled t)
           (uri-a (concat "org-headline://" path "#A"))
           (uri-b (concat "org-headline://" path "#B")))
       ;; Edit A's (empty) body with empty old_body
       (let ((response
              (json-parse-string
               (anvil-org--tool-edit-body uri-a "" "New content for A")
               :object-type 'alist)))
         (should (eq t (alist-get 'success response))))
       ;; Verify A has the new content and B is unchanged
       (let ((content (anvil-org-empty-test--read path)))
         (should (string-match-p "\* A\n:DRAWER:" content))
         (should (string-match-p "New content for A" content))
         (should (string-match-p "\* B\nBody of B" content)))))))

;; Test 2: Heading with only drawers (no planning line)
(ert-deftest anvil-org-empty-heading-test-drawers-only ()
  "Heading with only drawers should be treated as empty."
  (anvil-org-empty-test--with-temp-org
   "* A
:DRAWER1:
value1
:END:

:DRAWER2:
value2
:END:

* B
Body of B
"
   (lambda (path)
     (let ((anvil-org-allowed-files (list path))
           (anvil-org-allowed-files-enabled t)
           (uri-a (concat "org-headline://" path "#A")))
       ;; Edit A's (empty) body with empty old_body
       (let ((response
              (json-parse-string
               (anvil-org--tool-edit-body uri-a "" "New content for A")
               :object-type 'alist)))
         (should (eq t (alist-get 'success response))))
       ;; Verify A has the new content and B is unchanged
       (let ((content (anvil-org-empty-test--read path)))
         (should (string-match-p "\* A\n:DRAWER1:" content))
         (should (string-match-p "New content for A" content))
         (should (string-match-p "\* B\nBody of B" content)))))))

;; Test 3: Both headings have same LOGBOOK line (the reported bug case)
(ert-deftest anvil-org-empty-heading-test-shared-logbook-line ()
  "Empty heading followed by sibling both with same LOGBOOK line."
  (anvil-org-empty-test--with-temp-org
   "* A
:LOGBOOK:
- State \"TODO\"       from \"\"           [2026-12-28 Sun 09:00]
:END:

* B
:LOGBOOK:
- State \"TODO\"       from \"\"           [2026-12-28 Sun 09:00]
:END:

Body of B
"
   (lambda (path)
     (let ((anvil-org-allowed-files (list path))
           (anvil-org-allowed-files-enabled t)
           (uri-a (concat "org-headline://" path "#A"))
           (uri-b (concat "org-headline://" path "#B")))
       ;; Edit A's (empty) body with empty old_body
       (let ((response
              (json-parse-string
               (anvil-org--tool-edit-body uri-a "" "New content for A")
               :object-type 'alist)))
         (should (eq t (alist-get 'success response))))
       ;; Verify A has the new content and B's LOGBOOK/body are unchanged
       (let ((content (anvil-org-empty-test--read path)))
         (should (string-match-p "\* A\n:LOGBOOK:" content))
         (should (string-match-p "New content for A" content))
         (should (string-match-p "\* B\n:LOGBOOK:" content))
         (should (string-match-p "Body of B" content)))))))

(provide 'anvil-org-empty-heading-body-test)
;;; anvil-org-empty-heading-body-test.el ends here
