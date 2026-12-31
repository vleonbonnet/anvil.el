;;; anvil-disk.el --- Disk/buffer divergence guards for anvil -*- lexical-binding: t; -*-

;; Copyright (C) 2025-2026 zawatton

;; This file is part of anvil.el.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Implements the Phase 1 helpers of the "Disk-First Policy" design
;; (see docs/design/05-disk-first.org).  Phase 1 is pure addition:
;;
;;   - `anvil-disk-buffer-divergence' — classify the state between a
;;     file on disk and its visited buffer, if any.
;;   - `anvil-file-warn-if-diverged'  — list of human-readable warnings.
;;   - `anvil-file-require-in-sync'   — signal when not in-sync.
;;   - `anvil-file-refuse-unsaved-edits' — signal, when the user asks for
;;     it, before a tool writes a file with unsaved edits.
;;   - `anvil-file-safe-write'        — write to disk but refuse when
;;     a visited buffer has unsaved edits, unless :force is passed.
;;   - `anvil-file-resync-buffer'     — after a disk write, revert a
;;     clean visiting buffer so it matches disk (the write-after-edit
;;     half of the doc 05 design).
;;
;; No MCP tool is registered here; the helpers are the shared
;; primitive that Phase 2 (file-* tool audit) and Phase 3 (buffer-*
;; opt-in variants) build on.

;;; Code:

