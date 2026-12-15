;;; cmacs-gowl-selection.el --- window.selection on gowl's socket, under cmacs's rules  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; gowl answers `window.selection' on its IPC socket with the text
;; selected in the focused window's focused field, read over
;; text-input-v3 (deps/gowl/docs/ipc.org, "window.selection").  A
;; program outside Emacs -- clawtilla's Point and Chat, a script --
;; asks it to learn what the user means by "this".
;;
;; Under `cmacs --gowl' that read is one more way text leaves another
;; application, so it passes the same rules as the others: the window
;; must not be on `cmacs-gowl-edit-field-deny', must not be hidden by
;; `cmacs-redact-window' (the IPC caller is treated as a model reading
;; it), must not be one of this Emacs's own frames, and must not have
;; an edit-field session open on it.  A password, PIN, hidden or
;; sensitive field is refused in C, before its text is looked at,
;; whatever these say.
;;
;; The C side (cmacs/gowl/cmacs-gowl-textfield.c) replaces gowl's
;; method, defers the answer, and calls `cmacs-gowl-selection-authorize'
;; here on Emacs's thread; this decides and calls back with
;; `gowl-ipc-selection-read' or `gowl-ipc-selection-refuse'.  A request
;; nobody decides is answered with an error after five seconds.

;;; Code:

(require 'cl-lib)
(require 'cmacs-gowl-edit-field)

(declare-function gowl-ipc-selection-read "cmacs-gowl-textfield.c" (id))
(declare-function gowl-ipc-selection-refuse "cmacs-gowl-textfield.c"
                  (id why))
(declare-function cmacs-redact-window "cmacs-redact" (app title &optional pid))
(defvar cmacs-redact--as-model)

(defcustom cmacs-gowl-selection-enabled t
  "Non-nil lets programs on the gowl socket read the selected text.
This is `window.selection': the text selected in the focused window's
focused field, sent to whoever asks on the socket -- which is any
process of yours.  nil refuses every request, saying so."
  :type 'boolean
  :group 'cmacs-gowl-edit-field)

(defun cmacs-gowl-selection--redacted-p (target)
  "Non-nil when the redaction rules hide TARGET's window from a model.
TARGET is a plist from `cmacs-gowl-edit-field-focused-target'.  The
caller on the socket is taken to be composing for a model, which is
what reading \"this\" for a question is."
  (and (require 'cmacs-redact nil t)
       (fboundp 'cmacs-redact-window)
       (let ((cmacs-redact--as-model t))
         (null (cmacs-redact-window (plist-get target :app-id)
                                    (plist-get target :title)
                                    (plist-get target :pid))))))

(defun cmacs-gowl-selection-refusal (window)
  "Why the field of gowl window WINDOW may not be read now, or nil.
WINDOW is the id the socket request was made for; it must still hold
the keyboard.  The answer is a sentence for whoever asked."
  (let ((target (cmacs-gowl-edit-field-focused-target)))
    (cond
     ((not cmacs-gowl-selection-enabled)
      "`cmacs-gowl-selection-enabled' is off in this cmacs")
     ((plist-get target :refused))
     ((not (eql (plist-get target :id) window))
      "the keyboard moved to another window before the field was read")
     ((cl-find window cmacs-gowl-edit-field--sessions
               :key #'cmacs-gowl-edit-field--session-id)
      "that window's field is being edited already")
     ((cmacs-gowl-selection--redacted-p target)
      "cmacs's redaction rules hide that window"))))

;;;###autoload
(defun cmacs-gowl-selection-authorize (id window)
  "Decide the `window.selection' request ID for gowl window WINDOW.
Called from C on Emacs's thread for every request on the socket; reads
the field, or refuses with a reason (see `cmacs-gowl-selection-refusal').
Never signals: an error here would leave the request to its timeout,
so one is turned into a refusal that names it."
  (condition-case err
      (let ((why (cmacs-gowl-selection-refusal window)))
        (if why
            (gowl-ipc-selection-refuse id why)
          (gowl-ipc-selection-read id)))
    (error
     (ignore-errors
       (gowl-ipc-selection-refuse
        id (format "cmacs could not decide: %s"
                   (error-message-string err)))))))

(provide 'cmacs-gowl-selection)

;;; cmacs-gowl-selection.el ends here
