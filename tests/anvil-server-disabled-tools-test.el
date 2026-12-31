;;; anvil-server-disabled-tools-test.el --- Tools the user does not want -*- lexical-binding: t; -*-

;;; Commentary:

;; A tool named in `anvil-server-disabled-tools' is never registered:
;; no list shows it and no call reaches it.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'anvil-server)
(require 'anvil-file)

(defconst anvil-server-disabled-tools-test--server "disabled-tools-test"
  "Server ID of the tools of these tests.")

(defun anvil-server-disabled-tools-test--handler ()
  "Answer a word."
  "answered")

(defun anvil-server-disabled-tools-test--request (method &optional params)
  "Return the parsed answer to METHOD with PARAMS."
  (let ((anvil-server--running t))
    (json-parse-string
     (anvil-server-process-jsonrpc
      (json-encode `((jsonrpc . "2.0") (id . 1) (method . ,method) (params . ,(or params (make-hash-table)))))
      anvil-server-disabled-tools-test--server)
     :object-type 'alist)))

(defun anvil-server-disabled-tools-test--listed ()
  "Return the names tools/list gives."
  (mapcar (lambda (tool) (alist-get 'name tool))
          (alist-get 'tools (alist-get 'result (anvil-server-disabled-tools-test--request "tools/list")))))

(ert-deftest anvil-server-disabled-tools-test-neither-listed-nor-called ()
  "A disabled tool is in no list and answers no call; the others do."
  (let ((anvil-server--tools (make-hash-table :test 'equal))
        (anvil-server--tools-list-cache (make-hash-table :test 'equal))
        (anvil-server-disabled-tools '("unwanted")))
    (dolist (id '("unwanted" "wanted"))
      (anvil-server-register-tool #'anvil-server-disabled-tools-test--handler
                                  :id id :description "Answer."
                                  :server-id anvil-server-disabled-tools-test--server))
    (should (equal (anvil-server-disabled-tools-test--listed) '("wanted")))
    (should (alist-get 'result (anvil-server-disabled-tools-test--request
                                "tools/call" '((name . "wanted")))))
    (should (alist-get 'error (anvil-server-disabled-tools-test--request
                               "tools/call" '((name . "unwanted")))))))

(ert-deftest anvil-server-disabled-tools-test-module ()
  "A module registers its other tools, and turns off as usual."
  (let ((anvil-server--tools (make-hash-table :test 'equal))
        (anvil-server-disabled-tools '("file-outline")))
    (anvil-file-enable)
    (let ((tools (anvil-server--get-server-tools anvil-file--server-id)))
      (should-not (gethash "file-outline" tools))
      (should (gethash "file-read" tools))
      (anvil-file-disable)
      (should-not (gethash "file-read" tools)))))

(ert-deftest anvil-server-disabled-tools-test-cached-fragment ()
  "The cached list of an earlier session does not bring a disabled tool back."
  (let* ((entry (lambda (id) (list :id id :signature id :schema nil
                                   :fragment (format "{\"name\":\"%s\"}" id))))
         (anvil-server--tools (make-hash-table :test 'equal))
         (anvil-server--tools-list-cache (make-hash-table :test 'equal))
         (anvil-server--schema-cache (list (funcall entry "unwanted") (funcall entry "wanted")))
         (anvil-server-disabled-tools '("unwanted")))
    (cl-letf (((symbol-function 'anvil-server--schema-cache-load) #'ignore))
      (should (= 1 (anvil-server-register-cached-tool-fragments
                    anvil-server-disabled-tools-test--server
                    '(("unwanted" . ignore) ("wanted" . ignore))))))
    (should (equal (anvil-server-disabled-tools-test--listed) '("wanted")))))

(ert-deftest anvil-server-disabled-tools-test-default-none ()
  "By default every tool is registered."
  (should-not (default-value 'anvil-server-disabled-tools)))

(provide 'anvil-server-disabled-tools-test)
;;; anvil-server-disabled-tools-test.el ends here
