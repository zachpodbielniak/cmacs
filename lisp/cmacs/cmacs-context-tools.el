;;; cmacs-context-tools.el --- Contexts as registered capabilities  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Three tools over cmacs-context.el:
;;
;;   context_list     the contexts there are, one per line
;;   context_current  the one you are in
;;   context_switch   switch to one
;;
;; A context's name is the person's own text -- a client, a project, a
;; diagnosis -- so every name shown to a caller goes through
;; `cmacs-redact-text', and a name is accepted back in the form it was
;; shown in: `context_switch' resolves what it is given against the
;; redacted names as well as the real ones, so a caller can switch to a
;; context without ever having been told what it is really called.  A
;; name the rules blank or withhold entirely is not listed and cannot be
;; switched to through a tool.
;;
;; `context_switch' starts programs, so the person decides, whatever
;; `cmacs-brigade-auto-approve' says: the tool only has them asked.
;; Nothing on the path of a tool call may prompt, so the asking happens
;; afterwards, from the command loop, by showing the plan buffer that a
;; first switch shows -- and the switch is then the person's own, made by
;; confirming it there.
;;
;; This file loads at startup with the other tool families, so its only
;; top-level requirement is the registry; cmacs-context is required in
;; the bodies.

;;; Code:

(require 'cl-lib)
(require 'cmacs-brigade-registry)

(declare-function cmacs-context-names "cmacs-context" ())
(declare-function cmacs-context-info "cmacs-context" (name))
(declare-function cmacs-context-current "cmacs-context" ())
(declare-function cmacs-context-switch "cmacs-context" (name &optional show-plan))
(declare-function cmacs-context--agent-p "cmacs-context" ())
(declare-function cmacs-context--ago "cmacs-context" (time))
(declare-function cmacs-redact-text "cmacs-redact" (string))

(defvar cmacs-context--approved)

(defun cmacs-context-tools--shown (name)
  "NAME as a caller may be shown it, or nil when it may not be shown.
One line, and never the empty string: a name the rules drop is not a
name a caller can use."
  (require 'cmacs-redact)
  (let ((shown (cmacs-redact-text name)))
    (and (stringp shown)
         (not (string-empty-p (string-trim shown)))
         ;; The fixed strings redaction answers with when it withholds a
         ;; text altogether start with a bracket; a name does not.
         (not (and (string-prefix-p "[" shown)
                   (not (string-prefix-p "[" name))))
         (replace-regexp-in-string "[\n\r\t]+" " " shown))))

(defun cmacs-context-tools--names ()
  "The contexts a caller may be told about: a list of (SHOWN . NAME)."
  (require 'cmacs-context)
  (delq nil
        (mapcar (lambda (name)
                  (let ((shown (cmacs-context-tools--shown name)))
                    (and shown (cons shown name))))
                (cmacs-context-names))))

(defun cmacs-context-tools--resolve (given)
  "The real name of the context a caller calls GIVEN, or signal.
GIVEN is matched against the names as shown, then ignoring case.  The
message for a name that is withheld is the one for a name that does not
exist."
  (let* ((given (string-trim (or given "")))
         (names (cmacs-context-tools--names)))
    (or (cdr (assoc given names))
        (cdr (cl-assoc given names :test #'string-equal-ignore-case))
        (error "No context called %s" given))))

(cmacs-brigade-deftool context-list
  "List the user's named contexts (saved arrangements of files, pages \
and applications), one per line: the name, whether it is the current \
one, how many applications and files it holds, its project and when it \
was last used.  Use context_switch to switch to one."
    ()
  :group 'context
  :example "emacsctl tool context list"
  (let ((names (cmacs-context-tools--names)))
    (if (null names)
        "No contexts."
      (mapconcat
       (pcase-lambda (`(,shown . ,name))
         (let ((info (cmacs-context-info name)))
           (format "%s%s\t%d apps\t%d files\t%s\tused %s"
                   shown
                   (if (plist-get info :current) " (current)" "")
                   (plist-get info :apps)
                   (plist-get info :files)
                   (let ((project (plist-get info :project)))
                     (if (stringp project)
                         (or (cmacs-context-tools--shown project) "-")
                       "-"))
                   (cmacs-context--ago (plist-get info :used)))))
       names "\n"))))

(cmacs-brigade-deftool context-current
  "Return the name of the context the user is in, or \"none\"."
    ()
  :group 'context
  :example "emacsctl tool context current"
  (require 'cmacs-context)
  (let ((current (cmacs-context-current)))
    (or (and current (cmacs-context-tools--shown current))
        "none")))

(defvar cmacs-context-tools--asking nil
  "The context the user is about to be asked about, or nil.")

(defun cmacs-context-tools-ask (name)
  "Have the user asked, from the command loop, about switching to NAME.

What they are shown is the plan `cmacs-context-switch' shows with a
prefix argument: everything the switch would start and open, and nothing
is done until they confirm it there.  Not a question asked here: the
caller is inside a dispatch, where a prompt would stop the editor, and
no setting of the caller's side is the user's yes.

Signals when a question is already waiting to be asked, or when nobody
is there to be asked."
  (when noninteractive
    (error "Switching needs the user's agreement and nobody is here to give it"))
  (when cmacs-context-tools--asking
    (error "The user is already being asked about %s"
           (or (cmacs-context-tools--shown cmacs-context-tools--asking)
               "a context")))
  (setq cmacs-context-tools--asking name)
  (cmacs-context-tools--ask-when-free 600))

(defun cmacs-context-tools--ask-when-free (tries)
  "Show the plan once nothing is in the way, looking TRIES times.
In the way: a dispatch still running, whose wait may run this timer, and
a minibuffer the user is typing in."
  (run-at-time
   (if (= tries 600) 0 0.5) nil
   (lambda ()
     (let ((name cmacs-context-tools--asking))
       (cond
        ((and (> tries 0)
              (or (cmacs-context--agent-p) (active-minibuffer-window)))
         (cmacs-context-tools--ask-when-free (1- tries)))
        (t
         (setq cmacs-context-tools--asking nil)
         (if (<= tries 0)
             (message "An agent asked to switch to the context %s" name)
           (with-demoted-errors "cmacs-context: %S"
             (cmacs-context-switch name t)
             (message "%s"
                      (substitute-command-keys
                       "An agent asks to switch here; \\<cmacs-journal-restore-mode-map>\\[cmacs-journal-restore-confirm] agrees, \\[quit-window] does not."))))))))))

(defun cmacs-context-tools-switch-back (name)
  "Undo a `context_switch' by switching back to NAME.
The person asking for the undo is the yes.  An agent undoing its own
action is not a person, and going back starts programs like going there."
  (when (cmacs-context--agent-p)
    (error "Switching back is the user's to agree to; use context_switch"))
  (let ((cmacs-context--approved t))
    (cmacs-context-switch name)))

(cmacs-brigade-deftool context-switch
  "Ask the user to switch their desktop to the named context: that \
opens its files and pages, starts the applications it holds that are not \
running, moves the running ones to their tags and rebuilds the editor's \
windows.  Nothing is closed.  The user is shown what it would do and it \
happens only if they agree.  Returns at once, before they have answered; \
context_current says where they are."
    ((name string "The context's name, as context_list shows it"))
  :group 'context :destructive t :confirm 'ask
  :undo 'cmacs-brigade-undo-capture-context-switch
  :example "emacsctl tool context switch --name work"
  (let ((real (cmacs-context-tools--resolve name)))
    (cmacs-context-tools-ask real)
    (format "The user is being asked about switching to %s; nothing changes \
unless they agree."
            (or (cmacs-context-tools--shown real) name))))

(provide 'cmacs-context-tools)

;;; cmacs-context-tools.el ends here
