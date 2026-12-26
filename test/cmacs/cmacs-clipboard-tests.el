;;; cmacs-clipboard-tests.el --- Tests for the clipboard history buffer  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The history is a directory of files, and the compositor is one
;; function, `gowl-run-command'; both are stood in for here.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs-clipboard)

(declare-function cmacs-gowl--kill-transient-p "cmacs-gowl" (text))

(defvar cmacs-clipboard-tests--sent nil
  "What reached the clipboard through `interprogram-cut-function'.")
(defvar cmacs-clipboard-tests--commands nil
  "The commands the compositor was given, newest first.")

(defmacro cmacs-clipboard-tests--with (reply &rest body)
  "Run BODY in the history buffer, with entries 7 (hunter2) and 6.
REPLY is a function of a command's text, the compositor's answer to it."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "cmacs-clipboard" t))
          (process-environment (cons (concat "XDG_STATE_HOME=" dir)
                                     process-environment))
          (kill-ring nil)
          (kill-ring-yank-pointer nil)
          (cmacs-clipboard-buffer " *clipboard test*")
          (cmacs-clipboard-tests--sent nil)
          (cmacs-clipboard-tests--commands nil)
          (old (default-value 'interprogram-cut-function)))
     (unwind-protect
         (cl-letf (((symbol-function 'gowl-run-command)
                    (lambda (command &rest _)
                      (push command cmacs-clipboard-tests--commands)
                      (funcall ,reply command))))
           (setq-default interprogram-cut-function
                         (lambda (text)
                           (push text cmacs-clipboard-tests--sent)))
           (make-directory (cmacs-clipboard--dir) t)
           (write-region "7\ttext/plain\t7\thunter2\n6\ttext/plain\t3\tabc\n"
                         nil (cmacs-clipboard--index-file) nil 'quiet)
           (save-window-excursion
             (cmacs-clipboard)
             (with-current-buffer cmacs-clipboard-buffer
               ,@body)))
       (setq-default interprogram-cut-function old)
       (when (get-buffer cmacs-clipboard-buffer)
         (with-current-buffer cmacs-clipboard-buffer
           (set-buffer-modified-p nil))
         (kill-buffer cmacs-clipboard-buffer))
       (delete-directory dir t))))

(defun cmacs-clipboard-tests--kill (text)
  "Kill the line of the entry that shows TEXT."
  (goto-char (point-min))
  (search-forward text)
  (beginning-of-line)
  (kill-whole-line))

(ert-deftest cmacs-clipboard-test-deleting-sends-nothing-back ()
  "Neither the kill nor the save puts the entry on the clipboard again.
The module would store it as a new entry, in full when it is short."
  (cmacs-clipboard-tests--with (lambda (_) "OK deleted")
    (cmacs-clipboard-tests--kill "hunter2")
    (should-not cmacs-clipboard-tests--sent)
    (setq last-command nil)             ; not one long kill
    (kill-ring-save (point-min) (point-max))
    (should-not cmacs-clipboard-tests--sent)
    (save-buffer)
    (should-not cmacs-clipboard-tests--sent)
    (should (equal cmacs-clipboard-tests--commands '("clipboard-delete 7")))
    (should-not (buffer-modified-p))
    ;; Undo by yanking still works: only the clipboard is left out.
    (should (string-search "hunter2" (car (last kill-ring))))))

(ert-deftest cmacs-clipboard-test-killed-line-is-transient ()
  "A killed entry is marked for whatever sends the kill ring on later.
Another buffer has the ordinary `interprogram-cut-function', and with
`yank-pop-change-selection' it gets this text."
  (skip-unless (require 'cmacs-gowl nil t))
  (cmacs-clipboard-tests--with (lambda (_) "OK deleted")
    (let ((this-command nil) (real-this-command nil))
      (cmacs-clipboard-tests--kill "hunter2")
      (should (cmacs-gowl--kill-transient-p (car kill-ring)))
      ;; From the middle of a line as well.
      (goto-char (point-min))
      (search-forward "ab")
      (kill-line)
      (should (cmacs-gowl--kill-transient-p (car kill-ring))))))

(ert-deftest cmacs-clipboard-test-failed-delete-is-not-reported-as-done ()
  "Without a compositor, or when it refuses, saving says so and keeps the id."
  (dolist (reply (list #'ignore (lambda (_) (error "Not running"))
                       (lambda (_) "ERROR disk full")))
    (cmacs-clipboard-tests--with reply
      (cmacs-clipboard-tests--kill "hunter2")
      (let ((err (should-error (save-buffer) :type 'user-error)))
        (should (string-search "1 of 1 not deleted" (cadr err))))
      (should (buffer-modified-p))
      ;; Saving again tries again.
      (should-error (save-buffer) :type 'user-error)
      (should (equal cmacs-clipboard-tests--commands
                     '("clipboard-delete 7" "clipboard-delete 7"))))))

(ert-deftest cmacs-clipboard-test-counts-what-was-deleted ()
  "Only entries that went are counted, and one gone already is no failure."
  (cmacs-clipboard-tests--with (lambda (command)
                                 (if (string-suffix-p "7" command)
                                     "ERROR no such entry"
                                   "OK deleted"))
    (cmacs-clipboard-tests--kill "hunter2")
    (cmacs-clipboard-tests--kill "abc")
    (let (said)
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args)
                   (when format (setq said (apply #'format format args))))))
        (save-buffer))
      (should (equal said "1 entry deleted")))
    (should-not (buffer-modified-p))))

(ert-deftest cmacs-clipboard-test-clear-and-copy-report-failure ()
  "Clearing the history and copying an entry fail out loud."
  (cl-letf (((symbol-function 'yes-or-no-p) #'always))
    (cmacs-clipboard-tests--with #'ignore
      (should-error (cmacs-clipboard-clear) :type 'user-error)
      (goto-char (point-min))
      (search-forward "hunter2")
      (should-error (cmacs-clipboard-copy) :type 'user-error))
    (cmacs-clipboard-tests--with (lambda (_) "OK")
      (goto-char (point-min))
      (search-forward "hunter2")
      (cmacs-clipboard-copy)
      (cmacs-clipboard-clear)
      (should (equal cmacs-clipboard-tests--commands
                     '("clipboard-clear" "clipboard-copy 7"))))))

(provide 'cmacs-clipboard-tests)

;;; cmacs-clipboard-tests.el ends here
