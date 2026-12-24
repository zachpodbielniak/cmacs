;;; cmacs-gowl-switcher-tests.el --- ERT tests for the window switcher bridge  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; `cmacs-gowl-switch-window' against a stubbed compositor: the
;; `switcher-list' reply is the exact text gowl's switcher sends (one
;; INDEX TAB APP-ID TAB TITLE line per card, real tabs and line feeds --
;; deps/gowl/tests/test-switcher-list.c checks the C side of the same
;; format).  The reply used to carry a literal backslash-t, so this
;; parser found no candidates and the command always said "No windows
;; to switch to".
;;
;; No test talks to a running gowl.  Stubs of C DEFUNs take &rest.

;;; Code:

(require 'cmacs)
(require 'ert)
(require 'cl-lib)
(require 'cmacs-gowl-switcher)

(defvar cmacs-gowl-switcher-tests--listing
  "0\tfoot\tterm\n1\tfirefox\tdocs page\n2\t\t\n"
  "A `switcher-list' reply, as gowl formats it.")

(defmacro cmacs-gowl-switcher-tests--with-gowl (commands &rest body)
  "Run BODY with gowl stubbed; record each command line in COMMANDS."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
             ((symbol-function 'gowl-run-command)
              (lambda (line &rest _)
                (push line ,commands)
                (cond
                 ((string= line "switcher-list")
                  cmacs-gowl-switcher-tests--listing)
                 ((string-prefix-p "switcher" line) "OK switcher")
                 (t "ERROR unknown")))))
     ,@body))

(ert-deftest cmacs-gowl-switcher-test-collect-parses-the-listing ()
  "Every card of the reply becomes a candidate, in card order."
  (let (commands)
    (cmacs-gowl-switcher-tests--with-gowl commands
      (let ((cmacs-gowl-switcher-format "%s|%s"))
        (should (equal (cmacs-gowl-switcher--collect)
                       '(("foot|term" 0) ("firefox|docs page" 1)
                         ("|" 2))))))))

(ert-deftest cmacs-gowl-switcher-test-literal-escapes-are-not-a-listing ()
  "The old reply, with backslash escapes, yields nothing -- the bug."
  (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
            ((symbol-function 'gowl-run-command)
             (lambda (&rest _) "0\\tfoot\\tterm\\n")))
    (should (null (cmacs-gowl-switcher--collect)))))

(ert-deftest cmacs-gowl-switcher-test-switch-window-previews-and-commits ()
  "The strip opens in preview mode, and the choice selects and commits."
  (let (commands)
    (cmacs-gowl-switcher-tests--with-gowl commands
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _)
                   (format cmacs-gowl-switcher-format "firefox" "docs page"))))
        (let ((cmacs-gowl-switcher-preview t))
          (should (equal (cmacs-gowl-switch-window)
                         (format cmacs-gowl-switcher-format
                                 "firefox" "docs page"))))))
    (setq commands (nreverse commands))
    ;; Opened as a preview, so its keys go to the minibuffer.
    (should (equal (car commands) "switcher preview"))
    (should (member "switcher-select 1" commands))
    (should (equal (car (last commands)) "switcher-close"))))

(ert-deftest cmacs-gowl-switcher-test-quit-cancels-the-strip ()
  "Quitting the minibuffer closes the strip without committing."
  (let (commands)
    (cmacs-gowl-switcher-tests--with-gowl commands
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (signal 'quit nil))))
        (let ((cmacs-gowl-switcher-preview t))
          (should (eq (condition-case nil
                          (progn (cmacs-gowl-switch-window) 'returned)
                        (quit 'quit))
                      'quit)))))
    (should (equal (car commands) "switcher-close cancel"))))

(ert-deftest cmacs-gowl-switcher-test-unique-labels ()
  "Equal labels are told apart, and never by one a window really has."
  (should (equal (cmacs-gowl-switcher-unique-labels
                  '(("a" . 1) ("a" . 2) ("a  (2)" . 3) ("a" . 4) ("b" . 5)))
                 '(("a" . 1) ("a  (3)" . 2) ("a  (2)" . 3) ("a  (4)" . 4)
                   ("b" . 5)))))

(ert-deftest cmacs-gowl-switcher-test-twin-windows-can-both-be-chosen ()
  "Of two windows with one application and title, the second is reachable."
  (let ((cmacs-gowl-switcher-tests--listing "0\tfoot\tshell\n1\tfoot\tshell\n")
        (cmacs-gowl-switcher-preview t)
        commands)
    (cmacs-gowl-switcher-tests--with-gowl commands
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt table &rest _)
                   (cadr (all-completions "" table)))))
        (cmacs-gowl-switch-window)))
    (should (member "switcher-select 1" commands))
    (should-not (member "switcher-select 0" commands))))

(provide 'cmacs-gowl-switcher-tests)
;;; cmacs-gowl-switcher-tests.el ends here
