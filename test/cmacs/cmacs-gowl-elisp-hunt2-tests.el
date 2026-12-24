;;; cmacs-gowl-elisp-hunt2-tests.el --- Second gowl Elisp bug hunt -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Regressions from the second 2026-12-11 review of the Elisp half of
;; `cmacs --gowl' (hunt2-cmacs-elisp.org).  Each test names the finding
;; it guards.  The C DEFUNs are `cl-letf' stubs taking &rest, so nothing
;; here needs a compositor; the two findings whose fix is C-only (the
;; unplugged monitor's accessors, the recording hook's runner) are
;; covered by a gowl GTest and by a source guard respectively.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-gowl)
(require 'cmacs-gowl-focus)
(require 'cmacs-gowl-stage)
(require 'cmacs-gowl-emoji)
(require 'cmacs-gowl-stickers)
(require 'cmacs-gowl-hotkey)
(require 'cmacs-gowl-broadcast)
(require 'cmacs-gowl-gabbrev)

(defvar IS-GOWL)

;;;; 1. monitor-removed: entries are judged by their own monitor

(ert-deftest cmacs-gowl-hunt2-test-unbridge-by-own-monitor ()
  "An unplugged monitor's bridges go; a replugged one of that name stays.
The handler runs after the output is freed, so it must not need the
removed monitor's name -- and with a monitor unplugged and plugged
straight back, its name is also the live one's."
  (let* ((old (list 'mon "DP-1" 'gone))
         (new (list 'mon "DP-1" 'live))
         (other (list 'mon "eDP-1" 'live))
         (disconnected nil)
         (cmacs-gowl--monitor-bridges
          (list (cons "DP-1" (cons old 1))
                (cons "DP-1" (cons new 2))
                (cons "eDP-1" (cons other 3)))))
    (cl-letf (((symbol-function 'gowl-monitor-info)
               (lambda (m &rest _)
                 (list (cons 'name (nth 1 m))
                       (cons 'gone (eq (nth 2 m) 'gone)))))
              ((symbol-function 'gowl-list-monitors)
               (lambda (&rest _) (list new other)))
              ((symbol-function 'gobject-disconnect)
               (lambda (_obj handle &rest _) (push handle disconnected))))
      (cmacs-gowl--unbridge-monitor old)
      (should (equal disconnected '(1)))
      (should (equal (mapcar #'cddr cmacs-gowl--monitor-bridges) '(2 3))))))

(ert-deftest cmacs-gowl-hunt2-test-monitor-removed-doc-honest ()
  "The hook no longer promises the monitor is readable while it runs."
  (let ((doc (documentation-property 'cmacs-gowl-monitor-removed-functions
                                     'variable-documentation)))
    (should-not (string-match-p "still readable" doc))
    (should (string-match-p "GONE" doc))))

;;;; 2. a prefix-key redirect survives the minibuffer it opened

(defmacro cmacs-gowl-hunt2--with-redirect (&rest body)
  "Run BODY with a fake non-sticky redirect; `pops' counts restores."
  (declare (indent 0))
  `(let ((pops 0)
         (depth 0)
         (active t)
         (cmacs-gowl-focus--redirect-depth nil))
     (cl-letf (((symbol-function 'gowl-focus-redirect-active-p)
                (lambda (&rest _) active))
               ((symbol-function 'gowl-focus-redirect-sticky-p)
                (lambda (&rest _) nil))
               ((symbol-function 'gowl-return-focus-to-embed)
                (lambda (&rest _) (setq active nil) (cl-incf pops)))
               ((symbol-function 'cmacs-gowl-focus--depth)
                (lambda () depth)))
       ,@body)))

(ert-deftest cmacs-gowl-hunt2-test-focus-kept-inside-minibuffer ()
  "Commands inside the prefix command's minibuffer do not pop focus.
M-x then a typed character used to send the rest of the command name
to the embed."
  (cmacs-gowl-hunt2--with-redirect
    ;; M-x: `execute-extended-command' starts at depth 0 ...
    (cmacs-gowl-focus--pre-command)
    ;; ... and opens a minibuffer, where `self-insert-command' runs.
    (setq depth 1)
    (cmacs-gowl-focus--pre-command)
    (cmacs-gowl-focus--post-command)
    (cmacs-gowl-focus--pre-command)
    (cmacs-gowl-focus--post-command)
    (should (= pops 0))
    ;; RET: the minibuffer closes, M-x's command finishes at depth 0.
    (setq depth 0)
    (cmacs-gowl-focus--post-command)
    (should (= pops 1))
    (should-not cmacs-gowl-focus--redirect-depth)))

(ert-deftest cmacs-gowl-hunt2-test-focus-popped-after-abort ()
  "Aborting the minibuffer pops the redirect without another command."
  (cmacs-gowl-hunt2--with-redirect
    (cmacs-gowl-focus--pre-command)
    (setq depth 1)
    (cmacs-gowl-focus--post-command)
    (should (= pops 0))
    ;; C-g: the exit hook runs, then the throw lands at top level.
    (let ((scheduled nil))
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (_time _repeat fn &rest args)
                   (push (cons fn args) scheduled))))
        (cmacs-gowl-focus--minibuffer-exit))
      (setq depth 0)
      (dolist (s scheduled) (apply (car s) (cdr s))))
    (should (= pops 1))))

(ert-deftest cmacs-gowl-hunt2-test-focus-plain-command-pops ()
  "A prefix command with no minibuffer still pops after it finishes."
  (cmacs-gowl-hunt2--with-redirect
    (cmacs-gowl-focus--pre-command)
    (cmacs-gowl-focus--post-command)
    (should (= pops 1))))

;;;; 3. re-peeking a staged window leaves one timer

(defun cmacs-gowl-hunt2--peek-timers ()
  "Live timers running `cmacs-gowl-stage--peek-tick'."
  (cl-count-if (lambda (tm) (eq (timer--function tm)
                                #'cmacs-gowl-stage--peek-tick))
               timer-list))

(ert-deftest cmacs-gowl-hunt2-test-peek-twice-one-timer ()
  "A second peek at the same window cancels the first one's timer."
  (let ((before (cmacs-gowl-hunt2--peek-timers))
        (buf nil))
    (cl-letf (((symbol-function 'cmacs-gowl-stage--describe)
               (lambda (&rest _) "hunt2 test window"))
              ((symbol-function 'pop-to-buffer)
               (lambda (b &rest _) (setq buf b)))
              ;; Long interval: the ticks must not run during the test.
              (cmacs-gowl-stage-peek-interval 3600))
      (unwind-protect
          (progn
            (cmacs-gowl-stage-peek 'client)
            (cmacs-gowl-stage-peek 'client)
            (should (= (cmacs-gowl-hunt2--peek-timers) (1+ before))))
        (when (buffer-live-p buf) (kill-buffer buf))))
    (should (= (cmacs-gowl-hunt2--peek-timers) before))))

;;;; 4. the focused window's app id, and no empty glob

(ert-deftest cmacs-gowl-hunt2-test-focused-app-reads-alist ()
  "`gowl-client-info' is an alist; the default app id comes from it."
  (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
            ((symbol-function 'gowl-focused-client) (lambda (&rest _) 'c))
            ((symbol-function 'gowl-client-info)
             (lambda (&rest _) '((title . "x") (app-id . "firefox")))))
    (should (equal (cmacs-gowl-emoji--focused-app) "firefox"))
    (should (equal (cmacs-gowl-stickers--focused-app) "firefox"))))

(ert-deftest cmacs-gowl-hunt2-test-empty-glob-refused ()
  "An empty app glob is refused and never saved."
  (let ((saved nil))
    (cl-letf (((symbol-function 'customize-save-variable)
               (lambda (&rest a) (push a saved)))
              ((symbol-function 'customize-set-variable)
               (lambda (&rest a) (push a saved))))
      (should-error (cmacs-gowl-stickers-deny-app "") :type 'user-error)
      (should-error (cmacs-gowl-stickers-allow-app "  ") :type 'user-error)
      (should-error (cmacs-gowl-emoji-deny-app "") :type 'user-error)
      (should-error (cmacs-gowl-emoji-allow-app nil) :type 'user-error))
    (should-not saved)
    (should (equal (cmacs-gowl-stickers--check-glob " kitty ") "kitty"))))

;;;; 5. the recording hook runs each function on its own

(defconst cmacs-gowl-hunt2-tests--this-file
  (or load-file-name buffer-file-name)
  "This file; taken at load time, `load-file-name' is nil in a test.")

(ert-deftest cmacs-gowl-hunt2-test-recording-hook-isolated ()
  "The recording-finished hook is not run with a bare `run-hook-with-args'.
That stopped at the first function that signalled, so a user handler
ahead of `cmacs-gowl-record-stop-and-wait''s catcher made the wait
spin out its whole timeout.  Source guard: the hook needs a real
recording to fire."
  (let* ((src (expand-file-name "../../cmacs/gowl/cmacs-gowl.c"
                                (file-name-directory
                                 cmacs-gowl-hunt2-tests--this-file)))
         (body (with-temp-buffer
                 (insert-file-contents src)
                 (goto-char (point-min))
                 (re-search-forward "^cmacs_gowl_recording_done_idle")
                 (buffer-substring (point)
                                   (progn (re-search-forward "^}") (point))))))
    (should-not (string-match-p "Qrun_hook_with_args" body))
    (should (string-match-p "cmacs_gowl_recording_hook_funcall" body))))

;;;; 6. bar title sync follows the compositor, not IS-GOWL

(ert-deftest cmacs-gowl-hunt2-test-bar-title-gated-on-running ()
  "The title is sent while gowl runs, whatever `IS-GOWL' says."
  (let ((sent nil)
        (running t)
        (cmacs-gowl-bar--last-title nil))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) running))
              ((symbol-function 'gowl-bar-set-title)
               (lambda (title &rest _) (push title sent))))
      (with-temp-buffer
        (rename-buffer "hunt2-title" t)
        ;; Not defined at all (any config but one): still synced.
        (cmacs-gowl-bar--update-title)
        (should (equal sent (list (buffer-name))))
        ;; Defined and t, but the compositor stopped: nothing sent.
        (setq sent nil running nil cmacs-gowl-bar--last-title nil)
        (let ((IS-GOWL t))
          (cmacs-gowl-bar--update-title))
        (should-not sent)))))

(ert-deftest cmacs-gowl-hunt2-test-bar-sync-hooks-removed ()
  "Enabling adds named window hooks; disabling takes them off again."
  (let ((window-buffer-change-functions nil)
        (window-selection-change-functions nil))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) nil)))
      (cmacs-gowl-bar-sync-enable)
      (should (memq #'cmacs-gowl-bar--on-window-change
                    window-buffer-change-functions))
      (should (memq #'cmacs-gowl-bar--on-window-change
                    window-selection-change-functions))
      (cmacs-gowl-bar-sync-disable)
      (should-not window-buffer-change-functions)
      (should-not window-selection-change-functions))))

;;;; 7. module events are handled from a timer, in order

(defmacro cmacs-gowl-hunt2--with-deferred (pre &rest body)
  "Run BODY with PRE's event queue fresh; `drain' runs what was queued."
  (declare (indent 1))
  (let ((queue (intern (format "%s--event-queue" pre)))
        (timer (intern (format "%s--event-timer" pre)))
        (drainer (intern (format "%s--drain-events" pre))))
    `(let ((,queue nil)
           (,timer nil))
       (cl-flet ((drain ()
                   (when (timerp ,timer) (cancel-timer ,timer))
                   (,drainer)))
         (unwind-protect
             (progn ,@body)
           (when (timerp ,timer) (cancel-timer ,timer)))))))

(ert-deftest cmacs-gowl-hunt2-test-hotkey-events-deferred ()
  "Hotkey user hooks never run inside the module-event signal."
  (let ((fired nil)
        (changed nil)
        (cmacs-gowl-hotkey--mode nil)
        (cmacs-gowl-hotkey-fired-functions nil)
        (cmacs-gowl-hotkey-changed-functions nil))
    (add-hook 'cmacs-gowl-hotkey-fired-functions (lambda (id) (push id fired)))
    (add-hook 'cmacs-gowl-hotkey-changed-functions
              (lambda (_what v) (push v changed)))
    (cmacs-gowl-hunt2--with-deferred cmacs-gowl-hotkey
      (cmacs-gowl-hotkey--on-module-event "hotkey" "fired a")
      (cmacs-gowl-hotkey--on-module-event "hotkey" "mode one")
      (cmacs-gowl-hotkey--on-module-event "hotkey" "mode two")
      (cmacs-gowl-hotkey--on-module-event "broadcast" "fired b")
      (should-not fired)
      (should-not changed)
      (drain)
      (should (equal fired '("a")))
      (should (equal (reverse changed) '("one" "two")))
      (should (equal cmacs-gowl-hotkey--mode "two")))))

(ert-deftest cmacs-gowl-hunt2-test-broadcast-events-deferred ()
  "The broadcast changed hook never runs inside the signal."
  (let ((seen nil)
        (cmacs-gowl-broadcast--on nil)
        (cmacs-gowl-broadcast--team nil)
        (cmacs-gowl-broadcast-changed-functions nil))
    (add-hook 'cmacs-gowl-broadcast-changed-functions
              (lambda (state detail) (push (list state detail) seen)))
    (cmacs-gowl-hunt2--with-deferred cmacs-gowl-broadcast
      (cmacs-gowl-broadcast--on-module-event "broadcast" "on eq")
      (should-not seen)
      (should-not cmacs-gowl-broadcast--on)
      (drain)
      (should (equal seen '((on "eq"))))
      (should cmacs-gowl-broadcast--on))))

(ert-deftest cmacs-gowl-hunt2-test-gabbrev-events-deferred ()
  "A gabbrev render is inserted from the timer, not the signal.
And one handler that signals does not lose the events behind it."
  (let ((expanded nil)
        (cmacs-gowl-gabbrev-expanded-functions nil))
    (add-hook 'cmacs-gowl-gabbrev-expanded-functions
              (lambda (m) (push m expanded)))
    (with-temp-buffer
      (insert "hi ")
      (puthash "emacs-h2" (copy-marker (point) t) cmacs-gowl-gabbrev--renders)
      (cmacs-gowl-hunt2--with-deferred cmacs-gowl-gabbrev
        (cmacs-gowl-gabbrev--on-module-event
         cmacs-gowl-gabbrev--module "rendered emacs-h2 not-json")
        (cmacs-gowl-gabbrev--on-module-event
         cmacs-gowl-gabbrev--module "expanded ;x")
        (should (equal (buffer-string) "hi "))
        (should-not expanded)
        (let ((inhibit-message t)) (drain))
        (should (equal expanded '(";x")))))
    (remhash "emacs-h2" cmacs-gowl-gabbrev--renders)))

(provide 'cmacs-gowl-elisp-hunt2-tests)
;;; cmacs-gowl-elisp-hunt2-tests.el ends here
