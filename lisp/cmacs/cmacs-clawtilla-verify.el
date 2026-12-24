;;; cmacs-clawtilla-verify.el --- Comparing emoji for an agent  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; When somebody verifies an agent's Matrix device, seven emoji have to be
;; compared before it times out in a few minutes.  It comes as a decision
;; like any other; this file brings it up in a buffer of its own rather
;; than leaving it in a list.
;;
;; When a prompt opens, what it says and what can be answered is
;; libclawt's (clawt-verify-prompt.h), so every client on the fleet opens
;; and closes the same one.  Nothing here compares anything: a person
;; does, and answers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)

(declare-function cmacs-clawtilla--verify-list
                  "cmacs-clawtilla-remote-defuns.c")
(declare-function cmacs-clawtilla--verify-settled
                  "cmacs-clawtilla-remote-defuns.c")
(declare-function cmacs-clawtilla--verify-dismiss
                  "cmacs-clawtilla-remote-defuns.c")

(defvar-local cmacs-clawtilla-verify--prompt nil
  "The prompt this buffer shows, as libclawt describes it.")

(defun cmacs-clawtilla-verify--buffer (conn id)
  "Return the buffer showing the prompt ID of CONN, or nil."
  (seq-find (lambda (buffer)
              (with-current-buffer buffer
                (and (derived-mode-p 'cmacs-clawtilla-verify-mode)
                     (eq cmacs-clawtilla-connection conn)
                     (equal id (alist-get 'id
                                          cmacs-clawtilla-verify--prompt)))))
            (buffer-list)))

(defun cmacs-clawtilla-verify--draw ()
  "Draw this buffer's prompt."
  (let ((inhibit-read-only t)
        (prompt cmacs-clawtilla-verify--prompt))
    (erase-buffer)
    (insert (propertize (or (alist-get 'heading prompt) "")
                        'face 'cmacs-clawtilla-heading)
            "\n\n" (or (alist-get 'status prompt) "") "\n")
    (when (alist-get 'emoji prompt)
      (insert "\n")
      (dolist (emoji (alist-get 'emoji prompt))
        (insert "    " (or (alist-get 'symbol emoji) "?") "  "
                (or (alist-get 'name emoji) "") "\n"))
      (when (alist-get 'decimals prompt)
        (insert "\n    " (cmacs-clawtilla-dim (alist-get 'decimals prompt))
                "\n")))
    (when (alist-get 'hint prompt)
      (insert "\nNote: " (alist-get 'hint prompt) "\n"))
    (insert "\n")
    (dolist (answer (alist-get 'answers prompt))
      (let ((wire (alist-get 'wire answer)))
        (insert-text-button
         (format "[ %s ]" (alist-get 'label answer))
         'follow-link t
         'action (lambda (_button) (cmacs-clawtilla-verify-answer wire)))
        (insert "  ")))
    (insert "\n\n" (cmacs-clawtilla-dim
                    "TAB moves to an answer, RET gives it, q leaves it for later")
            "\n")
    (goto-char (point-min))))

(defun cmacs-clawtilla-verify-answer (wire)
  "Answer this buffer's prompt with WIRE, one of the answers it offers."
  (let ((buffer (current-buffer))
        (conn cmacs-clawtilla-connection)
        (prompt cmacs-clawtilla-verify--prompt))
    (unless (seq-find (lambda (answer) (equal wire (alist-get 'wire answer)))
                      (alist-get 'answers prompt))
      (user-error "That is not an answer to this"))
    (cmacs-clawtilla-request
     conn "decision.answer"
     (list (cons 'decision (alist-get 'id prompt)) (cons 'answer wire)
           (cons 'via "inbox"))
     (lambda (_data err)
       (when err
         (message "clawtilla: %s" err)
         ;; Not taken, so it can be given again.
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (setq cmacs-clawtilla-verify--prompt prompt)
             (cmacs-clawtilla-verify--draw))))))
    ;; An answer on its way offers no second one.
    (setq cmacs-clawtilla-verify--prompt
          (cons '(answers) (assq-delete-all 'answers (copy-alist prompt))))
    (cmacs-clawtilla-verify--draw)))

(defun cmacs-clawtilla-verify-dismiss ()
  "Close this prompt.  The decision stays where decisions are listed."
  (interactive)
  (when-let* ((handle (cmacs-clawtilla-connection-handle
                       cmacs-clawtilla-connection)))
    (cmacs-clawtilla--verify-dismiss
     handle (alist-get 'id cmacs-clawtilla-verify--prompt)))
  (quit-window t))

(defvar cmacs-clawtilla-verify-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "TAB") #'forward-button)
    (define-key map (kbd "<backtab>") #'backward-button)
    (define-key map (kbd "q") #'cmacs-clawtilla-verify-dismiss)
    map)
  "Keymap for `cmacs-clawtilla-verify-mode'.")

(define-derived-mode cmacs-clawtilla-verify-mode special-mode
  "Clawtilla-Verify"
  "Major mode for comparing the emoji of a device verification."
  :group 'cmacs-clawtilla)

(cmacs-clawtilla-setup-evil cmacs-clawtilla-verify-mode-map
                            'cmacs-clawtilla-verify-mode)

(defun cmacs-clawtilla-verify--apply (conn changes)
  "Open, redraw and close the prompts of CONN as CHANGES say."
  (dolist (change changes)
    (let* ((id (alist-get 'id change))
           (buffer (cmacs-clawtilla-verify--buffer conn id)))
      (pcase (alist-get 'change change)
        ("close"
         (when (alist-get 'outcome change)
           (message "clawtilla: %s" (alist-get 'outcome change)))
         (when buffer
           (dolist (window (get-buffer-window-list buffer nil t))
             (quit-window nil window))
           (kill-buffer buffer)))
        (_
         (unless buffer
           (setq buffer (generate-new-buffer "*clawtilla verify*"))
           (with-current-buffer buffer
             (cmacs-clawtilla-verify-mode)
             (setq-local cmacs-clawtilla-connection conn)))
         (with-current-buffer buffer
           (setq cmacs-clawtilla-verify--prompt change)
           (cmacs-clawtilla-verify--draw))
         ;; Beside what is being done, never instead of it.
         (when (equal (alist-get 'change change) "open")
           (display-buffer buffer '((display-buffer-pop-up-window
                                     display-buffer-use-some-window)
                                    (inhibit-same-window . t)
                                    (window-height . fit-window-to-buffer)))))))))

(defun cmacs-clawtilla-verify--read (conn)
  "Bring the prompts of CONN in line with its open decisions."
  (cmacs-clawtilla-request-raw
   conn "decision.list" nil
   (lambda (json err)
     (when-let* ((handle (cmacs-clawtilla-connection-handle conn))
                 (decisions (and (not err)
                                 (cmacs-clawtilla-member-json
                                  (cmacs-clawtilla-payload-text json)
                                  'decisions)))
                 (changes (cmacs-clawtilla--verify-list handle decisions)))
       (cmacs-clawtilla-verify--apply conn
                                      (cmacs-clawtilla--parse changes))))))

(defun cmacs-clawtilla-verify--on-event (conn kind data)
  "Follow the decisions of CONN that are a verification: KIND with DATA."
  (when (member kind '("decision.asked" "decision.settled"))
    (let ((id (cmacs-clawtilla-event-detail data 'decision)))
      (when (cmacs-clawtilla-ask "verify-decision" :id id)
        (if (equal kind "decision.asked")
            (cmacs-clawtilla-verify--read conn)
          (when-let* ((changes (cmacs-clawtilla--verify-settled
                                (cmacs-clawtilla-connection-handle conn) id
                                (cmacs-clawtilla-event-detail data 'answer))))
            (cmacs-clawtilla-verify--apply
             conn (cmacs-clawtilla--parse changes))))))))

(when (fboundp 'cmacs-clawtilla--verify-list)
  (add-hook 'cmacs-clawtilla-event-hook #'cmacs-clawtilla-verify--on-event))

(provide 'cmacs-clawtilla-verify)

;;; cmacs-clawtilla-verify.el ends here
