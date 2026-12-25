;;; cmacs-lattice-page.el --- Pages of the Matrix client -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; This file is part of CMacs.

;; CMacs is free software: you can redistribute it and/or modify it
;; under the terms of the GNU Affero General Public License as published
;; by the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; CMacs is distributed in the hope that it will be useful, but WITHOUT
;; ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
;; FITNESS FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public
;; License for more details.

;; You should have received a copy of the GNU Affero General Public
;; License along with CMacs.  If not, see <https://www.gnu.org/licenses/>.

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Settings, members, search results and the like are all the same kind
;; of buffer: headings, and lines that do something on RET.  A page is a
;; function that draws it from what is known now.  What it asks the
;; daemon for is stored in the page, and storing draws it again; so do
;; the events the page names.

;;; Code:

(require 'cmacs-lattice)
(require 'cmacs-lattice-rooms)
(require 'cmacs-evil)

(defvar-local cmacs-lattice-page--draw nil "The function that draws.")
(defvar-local cmacs-lattice-page--events nil "Events that redraw it.")
(defvar-local cmacs-lattice-page--data nil "What was asked for, a plist.")
(defvar-local cmacs-lattice-page--timer nil)
(defvar-local cmacs-lattice-page--open nil "Asks for what it follows.")
(defvar-local cmacs-lattice-page-account nil "The account it is about.")

;;;; Drawing

(defun cmacs-lattice-page-heading (text)
  "Insert the heading TEXT."
  (unless (bobp) (insert "\n"))
  (insert (propertize text 'face 'cmacs-lattice-group
                      'cmacs-lattice-heading t)
          "\n"))

(defun cmacs-lattice-page-item (text &optional action help)
  "Insert the line TEXT, on which RET calls ACTION; HELP says what it does."
  (let ((start (point)))
    (insert "  " text "\n")
    (when action
      (add-text-properties start (1- (point))
                           (list 'cmacs-lattice-do action
                                 'mouse-face 'highlight
                                 'help-echo (or help "RET"))))))

(defun cmacs-lattice-page-button (text action)
  "Insert the line TEXT, which looks like something to press: ACTION."
  (cmacs-lattice-page-item (propertize text 'face 'link) action))

(defun cmacs-lattice-page-field (label value &optional action)
  "Insert LABEL and VALUE; RET on it calls ACTION, which changes it."
  (cmacs-lattice-page-item
   (concat (propertize (string-pad (concat label ":") 20)
                       'face 'cmacs-lattice-dim)
           (if (or (null value) (equal value ""))
               (propertize "none" 'face 'cmacs-lattice-dim)
             (if (stringp value) value (format "%s" value)))
           (if action (propertize "  (change)" 'face 'cmacs-lattice-dim) ""))
   action))

(defun cmacs-lattice-page-note (text)
  "Insert TEXT, small print."
  (insert "  " (propertize text 'face 'cmacs-lattice-dim) "\n"))

(defun cmacs-lattice-page-redraw (&optional buffer)
  "Draw BUFFER, a page, again, keeping its line."
  (with-current-buffer (or buffer (current-buffer))
    (let ((inhibit-read-only t)
          (line (line-number-at-pos)) (column (current-column))
          (starts (mapcar (lambda (window)
                            (cons window
                                  (line-number-at-pos (window-start window))))
                          (get-buffer-window-list nil nil t))))
      (erase-buffer)
      (unless (cmacs-lattice-connected-p)
        (cmacs-lattice-page-note (cmacs-lattice-status)))
      (when-let* ((problem (plist-get cmacs-lattice-page--data :error)))
        (insert (propertize (cmacs-lattice--one-line problem)
                            'face 'error)
                "\n"))
      (funcall cmacs-lattice-page--draw)
      (goto-char (point-min))
      (forward-line (1- line))
      (move-to-column column)
      (dolist (start starts)
        (set-window-start (car start)
                          (save-excursion (goto-char (point-min))
                                          (forward-line (1- (cdr start)))
                                          (point))
                          t)
        (set-window-point (car start) (point))))))

(defun cmacs-lattice-page--later (buffer)
  "Draw BUFFER soon: changes come in bunches."
  (with-current-buffer buffer
    (unless (timerp cmacs-lattice-page--timer)
      (setq cmacs-lattice-page--timer
            (run-at-time 0.05 nil
                         (lambda ()
                           (when (buffer-live-p buffer)
                             (with-current-buffer buffer
                               (setq cmacs-lattice-page--timer nil)
                               (cmacs-lattice-page-redraw)))))))))

;;;; What a page knows

(defun cmacs-lattice-page-get (key)
  "Return what this page stored as KEY."
  (plist-get cmacs-lattice-page--data key))

(defun cmacs-lattice-page-put (buffer key value)
  "Store VALUE as KEY in BUFFER, if it is still there, and draw it."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq cmacs-lattice-page--data
            (plist-put cmacs-lattice-page--data key value))
      (cmacs-lattice-page--later buffer))))

(defun cmacs-lattice-page-ask (key method &rest plist)
  "Ask the daemon METHOD with PLIST and store the answer as KEY.
The account is this page's."
  (let ((buffer (current-buffer)))
    (cmacs-lattice-request
     method (append (list :account cmacs-lattice-page-account) plist)
     (lambda (result error)
       (cmacs-lattice-page-put buffer :error
                               (and error (plist-get error :message)))
       (unless error (cmacs-lattice-page-put buffer key (or result t)))))))

(defun cmacs-lattice-page-do (method text &rest plist)
  "Ask the daemon METHOD with PLIST for this page; say TEXT when done.
What the page follows is asked for again."
  (let ((buffer (current-buffer)))
    (cmacs-lattice-request
     method (append (list :account cmacs-lattice-page-account) plist)
     (lambda (result error)
       (funcall (cmacs-lattice--done text) result error)
       (when (and (null error) (buffer-live-p buffer))
         (with-current-buffer buffer (cmacs-lattice-page--reopen)))))))

(defun cmacs-lattice-page--reopen ()
  "Ask again for what this page follows."
  (when (and cmacs-lattice-page--open (cmacs-lattice-connected-p))
    (funcall cmacs-lattice-page--open))
  (cmacs-lattice-page--later (current-buffer)))

(defun cmacs-lattice-page--on-event (method params)
  "Draw the pages that follow METHOD, with PARAMS, again."
  (dolist (buffer (buffer-list))
    (when (eq (buffer-local-value 'major-mode buffer) 'cmacs-lattice-page-mode)
      (with-current-buffer buffer
        (when-let* ((entry (assoc method cmacs-lattice-page--events))
                    ((or (null (cmacs-lattice--get 'account params))
                         (null cmacs-lattice-page-account)
                         (equal (cmacs-lattice--get 'account params)
                                cmacs-lattice-page-account))))
          (when (functionp (cdr entry)) (funcall (cdr entry) params))
          (cmacs-lattice-page--later buffer))))))

(defun cmacs-lattice-page--changed (what)
  "Draw the pages again when WHAT is the connection or the accounts."
  (dolist (buffer (buffer-list))
    (when (eq (buffer-local-value 'major-mode buffer) 'cmacs-lattice-page-mode)
      (with-current-buffer buffer
        (if (and (eq what 'connection) (cmacs-lattice-connected-p))
            (cmacs-lattice-page--reopen)
          (when (or (eq what 'connection) (assq what cmacs-lattice-page--events))
            (cmacs-lattice-page--later buffer)))))))

(add-hook 'cmacs-lattice-event-functions #'cmacs-lattice-page--on-event)
(add-hook 'cmacs-lattice-changed-functions #'cmacs-lattice-page--changed)

;;;; Commands

(defun cmacs-lattice-page-return ()
  "Do what the line at point is for."
  (interactive)
  (if-let* ((action (get-text-property (point) 'cmacs-lattice-do)))
      (funcall action)
    (if-let* ((url (get-text-property (point) 'shr-url)))
        (browse-url url)
      (user-error "Nothing to do here"))))

(defun cmacs-lattice-page-next (&optional back)
  "Go to the next line that does something, or the one before if BACK."
  (interactive)
  (let ((start (point)) (step (if back -1 1)) (found nil))
    (while (and (not found) (= 0 (forward-line step)) (not (eobp)))
      (setq found (get-text-property (point) 'cmacs-lattice-do)))
    (unless found (goto-char start))))

(defun cmacs-lattice-page-previous ()
  "Go to the line before that does something."
  (interactive)
  (cmacs-lattice-page-next t))

(defun cmacs-lattice-page-next-heading (&optional back)
  "Go to the next heading, or the one before if BACK."
  (interactive)
  (let ((start (point)) (step (if back -1 1)) (found nil))
    (while (and (not found) (= 0 (forward-line step)) (not (eobp)))
      (setq found (get-text-property (point) 'cmacs-lattice-heading)))
    (unless found (goto-char start))))

(defun cmacs-lattice-page-previous-heading ()
  "Go to the heading before."
  (interactive)
  (cmacs-lattice-page-next-heading t))

(defun cmacs-lattice-menu (prompt choices)
  "Ask with PROMPT for one of CHOICES, an alist of label to function.
Entries that are nil are left out."
  (let* ((choices (delq nil choices))
         (choice (completing-read
                  prompt
                  (lambda (string pred action)
                    (if (eq action 'metadata)
                        '(metadata (display-sort-function . identity))
                      (complete-with-action action choices string pred)))
                  nil t)))
    (when-let* ((function (cdr (assoc choice choices))))
      (funcall function))))

(defun cmacs-lattice-read-secret (prompt &optional confirm)
  "Read a secret with PROMPT, twice if CONFIRM; nil when it is empty."
  (let ((secret (read-passwd prompt confirm)))
    (if (string-empty-p secret) nil secret)))

(defvar-keymap cmacs-lattice-page-mode-map
  :doc "Keys of a page of the Matrix client."
  :parent special-mode-map
  "RET" #'cmacs-lattice-page-return
  "<mouse-2>" #'cmacs-lattice-page-return
  "TAB" #'cmacs-lattice-page-next
  "<backtab>" #'cmacs-lattice-page-previous
  "n" #'cmacs-lattice-page-next
  "p" #'cmacs-lattice-page-previous
  "M-n" #'cmacs-lattice-page-next-heading
  "M-p" #'cmacs-lattice-page-previous-heading)

(define-derived-mode cmacs-lattice-page-mode special-mode "Lattice-Page"
  "A page of the Matrix client: RET does what a line is for."
  (when (fboundp 'doom-mark-buffer-as-real-h) (doom-mark-buffer-as-real-h))
  (setq-local truncate-lines t
              revert-buffer-function
              (lambda (&rest _) (cmacs-lattice-page--reopen))))

(declare-function evil-define-key* "evil-core"
                  (state keymap key def &rest bindings))
(declare-function evil-set-initial-state "evil-core" (mode state))

(with-eval-after-load 'evil
  (when (fboundp 'evil-define-key*)
    (evil-set-initial-state 'cmacs-lattice-page-mode 'normal)
    (evil-define-key* '(normal motion) cmacs-lattice-page-mode-map
                      (kbd "RET") #'cmacs-lattice-page-return
                      (kbd "TAB") #'cmacs-lattice-page-next
                      [tab] #'cmacs-lattice-page-next
                      [backtab] #'cmacs-lattice-page-previous
                      (kbd "C-j") #'cmacs-lattice-page-next
                      (kbd "C-k") #'cmacs-lattice-page-previous
                      (kbd "]]") #'cmacs-lattice-page-next-heading
                      (kbd "[[") #'cmacs-lattice-page-previous-heading
                      (kbd "gr") #'revert-buffer
                      (kbd "q") #'quit-window)))

(cl-defun cmacs-lattice-page (name draw &key account events open data show)
  "Show the page NAME, drawn by DRAW, and return its buffer.
ACCOUNT is whose it is, by default the one in use.  EVENTS is a list of
event names, or conses of one and a function that is called with its
parameters first, or of a symbol of `cmacs-lattice-changed-functions'.
OPEN is called in the buffer to ask for what it follows, also after the
connection was lost.  DATA is what it knows from the start.  SHOW is the
function that shows the buffer."
  (cmacs-lattice--ensure)
  (let ((buffer (get-buffer-create (format "*lattice %s*" name))))
    (with-current-buffer buffer
      (cmacs-lattice-page-mode)
      (setq cmacs-lattice-page--draw draw
            cmacs-lattice-page-account (or account (cmacs-lattice-account))
            cmacs-lattice-page--events
            (mapcar (lambda (event) (if (consp event) event (list event)))
                    events)
            cmacs-lattice-page--open open
            cmacs-lattice-page--data data)
      (when (and open (cmacs-lattice-connected-p)) (funcall open))
      (cmacs-lattice-page-redraw)
      (goto-char (point-min)))
    (funcall (or show #'pop-to-buffer-same-window) buffer)
    buffer))

(provide 'cmacs-lattice-page)
;;; cmacs-lattice-page.el ends here
