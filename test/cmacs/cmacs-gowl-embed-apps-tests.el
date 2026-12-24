;;; cmacs-gowl-embed-apps-tests.el --- ERT tests for the embed-app list  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; `gowl-embed-app' reads the .desktop files.  It called `xdg-data-home'
;; without loading xdg, which works only when something else already has,
;; so this looks at a child Emacs that has loaded nothing else.

;;; Code:

(require 'ert)
(require 'cl-lib)

(ert-deftest cmacs-gowl-embed-apps-test-lists-in-a-fresh-emacs ()
  "The list works with nothing but cmacs-gowl loaded, and has no twins."
  (let* ((data (make-temp-file "cmacs-gowl-apps" t))
         (apps (expand-file-name "applications" data))
         (process-environment
          (append (list (concat "XDG_DATA_HOME=" data)
                        (concat "XDG_DATA_DIRS=" data "/none"))
                  process-environment)))
    (unwind-protect
        (progn
          (make-directory apps t)
          (dolist (n '("one" "two"))
            (with-temp-file (expand-file-name (concat n ".desktop") apps)
              (insert "[Desktop Entry]\nType=Application\nName=Viewer\nExec=" n "\n")))
          (with-temp-buffer
            (should
             (eq 0 (call-process
                    (expand-file-name invocation-name invocation-directory)
                    nil t nil "-Q" "--batch"
                    "-L" (file-name-directory (locate-library "cmacs-gowl"))
                    "--eval" "(setq load-prefer-newer t)"
                    "-l" "cmacs-gowl"
                    "--eval" "(progn (princ \"\\n@@\") (prin1 (gowl-embed--list-apps)))")))
            (goto-char (point-max))
            (should (search-backward "@@" nil t))
            (goto-char (match-end 0))
            (let ((list (read (current-buffer))))
              (should (equal '("Viewer" "Viewer  (2)") (mapcar #'car list)))
              (should (equal '("one" "two")
                             (sort (mapcar #'cdr list) #'string<))))))
      (delete-directory data t))))

(provide 'cmacs-gowl-embed-apps-tests)
;;; cmacs-gowl-embed-apps-tests.el ends here