(require 'cl-lib)

(defgroup anvil-disk nil
  "Anvil disk/buffer divergence guards."
  :group 'anvil
  :prefix "anvil-disk-")

;;;; --- divergence classification ------------------------------------------

(defun anvil-disk--modtime-unknown-p (modtime)
  "Return non-nil when MODTIME is a \"no recorded time\" sentinel.
Emacs returns 0 for buffers with no visited file and the
integer/list zero sentinels for intentionally stale buffers (see
`feedback_init_org_buffer_divergence.md').  Treating these as
unknown keeps the decision matrix from silently reporting
\"in-sync\"."
  (or (null modtime)
      (and (numberp modtime) (zerop modtime))
      (and (listp modtime)
           (cl-every (lambda (x) (and (numberp x) (zerop x))) modtime))))

(defun anvil-disk-buffer-divergence (file)
  "Return a divergence plist for FILE or nil if no visited buffer.
The plist has keys:
  :buffer        — the visited buffer object
  :disk-mtime    — current on-disk modification time, or nil
  :buffer-mtime  — buffer's recorded `visited-file-modtime'
  :disk-size     — current on-disk size in bytes, or nil
  :buffer-size   — visited buffer's size in characters
  :status        — one of
                   `in-sync'       (disk matches buffer's last visit, buffer unmodified)
                   `buffer-newer'  (buffer modified, disk unchanged since visit)
                   `disk-newer'    (disk changed since visit, buffer unmodified)
                   `both-modified' (buffer modified AND disk changed)
                   `unknown'       (buffer has no recorded modtime — intentional stale)

Returns nil when no buffer is currently visiting FILE.  The
function does not touch disk beyond a single `file-attributes'
call and does not modify the visited buffer."
  (let* ((abs (expand-file-name file)))
    (when-let* ((buf (find-buffer-visiting abs)))
      (let* ((modified (buffer-modified-p buf))
             (visited  (with-current-buffer buf (visited-file-modtime)))
             (attrs    (file-attributes abs))
             (disk-mt  (and attrs (file-attribute-modification-time attrs)))
             (disk-sz  (and attrs (file-attribute-size attrs)))
             (buf-sz   (with-current-buffer buf (buffer-size)))
             (status
              (cond
               ((anvil-disk--modtime-unknown-p visited) 'unknown)
               ((not (with-current-buffer buf
                       (verify-visited-file-modtime buf)))
                (if modified 'both-modified 'disk-newer))
               (modified 'buffer-newer)
               (t 'in-sync))))
        (list :buffer       buf
              :disk-mtime   disk-mt
              :buffer-mtime visited
              :disk-size    disk-sz
              :buffer-size  buf-sz
              :status       status)))))

;;;; --- warn / require ------------------------------------------------------

(defun anvil-file-warn-if-diverged (file)
  "Return a list of human-readable warning strings for FILE.
Empty list when FILE is in-sync or has no visited buffer.  Meant
to be embedded into tool response plists under `:warnings'."
  (let* ((div (anvil-disk-buffer-divergence file))
         (status (and div (plist-get div :status))))
    (cond
     ((or (null div) (eq status 'in-sync)) nil)
     ((eq status 'unknown)
      (list (format "anvil-disk: buffer %s has no recorded modtime \
(intentional stale buffer, disk read preferred)"
                    (buffer-name (plist-get div :buffer)))))
     (t
      (list (format "anvil-disk: %s — buffer=%s disk-size=%s buffer-size=%s"
                    status
                    (buffer-name (plist-get div :buffer))
                    (plist-get div :disk-size)
                    (plist-get div :buffer-size)))))))

(defun anvil-file-require-in-sync (file)
  "Signal `user-error' unless FILE is in-sync or has no visited buffer."
  (let* ((div (anvil-disk-buffer-divergence file))
         (status (and div (plist-get div :status))))
    (when (and div (not (eq status 'in-sync)))
      (user-error "anvil-file-require-in-sync: %s (status %s)"
                  file status))))

(defcustom anvil-disk-refuse-unsaved-edits nil
  "When non-nil, tools refuse to write a file that has unsaved edits.
The edits are those of a buffer visiting the file.  A refused tool
changes nothing and reports an error.  When nil, the tool writes the
file and names the buffer in `:warnings': the file and the buffer then
each hold changes that the other lacks."
  :type 'boolean
  :group 'anvil-disk)

(defun anvil-file-refuse-unsaved-edits (file)
  "Signal `user-error' when a buffer has unsaved edits of FILE.
Do nothing unless `anvil-disk-refuse-unsaved-edits' is non-nil.  Tools
call this before they write FILE."
  (when anvil-disk-refuse-unsaved-edits
    (when-let* ((buf (find-buffer-visiting (expand-file-name file)))
                ((buffer-modified-p buf)))
      (user-error "anvil-disk: %s not written, buffer %s has unsaved edits; \
save or revert the buffer first"
                  file (buffer-name buf)))))

;;;; --- post-write resync ---------------------------------------------------

(defcustom anvil-disk-resync-after-write t
  "When non-nil, disk-side writes revert a clean visiting buffer.
Implements the write-after-edit policy of the disk-first design
(docs/design/05-disk-first.org): after a mutating `file-*' tool
writes a file that is open in an unmodified buffer, the buffer is
reverted so it matches disk again — no stale buffer, no
supersession prompt, no manual revert needed between successive
edits.  Buffers with unsaved edits and intentionally-stale
buffers (zero `visited-file-modtime') are never touched.  Set to
nil to restore the previous warn-only behavior."
  :type 'boolean
  :group 'anvil-disk)

(defun anvil-disk--revert-clean-buffer (buf)
  "Revert unmodified BUF from disk, preserving narrowing.
Returns a list of warning strings; empty on clean success.  A
failed revert is reported as a warning, not signaled — the disk
write this call follows has already succeeded, and erroring here
would misreport it as failed."
  (with-current-buffer buf
    (let ((was-narrowed (buffer-narrowed-p))
          (narrow-start nil)
          (narrow-end nil)
          (warnings nil))
      (when was-narrowed
        (setq narrow-start (point-min-marker))
        (setq narrow-end (point-max-marker)))
      (condition-case err
          (unwind-protect
              (progn
                (revert-buffer :ignore-auto :noconfirm :preserve-modes)
                (when (buffer-modified-p)
                  (push (format "anvil-disk: buffer %s re-modified during \
resync; check `after-revert-hook' for functions that modify the buffer"
                                (buffer-name))
                        warnings)))
            ;; Restore narrowing even if revert fails.
            (when was-narrowed
              (narrow-to-region narrow-start narrow-end)))
        (error
         (push (format "anvil-disk: resync of buffer %s failed: %s \
(the disk write itself succeeded); check `revert-buffer-function', \
`before-revert-hook', `after-revert-hook'"
                       (buffer-name) (error-message-string err))
               warnings)))
      (nreverse warnings))))

(defun anvil-file-resync-buffer (file)
  "Make a clean buffer visiting FILE match the disk content.
Call immediately after a disk-side write to FILE.  Dispatch on
the divergence status (see `anvil-disk-buffer-divergence'):

  no buffer       — nothing to do.
  `unknown'       — intentionally-stale buffer (zero modtime,
                    init.org type); left untouched, no warning.
  `buffer-newer' / `both-modified'
                  — unsaved user edits; never discarded, a
                    warning is returned instead.
  `disk-newer' / `in-sync'
                  — clean buffer; reverted from disk.  `in-sync'
                    is reverted too because right after a write it
                    can only mean the mtime landed within the
                    filesystem's timestamp granularity (doc 05
                    platform notes) while the content did change.

No-op when `anvil-disk-resync-after-write' is nil.  Returns a
list of warning strings for anything skipped or failed; empty
list otherwise."
  (when anvil-disk-resync-after-write
    (let* ((div (anvil-disk-buffer-divergence file))
           (status (and div (plist-get div :status))))
      (pcase status
        ((or 'nil 'unknown) nil)
        ((or 'buffer-newer 'both-modified)
         (list (format "anvil-disk: buffer %s has unsaved edits; not \
resynced after disk write (its content no longer matches disk)"
                       (buffer-name (plist-get div :buffer)))))
        (_ (anvil-disk--revert-clean-buffer (plist-get div :buffer)))))))

;;;; --- safe write ----------------------------------------------------------

(cl-defun anvil-file-safe-write (file content &key force)
  "Write CONTENT (string) to FILE, refusing when a visited buffer conflicts.

A buffer whose status is `buffer-newer' or `both-modified' has
unsaved edits that would be lost if the write proceeded without a
refresh.  In that case the function signals `user-error' unless
FORCE is non-nil.

`disk-newer' and `unknown' are not treated as a conflict: the
buffer has no pending changes (or the modtime is intentionally
zero), and a disk-authoritative overwrite is the documented policy
of the disk-first design.

After the write, a clean visiting buffer is reverted to the new
disk content via `anvil-file-resync-buffer'.

Returns a plist:
  (:file ABS :status STATUS :forced t-or-nil :bytes-written N
   :warnings LIST)
where :warnings carries the post-write resync warnings (empty
list when nothing was skipped or failed)."
  (let* ((abs (expand-file-name file))
         (div (anvil-disk-buffer-divergence abs))
         (status (and div (plist-get div :status))))
    (when (and (not force)
               (memq status '(buffer-newer both-modified)))
      (user-error
       "anvil-file-safe-write: buffer %s has unsaved edits for %s (status %s); \
pass :force t to override"
       (buffer-name (plist-get div :buffer)) abs status))
    (let ((coding-system-for-write 'utf-8-unix))
      ;; Divergence already checked + force guard applied above; Emacs'
      ;; supersession prompt is redundant and errors out in batch mode.
      ;; Silence BOTH the public and the internal userlock helper —
      ;; Emacs 29+ routes `write-region' through the internal variant
      ;; which throws "Cannot resolve conflict in batch mode" directly.
      (cl-letf (((symbol-function 'ask-user-about-supersession-threat)
                 #'ignore)
                ((symbol-function 'userlock--ask-user-about-supersession-threat)
                 #'ignore))
        (write-region content nil abs nil 'silent)))
    (list :file          abs
          :status        (or status 'no-buffer)
          :forced        (and force t)
          :bytes-written (string-bytes content)
          :warnings      (anvil-file-resync-buffer abs))))

(provide 'anvil-disk)
;;; anvil-disk.el ends here
