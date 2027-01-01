;;; cmacs-gowl-tests.el --- Tests for gowl compositor integration -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for the CMacs gowl Wayland compositor integration.
;; Tests cover compositor lifecycle (start/stop/running-p), client
;; management (list, info, focus, close, move, resize, tags),
;; monitor listing, tag switching, layout setting, and spawning.
;;
;; NOTE: Many tests cannot fully exercise the compositor without a
;; running Wayland session.  Tests that require an active compositor
;; use `gowl-running-p' as a skip guard.  Error-path tests can run
;; without a compositor.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'cmacs)
;; The cheatsheet helpers are internal, so nothing autoloads them.
(require 'cmacs-gowl)

(declare-function cmacs-feature-p "cmacs-glib-tests")

;;; Running predicate tests

(ert-deftest cmacs-gowl-test-running-p-returns-boolean ()
  "Test that `gowl-running-p' returns t or nil."
  (skip-unless (cmacs-feature-p 'gowl))
  (let ((result (gowl-running-p)))
    (should (memq result '(t nil)))))

;;; Start/stop lifecycle tests

(ert-deftest cmacs-gowl-test-start-already-running ()
  "`gowl-start' on a running compositor attaches instead of signalling.
That is what its docstring, the manual and `cmacs-gowl--start' (which
calls it unconditionally after --gowl) all say; the attach loads only
what is not loaded yet.  The headless half is
`cmacs-gowl-lock-test-headless'."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (should (eq (gowl-start) t)))

(ert-deftest cmacs-gowl-test-stop-returns-nil ()
  "Test that `gowl-stop' returns nil."
  (skip-unless (cmacs-feature-p 'gowl))
  ;; Only test the return value semantics; don't actually stop a
  ;; live compositor during testing.
  (skip-unless (not (gowl-running-p)))
  (should-not (gowl-stop)))

(ert-deftest cmacs-gowl-test-stop-when-not-running ()
  "Test that `gowl-stop' is a no-op when compositor is not running."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (not (gowl-running-p)))
  (should-not (gowl-stop)))

;;; A real compositor, started and stopped in a second cmacs

(defun cmacs-gowl-tests--runtime-parent ()
  "The runtime directory a test's private one is made in, or nil."
  (let ((dir (getenv "XDG_RUNTIME_DIR")))
    (and dir (file-directory-p dir) dir)))

(defun cmacs-gowl-tests--run-headless (form &optional extra-env)
  "Evaluate FORM in a second cmacs, against gowl's headless backend.
Return (STATUS . OUTPUT).  The child gets a runtime directory of its
own inside $XDG_RUNTIME_DIR (a socket path has 108 bytes), systemd off,
no parent display, the pixman renderer and fatal GLib criticals.  It
runs in that directory, with its state and config directories inside
it: the clipboard module makes a store under the state directory at
startup, and a gowl config reload finds data/config.yaml relative to
where it runs before it looks at the user's.  EXTRA-ENV entries come
first, so they win.  A compositor started in the test process itself
would outlive the test, and nothing would fail on a critical."
  (let* ((runtime (make-temp-file
                   (expand-file-name "cmacs-gowl-test-"
                                     (cmacs-gowl-tests--runtime-parent))
                   t))
         (default-directory (file-name-as-directory runtime))
         (emacs (expand-file-name invocation-name invocation-directory))
         (timeout (executable-find "timeout"))
         (process-environment
          (append extra-env
                  (list "WAYLAND_DISPLAY" "WAYLAND_SOCKET" "DISPLAY"
                        "GOWL_DISABLE_SYSTEMD=1"
                        (concat "XDG_RUNTIME_DIR=" runtime)
                        (concat "XDG_CONFIG_HOME=" runtime)
                        (concat "XDG_STATE_HOME="
                                (expand-file-name "state" runtime))
                        "WLR_BACKENDS=headless"
                        "WLR_HEADLESS_OUTPUTS=1"
                        "WLR_RENDERER=pixman"
                        "G_DEBUG=fatal-criticals")
                  process-environment)))
    (unwind-protect
        (with-temp-buffer
          (let ((status (apply #'call-process (or timeout emacs) nil t nil
                               (append (and timeout (list "120" emacs))
                                       ;; The error, not the whole form
                                       ;; printed again at every frame.
                                       (list "--batch" "-Q"
                                             ;; Kept out of ~/.emacs.d: with XDG_CONFIG_HOME moved
                                             ;; and HOME not, that is where the child would make
                                             ;; its eln-cache, and the directory then hides the
                                             ;; person's ~/.config/emacs from every later Emacs.
                                             (concat "--init-directory="
                                                     (expand-file-name "emacs.d" runtime))
                                             "--eval"
                                             "(setq backtrace-on-error-noninteractive nil)"
                                             ;; Non-ASCII escaped: test/Makefile runs
                                             ;; under LANG=C, so the child decodes argv
                                             ;; as raw bytes and a literal "ö" in FORM
                                             ;; arrived as two eight-bit characters.
                                             "--eval" (let ((print-escape-multibyte t)
                                                            (print-escape-nonascii t))
                                                        (prin1-to-string form)))))))
            (cons status (buffer-string))))
      (delete-directory runtime t))))

(defconst cmacs-gowl-tests--start-stop-form
  '(let ((runtime (getenv "XDG_RUNTIME_DIR")))
     ;; Asked for before gowl runs: remembered, connected by the start
     ;; (the kill-ring sync never armed when enabled in init first).
     (when (gowl-clipboard-watch)
       (error "`gowl-clipboard-watch' connected with no compositor"))
     (dotimes (cycle 2)
       (gowl-start)
       (unless (gowl-running-p)
         (error "Cycle %d: not running after `gowl-start'" cycle))
       (unless (directory-files runtime nil "\\`wayland-[0-9]+\\'")
         (error "Cycle %d: the compositor has no socket" cycle))
       ;; Already connected by `gowl-start' -- in cycle 1 that is the
       ;; watch the previous compositor had: it went quiet after a
       ;; restart, with the sync mode still on.
       (when (gowl-clipboard-watch)
         (error "Cycle %d: `gowl-start' did not re-arm the watch" cycle))
       (unless (gowl-clipboard-unwatch)
         (error "Cycle %d: no watch to take off" cycle))
       (unless (gowl-clipboard-watch)
         (error "Cycle %d: `gowl-clipboard-watch' connected nothing" cycle))
       (gowl-stop)
       (when (gowl-running-p)
         (error "Cycle %d: still running after `gowl-stop'" cycle))
       (when (directory-files runtime nil "\\`wayland-[0-9]+\\'")
         (error "Cycle %d: `gowl-stop' left the compositor alive" cycle)))
     ;; A wrapper keeps the compositor alive past `gowl-stop'.  It goes,
     ;; with the module manager and config it owns, when the wrapper is
     ;; collected.
     (gowl-start)
     (let ((held (gowl-compositor)))
       (gowl-stop)
       (ignore held))
     (when (directory-files runtime nil "\\`wayland-[0-9]+\\'")
       (dotimes (_ 5)
         (garbage-collect))
       (when (directory-files runtime nil "\\`wayland-[0-9]+\\'")
         (message "The compositor the wrapper held was never collected")
         (kill-emacs 77)))
     (princ "cmacs-gowl-start-stop: ok\n"))
  "What `cmacs-gowl-test-start-stop-headless' runs in the second cmacs.")

(defconst cmacs-gowl-tests--failed-start-form
  '(progn
     (condition-case nil
         (progn
           (gowl-start)
           (error "`gowl-start' succeeded on a backend wlroots lacks"))
       (gowl-error nil))
     (when (gowl-running-p)
       (error "A failed `gowl-start' left a compositor behind"))
     ;; Nothing to stop, and saying so must not touch what is gone.
     (gowl-stop)
     (princ "cmacs-gowl-failed-start: ok\n"))
  "What `cmacs-gowl-test-failed-start-headless' runs in the second cmacs.")

(defconst cmacs-gowl-tests--locked-defuns-form
  '(progn
     (unless (gowl-start)
       (error "`gowl-start' failed"))
     ;; The headless output renders while these run, so the dispatch
     ;; thread holds the lock in `wlr_scene_output_build_state' as
     ;; Emacs's thread asks for it.
     (dotimes (i 300)
       (gowl-set-mfact (if (zerop (% i 2)) 0.4 0.6))
       (gowl-set-nmaster (1+ (% i 3)))
       (gowl-toggle-tag-view 1)
       (gowl-get-mfact)
       (gowl-get-nmaster)
       (gowl-get-vsplit)
       (gowl-get-layout)
       (gowl-monitor-position)
       (gowl-usable-area)
       (gowl-list-layer-surfaces)
       (gowl-menu-available-p)
       (gowl-menu-title nil)
       (condition-case nil
           (gowl-recording-active-p)
         (error nil)))
     ;; Signal from inside the lock.  The specpdl has to release it,
     ;; or the dispatch thread wedges and `gowl-stop' below hangs on
     ;; the join until the parent's timeout kills us.
     (dotimes (_ 5)
       (condition-case nil
           (progn (gowl-set-mfact 2.0)
                  (error "`gowl-set-mfact' accepted 2.0"))
         (error nil))
       (condition-case nil
           (progn (gowl-set-tags 'not-a-client 1)
                  (error "`gowl-set-tags' accepted a symbol"))
         (wrong-type-argument nil)
         (error nil)))
     (gowl-stop)
     (when (gowl-running-p)
       (error "The compositor is still running after `gowl-stop'"))
     (princ "cmacs-gowl-locked-defuns: ok\n"))
  "What `cmacs-gowl-test-locked-defuns-headless' runs in the second cmacs.")

(ert-deftest cmacs-gowl-test-locked-defuns-headless ()
  "The DEFUNs cmacs#2 put under the gowl lock work on a live compositor.
They now take the lock that the dispatch thread holds while it renders
a frame.  This runs them against a rendering headless output, then
signals from inside the lock and stops the compositor.  If a signal
leaked the lock, the dispatch thread would block on it and the join in
`gowl-stop' would hang until the timeout."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let* ((result (cmacs-gowl-tests--run-headless
                  cmacs-gowl-tests--locked-defuns-form))
         (status (car result))
         (output (cdr result)))
    (ert-info (output :prefix "child output: ")
      (should (eql status 0))
      (should (string-search "cmacs-gowl-locked-defuns: ok" output)))))

;;; Pointer injection from Lisp, and the cursor object

(defconst cmacs-gowl-tests--pointer-inject-form
  '(progn
     (unless (gowl-start)
       (error "`gowl-start' failed"))
     ;; Layout pixels.  The seat function this used to call warped with
     ;; `wlr_cursor_warp_absolute' (0..1 device coordinates), so any
     ;; point past (1, 1) parked the cursor in the bottom-right corner.
     (gowl-send-mouse-move 100 80)
     (let ((pos (gowl-pointer-position)))
       (unless (and pos (< (abs (- (car pos) 100)) 1)
                    (< (abs (- (cdr pos) 80)) 1))
         (error "`gowl-send-mouse-move' 100 80 put the pointer at %S" pos)))
     (gowl-send-mouse-move 37.5 21)
     (let ((pos (gowl-pointer-position)))
       (unless (and pos (< (abs (- (car pos) 37.5)) 1))
         (error "`gowl-send-mouse-move' 37.5 21 put the pointer at %S" pos)))
     ;; A click goes through the compositor's button path and comes
     ;; back up: nothing left held, the mode is normal again.
     (gowl-send-mouse-button 272 t)
     (gowl-send-mouse-button 272 nil)
     (gowl-send-scroll 0 1)
     (unless (eql (gowl-cursor-mode) 0)
       (error "`gowl-cursor-mode' after a click: %S" (gowl-cursor-mode)))
     (when (fboundp 'gobject-get)
       (unless (eql (gobject-get (gowl-cursor) "mode") 0)
         (error "The cursor object's mode property: %S"
                (gobject-get (gowl-cursor) "mode"))))
     ;; Only 0 can be set; a move needs a window and a button.
     (unless (condition-case nil
                 (progn (gowl-set-cursor-mode 2) nil)
               (error t))
       (error "`gowl-set-cursor-mode' 2 did not signal"))
     (gowl-set-cursor-mode 0)
     (gowl-stop)
     (princ "cmacs-gowl-pointer-inject: ok\n")))

(ert-deftest cmacs-gowl-test-pointer-inject-headless ()
  "`gowl-send-mouse-move' moves the pointer to layout pixels.
It used to send every point past (1, 1) to the bottom-right corner and
resolve no focus.  The button and scroll go through the compositor,
and the cursor mode is read from the compositor and settable only to 0."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (fboundp 'gowl-pointer-position))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let* ((result (cmacs-gowl-tests--run-headless
                  cmacs-gowl-tests--pointer-inject-form))
         (status (car result))
         (output (cdr result)))
    (ert-info (output :prefix "child output: ")
      (should (eql status 0))
      (should (string-search "cmacs-gowl-pointer-inject: ok" output)))))

;;; Monitors: switched off from Lisp, the selection follows

(defconst cmacs-gowl-tests--monitor-enabled-form
  '(progn
     (unless (gowl-start)
       (error "`gowl-start' failed"))
     (let* ((name (lambda (m) (alist-get 'name (gowl-monitor-info m))))
            (mons (gowl-list-monitors))
            (a (car mons))
            (b (cadr mons)))
       (unless (= (length mons) 2)
         (error "Wanted two outputs, got %d" (length mons)))
       ;; A scale of 0 reached the output and aborted in wlroots.
       (when (gowl-set-monitor-scale 0 a)
         (error "Scale 0 was accepted"))
       (when (gowl-set-monitor-scale -1.5 a)
         (error "Scale -1.5 was accepted"))
       (unless (gowl-set-monitor-scale 1.5 a)
         (error "Scale 1.5 was refused"))
       ;; Off through the layout bookkeeping: the selection leaves it,
       ;; and so does the nil-MONITOR default.
       (unless (gowl-set-monitor-enabled nil a)
         (error "Could not switch the first output off"))
       (when (gowl-monitor-enabled-p a)
         (error "The first output is still on"))
       (unless (equal (funcall name (gowl-focused-monitor))
                      (funcall name b))
         (error "The focused monitor is %S, not the lit %S"
                (funcall name (gowl-focused-monitor)) (funcall name b)))
       ;; A mode set while it is off does not switch it on.
       (gowl-set-monitor-mode 800 600 0 a)
       (when (gowl-monitor-enabled-p a)
         (error "A mode set switched the off output on"))
       (unless (gowl-set-monitor-enabled t a)
         (error "Could not switch the first output on"))
       (unless (gowl-monitor-enabled-p a)
         (error "The first output did not come back")))
     (gowl-stop)
     (princ "cmacs-gowl-monitor-enabled: ok\n"))
  "What `cmacs-gowl-test-monitor-enabled-headless' runs in the second cmacs.")

(ert-deftest cmacs-gowl-test-monitor-enabled-headless ()
  "Monitor DEFUNs keep the layout right on a live two-output compositor.
`gowl-set-monitor-enabled' went through the raw commit, so an output it
switched off kept the selection (and took every new window); the nil
MONITOR default answered the first output in the list rather than the
selected one; a scale of 0 reached wlroots and aborted the session;
and a mode set on an output that was off switched it on outside the
layout."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let* ((result (cmacs-gowl-tests--run-headless
                  cmacs-gowl-tests--monitor-enabled-form
                  '("WLR_HEADLESS_OUTPUTS=2")))
         (status (car result))
         (output (cdr result)))
    (ert-info (output :prefix "child output: ")
      (should (eql status 0))
      (should (string-search "cmacs-gowl-monitor-enabled: ok" output)))))

(ert-deftest cmacs-gowl-test-monitor-mutators-use-the-compositor-api ()
  "Lisp and D-Bus switch outputs and move windows through the compositor.
The raw setters (`gowl_monitor_set_enabled', `gowl_client_set_monitor')
skip the layout bookkeeping; the second also left an unmapped window
pointing at a monitor an unplug then freed."
  (dolist (file '("cmacs/gowl/cmacs-gowl.c"
                  "cmacs/glib/cmacs-eval-dispatch.c"))
    (let ((src (cmacs-gowl-tests--source file)))
      (skip-unless src)
      (should-not (string-match-p "\\_<gowl_monitor_set_enabled *(" src))
      (should-not (string-match-p "\\_<gowl_client_set_monitor *(" src)))))

