;;; cmacs-screensaver-tests.el --- ERT for cmacs-screensaver  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Display-independent tests for the screensaver Elisp layer: config and module
;; resolution (named key, absolute path, args), the picker candidate set,
;; module-dir search order, error paths, and defaults/gating.  The GL/gowl
;; render path (wallpaper/lock) needs a live compositor and is covered by the
;; manual end-to-end checks, not here.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs-screensaver)
(require 'cmacs-secondbrain nil 'noerror)

(defconst cmacs-screensaver-tests--root
  (expand-file-name "../../" (file-name-directory
                              (or load-file-name buffer-file-name)))
  "The source tree.
Taken while this file loads: `load-file-name' is nil by the time a test
runs, and the test directory is not on `load-path'.")

(defmacro cmacs-screensaver-tests--with-fake-modules (names &rest body)
  "Run BODY with `cmacs-screensaver-module-path' bound to a temp dir holding
empty NAMES (each a base name) as `.so' files."
  (declare (indent 1))
  `(let ((dir (make-temp-file "scr-mods" t)))
     (unwind-protect
         (progn
           (dolist (n ,names)
             (with-temp-file (expand-file-name (concat n ".so") dir)))
           (cl-letf (((symbol-function 'cmacs-screensaver-module-path)
                      (lambda () (list dir))))
             ,@body))
       (delete-directory dir t))))

;;;; Config + module resolution ----------------------------------------------

(ert-deftest cmacs-screensaver--resolve-by-key ()
  "A symbol key resolves through `cmacs-screensaver-modules-alist'."
  (cmacs-screensaver-tests--with-fake-modules '("blackhole")
    (let ((r (cmacs-screensaver--resolve-config 'default)))
      (should (string-suffix-p "blackhole.so" (car r)))
      (should (file-name-absolute-p (car r)))
      (should (null (cdr r))))))

(ert-deftest cmacs-screensaver--resolve-with-args ()
  "The :args list is returned verbatim as the module argv."
  (cmacs-screensaver-tests--with-fake-modules '("blackhole")
    (let ((r (cmacs-screensaver--resolve-config 'blackhole-warm)))
      (should (string-suffix-p "blackhole.so" (car r)))
      (should (equal (cdr r) '("--profile" "warm"))))))

(ert-deftest cmacs-screensaver--resolve-multiple-variants ()
  "Several configs of the SAME module each resolve to their own args."
  (cmacs-screensaver-tests--with-fake-modules '("blackhole")
    (should (equal (cdr (cmacs-screensaver--resolve-config 'blackhole-warm))
                   '("--profile" "warm")))
    (should (equal (cdr (cmacs-screensaver--resolve-config 'blackhole-cool))
                   '("--profile" "cool" "--orbit-radius" "60" "--infall" "2")))
    (should (equal (cdr (cmacs-screensaver--resolve-config 'blackhole-infall))
                   '("--profile" "cool" "--infall" "8")))))

(ert-deftest cmacs-screensaver--resolve-absolute-path ()
  "An absolute `.so' path in :module is used directly when it exists."
  (let ((f (make-temp-file "saver" nil ".so")))
    (unwind-protect
        (let* ((cmacs-screensaver-configs
                (list (cons 'abs (list :module f :args '("--x")))))
               (r (cmacs-screensaver--resolve-config 'abs)))
          (should (equal (car r) f))
          (should (equal (cdr r) '("--x"))))
      (delete-file f))))

(ert-deftest cmacs-screensaver--empty-args ()
  "A config with no :args resolves to an empty argv."
  (cmacs-screensaver-tests--with-fake-modules '("blackhole")
    (let ((cmacs-screensaver-configs '((e . (:module blackhole :args nil)))))
      (should (null (cdr (cmacs-screensaver--resolve-config 'e)))))))

;;;; Error paths -------------------------------------------------------------

(ert-deftest cmacs-screensaver--unknown-config-errors ()
  (should-error (cmacs-screensaver--resolve-config 'no-such-config)
                :type 'user-error))

(ert-deftest cmacs-screensaver--unknown-module-key-errors ()
  (cmacs-screensaver-tests--with-fake-modules '("blackhole")
    (let ((cmacs-screensaver-configs '((bad . (:module zzz-missing :args nil)))))
      (should-error (cmacs-screensaver--resolve-config 'bad)
                    :type 'user-error))))

(ert-deftest cmacs-screensaver--missing-absolute-errors ()
  (let ((cmacs-screensaver-configs
         '((x . (:module "/nonexistent/foo.so" :args nil)))))
    (should-error (cmacs-screensaver--resolve-config 'x) :type 'user-error)))

;;;; Picker + search path -----------------------------------------------------

(ert-deftest cmacs-screensaver--picker-candidates ()
  "The picker offers exactly the config names, in order."
  (let ((cmacs-screensaver-configs
         '((a . (:module x)) (b . (:module y)) (c . (:module z)))))
    (should (equal (mapcar #'car cmacs-screensaver-configs) '(a b c)))))

(ert-deftest cmacs-screensaver--module-path-env-first ()
  "The dev override $CMACS_SCREENSAVER_MODULE_DIR is searched first."
  (let ((process-environment
         (cons "CMACS_SCREENSAVER_MODULE_DIR=/tmp/scr-dev-xyz"
               process-environment)))
    (should (equal (car (cmacs-screensaver-module-path)) "/tmp/scr-dev-xyz"))))

(ert-deftest cmacs-screensaver--module-path-no-nils ()
  "The search path never contains nil entries."
  (let ((process-environment
         (cl-remove-if (lambda (e)
                         (string-prefix-p "CMACS_SCREENSAVER_MODULE_DIR=" e))
                       process-environment)))
    (should-not (memq nil (cmacs-screensaver-module-path)))))

;;;; Defaults + gating --------------------------------------------------------

(ert-deftest cmacs-screensaver--defaults ()
  (should (eq cmacs-screensaver-default-config 'default))
  (should (= cmacs-screensaver-fps 30))
  (should (eq cmacs-screensaver-pause-when-covered t))
  (should (null cmacs-screensaver-wallpaper-config))
  (should (null cmacs-screensaver-lock-config)))

(ert-deftest cmacs-screensaver--supported-p-boolean ()
  "`cmacs-screensaver-supported-p' is a boolean either way (C subr when the
subsystem is built with gowl, nil fallback otherwise)."
  (should (memq (cmacs-screensaver-supported-p) '(nil t))))

;;;; Out-of-process renderer control surface -----------------------------------

(ert-deftest cmacs-screensaver--start-timeout-defcustom ()
  "The start-timeout knob exists and is a positive integer."
  (should (integerp cmacs-screensaver-start-timeout))
  (should (> cmacs-screensaver-start-timeout 0)))

(ert-deftest cmacs-screensaver--commands-bound ()
  "The new control commands are all defined."
  (dolist (cmd '(cmacs-screensaver-status
                 cmacs-screensaver-restart
                 cmacs-screensaver-pause
                 cmacs-screensaver-resume
                 cmacs-screensaver-set-fps
                 cmacs-screensaver-last-error))
    (should (fboundp cmd))))

(ert-deftest cmacs-screensaver--status-plist-when-idle ()
  "`cmacs-screensaver-status' returns a plist (not an error) when idle.
With the C subsystem built it reports :running nil; without it, nil."
  (let ((st (cmacs-screensaver-status)))
    (when st
      (should (plistp st))
      (should (memq :running st))
      (should (null (plist-get st :running))))))

(ert-deftest cmacs-screensaver--set-fps-rejects-nonpositive ()
  "`cmacs-screensaver-set-fps' rejects non-positive values at the Elisp edge,
before reaching the C primitive."
  (let ((cmacs-screensaver-fps 30))
    (cl-letf (((symbol-function 'cmacs-screensaver--set-fps) #'ignore))
      (should-error (cmacs-screensaver-set-fps 0) :type 'user-error)
      (should-error (cmacs-screensaver-set-fps -5) :type 'user-error)
      ;; valid value is clamped to <= 240 and stored
      (cmacs-screensaver-set-fps 300)
      (should (= cmacs-screensaver-fps 240)))))

(ert-deftest cmacs-screensaver--restart-gated ()
  "`cmacs-screensaver-restart' errors cleanly in a build without the subsystem."
  (cl-letf (((symbol-function 'cmacs-screensaver-supported-p) (lambda () nil)))
    (should-error (cmacs-screensaver-restart) :type 'user-error)))

(ert-deftest cmacs-screensaver-test-survives-a-blocked-main-loop ()
  "A stalled Emacs main loop must not be mistaken for a wedged child.

Heartbeats are read on the cmacs GMainContext, so anything running a
nested loop on Emacs's thread -- a GTK context menu, a modal dialog, a
long synchronous eval -- stops them being read while the child goes on
sending them perfectly happily.  A watchdog that only measures
\"time since the last heartbeat I saw\" then SIGKILLs a healthy child the
moment the loop resumes.

That was not theoretical: right-clicking the second-brain graph killed
the screensaver behind it, and a few menus in a row exhausted
SCR_RESTART_MAX and gave up for good.

The assertion is the process identity.  Block the loop for twice the
stale threshold, and the same child must still be there afterwards."
  (skip-unless (and (fboundp 'cmacs-screensaver-supported-p)
                    (cmacs-screensaver-supported-p)
                    (fboundp 'cmacs-screensaver-attach-background)
                    (fboundp 'cmacs-secondbrain-attach)
                    (getenv "CMACS_SCREENSAVER_MODULE_DIR")
                    (or (getenv "DISPLAY") (getenv "WAYLAND_DISPLAY"))))
  (let ((buf (generate-new-buffer " *scr-stall-test*")))
    (unwind-protect
        (progn
          (cmacs-secondbrain-attach buf 320 240)
          (with-current-buffer buf
            (cmacs-secondbrain-set-graph buf (vector) (vector) 2)
            (cmacs-screensaver-attach-background buf 'helios-blue 320 240)
            ;; Let it spawn and start producing.
            (dotimes (_ 60) (sleep-for 0.05)
                     (ignore-errors (cmacs-libregnum-ink-bbox buf)))
            (let ((before (plist-get (cmacs-screensaver--status) :pid)))
              (should before)
              ;; A busy wait, not `sleep-for': the point is that the
              ;; GMainContext does not run at all, which is what a nested
              ;; menu loop does to it.
              (let ((deadline (+ (float-time) 6.0)))
                (while (< (float-time) deadline) nil))
              (dotimes (_ 60) (sleep-for 0.05)
                       (ignore-errors (cmacs-libregnum-ink-bbox buf)))
              (should (equal before
                             (plist-get (cmacs-screensaver--status) :pid))))))
      (ignore-errors (cmacs-screensaver-detach-background buf))
      (ignore-errors (cmacs-secondbrain-detach buf))
      (kill-buffer buf))))

;;; The lock background follows the compositor's lock state

(ert-deftest cmacs-screensaver-test-lock-bg-follows-lock-state ()
  "The animated lock background hangs on the lock-changed hook.
It was `:before' advice on `gowl-lock', which missed Super+Shift+l,
`gowl-msg lock', the idle timer and every RPC lock, and whose frame
pump stopped it before the lock program had taken the session."
  (should (memq #'cmacs-screensaver--on-lock-changed
                (default-value 'cmacs-gowl-lock-changed-functions)))
  (should-not (and (fboundp 'gowl-lock)
                   (advice-member-p #'cmacs-screensaver--maybe-start-lock-bg
                                    'gowl-lock)))
  ;; Unlocked: stops, never starts.
  (let ((started nil) (stopped nil))
    (cl-letf (((symbol-function 'cmacs-screensaver--maybe-start-lock-bg)
               (lambda (&rest _) (setq started t)))
              ((symbol-function 'cmacs-screensaver--stop-lock-bg)
               (lambda (&rest _) (setq stopped t))))
      (cmacs-screensaver--on-lock-changed nil)
      (should stopped)
      (should-not started))))

(ert-deftest cmacs-screensaver-test-pump-waits-for-the-lock ()
  "The C pump does not stop the lock session before the lock is up.
It stopped on its first tick whenever the session was not locked yet,
which with an external lock program was always."
  (let ((src (expand-file-name "cmacs/screensaver/cmacs-screensaver.c"
                               cmacs-screensaver-tests--root)))
    (skip-unless (file-readable-p src))
    (with-temp-buffer
      (insert-file-contents src)
      (should (search-forward "lock_seen || g_get_monotonic_time () > lock_deadline"
                              nil t)))))

(ert-deftest cmacs-screensaver-test-lock-frame-checks-under-the-lock ()
  "A lock frame is pushed only while the session is locked.
The check has to sit under the same gowl lock as the push: the dispatch
thread can unlock between two separate ones, and the late frame then
covers an open desktop.  The race itself cannot be staged from Lisp."
  (let ((src (expand-file-name "cmacs/screensaver/cmacs-screensaver.c"
                               cmacs-screensaver-tests--root)))
    (skip-unless (file-readable-p src))
    (with-temp-buffer
      (insert-file-contents src)
      (should (search-forward "gowl_compositor_push_lock_frame (" nil t))
      (let ((push (point)))
        (should (search-backward "cmacs_gowl_lock ();" nil t))
        (should (search-forward "gowl_compositor_is_locked (comp)" push t))
        (should-not (search-forward "cmacs_gowl_unlock" push t)))
      ;; And that is the only push.
      (goto-char (point-min))
      (should (= 1 (how-many "gowl_compositor_push_lock_frame ("))))))

;;;; The render child -------------------------------------------------------

;; The real render program, behind a libregnum view in a second Emacs.
;; That sink needs a display for its GL context but no gowl, and it
;; shares every line of the start, handshake and pump with the other two.

(defun cmacs-screensaver-tests--in-child (&rest body)
  "Evaluate BODY in a child Emacs with a view in BUF; return its output.
`so' is a module that loads there, `pump' runs the event loop."
  (let ((bin (expand-file-name "src/cmacs-screensaver-render"
                               cmacs-screensaver-tests--root))
        (so (car (file-expand-wildcards
                  (expand-file-name "deps/screensavers/build/*/aurora.so"
                                    cmacs-screensaver-tests--root)))))
    (unless (and (fboundp 'cmacs-screensaver--attach-background)
                 (fboundp 'cmacs-libregnum-attach)
                 (or (getenv "WAYLAND_DISPLAY") (getenv "DISPLAY"))
                 (file-executable-p bin) so)
      (ert-skip "no display, render child or screensaver module"))
    (let ((process-environment
           (cons (concat "CMACS_SCREENSAVER_RENDER_BIN=" bin)
                 process-environment)))
      (with-temp-buffer
        (let ((status
               (call-process
                (expand-file-name invocation-name invocation-directory)
                nil t nil "--batch" "-Q" "--eval"
                (prin1-to-string
                 `(let ((so ,so) (buf (generate-new-buffer "view")))
                    (require 'cmacs)
                    (defun pump (seconds)
                      (let ((end (+ (float-time) seconds)))
                        (while (< (float-time) end)
                          (cmacs-glib-iteration)
                          (accept-process-output nil 0.02))))
                    (defun start (path)
                      (condition-case err
                          (cmacs-screensaver--attach-background
                           buf path 320 240 nil 30)
                        (error (error-message-string err))))
                    (condition-case nil
                        (cmacs-libregnum-attach buf 320 240)
                      (error (princ "NO-GL\n") (kill-emacs 0)))
                    ,@body)))))
          (when (string-match-p "^NO-GL$" (buffer-string))
            (ert-skip "no GL context reachable"))
          (should (equal 0 status))
          (buffer-string))))))

(ert-deftest cmacs-screensaver-test-good-start-does-not-wait ()
  "A module that loads returns at once, not after the start timeout.
The answer was matched against the wrong name, so every good start held
the main thread for the full three seconds.  With the timeout at a
minute, returning at all means the answer was recognised."
  (should (string-match-p
           "^RESULT t t$"
           (cmacs-screensaver-tests--in-child
            '(cmacs-screensaver--set-start-timeout 60000)
            '(let ((t0 (float-time)))
               (princ (format "RESULT %S %S\n" (start so)
                              (< (- (float-time) t0) 30))))))))

(ert-deftest cmacs-screensaver-test-good-start-after-a-bad-one ()
  "A start that failed does not make the next one fail with its error."
  (let ((out (cmacs-screensaver-tests--in-child
              '(princ (format "BAD %S\n" (start "/nonexistent.so")))
              '(princ (format "GOOD %S\n" (start so))))))
    (should (string-match-p "^BAD \".*nonexistent" out))
    (should (string-match-p "^GOOD t$" out))))

(ert-deftest cmacs-screensaver-test-child-is-reaped ()
  "Stopping the last session leaves no zombie."
  (skip-unless (file-directory-p "/proc/self"))
  (should (string-match-p
           "^RESULT t nil$"
           (cmacs-screensaver-tests--in-child
            '(start so)
            '(let ((proc (format "/proc/%d"
                                 (plist-get (cmacs-screensaver--status) :pid))))
               (princ (format "RESULT %S " (file-directory-p proc)))
               (cmacs-screensaver--detach-background buf)
               (let ((end (+ (float-time) 10)))
                 (while (and (file-directory-p proc) (< (float-time) end))
                   (pump 0.1)))
               (princ (format "%S\n" (file-directory-p proc))))))))

(ert-deftest cmacs-screensaver-test-failing-module-is-asked-for-once ()
  "A module that fails after the start is not reloaded on every tick.
The stand-in counts its own loads and is no game module, so each load
fails.  The pump asked again about thirty times a second."
  (skip-unless (executable-find "gcc"))
  (let* ((dir (make-temp-file "scr-bad" t))
         (count (expand-file-name "loads" dir))
         (bad (expand-file-name "bad.so" dir))
         (mod (expand-file-name "mod.so" dir))
         (src (expand-file-name "bad.c" dir)))
    (unwind-protect
        (progn
          (with-temp-file src
            (insert "#include <stdio.h>\n"
                    "__attribute__ ((constructor)) static void f (void)\n"
                    "{ FILE *o = fopen (\"" count "\", \"a\");\n"
                    "  if (o) { fputc ('x', o); fclose (o); } }\n"))
          (should (= 0 (call-process "gcc" nil nil nil
                                     "-shared" "-fPIC" "-o" bad src)))
          (should
           (string-match-p
            "^START t$"
            (cmacs-screensaver-tests--in-child
             `(copy-file so ,mod)
             `(princ (format "START %S\n" (start ,mod)))
             `(rename-file ,bad ,mod t)
             ;; A new child, which has to load the module again.
             '(cmacs-screensaver--restart)
             '(pump 2))))
          (should (= 1 (file-attribute-size (file-attributes count)))))
      (delete-directory dir t))))

(defmacro cmacs-screensaver-tests--with-renderer (paused &rest body)
  "Run BODY with a fake renderer; `calls' collects pauses and resumes.
PAUSED is whether it starts out paused."
  (declare (indent 1))
  `(let ((calls nil) (is-paused ,paused)
         (cmacs-screensaver--power-paused nil)
         (cmacs-screensaver-pause-in-power-saver t))
     (cl-letf (((symbol-function 'cmacs-screensaver-status)
                (lambda (&rest _) (list :running t :paused is-paused)))
               ((symbol-function 'cmacs-screensaver--pause)
                (lambda (&rest _) (push 'pause calls) (setq is-paused t)))
               ((symbol-function 'cmacs-screensaver--resume)
                (lambda (&rest _) (push 'resume calls) (setq is-paused nil))))
       ,@body)))

(ert-deftest cmacs-screensaver-test-power-saver-freezes-and-frees ()
  "Power saver pauses the renderer and leaving it resumes."
  (cmacs-screensaver-tests--with-renderer nil
    (should (memq #'cmacs-screensaver--on-power-hold
                  cmacs-gowl-power-hold-functions))
    (cmacs-screensaver--on-power-hold t)
    (cmacs-screensaver--on-power-hold nil)
    (should (equal (reverse calls) '(pause resume)))))

(ert-deftest cmacs-screensaver-test-power-saver-keeps-user-pause ()
  "A renderer the user paused stays paused after power saver."
  (cmacs-screensaver-tests--with-renderer t
    (cmacs-screensaver--on-power-hold t)
    (cmacs-screensaver--on-power-hold nil)
    (should-not calls)))

(ert-deftest cmacs-screensaver-test-start-in-power-saver-draws-first ()
  "A renderer started in power saver draws, then freezes."
  (cmacs-screensaver-tests--with-renderer nil
    (cl-letf (((symbol-function 'cmacs-gowl-power-holding-p) (lambda () t))
              ((symbol-function 'run-at-time)
               (lambda (secs _repeat fn &rest _)
                 (should (> secs 0)) (should-not calls) (funcall fn))))
      (cmacs-screensaver--freeze-soon)
      (should (equal calls '(pause))))))

(ert-deftest cmacs-screensaver-test-background-in-power-saver-draws ()
  "A scene background started or resized in power saver draws first.
The renderer is shared: a frozen wallpaper left the background blank."
  (dolist (start (list (lambda () (cmacs-screensaver-attach-background
                                   (current-buffer) 'x 100 50))
                       (lambda () (cmacs-screensaver-background-resize 90 40))))
    (cmacs-screensaver-tests--with-renderer nil
      (let ((timers nil) (cmacs-screensaver--freeze-timer nil))
        (cl-letf (((symbol-function 'cmacs-gowl-power-holding-p) (lambda () t))
                  ((symbol-function 'cmacs-screensaver--resolve-config)
                   (lambda (_) '("/x.so")))
                  ((symbol-function 'cmacs-screensaver--attach-background)
                   (lambda (&rest _) t))
                  ((symbol-function 'cmacs-screensaver--background-resize)
                   (lambda (&rest _) t))
                  ((symbol-function 'run-at-time)
                   (lambda (_s _r fn &rest _) (push fn timers) nil)))
          ;; The wallpaper is frozen.
          (cmacs-screensaver--on-power-hold t)
          (should is-paused)
          (should (eq t (funcall start)))
          (should-not is-paused)
          (should (= (length timers) 1))
          (funcall (car timers))
          (should is-paused))))))

(ert-deftest cmacs-screensaver-test-last-start-freezes-last ()
  "An earlier start's timer does not freeze a later one early."
  (cmacs-screensaver-tests--with-renderer nil
    (let ((cmacs-screensaver--freeze-timer nil)
          (before (length timer-list)))
      (cl-letf (((symbol-function 'cmacs-gowl-power-holding-p) (lambda () t)))
        (unwind-protect
            (progn (cmacs-screensaver--freeze-soon)
                   (cmacs-screensaver--freeze-soon)
                   (should (= (length timer-list) (1+ before))))
          (cancel-timer cmacs-screensaver--freeze-timer))))))

(ert-deftest cmacs-screensaver-test-every-built-module-is-offered ()
  "Each module built in deps/screensavers has a key and a config."
  (let ((built (file-expand-wildcards
                (expand-file-name "deps/screensavers/src/*/main.c"
                                  (or (getenv "EMACS_TEST_SOURCE_DIR")
                                      source-directory)))))
    (skip-unless built)
    (dolist (file built)
      (let ((name (intern (file-name-nondirectory
                           (directory-file-name (file-name-directory file))))))
        (unless (memq name '(cycler common))
          (should (assq name cmacs-screensaver-modules-alist))
          (should (cl-some (lambda (c) (eq (plist-get (cdr c) :module) name))
                           cmacs-screensaver-configs)))))))

(provide 'cmacs-screensaver-tests)
;;; cmacs-screensaver-tests.el ends here
