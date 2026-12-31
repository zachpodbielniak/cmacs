;;; cmacs-transcribe-realtime-doc-tests.el --- both manuals cover the live transcript  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; doc_org/cmacs/transcribe/realtime.org and
;; doc/cmacs/transcribe/realtime.texi are two full chapters about one
;; feature.  Its commands, options, hook and keys are read from the
;; source, so a new one fails here until both chapters have it.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-transcribe-realtime nil t)

(defvar cmacs-transcribe-realtime-mode-map)

(defconst cmacs-rt-doc-tests--root
  (expand-file-name "../.." (file-name-directory (or load-file-name buffer-file-name)))
  "The top of the source tree.")

(defun cmacs-rt-doc-tests--file (rel)
  "Contents of REL under the source tree; skip the test without it."
  (let ((f (expand-file-name rel cmacs-rt-doc-tests--root)))
    (unless (file-readable-p f) (ert-skip (concat "no " rel)))
    (with-temp-buffer (insert-file-contents f) (buffer-string))))

(defun cmacs-rt-doc-tests--chapters ()
  "Alist of (NAME . TEXT) for the two chapters."
  (mapcar (lambda (f) (cons f (cmacs-rt-doc-tests--file f)))
          '("doc_org/cmacs/transcribe/realtime.org"
            "doc/cmacs/transcribe/realtime.texi")))

(defun cmacs-rt-doc-tests--symbols (heads)
  "Public names defined in the source by a form starting with one of HEADS.
A function counts only when it is a command."
  (with-temp-buffer
    (insert-file-contents (expand-file-name "lisp/cmacs/cmacs-transcribe-realtime.el"
                                            cmacs-rt-doc-tests--root))
    (let (out)
      (condition-case nil
          (while t
            (let ((form (read (current-buffer))))
              (when (and (memq (car-safe form) heads)
                         (string-prefix-p "cmacs-transcribe-realtime"
                                          (format "%s" (nth 1 form)))
                         (not (string-search "--" (format "%s" (nth 1 form))))
                         (or (not (eq (car form) 'defun))
                             (cl-some (lambda (x) (eq (car-safe x) 'interactive)) form)))
                (push (symbol-name (nth 1 form)) out))))
        (end-of-file nil))
      out)))

(defun cmacs-rt-doc-tests--names-p (name text)
  "Non-nil when TEXT has NAME, not merely a longer name starting with it."
  (string-match-p (concat "\\(?:\\`\\|[^[:alnum:]-]\\)" (regexp-quote name)
                          "\\(?:\\'\\|[^[:alnum:]-]\\)")
                  text))

(ert-deftest cmacs-rt-doc-test-names ()
  "Every command, option and hook is in both chapters."
  (let ((names (cmacs-rt-doc-tests--symbols '(defun defcustom defvar defface))))
    (should (> (length names) 30))
    (pcase-dolist (`(,file . ,text) (cmacs-rt-doc-tests--chapters))
      (should (equal (cons file (cl-remove-if
                                 (lambda (n) (or (cmacs-rt-doc-tests--names-p n text)
                                                 (string-suffix-p "-mode-map" n)))
                                 names))
                     (list file))))))

(ert-deftest cmacs-rt-doc-test-keys ()
  "Every key of the buffer is in both chapters."
  (skip-unless (featurep 'cmacs-transcribe-realtime))
  (let (keys)
    (cl-labels ((walk (map prefix)
                  (map-keymap
                   (lambda (event def)
                     (let ((seq (vconcat prefix (vector event))))
                       (cond ((keymapp def)
                              (unless (string-suffix-p "-state" (format "%s" event))
                                (walk def seq)))
                             ((and def (string-prefix-p "cmacs-transcribe-realtime"
                                                        (format "%s" def)))
                              (push (key-description seq) keys)))))
                   map)))
      (let ((own (copy-keymap cmacs-transcribe-realtime-mode-map)))
        (set-keymap-parent own nil)
        (walk own [])))
    (should (> (length keys) 10))
    (pcase-dolist (`(,file . ,text) (cmacs-rt-doc-tests--chapters))
      (dolist (key keys)
        (should (equal (list file key)
                       (and (string-match-p
                             (concat (if (string-suffix-p ".org" file) "=" "@kbd{")
                                     (regexp-quote key)
                                     (if (string-suffix-p ".org" file) "=" "}"))
                             text)
                            (list file key))))))))

(ert-deftest cmacs-rt-doc-test-defaults ()
  "The reference tables give the defaults the code has."
  (skip-unless (featurep 'cmacs-transcribe-realtime))
  (let ((org (cmacs-rt-doc-tests--file "doc_org/cmacs/transcribe/realtime.org")))
    (dolist (name (cmacs-rt-doc-tests--symbols '(defcustom)))
      (let ((default (eval (car (get (intern name) 'standard-value)) t)))
        (should (equal name
                       (and (string-match-p
                             (format "^| =%s= +| =%s= +|" (regexp-quote name)
                                     (regexp-quote (prin1-to-string default)))
                             org)
                            name)))))))

(ert-deftest cmacs-rt-doc-test-linked ()
  "The manual includes the chapter, and the index links the page."
  (let ((texi (cmacs-rt-doc-tests--file "doc/cmacs/cmacs.texi"))
        (chapter (cmacs-rt-doc-tests--file "doc/cmacs/transcribe/realtime.texi")))
    (should (string-match-p "^@include transcribe/realtime\\.texi$" texi))
    (should (string-match-p "^\\* CMacs Transcribe Realtime::" texi))
    (should (string-match-p "^@node CMacs Transcribe Realtime$" chapter))
    (should (string-match-p "file:realtime\\.org"
                            (cmacs-rt-doc-tests--file
                             "doc_org/cmacs/transcribe/index.org")))))

(provide 'cmacs-transcribe-realtime-doc-tests)
;;; cmacs-transcribe-realtime-doc-tests.el ends here
