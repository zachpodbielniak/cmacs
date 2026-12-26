;;; cmacs-gsurf-ai.el --- AI commands for gsurf pages  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Bridge the gsurf live browser to cmacs-ai: summarize the current page or
;; ask a question about it.  Page text is extracted asynchronously (the page
;; need not be focused) and the answer streams into the result window the
;; other cmacs-ai actions use, so Emacs never waits for the model and the
;; conversation can go on there.
;;
;; The command is the user's, but a model reads what it sends: the page goes
;; through the redaction rules first (cmacs-redact.el), and a page they
;; exclude is not sent at all.

;;; Code:

(require 'subr-x)
(eval-when-compile (require 'cmacs-redact))

(declare-function cmacs-ai-textops-stream "cmacs-ai-textops"
                  (title subtitle system prompt &optional retry images))
(declare-function cmacs-redact-buffer-p "cmacs-redact" (buffer-or-name))
(declare-function cmacs-redact-url "cmacs-redact" (url))
(declare-function cmacs-redact-text "cmacs-redact" (string))
(declare-function cmacs-gsurf--page-text "cmacs-gsurf" (buffer callback))
(declare-function cmacs-gsurf-attached-p "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-get-uri "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-get-title "cmacs-gsurf-defuns.c" (buffer))

(defgroup cmacs-gsurf-ai nil
  "AI commands for the cmacs-gsurf embedded browser."
  :group 'cmacs-gsurf
  :prefix "cmacs-gsurf-ai-")

(defcustom cmacs-gsurf-ai-max-chars 16000
  "Maximum characters of page text sent to the model.
Longer pages are truncated to keep the request within limits."
  :type 'integer
  :group 'cmacs-gsurf-ai)

(defconst cmacs-gsurf-ai--summarize-system
  "You summarize web pages.  Use concise Org-mode markup: a
one-line *TL;DR*, then the key points as a short bullet list.  No preamble."
  "The system prompt of `cmacs-gsurf-summarize'.")

(defconst cmacs-gsurf-ai--ask-system
  "Answer the question using ONLY the page content above.
Use Org-mode markup; say so if the page does not contain the answer."
  "The system prompt of `cmacs-gsurf-ask'.")

(defun cmacs-gsurf-ai--require ()
  "Signal unless the current buffer's page may be sent to a model."
  (unless (cmacs-gsurf-attached-p (current-buffer))
    (user-error "Not a gsurf buffer"))
  (require 'cmacs-redact)
  (when (cmacs-redact-as-model (cmacs-redact-buffer-p (current-buffer)))
    (user-error "Your privacy rules keep this page from a model")))

(defun cmacs-gsurf-ai--truncate (text)
  (if (> (length text) cmacs-gsurf-ai-max-chars)
      (substring text 0 cmacs-gsurf-ai-max-chars)
    text))

(defun cmacs-gsurf-ai--context (buffer text)
  "Format a Title/URL/page-text context block for BUFFER, or signal.
Everything in it has been through the redaction rules, the text before it
is cut so that no match is cut in two."
  (require 'cmacs-redact)
  (cmacs-redact-as-model
    (let ((url (cmacs-redact-url
                (or (ignore-errors (cmacs-gsurf-get-uri buffer)) ""))))
      ;; Asked again: the page may have moved on while its text was read.
      (when (or (null url) (cmacs-redact-buffer-p buffer))
        (user-error "Your privacy rules keep this page from a model"))
      (format "Title: %s\nURL: %s\n\nPage text:\n%s"
              (cmacs-redact-text
               (or (ignore-errors (cmacs-gsurf-get-title buffer)) ""))
              url
              (cmacs-gsurf-ai--truncate (cmacs-redact-text text))))))

(defun cmacs-gsurf-ai--run (buffer title system suffix)
  "Stream what SYSTEM makes of BUFFER's page into a window called TITLE.
SUFFIX is appended to the page's context block."
  (cmacs-gsurf--page-text
   buffer
   (lambda (text)
     (when (buffer-live-p buffer)
       (require 'cmacs-ai-textops)
       (cmacs-ai-textops-stream
        title (buffer-name buffer) system
        (concat (cmacs-gsurf-ai--context buffer text) suffix)
        (lambda ()
          (unless (buffer-live-p buffer)
            (user-error "That page is closed"))
          (cmacs-gsurf-ai--run buffer title system suffix)))))))

;;;###autoload
(defun cmacs-gsurf-summarize ()
  "Summarize the current gsurf page with cmacs-ai, in the result window."
  (interactive)
  (cmacs-gsurf-ai--require)
  (cmacs-gsurf-ai--run (current-buffer) "Page summary"
                       cmacs-gsurf-ai--summarize-system ""))

;;;###autoload
(defun cmacs-gsurf-ask (question)
  "Ask a QUESTION about the current gsurf page with cmacs-ai.
The answer streams into the result window."
  (interactive "sAsk about this page: ")
  (cmacs-gsurf-ai--require)
  (cmacs-gsurf-ai--run (current-buffer) "Page question"
                       cmacs-gsurf-ai--ask-system
                       (format "\n\nQuestion: %s" question)))

(provide 'cmacs-gsurf-ai)
;;; cmacs-gsurf-ai.el ends here
