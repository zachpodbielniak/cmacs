;;; cmacs-glib-dispatch-tests.el --- Lisp entered from GLib callbacks -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; What happens when Lisp runs because GLib dispatched something: a
;; timer, a D-Bus call.  Most of these broke the event loop of the Emacs
;; they ran in, so each runs in a child cmacs with directories of its
;; own.  The RPC ones talk to the child's real D-Bus service over a
;; private bus that can activate nothing.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)

(defconst cmacs-glib-dispatch-tests--rpc-forms
  '((defun rpc (interface method &rest args)
      "Call METHOD over D-Bus with gdbus; return (STATUS . OUTPUT)."
      (with-temp-buffer
        (let ((p (make-process
                  :name "gdbus" :buffer (current-buffer) :sentinel #'ignore
                  :command `("gdbus" "call" "--session" "--timeout" "20"
                             "--dest" ,(cmacs-dbus-name)
                             "--object-path" "/org/cmacs/Editor"
                             "--method" ,(concat interface "." method)
                             ,@args)))
              (end (+ (float-time) 30)))
          (while (and (process-live-p p) (< (float-time) end))
            (accept-process-output nil 0.05))
          (accept-process-output p 0.05)
          (cons (process-exit-status p) (buffer-string)))))
    (defun rpc-eval (form)
      (rpc "org.cmacs.Editor1" "Eval" (prin1-to-string form)))
    (defun check (ok format &rest args)
      (unless ok (error "%s" (apply #'format format args))))
    (cmacs-dbus-start))
  "Prelude of the children that make RPC calls to themselves.")

(defun cmacs-glib-dispatch-tests--run (forms &optional bus env)
  "Evaluate FORMS in a child cmacs; return (STATUS . OUTPUT).
With BUS, on a private session bus.  ENV entries win."
  (let* ((parent (getenv "XDG_RUNTIME_DIR"))
         (dir (make-temp-file
               (expand-file-name "cmacs-gdt-"
                                 (if (and parent (file-directory-p parent))
                                     parent
                                   temporary-file-directory))
               t))
         (conf (expand-file-name "bus.conf" dir))
         (default-directory (file-name-as-directory dir))
         (process-environment
          (append env
                  (list "WAYLAND_DISPLAY" "WAYLAND_SOCKET" "DISPLAY"
                        "GOWL_DISABLE_SYSTEMD=1"
                        (concat "HOME=" dir)
                        (concat "XDG_RUNTIME_DIR=" dir)
                        (concat "XDG_CONFIG_HOME=" dir)
                        (concat "XDG_CACHE_HOME=" dir)
                        (concat "XDG_DATA_HOME=" dir)
                        (concat "XDG_STATE_HOME=" dir "/state")
                        "WLR_BACKENDS=headless" "WLR_HEADLESS_OUTPUTS=1"
                        "WLR_RENDERER=pixman" "G_DEBUG=fatal-criticals")
                  process-environment)))
    (unwind-protect
        (progn
          (with-temp-file conf
            (insert "<busconfig><type>session</type><listen>unix:dir=" dir
                    "</listen><policy context=\"default\">"
                    "<allow send_destination=\"*\"/><allow own=\"*\"/>"
                    "<allow receive_sender=\"*\"/></policy></busconfig>"))
          (with-temp-buffer
            (let ((status
                   (apply #'call-process "timeout" nil t nil
                          `("100"
                            ,@(and bus
                                   (list "dbus-run-session"
                                         (concat "--config-file=" conf) "--"))
                            ,(expand-file-name invocation-name
                                               invocation-directory)
                            "--batch" "-Q" "--eval"
                            "(setq backtrace-on-error-noninteractive nil)"
                            "--eval"
                            ,(let ((print-escape-nonascii t)
                                   (print-escape-multibyte t))
                               (prin1-to-string
                                `(progn
                                   ,@(and bus
                                          cmacs-glib-dispatch-tests--rpc-forms)
                                   ,@forms
                                   (princ "child: ok\n"))))))))
              (cons status (buffer-string)))))
      (delete-directory dir t))))

(defun cmacs-glib-dispatch-tests--check (forms &optional bus env)
  "Fail unless FORMS run to their end in a child.  BUS and ENV as above."
  (unless (and (fboundp 'cmacs-glib-idle-add)
               (executable-find "timeout")
               (or (not bus)
                   (and (fboundp 'cmacs-dbus-start)
                        (executable-find "gdbus")
                        (executable-find "dbus-run-session"))))
    (ert-skip "No GLib loop, or no private bus to be had"))
  (let ((result (cmacs-glib-dispatch-tests--run forms bus env)))
    (ert-info ((cdr result) :prefix "child output: ")
      (should (eql (car result) 0))
      (should (string-search "child: ok" (cdr result))))
    (cdr result)))

;;; Non-local exits out of a callback

(ert-deftest cmacs-glib-dispatch-test-throw-is-contained ()
  "A callback's `throw' does not leave GLib's dispatch.
It used to: the longjmp skipped the end of `cmacs_glib_dispatch', whose
\"dispatching\" flag then stayed set, and no GLib source ran again."
  (let ((out (cmacs-glib-dispatch-tests--check
              '((let* ((ticks 0)
                       (value (catch 'glue
                                (cmacs-glib-idle-add
                                 (lambda () (throw 'glue 'thrown)))
                                (sleep-for 0.3)
                                'finished)))
                  (unless (eq value 'finished)
                    (error "The callback's throw reached our catch: %S" value))
                  (cmacs-glib-timeout-add
                   5 (lambda () (setq ticks (1+ ticks)) t))
                  (sleep-for 0.3)
                  (when (zerop ticks)
                    (error "No GLib source runs after the throw")))
                (princ (with-current-buffer (messages-buffer)
                         (buffer-string)))))))
    (should (string-match-p "to glue out of a GLib callback dropped" out))))

(ert-deftest cmacs-glib-dispatch-test-signal-handler-throw-is-contained ()
  "The same for a GObject signal handler and `cmacs-glib-iteration'."
  (skip-unless (fboundp 'gobject-connect))
  (cmacs-glib-dispatch-tests--check
   '((gi-require "Gio" "2.0")
     (let ((obj (gobject-new "GSocketClient")) (ran nil))
       (gobject-connect obj "notify::timeout"
                        (lambda (&rest _) (setq ran t) (throw 'glue 'thrown)))
       (unless (eq (catch 'glue (gobject-set obj "timeout" 7) 'finished)
                   'finished)
         (error "A signal handler's throw crossed g_object_set_property"))
       (unless ran (error "The handler did not run")))
     (cmacs-glib-idle-add (lambda () (throw 'glue 'thrown)))
     (unless (eq (catch 'glue
                   (while (cmacs-glib-iteration)) 'finished)
                 'finished)
       (error "A throw crossed g_main_context_iteration")))))

(ert-deftest cmacs-glib-dispatch-test-throw-on-input-goes-through ()
  "The throw that ends a `while-no-input' below the callback is kept.
Typing throws to `throw-on-input' from whatever Lisp is running; when
that is a callback, the wait must still end, after GLib returns."
  (cmacs-glib-dispatch-tests--check
   '((let* ((start (float-time))
            (value (while-no-input
                     (cmacs-glib-idle-add
                      (lambda () (throw throw-on-input t)))
                     (dotimes (_ 50) (sleep-for 0.1))
                     'finished)))
       (unless (eq value t)
         (error "`while-no-input' was not interrupted: %S" value))
       (unless (< (- (float-time) start) 3)
         (error "`while-no-input' was interrupted late")))
     (let ((ran nil))
       (cmacs-glib-idle-add (lambda () (setq ran t) nil))
       (sleep-for 0.2)
       (unless ran (error "No GLib source runs after it"))))))

;;; Threads

(ert-deftest cmacs-glib-dispatch-test-main-thread-only ()
  "GLib callbacks run on the main thread, whoever is waiting.
A Lisp thread in `sleep-for' used to dispatch the context, and to
release the acquire the main thread held."
  (skip-unless (fboundp 'make-thread))
  (cmacs-glib-dispatch-tests--check
   '((let* ((seen nil)
            (stop nil)
            (refused nil)
            (workers
             (mapcar (lambda (_)
                       (make-thread
                        (lambda () (while (not stop) (sleep-for 0.003)))))
                     '(1 2 3))))
       (cmacs-glib-timeout-add 2 (lambda () (push (current-thread) seen) t))
       (dotimes (_ 100) (sleep-for 0.01))
       (thread-join
        (make-thread (lambda ()
                       (condition-case nil (cmacs-glib-iteration)
                         (error (setq refused t))))))
       (setq stop t)
       (mapc #'thread-join workers)
       (unless seen (error "The timer never ran"))
       (dolist (thread seen)
         (unless (eq thread main-thread)
           (error "A callback ran on %S" thread)))
       (unless refused
         (error "`cmacs-glib-iteration' ran on a Lisp thread"))))))

;;; RPC

(ert-deftest cmacs-glib-dispatch-test-rpc-results ()
  "Printing the result, a throw and a (error . X) value over D-Bus."
  (cmacs-glib-dispatch-tests--check
   '((let ((r (rpc-eval '(let (x) (dotimes (_ 5000 x) (setq x (list x)))))))
       (check (/= (car r) 0) "A result too deep to print: %S" r))
     (let ((r (catch 'glue (rpc-eval '(throw 'glue 'thrown)))))
       (check (consp r) "An RPC form threw into our catch: %S" r)
       (check (and (/= (car r) 0) (string-search "glue" (cdr r)))
              "A throw in the form: %S" r))
     (let ((r (rpc-eval '(signal 'quit nil))))
       (check (/= (car r) 0) "A quit in the form: %S" r))
     (let ((r (rpc-eval ''(error . "a value"))))
       (check (and (= (car r) 0) (string-search "error" (cdr r)))
              "A value that looks like an error: %S" r))
     (let ((r (rpc-eval '(+ 40 2))))
       (check (and (= (car r) 0) (string-search "42" (cdr r)))
              "The service does not answer afterwards: %S" r)))
   'bus))

(ert-deftest cmacs-glib-dispatch-test-rpc-find-file-and-message ()
  "`FindFile' cannot prompt and `Message' takes text, not a format."
  (let ((out (cmacs-glib-dispatch-tests--check
              '((defvar seen 'unset)
                (add-hook 'find-file-hook
                          (lambda () (setq seen inhibit-interaction)))
                (rpc "org.cmacs.Editor1" "FindFile"
                     (expand-file-name "bus.conf"))
                (check (eq seen t) "`inhibit-interaction' in find-file: %S"
                       seen)
                (rpc "org.cmacs.Editor1" "Message" "glue 100%s %d %q"))
              'bus)))
    (should (string-search "glue 100%s %d %q" out))))

(ert-deftest cmacs-glib-dispatch-test-rpc-cannot-rebind-its-way-to-unlock ()
  "`gowl-unlock' over D-Bus is refused whatever the form binds.
Neither a timer nor a thread the form leaves behind gets further.  With
no compositor, being let through is the other error, \"not running\"."
  (skip-unless (fboundp 'gowl-unlock))
  (cmacs-glib-dispatch-tests--check
   '((defvar late nil)
     (defun try ()
       (let ((inhibit-interaction nil))
         (condition-case err (gowl-unlock)
           (error (error-message-string err)))))
     (check (not (string-search "refused" (try)))
            "The user's own call is refused: %S" (try))
     (let ((r (rpc-eval '(let ((inhibit-interaction nil)) (gowl-unlock)))))
       (check (string-search "refused over RPC" (cdr r)) "Direct: %S" r))
     (rpc-eval '(progn (run-at-time 0 nil (lambda () (setq late (try)))) 1))
     (sleep-for 0.3)
     (check (and late (string-search "refused" late)) "Timer: %S" late)
     (setq late nil)
     ;; In a buffer that lives on: the reader's temporary one is killed,
     ;; and its threads with it.
     (rpc-eval '(with-current-buffer "*scratch*"
                  (make-thread (lambda () (sleep-for 0.1)
                                 (setq late (try))))
                  1))
     (dotimes (_ 10) (sleep-for 0.05))
     (check (and late (string-search "refused" late)) "Thread: %S %S" late (thread-last-error))
     ;; The count goes back down: the user's call still gets through.
     (check (not (string-search "refused" (try)))
            "The user's own call is refused afterwards: %S" (try)))
   'bus))

(ert-deftest cmacs-glib-dispatch-test-rpc-gowl-monitor-and-reload ()
  "RPC tags, mfact and nmaster act on the selected output and re-tile.
They took the head of the monitor list and only stored the value.  A
config file that does not load is an error, not \"t\"."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (getenv "XDG_RUNTIME_DIR"))
  (cmacs-glib-dispatch-tests--check
   '((defvar arranged nil)
     (defun comp (method &rest args)
       (let ((r (apply #'rpc "org.cmacs.Editor1.Compositor" method args)))
         (check (= (car r) 0) "%s: %S" method r)))
     (gowl-start)
     (let* ((monitors (gowl-list-monitors))
            (first (nth 0 monitors))
            (second (nth 1 monitors))
            (tags (lambda (m) (cdr (assq 'active (gowl-tag-info m))))))
       (check second "Two outputs wanted: %S" monitors)
       (gowl-register-layout "glue" "G"
                             (lambda (m _area _clients) (push m arranged) nil))
       (gowl-set-layout "glue" second)
       (gowl-view-tags 1 first)
       ;; Selects it: no window is focused.
       (gowl-view-tags 1 second)
       (let ((mfact (gowl-get-mfact first)) (n (gowl-get-nmaster first)))
         (setq arranged nil)
         (comp "SetMfact" "0.31")
         (check (< (abs (- (gowl-get-mfact second) 0.31)) 0.001) "mfact")
         (check arranged "SetMfact did not re-tile")
         (setq arranged nil)
         (comp "SetNmaster" "3")
         (check (= (gowl-get-nmaster second) 3) "nmaster")
         (check arranged "SetNmaster did not re-tile")
         (setq arranged nil)
         (comp "ViewTags" "2")
         (check (= (funcall tags second) 2) "tags %S" (funcall tags second))
         (check (= (funcall tags first) 1) "the other output's tags changed")
         (check (= (gowl-get-mfact first) mfact) "the other output's mfact")
         (check (= (gowl-get-nmaster first) n) "the other output's nmaster")))
     (make-directory "gowl" t)
     (write-region "border-width: [1, 2\nkeybinds: {{{\n" nil
                   "gowl/config.yaml")
     (let ((r (rpc "org.cmacs.Editor1.Compositor" "ReloadConfig")))
       (check (/= (car r) 0) "A broken config file reloaded: %S" r))
     (write-region "border-width: 3\n" nil "gowl/config.yaml")
     (comp "ReloadConfig")
     (gowl-stop))
   'bus '("WLR_HEADLESS_OUTPUTS=2")))

(ert-deftest cmacs-glib-dispatch-no-signals-under-blocked-input ()
  "`probably_quit' leaves pending signals alone while input is blocked.
GTK blocks input around the D-Bus callbacks it dispatches.  Without the
check every `maybe_quit' of the Lisp they run made four system calls,
and loading a package from one took ten times as long.  Upstream has no
such check, so a merge can lose it, and nothing else would notice."
  (let ((file (expand-file-name "src/eval.c" source-directory)))
    (skip-unless (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (should (re-search-forward "^probably_quit (void)\n{" nil t))
      (narrow-to-region (point) (progn (re-search-forward "^}") (point)))
      (goto-char (point-min))
      (should (re-search-forward
               "if (pending_signals && !input_blocked_p ())\\s-+process_pending_signals ();"
               nil t)))))

(provide 'cmacs-glib-dispatch-tests)
;;; cmacs-glib-dispatch-tests.el ends here
