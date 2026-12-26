;;; cmacs-dbus-tests.el --- Tests for the cmacs D-Bus subsystem -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for cmacs's D-Bus service.
;; Phase 1 covers: lifecycle (start/stop/name), dual bus-name claim
;; (well-known + per-PID), signal emit + properties-changed helpers,
;; ObjectManager registration, and back-compat preservation of the
;; org.cmacs.Editor1 method surface.
;;
;; Tests skip-unless `cmacs-feature-p 'glib' returns non-nil so they
;; are no-ops in builds without --with-cmacs-glib.

;;; Code:

(require 'ert)
(require 'cmacs)

(declare-function cmacs-feature-p "cmacs-glib-tests")

(defmacro cmacs-dbus-tests--with-service (&rest body)
  "Start the D-Bus service, run BODY, always stop."
  (declare (indent 0))
  `(unwind-protect
       (progn (cmacs-dbus-start) ,@body)
     (cmacs-dbus-stop)))

;;; Lifecycle

(ert-deftest cmacs-dbus-start-returns-string ()
  "`cmacs-dbus-start' returns a non-empty bus name."
  (skip-unless (cmacs-feature-p 'glib))
  (cmacs-dbus-tests--with-service
    (let ((name (cmacs-dbus-name)))
      (should (stringp name))
      (should (string-prefix-p "org.cmacs.Editor" name)))))

(ert-deftest cmacs-dbus-start-idempotent ()
  "Calling `cmacs-dbus-start' twice returns the same name without error."
  (skip-unless (cmacs-feature-p 'glib))
  (cmacs-dbus-tests--with-service
    (let ((name1 (cmacs-dbus-name))
          (name2 (cmacs-dbus-start)))
      (should (equal name1 name2)))))

(ert-deftest cmacs-dbus-stop-returns-t ()
  "`cmacs-dbus-stop' returns t when the service was running."
  (skip-unless (cmacs-feature-p 'glib))
  (cmacs-dbus-start)
  (should (eq t (cmacs-dbus-stop))))

(ert-deftest cmacs-dbus-stop-when-not-running ()
  "`cmacs-dbus-stop' returns nil when the service was not running."
  (skip-unless (cmacs-feature-p 'glib))
  (cmacs-dbus-stop)  ;; ensure stopped
  (should-not (cmacs-dbus-stop)))

;;; Dual bus-name claim

(ert-deftest cmacs-dbus-per-pid-name-format ()
  "Per-PID bus name follows org.cmacs.Editor.PidNNNN."
  (skip-unless (cmacs-feature-p 'glib))
  (cmacs-dbus-tests--with-service
    (let ((name (cmacs-dbus-per-pid-name)))
      (should (stringp name))
      (should (string-match-p "\\`org\\.cmacs\\.Editor\\.Pid[0-9]+\\'" name)))))

(ert-deftest cmacs-dbus-well-known-or-per-pid ()
  "Dominant name is either well-known or per-PID; never nil while running."
  (skip-unless (cmacs-feature-p 'glib))
  (cmacs-dbus-tests--with-service
    (let ((dominant (cmacs-dbus-name))
          (well     (cmacs-dbus-well-known-name))
          (per-pid  (cmacs-dbus-per-pid-name)))
      (should dominant)
      (should per-pid)
      (should (or (and well (equal dominant well))
                  (and (null well) (equal dominant per-pid)))))))

;;; Signal emit returns nil when stopped

(ert-deftest cmacs-dbus-emit-signal-returns-nil-when-stopped ()
  "`cmacs-dbus-emit-signal' is a no-op returning nil when the service
is not running."
  (skip-unless (cmacs-feature-p 'glib))
  (cmacs-dbus-stop)
  (should-not (cmacs-dbus-emit-signal "/org/cmacs/Editor"
                                      "org.cmacs.Editor1.Test"
                                      "Bang"
                                      nil)))

(ert-deftest cmacs-dbus-emit-signal-returns-t-when-running ()
  "`cmacs-dbus-emit-signal' returns t when the service is running."
  (skip-unless (cmacs-feature-p 'glib))
  (cmacs-dbus-tests--with-service
    (should (eq t (cmacs-dbus-emit-signal
                   "/org/cmacs/Editor"
                   "org.cmacs.Editor1.Test"
                   "Bang"
                   '("hello" 42))))))

(ert-deftest cmacs-dbus-emit-properties-changed-returns-t-when-running ()
  "`cmacs-dbus-emit-properties-changed' accepts a plist + invalidated list."
  (skip-unless (cmacs-feature-p 'glib))
  (cmacs-dbus-tests--with-service
    (should (eq t (cmacs-dbus-emit-properties-changed
                   "/org/cmacs/Editor"
                   "org.cmacs.Editor1.Test"
                   '(:name "scratch" :modified t)
                   '("Stale"))))))

;;; gdbus introspection round-trip
;;
;; Method-call tests must NOT use call-process: it blocks the cmacs main
;; thread, preventing the GLib loop from servicing the inbound D-Bus
;; request, which gdbus then times out on.  Use make-process + sit-for
;; so the parent loop can dispatch while the child runs gdbus.

(defun cmacs-dbus-tests--gdbus (&rest args)
  "Run gdbus with ARGS via make-process; return collected output.
Pumps the cmacs main loop while gdbus runs so the embedded D-Bus
service can dispatch the inbound call."
  (let* ((buf (generate-new-buffer " *gdbus-test*"))
         (proc (make-process
                :name "gdbus-test"
                :command (cons "gdbus" args)
                :buffer buf
                :noquery t)))
    (unwind-protect
        (progn
          (while (process-live-p proc)
            (accept-process-output proc 0.1)
            (sit-for 0.05))
          (with-current-buffer buf (buffer-string)))
      (kill-buffer buf))))

(ert-deftest cmacs-dbus-introspect-shows-all-ifaces ()
  "`gdbus introspect' returns ObjectManager + Editor1 + Properties."
  (skip-unless (cmacs-feature-p 'glib))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "introspect" "--session"
                  "--dest" dest
                  "--object-path" "/org/cmacs/Editor")))
      (should (string-match-p "org\\.cmacs\\.Editor1" out))
      (should (string-match-p "org\\.freedesktop\\.DBus\\.ObjectManager" out))
      (should (string-match-p "GetManagedObjects" out)))))

(ert-deftest cmacs-dbus-back-compat-eval-method ()
  "The back-compat Eval method on org.cmacs.Editor1 still answers."
  (skip-unless (cmacs-feature-p 'glib))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "call" "--session"
                  "--dest" dest
                  "--object-path" "/org/cmacs/Editor"
                  "--method" "org.cmacs.Editor1.Eval"
                  "(+ 40 2)")))
      (should (string-match-p "42" out)))))

(ert-deftest cmacs-dbus-eval-refuses-to-prompt ()
  "An RPC eval that would prompt errors instead of wedging the loop.
`cmacs_dispatch_eval' binds `inhibit-interaction', so a form that
reaches the minibuffer signals `inhibited-interaction' instead of
entering a recursive edit inside the GLib dispatch -- which used to
hang the request (and the editor) until a human answered the prompt."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "call" "--session"
                  "--dest" dest
                  "--object-path" "/org/cmacs/Editor"
                  "--method" "org.cmacs.Editor1.Eval"
                  "(read-string \"never answered: \")")))
      (should (string-match-p "inhibited" (downcase out))))))

(ert-deftest cmacs-dbus-object-manager-empty-on-phase-1 ()
  "Phase 1 has no managed children; GetManagedObjects returns ()."
  (skip-unless (cmacs-feature-p 'glib))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "call" "--session"
                  "--dest" dest
                  "--object-path" "/org/cmacs/Editor"
                  "--method"
                  "org.freedesktop.DBus.ObjectManager.GetManagedObjects")))
      ;; Empty dict prints as "({},)" on gdbus.
      (should (string-match-p "{}" out)))))

;;; Phase 6 MCP-parity interfaces (consumed by emacsctl)

(ert-deftest cmacs-dbus-parity-ifaces-present ()
  "Introspection lists the Phase 6 parity interfaces."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "introspect" "--session"
                  "--dest" dest
                  "--object-path" "/org/cmacs/Editor")))
      (dolist (iface '("org.cmacs.Editor1.Eshell"
                       "org.cmacs.Editor1.Edit"
                       "org.cmacs.Editor1.Input"
                       "org.cmacs.Editor1.Debug"
                       "org.cmacs.Editor1.Instance"
                       "org.cmacs.Editor1.Log"))
        (should (string-match-p (regexp-quote iface) out))))))

(ert-deftest cmacs-dbus-instance-info-json ()
  "Instance.Info returns JSON with this process's pid and features."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "call" "--session"
                  "--dest" dest
                  "--object-path" "/org/cmacs/Editor"
                  "--method" "org.cmacs.Editor1.Instance.Info")))
      (should (string-match-p (format "pid.:%d" (emacs-pid)) out))
      (should (string-match-p "features" out)))))

(ert-deftest cmacs-dbus-log-recent-messages ()
  "Log.RecentMessages returns the tail of *Messages*."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (message "cmacs-dbus-log-test-marker")
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "call" "--session"
                  "--dest" dest
                  "--object-path" "/org/cmacs/Editor"
                  "--method" "org.cmacs.Editor1.Log.RecentMessages"
                  "5")))
      (should (string-match-p "cmacs-dbus-log-test-marker" out)))))

(ert-deftest cmacs-dbus-eshell-eval ()
  "Eshell.Eval runs a command and returns its output."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "call" "--session"
                  "--dest" dest
                  "--object-path" "/org/cmacs/Editor"
                  "--method" "org.cmacs.Editor1.Eshell.Eval"
                  "echo dbus-eshell-ok")))
      (should (string-match-p "dbus-eshell-ok" out)))))

;;; Events endpoint (org.cmacs.Editor1.Events)

(ert-deftest cmacs-dbus-emit-event-returns-nil-when-stopped ()
  "`cmacs-dbus-emit-event' is a no-op returning nil when stopped."
  (skip-unless (fboundp 'cmacs-dbus-emit-event))
  (cmacs-dbus-stop)
  (should-not (cmacs-dbus-emit-event "file" "saved" "/tmp/x" '(:a 1))))

(ert-deftest cmacs-dbus-emit-event-returns-t-when-running ()
  "`cmacs-dbus-emit-event' returns t when the service is running."
  (skip-unless (fboundp 'cmacs-dbus-emit-event))
  (cmacs-dbus-tests--with-service
    (should (eq t (cmacs-dbus-emit-event
                   "file" "saved" "/tmp/x"
                   '(:file "/tmp/x" :buffer "x"))))))

(ert-deftest cmacs-dbus-events-introspect ()
  "The Events interface, firehose, and named signals are introspectable."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "introspect" "--session" "--dest" dest
                  "--object-path" "/org/cmacs/Editor")))
      (dolist (s '("org.cmacs.Editor1.Events" "Event" "FileOpened"
                   "BufferSwitched" "ProjectSwitched" "FrameOpened"
                   "EventTypes" "Recent"))
        (should (string-match-p (regexp-quote s) out))))))

(ert-deftest cmacs-dbus-events-event-types-method ()
  "Events.EventTypes returns the category/name taxonomy."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "call" "--session" "--dest" dest
                  "--object-path" "/org/cmacs/Editor"
                  "--method" "org.cmacs.Editor1.Events.EventTypes")))
      (should (string-match-p "file/opened" out))
      (should (string-match-p "buffer/switched" out)))))

(ert-deftest cmacs-dbus-events-recent-method ()
  "Events.Recent returns a JSON array reflecting recorded events."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (skip-unless (executable-find "gdbus"))
  (require 'cmacs-dbus-events)
  (cmacs-dbus-tests--with-service
    (cmacs-dbus-events--emit "file" "saved" "/tmp/marker-xyz"
                             '(:file "/tmp/marker-xyz"))
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "call" "--session" "--dest" dest
                  "--object-path" "/org/cmacs/Editor"
                  "--method" "org.cmacs.Editor1.Events.Recent" "5")))
      (should (string-match-p "\\[" out))
      (should (string-match-p "marker-xyz" out)))))

(ert-deftest cmacs-dbus-events-ring-records ()
  "Emitting records into the ring; Recent JSON reflects it (in-process)."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (require 'cmacs-dbus-events)
  (cmacs-dbus-tests--with-service
    (let ((cmacs-dbus-events--ring nil))
      (cmacs-dbus-events--emit "file" "opened" "/tmp/abc" '(:file "/tmp/abc"))
      (let ((json (cmacs-dbus-events--recent-json 10)))
        (should (string-match-p "opened" json))
        (should (string-match-p "abc" json))))))

(ert-deftest cmacs-dbus-events-mode-toggles ()
  "`cmacs-dbus-events-mode' installs and removes its hooks cleanly."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (require 'cmacs-dbus-events)
  (unwind-protect
      (progn
        (cmacs-dbus-events-mode 1)
        (should cmacs-dbus-events-mode)
        (should (member #'cmacs-dbus-events--on-find-file find-file-hook)))
    (cmacs-dbus-events-mode -1))
  (should-not cmacs-dbus-events-mode)
  (should-not (member #'cmacs-dbus-events--on-find-file find-file-hook)))


(defun cmacs-dbus-tests--call (path method &rest args)
  "Call METHOD at PATH of this Emacs; return what gdbus printed."
  (apply #'cmacs-dbus-tests--gdbus
         "call" "--session" "--timeout" "10"
         "--dest" (cmacs-dbus-per-pid-name)
         "--object-path" path "--method" method args))

(ert-deftest cmacs-dbus-event-data-is-boxed-once ()
  "The values of an event's dictionary are variants, not variants in one."
  (skip-unless (cmacs-feature-p 'glib))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((buf (generate-new-buffer " *gdbus-monitor*"))
           (proc (make-process
                  :name "gdbus-monitor" :buffer buf :noquery t
                  :command (list "gdbus" "monitor" "--session" "--dest"
                                 (cmacs-dbus-per-pid-name))))
           (end (+ (float-time) 15)))
      (unwind-protect
          (progn
            (while (and (not (with-current-buffer buf
                               (save-excursion
                                 (goto-char (point-min))
                                 (search-forward "'n': " nil t))))
                        (< (float-time) end))
              (cmacs-dbus-emit-event "test" "boxed" "x" '(:file "/f" :n 5))
              (accept-process-output proc 0.2))
            (with-current-buffer buf
              (should (string-match-p "'file': <'/f'>" (buffer-string)))
              (should (string-match-p "'n': <int64 5>" (buffer-string)))))
        (delete-process proc)
        (kill-buffer buf)))))

(ert-deftest cmacs-dbus-watch-watches ()
  "Watch.Add did nothing unless something had loaded the Lisp half."
  (skip-unless (cmacs-feature-p 'glib))
  (skip-unless (executable-find "gdbus"))
  (when (featurep 'cmacs-dbus-watch)
    (unload-feature 'cmacs-dbus-watch t))
  (cmacs-dbus-tests--with-service
    (let* ((root "/org/cmacs/Editor")
           (iface "org.cmacs.Editor1.Watch.")
           handle
           (out (cmacs-dbus-tests--call root (concat iface "Add") "(point)")))
      (should (string-match "/org/cmacs/Editor/Watch/[0-9]+" out))
      (setq handle (match-string 0 out))
      (should (string-match-p (regexp-quote handle)
                              (cmacs-dbus-tests--call
                               root (concat iface "List"))))
      (should (memq 'cmacs-dbus-watch--poll post-command-hook))
      (should (string-match-p "true" (cmacs-dbus-tests--call
                                      root (concat iface "Remove") handle)))
      ;; Once.
      (should (string-match-p "false" (cmacs-dbus-tests--call
                                       root (concat iface "Remove") handle)))
      (should-not (memq 'cmacs-dbus-watch--poll post-command-hook)))))

(ert-deftest cmacs-dbus-failures-are-errors ()
  "FindFile reports why it could not, and a bad theme takes none away."
  (skip-unless (cmacs-feature-p 'glib))
  (skip-unless (executable-find "gdbus"))
  (unwind-protect
      (cmacs-dbus-tests--with-service
        (load-theme 'wombat t)
        (should (string-match-p
                 "Error" (cmacs-dbus-tests--call
                          "/org/cmacs/Editor" "org.cmacs.Editor1.Config.Theme"
                          "no-such-theme-at-all")))
        (should (equal custom-enabled-themes '(wombat)))
        (should (string-match-p
                 "ok" (cmacs-dbus-tests--call
                       "/org/cmacs/Editor" "org.cmacs.Editor1.Config.Theme"
                       "tango")))
        (should (equal custom-enabled-themes '(tango)))
        ;; A directory with no way in.
        (cl-letf (((symbol-function 'find-file)
                   (lambda (&rest _) (error "No way in"))))
          (should (string-match-p
                   "No way in" (cmacs-dbus-tests--call
                                "/org/cmacs/Editor"
                                "org.cmacs.Editor1.FindFile" "/x")))))
    (mapc #'disable-theme custom-enabled-themes)))

(ert-deftest cmacs-dbus-mpris-seeks-and-restarts ()
  "Seek has no reply value, and a stopped service takes MPRIS with it."
  (skip-unless (fboundp 'cmacs-dbus-mpris-start))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (should (eq t (cmacs-dbus-mpris-start)))
    (should (string-match-p
             "\\`()" (cmacs-dbus-tests--call
                      "/org/mpris/MediaPlayer2"
                      "org.mpris.MediaPlayer2.Player.Seek" "1000000")))
    (cmacs-dbus-stop)
    (cmacs-dbus-start)
    (should (eq t (cmacs-dbus-mpris-start)))
    (should (string-match-p
             "\\`()" (cmacs-dbus-tests--call
                      "/org/mpris/MediaPlayer2"
                      "org.mpris.MediaPlayer2.Player.Seek" "0")))
    (should (eq t (cmacs-dbus-mpris-stop)))))

(ert-deftest cmacs-dbus-second-emacs-does-not-claim-the-first-ones-name ()
  "`cmacs-dbus-start' returned the well-known name, another Emacs's.
A shell started from the second Emacs then drove the first."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (cmacs-dbus-tests--with-service
    ;; Whoever has it -- this Emacs, or one that runs already.
    (let* ((buf (generate-new-buffer " *second*"))
           (proc (make-process
                  :name "second" :buffer buf :noquery t
                  :command
                  (list (expand-file-name invocation-name
                                          invocation-directory)
                        "--batch" "-Q" "--eval"
                        "(princ (list (cmacs-dbus-start) (cmacs-dbus-per-pid-name)))"))))
      (unwind-protect
          (progn
            (accept-process-output nil 0.3)
            (while (process-live-p proc) (accept-process-output proc 0.1))
            (with-current-buffer buf
              (should (string-match "(\\([^ ]+\\) \\([^ ]+\\))"
                                    (buffer-string)))
              (should (equal (match-string 1 (buffer-string))
                             (match-string 2 (buffer-string))))))
        (kill-buffer buf)))))

(defvar cmacs-dbus-inhibit-idle-during-compile)
(defvar cmacs-dbus-inhibit-suspend-when-modified)
(defvar cmacs-dbus-inhibit--active-fds)
(defvar compilation-start-hook)
(defvar compilation-finish-functions)

(ert-deftest cmacs-dbus-inhibit-closes-what-it-took ()
  "A logind lock is held by a descriptor, and closing it is the release.
The release called `delete-process' on the number and forgot it.  The
mode also left its hooks behind."
  (skip-unless (require 'dbus nil t))
  (require 'cmacs-dbus-inhibit)
  (let ((compilation-start-hook nil)
        (compilation-finish-functions nil)
        (after-save-hook nil)
        (before (default-value 'after-change-functions))
        (cmacs-dbus-inhibit--active-fds nil)
        (cmacs-dbus-inhibit-idle-during-compile t)
        (cmacs-dbus-inhibit-suspend-when-modified nil)
        (next 100) (open nil))
    (cl-letf (((symbol-function 'dbus-call-method)
               (lambda (&rest args)
                 (should (memq :keep-fd args))
                 (push (setq next (1+ next)) open)
                 next))
              ((symbol-function 'dbus--fd-close)
               (lambda (fd) (should (memq fd open))
                 (setq open (delq fd open)))))
      (unwind-protect
          (progn
            (cmacs-dbus-inhibit-mode 1)
            (run-hook-with-args 'compilation-start-hook nil)
            (run-hook-with-args 'compilation-start-hook nil)
            (should (= 2 (length open)))
            (run-hook-with-args 'compilation-finish-functions nil "finished")
            (should (= 1 (length open))))
        (cmacs-dbus-inhibit-mode -1))
      (should-not open)
      (should-not cmacs-dbus-inhibit--active-fds)
      (should-not (or compilation-start-hook compilation-finish-functions
                      after-save-hook))
      (should (equal before (default-value 'after-change-functions))))))

(defvar cmacs-dbus-shortcuts--registry)
(defvar cmacs-dbus-shortcuts--session)
(defvar cmacs-dbus-shortcuts--activated)
(defvar cmacs-dbus-shortcuts--timer)
(declare-function cmacs-global-shortcut "cmacs-dbus-shortcuts"
                  (id description preferred-trigger command))
(declare-function cmacs-dbus-shortcuts--rebind "cmacs-dbus-shortcuts" ())

(ert-deftest cmacs-dbus-global-shortcut-waits-for-the-session ()
  "The session comes in the answer to CreateSession, not in its reply."
  (skip-unless (require 'dbus nil t))
  (require 'cmacs-dbus-shortcuts)
  (let ((cmacs-dbus-shortcuts--registry nil)
        (cmacs-dbus-shortcuts--session nil)
        (cmacs-dbus-shortcuts--activated nil)
        (cmacs-dbus-shortcuts--timer nil)
        (signals nil) (calls nil) (ran 0))
    (cl-letf (((symbol-function 'dbus-get-unique-name) (lambda (_) ":1.23"))
              ((symbol-function 'dbus-unregister-object) #'ignore)
              ((symbol-function 'dbus-register-signal)
               (lambda (_bus _service path _iface name handler &rest _)
                 (push (list name path handler) signals)
                 'registered))
              ((symbol-function 'dbus-call-method-asynchronously)
               (lambda (_bus _service path _iface method _handler &rest args)
                 (push (list method path args) calls))))
      (cl-flet ((answer (results)
                  (funcall (nth 2 (assoc "Response" signals)) 0 results)))
        (cmacs-global-shortcut "a" "First" "CTRL+a" #'ignore)
        (cmacs-global-shortcut "b" "Second" "CTRL+b"
                               (lambda () (setq ran (1+ ran))))
        (should (timerp cmacs-dbus-shortcuts--timer))
        (cancel-timer cmacs-dbus-shortcuts--timer)
        (should-not calls)
        (cmacs-dbus-shortcuts--rebind)
        (should (equal '("CreateSession") (mapcar #'car calls)))
        ;; Its answer is waited for where the portal will send it.
        (should (string-match-p
                 "\\`/org/freedesktop/portal/desktop/request/1_23/cmacs[0-9]+_[0-9]+\\'"
                 (nth 1 (assoc "Response" signals))))
        (should (equal "/org/freedesktop/portal/desktop"
                       (nth 1 (assoc "Activated" signals))))
        (answer '(("session_handle" ("/session/1"))))
        (should (equal "BindShortcuts" (caar calls)))
        (should (equal '(:object-path "/session/1")
                       (seq-take (nth 2 (car calls)) 2)))
        (should (equal '("a" "b")
                       (mapcar #'cadr (cdr (nth 2 (nth 2 (car calls)))))))
        (let ((fire (nth 2 (assoc "Activated" signals))))
          (funcall fire "/session/other" "b" 0 nil)
          (should (= ran 0))
          (funcall fire "/session/1" "b" 0 nil)
          (should (= ran 1)))
        ;; One more: the bound session takes none, so there is a new one.
        (cmacs-dbus-shortcuts--rebind)
        (should (equal '("CreateSession" "Close")
                       (seq-take (mapcar #'car calls) 2)))
        (should (equal "/session/1" (nth 1 (nth 1 calls))))))))

(ert-deftest cmacs-dbus-raw-bytes-in-a-reply-still-reach-the-caller ()
  "A Lisp string that is not valid UTF-8 crosses D-Bus as U+FFFD.

Emacs stores a raw byte in a multibyte string as a two-byte sequence
that is not UTF-8.  `g_variant_new (\"(s)\")' refuses such a string,
so a method whose answer contained one produced no reply at all and
the caller sat on the call until its timeout.  *Messages* is the
easiest place to plant one: RecentMessages returns it verbatim."
  (skip-unless (cmacs-feature-p 'glib))
  (skip-unless (executable-find "gdbus"))
  (message "%s" (concat "cmacs-dbus-raw-marker-"
                        (string-to-multibyte (unibyte-string 255))
                        "-end"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "call" "--session" "--timeout" "10"
                  "--dest" dest
                  "--object-path" "/org/cmacs/Editor"
                  "--method" "org.cmacs.Editor1.Log.RecentMessages"
                  "5")))
      (should (string-match-p "cmacs-dbus-raw-marker-" out))
      (should-not (string-match-p "Timeout\\|Error" out)))))

(provide 'cmacs-dbus-tests)

;;; cmacs-dbus-tests.el ends here

(ert-deftest cmacs-dbus-eval-malformed-expression-is-an-error ()
  "A form the reader cannot parse is an ordinary error reply.

The expression used to be `read' before the condition-case was
installed, so an unbalanced paren from any RPC client signalled inside
the GLib dispatch: an abort when `waiting_for_input' was set, a
non-local exit through g_main_context_dispatch otherwise.  Now the
reader runs inside the guard and the client gets the reader's message."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "call" "--session"
                  "--dest" dest
                  "--object-path" "/org/cmacs/Editor"
                  "--method" "org.cmacs.Editor1.Eval"
                  "(+ 1 2")))
      (should (string-match-p "end.of.file\\|End of file\\|error" out))
      ;; And the service is still alive afterwards.
      (should (string-match-p
               "42"
               (cmacs-dbus-tests--gdbus
                "call" "--session" "--dest" dest
                "--object-path" "/org/cmacs/Editor"
                "--method" "org.cmacs.Editor1.Eval" "(+ 40 2)"))))))

(ert-deftest cmacs-dbus-eval-non-ascii-round-trips ()
  "UTF-8 survives the Lisp string quoting on the way in and out.

The old escaper emitted octal for every byte above 0x7f, which the
reader turned into raw bytes: a search for \"é\" never matched."
  (skip-unless (fboundp 'cmacs-dbus-start))
  (skip-unless (executable-find "gdbus"))
  (cmacs-dbus-tests--with-service
    (let* ((dest (cmacs-dbus-per-pid-name))
           (out  (cmacs-dbus-tests--gdbus
                  "call" "--session"
                  "--dest" dest
                  "--object-path" "/org/cmacs/Editor"
                  "--method" "org.cmacs.Editor1.Eval"
                  "(string-match-p \"é\" \"café\")")))
      (should (string-match-p "3" out)))))
