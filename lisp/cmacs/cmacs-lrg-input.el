;;; cmacs-lrg-input.el --- Input methods and the clipboard under --lrg -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; This file is part of cmacs, a fork of GNU Emacs.

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The desktop's input method (ibus, fcitx, ... over Wayland's text-input-v3)
;; in an `emacs --lrg' frame, and the clipboard's options.
;;
;; C (cmacs-lrgwindow.c) does the talking.  What only Lisp can know is when
;; the keys typed are text: an input method that is told so may take any of
;; them, and `d' in Evil's normal state is not the letter d.  So after every
;; command `cmacs-lrg-input-method-wanted-p' is asked, and its answer handed
;; to C, which adds what only it knows (a key sequence is half typed, a web
;; page has the keys).
;;
;; Finished text arrives as typed characters.  What is being composed is a
;; `preedit-text' event, shown by `pgtk-preedit-text' in an overlay at point.

;;; Code:

(require 'seq)

(defvar evil-local-mode)
(defvar evil-state)
(defvar god-local-mode)
(defvar meow-insert-mode)
(defvar meow-normal-mode)
(defvar meow-motion-mode)
(defvar read-passwd-mode)
(defvar isearch-mode)

(declare-function cmacs-lrg--set-input-method "cmacs-lrgwindow.c" (on))
(declare-function lrg-get-clipboard "cmacs-lrgwindow.c"
                  (&optional timeout max-bytes))
(declare-function lrg-get-clipboard-data "cmacs-lrgwindow.c"
                  (type &optional timeout max-bytes))
(declare-function lrg-clipboard-types "cmacs-lrgwindow.c" ())
(declare-function lrg-clipboard-owned-p "cmacs-lrgwindow.c" ())
(declare-function pgtk-preedit-text "pgtk-win" (event))
(declare-function pgtk-selection-owner-p "pgtkselect.c"
                  (&optional selection terminal))
(declare-function pgtk-get-selection-internal "pgtkselect.c"
                  (selection-symbol target-type &optional time-stamp terminal))

(defgroup cmacs-lrg-input nil
  "Input methods and the clipboard of the libregnum display backend."
  :group 'cmacs
  :prefix "cmacs-lrg-")

;;;; Input methods

(defcustom cmacs-lrg-input-method t
  "Whether the desktop's input method writes in `emacs --lrg' frames.
It is offered only where typed keys are text; see
`cmacs-lrg-input-method-wanted-p'.  On Wayland; on X11 the window library
speaks to XIM by itself."
  :type 'boolean
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (fboundp 'cmacs-lrg-input-method-update)
           (cmacs-lrg-input-method-update)))
  :group 'cmacs-lrg-input)

(defcustom cmacs-lrg-input-method-evil-states '(insert replace emacs)
  "Evil states in which typed keys are text."
  :type '(repeat symbol)
  :group 'cmacs-lrg-input)

(defcustom cmacs-lrg-input-method-read-only-modes
  '(vterm-mode eat-mode term-mode)
  "Modes whose buffers are read-only and take typed text all the same.
Anywhere else a read-only buffer means that keys are commands."
  :type '(repeat symbol)
  :group 'cmacs-lrg-input)

(defvar cmacs-lrg-input-method-functions nil
  "Abnormal hook of functions that may keep the input method off.
Each is called without arguments, in the selected window's buffer, after
every command: it should be quick.  The input method is offered only if
all of them return non-nil.")

(defun cmacs-lrg-input-method-wanted-p ()
  "Return non-nil if keys typed in the current buffer are text."
  (and cmacs-lrg-input-method
       ;; One of Emacs's own would compose what the desktop's composed.
       (not current-input-method)
       (not inhibit-interaction)
       ;; A transient map (Transient, repeat-mode) takes single keys as
       ;; commands.  Isearch has one too, and takes text.
       (or (bound-and-true-p isearch-mode)
           (not overriding-terminal-local-map))
       (or (bound-and-true-p isearch-mode)
           (and (or (not (bound-and-true-p evil-local-mode))
                    (memq evil-state cmacs-lrg-input-method-evil-states))
                (not (bound-and-true-p god-local-mode))
                (not (bound-and-true-p meow-normal-mode))
                (not (bound-and-true-p meow-motion-mode))
                (if (minibufferp)
                    ;; It could learn or show a password.
                    (not (bound-and-true-p read-passwd-mode))
                  (or (not buffer-read-only)
                      (apply #'derived-mode-p
                             cmacs-lrg-input-method-read-only-modes)))))
       (run-hook-with-args-until-failure 'cmacs-lrg-input-method-functions)
       t))

(defun cmacs-lrg-input-method-update (&rest _)
  "Tell the lrg frame whether an input method is wanted now."
  (when (fboundp 'cmacs-lrg--set-input-method)
    (cmacs-lrg--set-input-method
     (and (eq (framep (selected-frame)) 'lrg)
          ;; An error here would take the function off `post-command-hook'.
          (ignore-errors
            (with-current-buffer (window-buffer)
              (cmacs-lrg-input-method-wanted-p)))))))

