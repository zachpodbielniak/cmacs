;;; cmacs-podomation-tests.el --- Tests for podomation integration  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)

(ert-deftest cmacs-podomation-start-stop ()
  "Test engine lifecycle."
  (skip-unless (fboundp 'cmacs-podomation-start))
  (cmacs-podomation-start)
  (should (cmacs-podomation-running-p))
  (cmacs-podomation-stop)
  (should-not (cmacs-podomation-running-p)))

(ert-deftest cmacs-podomation-double-start ()
  "Starting twice should signal an error."
  (skip-unless (fboundp 'cmacs-podomation-start))
  (cmacs-podomation-start)
  (unwind-protect
      (should-error (cmacs-podomation-start)
                    :type 'cmacs-podomation-error)
    (cmacs-podomation-stop)))

(ert-deftest cmacs-podomation-load-dsl ()
  "Test DSL parsing."
  (skip-unless (fboundp 'cmacs-podomation-start))
  (cmacs-podomation-start)
  (unwind-protect
      (progn
        (cmacs-podomation-eval-dsl
         "pod test = timer->new(60000); test->on_tick => print->string(\"tick\");")
        (let ((pods (cmacs-podomation-list-pods)))
          (should (assoc "test" pods))))
    (cmacs-podomation-stop)))

(ert-deftest cmacs-podomation-list-modules ()
  "Test module listing includes cmacs built-in."
  (skip-unless (fboundp 'cmacs-podomation-start))
  (cmacs-podomation-start)
  (unwind-protect
      (let ((mods (cmacs-podomation-list-modules)))
        (should (member "cmacs" mods))
        (should (member "timer" mods)))
    (cmacs-podomation-stop)))

(ert-deftest cmacs-podomation-repl ()
  "Test REPL eval."
  (skip-unless (fboundp 'cmacs-podomation-repl-eval))
  (cmacs-podomation-start)
  (unwind-protect
      (let ((result (cmacs-podomation-repl-eval ":modules")))
        (should (consp result))
        (should (eq (car result) 'info)))
    (cmacs-podomation-stop)))

(ert-deftest cmacs-podomation-emit-event ()
  "Test event emission does not error."
  (skip-unless (fboundp 'cmacs-podomation-emit-event))
  (cmacs-podomation-start)
  (unwind-protect
      (should (cmacs-podomation-emit-event
               "on_buffer_save"
               '((buffer_name . "test.txt")
                 (file_name . "/tmp/test.txt"))))
    (cmacs-podomation-stop)))

(ert-deftest cmacs-podomation-stats ()
  "Test stats returns a plist."
  (skip-unless (fboundp 'cmacs-podomation-stats))
  (cmacs-podomation-start)
  (unwind-protect
      (let ((stats (cmacs-podomation-stats)))
        (should (plist-get stats :events-dispatched)))
    (cmacs-podomation-stop)))

(ert-deftest cmacs-podomation-context ()
  "Test setting engine context."
  (skip-unless (fboundp 'cmacs-podomation-set-context))
  (cmacs-podomation-start)
  (unwind-protect
      (should (cmacs-podomation-set-context
               '((user . "zach") (project . "cmacs"))))
    (cmacs-podomation-stop)))

(defvar cmacs-podomation-tests--ran nil
  "Set by the rule `cmacs-podomation-run-pod' fires.")

(ert-deftest cmacs-podomation-run-pod ()
  "A pod's rules run by name, as if its source had fired."
  (skip-unless (fboundp 'cmacs-podomation-run-pod))
  (should-error (cmacs-podomation-run-pod "ptest") :type 'cmacs-podomation-error)
  (cmacs-podomation-start)
  (unwind-protect
      (progn
        (setq cmacs-podomation-tests--ran nil)
        (cmacs-podomation-eval-dsl
         (concat "pod ptest = timer->new(3600000);"
                 " ptest->on_tick => cmacs->eval(\"(setq cmacs-podomation-tests--ran t)\");"))
        (should (equal (cmacs-podomation-pod-events "ptest") '("on_tick")))
        (should (equal (cmacs-podomation-run-pod "ptest") "on_tick"))
        ;; the cmacs module's eval handler may land on the next iteration
        (let ((deadline (+ (float-time) 10)))
          (while (and (not cmacs-podomation-tests--ran) (< (float-time) deadline))
            (accept-process-output nil 0.05)))
        (should cmacs-podomation-tests--ran)
        (should (equal (cmacs-podomation-run-pod "ptest" "on_tick"
                                                 '(("why" . "test")))
                       "on_tick"))
        (should-error (cmacs-podomation-run-pod "no-such-pod")
                      :type 'cmacs-podomation-error)
        (should-error (cmacs-podomation-pod-events "no-such-pod")
                      :type 'cmacs-podomation-error))
    (cmacs-podomation-stop)))

;;; Threads and events

(declare-function cmacs-podomation--install-hooks "cmacs-podomation")
(declare-function cmacs-podomation--remove-hooks "cmacs-podomation")
(declare-function cmacs-podomation-hook "cmacs-podomation")
(declare-function cmacs-podomation-unhook "cmacs-podomation")

(defvar cmacs-podomation-tests--log nil
  "What the rules under test have recorded, the last first.")

(defun cmacs-podomation-tests--wait (predicate)
  "Let events in until PREDICATE holds, for 20 seconds at most."
  (let ((deadline (+ (float-time) 20)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.05)))
  (should (funcall predicate)))

(ert-deftest cmacs-podomation-emit-reaches-declared-pods ()
  "An emitted event runs the rules of every pod of the cmacs module.
It went to the module's template and no pod was ever told."
  (skip-unless (fboundp 'cmacs-podomation-start))
  (setq cmacs-podomation-tests--log nil)
  (cmacs-podomation-start)
  (unwind-protect
      (progn
        (cmacs-podomation-eval-dsl
         (concat
          "pod a = cmacs->new();"
          "pod b = cmacs->new();"
          "a->on_buffer_save => cmacs->eval(\"(push 'a cmacs-podomation-tests--log)\");"
          "b->on_buffer_save => cmacs->eval(\"(push 'b cmacs-podomation-tests--log)\");"))
        (cmacs-podomation-emit-event "on_buffer_save" '((buffer_name . "x")))
        (cmacs-podomation-tests--wait
         (lambda () (= 2 (length cmacs-podomation-tests--log))))
        (should (equal (sort (mapcar #'symbol-name cmacs-podomation-tests--log)
                             #'string<)
                       '("a" "b"))))
    (cmacs-podomation-stop)))

(ert-deftest cmacs-podomation-handler-text-is-verbatim ()
  "What a handler answers is the text, not the text as Lisp prints it.
Quotes and backslashes used to come out escaped."
  (skip-unless (fboundp 'cmacs-podomation-start))
  (let ((text "say \"hi\"\\ \n\ttab \u00e9")
        (file (make-temp-file "cmacs-podomation-"))
        (kill-ring nil)
        (interprogram-cut-function nil)
        (interprogram-paste-function nil))
    (kill-new text)
    (cmacs-podomation-start)
    (unwind-protect
        (progn
          (cmacs-podomation-eval-dsl
           (format (concat "pod t = cmacs->new();"
                           "t->on_buffer_save => cmacs->current_kill()"
                           " | cmacs->write_file(\"%s\", \"{pipe->value}\");")
                   file))
          (cmacs-podomation-emit-event "on_buffer_save" nil)
          (cmacs-podomation-tests--wait
           (lambda () (< 0 (file-attribute-size (file-attributes file)))))
          (should (equal text
                         (with-temp-buffer
                           (let ((coding-system-for-read 'utf-8-unix))
                             (insert-file-contents file))
                           (buffer-string)))))
      (cmacs-podomation-stop)
      (delete-file file))))

(ert-deftest cmacs-podomation-rules-run-lisp-on-the-lisp-stack ()
  "A rule can run Lisp that collects garbage.
The engine calls a handler on a worker thread, or on a stack of its own
making, and Lisp ran right there: the first collection crashed Emacs.  In
a child, since that is what this did."
  (skip-unless (fboundp 'cmacs-podomation-start))
  (with-temp-buffer
    (let ((status
           (call-process
            (expand-file-name invocation-name invocation-directory)
            nil t nil "--batch" "-Q" "--eval"
            (prin1-to-string
             '(progn
                (defvar runs 0)
                (cmacs-podomation-start)
                (cmacs-podomation-eval-dsl
                 (concat
                  "pod g = cmacs->new();"
                  "g->on_buffer_save => cmacs->eval(\"(progn (garbage-collect)"
                  " (setq runs (1+ runs)) (make-list 100000 (current-thread))"
                  " (garbage-collect) (thread-name main-thread))\");"))
                (dotimes (_ 5)
                  (cmacs-podomation-emit-event "on_buffer_save" nil)
                  (cmacs-podomation-run-pod "g"))
                (let ((end (+ (float-time) 30)))
                  (while (and (< runs 10) (< (float-time) end))
                    (accept-process-output nil 0.02)))
                ;; Stopped with work under way.
                (cmacs-podomation-emit-event "on_buffer_save" nil)
                (cmacs-podomation-stop)
                (accept-process-output nil 0.2)
                (garbage-collect)
                (message "runs=%d" runs))))))
      (should (equal status 0))
      (should (string-match-p "^runs=1[01]$" (buffer-string))))))

(defvar cmacs-podomation-tests-hook nil
  "A hook of these tests' own.")

(ert-deftest cmacs-podomation-hooks-come-off-again ()
  "What `cmacs-podomation--install-hooks' adds can be removed.
Each hook got a closure nothing remembered; the removal asked for a
function that did not exist, and every restart added one more."
  (skip-unless (require 'cmacs-podomation nil t))
  (let ((after-save-hook nil) (find-file-hook nil) (kill-buffer-hook nil)
        (post-command-hook nil) (cmacs-podomation-tests-hook nil)
        (fired nil))
    (cl-letf (((symbol-function 'cmacs-podomation-running-p) (lambda () t))
              ((symbol-function 'cmacs-podomation-emit-event)
               (lambda (event data) (push (cons event data) fired))))
      (unwind-protect
          (progn
            (cmacs-podomation--install-hooks)
            (cmacs-podomation--install-hooks)
            (cmacs-podomation-hook "cmacs-podomation-tests-hook")
            (cmacs-podomation-hook "cmacs-podomation-tests-hook")
            (should (= 1 (length after-save-hook)))
            (run-hooks 'cmacs-podomation-tests-hook)
            (should (equal fired
                           '(("on_hook" . ((hook_name
                                            . "cmacs-podomation-tests-hook"))))))
            (should (cmacs-podomation-unhook "cmacs-podomation-tests-hook"))
            (should-not (cmacs-podomation-unhook "cmacs-podomation-tests-hook"))
            (should-not cmacs-podomation-tests-hook))
        (cmacs-podomation--remove-hooks)))
    (should-not after-save-hook)))

(ert-deftest cmacs-podomation-gowl-implements-what-it-advertises ()
  "Every handler the gowl module lists is one it handles.
Eight were not, and a rule that used one did nothing."
  (let ((file (expand-file-name "../../cmacs/podomation/pod-gowl-module.c"
                                (file-name-directory
                                 (or load-file-name buffer-file-name
                                     (locate-library "cmacs-podomation-tests")
                                     default-directory)))))
    (skip-unless (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (re-search-forward "handler_funcs\\[\\] = {")
      (let ((end (save-excursion (search-forward "};") (point)))
            (names nil))
        (while (re-search-forward "\"\\([a-z_]+\\)\"" end t)
          (push (match-string 1) names))
        (should (> (length names) 10))
        (dolist (name names)
          (goto-char (point-min))
          (should (re-search-forward
                   (format "g_strcmp0 (event_name, \"%s\") == 0" name) nil t)))))))

(defun cmacs-podomation-tests--in-child (form)
  "The output of FORM in a new batch Emacs, which must exit 0."
  (with-temp-buffer
    (let ((status (call-process
                   (expand-file-name invocation-name invocation-directory)
                   nil t nil "--batch" "-Q" "-L"
                   (file-name-directory (locate-library "cmacs-podomation"))
                   "--eval" (prin1-to-string form))))
      (ert-info ((buffer-string) :prefix "child: ")
        (should (equal status 0)))
      (buffer-string))))

(ert-deftest cmacs-podomation-every-start-feeds-the-events ()
  "Whoever starts the engine, a declared pod hears of Emacs's events.
Only `cmacs-podomation-start-with-config' put the hooks in place."
  (skip-unless (fboundp 'cmacs-podomation-start))
  (let ((out (cmacs-podomation-tests--in-child
              '(let ((file (make-temp-file "pod")))
                 (set 'pod-seen nil)
                 (cmacs-podomation-start)
                 (cmacs-podomation-eval-dsl
                  (concat "pod e = cmacs->new();"
                          "e->on_buffer_save => "
                          "cmacs->eval(\"(set 'pod-seen t)\");"))
                 (with-current-buffer (find-file-noselect file)
                   (insert "x") (save-buffer))
                 (let ((end (+ (float-time) 20)))
                   (while (and (not (symbol-value 'pod-seen))
                               (< (float-time) end))
                     (accept-process-output nil 0.05)))
                 (delete-file file)
                 (message "seen=%s" (symbol-value 'pod-seen))))))
    (should (string-match-p "^seen=t$" out))))

(ert-deftest cmacs-podomation-module-dirs-are-read ()
  "A module in `cmacs-podomation-module-dirs' is there after the start."
  (skip-unless (fboundp 'cmacs-podomation-start))
  (let* ((process-environment (cons "G_MESSAGES_DEBUG=all"
                                    process-environment))
         (dir (make-temp-file "pod-modules" t))
         (junk (expand-file-name "zz-not-a-module.so" dir)))
    (unwind-protect
        (progn
          (with-temp-file junk (insert "junk"))
          ;; What cannot be loaded is named in the debug log.
          (should (string-match-p
                   "zz-not-a-module"
                   (cmacs-podomation-tests--in-child
                    `(progn (setq cmacs-podomation-module-dirs '(,dir))
                            (cmacs-podomation-start))))))
      (delete-directory dir t))))

(ert-deftest cmacs-podomation-advertised-events-have-an-emitter ()
  "Every event the cmacs module lists is one something fires."
  (require 'cmacs-podomation)
  (let ((lisp (file-name-directory
               (or (locate-library "cmacs-podomation.el") "/")))
        (c (expand-file-name "cmacs/podomation/pod-cmacs-module.c"
                             source-directory))
        (names nil))
    (skip-unless (and lisp (file-readable-p c)))
    (with-temp-buffer
      (insert-file-contents c)
      (re-search-forward "source_events\\[\\] = {")
      (let ((end (save-excursion (search-forward "};") (point))))
        (while (re-search-forward "\"\\(on_[a-z_]+\\)\"" end t)
          (push (match-string 1) names))))
    (should (> (length names) 10))
    (with-temp-buffer
      (dolist (file (directory-files lisp t "\\`cmacs-.*\\.el\\'"))
        (unless (string-suffix-p "-tests.el" file)
          (insert-file-contents file)))
      (dolist (name names)
        (goto-char (point-min))
        (ert-info (name)
          (should (search-forward (format "\"%s\"" name) nil t)))))))

(defvar compilation-finish-functions)
(defvar cmacs-podomation-auto-start)
(defvar cmacs-podomation--installed-hooks)
(defvar cmacs-podomation--idle-timer)
(defvar cmacs-podomation--focused)
(defvar cmacs-podomation--region)
(declare-function cmacs-podomation--maybe-auto-start "cmacs-podomation")

(ert-deftest cmacs-podomation-events-carry-their-data ()
  "Each emitter gives the fields the manual lists."
  (require 'cmacs-podomation)
  (let ((after-load-functions nil) (pre-command-hook nil)
        (post-command-hook nil) (buffer-list-update-hook nil)
        (compilation-finish-functions nil)
        (after-focus-change-function #'ignore)
        (cmacs-podomation--installed-hooks nil)
        (cmacs-podomation--idle-timer nil)
        (cmacs-podomation--focused nil)
        (cmacs-podomation--region nil)
        (kill-buffer-hook nil) (after-save-hook nil) (after-init-hook nil)
        (focus t) (fired nil))
    (cl-letf (((symbol-function 'cmacs-podomation-running-p) (lambda () t))
              ((symbol-function 'frame-focus-state) (lambda (&rest _) focus))
              ((symbol-function 'cmacs-podomation-emit-event)
               (lambda (event data) (push (cons event data) fired))))
      (unwind-protect
          (cl-flet ((got (event) (prog1 (cdr (assoc event fired))
                                   (setq fired nil))))
            (cmacs-podomation--install-hooks)
            (let ((this-command (lambda () (interactive)))
                  (current-prefix-arg '(4)))
              (run-hooks 'pre-command-hook)
              (should (equal (got "on_command")
                             '((command_name . "lambda")
                               (prefix_arg . "(4)")))))
            (run-hook-with-args 'after-load-functions
                                (car (assoc (locate-library "cl-lib")
                                            load-history)))
            (should (assq 'feature (got "on_after_load")))
            (with-temp-buffer
              (rename-buffer "pod-compile" t)
              (dolist (c '(("finished\n" . "0") ("interrupt\n" . "1")
                           ("exited abnormally with code 2\n" . "2")))
                (run-hook-with-args 'compilation-finish-functions
                                    (current-buffer) (car c))
                (should (equal (alist-get 'exit_code
                                          (got "on_compile_finish"))
                               (cdr c)))))
            (let ((new (generate-new-buffer "pod-new")))
              (unwind-protect
                  (should (equal (got "on_buffer_create")
                                 `((buffer_name . ,(buffer-name new)))))
                (kill-buffer new)))
            (should-not (assoc "on_buffer_create" fired))
            (setq fired nil)
            (funcall after-focus-change-function)
            (should (equal (got "on_window_focus") '((focused . "true"))))
            (funcall after-focus-change-function)
            (should-not fired)
            (setq focus nil)
            (funcall after-focus-change-function)
            (should (equal (got "on_window_focus") '((focused . "false"))))
            (with-temp-buffer
              (insert "abcdef")
              (let ((transient-mark-mode t))
                (push-mark 2 t t)
                (setq fired nil)
                (run-hooks 'post-command-hook)
                (should (equal (cdr (assq 'begin
                                          (cdr (assoc "on_region_change"
                                                      fired))))
                               "2"))
                (setq fired nil)
                (run-hooks 'post-command-hook)
                (should-not (assoc "on_region_change" fired))))
            (setq fired nil)
            (timer-event-handler cmacs-podomation--idle-timer)
            (should (assq 'idle_seconds (got "on_idle")))
            ;; At startup the pods are loaded after `after-init-hook'.
            (cl-letf (((symbol-function 'cmacs-podomation-start-with-config)
                       #'ignore)
                      (cmacs-podomation-auto-start t))
              (cmacs-podomation--maybe-auto-start)
              (should (assoc "on_after_init" fired))))
        (cmacs-podomation--remove-hooks))
      (should (eq after-focus-change-function #'ignore))
      (should-not (or pre-command-hook buffer-list-update-hook
                      post-command-hook compilation-finish-functions)))))

;;; cmacs-podomation-tests.el ends here
