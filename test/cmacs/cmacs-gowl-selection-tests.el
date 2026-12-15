;;; cmacs-gowl-selection-tests.el --- window.selection's policy  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; `cmacs-gowl-selection-authorize' decides every `window.selection'
;; request on the gowl socket under --gowl.  The compositor, the field
;; and the socket are the rig's to test (the `selection-*' cases in
;; cmacs-rig-tests.el); this pins the decision itself, with the target
;; and the two C entry points stubbed: each refusal names its reason
;; and reads nothing, an allowed request is read, and an error in the
;; decision becomes a refusal rather than a request left to time out.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs nil t)
(require 'cmacs-gowl-selection)

(defvar cmacs-gowl-selection-tests--calls nil
  "What the stubbed C entry points were called with, newest first.")

(defmacro cmacs-gowl-selection-tests--with (target &rest body)
  "Run BODY with the focused target TARGET and the C side recorded.
TARGET is the plist `cmacs-gowl-edit-field-focused-target' returns.
No edit-field session is open and the redaction rules hide nothing
unless BODY rebinds them."
  (declare (indent 1))
  `(let ((cmacs-gowl-selection-tests--calls nil)
         (cmacs-gowl-selection-enabled t)
         (cmacs-gowl-edit-field--sessions nil))
     (cl-letf (((symbol-function 'cmacs-gowl-edit-field-focused-target)
                (lambda () ,target))
               ((symbol-function 'cmacs-gowl-selection--redacted-p)
                (lambda (_target) nil))
               ((symbol-function 'gowl-ipc-selection-read)
                (lambda (id)
                  (push (list 'read id) cmacs-gowl-selection-tests--calls)
                  t))
               ((symbol-function 'gowl-ipc-selection-refuse)
                (lambda (id why)
                  (push (list 'refuse id why)
                        cmacs-gowl-selection-tests--calls)
                  t)))
       ,@body)))

(defconst cmacs-gowl-selection-tests--target
  '(:client fake :id 7 :app-id "org.example.Notes" :title "Notes" :pid 4242)
  "A focused window an ordinary request may read.")

(defun cmacs-gowl-selection-tests--refused-with (pattern)
  "Assert the one call made was a refusal whose reason matches PATTERN."
  (should (= 1 (length cmacs-gowl-selection-tests--calls)))
  (let ((call (car cmacs-gowl-selection-tests--calls)))
    (should (eq 'refuse (car call)))
    (should (eql 3 (nth 1 call)))
    (should (string-match-p pattern (nth 2 call)))))

(ert-deftest cmacs-gowl-selection-test-allowed-is-read ()
  "An ordinary focused window is read, and nothing is refused."
  (cmacs-gowl-selection-tests--with cmacs-gowl-selection-tests--target
    (cmacs-gowl-selection-authorize 3 7)
    (should (equal '((read 3)) cmacs-gowl-selection-tests--calls))))

(ert-deftest cmacs-gowl-selection-test-target-refusal-is-passed-on ()
  "A window the edit-field rules refuse (the deny list, Emacs's own
frame, no window) is refused with the edit-field's own sentence."
  (cmacs-gowl-selection-tests--with
      '(:refused "KeePassXC is on `cmacs-gowl-edit-field-deny'; its fields \
are left alone" :id 7)
    (cmacs-gowl-selection-authorize 3 7)
    (cmacs-gowl-selection-tests--refused-with "cmacs-gowl-edit-field-deny")))

(ert-deftest cmacs-gowl-selection-test-focus-moved ()
  "The keyboard moved after the request: the other window is not read."
  (cmacs-gowl-selection-tests--with cmacs-gowl-selection-tests--target
    (cmacs-gowl-selection-authorize 3 8)
    (cmacs-gowl-selection-tests--refused-with "moved")))

(ert-deftest cmacs-gowl-selection-test-switched-off ()
  "`cmacs-gowl-selection-enabled' nil refuses, naming the option."
  (cmacs-gowl-selection-tests--with cmacs-gowl-selection-tests--target
    (let ((cmacs-gowl-selection-enabled nil))
      (cmacs-gowl-selection-authorize 3 7))
    (cmacs-gowl-selection-tests--refused-with
     "cmacs-gowl-selection-enabled")))

(ert-deftest cmacs-gowl-selection-test-edit-session-open ()
  "A window whose field an edit-field session holds is left to it."
  (cmacs-gowl-selection-tests--with cmacs-gowl-selection-tests--target
    (cl-letf (((symbol-function 'cmacs-gowl-edit-field--session-id)
               (lambda (s) (plist-get s :id))))
      (let ((cmacs-gowl-edit-field--sessions (list '(:id 7))))
        (cmacs-gowl-selection-authorize 3 7)))
    (cmacs-gowl-selection-tests--refused-with "being edited")))

(ert-deftest cmacs-gowl-selection-test-redacted ()
  "A window the redaction rules hide is refused."
  (cmacs-gowl-selection-tests--with cmacs-gowl-selection-tests--target
    (cl-letf (((symbol-function 'cmacs-gowl-selection--redacted-p)
               (lambda (_target) t)))
      (cmacs-gowl-selection-authorize 3 7))
    (cmacs-gowl-selection-tests--refused-with "redaction")))

(ert-deftest cmacs-gowl-selection-test-redaction-asks-as-a-model ()
  "The rules are asked as for a model, with the window's app, title, pid.
`cmacs-redact-window' acts only for model-facing callers; the socket's
caller reads \"this\" for a question, so it is one."
  ;; Loaded before the stub: `--redacted-p' requires it, and loading it
  ;; inside `cl-letf' would put the real function back over the stub.
  (skip-unless (require 'cmacs-redact nil t))
  (let ((seen nil))
    (cl-letf (((symbol-function 'cmacs-redact-window)
               (lambda (app title &optional pid)
                 (setq seen (list app title pid
                                  (bound-and-true-p cmacs-redact--as-model)))
                 nil)))
      (should (cmacs-gowl-selection--redacted-p
               cmacs-gowl-selection-tests--target)))
    (should (equal '("org.example.Notes" "Notes" 4242 t) seen))))

(ert-deftest cmacs-gowl-selection-test-error-becomes-refusal ()
  "An error while deciding is a refusal that names it, not a silent wait."
  (cmacs-gowl-selection-tests--with cmacs-gowl-selection-tests--target
    (cl-letf (((symbol-function 'cmacs-gowl-selection-refusal)
               (lambda (_window) (error "boom"))))
      (cmacs-gowl-selection-authorize 3 7))
    (cmacs-gowl-selection-tests--refused-with "could not decide: boom")))

(provide 'cmacs-gowl-selection-tests)

;;; cmacs-gowl-selection-tests.el ends here