(defun cmacs-lrg-input--delete-surrounding (before after)
  "Delete BEFORE bytes before point and AFTER bytes after it, as UTF-8.
The counts are the input method's: a character they end in goes whole, and
they stop at the ends of the accessible text."
  (let ((delete (lambda (bytes step)
                  (let ((from (point)) (to (point)))
                    (while (and (> bytes 0)
                                (/= to (if (< step 0) (field-beginning to t)
                                         (point-max))))
                      (setq bytes
                            (- bytes
                               (string-bytes
                                (string (char-after (if (< step 0) (1- to)
                                                      to)))))
                            to (+ to step)))
                    (delete-region from to)))))
    (barf-if-buffer-read-only)
    (undo-boundary)
    (funcall delete after 1)
    (funcall delete before -1)))

(defun cmacs-lrg-preedit-text (event)
  "Handle EVENT, a `preedit-text' event of a GTK or an lrg frame.
Its argument is what `pgtk-preedit-text' shows, or from an lrg frame also
one of

  (delete BEFORE AFTER)  the input method takes text back
  (commit TEXT)          finished text too long for the keyboard buffer"
  (interactive "e")
  (pcase (nth 1 event)
    (`(delete ,before ,after)
     (condition-case nil
         (cmacs-lrg-input--delete-surrounding before after)
       ;; Read-only text stays as it is.
       ((buffer-read-only text-read-only) nil)))
    (`(commit ,text)
     ;; As if typed, ahead of what was typed after it.
     (setq unread-command-events
           (append (seq-remove (lambda (c) (or (< c ?\s) (<= #x7f c #x9f)))
                               text)
                   unread-command-events)))
    (_ (pgtk-preedit-text event))))

;;;; The clipboard

(defcustom cmacs-lrg-clipboard-timeout 1.0
  "Seconds an `emacs --lrg' frame waits for the clipboard's owner.
The owner is another program, and may be slow or hang; Emacs waits no
longer than this.  \\`C-g' ends the wait."
  :type 'number
  :group 'cmacs-lrg-input)

(defcustom cmacs-lrg-clipboard-max-bytes (* 64 1024 1024)
  "The most an `emacs --lrg' frame reads from the clipboard, in bytes."
  :type 'natnum
  :group 'cmacs-lrg-input)

(defconst cmacs-lrg-input--text-targets
  '(UTF8_STRING STRING TEXT COMPOUND_TEXT text/plain
                text/plain\;charset=utf-8)
  "Selection targets that ask for the clipboard's text.")

(defun cmacs-lrg-input--pgtk-owner ()
  "Return a GTK frame of this Emacs that owns the clipboard, or nil."
  (and (fboundp 'pgtk-selection-owner-p)
       (seq-find (lambda (frame)
                   (and (eq (framep frame) 'pgtk)
                        (ignore-errors
                          (pgtk-selection-owner-p 'CLIPBOARD frame))))
                 (frame-list))))

(defun cmacs-lrg-input-targets ()
  "Return the clipboard's types as selection targets, a vector of symbols."
  (let* ((types (mapcar #'intern (lrg-clipboard-types)))
         (text (seq-some (lambda (type)
                           (memq type cmacs-lrg-input--text-targets))
                         types)))
    (and types
         (vconcat '(TARGETS) types
                  (and text (seq-difference '(UTF8_STRING STRING) types))))))

(defun cmacs-lrg-input-get-selection (target)
  "Return the clipboard's content as TARGET, for `gui-get-selection'.
A GTK frame of this same Emacs that owns the clipboard is asked directly:
through the compositor it could only answer once Emacs has stopped waiting
for it."
  ;; What this window copied last is ours whatever a GTK frame thinks: GTK
  ;; learns only later, or never, that it lost the clipboard.
  (let ((owner (and (not (lrg-clipboard-owned-p))
                    (cmacs-lrg-input--pgtk-owner))))
    (cond
     (owner
      (pgtk-get-selection-internal 'CLIPBOARD target nil owner))
     ((eq target 'TARGETS) (cmacs-lrg-input-targets))
     ((memq target cmacs-lrg-input--text-targets)
      (let ((text (lrg-get-clipboard cmacs-lrg-clipboard-timeout
                                     cmacs-lrg-clipboard-max-bytes)))
        (and text (not (string-empty-p text)) text)))
     ((and target (symbolp target)
           (string-search "/" (symbol-name target)))
      (lrg-get-clipboard-data (symbol-name target)
                              cmacs-lrg-clipboard-timeout
                              cmacs-lrg-clipboard-max-bytes)))))

(defun cmacs-lrg-input-selection-exists-p ()
  "Return non-nil if there is anything on the clipboard.
Nothing is read for it where the types are known, that is on Wayland."
  (or (cmacs-lrg-input--pgtk-owner)
      (lrg-clipboard-types)
      (and (cmacs-lrg-input-get-selection 'UTF8_STRING) t)))

;;;; Setup

(defun cmacs-lrg-input-setup ()
  "Install the hooks of the input method.  Harmless without an lrg frame."
  (define-key special-event-map [preedit-text] #'cmacs-lrg-preedit-text)
  (add-hook 'post-command-hook #'cmacs-lrg-input-method-update)
  (add-hook 'window-selection-change-functions #'cmacs-lrg-input-method-update)
  (add-hook 'minibuffer-setup-hook #'cmacs-lrg-input-method-update 90)
  (add-hook 'read-passwd-mode-hook #'cmacs-lrg-input-method-update)
  (add-hook 'isearch-mode-hook #'cmacs-lrg-input-method-update)
  (cmacs-lrg-input-method-update))

(provide 'cmacs-lrg-input)

;;; cmacs-lrg-input.el ends here
