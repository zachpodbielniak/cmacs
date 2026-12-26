;;; cmacs-env-tests.el --- Tests for the PATH bootstrap  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs-env)

(ert-deftest cmacs-env-test-keeps-the-order-of-the-list ()
  "The dirs end up on both paths in the order of the option.
Prepended one at a time they came out reversed, and linuxbrew outranked
~/.local/bin."
  (let* ((root (file-name-as-directory (make-temp-file "cmacs-env" t)))
         (a (concat root "a")) (b (concat root "b")) (c (concat root "c")))
    (unwind-protect
        ;; `cmacs-setenv' writes to this process's own environment.
        (cl-letf (((symbol-function 'cmacs-setenv) #'ignore))
          (dolist (dir (list a b c)) (make-directory dir))
          (dolist (prepend '(t nil))
            (let* ((cmacs-env-extra-path-dirs
                    (list a (concat root "missing") b c))
                   (cmacs-env-auto-bootstrap t)
                   (cmacs-env-prepend prepend)
                   (exec-path (list "/usr/bin"))
                   (process-environment (list "PATH=/usr/bin"))
                   (want (if prepend (list a b c "/usr/bin")
                           (list "/usr/bin" a b c))))
              (should (equal (cmacs-env-bootstrap) (list a b c)))
              (should (equal exec-path want))
              (should (equal (split-string (getenv "PATH") path-separator)
                             want))
              ;; Again changes nothing.
              (should-not (cmacs-env-bootstrap))
              (should (equal exec-path want)))))
      (delete-directory root t))))

(provide 'cmacs-env-tests)

;;; cmacs-env-tests.el ends here
