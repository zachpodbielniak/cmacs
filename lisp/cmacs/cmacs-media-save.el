;;; cmacs-media-save.el --- Write a file whole or not at all -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; `with-temp-file' truncates its file when the body has run, and an error
;; or a full disk while it writes leaves nothing of the old one.  The
;; editors that keep a person's work in a text file (a .vstudio project, a
;; .cad part, a transcript) write through `cmacs-media-save-text' instead.
;; Its counterpart for what C writes is cmacs/vidstudio/cmacs-media-save.h.

;;; Code:

(defun cmacs-media-save-text (file text)
  "Make TEXT the contents of FILE, or leave FILE as it is and signal.
A link is written through, and the file keeps its permissions.  TEXT is
written as UTF-8."
  (let* ((file (expand-file-name file))
         (target (file-truename file))
         (dir (file-name-directory target))
         (coding-system-for-write 'utf-8-unix))
    (if (or (file-remote-p target)
            (not (file-writable-p dir))
            (and (file-exists-p target) (not (file-regular-p target))))
        ;; Nothing can be moved into place there.
        (write-region text nil target nil 'silent)
      (let ((tmp (make-temp-file (expand-file-name ".cmacs-save-" dir)))
            (done nil))
        (unwind-protect
            (progn
              (write-region text nil tmp nil 'silent)
              (set-file-modes tmp (or (file-modes target)
                                      (default-file-modes)))
              (rename-file tmp target t)
              (setq done t))
          (unless done (ignore-errors (delete-file tmp))))))))

(provide 'cmacs-media-save)
;;; cmacs-media-save.el ends here
