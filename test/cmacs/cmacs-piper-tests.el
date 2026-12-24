;;; cmacs-piper-tests.el --- ERT for cmacs-piper  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Skips unless a Piper voice file is present locally.

;;; Code:

(require 'ert)
(require 'cl-lib)               ; cl-some, cl-letf
(require 'cmacs)
(when (cmacs-feature-p 'piper)
  (require 'cmacs-piper)
  (require 'cmacs-piper-context-menu))

(ert-deftest cmacs-piper--supported-matches-feature ()
  (skip-unless (fboundp 'cmacs-piper-supported-p))
  (should (eq (cmacs-feature-p 'piper)
              (and (cmacs-piper-supported-p) t))))

(ert-deftest cmacs-piper--synth-roundtrip ()
  "End-to-end: piper TTS -> PCM bytes -> playback handle opens."
  (skip-unless (cmacs-feature-p 'piper))
  (skip-unless (file-exists-p (cmacs-piper-voice-path)))
  ;; End-to-end synth needs a functional piper runtime (onnxruntime shader
  ;; cache, espeak-ng data, a writable HOME).  Skip when it can't initialise
  ;; -- e.g. the test harness pins HOME=/nonexistent -- rather than failing.
  (let ((pcm (condition-case nil
                 (cmacs-piper--synth-sync-1
                  (cmacs-piper-voice-path) "Hello, cmacs.")
               (cmacs-piper-error 'unavailable))))
    (skip-unless (not (eq pcm 'unavailable)))
    (should (stringp pcm))
    (should (> (length pcm) 0))))

(ert-deftest cmacs-piper--context-menu-entry ()
  "Context menu hook produces a menu containing a Speak entry when there's a region."
  (skip-unless (cmacs-feature-p 'piper))
  (with-temp-buffer
    (insert "hello world")
    (set-mark (point-min))
    (goto-char (point-max))
    (activate-mark)
    (let ((menu (make-sparse-keymap)))
      ;; Entries are only built on a graphic display; force it so the
      ;; menu-construction logic runs under batch ERT (no display).
      (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t)))
        (cmacs-piper-context-menu-entry menu nil))
      ;; Check the menu has a binding labelled "Speak …"
      (should (cl-some
               (lambda (binding)
                 (and (consp binding)
                      (consp (cdr binding))
                      (eq (cadr binding) 'menu-item)
                      (stringp (nth 2 binding))
                      (string-match-p "Speak" (nth 2 binding))))
               (cdr menu))))))

(defmacro cmacs-piper-tests--with-program (var script &rest body)
  "Run BODY with VAR bound to a program that runs the shell SCRIPT."
  (declare (indent 2))
  `(let ((,var (make-temp-file "cmacs-piper-" nil nil
                               (concat "#!/bin/sh\ncat >/dev/null\n" ,script))))
     (unwind-protect (progn (set-file-modes ,var #o755) ,@body)
       (delete-file ,var))))

(defun cmacs-piper-tests--async (program)
  "Synthesize with PROGRAM as piper and return the callback's argument."
  (let (result)
    (cmacs-piper--synth-async-1 "/voice.onnx" "hi"
                                (lambda (r) (setq result (list r))) program)
    (with-timeout (10 (error "no answer from the fake piper"))
      (while (not result) (sleep-for 0.02)))
    (car result)))

(ert-deftest cmacs-piper--failure-is-reported ()
  "A piper that exits non-zero is an error, with its reason.
The voice layer looks for ((:error . MSG)); it got a bare pair, and the
half-written audio of a failed run was played."
  (skip-unless (cmacs-feature-p 'piper))
  (cmacs-piper-tests--with-program prog
      "printf abcd\necho 'no such voice' >&2\nexit 3\n"
    (let ((msg (alist-get :error (cmacs-piper-tests--async prog))))
      (should (stringp msg))
      (should (string-match-p "status 3.*no such voice" msg)))
    (let ((err (should-error (cmacs-piper--synth-sync-1 "/voice.onnx" "hi" prog)
                             :type 'cmacs-piper-error)))
      (should (string-match-p "no such voice" (format "%S" err)))))
  ;; Not even started.
  (should (stringp (alist-get :error (cmacs-piper-tests--async
                                      "/nonexistent/piper")))))

(ert-deftest cmacs-piper--success-is-audio ()
  "A piper that succeeds yields its output."
  (skip-unless (cmacs-feature-p 'piper))
  (cmacs-piper-tests--with-program prog "printf abcd\necho chatter >&2\n"
    (should (equal (cmacs-piper--synth-sync-1 "/voice.onnx" "hi" prog) "abcd"))
    (should-not (ignore-errors
                  (alist-get :error (cmacs-piper-tests--async prog))))))

(provide 'cmacs-piper-tests)

;;; cmacs-piper-tests.el ends here
