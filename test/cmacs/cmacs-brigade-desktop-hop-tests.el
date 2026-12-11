;;; cmacs-brigade-desktop-hop-tests.el --- Tests for moving desktop programs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; cmacs-brigade-desktop-hop.el: programs on an agent's desktop run under
;; gowl-hop, and `desktop_present' moves one into the person's session as
;; staged windows that are ready.  What is checked:
;;
;;   - the launch line: gowl-hop on the desktop's socket, offered only
;;     what the session has (--compat), dying with the desktop
;;     (--orphan-timeout 0), the command run by a shell as before;
;;   - no gowl-hop, or gowl-hop switched off: the command as it was;
;;   - every refusal says what to do, and none moves anything;
;;   - `desktop_present' is an acting tool (held desktop, grants) with an
;;     undo decision;
;;   - end to end, in a second cmacs on gowl's headless backend: a real
;;     program on a real agent desktop is moved into the session staged,
;;     owned by the task and ready; handed back; moved again; shown; and
;;     outlives its desktop.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-brigade-tools)
(require 'cmacs-brigade-desktop)
(require 'cmacs-brigade-desktop-hop)
(require 'cmacs-brigade-undo)

(defconst cmacs-brigade-desktop-hop-tests--this-file
  (or load-file-name buffer-file-name)
  "This file, for finding the source tree.")

(defun cmacs-brigade-desktop-hop-tests--root ()
  "The source tree root."
  (expand-file-name "../../" (file-name-directory
                              cmacs-brigade-desktop-hop-tests--this-file)))

(defun cmacs-brigade-desktop-hop-tests--desktop (&rest plist)
  "A desktop record for tests, from PLIST."
  (apply #'cmacs-brigade-desktop--make
         (append plist
                 (list :id "t1" :run-dir "/run/user/1000/d/t1/run"
                       :wayland "/run/user/1000/d/t1/run/wayland-0"
                       :state 'ready :width 1280 :height 800
                       :layout-width 1280 :layout-height 800))))

(defmacro cmacs-brigade-desktop-hop-tests--with (bindings &rest body)
  "Run BODY with the hop table empty and BINDINGS of functions stubbed."
  (declare (indent 1))
  `(let ((cmacs-brigade-desktop-hop--table (make-hash-table :test 'equal))
         (cmacs-brigade-desktop-hop--counter 0)
         (cmacs-brigade-desktop-hop--started nil)
         (cmacs-brigade-desktop-hop t)
         (cmacs-brigade-desktop-hop-program "/opt/gowl/bin/gowl-hop"))
     (cl-letf ,bindings ,@body)))

;;;; The launch line

(ert-deftest cmacs-brigade-desktop-hop-test-wrap ()
  "gowl-hop on the desktop's socket, --compat the session, a shell inside."
  (cmacs-brigade-desktop-hop-tests--with
      (((symbol-function 'cmacs-brigade-desktop-hop-session-socket)
        (lambda () "/run/user/1000/wayland-0")))
    (let* ((d (cmacs-brigade-desktop-hop-tests--desktop))
           (hop (cmacs-brigade-desktop-hop--wrap d "gedit '/tmp/a b.txt'"))
           ;; Split the way gowl's spawn will: by a shell.
           (argv (process-lines "/bin/sh" "-c"
                                (concat "printf '%s\\n' " (car hop)))))
      (should (equal (nth 1 hop) "h1"))
      (should (equal (nth 2 hop) "/run/user/1000/d/t1/run/gowl-hop/h1.sock"))
      (should (equal argv
                     '("/opt/gowl/bin/gowl-hop" "run"
                       "--display" "/run/user/1000/d/t1/run/wayland-0"
                       "--name" "h1" "--orphan-timeout" "0"
                       "--compat" "/run/user/1000/wayland-0"
                       "--" "/bin/sh" "-c" "gedit '/tmp/a b.txt'")))
      ;; Names are not reused.
      (should (equal (nth 1 (cmacs-brigade-desktop-hop--wrap d "foot"))
                     "h2")))))

(ert-deftest cmacs-brigade-desktop-hop-test-wrap-without-session ()
  "With no gowl session to move to, no --compat; still under gowl-hop."
  (cmacs-brigade-desktop-hop-tests--with
      (((symbol-function 'cmacs-brigade-desktop-hop-session-socket)
        (lambda () nil)))
    (let ((argv (process-lines
                 "/bin/sh" "-c"
                 (concat "printf '%s\\n' "
                         (car (cmacs-brigade-desktop-hop--wrap
                               (cmacs-brigade-desktop-hop-tests--desktop)
                               "foot"))))))
      (should (member "run" argv))
      (should-not (member "--compat" argv)))))

(ert-deftest cmacs-brigade-desktop-hop-test-wrap-off ()
  "Switched off, not found, or an empty command: the command as it was."
  (cmacs-brigade-desktop-hop-tests--with
      (((symbol-function 'cmacs-brigade-desktop-hop-session-socket)
        (lambda () nil)))
    (let ((d (cmacs-brigade-desktop-hop-tests--desktop)))
      (let ((cmacs-brigade-desktop-hop nil))
        (should-not (cmacs-brigade-desktop-hop--wrap d "foot")))
      (cl-letf (((symbol-function 'cmacs-brigade-desktop-hop-command)
                 (lambda () nil)))
        (should-not (cmacs-brigade-desktop-hop--wrap d "foot")))
      (should-not (cmacs-brigade-desktop-hop--wrap d "  ")))))

(ert-deftest cmacs-brigade-desktop-hop-test-wrap-long-path ()
  "A control socket too long for an address: started without gowl-hop."
  (cmacs-brigade-desktop-hop-tests--with
      (((symbol-function 'cmacs-brigade-desktop-hop-session-socket)
        (lambda () nil)))
    (should-not (cmacs-brigade-desktop-hop--wrap
                 (cmacs-brigade-desktop-hop-tests--desktop
                  :run-dir (concat "/" (make-string 100 ?x)))
                 "foot"))))

(ert-deftest cmacs-brigade-desktop-hop-test-launch-names-the-program ()
  "desktop_launch runs the wrapped line and says the program's name, once."
  (cmacs-brigade-desktop-hop-tests--with
      (((symbol-function 'cmacs-brigade-desktop-hop-session-socket)
        (lambda () nil)))
    (let* ((d (cmacs-brigade-desktop-hop-tests--desktop))
           (sent nil) (answer nil))
      (cl-letf (((symbol-function 'cmacs-brigade-desktop--get)
                 (lambda (_id) d))
                ((symbol-function 'cmacs-brigade-desktop--ipc-call)
                 (lambda (_socket _method params callback)
                   (setq sent (plist-get params :command))
                   (funcall callback t '((pid . 42))))))
        (cmacs-brigade-desktop-launch "t1" "foot"
                                      (lambda (ok value)
                                        (setq answer (list ok value)))
                                      'human)
        (should (equal answer '(t 42)))
        (should (string-match-p "gowl-hop run .*-- /bin/sh -c foot\\'" sent))
        (should (equal (cmacs-brigade-desktop-hop-newest "t1") "h1"))
        ;; Taken once.
        (should-not (cmacs-brigade-desktop-hop-newest "t1"))
        (should (equal (plist-get (car (cmacs-brigade-desktop-hop-programs "t1"))
                                  :where)
                       'desktop))))))

;;;; Presenting: refusals

(defmacro cmacs-brigade-desktop-hop-tests--present (name setup &rest checks)
  "Present program NAME on a stubbed desktop after SETUP.
`answer', `rpcs' and `expected' are bound for CHECKS."
  (declare (indent 2))
  `(let* ((d (cmacs-brigade-desktop-hop-tests--desktop))
          (rpcs nil) (expected nil) (answer nil))
     (cmacs-brigade-desktop-hop-tests--with
         (((symbol-function 'cmacs-brigade-desktop--get) (lambda (_id) d))
          ((symbol-function 'cmacs-brigade-desktop-hop-session-socket)
           (lambda () "/run/user/1000/wayland-0"))
          ((symbol-function 'cmacs-gowl-stage-available-p) (lambda () t))
          ((symbol-function 'cmacs-gowl-stage-expect)
           (lambda (pid owner &rest plist)
             (push (list pid owner plist) expected) pid))
          ((symbol-function 'cmacs-gowl-stage-forget)
           (lambda (pid) (push (list 'forget pid) expected)))
          ((symbol-function 'cmacs-brigade-desktop--rpc)
           (lambda (socket requests callback &optional _timeout)
             (let ((method (plist-get (car requests) :method)))
               (push (cons method socket) rpcs)
               (pcase method
                 ("hop.status"
                  (funcall callback t '((pid . 4242)
                                        (windows ((title . "w"))))))
                 ("hop.migrate"
                  (funcall callback t '((ms . 30)))))))))
       ,setup
       (cmacs-brigade-desktop-present
        "t1" ,name "all done"
        (lambda (ok value) (setq answer (list ok value))) 'human)
       ,@checks)))

(defun cmacs-brigade-desktop-hop-tests--add (name where)
  "Record program NAME at WHERE on desktop t1."
  (push (list :name name :control (format "/tmp/%s.sock" name)
              :command "foot" :where where)
        (gethash "t1" cmacs-brigade-desktop-hop--table)))

(ert-deftest cmacs-brigade-desktop-hop-test-present-moves-it-staged ()
  "Staged for the task, ready with the note, then moved; nothing else."
  (cmacs-brigade-desktop-hop-tests--present nil
      (cmacs-brigade-desktop-hop-tests--add "h1" 'desktop)
    (should (eq (car answer) t))
    (should (string-match-p "no screen" (cadr answer)))
    (should (equal (mapcar #'car (reverse rpcs)) '("hop.status" "hop.migrate")))
    (should (equal (car expected)
                   '(4242 "t1" (:width 1280 :height 800 :note "all done"))))
    (should (eq (plist-get (car (cmacs-brigade-desktop-hop-programs "t1"))
                           :where)
                'session))))

(ert-deftest cmacs-brigade-desktop-hop-test-present-refusals ()
  "Each refusal names what to do, and moves nothing."
  ;; Nothing launched under gowl-hop.
  (cmacs-brigade-desktop-hop-tests--present nil nil
    (should (eq (car answer) nil))
    (should (string-match-p "desktop_launch" (cadr answer)))
    (should-not rpcs))
  ;; Two programs and no name: which one?
  (cmacs-brigade-desktop-hop-tests--present nil
      (progn (cmacs-brigade-desktop-hop-tests--add "h1" 'desktop)
             (cmacs-brigade-desktop-hop-tests--add "h2" 'desktop))
    (should (eq (car answer) nil))
    (should (string-match-p "h1, h2" (cadr answer)))
    (should-not rpcs))
  ;; Already with the person.
  (cmacs-brigade-desktop-hop-tests--present "h1"
      (cmacs-brigade-desktop-hop-tests--add "h1" 'session)
    (should (eq (car answer) nil))
    (should (string-match-p "stage_" (cadr answer)))
    (should-not rpcs)))

(ert-deftest cmacs-brigade-desktop-hop-test-present-failure-forgets ()
  "A move that fails takes the stage entry back and leaves it on the desktop."
  (cmacs-brigade-desktop-hop-tests--present nil
      (progn
        (cmacs-brigade-desktop-hop-tests--add "h1" 'desktop)
        (advice-add 'cmacs-brigade-desktop--rpc :around
                    (lambda (orig socket requests callback &rest rest)
                      (if (equal (plist-get (car requests) :method)
                                 "hop.migrate")
                          (funcall callback nil "refused: no xdg_wm_base")
                        (apply orig socket requests callback rest)))
                    '((name . hop-test-fail))))
    (unwind-protect
        (progn
          (should (eq (car answer) nil))
          (should (string-match-p "still on your desktop" (cadr answer)))
          (should (equal (car expected) '(forget 4242)))
          (should (eq (plist-get (car (cmacs-brigade-desktop-hop-programs "t1"))
                                 :where)
                      'desktop)))
      (advice-remove 'cmacs-brigade-desktop--rpc 'hop-test-fail))))

;; A test of `cmacs-brigade-desktop-hop--settle-failed': a migrate that
;; fails with STATUS (the alist the second `hop.status' answers, or
;; :unreachable) leaves the stage entry and the record as CHECKS say.
(defmacro cmacs-brigade-desktop-hop-tests--failed-move (status &rest checks)
  "Present h1 with `hop.migrate' failing and the next status STATUS."
  (declare (indent 1))
  `(let ((statuses 0) (later ,status))
     (cmacs-brigade-desktop-hop-tests--present nil
         (progn
           (cmacs-brigade-desktop-hop-tests--add "h1" 'desktop)
           (advice-add 'cmacs-brigade-desktop--rpc :around
                       (lambda (orig socket requests callback &rest rest)
                         (pcase (plist-get (car requests) :method)
                           ("hop.migrate"
                            (funcall callback nil "failed: did not answer in time"))
                           ("hop.status"
                            (if (= (cl-incf statuses) 1)
                                (apply orig socket requests callback rest)
                              (if (eq later :unreachable)
                                  (funcall callback nil "connection refused")
                                (funcall callback t later))))
                           (_ (apply orig socket requests callback rest))))
                       '((name . hop-test-late))))
       (unwind-protect
           (progn ,@checks)
         (advice-remove 'cmacs-brigade-desktop--rpc 'hop-test-late)))))

(ert-deftest cmacs-brigade-desktop-hop-test-failed-move-still-migrating ()
  "A move that may still land keeps its stage entry (bug-hunt #54).
Forgetting it while gowl-hop was still rebuilding the windows let them
arrive unstaged, focused, on the person's screen."
  (cmacs-brigade-desktop-hop-tests--failed-move
      '((pid . 4242) (state . "migrating")
        (display . "/run/user/1000/d/t1/run/wayland-0")
        (windows ((title . "w"))))
    (should (eq (car answer) nil))
    (should (string-match-p "may still be moving" (cadr answer)))
    (should-not (assq 'forget expected))
    (should (eq (plist-get (car (cmacs-brigade-desktop-hop-programs "t1"))
                           :where)
                'desktop))))

(ert-deftest cmacs-brigade-desktop-hop-test-failed-move-unreachable ()
  "A move whose outcome cannot be asked keeps its stage entry too."
  (cmacs-brigade-desktop-hop-tests--failed-move :unreachable
    (should (eq (car answer) nil))
    (should-not (assq 'forget expected))))

(ert-deftest cmacs-brigade-desktop-hop-test-failed-move-landed-late ()
  "A move that answered late but is on the session counts as moved."
  (cmacs-brigade-desktop-hop-tests--failed-move
      '((pid . 4242) (state . "attached")
        (display . "/run/user/1000/wayland-0")
        (windows ((title . "w"))))
    (should (eq (car answer) t))
    (should-not (assq 'forget expected))
    (should (eq (plist-get (car (cmacs-brigade-desktop-hop-programs "t1"))
                           :where)
                'session))))

(ert-deftest cmacs-brigade-desktop-hop-test-failed-move-attached-forgets ()
  "Attached and not on the session: nothing moved, so the entry goes."
  (cmacs-brigade-desktop-hop-tests--failed-move
      '((pid . 4242) (state . "attached")
        (display . "/run/user/1000/d/t1/run/wayland-0")
        (windows ((title . "w"))))
    (should (eq (car answer) nil))
    (should (equal (assq 'forget expected) '(forget 4242)))))

(ert-deftest cmacs-brigade-desktop-hop-test-present-refuses-while-moving ()
  "A second present while the first is in flight is refused, moving nothing."
  (let ((held nil))
    (cmacs-brigade-desktop-hop-tests--present nil
        (progn
          (cmacs-brigade-desktop-hop-tests--add "h1" 'desktop)
          ;; Hold the first call's status answer, as a slow socket would.
          (advice-add 'cmacs-brigade-desktop--rpc :around
                      (lambda (orig socket requests callback &rest rest)
                        (if (and (null held)
                                 (equal (plist-get (car requests) :method)
                                        "hop.status"))
                            (setq held (lambda ()
                                         (apply orig socket requests
                                                callback rest)))
                          (apply orig socket requests callback rest)))
                      '((name . hop-test-hold))))
      (unwind-protect
          (progn
            ;; The first is in flight: claimed as moving.
            (should-not answer)
            (should (eq (plist-get (car (cmacs-brigade-desktop-hop-programs
                                         "t1"))
                                   :where)
                        'moving))
            (let ((second nil))
              (cmacs-brigade-desktop-present
               "t1" nil "again"
               (lambda (ok value) (setq second (list ok value))) 'human)
              (should (eq (car second) nil))
              (should (string-match-p "being moved already" (cadr second))))
            ;; Nothing reached gowl-hop for the second, and the first's
            ;; status request is still held.
            (should-not rpcs)
            (funcall held)
            (should (eq (car answer) t)))
        (advice-remove 'cmacs-brigade-desktop--rpc 'hop-test-hold)))))

(ert-deftest cmacs-brigade-desktop-hop-test-present-is-an-acting-tool ()
  "Refused while a person holds the desktop and without the act grant."
  (should (eq (cmacs-brigade-desktop--tool-class "desktop_present") 'act))
  (should-not (cmacs-brigade-desktop--tool-allowed-p "desktop_present"
                                                     '(look spawn)))
  (let ((d (cmacs-brigade-desktop-hop-tests--desktop :held t)))
    (should (string-match-p "taken control"
                            (cmacs-brigade-desktop--refusal
                             d "desktop_present" nil 'agent))))
  (should (assoc "desktop_present" cmacs-brigade-undo-decisions)))

(ert-deftest cmacs-brigade-desktop-hop-test-forgotten-with-the-desktop ()
  "A stopped desktop's programs are dropped from the record."
  (cmacs-brigade-desktop-hop-tests--with
      (((symbol-function 'cmacs-brigade-desktop--get) (lambda (_id) nil)))
    (cmacs-brigade-desktop-hop-tests--add "h1" 'session)
    (cmacs-brigade-desktop-hop--forget-desktop "t1")
    (should-not (cmacs-brigade-desktop-hop-programs "t1"))))

;;;; End to end, in a second cmacs on gowl's headless backend

(defun cmacs-brigade-desktop-hop-tests--client ()
  "A program that maps a Wayland window, or nil."
  (seq-find #'executable-find '("gst" "foot" "weston-terminal")))

(defconst cmacs-brigade-desktop-hop-tests--e2e-form
  '(progn
     (setq cmacs-gowl-ipc nil)
     (require 'cmacs-gowl)
     (if (not (gowl-start))
         (progn (princ "hop-e2e: no compositor\n") (kill-emacs 77))
       (require 'cmacs-gowl-stage)
       (require 'cmacs-brigade-desktop)
       (cmacs-gowl--install-hook-bridges)
       (let* ((events nil) (answer nil) (client nil) (hop-pid nil)
              (wait (lambda (what pred &optional secs)
                      (let ((deadline (+ (float-time) (or secs 30))))
                        (while (and (not (funcall pred))
                                    (< (float-time) deadline))
                          (sit-for 0.1))
                        (or (funcall pred)
                            (error "timed out: %s; the desktop: %S" what
                                   (cmacs-brigade-desktop-status "t1"))))))
              (staged (lambda () (car (gowl-staged-clients))))
              (program (lambda ()
                         (car (cmacs-brigade-desktop-hop-programs "t1")))))
         (add-hook 'cmacs-gowl-stage-changed-functions
                   (lambda (_c what _note) (push what events)))
         (unless (gowl-stage-available-p) (error "staging is not available"))
         (unless (cmacs-brigade-desktop-hop-command) (error "no gowl-hop"))
         ;; The agent's desktop, and a program on it.
         (cmacs-brigade-desktop-start "t1")
         (funcall wait "the desktop"
                  (lambda () (eq (plist-get (cmacs-brigade-desktop-status "t1")
                                            :state)
                                 'ready)))
         (cmacs-brigade-desktop-launch
          "t1" (getenv "CMACS_HOP_TEST_CLIENT")
          (lambda (ok value) (setq answer (list ok value))) 'human)
         (funcall wait "the launch" (lambda () answer))
         (unless (car answer) (error "launch: %S" answer))
         (unless (funcall program) (error "it did not run under gowl-hop"))
         ;; Its window on the desktop.
         (setq answer nil)
         (funcall wait "its window on the desktop"
                  (lambda ()
                    (let ((done nil))
                      (cmacs-brigade-desktop-hop--call
                       (funcall program) "hop.status" nil
                       (lambda (ok value)
                         (setq done (and ok (alist-get 'windows value)
                                         (setq hop-pid
                                               (alist-get 'pid value))))))
                      (dotimes (_ 5) (unless done (sit-for 0.1)))
                      done)))
         (when (gowl-staged-clients) (error "something staged too early"))
         ;; Present: it arrives staged, the task's, and ready.
         (setq answer nil)
         (cmacs-brigade-desktop-present
          "t1" nil "the e2e test is done"
          (lambda (ok value) (setq answer (list ok value))) 'human)
         (funcall wait "the move" (lambda () answer))
         (unless (car answer) (error "present: %S" answer))
         (setq client (funcall wait "a staged window" staged))
         (funcall wait "ready"
                  (lambda () (plist-get (gowl-stage-info client) :ready)))
         (unless (eql (gowl-client-pid client) hop-pid)
           (error "the window is not gowl-hop's: %S vs %S"
                  (gowl-client-pid client) hop-pid))
         (unless (equal (cmacs-gowl-stage-owner client) "t1")
           (error "owner %S" (cmacs-gowl-stage-owner client)))
         (when (eql (cmacs-gowl-stage-client-id (gowl-focused-client))
                    (cmacs-gowl-stage-client-id client))
           (error "a moved window took the focus"))
         (let ((shot (gowl-screenshot-client client)))
           (unless (seq-find (lambda (ch) (/= ch 0)) (nth 2 shot))
             (error "the moved window shows nothing")))
         ;; Back to the desktop, then again: the same process each time.
         (cmacs-brigade-desktop-hand-back "t1" "h1")
         (funcall wait "back on the desktop"
                  (lambda () (and (null (gowl-staged-clients))
                                  (eq (plist-get (funcall program) :where)
                                      'desktop))))
         (setq answer nil)
         (cmacs-brigade-desktop-present
          "t1" "h1" "again" (lambda (ok value) (setq answer (list ok value)))
          'human)
         (funcall wait "the second move" (lambda () answer))
         (unless (car answer) (error "present again: %S" answer))
         (setq client (funcall wait "staged again" staged))
         (unless (eql (gowl-client-pid client) hop-pid)
           (error "a different process came back"))
         ;; The person looks; then the desktop stops, and it lives on.
         (unless (gowl-present-client client) (error "present refused"))
         (dotimes (_ 5) (sit-for 0.1))
         (unless (eql (cmacs-gowl-stage-client-id (gowl-focused-client))
                      (cmacs-gowl-stage-client-id client))
           (error "a presented window was not focused"))
         (cmacs-brigade-desktop-stop "t1")
         (dotimes (_ 40) (sit-for 0.1))
         (unless (and (process-attributes hop-pid)
                      (cl-find hop-pid (gowl-list-clients)
                               :key (lambda (c)
                                      (ignore-errors (gowl-client-pid c)))))
           (error "the program died with its desktop"))
         (princ (format "hop-e2e: ok %S\n" (reverse events)))
         (gowl-close-client client)
         (dotimes (_ 10) (sit-for 0.1))
         (gowl-stop))))
  "What `cmacs-brigade-desktop-hop-test-end-to-end' runs in the second cmacs.")

(ert-deftest cmacs-brigade-desktop-hop-test-end-to-end ()
  "A real program moves from a real agent desktop into a headless session.
Staged, the task's, ready; handed back; moved again; shown; and it
outlives its desktop.  Runs in a second cmacs on gowl's headless
backend with a private runtime directory -- never the live session."
  (skip-unless (fboundp 'gowl-start))
  (let ((parent (getenv "XDG_RUNTIME_DIR"))
        (program (cmacs-brigade-desktop-hop-tests--client)))
    (skip-unless (and parent (file-directory-p parent) program
                      (cmacs-brigade-desktop-hop-command)
                      (cmacs-brigade-desktop--candidates)))
    (let* ((runtime (make-temp-file (expand-file-name "chop-" parent) t))
           (default-directory (file-name-as-directory runtime))
           (emacs (expand-file-name invocation-name invocation-directory))
           (timeout (executable-find "timeout"))
           (form `(progn
                    (setq cmacs-brigade-desktop-source-directory
                          ,(cmacs-brigade-desktop-hop-tests--root)
                          cmacs-brigade-desktop-directory
                          ,(expand-file-name "d" runtime))
                    ,cmacs-brigade-desktop-hop-tests--e2e-form))
           (process-environment
            (append (list "WAYLAND_DISPLAY" "WAYLAND_SOCKET" "DISPLAY"
                          "GOWL_DISABLE_SYSTEMD=1"
                          (concat "CMACS_HOP_TEST_CLIENT=" program)
                          ;; The test runner's HOME is /nonexistent, and a
                          ;; desktop starts its programs in HOME.
                          (concat "HOME=" runtime)
                          (concat "XDG_RUNTIME_DIR=" runtime)
                          (concat "XDG_CONFIG_HOME=" runtime)
                          (concat "XDG_STATE_HOME="
                                  (expand-file-name "state" runtime))
                          "WLR_BACKENDS=headless"
                          "WLR_HEADLESS_OUTPUTS=1"
                          "WLR_RENDERER=pixman")
                    process-environment)))
      (unwind-protect
          (with-temp-buffer
            (let ((status (apply #'call-process (or timeout emacs) nil t nil
                                 (append (and timeout (list "180" emacs))
                                         (list "--batch" "-Q" "--eval"
                                               "(setq backtrace-on-error-noninteractive nil)"
                                               "--eval" (prin1-to-string form))))))
              (ert-info ((buffer-string) :prefix "child output: ")
                (skip-when (eql status 77))
                (should (eql status 0))
                (should (string-search "hop-e2e: ok" (buffer-string)))
                (should (string-search "\"ready\"" (buffer-string)))
                (should (string-search "\"presented\"" (buffer-string))))))
        (delete-directory runtime t)))))

(provide 'cmacs-brigade-desktop-hop-tests)

;;; cmacs-brigade-desktop-hop-tests.el ends here