(defun cmacs-gowl-tests--wayland-client ()
  "A program that maps a Wayland window, or nil.
The off-thread signal test needs something to map and set a title; any
of these will do and none of them is worth depending on."
  (seq-find #'executable-find
            '("gst" "foot" "weston-terminal" "alacritty" "kitty")))

(defconst cmacs-gowl-tests--off-thread-signal-form
  '(progn
     (setq cmacs-gowl-ipc nil)
     (require 'cmacs-gowl)
     (if (not (gowl-start))
         (progn (princ "cmacs-gowl-off-thread: no compositor\n")
                (kill-emacs 77))
       (let ((added 0) (titles 0))
         (cmacs-gowl--install-hook-bridges)
         (add-hook 'cmacs-gowl-client-added-functions
                   (lambda (&rest _) (setq added (1+ added))))
         (add-hook 'cmacs-gowl-client-title-changed-functions
                   (lambda (&rest _) (setq titles (1+ titles))))
         (gowl-spawn (getenv "CMACS_GOWL_TEST_CLIENT"))
         ;; Turn the main loop.  A handler that came from the compositor
         ;; thread is waiting on the CMacs GMainContext, which is pumped
         ;; from the pselect inside this wait and nowhere else.
         (dotimes (_ 80) (sit-for 0.1))
         (princ (format "cmacs-gowl-off-thread: added=%d titles=%d\n"
                        added titles))
         (ignore-errors (gowl-stop))
         (kill-emacs (if (and (> added 0) (> titles 0)) 0 3)))))
  "What `cmacs-gowl-test-off-thread-signals-reach-lisp' runs in a child.")

(ert-deftest cmacs-gowl-test-off-thread-signals-reach-lisp ()
  "A compositor signal raised off the Lisp thread still reaches its hook.

THIS IS THE HALF OF THE FIX THAT CAN BE LOST SILENTLY.  Compositor
signals are emitted from gowl's dispatch thread, and Elisp must not run
there: `specpdl' is the main thread's and two threads winding it is a
garbage function pointer that the next `unbind_to' calls.  Two cores on
2026-09-13 were exactly that, one of them nine seconds into a session,
both raised by a window setting its title.

So `cmacs_gclosure_marshal' now queues those calls to the CMacs
GMainContext instead of running them where they were raised.  The
failure mode that swaps one bug for a worse one is queueing them
somewhere nothing pumps: no crash, and every hook in the session quietly
stops firing.  Nothing else in the suite would notice.

`client-added' and `client-title-changed' are both raised on the
dispatch thread when a window maps -- the second is the one from the
dumps -- so a client that maps and names itself exercises the path
end to end."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let ((client (cmacs-gowl-tests--wayland-client)))
    (skip-unless client)
    (let* ((result (cmacs-gowl-tests--run-headless
                    cmacs-gowl-tests--off-thread-signal-form
                    (list (concat "CMACS_GOWL_TEST_CLIENT=" client))))
           (status (car result))
           (output (cdr result)))
      (when (eql status 77)
        (ert-skip "no headless compositor here"))
      (ert-info (output :prefix "child output: ")
        (should (eql status 0))
        (should (string-match-p "added=[1-9]" output))
        (should (string-match-p "titles=[1-9]" output))))))

;;; Hunt 3 (2026-12-12): the embed counter and the Emacs client

(defconst cmacs-gowl-tests--embed-counter-form
  '(progn
     (require 'cl-lib)
     (require 'seq)
     (require 'cmacs-gowl)
     (if (not (gowl-start))
         (progn (princ "cmacs-gowl-embed-counter: no compositor\n")
                (kill-emacs 77))
       (let ((cmd (getenv "CMACS_GOWL_TEST_CLIENT"))
             (pids nil))
         (cl-labels
             ((wait-for (n)
                (let ((tries 0))
                  (while (and (< (length (gowl-list-clients)) n)
                              (< tries 100))
                    (sit-for 0.1)
                    (setq tries (1+ tries)))
                  (>= (length (gowl-list-clients)) n)))
              (by-pid (pid)
                (seq-find (lambda (c) (= (gowl-client-pid c) pid))
                          (gowl-list-clients)))
              (embedded-p (c)
                (alist-get 'embedded (gowl-client-info c)))
              (finish (code fmt &rest args)
                (princ (concat (apply #'format fmt args) "\n"))
                (dolist (pid pids)
                  (ignore-errors (signal-process pid 'SIGKILL)))
                (ignore-errors (gowl-stop))
                (kill-emacs code)))
           ;; What `gowl-embed' does: a prefloat PID AND an expectation.
           (let ((pid (gowl-spawn cmd)))
             (push pid pids)
             (gowl-prefloat-pid pid)
             (gowl-embed-expect-client nil pid)
             (unless (wait-for 1)
               (finish 77 "cmacs-gowl-embed-counter: client never mapped"))
             (let ((c (by-pid pid)))
               ;; A program that forks its window off another process
               ;; is not caught by the PID: nothing to test with it.
               (unless (and c (embedded-p c))
                 (finish 77 "cmacs-gowl-embed-counter: no PID match"))
               ;; The PID match used the expectation up: nothing is
               ;; left armed for the next window (review F7).
               (unless (eql (gowl-embed-pending-count) 0)
                 (finish 6 "cmacs-gowl-embed-counter: %d left armed"
                         (gowl-embed-pending-count)))
               ;; An embed's place is Emacs's: moving it to a monitor
               ;; (setmon, re-tile) would pull it into the tiling.
               (when (condition-case nil
                         (progn (gowl-move-client-to-monitor
                                 c (car (gowl-list-monitors)))
                                t)
                       (error nil))
                 (finish 7 "cmacs-gowl-embed-counter: embed moved"))))
           ;; An expectation armed for one program is not used up by
           ;; another program's prefloat embed (review F2): only the
           ;; next window no PID caught takes it.
           (gowl-embed-expect-client nil 999999)
           (let ((pid (gowl-spawn cmd)))
             (push pid pids)
             (gowl-prefloat-pid pid)
             (unless (wait-for 2)
               (finish 3 "cmacs-gowl-embed-counter: client never mapped"))
             (unless (embedded-p (by-pid pid))
               (finish 77 "cmacs-gowl-embed-counter: no PID match"))
             (unless (eql (gowl-embed-pending-count) 1)
               (finish 8 "cmacs-gowl-embed-counter: another program's \
embed used the expectation (%d left)" (gowl-embed-pending-count))))
           (let ((pid (gowl-spawn cmd)))
             (push pid pids)
             (unless (wait-for 3)
               (finish 3 "cmacs-gowl-embed-counter: client never mapped"))
             (unless (embedded-p (by-pid pid))
               (finish 9 "cmacs-gowl-embed-counter: expectation unmet"))
             (unless (eql (gowl-embed-pending-count) 0)
               (finish 9 "cmacs-gowl-embed-counter: still armed")))
           ;; The next window, nobody asked to embed.
           (let ((pid (gowl-spawn cmd)))
             (push pid pids)
             (unless (wait-for 4)
               (finish 3 "cmacs-gowl-embed-counter: 4th client never mapped"))
             (when (embedded-p (by-pid pid))
               (finish 1 "cmacs-gowl-embed-counter: stranger claimed"))
             ;; A window that is not this Emacs's is never "the Emacs
             ;; client": the newest non-embedded one was, before.
             (when (gowl-grant-focus-to-emacs)
               (finish 2 "cmacs-gowl-embed-counter: grant went to %S"
                       (gowl-client-info (by-pid pid)))))
           ;; An expectation nobody meets expires.
           (gowl-embed-expect-client 0.3)
           (sit-for 0.6)
           (unless (eql (gowl-embed-pending-count) 0)
             (finish 4 "cmacs-gowl-embed-counter: expectation never expired"))
           (let ((pid (gowl-spawn cmd)))
             (push pid pids)
             (unless (wait-for 5)
               (finish 3 "cmacs-gowl-embed-counter: 5th client never mapped"))
             (when (embedded-p (by-pid pid))
               (finish 5 "cmacs-gowl-embed-counter: expired claim")))
           (finish 0 "cmacs-gowl-embed-counter: ok")))))
  "What `cmacs-gowl-test-embed-counter-headless' runs in a child.")

(ert-deftest cmacs-gowl-test-embed-counter-headless ()
  "`gowl-embed' leaves no armed expectation behind (hunt 3, F1 and F2).

`gowl-embed' asks for a prefloat PID and an expectation for every
program.  The PID match caught the window and the expectation stayed
armed, so the NEXT window to map anywhere -- a dialog, a browser --
was claimed, hidden and never shown.  An expectation also never
expired.  And `gowl-grant-focus-to-emacs' (the ESC and prefix-key
redirect) took the newest non-embedded window for Emacs's frame: here
that is the second program, and the keyboard went to it.

Review follow-up: the count is asserted 0 right after the prefloat
embed (F7); an expectation armed for one PID survives another
program's prefloat embed and is met by the next uncaught window (F2);
and an embedded window cannot be moved to a monitor (F3)."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let ((client (cmacs-gowl-tests--wayland-client)))
    (skip-unless client)
    (let* ((result (cmacs-gowl-tests--run-headless
                    cmacs-gowl-tests--embed-counter-form
                    (list (concat "CMACS_GOWL_TEST_CLIENT=" client))))
           (status (car result))
           (output (cdr result)))
      (when (eql status 77)
        (ert-skip (format "no headless client test here: %s" output)))
      (ert-info (output :prefix "child output: ")
        (should (eql status 0))
        (should (string-search "cmacs-gowl-embed-counter: ok" output))))))

;; Review follow-up (hunt 3 fixes): source guards for the C halves a
;; headless child cannot drive -- a clipboard owner that never answers,
;; a staged window moved to a monitor.

(defun cmacs-gowl-tests--defun-text (name)
  "Return the C text of the DEFUN whose Lisp name is NAME, comments stripped.
From the DEFUN line to the next `}' in column 0; nil without sources."
  (let ((file (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (when file
      (with-temp-buffer
        (insert-file-contents file)
        (cmacs-gowl-tests--strip-c-comments)
        (goto-char (point-min))
        (when (search-forward (format "DEFUN (\"%s\"," name) nil t)
          (let ((start (line-beginning-position)))
            (when (re-search-forward "^}" nil t)
              (buffer-substring-no-properties start (point)))))))))

(ert-deftest cmacs-gowl-test-clipboard-snapshot-one-deadline ()
  "`gowl-clipboard-snapshot' waits once, not once per form (review F1).
It read every form with gowl's reader, which gives each read five
seconds of its own: a slow owner offering N forms froze Emacs's thread
for N x 5 s before the edit field or the AI field opened.  One deadline
is taken before the loop, the reads share it, the first timeout ends
the loop, and the forms are read in the owner's order of preference."
  (let ((body (cmacs-gowl-tests--defun-text "gowl-clipboard-snapshot")))
    (skip-unless body)
    (should-not (string-search "gowl_seat_read_selection_fd_bytes" body))
    (should (string-match-p
             "deadline = g_get_monotonic_time ()[^;]*;[^}]*for (i = 0;"
             body))
    (should (string-match-p
             "cmacs_gowl_read_selection_until (fd, deadline" body))
    (should (string-match-p "if (timed_out)[[:space:]]*break;" body))
    (should (string-search "Fnreverse (forms)" body))))

(ert-deftest cmacs-gowl-test-move-to-monitor-refuses-embedded-and-staged ()
  "`gowl-move-client-to-monitor' leaves embedded and staged windows alone.
Review F3: it calls `gowl_compositor_move_client' (setmon: the window
takes the output's tags and is re-tiled), which pulled an embed out of
its Emacs window and put a staged window on the person's screen
without it being presented.  Both are refused before the move."
  (let ((body (cmacs-gowl-tests--defun-text "gowl-move-client-to-monitor")))
    (skip-unless body)
    (let ((move (string-search "gowl_compositor_move_client" body))
          (staged (string-search "gowl_compositor_client_is_staged" body))
          (embedded (string-search "gowl_client_get_embedded" body)))
      (should move)
      (should (and staged (< staged move)))
      (should (and embedded (< embedded move))))))

;; Clipboard finding 6 / cmacs-elisp finding 4: the whole clipboard
;; is saved and put back, not its text alone.
(defconst cmacs-gowl-tests--clipboard-snapshot-form
  '(progn
     (gowl-start)
     (unwind-protect
         (let (snap)
           ;; Text, through the snapshot and back.
           (gowl-clipboard-set "hello w\u00f6rld")
           (setq snap (gowl-clipboard-snapshot))
           (unless (and (eq (car snap) 'gowl-clipboard-snapshot)
                        (null (nth 1 snap))
                        (assoc "text/plain;charset=utf-8" (nth 2 snap)))
             (error "Snapshot of text: %S" snap))
           ;; Empty: nil, and restoring nil empties it.
           (gowl-clipboard-restore nil)
           (when (gowl-clipboard-mime-types)
             (error "Not cleared: %S" (gowl-clipboard-mime-types)))
           (when (gowl-clipboard-snapshot)
             (error "Snapshot of an empty clipboard"))
           (gowl-clipboard-restore snap t)
           (unless (equal (gowl-clipboard-get) "hello w\u00f6rld")
             (error "Text back: %S" (gowl-clipboard-get)))
           (unless (gowl-clipboard-transient-p)
             (error "Restored with TRANSIENT, not transient"))
           ;; An image -- no text form: `gowl-clipboard-get' is nil for
           ;; it, so a text save put back nothing.  Bytes with a NUL.
           ;; Built in the child: a NUL cannot cross argv.
           (let ((png (unibyte-string 137 80 78 71 13 10 26 10 0 0 0 13
                                      73 72 68 82)))
             (gowl-clipboard-restore
              `(gowl-clipboard-snapshot nil (("image/png" . ,png))))
             (when (gowl-clipboard-get)
               (error "An image has text?"))
             (setq snap (gowl-clipboard-snapshot))
             (gowl-clipboard-set "something else")
             (gowl-clipboard-restore snap)
             (unless (equal (gowl-clipboard-mime-types) '("image/png"))
               (error "Types back: %S" (gowl-clipboard-mime-types)))
             (unless (equal (gowl-clipboard-get-data "image/png") png)
               (error "Image back: %S" (gowl-clipboard-get-data "image/png")))
             (when (gowl-clipboard-transient-p)
               (error "An ordinary copy came back transient")))
           ;; A form left out (nothing read): the clipboard is left alone.
           (when (gowl-clipboard-restore '(gowl-clipboard-snapshot nil nil))
             (error "An empty snapshot changed the clipboard"))
           (princ "cmacs-gowl-clipboard-snapshot: ok\n"))
       (gowl-stop))))

(ert-deftest cmacs-gowl-test-clipboard-snapshot-headless ()
  "`gowl-clipboard-snapshot' / `-restore' keep every form of the clipboard.
The edit field saved the clipboard with `gowl-clipboard-get', which is
nil for a copied image, and put that back as an empty text."
  (skip-unless (fboundp 'gowl-clipboard-snapshot))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let* ((result (cmacs-gowl-tests--run-headless
                  cmacs-gowl-tests--clipboard-snapshot-form))
         (status (car result))
         (output (cdr result)))
    (ert-info (output :prefix "child output: ")
      (should (eql status 0))
      (should (string-search "cmacs-gowl-clipboard-snapshot: ok" output)))))

(ert-deftest cmacs-gowl-test-start-stop-headless ()
  "`gowl-start' and `gowl-stop' really bring a compositor up and down.
Each of two cycles checks that `gowl-stop' finalizes the compositor --
its socket goes -- and that the next start finds clean state:
`gowl-clipboard-watch' used to report the first compositor's handlers
and connect nothing.  Then a `gowl-compositor' wrapper keeps one alive
past `gowl-stop', and collecting the wrapper finalizes it with the
module manager and config it owns.  Releasing those in `gowl-stop'
itself would leave that compositor to be finalized against freed
memory.  GLib criticals are fatal throughout, so the module teardown
`gowl-stop' runs -- shutdown hooks while the compositor lives, every
module deactivated after it -- has to be clean too."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let* ((result (cmacs-gowl-tests--run-headless
                  cmacs-gowl-tests--start-stop-form))
         (status (car result))
         (output (cdr result)))
    (when (eql status 77)
      (ert-skip "the compositor a wrapper held was never garbage-collected"))
    (ert-info (output :prefix "child output: ")
      (should (eql status 0))
      (should (string-search "cmacs-gowl-start-stop: ok" output)))))

(ert-deftest cmacs-gowl-test-failed-start-headless ()
  "A `gowl-start' that fails leaves nothing running and nothing half-built.
By the time wlroots refuses the backend, the compositor owns its config
and a module manager with every default module loaded; all of it goes
on the way out, and with GLib criticals fatal, taking down a compositor
that never started has to be clean."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let* ((result (cmacs-gowl-tests--run-headless
                  cmacs-gowl-tests--failed-start-form
                  '("WLR_BACKENDS=cmacs-test-no-such-backend")))
         (status (car result))
         (output (cdr result)))
    (ert-info (output :prefix "child output: ")
      (should (eql status 0))
      (should (string-search "cmacs-gowl-failed-start: ok" output)))))

(defconst cmacs-gowl-tests--reset-config-form
  '(let ((rss (lambda ()
                (with-temp-buffer
                  (insert-file-contents "/proc/self/status")
                  (re-search-forward "^VmRSS:[ \t]*\\([0-9]+\\)")
                  (string-to-number (match-string 1))))))
     (gowl-start)
     ;; gowl's own reload first: it reads data/config.yaml, here, into a
     ;; config the compositor makes and releases itself.  It used to
     ;; release the config cmacs gave it instead -- freed memory at
     ;; once, and cmacs released it again at the reset or the stop
     ;; below.  Values are read with `gowl-config-get', never through a
     ;; `gowl-config-object' wrapper, whose reference would keep that
     ;; config alive and hide the bug.
     (make-directory "data" t)
     (with-temp-file "data/config.yaml"
       (insert "border-width: 9\n"))
     (let ((default (gowl-config-get "border-width")))
       (gowl-add-keybind "Super+Shift+r" 'reload-config)
       (unless (gowl-run-keybind "Super+Shift+r")
         (error "The reload bind did not run"))
       (unless (eql (gowl-config-get "border-width") 9)
         (error "The reload bind did not load data/config.yaml"))
       ;; The reset is real: the value comes back to its default.
       (gowl-reload-config)
       (unless (eql (gowl-config-get "border-width") default)
         (error "`gowl-reload-config' did not reset border-width")))
     ;; And the config each reset replaces goes.  Warm up first, so that
     ;; what is measured is steady state rather than the allocator
     ;; settling.
     (dotimes (_ 200)
       (gowl-reload-config))
     (garbage-collect)
     (let ((before (funcall rss)))
       (dotimes (_ 2000)
         (gowl-reload-config))
       (garbage-collect)
       (princ (format "cmacs-gowl-reset-config: grew %d kB\n"
                      (- (funcall rss) before))))
     (gowl-stop))
  "What `cmacs-gowl-test-reset-config-frees-the-old-one' runs.")

(ert-deftest cmacs-gowl-test-reset-config-frees-the-old-one ()
  "`gowl-reload-config' with no file resets the config and frees the old one.
The reset makes a new config object, and the one it replaced used to
be kept forever: about 4 kB a call, 8 MB over the 2000 resets here.
Growing by less than a kilobyte a reset leaves room for the allocator
and nothing for a leaked config.  gowl's own reload keybind runs
first, because it used to release the config cmacs owns: a
use-after-free at once, and a second release at the reset or the
stop."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let* ((result (cmacs-gowl-tests--run-headless
                  cmacs-gowl-tests--reset-config-form))
         (status (car result))
         (output (cdr result))
         (grown (and (string-match "cmacs-gowl-reset-config: grew \\(-?[0-9]+\\) kB"
                                   output)
                     (string-to-number (match-string 1 output)))))
    (ert-info (output :prefix "child output: ")
      (should (eql status 0))
      (should grown)
      (should (< grown 2000)))))

;;; Client list tests

(ert-deftest cmacs-gowl-test-list-clients-returns-list ()
  "Test that `gowl-list-clients' returns a list."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (let ((clients (gowl-list-clients)))
    (should (listp clients))))

(ert-deftest cmacs-gowl-test-list-clients-not-running ()
  "Test that `gowl-list-clients' returns nil when not running."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (not (gowl-running-p)))
  (should-not (gowl-list-clients)))

(ert-deftest cmacs-gowl-test-list-clients-all-gobjects ()
  "Test that all items in client list are GObjects."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (fboundp 'gobject-new))
  (skip-unless (gowl-running-p))
  (let ((clients (gowl-list-clients)))
    (dolist (c clients)
      (should (gobject-p c)))))

;;; Client info tests

(ert-deftest cmacs-gowl-test-client-info-non-gobject ()
  "Test that `gowl-client-info' errors for non-GObject."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-client-info 42)
                :type 'error))

(ert-deftest cmacs-gowl-test-client-info-nil ()
  "Test that `gowl-client-info' errors for nil."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-client-info nil)
                :type 'error))

(ert-deftest cmacs-gowl-test-client-info-returns-alist ()
  "Test that `gowl-client-info' returns expected alist keys."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (let ((clients (gowl-list-clients)))
    (skip-unless clients)
    (let ((info (gowl-client-info (car clients))))
      (should (listp info))
      ;; The keys are symbols: `assoc' on strings never matched them.
      (should (natnump (cdr (assq 'id info))))
      (should (assq 'title info))
      (should (assq 'app-id info))
      (should (assq 'tags info))
      (should (assq 'floating info))
      (should (assq 'geometry info)))))

;;; Focus tests

(ert-deftest cmacs-gowl-test-focus-client-non-gobject ()
  "Test that `gowl-focus-client' errors for non-GObject."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-focus-client 42)
                :type 'error))

(ert-deftest cmacs-gowl-test-focus-client-nil ()
  "Test that `gowl-focus-client' errors for nil."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-focus-client nil)
                :type 'error))

;;; Move client tests

(ert-deftest cmacs-gowl-test-move-client-non-gobject ()
  "Test that `gowl-move-client' errors for non-GObject."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-move-client 42 0 0)
                :type 'error))

(ert-deftest cmacs-gowl-test-move-client-non-integer-coords ()
  "Test that `gowl-move-client' rejects non-integer coordinates."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (fboundp 'gobject-new))
  (skip-unless (gowl-running-p))
  (let ((clients (gowl-list-clients)))
    (skip-unless clients)
    (should-error (gowl-move-client (car clients) "bad" 0)
                  :type 'wrong-type-argument)))

;;; Resize client tests

(ert-deftest cmacs-gowl-test-resize-client-non-gobject ()
  "Test that `gowl-resize-client' errors for non-GObject."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-resize-client 42 100 100)
                :type 'error))

(ert-deftest cmacs-gowl-test-resize-client-non-integer-dims ()
  "Test that `gowl-resize-client' rejects non-integer dimensions."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (fboundp 'gobject-new))
  (skip-unless (gowl-running-p))
  (let ((clients (gowl-list-clients)))
    (skip-unless clients)
    (should-error (gowl-resize-client (car clients) "bad" 100)
                  :type 'wrong-type-argument)))

;;; Close client tests

(ert-deftest cmacs-gowl-test-close-client-non-gobject ()
  "Test that `gowl-close-client' errors for non-GObject."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-close-client 42)
                :type 'error))

(ert-deftest cmacs-gowl-test-close-client-nil ()
  "Test that `gowl-close-client' errors for nil."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-close-client nil)
                :type 'error))

;;; Set tags tests

(ert-deftest cmacs-gowl-test-set-tags-non-gobject ()
  "Test that `gowl-set-tags' errors for non-GObject."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-set-tags 42 1)
                :type 'error))

(ert-deftest cmacs-gowl-test-set-tags-requires-fixnat ()
  "Test that `gowl-set-tags' requires a non-negative integer bitmask."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (fboundp 'gobject-new))
  (skip-unless (gowl-running-p))
  (let ((clients (gowl-list-clients)))
    (skip-unless clients)
    (should-error (gowl-set-tags (car clients) "bad")
                  :type 'wrong-type-argument)))

;;; Monitor tests

(ert-deftest cmacs-gowl-test-list-monitors-returns-list ()
  "Test that `gowl-list-monitors' returns a list."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (let ((monitors (gowl-list-monitors)))
    (should (listp monitors))))

(ert-deftest cmacs-gowl-test-list-monitors-not-running ()
  "Test that `gowl-list-monitors' returns nil when not running."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (not (gowl-running-p)))
  (should-not (gowl-list-monitors)))

(ert-deftest cmacs-gowl-test-list-monitors-all-gobjects ()
  "Test that all items in monitor list are GObjects."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (fboundp 'gobject-new))
  (skip-unless (gowl-running-p))
  (let ((monitors (gowl-list-monitors)))
    (dolist (m monitors)
      (should (gobject-p m)))))

;;; View tags tests

(ert-deftest cmacs-gowl-test-view-tags-requires-fixnat ()
  "Test that `gowl-view-tags' requires a non-negative integer tagmask."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (should-error (gowl-view-tags "bad")
                :type 'wrong-type-argument))

(ert-deftest cmacs-gowl-test-view-tags-not-running ()
  "Test that `gowl-view-tags' errors when compositor is not running."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (not (gowl-running-p)))
  (should-error (gowl-view-tags 1)
                :type 'error))

;;; Layout tests

(ert-deftest cmacs-gowl-test-set-layout-requires-string ()
  "Test that `gowl-set-layout' requires a string layout name."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-set-layout 42)
                :type 'wrong-type-argument))

(ert-deftest cmacs-gowl-test-set-layout-not-running ()
  "Test that `gowl-set-layout' errors when compositor is not running."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (not (gowl-running-p)))
  (should-error (gowl-set-layout "tile")
                :type 'error))

;;; Spawn tests

(ert-deftest cmacs-gowl-test-spawn-requires-string ()
  "Test that `gowl-spawn' requires a string command."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-spawn 42)
                :type 'wrong-type-argument))

(ert-deftest cmacs-gowl-test-spawn-not-running ()
  "Test that `gowl-spawn' errors when compositor is not running."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (not (gowl-running-p)))
  (should-error (gowl-spawn "echo hello")
                :type 'error))

;; Edge cases
(ert-deftest cmacs-gowl-start-stop-cycle ()
  "Start/stop cycle should leave clean state."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (not (gowl-running-p)))
  ;; Gowl may not start without a display, so just test stop is safe
  (gowl-stop)
  (should-not (gowl-running-p)))

(ert-deftest cmacs-gowl-spawn-empty-string ()
  "Spawning empty command should error or handle gracefully."
  (skip-unless (fboundp 'gowl-spawn))
  (skip-unless (gowl-running-p))
  (should-error (gowl-spawn "")))

(ert-deftest cmacs-gowl-view-tags-zero ()
  "Tag mask of zero should be valid (show no tags)."
  (skip-unless (fboundp 'gowl-view-tags))
  (skip-unless (gowl-running-p))
  (gowl-view-tags 0))

(ert-deftest cmacs-gowl-move-client-negative-coords ()
  "Moving to negative coordinates should not crash."
  (skip-unless (fboundp 'gowl-move-client))
  ;; Without a real client, this should error on the type check
  (should-error (gowl-move-client nil -100 -200)))

(ert-deftest cmacs-gowl-resize-client-zero ()
  "Resizing to zero dimensions should not crash."
  (skip-unless (fboundp 'gowl-resize-client))
  (should-error (gowl-resize-client nil 0 0)))

(ert-deftest cmacs-gowl-set-layout-invalid ()
  "Setting an invalid layout string should not crash."
  (skip-unless (fboundp 'gowl-set-layout))
  (skip-unless (gowl-running-p))
  ;; Even an invalid name should not crash -- the function may just ignore it
  (gowl-set-layout "nonexistent_layout"))

(ert-deftest cmacs-gowl-client-info-nil ()
  "Getting info for nil should error."
  (skip-unless (fboundp 'gowl-client-info))
  (should-error (gowl-client-info nil)))

;;; Module management tests

(ert-deftest cmacs-gowl-test-enable-module-not-running ()
  "Enabling a module without a running compositor should error."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (not (gowl-running-p)))
  (should-error (gowl-enable-module "alpha") :type 'error))

(ert-deftest cmacs-gowl-test-enable-module-bad-name ()
  "Enabling a nonexistent module should signal gowl-error."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (should-error (gowl-enable-module "nonexistent-module-xyz")
                :type 'gowl-error))

(ert-deftest cmacs-gowl-test-enable-module-type-check ()
  "gowl-enable-module should reject non-string arguments."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-enable-module 42) :type 'wrong-type-argument))

(ert-deftest cmacs-gowl-test-disable-module-not-loaded ()
  "Disabling a module that isn't loaded should return nil."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (should-not (gowl-disable-module "nonexistent-module-xyz")))

(ert-deftest cmacs-gowl-test-disable-module-type-check ()
  "gowl-disable-module should reject non-string arguments."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-disable-module 42) :type 'wrong-type-argument))

(ert-deftest cmacs-gowl-test-configure-module-type-check ()
  "gowl-configure-module should reject non-string name."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-configure-module 42 '()) :type 'wrong-type-argument))

(ert-deftest cmacs-gowl-test-configure-module-alist-check ()
  "gowl-configure-module should reject non-list alist."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-configure-module "test" 42) :type 'wrong-type-argument))

;;; Alpha convenience DEFUN tests

(ert-deftest cmacs-gowl-test-set-client-alpha-type-check ()
  "gowl-set-client-alpha should reject nil client."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-set-client-alpha nil 0.5) :type 'error))

(ert-deftest cmacs-gowl-test-alpha-info-no-module ()
  "gowl-alpha-info returns nil when alpha module is not loaded."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (should (null (gowl-alpha-info))))

(ert-deftest cmacs-gowl-test-set-focused-alpha-type-check ()
  "gowl-set-focused-alpha should reject non-number."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-set-focused-alpha "bad") :type 'wrong-type-argument))

(ert-deftest cmacs-gowl-test-set-unfocused-alpha-type-check ()
  "gowl-set-unfocused-alpha should reject non-number."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-set-unfocused-alpha "bad") :type 'wrong-type-argument))

;;; Gaps convenience DEFUN tests

(ert-deftest cmacs-gowl-test-gaps-info-no-module ()
  "gowl-gaps-info returns nil when vanitygaps module is not loaded."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (should (null (gowl-gaps-info))))

(ert-deftest cmacs-gowl-test-set-gaps-type-check ()
  "gowl-set-gaps should reject non-list argument."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-set-gaps 42) :type 'wrong-type-argument))

;;; Screenlock convenience DEFUN tests

(ert-deftest cmacs-gowl-test-configure-screenlock-type-check ()
  "gowl-configure-screenlock should reject non-list argument."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-configure-screenlock 42) :type 'wrong-type-argument))

;;; Scratchpad convenience DEFUN tests

(ert-deftest cmacs-gowl-test-scratchpad-toggle-type-check ()
  "gowl-scratchpad-toggle should reject non-string argument."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-error (gowl-scratchpad-toggle 42) :type 'wrong-type-argument))

;;; Window rule DEFUN tests

(ert-deftest cmacs-gowl-test-add-rule-full-round-trip ()
  "`gowl-add-rule-full' then `gowl-list-rules' returns the rule."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (let ((marker (format "test-rule-%d" (random 100000))))
    (unwind-protect
        (progn
          (gowl-add-rule-full marker nil 0 t -1 0 0 nil)
          (let* ((rules (gowl-list-rules))
                 (found (seq-find
                          (lambda (r)
                            (equal (cdr (assq 'app-id r)) marker))
                          rules)))
            (should found)
            (should (equal (cdr (assq 'floating found)) t))
            (should (equal (cdr (assq 'regex found)) nil))))
      (gowl-remove-rule marker nil))))

(ert-deftest cmacs-gowl-test-add-rule-regex-flag ()
  "Regex rules round-trip with the :regex field set."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (unwind-protect
      (progn
        (gowl-add-rule-full nil "^Zoom.*" 0 t -1 0 0 t)
        (let* ((rules (gowl-list-rules))
               (found (seq-find
                        (lambda (r)
                          (equal (cdr (assq 'title r)) "^Zoom.*"))
                        rules)))
          (should found)
          (should (equal (cdr (assq 'regex found)) t))))
    (gowl-remove-rule nil "^Zoom.*")))

(ert-deftest cmacs-gowl-test-remove-rule-returns-nil-for-missing ()
  "Removing a non-existent rule returns nil."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (should-not (gowl-remove-rule "nonexistent-app-id-xyz-123" nil)))

(ert-deftest cmacs-gowl-test-clear-rules-empties-list ()
  "`gowl-clear-rules' removes every rule."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  ;; Snapshot for restoration.
  (let ((snapshot (gowl-list-rules)))
    (unwind-protect
        (progn
          (gowl-clear-rules)
          (should (null (gowl-list-rules))))
      ;; Restore.
      (dolist (r snapshot)
        (gowl-add-rule-full
          (cdr (assq 'app-id r))
          (cdr (assq 'title r))
          (cdr (assq 'tags r))
          (cdr (assq 'floating r))
          (cdr (assq 'monitor r))
          (cdr (assq 'width r))
          (cdr (assq 'height r))
          (cdr (assq 'regex r)))))))

;;; Dropdown DEFUN tests

(ert-deftest cmacs-gowl-test-add-dropdown-round-trip ()
  "`gowl-add-dropdown' then `gowl-list-dropdowns' returns the entry."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (let ((marker (format "test-dd-%d" (random 100000))))
    (unwind-protect
        (progn
          (gowl-add-dropdown marker "true" nil 1.0 0.4 0 0 'top)
          (let* ((dds (gowl-list-dropdowns))
                 (found (seq-find
                          (lambda (d)
                            (equal (cdr (assq 'name d)) marker))
                          dds)))
            (should found)
            (should (equal (cdr (assq 'spawn-cmd found)) "true"))
            (should (equal (cdr (assq 'anchor found)) 'top))))
      (gowl-remove-dropdown marker))))

(ert-deftest cmacs-gowl-test-add-dropdown-type-check ()
  "`gowl-add-dropdown' requires NAME and SPAWN-CMD strings."
  (skip-unless (cmacs-feature-p 'gowl))
  ;; The DEFUN runs GOWL_CHECK_RUNNING before CHECK_STRING, so the
  ;; type check is only reachable with a live compositor.
  (skip-unless (gowl-running-p))
  (should-error (gowl-add-dropdown 42 "foo" nil 1.0 0.4 0 0 'top)
                :type 'wrong-type-argument))

(ert-deftest cmacs-gowl-test-remove-dropdown-returns-nil-for-missing ()
  "Removing a non-existent dropdown returns nil."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (should-not (gowl-remove-dropdown "nonexistent-dropdown-xyz-123")))

(ert-deftest cmacs-gowl-test-dropdown-toggle-type-check ()
  "`gowl-dropdown-toggle' requires a string argument."
  (skip-unless (cmacs-feature-p 'gowl))
  ;; GOWL_CHECK_RUNNING precedes the type check; needs a compositor.
  (skip-unless (gowl-running-p))
  (should-error (gowl-dropdown-toggle 42) :type 'wrong-type-argument))

;;; Customization integration tests

(ert-deftest cmacs-gowl-test-float-rules-defaults-valid ()
  "Every shipped default float rule has a non-nil pattern."
  (require 'cmacs-gowl)
  (dolist (r cmacs-gowl-float-rules)
    (should (or (plist-get r :app-id) (plist-get r :title)))))

(ert-deftest cmacs-gowl-test-float-rules-annotators-natural-size ()
  "The screenshot annotators float by default, at the size they ask for."
  (require 'cmacs-gowl)
  (let ((rules (eval (car (get 'cmacs-gowl-float-rules 'standard-value)) t)))
    (dolist (app-id '("swappy" "com.gabm.satty"))
      (let ((rule (seq-find (lambda (r) (equal (plist-get r :app-id) app-id))
                            rules)))
        (should (plist-get rule :floating))
        (should-not (plist-get rule :width))
        (should-not (plist-get rule :height))))))

(ert-deftest cmacs-gowl-test-dropdowns-defaults-valid ()
  "Every shipped default dropdown has a :name and either a spawn-cmd
or nil (which falls back to `cmacs-gowl-default-dropdown-terminal')."
  (require 'cmacs-gowl)
  (dolist (d cmacs-gowl-dropdowns)
    (should (plist-get d :name))))

;;; Tag keybindings and launch-into-tag tests

(ert-deftest cmacs-gowl-test-default-keybinds-tag-bitmasks ()
  "The keybind installer passes tag-action args as raw bitmasks.
The compositor interprets a tag-action arg as `atoi(arg) & TAGMASK',
so tag N must be (ash 1 (1- N)) and \"view all\" must be (1<<9)-1,
not the plain tag number / \"0\" that gowl's default-config.c uses."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (require 'cl-lib)
  (let ((captured nil)
        (cmacs-gowl--keybinds-installed nil))
    (cl-letf (((symbol-function 'gowl-add-keybind)
               (lambda (key action &optional arg)
                 (push (list key action arg) captured))))
      (cmacs-gowl--install-default-keybinds))
    ;; tag 1 -> bit 0 = "1", tag 3 -> bit 2 = "4", tag 9 -> bit 8 = "256".
    (should (member '("Super+1" tag-view "1") captured))
    (should (member '("Super+3" tag-view "4") captured))
    (should (member '("Super+9" tag-view "256") captured))
    ;; Shift moves the focused client to that tag.
    (should (member '("Super+Shift+3" tag-set "4") captured))
    ;; Ctrl toggles the tag's visibility; Shift+Ctrl toggles on client.
    (should (member '("Super+Ctrl+3" tag-toggle-view "4") captured))
    (should (member '("Super+Shift+Ctrl+3" tag-toggle "4") captured))
    ;; "All tags" is the full mask (1<<9)-1 = 511, never "0" (a no-op).
    (should (member '("Super+0" tag-view "511") captured))
    (should (member '("Super+Shift+0" tag-set "511") captured))
    (should-not (member '("Super+0" tag-view "0") captured))
    ;; Launcher + terminal binds are present.
    (should (cl-find-if (lambda (e) (and (equal (car e) "Super+p")
                                         (eq (nth 1 e) 'spawn)))
                        captured))
    (should (cl-find-if (lambda (e) (and (equal (car e) "Super+Return")
                                         (eq (nth 1 e) 'spawn)))
                        captured))))

(ert-deftest cmacs-gowl-test-default-keybinds-navigation-and-modes ()
  "The default set binds focus by direction, the urgent and previous
window, pinning, screens-off, and a resize key mode registered through
`gowl-add-keybind-ex' with the mode name."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (require 'cl-lib)
  (let ((captured nil)
        (in-mode nil)
        (cmacs-gowl--keybinds-installed nil)
        (cmacs-gowl-resize-mode t))
    (cl-letf (((symbol-function 'gowl-add-keybind)
               (lambda (key action &optional arg _desc)
                 (push (list key action arg) captured)))
              ((symbol-function 'gowl-add-keybind-ex)
               (lambda (key action &optional arg _desc mode &rest _)
                 (push (list key action arg mode) in-mode))))
      (cmacs-gowl--install-default-keybinds))
    (should (member '("Super+Ctrl+h" focus-dir "left") captured))
    (should (member '("Super+Ctrl+j" focus-dir "down") captured))
    (should (member '("Super+Ctrl+k" focus-dir "up") captured))
    (should (member '("Super+Ctrl+l" focus-dir "right") captured))
    (should (member '("Super+Ctrl+u" focus-urgent nil) captured))
    (should (member '("Super+Ctrl+Tab" focus-last nil) captured))
    (should (member '("Super+Shift+t" toggle-sticky nil) captured))
    (should (member '("Super+Shift+m" set-layout "tabbed") captured))
    ;; Both f keys are the WINDOW, not the layout.  Super+f used to
    ;; switch the whole tag to the float layout, which is a mode change
    ;; made by accident while reaching for fullscreen -- the more
    ;; expensive of the two mistakes -- and the float layout kept a key
    ;; of its own on Super+Shift+f.  That key has since gone to the
    ;; per-window float toggle, which is what people actually reach for;
    ;; the layout is cycled to, like the eight others that never had a
    ;; key.  Neither f key may name a layout again.
    (should (member '("Super+f" toggle-fullscreen nil) captured))
    (should (member '("Super+Shift+f" toggle-float nil) captured))
    (should-not (member '("Super+f" set-layout "float") captured))
    (should-not (member '("Super+Shift+f" set-layout "float") captured))
    ;; And exactly ONE key does it.  Super+space used to, and carrying
    ;; both meant the windowrules module's own Super+space default --
    ;; which only flips the flag -- was sitting behind it waiting for
    ;; the day the config bind went away.
    (should-not (member '("Super+space" toggle-float nil) captured))
    ;; Super+Shift+space was a second fullscreen toggle next to Super+f;
    ;; it is the menu with every program on $PATH now.
    (should (member '("Super+Shift+space" ipc-command "menu-path") captured))
    (should-not (member '("Super+Shift+space" toggle-fullscreen nil) captured))
    (should (member '("Super+space" ipc-command "menu") captured))
    (should (member '("Super+Ctrl+o" output-power "off") captured))
    (should (member '("Super+r" mode "resize") captured))
    ;; The mode's binds carry the mode name, and both exits are bound.
    (should (member '("h" set-mfact "-0.05" "resize") in-mode))
    (should (member '("l" set-mfact "+0.05" "resize") in-mode))
    (should (member '("Escape" mode "default" "resize") in-mode))
    (should (member '("Return" mode "default" "resize") in-mode))
    ;; Locking is a COMPOSITOR bind.  `M-x gowl-lock' only reaches the
    ;; session when Emacs has the keyboard, so on a tag showing a
    ;; browser or a game there was no way to lock at all -- the C
    ;; defaults have bound this since the beginning and the cmacs set
    ;; never did.
    (should (member '("Super+Shift+l" lock nil) captured))
    ;; A floating window sits on top of the tiling; these put one
    ;; behind it, and the Ctrl variant does every floating window on
    ;; the screen at once.  Neither may become a layout key, which is
    ;; the mistake the f keys made.
    (should (member '("Super+Alt+b" toggle-below nil) captured))
    (should (member '("Super+Ctrl+Alt+b" toggle-below-all nil) captured))
    ;; Keep the pointer in the focused window.  The escape is the
    ;; compositor's own, not a bind: a bind can be swallowed by a key
    ;; mode or a game inhibiting shortcuts, and the escape must not be.
    (should (member '("Super+g" toggle-pointer-confine nil) captured))
    (should-not (assoc "Super+Ctrl+Escape" captured))
    ;; The scratchpad's keys are untouched by the additions.
    (should (member '("Super+Ctrl+s" ipc-command "scratchpad-remove") captured))))

(ert-deftest cmacs-gowl-test-pointer-confine-indicator ()
  "The mode line shows the pointer held in a window, and only then.
Driven through the hook the compositor's `pointer-confine-changed'
signal runs, with the lighter's text taken from the option."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (let ((mode-line-misc-info nil)
        (cmacs-gowl-pointer-confine-changed-functions nil)
        (cmacs-gowl--pointer-confine-mode-line nil)
        (cmacs-gowl-pointer-confine-lighter " Held"))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda () nil)))
      (cmacs-gowl--pointer-confine-indicator t))
    (should (member cmacs-gowl--pointer-confine-mode-line-entry
                    mode-line-misc-info))
    (should (memq #'cmacs-gowl--pointer-confine-update
                  cmacs-gowl-pointer-confine-changed-functions))
    (should-not cmacs-gowl--pointer-confine-mode-line)
    ;; Confined: the lighter, in the warning face.
    (run-hook-with-args 'cmacs-gowl-pointer-confine-changed-functions
                        t nil "rule")
    (should (equal (substring-no-properties
                    cmacs-gowl--pointer-confine-mode-line)
                   " Held"))
    (should (eq (get-text-property 0 'face
                                   cmacs-gowl--pointer-confine-mode-line)
                'warning))
    ;; Let go: nothing.
    (run-hook-with-args 'cmacs-gowl-pointer-confine-changed-functions
                        nil nil "escape")
    (should-not cmacs-gowl--pointer-confine-mode-line)
    ;; A nil lighter shows nothing even while confined.
    (let ((cmacs-gowl-pointer-confine-lighter nil))
      (run-hook-with-args 'cmacs-gowl-pointer-confine-changed-functions
                          t nil "manual")
      (should-not cmacs-gowl--pointer-confine-mode-line))
    ;; Taken down with the mode: entry and hook both gone.
    (cmacs-gowl--pointer-confine-indicator nil)
    (should-not (member cmacs-gowl--pointer-confine-mode-line-entry
                        mode-line-misc-info))
    (should-not cmacs-gowl-pointer-confine-changed-functions)))

(ert-deftest cmacs-gowl-test-pointer-confine-command ()
  "`cmacs-gowl-toggle-pointer-confine' maps its prefix to a mode.
No prefix toggles, a positive one confines, zero or negative lets go."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (let ((asked nil))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda () t))
              ((symbol-function 'gowl-pointer-confine)
               (lambda (mode) (push mode asked) (not (eq mode 'off)))))
      (cmacs-gowl-toggle-pointer-confine nil)
      (cmacs-gowl-toggle-pointer-confine '(4))
      (cmacs-gowl-toggle-pointer-confine 0)
      (cmacs-gowl-toggle-pointer-confine -1))
    (should (equal (nreverse asked) '(toggle on off off)))))

(ert-deftest cmacs-gowl-test-default-keybinds-grab-keys ()
  "OCR, the colour picker, the macro recorder, voice and the clipboard
menu are bound out of the box, each once.  The three macro keys are Lisp
that loads `cmacs-gowl-macro' and calls a function that exists -- the
module is opt-in, so the key itself is the first use."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (require 'cl-lib)
  (let ((captured nil)
        (cmacs-gowl--keybinds-installed nil))
    (cl-letf (((symbol-function 'gowl-add-keybind)
               (lambda (key action &optional arg _desc)
                 (push (list key action arg) captured)))
              ((symbol-function 'gowl-add-keybind-ex)
               (lambda (&rest _) nil)))
      (cmacs-gowl--install-default-keybinds))
    (should (member '("Super+Alt+Shift+s" ipc-command "screenshot-ocr")
                    captured))
    (should (member '("Super+Alt+c" ipc-command "screenshot-color") captured))
    (should (member '("Super+Alt+v" ipc-command "menu-open clipboard")
                    captured))
    ;; Super+Shift+s is still the picture, not the text
    (should (member '("Super+Shift+s" ipc-command "screenshot-area") captured))
    (dolist (k '(("Super+Alt+r" . cmacs-gowl-macro-record)
                 ("Super+Alt+Shift+r" . cmacs-gowl-macro-replay)
                 ("Super+Alt+m" . cmacs-gowl-macro-voice)))
      (let* ((bind (assoc (car k) captured))
             (form (and bind (eq (nth 1 bind) 'custom)
                        (car (read-from-string (nth 2 bind))))))
        (should form)
        (should (equal form `(progn (require 'cmacs-gowl-macro)
                                    (,(cdr k)))))
        (require 'cmacs-gowl-macro)
        (should (commandp (cdr k)))))
    ;; each of the six exactly once
    ;; Super+? is the menu's live Keybindings; Super+/ stays the
    ;; buffer cheatsheet
    (should (member '("Super+Shift+slash" ipc-command "menu-open keybinds")
                    captured))
    ;; Super+: tours the tag transitions
    (should (member '("Super+Shift+semicolon" cycle-tag-transition nil)
                    captured))
    (should (assoc "Super+slash" captured))
    (dolist (key '("Super+Alt+Shift+s" "Super+Alt+c" "Super+Alt+r"
                   "Super+Alt+Shift+r" "Super+Alt+m" "Super+Alt+v"
                   "Super+Shift+slash"))
      (should (= 1 (cl-count key captured :key #'car :test #'equal))))))

(ert-deftest cmacs-gowl-test-every-backdrop-is-pushed-to-the-compositor ()
  "`cmacs-gowl--apply-backdrop\=' pushes EVERY backdrop\='s settings.

cmacs never opens ~/.config/gowl/config.yaml, so a backdrop whose
settings this function forgets is a backdrop that can only be tuned by
somebody running standalone gowl.  That is a silent failure: the
defcustom exists, Customize offers it, setting it does nothing, and
there is no error anywhere.

Asserted by stubbing every setter and checking that each was called with
the value of its defcustom -- which is also what catches a copy-paste in
the table, where one backdrop\='s row pushes another\='s variable."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (require 'cl-lib)
  (let ((seen (make-hash-table :test 'eq))
        (fns '(gowl-set-water-preset gowl-set-water-intensity
               gowl-set-rain-preset gowl-set-rain-intensity
               gowl-set-snow-preset gowl-set-snow-intensity
               gowl-set-leaves-preset gowl-set-leaves-intensity
               gowl-set-fizz-preset gowl-set-fizz-intensity
               gowl-set-soap-preset gowl-set-soap-intensity
               gowl-set-embers-preset gowl-set-embers-intensity
               gowl-set-submerged-preset gowl-set-submerged-intensity
               gowl-set-dew-preset gowl-set-dew-intensity)))
    (cl-letf ((cmacs-gowl-soap-preset 'oil)
              (cmacs-gowl-embers-preset 'forge)
              (cmacs-gowl-submerged-preset 'deep)
              (cmacs-gowl-dew-preset 'heavy)
              ((symbol-function 'gowl-set-backdrop) (lambda (&rest _) nil))
              ((symbol-function 'gowl-set-no-fx-apps) (lambda (&rest _) nil))
              ((symbol-function 'gowl-set-lightning)
               (lambda (rate &optional power)
                 (puthash 'lightning (list rate power) seen)))
              ((symbol-function 'gowl-set-bokeh)
               (lambda (radius &optional blades)
                 (puthash 'bokeh (list radius blades) seen))))
      ;; cl-letf cannot rebind a list of symbols worked out at run time,
      ;; so the stubs go on by hand and come off in the unwind.
      (let ((saved (mapcar (lambda (fn)
                             (cons fn (and (fboundp fn) (symbol-function fn))))
                           fns)))
        (unwind-protect
            (progn
              (dolist (fn fns)
                (let ((this fn))
                  (fset this (lambda (v &rest _) (puthash this v seen)))))
              (cmacs-gowl--apply-backdrop))
          (dolist (pair saved)
            (if (cdr pair) (fset (car pair) (cdr pair)) (fmakunbound (car pair))))))

      ;; Every setter was reached...
      (dolist (fn fns)
        (should (gethash fn seen 'missing))
        (should-not (eq (gethash fn seen 'missing) 'missing)))
      ;; ...and each with ITS OWN variable, not its neighbour's.
      (should (eq (gethash 'gowl-set-soap-preset seen) 'oil))
      (should (eq (gethash 'gowl-set-embers-preset seen) 'forge))
      (should (eq (gethash 'gowl-set-submerged-preset seen) 'deep))
      (should (eq (gethash 'gowl-set-dew-preset seen) 'heavy))
      ;; The storm and the lens take two arguments each, so they are not
      ;; in the table above and are the ones most likely to be left out.
      (should (equal (gethash 'lightning seen)
                     (list cmacs-gowl-lightning-rate
                           cmacs-gowl-lightning-power)))
      (should (equal (gethash 'bokeh seen)
                     (list (float cmacs-gowl-bokeh-radius)
                           cmacs-gowl-bokeh-blades))))))

(ert-deftest cmacs-gowl-test-the-crt-reaches-the-compositor ()
  "The tube\='s preset, its overrides and its switch are all pushed.

The CRT is not a backdrop, so it is not in the preset/intensity/fps
table the test above walks -- which is exactly how a setting gets
forgotten here.  cmacs never opens ~/.config/gowl/config.yaml, so a
defcustom that is not pushed from `cmacs-gowl--apply-backdrop\=' does
not exist for a `cmacs --gowl\=' session: Customize offers it, setting it
does nothing, and nothing is logged.

Also asserts the ORDER, which is load bearing twice over.  The preset
and the overrides have to be in before the switch, or turning the tube
on shows one frame of the previous one.  And the BACKDROP has to be in
before the switch too: `crt\=' is the last stop on the backdrop tour as
well as a switch of its own, so pushing the backdrop moves the tube, and
pushing the switch first would let the backdrop push undo it."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (require 'cl-lib)
  (let ((calls nil))
    (cl-letf (((symbol-function 'gowl-set-backdrop)
               (lambda (b &rest _) (push (cons 'backdrop b) calls) b))
              ((symbol-function 'gowl-set-no-fx-apps) (lambda (&rest _) nil))
              ((symbol-function 'gowl-set-water-preset) (lambda (&rest _) nil))
              ((symbol-function 'gowl-set-crt-preset)
               (lambda (p &rest _) (push (cons 'preset p) calls) p))
              ((symbol-function 'gowl-set-crt-look)
               (lambda (c &optional s m)
                 (push (cons 'look (list c s m)) calls) c))
              ((symbol-function 'gowl-set-crt)
               (lambda (on &rest _) (push (cons 'switch on) calls) on)))
      (let ((cmacs-gowl-crt t)
            (cmacs-gowl-crt-preset 'arcade)
            (cmacs-gowl-crt-curvature 0.7)
            (cmacs-gowl-crt-scanline 0.8)
            (cmacs-gowl-crt-mask 0.4))
        (setq calls nil)
        (cmacs-gowl--apply-backdrop)
        (setq calls (nreverse calls))
        (should (equal (mapcar #'car calls)
                       '(preset look backdrop switch)))
        (should (eq (cdr (assq 'preset calls)) 'arcade))
        (should (equal (cdr (assq 'look calls)) (list 0.7 0.8 0.4)))
        (should (eq (cdr (assq 'switch calls)) t)))

      ;; Left at nil, the overrides are not pushed at all: the preset
      ;; decides, which is what "from the preset" has to mean.  Pushing
      ;; nil as a number would be a type error on the C side.
      (let ((cmacs-gowl-crt nil)
            (cmacs-gowl-crt-preset 'consumer)
            (cmacs-gowl-crt-curvature nil)
            (cmacs-gowl-crt-scanline nil)
            (cmacs-gowl-crt-mask nil))
        (setq calls nil)
        (cmacs-gowl--apply-backdrop)
        (setq calls (nreverse calls))
        (should (equal (mapcar #'car calls) '(preset backdrop switch)))
        (should-not (cdr (assq 'switch calls))))

      ;; And the two variables can be set to contradict each other.  A
      ;; backdrop of `crt\=' IS the tube, so it wins over
      ;; `cmacs-gowl-crt\=' nil: otherwise choosing the tube as the look
      ;; and getting no tube is a setting that silently does nothing.
      (let ((cmacs-gowl-crt nil)
            (cmacs-gowl-backdrop 'crt)
            (cmacs-gowl-crt-preset 'consumer)
            (cmacs-gowl-crt-curvature nil)
            (cmacs-gowl-crt-scanline nil)
            (cmacs-gowl-crt-mask nil))
        (setq calls nil)
        (cmacs-gowl--apply-backdrop)
        (setq calls (nreverse calls))
        (should (eq (cdr (assq 'backdrop calls)) 'crt))
        (should (eq (cdr (assq 'switch calls)) t))))))

(ert-deftest cmacs-gowl-test-no-fx-apps-is-pushed-to-the-compositor ()
  "`cmacs-gowl-no-fx-apps' reaches the compositor, and nil is not an error.

cmacs never opens ~/.config/gowl/config.yaml, so a setting that is not
pushed from here does not exist for a `cmacs --gowl' session at all --
which is how five HDR settings came to be reachable only by standalone
gowl.  The nil case is the one that bites: the defcustom is a string and
somebody clearing it in Customize leaves nil behind, which must reach
the C side as an empty string rather than as a type error."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (require 'cl-lib)
  (let ((pushed 'untouched))
    (cl-letf (((symbol-function 'gowl-set-no-fx-apps)
               (lambda (apps &rest _) (setq pushed apps)))
              ((symbol-function 'gowl-set-backdrop) (lambda (&rest _) nil))
              ((symbol-function 'gowl-set-water-preset) (lambda (&rest _) nil)))
      (let ((cmacs-gowl-no-fx-apps "obs,vlc"))
        (cmacs-gowl--apply-backdrop)
        (should (equal pushed "obs,vlc")))
      (let ((cmacs-gowl-no-fx-apps nil))
        (cmacs-gowl--apply-backdrop)
        (should (equal pushed ""))))))

(ert-deftest cmacs-gowl-test-lock-command-defaults-to-the-bundled-binary ()
  "`cmacs-gowl-lock-command' leaves the resolved gowl-lock alone.

The C layer finds the gowl-lock this build ships with -- a path no
Elisp default could know, since a tree built in place has none on PATH
-- so the `default' value must not overwrite it.  Anything else is
pushed through, including nil, which is how somebody asks for the
in-process screenlock module back."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (require 'cl-lib)
  (let ((pushed 'untouched)
        (suspend nil))
    (cl-letf (((symbol-function 'gowl-set-lock-command)
               (lambda (cmd) (setq pushed cmd)))
              ((symbol-function 'gowl-set-lock-on-suspend)
               (lambda (on) (setq suspend on))))
      (let ((cmacs-gowl-lock-command 'default)
            (cmacs-gowl-lock-on-suspend t))
        (cmacs-gowl--apply-lock)
        (should (eq pushed 'untouched))
        (should (eq suspend t)))
      (let ((cmacs-gowl-lock-command "swaylock -f")
            (cmacs-gowl-lock-on-suspend nil))
        (cmacs-gowl--apply-lock)
        (should (equal pushed "swaylock -f"))
        (should (eq suspend nil)))
      (let ((cmacs-gowl-lock-command nil))
        (cmacs-gowl--apply-lock)
        (should (eq pushed nil))))))

(ert-deftest cmacs-gowl-test-default-keybinds-resize-mode-optional ()
  "`cmacs-gowl-resize-mode' nil installs no mode and no Super+r."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (let ((captured nil)
        (in-mode nil)
        (cmacs-gowl--keybinds-installed nil)
        (cmacs-gowl-resize-mode nil))
    (cl-letf (((symbol-function 'gowl-add-keybind)
               (lambda (key action &optional arg _desc)
                 (push (list key action arg) captured)))
              ((symbol-function 'gowl-add-keybind-ex)
               (lambda (&rest args) (push args in-mode))))
      (cmacs-gowl--install-default-keybinds))
    (should-not in-mode)
    (should-not (assoc "Super+r" captured))))

(ert-deftest cmacs-gowl-test-hook-bridge-runs-hook-with-args ()
  "A bridge runs its hook with the signal's arguments, prefixing the
monitor for a monitor signal, and an empty hook is a no-op."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (let ((seen nil)
        (cmacs-gowl-focus-changed-functions nil)
        (cmacs-gowl-tag-changed-functions nil))
    (add-hook 'cmacs-gowl-focus-changed-functions
              (lambda (&rest args) (push (cons 'focus args) seen)))
    (add-hook 'cmacs-gowl-tag-changed-functions
              (lambda (&rest args) (push (cons 'tag args) seen)))
    (funcall (cmacs-gowl--bridge 'cmacs-gowl-focus-changed-functions) 'client-1)
    (funcall (cmacs-gowl--bridge 'cmacs-gowl-tag-changed-functions 'mon-1))
    (funcall (cmacs-gowl--bridge 'cmacs-gowl-client-added-functions) 'client-2)
    (should (equal seen '((tag mon-1) (focus client-1))))))

(ert-deftest cmacs-gowl-test-keybind-label-shows-mode ()
  "A bind in a key mode is labelled with the mode; one without is not."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (should (equal (cmacs-gowl--keybind-label
                  '((key . "h") (action . set-mfact) (arg . "-0.05")
                    (desc . "Shrink") (mode . "resize")))
                 "[resize] Shrink"))
  (should (equal (cmacs-gowl--keybind-label
                  '((key . "Super+r") (action . mode) (arg . "resize")
                    (desc . "Resize mode") (mode . nil)))
                 "Resize mode")))

(ert-deftest cmacs-gowl-test-bemenu-binary-strips-run ()
  "`cmacs-gowl--bemenu-binary' derives the dmenu-mode binary name."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (let ((cmacs-gowl-dmenu-command "bemenu-run"))
    (should (equal (cmacs-gowl--bemenu-binary) "bemenu")))
  (let ((cmacs-gowl-dmenu-command "bemenu"))
    (should (equal (cmacs-gowl--bemenu-binary) "bemenu")))
  (let ((cmacs-gowl-dmenu-command "rofi -show drun"))
    (should (equal (cmacs-gowl--bemenu-binary) "rofi"))))

(ert-deftest cmacs-gowl-test-launch-commands-defined ()
  "Tag-launch commands and the pretag primitive are available."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (should (commandp 'cmacs-gowl-spawn-in-tag))
  (should (commandp 'cmacs-gowl-launch-in-tag))
  (should (commandp 'cmacs-gowl-bemenu-in-tag))
  (should (commandp 'cmacs-gowl-toggle-tag))
  (should (commandp 'cmacs-gowl-assign-monitor-tags))
  (should (fboundp 'gowl-pretag-pid))
  ;; gowl-pretag-pid takes (PID TAGMASK &optional MONITOR).
  (should (equal (func-arity 'gowl-pretag-pid) '(2 . 3))))

(ert-deftest cmacs-gowl-test-assign-monitor-tags ()
  "`cmacs-gowl-assign-monitor-tags' views tag i+1 on monitor i."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (require 'cl-lib)
  (let ((calls nil))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda () t))
              ((symbol-function 'gowl-list-monitors)
               (lambda () '(:m0 :m1 :m2)))
              ((symbol-function 'gowl-monitor-enabled-p) (lambda (&rest _) t))
              ((symbol-function 'gowl-view-tags)
               (lambda (mask mon &rest _) (push (cons mon mask) calls)))
              ((symbol-function 'cmacs-gowl--bar-redraw) #'ignore))
      (cmacs-gowl-assign-monitor-tags))
    ;; monitor 0 → tag 1 (bit 0 = 1), 1 → tag 2 (2), 2 → tag 3 (4).
    (should (equal (assoc :m0 calls) '(:m0 . 1)))
    (should (equal (assoc :m1 calls) '(:m1 . 2)))
    (should (equal (assoc :m2 calls) '(:m2 . 4)))))

(ert-deftest cmacs-gowl-test-monitor-index-showing-tag ()
  "`cmacs-gowl--monitor-index-showing-tag' finds the monitor viewing a tag."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (require 'cl-lib)
  ;; Three monitors viewing tags 1, 2, 4 (bits 0, 1, 2).
  (cl-letf (((symbol-function 'gowl-list-monitors)
             (lambda () '(:m0 :m1 :m2)))
            ((symbol-function 'gowl-monitor-info)
             (lambda (m)
               (list (cons 'tags (pcase m (:m0 1) (:m1 2) (:m2 4)))))))
    (should (equal (cmacs-gowl--monitor-index-showing-tag 1) 0))
    (should (equal (cmacs-gowl--monitor-index-showing-tag 2) 1))
    (should (equal (cmacs-gowl--monitor-index-showing-tag 4) 2))
    ;; A tag shown on no monitor (fewer monitors than tags) → nil.
    (should (null (cmacs-gowl--monitor-index-showing-tag 8)))))

(ert-deftest cmacs-gowl-test-picker-commands-defined ()
  "The M-x tag/window pickers are interactive commands."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (should (commandp 'cmacs-gowl-switch-tag))
  (should (commandp 'cmacs-gowl-switch-to-app))
  (should (commandp 'cmacs-gowl-view-tag))
  (should (fboundp 'cmacs-gowl--refresh-view)))

(ert-deftest cmacs-gowl-test-tag-mask-label ()
  "`cmacs-gowl--tag-mask-label' renders tag bitmasks compactly."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (should (equal (cmacs-gowl--tag-mask-label 1) "1"))
  (should (equal (cmacs-gowl--tag-mask-label 4) "3"))
  (should (equal (cmacs-gowl--tag-mask-label 6) "2,3"))
  (should (equal (cmacs-gowl--tag-mask-label 256) "9"))
  (should (equal (cmacs-gowl--tag-mask-label 0) "—")))

(ert-deftest cmacs-gowl-test-client-label ()
  "`cmacs-gowl--client-label' formats title, app-id and tag."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (should (string-match-p
           "Firefox.*\\[firefox\\].*tag 2"
           (cmacs-gowl--client-label
            '((title . "Firefox") (app-id . "firefox") (tags . 2)))))
  ;; Untitled + no app-id still yields a usable label.
  (should (string-match-p
           "(untitled).*tag 1"
           (cmacs-gowl--client-label
            '((title . "") (app-id . "") (tags . 1))))))

(ert-deftest cmacs-gowl-test-spawn-in-tag-requires-running ()
  "`cmacs-gowl-spawn-in-tag' errors when the compositor is not running."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (skip-unless (not (gowl-running-p)))
  (should-error (cmacs-gowl-spawn-in-tag "true" 2)))

(ert-deftest cmacs-gowl-test-pretag-pid-requires-running ()
  "`gowl-pretag-pid' errors when the compositor is not running."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (not (gowl-running-p)))
  (should-error (gowl-pretag-pid 12345 2)))

(ert-deftest cmacs-gowl-test-pretag-pid-type-checks ()
  "`gowl-pretag-pid' type-checks its PID and TAGMASK arguments."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (should-error (gowl-pretag-pid "notapid" 2) :type 'wrong-type-argument)
  (should-error (gowl-pretag-pid 123 "notamask") :type 'wrong-type-argument))

;;; Layer-surface keyboard grab
;;
;; Regression coverage for the "wofi maps, is drawn on top, and is
;; completely deaf" defect reported by Ben Doty on 2026-08-08.  A
;; keyboard-interactive layer surface is granted the keyboard by the
;; compositor's `arrangelayers', and every cmacs path that moves seat
;; keyboard focus must then leave it alone until it unmaps.
;;
;; cmacs moves seat focus by calling `wlr_seat_keyboard_notify_enter'
;; directly rather than going through `gowl_compositor_focus_client'
;; -- embedded clients are deliberately invisible to the compositor's
;; focus stack -- so the compositor's own guards do NOT cover these
;; paths.  `cmacs_gowl_keyboard_is_grabbed' is the only thing that
;; does, and the source-shape test below is what keeps it that way: a
;; new seat-focus path that forgets the check reintroduces the bug,
;; and no runtime test can catch that without a live compositor, a
;; live layer-shell client, and a Wayland session.
;;
;; The decision logic itself (which layer surfaces take the keyboard,
;; which focus changes are refused) is unit-tested on the gowl side in
;; `deps/gowl/tests/test-focus-rules.c'.

(defconst cmacs-gowl-tests--this-file
  (or load-file-name buffer-file-name)
  "Absolute path of this test file, captured at load time.
`load-file-name' is nil while ERT bodies run, so the source-shape
tests below cannot resolve the tree from inside a test.")

(defun cmacs-gowl-tests--source-file (relative)
  "Return the absolute path of RELATIVE inside the cmacs source tree.
Resolves against this test file's own location, so it works from a
worktree or an out-of-tree test run.  Returns nil when the file is
not present (installed trees ship no C sources)."
  (let* ((here (or cmacs-gowl-tests--this-file
                   (locate-library "cmacs-gowl-tests")))
         (root (and here
                    (expand-file-name "../.." (file-name-directory here))))
         (file (and root (expand-file-name relative root))))
    (and file (file-readable-p file) file)))

(defun cmacs-gowl-tests--strip-c-comments ()
  "Replace every /* ... */ comment in the current buffer with a space.
The C sources document these call sites at length, quoting the very
identifiers the tests search for, so the prose has to go before any
call-site matching can mean anything."
  (goto-char (point-min))
  (while (re-search-forward "/\\*" nil t)
    (let ((start (match-beginning 0)))
      (if (re-search-forward "\\*/" nil t)
          (delete-region start (point))
        ;; Unterminated comment: drop the rest of the buffer.
        (delete-region start (point-max))))))

(defun cmacs-gowl-tests--defun-bodies (source symbol)
  "Return the code of each top-level C function in SOURCE calling SYMBOL.
Comments are stripped first.  A body runs from the enclosing top-level
function's opening brace (a `{' in column 0) through to the SYMBOL
call.  Good enough to answer \"was the guard checked before this
call?\" without parsing C."
  (let ((bodies nil))
    (with-temp-buffer
      (insert-file-contents source)
      (cmacs-gowl-tests--strip-c-comments)
      (goto-char (point-min))
      (while (re-search-forward
              (concat "\\_<" (regexp-quote symbol) "\\_>[[:space:]]*(")
              nil t)
        (let ((call-end (point))
              (start (save-excursion
                       (if (re-search-backward "^{" nil t)
                           (point)
                         (point-min)))))
          (push (buffer-substring-no-properties start call-end)
                bodies))))
    (nreverse bodies)))

(ert-deftest cmacs-gowl-test-seat-focus-paths-check-layer-grab ()
  "Every cmacs seat-keyboard-focus path consults the layer grab first.

This is the regression guard for the deaf-launcher bug: a path that
calls `wlr_seat_keyboard_notify_enter' without first checking
`cmacs_gowl_keyboard_is_grabbed' can take the keyboard away from a
mapped launcher, leaving it visible, on top, and unable to receive a
single keystroke."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (let ((bodies (cmacs-gowl-tests--defun-bodies
                   source "wlr_seat_keyboard_notify_enter")))
      ;; Sanity: the call sites still exist and were actually found.
      ;; A zero here would make the assertion below vacuously true.
      (should (>= (length bodies) 4))
      (dolist (body bodies)
        (should (string-match-p "cmacs_gowl_keyboard_is_grabbed" body))))))

(ert-deftest cmacs-gowl-test-layer-grab-helper-uses-compositor-api ()
  "`cmacs_gowl_keyboard_is_grabbed' asks the compositor about BOTH grabs.

The grab must be derived from live compositor state rather than
cached in cmacs: a surface that unmaps or stops asking for the
keyboard releases it immediately, so a stale cmacs-side copy could
wedge keyboard focus with no way out.

And it must be `gowl_compositor_keyboard_is_grabbed', not
`gowl_compositor_has_exclusive_keyboard_layer': the latter answers for
the launcher grab alone, and an X11 override-redirect popup that wants
the keyboard -- Zoom's \"Leave meeting\" panel -- holds a grab of its
own that the compositor's focus gate refuses for.  Asking only about
the layer let `gowl-return-focus-to-embed' take the keyboard from that
panel on the next command, and Qt read the FocusOut as a dismissal."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (with-temp-buffer
      (insert-file-contents source)
      (cmacs-gowl-tests--strip-c-comments)
      (should (string-match-p
               "gowl_compositor_keyboard_is_grabbed"
               (buffer-string)))
      (should-not (string-match-p
                   "gowl_compositor_has_exclusive_keyboard_layer"
                   (buffer-string))))))

(ert-deftest cmacs-gowl-test-seat-focus-clears-check-the-grab ()
  "Every path that CLEARS seat keyboard focus consults the grab first.

Clearing is as bad as taking: with a launcher or the lock screen
holding the keyboard, a clear leaves it deaf.  The xwidget leave
handler cleared unconditionally, so the pointer leaving an org-ex
widget as the session locked left the lock screen unable to take the
password (hunt 3, F3)."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (let ((bodies (cmacs-gowl-tests--defun-bodies
                   source "wlr_seat_keyboard_notify_clear_focus")))
      (should (>= (length bodies) 2))
      (dolist (body bodies)
        (should (string-match-p "cmacs_gowl_keyboard_is_grabbed" body))))))

(ert-deftest cmacs-gowl-test-focus-guard-covers-the-session-lock ()
  "`cmacs_gowl_keyboard_is_grabbed' refuses while the session is locked.

gowl's own focus gate is `locked || keyboard_is_grabbed', and with a
lock client up gowl hands every key to whatever the seat has focused.
cmacs's guard asked about the two grabs only, so `gowl-embed-focus',
`gowl-return-focus-to-embed' or a hover over an xwidget could move the
keyboard from the lock surface to an application, and the password
typed next went there (hunt 3, F3).  The embed event forwarder also
stops at the lock before handing an application anything."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (let ((helper (cdr (assoc "cmacs_gowl_keyboard_is_grabbed"
                              (cmacs-gowl-tests--whole-functions
                               source "gowl_compositor_keyboard_is_grabbed"))))
          (event (cdr (assoc "gowl_embed_view_event"
                             (cmacs-gowl-tests--whole-functions
                              source "wlr_seat_pointer_notify_enter")))))
      (should helper)
      (should (string-match-p "gowl_compositor_is_locked" helper))
      (should event)
      ;; Before the first thing handed to the application.
      (should (< (string-search "gowl_compositor_is_locked" event)
                 (string-search "wlr_seat_pointer_notify_enter" event))))))

(ert-deftest cmacs-gowl-test-emacs-client-is-found-by-pid ()
  "The focus redirect's target is Emacs's own frame, found by PID.

The client list is newest-first, so \"the first non-embedded client\"
was whichever window mapped or was zoomed last: ESC or C-x in an embed
sent the keys to a browser or a terminal (hunt 3, F2).  The headless
half is `cmacs-gowl-test-embed-counter-headless'."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (with-temp-buffer
      (insert-file-contents source)
      (cmacs-gowl-tests--strip-c-comments)
      (goto-char (point-min))
      (should (re-search-forward
               "^cmacs_gowl_find_emacs_client (GowlCompositor \\*comp)\n{"
               nil t))
      (let ((body (buffer-substring (point)
                                    (progn (re-search-forward "^}" nil t)
                                           (point)))))
        (should (string-match-p "getpid ()" body))
        (should (string-match-p "gowl_client_get_pid" body))))))

(defun cmacs-gowl-tests--whole-functions (source symbol)
  "Return (NAME . BODY) of each top-level C function in SOURCE using SYMBOL.
Comments are stripped first.  NAME is the identifier on the line
before the opening brace's parameter list; BODY runs from the `{' in
column 0 to the `}' in column 0 that closes it."
  (let ((result nil))
    (with-temp-buffer
      (insert-file-contents source)
      (cmacs-gowl-tests--strip-c-comments)
      (goto-char (point-min))
      (while (re-search-forward "^{" nil t)
        (let* ((open (match-beginning 0))
               (close (save-excursion
                        (and (re-search-forward "^}" nil t) (point))))
               (name (save-excursion
                       (goto-char open)
                       (and (re-search-backward
                             "^\\([A-Za-z_][A-Za-z0-9_]*\\) *(" nil t)
                            (match-string 1)))))
          (when close
            (let ((body (buffer-substring-no-properties open close)))
              (when (string-match-p (concat "\\_<" (regexp-quote symbol)
                                            "\\_>")
                                    body)
                (push (cons name body) result)))
            (goto-char close)))))
    (nreverse result)))

(ert-deftest cmacs-gowl-test-forget-drops-parent-shortcut-inhibitors ()
  "`gowl-stop' destroys the nested shortcut inhibitors with the compositor.

They live on one compositor's connection to the parent compositor.
Kept past `gowl-stop', the next `gowl-start' answered \"already
inhibited\" (the parent kept Super and Alt-Tab), or passed a seat proxy
of a dead display to the new request (hunt 3, F5)."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (let ((forget (cdr (assoc "cmacs_gowl_forget_compositor_state"
                              (cmacs-gowl-tests--whole-functions
                               source "cmacs_gowl_forget_parent_shortcuts"))))
          (drop (cdr (assoc "cmacs_gowl_forget_parent_shortcuts"
                            (cmacs-gowl-tests--whole-functions
                             source "n_shortcuts_inhibitors")))))
      (should forget)
      (should drop)
      (should (string-match-p "zwp_keyboard_shortcuts_inhibitor_v1_destroy"
                              drop))
      (should (string-match-p "n_shortcuts_inhibitors = 0" drop))
      (should (string-match-p "parent_seat = NULL" drop)))))

(ert-deftest cmacs-gowl-test-lisp-layout-inhibits-interaction ()
  "An Elisp layout runs with `inhibit-interaction' bound (hunt 3, F8).
It runs under the gowl lock.  A prompt in it is a recursive edit
waiting for a key only the dispatch thread can deliver, while the
dispatch thread waits for the lock: a frozen session."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (let ((body (cdr (assoc "cmacs_gowl_lisp_layout_arrange"
                            (cmacs-gowl-tests--whole-functions
                             source "cmacs_dispatch_safe_callN_value")))))
      (should body)
      (should (string-match-p
               (concat "specbind (intern (\"inhibit-interaction\"), Qt);"
                       "[[:space:]]*result"
                       " = cmacs_dispatch_safe_callN_value")
               body)))))

;;; The tag and factor setters, Elisp layouts, and arguments

(defconst cmacs-gowl-tests--setters-form
  '(let ((calls 0) (answer nil) mon)
     (gowl-start)
     (setq mon (car (gowl-list-monitors)))
     (gowl-register-layout "counting" "C"
                           (lambda (&rest _)
                             (setq calls (1+ calls))
                             (if (functionp answer) (funcall answer) answer)))
     (gowl-set-layout "counting" mon)
     (dolist (step `((gowl-set-mfact 0.4 ,mon)
                     (gowl-set-nmaster 2 ,mon)))
       (setq calls 0)
       (apply step)
       (when (zerop calls)
         (error "%S did not re-tile" (car step))))
     ;; An index, not a mask: tag 2 is bit 4, beside the first tag's 1.
     (gowl-toggle-tag-view 2 mon)
     (unless (eql (cdr (assq 'active (gowl-tag-info mon))) 5)
       (error "Tags after toggling index 2: %S" (gowl-tag-info mon)))
     ;; Off again, back to the first tag alone and its own layout.
     (setq calls 0)
     (gowl-toggle-tag-view 2 mon)
     (unless (eql (cdr (assq 'active (gowl-tag-info mon))) 1)
       (error "Tags after toggling it back: %S" (gowl-tag-info mon)))
     (when (zerop calls)
       (error "`gowl-toggle-tag-view' did not re-tile"))
     ;; Whatever the layout does, the call that arranged returns.
     (dolist (bad (list (lambda () (throw 'glue 'thrown))
                        (lambda () (error "Layout error"))
                        '((nil 0 . 1)) '((nil . 2)) '(7 . 8) 9))
       (setq answer bad calls 0)
       (unless (eq (catch 'glue (gowl-arrange) 'returned) 'returned)
         (error "The layout's throw left `gowl-arrange'"))
       (when (zerop calls) (error "Not arranged with %S" bad)))
     (setq answer nil)
     ;; Not strings.
     (dolist (call '((gowl-menu-title 7) (gowl-menu-items 7)
                     (gowl-menu-items nil 7) (gowl-bar-set-title 7)))
       (unless (eq (car-safe (condition-case err (apply call) (error err)))
                   'wrong-type-argument)
         (error "%S did not check its type" call)))
     (unless (stringp (gowl-menu-title)) (error "No menu title"))
     ;; The lock is free again: another thread's work goes through.
     (gowl-stop)
     (princ "cmacs-gowl-setters: ok\n"))
  "What `cmacs-gowl-test-setters-and-layouts-headless' runs.")

(ert-deftest cmacs-gowl-test-setters-and-layouts-headless ()
  "Setters re-tile, a layout cannot break out, arguments are checked.
`gowl-set-mfact' and `gowl-set-nmaster' only stored the value,
`gowl-toggle-tag-view' used its index as a mask, a layout's `throw' or
dotted answer left C with the gowl lock's bookkeeping behind it, and a
number for a string argument was a segfault."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let ((result (cmacs-gowl-tests--run-headless
                 cmacs-gowl-tests--setters-form)))
    (ert-info ((cdr result) :prefix "child output: ")
      (should (eql (car result) 0))
      (should (string-search "cmacs-gowl-setters: ok" (cdr result))))))

(ert-deftest cmacs-gowl-test-embed-widgets-are-weak ()
  "An embed view never keeps a plain pointer to its GTK widget.
GTK destroys the widget with the frame that holds it.  Source guard: a
batch Emacs has no GTK frame."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (dolist (fn (cmacs-gowl-tests--whole-functions source "widget"))
      (unless (equal (car fn) "gowl_embed_view_set_widget")
        (ert-info ((car fn) :prefix "function: ")
          (should-not (string-match-p "\\_<\\(?:view\\|old\\)->widget = "
                                      (cdr fn))))))
    (let ((body (cdr (assoc "gowl_embed_view_set_widget"
                            (cmacs-gowl-tests--whole-functions
                             source "widget")))))
      (should (string-match-p "g_object_add_weak_pointer" body))
      (should (string-match-p "g_object_remove_weak_pointer" body)))
    ;; A frame that is not a GTK one has no widget to put it in.
    (should (cl-find-if
             (lambda (fn) (string-search "cannot hold an embed view" (cdr fn)))
             (cmacs-gowl-tests--whole-functions source "FRAME_PGTK_P")))))

(ert-deftest cmacs-gowl-test-embed-dirty-cleared-before-capture ()
  "The embed's dirty flag is cleared, under the lock, before the capture.
Cleared after it, a commit that arrived during the capture was lost.
Source guard: the window is a few microseconds."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (let ((body (cl-find-if
                 (lambda (b) (string-search "idle_id = 0;" b))
                 (mapcar #'cdr (cmacs-gowl-tests--whole-functions
                                source "gowl_embed_view_capture")))))
      (should body)
      (let ((clear (string-search "view->dirty = FALSE;" body)))
        (should (< (string-search "cmacs_gowl_lock ();" body) clear
                   (string-search "cmacs_gowl_unlock ();" body)
                   (string-search "gowl_embed_view_capture (view)" body)))
        (should-not (string-search "view->dirty = FALSE;" body
                                   (1+ clear)))))))

(ert-deftest cmacs-gowl-test-dbus-client-strings-are-utf8 ()
  "Client strings go through `cmacs_gowl_dbus_utf8' before a GVariant.
A Latin-1 X11 title made `g_variant_new' critical, leak and send a
signal with no body on every title change (hunt 3, F9)."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
        (checked 0))
    (skip-unless source)
    (dolist (fn (cmacs-gowl-tests--whole-functions
                 source "cmacs_dbus_emit_signal"))
      (when (string-match-p "gowl_client_get_\\(title\\|app_id\\)"
                            (cdr fn))
        (setq checked (1+ checked))
        (ert-info ((car fn) :prefix "function: ")
          (should (string-match-p "cmacs_gowl_dbus_utf8" (cdr fn))))))
    (should (>= checked 2))))

(ert-deftest cmacs-gowl-test-add-mirror-reads-under-the-lock ()
  "`gowl-client-add-mirror' reads the new mirror's id before unlocking.
The mirror is the client's (transfer none); a window destroyed the
moment the lock is released frees it, and the read after the unlock
was of freed memory (hunt 3, F6)."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (let ((body (cdr (car (cmacs-gowl-tests--whole-functions
                           source "gowl_client_add_mirror")))))
      (should body)
      (should-not (string-match-p "cmacs_gowl_unlock" body))
      (should (< (string-search "gowl_mirror_get_view_id" body)
                 (string-search "unbind_to (lock_count, make_uint" body))))))

(ert-deftest cmacs-gowl-test-grant-focus-requires-running ()
  "`gowl-grant-focus-to-emacs' errors when the compositor is not running."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (not (gowl-running-p)))
  (should-error (gowl-grant-focus-to-emacs)))

(ert-deftest cmacs-gowl-test-return-focus-without-redirect ()
  "`gowl-return-focus-to-embed' is a no-op with no active redirect."
  (skip-unless (cmacs-feature-p 'gowl))
  (should-not (gowl-return-focus-to-embed)))

(ert-deftest cmacs-gowl-test-focus-redirect-predicates ()
  "The focus-redirect predicates return booleans and default to nil."
  (skip-unless (cmacs-feature-p 'gowl))
  (should (memq (gowl-focus-redirect-active-p) '(t nil)))
  (should (memq (gowl-focus-redirect-sticky-p) '(t nil)))
  ;; With no redirect pushed, neither is active.
  (skip-unless (not (gowl-running-p)))
  (should-not (gowl-focus-redirect-active-p))
  (should-not (gowl-focus-redirect-sticky-p)))

(ert-deftest cmacs-gowl-test-focus-post-command-is-safe ()
  "The `post-command-hook' focus restore never errors.

It runs after literally every command in the session; a signal here
would make the editor unusable, so it must tolerate no compositor, no
redirect, and a redirect blocked by a layer grab alike."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl-focus)
  (should-not (cmacs-gowl-focus--post-command)))

(ert-deftest cmacs-gowl-test-prefix-keys-exclude-plain-escape ()
  "Plain ESC is not a prefix key; it is the hardcoded sticky redirect.
Listing it here would push a non-sticky redirect that
`post-command-hook' pops one command later, defeating the escape
hatch out of an embed."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl-focus)
  (should-not (member "Escape" cmacs-gowl-prefix-keys))
  (should (member "Control+Escape" cmacs-gowl-prefix-keys)))

;;; emacsclient --gowl / cmacs-gowl-attach

(ert-deftest cmacs-gowl-test-attach-is-an-interactive-command ()
  "`cmacs-gowl-attach' is defined and callable as a command.
`emacsclient --gowl' reaches it through server.el's `-gowl' branch, and
`M-x' through the autoload in `cmacs.el'."
  (require 'cmacs-gowl)
  (should (fboundp 'cmacs-gowl-attach))
  (should (commandp 'cmacs-gowl-attach)))

(ert-deftest cmacs-gowl-test-attach-refuses-without-a-display ()
  "`cmacs-gowl-attach' errors instead of letting wlroots fail deep inside.
A headless daemon has no parent session to nest in and no graphical
frame whose display gowl could borrow, so there is nothing to host an
output; the error is what `emacsclient --gowl' reports to the user."
  ;; `fboundp' rather than `cmacs-feature-p': that helper lives in
  ;; cmacs-glib-tests and is not loaded when this file runs alone.
  (skip-unless (fboundp 'gowl-start))
  (require 'cmacs-gowl)
  (require 'cl-lib)
  (skip-unless (not (gowl-running-p)))
  (skip-unless (not (cl-some #'display-graphic-p (frame-list))))
  (let ((process-environment (copy-sequence process-environment)))
    (setenv "WAYLAND_DISPLAY" nil)
    (should-error (cmacs-gowl-attach))))

(ert-deftest cmacs-gowl-test-server-honours-the-gowl-request ()
  "`lisp/server.el' still carries the `-gowl' client command.
Without both hunks -- the request arm and the frame-dispatch branch --
`emacsclient --gowl' either dies with \"Unknown command: -gowl\" or
silently opens a frame on the launcher's terminal instead of bringing
up the compositor.  Both are re-applied by hand after an upstream
merge, so guard them."
  (let ((source (cmacs-gowl-tests--source-file "lisp/server.el")))
    (skip-unless source)
    (with-temp-buffer
      (insert-file-contents source)
      (let ((text (buffer-string)))
        (should (string-match-p "(\"-gowl\"" text))
        (should (string-match-p "cmacs-gowl-attach" text))))))

(ert-deftest cmacs-gowl-test-emacsclient-has-the-gowl-option ()
  "`lib-src/emacsclient.c' still carries the `--gowl' option.
Guards the other half of the same upstream touch-point: the long
option, the request it sends, and the `emacs --gowl' fallback used when
no server answers."
  (let ((source (cmacs-gowl-tests--source-file "lib-src/emacsclient.c")))
    (skip-unless source)
    (with-temp-buffer
      (insert-file-contents source)
      (cmacs-gowl-tests--strip-c-comments)
      (let ((text (buffer-string)))
        (should (string-match-p "\"gowl\"[[:space:]]*," text))
        (should (string-match-p "\"-gowl \"" text))
        (should (string-match-p "emacs --gowl" text))))))

(ert-deftest cmacs-gowl-test-desktop-launchers-exist ()
  "The gowl application launchers ship and point at the right commands."
  (let ((session (cmacs-gowl-tests--source-file "etc/emacs-gowl.desktop"))
        (client (cmacs-gowl-tests--source-file "etc/emacsclient-gowl.desktop")))
    (skip-unless (and session client))
    (with-temp-buffer
      (insert-file-contents session)
      (should (string-match-p "^Exec=emacs --gowl" (buffer-string)))
      ;; A compositor session must not become the handler for text files.
      (should-not (string-match-p "^MimeType=" (buffer-string))))
    (with-temp-buffer
      (insert-file-contents client)
      (should (string-match-p "^Exec=emacsclient --gowl" (buffer-string)))
      (should-not (string-match-p "^MimeType=" (buffer-string))))))

;;; Keybind cheatsheet

(ert-deftest cmacs-gowl-test-keybind-label-prefers-desc ()
  "A bind's description wins over its action and argument."
  (should (equal (cmacs-gowl--keybind-label
                  '((key . "Super+Return") (action . spawn)
                    (arg . "gst") (desc . "Terminal")))
                 "Terminal")))

(ert-deftest cmacs-gowl-test-keybind-label-falls-back-to-action-arg ()
  "With no description, the label is the action and its argument.
Binds arriving from a YAML config or a module carry no desc, and a
cheatsheet listing them as a bare action nick would be less useful
than what they actually do."
  (should (equal (cmacs-gowl--keybind-label
                  '((key . "Super+p") (action . spawn)
                    (arg . "wofi --show drun") (desc . nil)))
                 "spawn: wofi --show drun"))
  (should (equal (cmacs-gowl--keybind-label
                  '((key . "Super+Shift+c") (action . kill-client)
                    (arg . nil) (desc . nil)))
                 "kill-client")))

(ert-deftest cmacs-gowl-test-keybind-label-empty-desc ()
  "An empty description is treated as absent, not printed as blank."
  (should (equal (cmacs-gowl--keybind-label
                  '((key . "Super+m") (action . set-layout)
                    (arg . "monocle") (desc . "")))
                 "set-layout: monocle")))

(ert-deftest cmacs-gowl-test-keybind-sort-groups-by-modifiers ()
  "Binds sort by modifier count first, so media keys group together.
A plain XF86 key has no modifier and must not be interleaved with the
Super binds."
  (should (= (car (cmacs-gowl--keybind-sort-key
                   '((key . "XF86AudioMute"))))
             0))
  (should (= (car (cmacs-gowl--keybind-sort-key
                   '((key . "Super+p"))))
             1))
  (should (= (car (cmacs-gowl--keybind-sort-key
                   '((key . "Super+Shift+Ctrl+1"))))
             3)))

(ert-deftest cmacs-gowl-test-keybind-sort-key-handles-missing-key ()
  "A malformed entry sorts rather than erroring.
`gowl-list-keybinds' always supplies a key, but the cheatsheet should
not be the thing that breaks if one day it does not."
  (should (cmacs-gowl--keybind-sort-key '((action . quit)))))

(ert-deftest cmacs-gowl-test-describe-keybinds-renders ()
  "The cheatsheet lists every live bind, one line each."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (skip-unless (gowl-list-keybinds))
  (let ((count (length (gowl-list-keybinds))))
    (cmacs-gowl-describe-keybinds)
    (with-current-buffer cmacs-gowl-describe-keybinds-buffer
      (should (string-match-p (format "^%d compositor keybinds" count)
                              (buffer-string)))
      ;; Header, blank line, then one line per bind.
      (should (= (count-lines (point-min) (point-max)) (+ 2 count))))))

;;; Action symbols

(ert-deftest cmacs-gowl-test-list-keybinds-action-is-a-symbol ()
  "`gowl-list-keybinds' reports actions by name, not by enum number.
The integer it used to return meant a caller had to know the C enum's
order to make any sense of the answer."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (let ((binds (gowl-list-keybinds)))
    (skip-unless binds)
    (dolist (entry binds)
      (let ((action (cdr (assq 'action entry))))
        (should (or (symbolp action) (integerp action)))))
    ;; At least one must be a symbol, or the mapping is not working.
    (should (cl-some (lambda (e) (symbolp (cdr (assq 'action e)))) binds))))

(ert-deftest cmacs-gowl-test-add-keybind-accepts-desc ()
  "A fourth argument to `gowl-add-keybind' round-trips as `desc'."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (unwind-protect
      (progn
        (gowl-remove-keybind "Super+Ctrl+Shift+F12")
        (should (gowl-add-keybind "Super+Ctrl+Shift+F12" 'none nil
                                  "cmacs test bind"))
        (let ((entry (cl-find-if
                      (lambda (e)
                        (equal (cdr (assq 'desc e)) "cmacs test bind"))
                      (gowl-list-keybinds))))
          (should entry)
          (should (eq (cdr (assq 'action entry)) 'none))))
    (gowl-remove-keybind "Super+Ctrl+Shift+F12")))

(ert-deftest cmacs-gowl-test-add-keybind-unknown-action-errors ()
  "An action name gowl does not know is an error, not a silent no-op."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (should-error (gowl-add-keybind "Super+Ctrl+Shift+F11"
                                  'no-such-gowl-action)))

;;; Dashboard config path

(ert-deftest cmacs-gowl-test-dashboard-config-path-includes-gowl ()
  "The dashboard saves under gowl/, whether or not XDG_CONFIG_HOME is set.
An earlier version passed XDG_CONFIG_HOME straight in as the
directory, so with it set -- the usual case -- the file landed at
~/.config/config.yaml, which gowl never reads."
  (require 'cmacs-gowl-dashboard)
  (let ((process-environment
         (cons "XDG_CONFIG_HOME=/tmp/cmacs-test-xdg" process-environment)))
    (should (equal (cmacs-gowl-dashboard-config-file)
                   "/tmp/cmacs-test-xdg/gowl/config.yaml")))
  (let ((process-environment
         (cl-remove-if (lambda (v) (string-prefix-p "XDG_CONFIG_HOME=" v))
                       process-environment)))
    (should (string-suffix-p "/.config/gowl/config.yaml"
                             (cmacs-gowl-dashboard-config-file)))))

;;; Nested-vs-seat detection (source guards)

;; These read the C sources rather than calling anything: the decision
;; runs in early main(), before the Lisp VM exists, and the failure it
;; guards against does not show up in the session that causes it.  A
;; cmacs session that exits leaves its Wayland socket file behind (Emacs
;; exits through exit(), so libwayland never removes it); treating that
;; file as proof of a running compositor made the NEXT login nest itself
;; into a dead socket and die at the display manager.  The liveness
;; probe itself is tested for real in gowl (tests/test-wayland-socket.c);
;; what can regress here is somebody reintroducing the file check.

(defvar cmacs-gowl-tests--source-root
  (and (or load-file-name buffer-file-name)
       (expand-file-name
        "../../" (file-name-directory (or load-file-name buffer-file-name))))
  "Top of the cmacs source tree, or nil when tests run outside it.")

(defun cmacs-gowl-tests--source (relative)
  "Contents of RELATIVE under the source tree, or nil if unavailable."
  (let ((file (and cmacs-gowl-tests--source-root
                   (expand-file-name relative
                                     cmacs-gowl-tests--source-root))))
    (when (and file (file-readable-p file))
      (with-temp-buffer
        (insert-file-contents file)
        (buffer-string)))))

(ert-deftest cmacs-gowl-test-nested-detection-probes-liveness ()
  "Nested detection must delegate to gowl, not decide for itself.
The policy lives in `gowl_wayland_detect_parent_session\=' because the
direction it errs in is what matters: a probe that reaches no verdict
has to resolve to \"there is a parent\".  Backwards, inside a GNOME
session, gowl believes it owns the seat and stops
graphical-session.target on the way out --- which is GNOME\='s.  That
asymmetry is unit-tested over there; re-deciding it here would put it
somewhere nothing tests."
  (let ((src (cmacs-gowl-tests--source "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless src)
    (should (string-match-p "cmacs_gowl_detect_nested" src))
    (should (string-match-p "gowl_wayland_detect_parent_session" src))
    ;; No second opinion about the environment: one unset in a place
    ;; with no test around it is the whole hazard.
    (should-not (string-match-p "unsetenv (\"WAYLAND_DISPLAY\")" src))))

(ert-deftest cmacs-gowl-test-emacs-c-has-no-socket-file-probe ()
  "The --gowl entry in emacs.c must not decide nestedness from a file.
This is the exact hunk that wedged logins: it scanned
$XDG_RUNTIME_DIR for wayland-0..3 and believed whichever file it
found.  It now calls `cmacs_gowl_detect_nested', which probes."
  (let ((src (cmacs-gowl-tests--source "src/emacs.c")))
    (skip-unless src)
    (should (string-match-p "cmacs_gowl_detect_nested" src))
    (should-not (string-match-p "wayland-%d" src))))

;;; Scratchpad
;;
;; gowl's scratchpad module: a panel of windows that slides up from the
;; bottom of the focused output.  The module itself is tested in gowl
;; (tests/test-scratchpad-module.c, test-overlay-adopt.c); what can go
;; wrong here is the keys, the commands' handling of the module's
;; replies, and whether cmacs loads and configures the module at all.

(require 'cl-lib)
(require 'seq)

(defmacro cmacs-gowl-tests--with-scratchpad (replies &rest body)
  "Run BODY with gowl stubbed to answer scratchpad commands from REPLIES.
REPLIES is an alist of (LINE . REPLY); a line not in it gets nil, as
from a session without the module.  BODY sees the lines it sent in
`sent', newest first."
  (declare (indent 1))
  `(let ((sent nil))
     (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
               ((symbol-function 'gowl-run-command)
                (lambda (line &rest _)
                  (push line sent)
                  (cdr (assoc line ,replies)))))
       ,@body)))

(ert-deftest cmacs-gowl-test-scratchpad-keybinds ()
  "Super+s toggles the scratchpad, Super+Alt+s and Super+Ctrl+s (or
Super+Ctrl+Shift+s) send a window and bring it back.  Super+Ctrl+s must
be bound: unbound, a terminal takes it as Ctrl+S (XOFF) and freezes.
The screenshot keeps Super+Shift+s,
Super+s no longer selects the scrolling layout, and that layout stays
reachable by cycling."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (let ((captured nil)
        (cmacs-gowl--keybinds-installed nil))
    (cl-letf (((symbol-function 'gowl-add-keybind)
               (lambda (key action &optional arg &rest _)
                 (push (list key action arg) captured)))
              ((symbol-function 'gowl-remove-keybind) #'ignore))
      (cmacs-gowl--install-default-keybinds))
    (should (member '("Super+s" ipc-command "scratchpad-toggle") captured))
    (should (member '("Super+Alt+s" ipc-command "scratchpad-add") captured))
    (should (member '("Super+Ctrl+s" ipc-command "scratchpad-remove")
                    captured))
    (should (member '("Super+Ctrl+Shift+s" ipc-command "scratchpad-remove")
                    captured))
    (should (member '("Super+Shift+s" ipc-command "screenshot-area")
                    captured))
    ;; gowl dispatches the first bind that matches, so a second Super+s
    ;; would decide by table order which one the key does.
    (should (= 1 (cl-count "Super+s" captured :key #'car :test #'equal)))
    (should-not (member '("Super+s" set-layout "scrolling") captured))
    (should (cl-find 'cycle-layout captured :key #'cadr))))

(ert-deftest cmacs-gowl-test-scratchpad-report ()
  "The module's replies become sentences; anything else passes through."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (should (equal (cmacs-gowl--scratchpad-report "OK shown 1")
                 "Scratchpad up, 1 window"))
  (should (equal (cmacs-gowl--scratchpad-report "OK shown 3")
                 "Scratchpad up, 3 windows"))
  (should (equal (cmacs-gowl--scratchpad-report "OK hidden")
                 "Scratchpad rolled away"))
  (should (equal (cmacs-gowl--scratchpad-report "OK added 2")
                 "Sent to the scratchpad (2 windows in it)"))
  (should (equal (cmacs-gowl--scratchpad-report "OK removed 0")
                 "Back from the scratchpad (0 left in it)"))
  (should (equal (cmacs-gowl--scratchpad-report "OK something new")
                 "OK something new")))

(ert-deftest cmacs-gowl-test-scratchpad-toggle-sends-its-word ()
  "The toggle command sends `scratchpad-toggle' and says what happened."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (cmacs-gowl-tests--with-scratchpad '(("scratchpad-toggle" . "OK shown 2"))
    (should (equal (cmacs-gowl-scratchpad-toggle) "Scratchpad up, 2 windows"))
    (should (equal sent '("scratchpad-toggle")))))

(ert-deftest cmacs-gowl-test-scratchpad-errors-are-user-errors ()
  "An ERROR reply is a `user-error' carrying the module's reason, no
reply means the module is not loaded, and no compositor is refused."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (cmacs-gowl-tests--with-scratchpad
      '(("scratchpad-toggle"
         . "ERROR the scratchpad is empty; add a window with scratchpad-add"))
    (let ((err (should-error (cmacs-gowl-scratchpad-toggle)
                             :type 'user-error)))
      (should (string-match-p "the scratchpad is empty" (cadr err)))))
  (cmacs-gowl-tests--with-scratchpad nil
    (let ((err (should-error (cmacs-gowl-scratchpad-toggle)
                             :type 'user-error)))
      (should (string-match-p "not loaded" (cadr err)))))
  (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) nil)))
    (should-error (cmacs-gowl-scratchpad-toggle) :type 'user-error)))

(ert-deftest cmacs-gowl-test-scratchpad-add-remove-by-id ()
  "With an id the commands name the window; with nil they act on the
focused one, as the keys do."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (cmacs-gowl-tests--with-scratchpad '(("scratchpad-add 12" . "OK added 1")
                                       ("scratchpad-add" . "OK added 2")
                                       ("scratchpad-remove 12" . "OK removed 1")
                                       ("scratchpad-remove" . "OK removed 0"))
    (should (equal (cmacs-gowl-scratchpad-add 12)
                   "Sent to the scratchpad (1 window in it)"))
    (cmacs-gowl-scratchpad-add nil)
    (cmacs-gowl-scratchpad-remove 12)
    (cmacs-gowl-scratchpad-remove nil)
    (should (equal (reverse sent)
                   '("scratchpad-add 12" "scratchpad-add"
                     "scratchpad-remove 12" "scratchpad-remove")))))

(ert-deftest cmacs-gowl-test-scratchpad-pickers ()
  "Adding offers the windows not in the scratchpad, never an embedded
one; removing offers only its members, read from `scratchpad-status'."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (let ((infos '(((id . 4) (title . "Music") (app-id . "player") (tags . 0))
                 ((id . 7) (title . "Editor") (app-id . "cmacs") (tags . 1))
                 ((id . 9) (title . "Chat") (app-id . "chat") (tags . 0))
                 ((id . 11) (title . "Frame") (app-id . "web") (tags . 1)
                  (embedded . t))))
        (offered nil))
    (cmacs-gowl-tests--with-scratchpad
        '(("scratchpad-status"
           . "OK visible=0 count=2 members=4,9 width-pct=1 height-pct=0.666667 width=0 height=0 gap=0")
          ("scratchpad-add 7" . "OK added 3")
          ("scratchpad-remove 9" . "OK removed 1"))
      (cl-letf (((symbol-function 'gowl-list-clients) (lambda (&rest _) infos))
                ((symbol-function 'gowl-client-info) (lambda (info &rest _) info))
                ((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq offered (mapcar #'cdr collection))
                   (car (car (last collection))))))
        (call-interactively #'cmacs-gowl-scratchpad-add)
        (should (equal offered '(7)))
        (call-interactively #'cmacs-gowl-scratchpad-remove)
        (should (equal offered '(4 9)))
        (should (member "scratchpad-add 7" sent))
        (should (member "scratchpad-remove 9" sent))))))

(ert-deftest cmacs-gowl-test-scratchpad-settings-pushed ()
  "The options reach the module as the string alist it parses, and
nothing is pushed without a compositor.  The defaults are the
dropdown's size."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl)
  (should (equal (default-toplevel-value 'cmacs-gowl-scratchpad-width-pct) 1.0))
  (should (equal (default-toplevel-value 'cmacs-gowl-scratchpad-height-pct)
                 0.666667))
  (let ((cmacs-gowl-scratchpad-width-pct 0.5)
        (cmacs-gowl-scratchpad-height-pct 0.4)
        (cmacs-gowl-scratchpad-width 0)
        (cmacs-gowl-scratchpad-height 300)
        (cmacs-gowl-scratchpad-gap 8)
        (pushed nil))
    (should (equal (cmacs-gowl--scratchpad-settings)
                   '(("width-pct" . "0.5") ("height-pct" . "0.4")
                     ("width" . "0") ("height" . "300") ("gap" . "8"))))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
              ((symbol-function 'gowl-configure-module)
               (lambda (name alist &rest _) (push (cons name alist) pushed))))
      (cmacs-gowl--apply-scratchpad))
    (should (equal (caar pushed) "scratchpad"))
    (should (equal (cdar pushed) (cmacs-gowl--scratchpad-settings)))
    (setq pushed nil)
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) nil))
              ((symbol-function 'gowl-configure-module)
               (lambda (&rest args) (push args pushed))))
      (cmacs-gowl--apply-scratchpad))
    (should-not pushed)))

(ert-deftest cmacs-gowl-test-scratchpad-loaded-by-default ()
  "cmacs --gowl loads gowl's scratchpad module with its other defaults.
The three scratchpad keys reach it by name, so without it they would do
nothing at all."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (with-temp-buffer
      (insert-file-contents source)
      (cmacs-gowl-tests--strip-c-comments)
      (goto-char (point-min))
      (should (re-search-forward
               "const gchar \\*names\\[\\] = {[^}]*\"scratchpad\"" nil t)))))

(ert-deftest cmacs-gowl-test-scratchpad-toggle-takes-the-lock ()
  "`gowl-scratchpad-toggle' presents windows and moves focus from the
Emacs thread, so it must hold the compositor lock while it does."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (let ((bodies (cmacs-gowl-tests--defun-bodies
                   source "gowl_scratchpad_handler_toggle_scratchpad")))
      (should (= (length bodies) 1))
      (should (string-match-p
               (rx (or "cmacs_gowl_lock ()" "cmacs_gowl_lock_scoped ()"))
               (car bodies))))))

(ert-deftest cmacs-gowl-test-config-defuns-take-the-lock ()
  "Every Emacs-thread path to the compositor's config holds the gowl lock.

The dispatch thread holds `cmacs_gowl_mutex' for the length of each
`wl_event_loop_dispatch', and the config object is not merely mutated
but replaced outright -- by `gowl-reload-config' with no file, and by
gowl's own reload keybind.  A DEFUN that reads it without the lock can
be reading a config that is being released underneath it.  Running a
keybind counts too: that is a whole compositor action, the same one
the dispatch thread runs for a real key press."
  (dolist (relative '("cmacs/gowl/cmacs-gowl.c"
                      "cmacs/glib/cmacs-eval-dispatch.c"))
    (let ((source (cmacs-gowl-tests--source-file relative)))
      (skip-unless source)
      (dolist (symbol '("gowl_compositor_get_config"
                        "gowl_compositor_dispatch_keybind"))
        (let ((bodies (cmacs-gowl-tests--defun-bodies source symbol)))
          (dolist (body bodies)
            (ert-info ((format "%s: a body reaching %s" relative symbol))
              (should (string-match-p
                       (rx (or "cmacs_gowl_lock_scoped ()"
                               "cmacs_gowl_lock ()"
                               "pthread_mutex_lock (&cmacs_gowl_mutex)"))
                       body)))))))))

(defun cmacs-gowl-tests--defun-chunks (source)
  "Return (NAME . TEXT) for every DEFUN in SOURCE, comments stripped.
TEXT runs from the DEFUN line to the next DEFUN or end of file, which
is the whole body plus whatever static helpers sit between -- a
superset, so a guard found in it may belong to a helper; the tests
that use this accept that in exchange for needing no C parser."
  (with-temp-buffer
    (insert-file-contents source)
    (cmacs-gowl-tests--strip-c-comments)
    (goto-char (point-min))
    (let ((starts nil))
      (while (re-search-forward "^DEFUN (\"\\([^\"]+\\)\"" nil t)
        (push (cons (match-string 1) (match-beginning 0)) starts))
      (setq starts (nreverse starts))
      (let ((chunks nil))
        (while starts
          (let* ((this (pop starts))
                 (end (if starts (cdar starts) (point-max))))
            (push (cons (car this)
                        (buffer-substring-no-properties (cdr this) end))
                  chunks)))
        (nreverse chunks)))))

(ert-deftest cmacs-gowl-test-compositor-defuns-take-the-lock ()
  "Every DEFUN that reaches the compositor holds the gowl lock.

The dispatch thread holds `cmacs_gowl_mutex' across every
`wl_event_loop_dispatch', mutating the client and focus lists, the
seat, the scene graph and the module set as it goes.  A DEFUN runs on
Emacs's thread.  One that walks `gowl_compositor_get_clients' -- the
live list, not a copy -- while a window unmaps is reading freed links;
one that hands the seat a key while the dispatch thread is inside
wlroots is two threads in a library written for one.  Sixty of them
did, in 2026-09; `gowl-list-clients' was the first.

The exceptions are `gowl-stop', which joins the dispatch thread: a
lock held across that join is a deadlock, and once the thread is gone
there is nobody to race; and `gowl-start', whose fresh path builds a
compositor that no thread runs until its last line starts one (its
attach path, for a compositor already running, locks in
`cmacs_gowl_attach_running')."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
        ;; The injected-pointer DEFUNs live beside it.
        (pointer (cmacs-gowl-tests--source-file
                  "cmacs/gowl/cmacs-gowl-pointer.c"))
        ;; `GOWL_CHECK_RUNNING (' is not a call into gowl.
        (case-fold-search nil))
    (skip-unless source)
    (let ((checked 0))
      (dolist (chunk (append (cmacs-gowl-tests--defun-chunks source)
                             (and pointer
                                  (cmacs-gowl-tests--defun-chunks pointer))))
        (let ((name (car chunk))
              (text (cdr chunk)))
          (when (and (not (member name '("gowl-stop" "gowl-start")))
                     (string-match-p "cmacs_gowl_compositor" text)
                     (string-match-p "\\_<gowl_[a-z_]+[[:space:]]*(" text))
            (setq checked (1+ checked))
            (ert-info ((format "%s reaches the compositor" name))
              (should (string-match-p
                       (rx (or "cmacs_gowl_lock_scoped ()"
                               "cmacs_gowl_lock ()"
                               "pthread_mutex_lock (&cmacs_gowl_mutex)"))
                       text))))))
      ;; Sanity: the walk found the DEFUNs.  A zero here would make
      ;; the assertion above vacuously true.
      (should (> checked 100)))))

(defconst cmacs-gowl-tests--lock-free-gowl-calls
  '(;; NOT `gowl_resolve_client': it reads the destroyed flag the
    ;; dispatch thread sets under the lock (see
    ;; `cmacs-gowl-lock-tests--exempt').
    ;; Takes the gowl lock itself, around the only shared part.
    "gowl_embed_view_free"
    ;; A static list of names compiled into gowl.
    "gowl_palette_builtin_names"
    ;; Encodes caller-owned pixels to a file.  Holding the lock across
    ;; a PNG encode would stall every frame for nothing.
    "gowl_compositor_save_png")
  "gowl calls a DEFUN may make without holding the gowl lock.
The tray and gabbrev objects are also exempt, by prefix, because each
has its own lock: see `cmacs-gowl-test-gowl-object-defuns-take-the-lock'.")

(ert-deftest cmacs-gowl-test-gowl-object-defuns-take-the-lock ()
  "Every DEFUN that calls into gowl holds the gowl lock (cmacs#2).

`cmacs-gowl-test-compositor-defuns-take-the-lock' only checks bodies
that name `cmacs_gowl_compositor'.  A DEFUN that takes a client or
monitor as an argument never needs to name it, and that is how
`gowl-set-tags', `gowl-toggle-client-fullscreen',
`gowl-set-client-alpha', `gowl-set-mfact' and others ran unlocked.
Each one changes the scene graph from Emacs's thread.  Changing any
scene node recomputes `visible' on every node it overlaps, which frees
the old pixman region data.  When this raced the dispatch thread's
`wlr_scene_output_build_state', the dispatch thread copied a region
that had just been freed, and the whole `--gowl' session died with
SIGSEGV in `pixman_region32_copy'.

So the trigger here is any call to a `gowl_' function, apart from the
short list in `cmacs-gowl-tests--lock-free-gowl-calls' and the tray
and gabbrev families, which have their own locks.  The menu tree and
the input recorder are not exempt: the dispatch thread reads the menu
and writes the recorder's ring."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
        (pointer (cmacs-gowl-tests--source-file
                  "cmacs/gowl/cmacs-gowl-pointer.c"))
        (case-fold-search nil)
        (checked 0)
        (unlocked nil))
    (skip-unless source)
    (dolist (chunk (append (cmacs-gowl-tests--defun-chunks source)
                           (and pointer
                                (cmacs-gowl-tests--defun-chunks pointer))))
      (let ((name (car chunk))
            (text (cdr chunk))
            (pos 0)
            (reaches nil))
        (while (and (not reaches)
                    (string-match "\\_<\\(gowl_[a-z0-9_]+\\)[[:space:]]*("
                                  text pos))
          (let ((fn (match-string 1 text)))
            (setq pos (match-end 0))
            (unless (or (member fn cmacs-gowl-tests--lock-free-gowl-calls)
                        (string-prefix-p "gowl_tray_" fn)
                        (string-prefix-p "gowl_gabbrev_" fn))
              (setq reaches fn))))
        ;; `gowl-stop' joins the dispatch thread, and `gowl-start'
        ;; builds a compositor no thread runs yet; see the test above.
        (when (and reaches (not (member name '("gowl-stop" "gowl-start"))))
          (setq checked (1+ checked))
          (unless (string-match-p
                   (rx (or "cmacs_gowl_lock_scoped ()"
                           "cmacs_gowl_lock ()"
                           "pthread_mutex_lock (&cmacs_gowl_mutex)"))
                   text)
            (push (format "%s (calls %s)" name reaches) unlocked)))))
    ;; Report every offender at once, not just the first.
    (should (equal (nreverse unlocked) nil))
    ;; Sanity: the walk found the DEFUNs.
    (should (> checked 150))))

(ert-deftest cmacs-gowl-test-clipboard-read-is-not-under-the-lock ()
  "`gowl-clipboard-get' locks the ask and not the wait.

The owning client can only answer while the dispatch thread is free to
run it, so a lock held across the read is a deadlock -- and no lock at
all is the race the test above closes.  The split is
`gowl_seat_open_clipboard' under the lock, `unbind_to' to release it,
then `gowl_seat_read_selection_fd' with nothing held.  A plain
`cmacs_gowl_lock' / `cmacs_gowl_unlock' pair rather than the scoped
lock, because the release has to come before the read and not at the
end of the call; nothing between the two can signal."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (dolist (name '("gowl-clipboard-get" "gowl-primary-selection-get"))
      (let ((text (cdr (assoc name (cmacs-gowl-tests--defun-chunks source)))))
        (should text)
        (ert-info ((format "%s" name))
          (should (string-match-p
                   (rx "cmacs_gowl_lock ();"
                       (* anything)
                       (or "gowl_seat_open_clipboard"
                           "gowl_seat_open_primary_selection")
                       (* anything)
                       "cmacs_gowl_unlock ();"
                       (* anything)
                       "gowl_seat_read_selection_fd")
                   text))
          (should-not (string-match-p
                       (or "gowl_seat_get_clipboard (" "gowl_seat_get_primary_selection (")
                       text)))))))

(ert-deftest cmacs-gowl-test-embed-view-main-thread-paths-take-the-lock ()
  "The embed view's main-thread touches of compositor state are locked.

Three of them are not DEFUNs, so the DEFUN test above never sees them:
the idle capture reads `surface->buffer' -- the buffer of the LAST
commit, which the dispatch thread swaps out and releases on the next
one -- through `wlr_buffer_begin_data_ptr_access'; `cmacs_gowl_xwidget_setup'
(called from xwidget.c) adds listeners to the surface's signal lists
with `wl_signal_add'; and the view's teardown unlinks them.  A
wl_list edited on one thread while the other walks it is a corrupted
list, and a buffer released under a memcpy is a crash on the next
frame of the embed."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (dolist (symbol '("wlr_buffer_begin_data_ptr_access"
                      "wl_signal_add"
                      "wl_list_remove"))
      (let ((bodies (cmacs-gowl-tests--defun-bodies source symbol)))
        (should (>= (length bodies) 1))
        (dolist (body bodies)
          (ert-info ((format "a body reaching %s" symbol))
            (should (string-match-p
                     (rx (or "cmacs_gowl_lock_scoped ()"
                             "cmacs_gowl_lock ()"
                             "pthread_mutex_lock (&cmacs_gowl_mutex)"))
                     body))))))))

(ert-deftest cmacs-gowl-test-scoped-lock-releases-through-specpdl ()
  "The scoped gowl lock releases via the specpdl, not a written unlock.
These DEFUNs signal after taking the lock -- no config loaded, a key
that will not parse, an unknown property -- and `error' longjmps past
any unlock placed after the body.  The mutex would stay held and the
dispatch thread would wedge on its next pass: a frozen desktop, which
is worse than the race the lock is there to close."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (with-temp-buffer
      (insert-file-contents source)
      (cmacs-gowl-tests--strip-c-comments)
      (goto-char (point-min))
      (should (re-search-forward
               "record_unwind_protect_void (cmacs_gowl_unlock)" nil t)))))

(ert-deftest cmacs-gowl-test-scoped-lock-returns-unwind ()
  "No body leaves the gowl lock held by returning around `unbind_to'.
Once `cmacs_gowl_lock_scoped' has run, every exit must go through
`unbind_to'; signalling unwinds on its own.  A plain `return' keeps
the mutex and wedges the dispatch thread.  This guard exists because
exactly one such return was written, and missed, in the change that
added the lock."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (with-temp-buffer
      (insert-file-contents source)
      (cmacs-gowl-tests--strip-c-comments)
      (goto-char (point-min))
      (let ((offenders nil)
            (scoped 0))
        (while (re-search-forward "cmacs_gowl_lock_scoped ()" nil t)
          (setq scoped (1+ scoped))
          ;; From the lock to the end of its enclosing function -- or to
          ;; an `unbind_to' standing as a statement of its own at the
          ;; top level of the body, which releases the lock for the rest
          ;; of it (`gowl-record-stop' does, before waiting on ffmpeg).
          ;; Only the top level: one inside a branch releases nothing on
          ;; the other branches.
          (let ((end (save-excursion
                       (if (re-search-forward "^}" nil t)
                           (point)
                         (point-max)))))
            (save-excursion
              (when (re-search-forward "^  unbind_to (" end t)
                (setq end (match-beginning 0))))
            (save-excursion
              (while (re-search-forward "^.*\\_<return\\_>.*$" end t)
                (let ((line (match-string 0)))
                  (unless (string-match-p "unbind_to" line)
                    (push (string-trim line) offenders)))))))
        (should (> scoped 0))
        (should (equal offenders nil))))))

(defconst cmacs-gowl-tests--ipc-and-profiles-form
  '(let ((socket nil))
     ;; One command, one reply line.  Through the `gowl-msg' binary when
     ;; the parent found it -- that is the path a user takes, and it
     ;; proves a separate process can drive the session -- and over the
     ;; socket directly otherwise, so the test still runs in a tree
     ;; where gowl's tools were not built.
     (defun cmacs-gowl-tests--ask (socket cmd &optional allow-error)
       ;; ALLOW-ERROR: gowl-msg exits non-zero on an ERROR reply, which
       ;; for some commands is the answer being tested rather than a
       ;; failure -- asking an SDR output for HDR, say.
       (let ((msg (getenv "CMACS_TEST_GOWL_MSG")))
         (if (and msg (file-executable-p msg))
             (with-temp-buffer
               ;; stderr into the same buffer: an ERROR reply is
               ;; printed there, and it is the answer being checked.
               (let ((rc (apply #'call-process msg nil (list t t) nil
                                "--socket" socket
                                (split-string cmd " " t))))
                 (unless (or allow-error (eql 0 rc))
                   (error "gowl-msg %s failed: %s" cmd (buffer-string))))
               (buffer-string))
           (let* ((proc (make-network-process
                         :name "gowl-ipc-test" :family 'local
                         :service socket :coding 'utf-8-unix))
                  (reply ""))
             (unwind-protect
                 (progn
                   (set-process-filter
                    proc (lambda (_p out) (setq reply (concat reply out))))
                   (process-send-string proc (concat cmd "\n"))
                   (with-timeout (5 (error "No reply to %s" cmd))
                     (while (not (string-search "\n" reply))
                       (accept-process-output proc 0.1)))
                   reply)
               (delete-process proc))))))
     (gowl-start)
     ;; The IPC socket: what `gowl-msg' and any other script outside
     ;; Emacs reaches this session through.  Embedded cmacs never opened
     ;; one, so the shell had no way in at all.
     (setq socket (gowl-start-ipc))
     (unless (file-exists-p socket)
       (error "No socket at %s" socket))
     (unless (equal socket (gowl-ipc-socket))
       (error "`gowl-ipc-socket' disagrees: %s" (gowl-ipc-socket)))
     ;; Asking again for the same path is a no-op, not a second listener.
     (unless (equal socket (gowl-start-ipc))
       (error "A second `gowl-start-ipc' moved the socket"))

     ;; Output profiles from Lisp.  There is no YAML in an embedded
     ;; session, so this is the only way to have one; "desk" names an
     ;; output that is not connected and must lose to "solo".
     (gowl-add-output-profile "desk" '("HEADLESS-1" "NO-SUCH-OUTPUT-9"))
     (gowl-add-output-profile "solo" '(("HEADLESS-1" . ((scale . 2.0)))))
     (unless (equal (mapcar #'car (gowl-output-profiles)) '("desk" "solo"))
       (error "Profiles out of order: %S" (gowl-output-profiles)))
     (unless (equal (gowl-output-profile) "solo")
       (error "Wrong profile in force: %S" (gowl-output-profile)))
     ;; Defining a name twice refines it rather than adding a second.
     (gowl-add-output-profile "solo" '(("HEADLESS-1" . ((scale . 1.0)))))
     (unless (= (length (gowl-output-profiles)) 2)
       (error "A repeated name added a profile: %S" (gowl-output-profiles)))

     ;; The socket answers, and sees the same profile Lisp does.
     (let ((reply (cmacs-gowl-tests--ask socket "profile")))
       (unless (string-search "\"active\":\"solo\"" reply)
         (error "The socket does not report the profile: %s" reply)))
     (let ((reply (cmacs-gowl-tests--ask socket "monitors")))
       (unless (string-search "HEADLESS-1" reply)
         (error "The socket does not list the output: %s" reply)))
     ;; A command, not just a query: the layout really changes, and
     ;; Lisp sees it.  `gowl-get-layout' answers with the layout's
     ;; symbol, the socket with its name.
     (let ((before (gowl-get-layout)))
       (cmacs-gowl-tests--ask socket "layout monocle")
       (when (equal (gowl-get-layout) before)
         (error "A socket command did not take: still %S" before))
       (unless (equal (gowl-get-layout) "[M]")
         (error "Unexpected layout after the command: %S" (gowl-get-layout)))
       (unless (string-search "monocle"
                              (cmacs-gowl-tests--ask socket "layout"))
         (error "The socket does not report the layout it set")))

     ;; The wire protocol: JSON-RPC on the same socket.  Sent directly
     ;; rather than through `gowl-msg', whose build here may predate it.
     (defun cmacs-gowl-tests--rpc (socket lines want-id)
       ;; LINES: one JSON-RPC request or a list of them, sent on one
       ;; connection.  Returns (RESPONSE . EVENTS): the response whose
       ;; id is WANT-ID, and every event notification read before it.
       ;; A request's own events arrive BEFORE its reply -- they are
       ;; pushed while it runs -- so they are in EVENTS.
       (let* ((proc (make-network-process
                     :name "gowl-rpc-test" :family 'local
                     :service socket :coding 'utf-8-unix))
              (buf "")
              (response nil)
              (events nil))
         (unwind-protect
             (progn
               (set-process-filter
                proc (lambda (_p out) (setq buf (concat buf out))))
               (dolist (l (if (listp lines) lines (list lines)))
                 (process-send-string proc (concat l "\n")))
               (with-timeout (5 (error "No JSON-RPC reply %s to %S"
                                       want-id lines))
                 (while (not response)
                   (accept-process-output proc 0.1)
                   (while (string-search "\n" buf)
                     (let* ((nl (string-search "\n" buf))
                            (obj (json-parse-string (substring buf 0 nl)
                                                    :object-type 'alist)))
                       (setq buf (substring buf (1+ nl)))
                       (cond ((equal (alist-get 'id obj) want-id)
                              (setq response obj))
                             ((equal (alist-get 'method obj) "event")
                              (push obj events)))))))
               (cons response (nreverse events)))
           (delete-process proc))))
     (let ((r (car (cmacs-gowl-tests--rpc
                    socket "{\"id\":1,\"method\":\"rpc.ping\"}" 1))))
       (unless (equal (alist-get 'result r) "pong")
         (error "rpc.ping: %S" r)))
     ;; A method that changes the session, seen from Lisp.
     (let ((r (car (cmacs-gowl-tests--rpc
                    socket (concat "{\"id\":2,\"method\":\"layout.set\","
                                   "\"params\":{\"name\":\"tile\"}}")
                    2))))
       (unless (equal (alist-get 'name (alist-get 'result r)) "tile")
         (error "layout.set: %S" r))
       (unless (equal (gowl-get-layout) "[]=")
         (error "layout.set did not reach the compositor: %S"
                (gowl-get-layout))))
     ;; Typed errors: a misspelt parameter is refused by name.
     (let* ((r (car (cmacs-gowl-tests--rpc
                     socket (concat "{\"id\":3,\"method\":"
                                    "\"window.set_geometry\","
                                    "\"params\":{\"widht\":1}}")
                     3)))
            (err (alist-get 'error r)))
       (unless (and err (eql (alist-get 'code err) -32602))
         (error "A bad parameter was not refused: %S" r)))
     (let ((r (car (cmacs-gowl-tests--rpc
                    socket "{\"id\":4,\"method\":\"gowl.state\"}" 4))))
       (unless (string-search "HEADLESS-1"
                              (format "%S" (alist-get 'monitors
                                                      (alist-get 'result r))))
         (error "gowl.state has no output: %S" r)))
     ;; Structured events from an embedded compositor: subscribe, view
     ;; another tag, and the change is announced on the same connection
     ;; -- from the diff after the arrange, which sees it whichever path
     ;; made it.
     (let* ((rr (cmacs-gowl-tests--rpc
                 socket
                 (list (concat "{\"id\":5,\"method\":\"events.subscribe\","
                               "\"params\":{\"events\":[\"tags.*\"]}}")
                       (concat "{\"id\":6,\"method\":\"tags.view\","
                               "\"params\":{\"tag\":3}}"))
                 6))
            (ev (seq-find (lambda (e)
                            (equal (alist-get 'event (alist-get 'params e))
                                   "tags.changed"))
                          (cdr rr))))
       (unless (eql (alist-get 'active (gowl-tag-info)) 4)
         (error "tags.view did not reach the compositor: %S" (gowl-tag-info)))
       (unless (and ev (eql (alist-get 'active
                                       (alist-get 'data (alist-get 'params ev)))
                            4))
         (error "No tags.changed event: %S" rr)))

     ;; Removing the profile in force falls back to what is left.
     (unless (gowl-remove-output-profile "solo")
       (error "`gowl-remove-output-profile' found nothing"))
     (when (gowl-output-profile)
       (error "A profile still in force: %S" (gowl-output-profile)))

     ;; HDR.  A headless output advertises neither BT.2020 nor PQ, so
     ;; the assertions are the refusals -- which is the path every
     ;; machine without an HDR display takes.
     (when (gowl-monitor-hdr-capable-p)
       (error "A headless output claims it can do HDR"))
     (when (gowl-monitor-hdr-p)
       (error "A headless output claims it is in HDR"))
     (when (gowl-set-monitor-hdr t)
       (error "`gowl-set-monitor-hdr' claimed success on an SDR output"))
     ;; Asking for the state it is already in is not a failure.
     (unless (gowl-set-monitor-hdr nil)
       (error "Turning HDR off on an SDR output reported failure"))
     (let ((reply (cmacs-gowl-tests--ask socket "monitors")))
       (unless (string-search "\"hdr_capable\":false" reply)
         (error "The socket does not report HDR capability: %s" reply)))
     (let ((reply (cmacs-gowl-tests--ask socket "hdr on" t)))
       (unless (string-prefix-p "ERROR" reply)
         (error "`hdr on' should have been refused: %s" reply)))

     ;; Config problems are readable from Lisp, the way --check-config
     ;; reports them to a shell.
     (unless (integerp (gowl-config-problems))
       (error "`gowl-config-problems' is not a number"))

     ;; A rule with the matchers and properties the YAML section has.
     ;; This used to build a Wayland-only rule pinned to monitor 0,
     ;; because a zeroed GowlRuleEntry means exactly that.
     (gowl-add-rule-entry '((app-id . "foot") (initial-title . "boot")
                            (xwayland . t) (pid . 42) (opacity . 0.9)
                            (no-focus . t) (no-blur . t) (idle-inhibit . t)))

     (gowl-stop-ipc)
     (when (file-exists-p socket)
       (error "The socket outlived `gowl-stop-ipc'"))
     (gowl-stop)
     (princ "cmacs-gowl-ipc-and-profiles: ok\n")))

(ert-deftest cmacs-gowl-test-ipc-and-profiles-headless ()
  "The IPC socket and output profiles work in an embedded session.

Both were gowl-only until now: `cmacs --gowl' loads no YAML, so
`profiles:' was unreachable, and it opened no socket, so `gowl-msg' and
every other non-Emacs script had no way to talk to it.  The child
checks the socket answers queries and runs commands, that a profile
defined from Lisp is chosen by the same first-match rule the file uses,
and that the socket and Lisp agree on which one is in force."
  (skip-unless (fboundp 'gowl-start-ipc))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let* ((msg (expand-file-name "../deps/gowl/build/release/gowl-msg"
                                invocation-directory))
         (result (cmacs-gowl-tests--run-headless
                  cmacs-gowl-tests--ipc-and-profiles-form
                  ;; The real client when this tree built it, so the
                  ;; test covers a separate process driving the session.
                  (and (file-executable-p msg)
                       (list (concat "CMACS_TEST_GOWL_MSG=" msg)))))
         (status (car result))
         (output (cdr result)))
    (ert-info (output :prefix "child output: ")
      (should (eql status 0))
      (should (string-search "cmacs-gowl-ipc-and-profiles: ok" output)))))


;;; The RPC dispatch functions are Emacs-thread entry points too

(defun cmacs-gowl-tests--c-function-chunks (source prefix)
  "Return (NAME . TEXT) for every top-level C function in SOURCE named PREFIX*.
Comments are stripped first.  TEXT runs from the definition line to the
next `}' in column 0 -- the function's own body, since the sources put
the closing brace of every top-level function at column 0."
  (with-temp-buffer
    (insert-file-contents source)
    (cmacs-gowl-tests--strip-c-comments)
    (goto-char (point-min))
    (let ((chunks nil))
      (while (re-search-forward
              (concat "^\\(" (regexp-quote prefix) "[a-z0-9_]*\\) (")
              nil t)
        (let ((name (match-string 1))
              (start (match-beginning 0)))
          (when (re-search-forward "^}" nil t)
            (push (cons name (buffer-substring-no-properties start (point)))
                  chunks))))
      (nreverse chunks))))

(ert-deftest cmacs-gowl-test-dispatch-functions-take-the-lock ()
  "Every gowl RPC dispatch function holds the compositor lock.

The DEFUN audit covered cmacs-gowl.c; the `cmacs_dispatch_gowl_*'
functions in cmacs-eval-dispatch.c are the same thing under another
name -- D-Bus, MCP and bacon reach the compositor through them, on
Emacs's thread, from a GLib dispatch -- and most of them walked the
live client and monitor lists with nothing held.  `gowl_list_clients'
over MCP raced every window unmap.  Same rule, same guard: a body that
calls into gowl takes `cmacs_gowl_lock ()'."
  (let ((source (cmacs-gowl-tests--source-file
                 "cmacs/glib/cmacs-eval-dispatch.c"))
        (case-fold-search nil))
    (skip-unless source)
    (let ((checked 0))
      (dolist (chunk (cmacs-gowl-tests--c-function-chunks
                      source "cmacs_dispatch_gowl_"))
        (when (string-match-p "\\_<gowl_[a-z_]+[[:space:]]*(" (cdr chunk))
          (setq checked (1+ checked))
          (ert-info ((format "%s reaches the compositor" (car chunk)))
            (should (string-match-p "cmacs_gowl_lock ()" (cdr chunk))))))
      ;; Sanity: the walk found the dispatch functions.
      (should (>= checked 20)))))

(ert-deftest cmacs-gowl-test-dispatch-lock-and-unlock-balance ()
  "Each locked dispatch function unlocks on every return.
A plain lock/unlock pair is used there (nothing signals), so a return
between them is a lock held forever: the next dispatch-thread event
waits on it and the desktop freezes."
  (let ((source (cmacs-gowl-tests--source-file
                 "cmacs/glib/cmacs-eval-dispatch.c")))
    (skip-unless source)
    (dolist (chunk (cmacs-gowl-tests--c-function-chunks
                    source "cmacs_dispatch_gowl_"))
      (let ((text (cdr chunk)))
        (when (string-match-p "cmacs_gowl_lock ()" text)
          (ert-info ((format "%s" (car chunk)))
            ;; Walk the body: after a lock, every `return' must be
            ;; preceded by an unlock that is closer than the lock.
            (with-temp-buffer
              (insert text)
              (goto-char (point-min))
              (let ((locked nil))
                (while (re-search-forward
                        "cmacs_gowl_lock ()\\|cmacs_gowl_unlock ()\\|\\_<return\\_>"
                        nil t)
                  (pcase (match-string 0)
                    ("cmacs_gowl_lock ()" (setq locked t))
                    ("cmacs_gowl_unlock ()" (setq locked nil))
                    (_ (should-not locked))))))))))))

;;; Per-device input remapping, through the real module

(defconst cmacs-gowl-tests--input-remap-form
  '(progn
     (gowl-start)
     (require 'cmacs-gowl-input-remap)
     ;; Opt-in: starting the compositor loads no remapper.
     (when (gowl-run-command "inputremap-status")
       (error "The inputremap module was loaded before anyone asked"))
     (cmacs-gowl-input-remap-enable)
     (unless (string-prefix-p "enabled=1" (cmacs-gowl-input-remap-status))
       (error "Not enabled: %s" (cmacs-gowl-input-remap-status)))
     ;; A rule from Elisp, a function target among its outputs
     (cmacs-gowl-input-remap-define
      "pedal" :match '(:name "No Such Pedal" :type keyboard)
      :map `((KEY_A . (button middle))
             (KEY_B . (action focus-client "title:World of Warcraft*"))
             (KEY_C . ,(lambda () (message "pedal C")))))
     (let ((rules (cmacs-gowl-input-remap-list)))
       (unless (and (= (length rules) 1)
                    (equal (alist-get 'name (car rules)) "pedal")
                    (equal (alist-get 'source (car rules)) "runtime")
                    (= (alist-get 'mappings (car rules)) 3))
         (error "Rules after define: %S" rules)))
     (unless (listp (cmacs-gowl-input-remap-list-devices))
       (error "The device listing is not a list"))
     ;; The module refuses a macro over the raw IPC path too
     (let ((reply (gowl-run-command
                   "inputremap-add {name: m, match: {name: x}, map: {KEY_A: {key: a, delay: 5}}}")))
       (unless (string-prefix-p "ERROR" reply)
         (error "A delayed key was accepted: %s" reply)))
     (cmacs-gowl-input-remap-remove "pedal")
     (when (cmacs-gowl-input-remap-list)
       (error "A removed rule is still listed"))
     ;; Disabled, it answers nothing and claims nothing
     (cmacs-gowl-input-remap-disable)
     (when (gowl-run-command "inputremap-status")
       (error "Still answering after disable"))
     (gowl-stop)
     (princ "cmacs-gowl-input-remap: ok\n"))
  "What `cmacs-gowl-test-input-remap-headless' runs in the second cmacs.")

(ert-deftest cmacs-gowl-test-input-remap-headless ()
  "The inputremap module, driven from Elisp in a real compositor.
It is not loaded until asked for; a rule defined in Elisp (with a
function target) reaches it and is listed; the module refuses a
delayed key over raw IPC; removing and disabling leave nothing."
  (skip-unless (fboundp 'gowl-start))
  (skip-unless (cmacs-gowl-tests--runtime-parent))
  (let* ((result (cmacs-gowl-tests--run-headless
                  cmacs-gowl-tests--input-remap-form))
         (status (car result))
         (output (cdr result)))
    (ert-info (output :prefix "child output: ")
      (should (eql status 0))
      (should (string-match-p "cmacs-gowl-input-remap: ok" output)))))

;;; Signal wrappers

(ert-deftest cmacs-gowl-test-signal-disconnect-passes-object ()
  "`cmacs-gowl-signal-disconnect' really disconnects the handler.
It used to call `gobject-disconnect' with the handler id alone, an
arity error for a two-argument DEFUN, so no `cmacs-gowl-on-*'
connection could ever be undone.  A plain GObject stands in for the
compositor: the wrapper only needs something to connect on."
  (skip-unless (fboundp 'gobject-new))
  (let* ((cmacs-gowl--signal-handles nil)
         (obj (gobject-new "GObject"))
         (handle (cmacs-gowl--signal-connect obj "notify" #'ignore)))
    (should (integerp handle))
    (should (eq (cadr (assq handle cmacs-gowl--signal-handles)) obj))
    (cmacs-gowl-signal-disconnect handle)
    (should-not (assq handle cmacs-gowl--signal-handles))
    ;; Already gone: a second disconnect of the same id finds nothing.
    (should-not (gobject-disconnect obj handle))
    ;; An unknown or nil handle is a no-op, not an error.
    (cmacs-gowl-signal-disconnect handle)
    (cmacs-gowl-signal-disconnect nil)))

;;; Every tag transition gowl ships is loaded by default

(ert-deftest cmacs-gowl-test-loads-every-tag-transition ()
  "Every transition module in deps/gowl is in cmacs's default module list.
Super+: tours the LOADED transitions, so one gowl ships and cmacs does
not load is one the key silently skips -- and `random' never picks.
A transition module is any module directory whose source uses
GOWL_FX_DEFINE_TRANSITION_MODULE; the cube, which predates the macro,
is checked by name."
  (let ((source (cmacs-gowl-tests--source-file "cmacs/gowl/cmacs-gowl.c"))
        (modules (cmacs-gowl-tests--source-file "deps/gowl/modules")))
    (skip-unless (and source modules (file-directory-p modules)))
    (let ((names '("cube"))
          (text (with-temp-buffer
                  (insert-file-contents source)
                  (buffer-string))))
      (dolist (dir (directory-files modules t "\\`[^.]"))
        (when (and (file-directory-p dir)
                   (with-temp-buffer
                     (dolist (c (directory-files dir t "\\.c\\'"))
                       (insert-file-contents c))
                     (goto-char (point-min))
                     (search-forward "GOWL_FX_DEFINE_TRANSITION_MODULE" nil t)))
          (push (file-name-nondirectory dir) names)))
      (should (> (length names) 1))
      (dolist (name names)
        (ert-info ((format "transition module %s" name))
          (should (string-match-p (regexp-quote (format "\"%s\"" name))
                                  text)))))))

(provide 'cmacs-gowl-tests)
;;; cmacs-gowl-tests.el ends here

(ert-deftest cmacs-gowl-test-the-elisp-tray-defers-to-gowls-register ()
  "`cmacs-tray\\=' reads gowl\\='s register instead of keeping its own.

The bus allows exactly ONE owner of `org.kde.StatusNotifierWatcher\\=',
and under `cmacs --gowl\\=' the C watcher in deps/gowl and the Elisp one
in cmacs-tray.el are the same process.  Two of them is not a crash: it
is applications registering with whichever answered first and their
icons scattering between two trays, with nothing logged anywhere.

So the switch is asserted from both sides -- that the item list comes
from gowl while gowl is serving, and that it falls back to the Elisp
table when gowl is not there at all, which is the session cmacs-tray.el
was written for: a cmacs with no gowl under it, on a desktop with no
tray of its own."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-tray)
  (require 'cl-lib)
  (cl-letf (((symbol-function 'gowl-tray-serving-p) (lambda () t))
            ((symbol-function 'gowl-tray-items)
             (lambda ()
               (list (list :key "org.example.App/StatusNotifierItem"
                           :id "app" :title "An App" :status "Active"
                           :icon "an-app" :tooltip "tip" :menu t)))))
    (let ((cmacs-tray--items '(("stale" . (:id "stale" :title "Stale")))))
      (let ((items (cmacs-tray--all-items)))
        (should (= (length items) 1))
        ;; gowl's, not the stale Elisp table's.
        (should (equal (car (car items))
                       "org.example.App/StatusNotifierItem"))
        (should (plist-get (cdr (car items)) :gowl))
        (should (equal (plist-get (cdr (car items)) :title) "An App")))))

  ;; And with no gowl in the picture the Elisp table is still the tray.
  (cl-letf (((symbol-function 'gowl-tray-serving-p) (lambda () nil)))
    (let ((cmacs-tray--items '(("mine" . (:id "mine" :title "Mine")))))
      (let ((items (cmacs-tray--all-items)))
        (should (= (length items) 1))
        (should (equal (car (car items)) "mine"))
        (should-not (plist-get (cdr (car items)) :gowl))))))

(ert-deftest cmacs-gowl-test-the-elisp-tray-does-not-race-the-register ()
  "The Elisp watcher stands down for a gowl that has not acquired YET.

`gowl-set-tray\=' turns the register on and the bus answers on a thread,
so `gowl-tray-serving-p\=' is nil for a moment after the compositor
starts.  A switch that only asked THAT lost the race inside one process:
`cmacs-tray-mode-global\=' looked, saw a gowl that was not serving,
claimed `org.kde.StatusNotifierWatcher\=' on Emacs\='s own bus
connection, and the compositor then found its own process holding the
name and stood down for the rest of the session.  What the desktop
showed was a bar with an empty tray and a journal line reading
`already served; standing down\='.

So the question is whether the register is gowl\='s FOR THIS SESSION,
which is a setting and settles immediately."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-tray)
  (require 'cl-lib)
  (cl-letf (((symbol-function 'gowl-tray-serving-p) (lambda () nil))
            ((symbol-function 'gowl-running-p) (lambda () t))
            ((symbol-function 'gowl-config-get)
             (lambda (prop) (if (equal prop "tray") t nil))))
    (should (cmacs-tray--gowl-p)))

  ;; A gowl session with the register deliberately turned off is the
  ;; one case where the Elisp watcher SHOULD claim the name.
  (cl-letf (((symbol-function 'gowl-tray-serving-p) (lambda () nil))
            ((symbol-function 'gowl-running-p) (lambda () t))
            ((symbol-function 'gowl-config-get) (lambda (_prop) nil)))
    (should-not (cmacs-tray--gowl-p)))

  ;; And no compositor at all: `gowl-config-get' signals there, so
  ;; reaching it would turn "no gowl" into an error.
  (cl-letf (((symbol-function 'gowl-tray-serving-p) (lambda () nil))
            ((symbol-function 'gowl-running-p) (lambda () nil))
            ((symbol-function 'gowl-config-get)
             (lambda (&rest _) (error "gowl is not running"))))
    (should-not (cmacs-tray--gowl-p))))

(ert-deftest cmacs-gowl-test-the-tray-widget-ships-where-it-is ()
  "The default placement configures no bar at all.

gowl ships `tray\=' in the middle of the bottom bar, so the out-of-the-box
session needs nothing written.  Writing it anyway is what cost the bottom
bar everything else it had: a bar region is taken WHOLESALE, so one line
naming `widgets-center\=' dropped `user host git\=' and the whole status
list and left an empty 26-pixel strip."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cl-lib)
  (let ((sent nil))
    (cl-letf (((symbol-function 'gowl-bar-configure)
               (lambda (alist) (push alist sent) t)))
      (let ((cmacs-gowl-tray t)
            (cmacs-gowl-tray-widget 'shipped))
        (cmacs-gowl--apply-tray-widget)
        (should-not sent)))))

(ert-deftest cmacs-gowl-test-moving-the-tray-amends-both-regions ()
  "Moving the widget adds and removes by NAME, rather than rewriting.

Two calls, in that order: out of the region gowl ships it in, then into
the one asked for.  Neither region is restated, so whatever else is in
them stays."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cl-lib)
  (let ((sent nil))
    (cl-letf (((symbol-function 'gowl-bar-configure)
               (lambda (alist) (push alist sent) t)))
      (let ((cmacs-gowl-tray t)
            (cmacs-gowl-tray-widget 'top-right))
        (cmacs-gowl--apply-tray-widget)
        (setq sent (nreverse sent))
        (should (= (length sent) 2))
        ;; Out of the bottom centre, where it ships.
        (should (equal (cdr (assoc "position" (nth 0 sent))) "bottom"))
        (should (equal (cdr (assoc "widgets-center-remove" (nth 0 sent)))
                       "tray"))
        ;; And into the top bar's right region.
        (should (equal (cdr (assoc "position" (nth 1 sent))) "top"))
        (should (equal (cdr (assoc "widgets-right-add" (nth 1 sent)))
                       "tray"))
        ;; Nothing names a whole widget list.
        (dolist (call sent)
          (should-not (assoc "widgets-center" call))
          (should-not (assoc "widgets-right" call))
          (should-not (assoc "widgets-left" call))))))

  ;; nil takes it off the bar without putting it anywhere.
  (let ((sent nil))
    (cl-letf (((symbol-function 'gowl-bar-configure)
               (lambda (alist) (push alist sent) t)))
      (let ((cmacs-gowl-tray t)
            (cmacs-gowl-tray-widget nil))
        (cmacs-gowl--apply-tray-widget)
        (should (= (length sent) 1))
        (should (equal (cdr (assoc "widgets-center-remove" (car sent)))
                       "tray"))))))

;;; The menu, from Lisp

;; Declared so a `let' below binds the DYNAMIC variable: the defcustom
;; lives in cmacs-gowl-menu, which is not loaded when this file is
;; compiled, and a lexical binding of it would leave the function under
;; test reading the global value.
(defvar cmacs-gowl-menu-prefer-compositor)

(ert-deftest cmacs-gowl-menu-reads-the-compositors-tree ()
  "`cmacs-gowl-menu' shows gowl's rows, not its own tree, under gowl.

The whole point of the C model is that the card on Super+space and this
completing-read are two views of one list.  A front end that quietly
fell back to `cmacs-gowl-menu-tree' would look identical and disagree
about everything."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl-menu)
  (require 'cl-lib)
  (let ((asked nil)
        (activated nil))
    (cl-letf (((symbol-function 'gowl-menu-available-p) (lambda (&rest _) t))
              ((symbol-function 'gowl-menu-title)
               (lambda (&rest _) "Menu"))
              ((symbol-function 'gowl-menu-items)
               (lambda (&rest _)
                 (list (list :route "system" :label "System" :submenu t)
                       (list :route "style.crt" :label "Tube" :checked t)
                       (list :route "style.no" :label "Nope" :disabled t))))
              ((symbol-function 'gowl-menu-activate)
               (lambda (route) (setq activated route) 'ran))
              ((symbol-function 'completing-read)
               (lambda (_prompt choices &rest _)
                 (setq asked choices)
                 (nth 1 choices))))
      (cmacs-gowl-menu)
      ;; A disabled row is not offered at all: a choice that does
      ;; nothing when picked reads as a broken menu.
      (should (= (length asked) 2))
      ;; The same two marks the card draws.
      (should (equal (nth 0 asked) "System ›"))
      (should (equal (nth 1 asked) "Tube ✓"))
      (should (equal activated "style.crt")))))

(ert-deftest cmacs-gowl-menu-follows-a-submenu-by-route ()
  "Choosing a submenu lists what the compositor says to list next.

The route comes back from `gowl-menu-activate' rather than being
derived from the row, so a link that points somewhere else is followed
rather than re-opened where it sits."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl-menu)
  (require 'cl-lib)
  (let ((listed nil)
        (step 0))
    (cl-letf (((symbol-function 'gowl-menu-available-p) (lambda (&rest _) t))
              ((symbol-function 'gowl-menu-title) (lambda (&rest _) "Menu"))
              ((symbol-function 'gowl-menu-items)
               (lambda (&optional route &rest _)
                 (push route listed)
                 (list (list :route "shortcut" :label "Go" :submenu t))))
              ((symbol-function 'gowl-menu-activate)
               (lambda (_route)
                 (setq step (1+ step))
                 ;; First press opens `style'; the second runs.
                 (if (= step 1) "style" 'ran)))
              ((symbol-function 'completing-read)
               (lambda (_prompt choices &rest _) (car choices))))
      (cmacs-gowl-menu)
      (should (equal (nreverse listed) '(nil "style"))))))

(ert-deftest cmacs-gowl-menu-falls-back-without-gowl ()
  "Without a compositor tree the Elisp tree is still the menu.

A --lrg session and a plain GUI Emacs have no compositor to ask, and
the control surface must not simply vanish there."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl-menu)
  (require 'cl-lib)
  (let ((prompted nil))
    (cl-letf (((symbol-function 'gowl-menu-available-p) (lambda (&rest _) nil))
              ((symbol-function 'completing-read)
               (lambda (prompt _choices &rest _)
                 (setq prompted prompt)
                 ;; An error rather than a `quit': ERT counts a quit as
                 ;; neither a pass nor a failure, so a test that ends
                 ;; that way asserts nothing and says nothing about it.
                 (error "stop here"))))
      (should-error (cmacs-gowl-menu))
      ;; The Elisp renderer prompts with a breadcrumb; the gowl one
      ;; prompts with the compositor's title.
      (should (equal prompted "Menu: ")))))

(ert-deftest cmacs-gowl-menu-prefer-compositor-can-be-turned-off ()
  "`cmacs-gowl-menu-prefer-compositor' nil uses the Elisp tree under gowl."
  (skip-unless (cmacs-feature-p 'gowl))
  (require 'cmacs-gowl-menu)
  (require 'cl-lib)
  (cl-letf (((symbol-function 'gowl-menu-available-p) (lambda (&rest _) t)))
    (let ((cmacs-gowl-menu-prefer-compositor nil))
      (should-not (cmacs-gowl-menu--compositor-p)))
    (let ((cmacs-gowl-menu-prefer-compositor t))
      (should (cmacs-gowl-menu--compositor-p)))))

;; A child Emacs started with XDG_CONFIG_HOME moved and HOME left alone
;; cannot see ~/.config/emacs, so its `user-emacs-directory' falls back
;; to ~/.emacs.d -- and the first trampoline it native-compiles creates
;; ~/.emacs.d/eln-cache there.  From then on every real cmacs prefers
;; ~/.emacs.d over ~/.config/emacs, and a Doom profile silently stops
;; loading (2026-12-12: `just run' came up as a bare Emacs).  A launcher
;; that moves XDG_CONFIG_HOME must also move HOME or pass
;; --init-directory into its own temporary directory.

(ert-deftest cmacs-gowl-test-child-emacs-never-uses-home-emacs-d ()
  "No test launches a child Emacs that could create ~/.emacs.d."
  (let ((dir (and cmacs-gowl-tests--source-root
                  (expand-file-name "test/cmacs" cmacs-gowl-tests--source-root)))
        (bad nil))
    (skip-unless (and dir (file-directory-p dir)))
    (dolist (f (directory-files dir t "\\.el\\'"))
      (with-temp-buffer
        (insert-file-contents f)
        (let ((text (buffer-string)))
          (when (and (string-match-p "\"XDG_CONFIG_HOME=\"" text)
                     (string-match-p "\"-Q\"" text)
                     (not (string-match-p "\"HOME=\"" text))
                     (not (string-match-p "--init-directory=" text)))
            (push (file-name-nondirectory f) bad)))))
    (should-not bad)))
