;;; cmacs-podomation.el --- Podomation automation engine integration  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Elisp convenience layer for the podomation automation engine.
;; Provides configuration via customize, an Emacs hook bridge that
;; fires podomation events, a comint-based REPL, and GI fallback
;; for advanced access.

;;; Code:

(require 'comint)

;;;; Configuration

(defgroup cmacs-podomation nil
  "Podomation automation engine."
  :group 'cmacs
  :prefix "cmacs-podomation-")

(defcustom cmacs-podomation-auto-start nil
  "Start the podomation engine automatically during init."
  :type 'boolean
  :group 'cmacs-podomation)

(defcustom cmacs-podomation-pod-files nil
  "List of .pod files to load when the engine starts."
  :type '(repeat file)
  :group 'cmacs-podomation)

(defcustom cmacs-podomation-module-dirs nil
  "Additional directories to scan for podomation module .so files.
Read when the engine starts."
  :type '(repeat directory)
  :group 'cmacs-podomation)

(defcustom cmacs-podomation-idle-delay 30
  "Seconds without input after which pods get an on_idle event.
It comes once each time Emacs becomes idle for that long.  Read when the
engine starts."
  :type 'number
  :group 'cmacs-podomation)

;;;; Hook bridge

(defvar cmacs-podomation--hook-alist
  '((after-save-hook      . "on_buffer_save")
    (kill-buffer-hook      . "on_buffer_kill")
    (after-init-hook       . "on_after_init")
    (after-load-functions  . "on_after_load")
    (pre-command-hook      . "on_command")
    (post-command-hook     . "on_post_command")
    (compilation-finish-functions . "on_compile_finish"))
  "Mapping from Emacs hooks to podomation event names.")

(defun cmacs-podomation--command-name ()
  "The name of the current command; a key can also run a lambda."
  (cond ((null this-command) "self-insert-command")
        ((symbolp this-command) (symbol-name this-command))
        (t "lambda")))

(defun cmacs-podomation--compile-exit-code (message)
  "The exit status in MESSAGE, what `compilation-finish-functions' get.
\"1\" for an ending that has none: interrupted, killed."
  (cond ((not (stringp message)) "1")
        ((string-prefix-p "finished" message) "0")
        ((string-match "code \\([0-9]+\\)" message)
         (match-string 1 message))
        (t "1")))

(defun cmacs-podomation--gather-event-data (event-name &rest args)
  "Gather context data for EVENT-NAME as an alist.
ARGS are what its hook was run with."
  (pcase event-name
    ("on_buffer_save"
     `((buffer_name . ,(buffer-name))
       (file_name   . ,(or (buffer-file-name) ""))
       (major_mode  . ,(symbol-name major-mode))))
    ("on_buffer_kill"
     `((buffer_name . ,(buffer-name))))
    ("on_after_init" nil)
    ("on_after_load"
     (let ((file (car args)))
       `((file_name . ,(or file ""))
         (feature . ,(format "%s" (or (cdr (assq 'provide
                                                 (assoc file load-history)))
                                      ""))))))
    ("on_command"
     `((command_name . ,(cmacs-podomation--command-name))
       (prefix_arg . ,(if current-prefix-arg
                          (format "%s" current-prefix-arg)
                        ""))))
    ("on_post_command"
     `((command_name . ,(cmacs-podomation--command-name))))
    ("on_compile_finish"
     `((buffer_name . ,(buffer-name (car args)))
       (exit_code . ,(cmacs-podomation--compile-exit-code (cadr args)))))
    (_ nil)))

(defvar cmacs-podomation--installed-hooks nil
  "What this file put on hooks: a list of (HOOK EVENT FUNCTION).
`remove-hook' needs the function that was added, and each is a closure
made for its hook.")

(defun cmacs-podomation--running-p ()
  "Non-nil while the engine runs."
  (and (fboundp 'cmacs-podomation-running-p)
       (cmacs-podomation-running-p)))

(defun cmacs-podomation--hook-add (hook event data-function)
  "Fire podomation EVENT from HOOK, while the engine runs.
DATA-FUNCTION is called with the hook's arguments for the event's data.
Doing this twice still fires it once."
  (cmacs-podomation--hook-remove hook event)
  (let ((wrapper (lambda (&rest args)
                   (when (cmacs-podomation--running-p)
                     (cmacs-podomation-emit-event
                      event (apply data-function args))))))
    (push (list hook event wrapper) cmacs-podomation--installed-hooks)
    (add-hook hook wrapper)))

(defun cmacs-podomation--hook-remove (hook event)
  "Stop HOOK from firing podomation EVENT.  Return non-nil if it did."
  (when-let* ((cell (seq-find (lambda (c)
                                (and (eq hook (car c)) (equal event (cadr c))))
                              cmacs-podomation--installed-hooks)))
    (remove-hook hook (nth 2 cell))
    (setq cmacs-podomation--installed-hooks
          (delq cell cmacs-podomation--installed-hooks))
    t))

;; Events no Emacs hook stands for by itself.

(defvar cmacs-podomation--idle-timer nil
  "The timer behind on_idle.")

(defun cmacs-podomation--idle ()
  "Fire on_idle."
  (when (cmacs-podomation--running-p)
    (cmacs-podomation-emit-event
     "on_idle"
     `((idle_seconds
        . ,(format "%d" (float-time (or (current-idle-time) 0))))))))

(defvar cmacs-podomation--focused nil
  "Whether a frame of this Emacs had the focus: \"true\" or \"false\".")

(defun cmacs-podomation--focus ()
  "Fire on_window_focus when Emacs has got or lost the keyboard focus."
  (let ((now (if (seq-some (lambda (frame) (eq t (frame-focus-state frame)))
                           (frame-list))
                 "true" "false")))
    (unless (equal now cmacs-podomation--focused)
      (setq cmacs-podomation--focused now)
      (when (cmacs-podomation--running-p)
        (cmacs-podomation-emit-event "on_window_focus"
                                     `((focused . ,now)))))))

(defvar cmacs-podomation--known-buffers
  (make-hash-table :test 'eq :weakness 'key)
  "Buffers on_buffer_create is not for (any more).")

(defun cmacs-podomation--buffer-list-update ()
  "Fire on_buffer_create for a new buffer.
This runs whenever the buffer list changes.  A new buffer goes to its
end, so that is the only place to look.  Emacs's own buffers, with a
name that starts with a space, are not counted."
  (let ((buffer (car (last (buffer-list)))))
    (unless (or (null buffer)
                (gethash buffer cmacs-podomation--known-buffers))
      (puthash buffer t cmacs-podomation--known-buffers)
      (when (and (not (string-prefix-p " " (buffer-name buffer)))
                 (cmacs-podomation--running-p))
        (cmacs-podomation-emit-event
         "on_buffer_create" `((buffer_name . ,(buffer-name buffer))))))))

(defvar cmacs-podomation--region nil
  "The last region on_region_change was fired for: (BUFFER BEGIN END).")

(defun cmacs-podomation--region-change ()
  "Fire on_region_change when the active region is another than before."
  (let ((region (and (region-active-p)
                     (list (current-buffer) (region-beginning)
                           (region-end)))))
    (unless (equal region cmacs-podomation--region)
      (setq cmacs-podomation--region region)
      (when (and region (cmacs-podomation--running-p))
        (cmacs-podomation-emit-event
         "on_region_change"
         `((buffer_name . ,(buffer-name))
           (begin . ,(number-to-string (nth 1 region)))
           (end . ,(number-to-string (nth 2 region)))))))))

(defun cmacs-podomation--install-hooks ()
  "Wire Emacs hooks to fire podomation events.
`cmacs-podomation-start' calls this.  Doing it twice is harmless."
  (pcase-dolist (`(,hook . ,event) cmacs-podomation--hook-alist)
    (cmacs-podomation--hook-add
     hook event (lambda (&rest args)
                  (apply #'cmacs-podomation--gather-event-data event args))))
  (add-hook 'post-command-hook #'cmacs-podomation--region-change)
  (dolist (buffer (buffer-list))
    (puthash buffer t cmacs-podomation--known-buffers))
  (add-hook 'buffer-list-update-hook #'cmacs-podomation--buffer-list-update)
  (add-function :after after-focus-change-function
                #'cmacs-podomation--focus)
  (when (timerp cmacs-podomation--idle-timer)
    (cancel-timer cmacs-podomation--idle-timer))
  (setq cmacs-podomation--idle-timer
        (run-with-idle-timer cmacs-podomation-idle-delay t
                             #'cmacs-podomation--idle)))

(defun cmacs-podomation--remove-hooks ()
  "Remove every function this file has put on a hook."
  (remove-hook 'post-command-hook #'cmacs-podomation--region-change)
  (remove-hook 'buffer-list-update-hook #'cmacs-podomation--buffer-list-update)
  (remove-function after-focus-change-function #'cmacs-podomation--focus)
  (when (timerp cmacs-podomation--idle-timer)
    (cancel-timer cmacs-podomation--idle-timer)
    (setq cmacs-podomation--idle-timer nil))
  (dolist (cell (copy-sequence cmacs-podomation--installed-hooks))
    (cmacs-podomation--hook-remove (car cell) (cadr cell))))

;;;; Dynamic hook wrapper

(defun cmacs-podomation-hook (hook-name)
  "Register Emacs HOOK-NAME as a podomation event source.
HOOK-NAME is a string naming any Emacs hook.
When the hook fires, emits an on_hook event with hook_name data.
`cmacs-podomation-unhook' takes it back."
  (cmacs-podomation--hook-add
   (intern hook-name) "on_hook"
   (lambda (&rest _) `((hook_name . ,hook-name)))))

(defun cmacs-podomation-unhook (hook-name)
  "Stop HOOK-NAME, a string, from being a podomation event source.
Undoes `cmacs-podomation-hook'.  Return non-nil if it was one."
  (cmacs-podomation--hook-remove (intern hook-name) "on_hook"))

;;;; GI fallback

(defun cmacs-podomation--gi-available-p ()
  "Return non-nil if GI bridge is loaded and Podomation typelib available."
  (and (fboundp 'gi-require)
       (condition-case nil
           (progn (gi-require "Podomation" "1.0") t)
         (error nil))))

;;;; Comint REPL

(defvar cmacs-podomation-repl-buffer-name "*podomation*"
  "Name of the podomation REPL buffer.")

(defun cmacs-podomation--repl-input-sender (_proc input)
  "Send INPUT to the podomation REPL engine."
  (let* ((result (cmacs-podomation-repl-eval input))
         (kind (car result))
         (text (cdr result))
         (buf (current-buffer)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (goto-char (point-max))
        (when text
          (insert text "\n"))
        (unless (eq kind 'continue)
          (insert (cmacs-podomation-repl-prompt)))
        (set-marker (process-mark
                     (get-buffer-process (current-buffer)))
                    (point))))))

(defun cmacs-podomation--repl-completion ()
  "Completion function for the podomation REPL."
  (let* ((line (buffer-substring
                (save-excursion (comint-bol) (point))
                (point)))
         (completions (cmacs-podomation-repl-complete line)))
    (when completions
      (list (save-excursion (comint-bol) (point))
            (point)
            completions))))

(define-derived-mode cmacs-podomation-repl-mode comint-mode "Pod-REPL"
  "Major mode for the podomation REPL."
  (setq-local comint-prompt-regexp
              "^\\(podomation> \\|       \\.\\.\\.> \\)")
  (setq-local comint-input-sender
              #'cmacs-podomation--repl-input-sender)
  (setq-local comint-process-echoes nil)
  (add-hook 'completion-at-point-functions
            #'cmacs-podomation--repl-completion nil t))

;;;###autoload
(defun podomation-repl ()
  "Open the podomation REPL in a comint buffer."
  (interactive)
  (unless (and (fboundp 'cmacs-podomation-running-p)
               (cmacs-podomation-running-p))
    (cmacs-podomation-start))
  (let ((buf (get-buffer-create cmacs-podomation-repl-buffer-name)))
    (unless (comint-check-proc buf)
      (with-current-buffer buf
        (let ((fake-proc (start-process "podomation-repl" buf "cat")))
          (set-process-query-on-exit-flag fake-proc nil)
          (cmacs-podomation-repl-mode)
          (goto-char (point-max))
          (let ((inhibit-read-only t))
            (insert (cmacs-podomation-repl-prompt)))
          (set-marker (process-mark fake-proc) (point)))))
    (pop-to-buffer buf)))

;;;; Convenience functions

;;;###autoload
(defun cmacs-podomation-load (file)
  "Load a .pod FILE into the running engine."
  (interactive "fPod file: ")
  (unless (and (fboundp 'cmacs-podomation-running-p)
               (cmacs-podomation-running-p))
    (cmacs-podomation-start))
  (cmacs-podomation-load-file (expand-file-name file)))

(defun cmacs-podomation-start-with-config ()
  "Start the engine and load all configured .pod files."
  (interactive)
  (cmacs-podomation-start)
  (dolist (f cmacs-podomation-pod-files)
    (cmacs-podomation-load-file (expand-file-name f))))

;;;; Auto-start

(defun cmacs-podomation--maybe-auto-start ()
  "Start podomation if `cmacs-podomation-auto-start' is non-nil."
  (when cmacs-podomation-auto-start
    (cmacs-podomation-start-with-config)
    ;; This runs from `emacs-startup-hook', after `after-init-hook', so
    ;; the pods just loaded could not hear of it.
    (cmacs-podomation-emit-event "on_after_init" nil)))

(add-hook 'emacs-startup-hook #'cmacs-podomation--maybe-auto-start)

(provide 'cmacs-podomation)
;;; cmacs-podomation.el ends here
