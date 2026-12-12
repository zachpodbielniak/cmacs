;;; cmacs-gowl-stage-tests.el --- Tests for staged windows -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The Elisp half of staged windows (cmacs-gowl-stage.el and its agent
;; tools, cmacs-gowl-stage-tools.el).  The compositor half -- that a
;; staged window is on no screen, keeps drawing, captures and takes
;; clicks -- is tested against a real Wayland client in gowl's own
;; tests/test-stage.c; here the C DEFUNs are replaced by a fake
;; compositor holding a few "windows", and what is checked is what Lisp
;; decides:
;;
;;   - an agent sees and drives ONLY the windows it owns, whoever it
;;     names, and an id it does not own reads as one that does not exist;
;;   - the owner comes from who the brigade says is calling, not from
;;     the arguments;
;;   - no tool presents a window: only the person does;
;;   - the stage-changed hook gives a spawned window its owner and keeps
;;     the ready list;
;;   - pictures land in a private directory, 0600;
;;   - the DEFUNs are where the lock guards look for them.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-brigade-tools)
(require 'cmacs-gowl-stage)
(require 'cmacs-gowl-stage-tools)

(defvar cmacs-gowl-stage-changed-functions)

(defconst cmacs-gowl-stage-tests--this-file
  (or load-file-name buffer-file-name)
  "This file, for finding the source tree.")

(defun cmacs-gowl-stage-tests--source-file (relative)
  "RELATIVE (to the source tree root) as an absolute name, or nil."
  (let ((f (expand-file-name (concat "../../" relative)
                             (file-name-directory
                              cmacs-gowl-stage-tests--this-file))))
    (and (file-readable-p f) f)))

;;;; A fake compositor

(defvar cmacs-gowl-stage-tests--windows nil
  "The fake staged windows: a list of plists (:client SYM :id N :pid P ...).")

(defvar cmacs-gowl-stage-tests--log nil
  "What the fake DEFUNs were asked to do, newest first.")

(defun cmacs-gowl-stage-tests--win (client)
  "The fake window plist of CLIENT."
  (cl-find client cmacs-gowl-stage-tests--windows
           :key (lambda (w) (plist-get w :client))))

(defmacro cmacs-gowl-stage-tests--with-fake (windows &rest body)
  "Run BODY with the gowl DEFUNs faked over WINDOWS (plists).
Every stub takes &rest: a C DEFUN's arity is not what `cl-letf' sees
when the test is byte-compiled."
  (declare (indent 1))
  `(let* ((cmacs-gowl-stage-tests--windows ,windows)
          (cmacs-gowl-stage-tests--log nil)
          (cmacs-gowl-stage--owners (make-hash-table :test 'eql))
          (cmacs-gowl-stage--pending (make-hash-table :test 'eql))
          (cmacs-gowl-stage--expected (make-hash-table :test 'eql))
          (cmacs-gowl-stage--ready-notes (make-hash-table :test 'eql))
          (cmacs-gowl-stage--ready nil)
          (cmacs-gowl-stage-tools--spawns nil)
          (cmacs-gowl-stage-bar-slot nil)
          (cmacs-gowl-stage-notify nil)
          (shots (make-temp-file "cmacs-stage-test-" t))
          (cmacs-gowl-stage-shot-directory (expand-file-name "shots" shots)))
     (unwind-protect
         (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
                   ((symbol-function 'gowl-stage-available-p) (lambda (&rest _) t))
                   ((symbol-function 'gowl-staged-clients)
                    (lambda (&rest _)
                      (mapcar (lambda (w) (plist-get w :client))
                              (cl-remove-if-not (lambda (w) (plist-get w :staged))
                                                cmacs-gowl-stage-tests--windows))))
                   ((symbol-function 'gowl-client-staged-p)
                    (lambda (c &rest _)
                      (plist-get (cmacs-gowl-stage-tests--win c) :staged)))
                   ((symbol-function 'gowl-client-info)
                    (lambda (c &rest _)
                      (let ((w (cmacs-gowl-stage-tests--win c)))
                        (list (cons 'id (plist-get w :id))
                              (cons 'title (plist-get w :title))
                              (cons 'app-id (plist-get w :app))))))
                   ((symbol-function 'gowl-client-pid)
                    (lambda (c &rest _) (plist-get (cmacs-gowl-stage-tests--win c) :pid)))
                   ((symbol-function 'gowl-stage-info)
                    (lambda (c &rest _)
                      (let ((w (cmacs-gowl-stage-tests--win c)))
                        (list :width 640 :height 480
                              :ready (plist-get w :ready) :note nil))))
                   ((symbol-function 'gowl-stage-pointer)
                    (lambda (c steps &rest _)
                      (push (list 'pointer c steps) cmacs-gowl-stage-tests--log)
                      t))
                   ((symbol-function 'gowl-client-type-text)
                    (lambda (c text &rest _)
                      (push (list 'type c text) cmacs-gowl-stage-tests--log)
                      (length text)))
                   ((symbol-function 'gowl-client-send-key)
                    (lambda (c key &rest _)
                      (push (list 'key c key) cmacs-gowl-stage-tests--log)
                      t))
                   ((symbol-function 'gowl-stage-ready)
                    (lambda (c note &rest _)
                      (push (list 'ready c note) cmacs-gowl-stage-tests--log)
                      t))
                   ((symbol-function 'gowl-stage-resize)
                    (lambda (c w h &rest _)
                      (push (list 'resize c w h) cmacs-gowl-stage-tests--log)
                      t))
                   ((symbol-function 'gowl-close-client)
                    (lambda (c &rest _)
                      (push (list 'close c) cmacs-gowl-stage-tests--log)
                      t))
                   ((symbol-function 'gowl-present-client)
                    (lambda (c &rest _)
                      (push (list 'present c) cmacs-gowl-stage-tests--log)
                      t))
                   ((symbol-function 'gowl-stage-spawn)
                    (lambda (cmd w h &rest _)
                      (push (list 'spawn cmd w h) cmacs-gowl-stage-tests--log)
                      4242))
                   ((symbol-function 'gowl-stage-pid)
                    (lambda (pid w h &optional every &rest _)
                      (push (list 'stage-pid pid w h every)
                            cmacs-gowl-stage-tests--log)
                      t))
                   ((symbol-function 'gowl-stage-forget-pid)
                    (lambda (pid &rest _)
                      (push (list 'forget-pid pid) cmacs-gowl-stage-tests--log)
                      t))
                   ((symbol-function 'gowl-screenshot-client)
                    (lambda (&rest _) (list 2 2 (make-string 16 0))))
                   ((symbol-function 'gowl-screenshot-save-png)
                    (lambda (_w _h _data path &rest _)
                      (write-region "png" nil path nil 'silent)
                      t)))
           ,@body)
       (delete-directory shots t))))

(defun cmacs-gowl-stage-tests--two-agents ()
  "Two staged windows: 7 is task-a's, 8 is task-b's, 9 the person's."
  (list (list :client 'win-a :id 7 :pid 100 :app "librewolf" :title "A"
              :staged t)
        (list :client 'win-b :id 8 :pid 200 :app "foot" :title "B" :staged t)
        (list :client 'win-u :id 9 :pid 300 :app "gimp" :title "U" :staged t)))

(defun cmacs-gowl-stage-tests--own (alist)
  "Record ALIST, ((ID . OWNER) ...), in the owner table."
  (pcase-dolist (`(,id . ,owner) alist)
    (puthash id owner cmacs-gowl-stage--owners)))

;;;; Scope

(ert-deftest cmacs-gowl-stage-test-agent-sees-only-its-own ()
  "stage_windows lists the caller's windows and nobody else's."
  (cmacs-gowl-stage-tests--with-fake (cmacs-gowl-stage-tests--two-agents)
    (cmacs-gowl-stage-tests--own '((7 . "task-a") (8 . "task-b")))
    (let ((a (json-parse-string
              (cmacs-brigade-call-tool "stage_windows" "{}" 'tester nil "task-a")
              :object-type 'alist :array-type 'list)))
      (should (equal (mapcar (lambda (w) (alist-get 'id w)) a) '(7))))
    (let ((b (json-parse-string
              (cmacs-brigade-call-tool "stage_windows" "{}" 'tester nil "task-b")
              :object-type 'alist :array-type 'list)))
      (should (equal (mapcar (lambda (w) (alist-get 'id w)) b) '(8))))
    ;; An MCP client that is no task owns nothing here.
    (should (equal (cmacs-brigade-call-tool "stage_windows" "{}" "mcp") "[]"))
    ;; Who calls is the dispatch's binding, not a hand-off global that
    ;; could outlive its call (bug-hunt #62).
    (should-not (boundp 'cmacs-gowl-stage-tools--caller))))

(ert-deftest cmacs-gowl-stage-test-agent-cannot-drive-another ()
  "A window id the caller does not own reads as one that does not exist."
  (cmacs-gowl-stage-tests--with-fake (cmacs-gowl-stage-tests--two-agents)
    (cmacs-gowl-stage-tests--own '((7 . "task-a") (8 . "task-b")))
    (dolist (call '(("stage_click" . "{\"id\":8,\"x\":1,\"y\":1}")
                    ("stage_type" . "{\"id\":8,\"text\":\"hi\"}")
                    ("stage_key" . "{\"id\":8,\"key\":\"Return\"}")
                    ("stage_screenshot" . "{\"id\":8}")
                    ("stage_close" . "{\"id\":8}")
                    ("stage_ready" . "{\"id\":9,\"note\":\"x\"}")))
      (let ((answer (cmacs-brigade-call-tool (car call) (cdr call)
                                             'tester nil "task-a")))
        (should (string-match-p "\\`Error: you have no staged window" answer))))
    (should-not cmacs-gowl-stage-tests--log)
    ;; Its own works.
    (should (equal (cmacs-brigade-call-tool "stage_click"
                                            "{\"id\":7,\"x\":40,\"y\":30}"
                                            'tester nil "task-a")
                   "Clicked left at 40, 30 in window 7."))
    (pcase-let ((`(pointer ,c ,steps) (car cmacs-gowl-stage-tests--log)))
      (should (eq c 'win-a))
      (should (equal steps '((:type click :x 40 :y 30 :button left :count 1)))))))

(ert-deftest cmacs-gowl-stage-test-owner-is-not-an-argument ()
  "Naming an owner, a task or a desktop in the arguments changes nothing."
  (cmacs-gowl-stage-tests--with-fake (cmacs-gowl-stage-tests--two-agents)
    (cmacs-gowl-stage-tests--own '((7 . "task-a") (8 . "task-b")))
    (should (string-match-p
             "\\`Error: you have no staged window"
             (cmacs-brigade-call-tool
              "stage_type"
              "{\"id\":8,\"text\":\"x\",\"owner\":\"task-b\",\"task\":\"task-b\"}"
              'tester nil "task-a")))
    (should-not cmacs-gowl-stage-tests--log)))

(ert-deftest cmacs-gowl-stage-test-no-tool-presents ()
  "Only the person presents a window: no tool may, and none takes an owner."
  (dolist (name (cmacs-brigade-registry-list 'tool))
    (let ((tool (cmacs-brigade-registry-get 'tool name)))
      (when (eq (cmacs-brigade-tool-group tool) 'stage)
        (should-not (string-match-p "present\\|focus\\|give"
                                    (cmacs-brigade-tool-wire-name tool)))
        (should-not (cl-find-if
                     (lambda (p)
                       (string-match-p "owner\\|task\\|agent"
                                       (plist-get p :name)))
                     (cmacs-brigade-tool-params tool))))))
  (should (cmacs-brigade-registry-get 'tool 'stage-ready))
  (should (cmacs-brigade-registry-get 'tool 'stage-spawn)))

(ert-deftest cmacs-gowl-stage-test-every-acting-tool-is-destructive ()
  "Input and lifecycle tools are destructive with an undo decision; looking is not."
  (dolist (name '(stage-spawn stage-click stage-drag stage-scroll stage-hover
                  stage-key stage-type stage-resize stage-close))
    (let ((tool (cmacs-brigade-registry-get 'tool name)))
      (should tool)
      (should (cmacs-brigade-tool-destructive tool))
      (should (cmacs-brigade-tool-undo tool))))
  (dolist (name '(stage-windows stage-screenshot stage-ready))
    (should-not (cmacs-brigade-tool-destructive
                 (cmacs-brigade-registry-get 'tool name)))))

;;;; Spawning and the hook

(ert-deftest cmacs-gowl-stage-test-spawn-gives-the-window-its-owner ()
  "A window a task spawned staged is the task's when it maps."
  (cmacs-gowl-stage-tests--with-fake
      (list (list :client 'win-new :id 12 :pid 4242 :app "foot" :title "t"
                  :staged t))
    (should (string-match-p
             "\\`Started foot staged (pid 4242)"
             (cmacs-brigade-call-tool "stage_spawn"
                                      "{\"command\":\"foot\",\"width\":900}"
                                      'tester nil "task-a")))
    (should (equal (reverse cmacs-gowl-stage-tests--log)
                   '((spawn "foot" 900 800) (stage-pid 4242 900 800 t))))
    (run-hook-with-args 'cmacs-gowl-stage-changed-functions
                        'win-new "staged" nil)
    (should (equal (cmacs-gowl-stage-owner 'win-new) "task-a"))
    ;; Every window of an agent's program is staged, so its owner is
    ;; kept for the windows still to come (bug-hunt #53).
    (should (equal (gethash 4242 cmacs-gowl-stage--pending) "task-a"))))

(ert-deftest cmacs-gowl-stage-test-agent-spawn-stages-every-window ()
  "An agent's spawn stages every window its program maps, not the first.
With only the first staged, Ctrl+N in a staged browser put a real
window on the person's screen and took their focus (bug-hunt #53)."
  (cmacs-gowl-stage-tests--with-fake
      (list (list :client 'win-1 :id 12 :pid 4242 :app "librewolf" :title "1"
                  :staged t)
            (list :client 'win-2 :id 13 :pid 4242 :app "librewolf" :title "2"
                  :staged t))
    (cmacs-brigade-call-tool "stage_spawn" "{\"command\":\"librewolf\"}"
                             'tester nil "task-a")
    (should (member '(stage-pid 4242 1280 800 t) cmacs-gowl-stage-tests--log))
    (should (gethash 4242 cmacs-gowl-stage--expected))
    ;; Both windows belong to the task when they map.
    (run-hook-with-args 'cmacs-gowl-stage-changed-functions 'win-1 "staged" nil)
    (run-hook-with-args 'cmacs-gowl-stage-changed-functions 'win-2 "staged" nil)
    (should (equal (cmacs-gowl-stage-owner 'win-1) "task-a"))
    (should (equal (cmacs-gowl-stage-owner 'win-2) "task-a"))
    ;; A person's own staged spawn still stages only the first.
    (setq cmacs-gowl-stage-tests--log nil)
    (cmacs-gowl-stage-spawn "foot")
    (should-not (assq 'stage-pid cmacs-gowl-stage-tests--log))))

(ert-deftest cmacs-gowl-stage-test-owner-from-the-dispatch-binding ()
  "The owner is read from `cmacs-brigade-current-call' (bug-hunt #62).
A veto by a later before-tool-call hook used to leave a hand-off global
set, and the next stage call ran as the vetoed caller."
  (should (equal (let ((cmacs-brigade-current-call '(:tool "stage_windows"
                                                     :task "task-a")))
                   (cmacs-gowl-stage-tools--owner))
                 "task-a"))
  (should (equal (let ((cmacs-brigade-current-call nil))
                   (cmacs-gowl-stage-tools--owner))
                 "mcp"))
  (cmacs-gowl-stage-tests--with-fake (cmacs-gowl-stage-tests--two-agents)
    (cmacs-gowl-stage-tests--own '((7 . "task-a") (8 . "task-b")))
    (let ((veto (lambda (req) (not (equal (plist-get req :task) "task-a")))))
      (unwind-protect
          (progn
            (add-hook 'cmacs-brigade-before-tool-call-functions veto 90)
            ;; task-a is vetoed...
            (should (string-match-p
                     "vetoed"
                     (cmacs-brigade-call-tool "stage_windows" "{}"
                                              'tester nil "task-a"))))
        (remove-hook 'cmacs-brigade-before-tool-call-functions veto)))
    ;; ...and the next caller, no task, is not taken for task-a.
    (should (equal (cmacs-brigade-call-tool "stage_windows" "{}" "mcp")
                   "[]"))))

;;;; The general window tools and staged windows

(require 'cmacs-gowl-tools)
(require 'cmacs-redact nil t)

(defmacro cmacs-gowl-stage-tests--with-tools (&rest body)
  "Run BODY in the fake compositor with the gowl_* tools able to list it.
The redaction rules show every window: what is under test is the stage
ownership, not them."
  (declare (indent 0))
  `(cmacs-gowl-stage-tests--with-fake
       (append (cmacs-gowl-stage-tests--two-agents)
               (list (list :client 'win-t :id 3 :pid 400 :app "kitty"
                           :title "T" :staged nil)))
     (cmacs-gowl-stage-tests--own '((7 . "task-a") (8 . "task-b")))
     (cl-letf (((symbol-function 'gowl-list-clients)
                (lambda (&rest _)
                  (mapcar (lambda (w) (plist-get w :client))
                          cmacs-gowl-stage-tests--windows)))
               ((symbol-function 'gowl-find-client) (lambda (&rest _) nil))
               ((symbol-function 'gowl-focused-client) (lambda (&rest _) nil))
               ((symbol-function 'gowl-focus-client)
                (lambda (c &rest _)
                  (push (list 'focus c) cmacs-gowl-stage-tests--log) t))
               ((symbol-function 'gowl-client-set-geometry)
                (lambda (c &rest _)
                  (push (list 'geometry c) cmacs-gowl-stage-tests--log) t))
               ((symbol-function 'cmacs-redact-window)
                (lambda (app title &rest _) (cons app title))))
       ,@body)))

(ert-deftest cmacs-gowl-stage-test-window-tools-hide-others-staged ()
  "gowl_list_clients and friends show a caller only its own staged windows.
They listed, closed and moved any staged window by pattern, which was a
way round the stage tools' ownership (bug-hunt #55)."
  (cmacs-gowl-stage-tests--with-tools
    (let ((ids (mapcar (lambda (w) (alist-get 'id w))
                       (json-parse-string
                        (cmacs-brigade-call-tool "gowl_list_clients" "{}"
                                                 'tester nil "task-a")
                        :object-type 'alist :array-type 'list))))
      ;; Its own staged window and the ordinary one; not task-b's, not
      ;; the person's.
      (should (equal (sort ids #'<) '(3 7))))
    (should (string-match-p
             "\\`Error: no client matching"
             (cmacs-brigade-call-tool "gowl_close_client"
                                      "{\"pattern\":\"foot\"}"
                                      'tester nil "task-a")))
    (should (string-match-p
             "\\`Error: no client matching"
             (cmacs-brigade-call-tool "gowl_close_client"
                                      "{\"pattern\":\"gimp\"}"
                                      'tester nil "task-a")))
    (should-not (assq 'close cmacs-gowl-stage-tests--log))
    ;; Even its own staged window is not put on a screen by these.
    (should (string-match-p
             "staged"
             (cmacs-brigade-call-tool "gowl_focus_client"
                                      "{\"pattern\":\"librewolf\"}"
                                      'tester nil "task-a")))
    (should-not (assq 'focus cmacs-gowl-stage-tests--log))
    ;; An ordinary window is as it was.
    (cmacs-brigade-call-tool "gowl_focus_client" "{\"pattern\":\"kitty\"}"
                             'tester nil "task-a")
    (should (equal (assq 'focus cmacs-gowl-stage-tests--log) '(focus win-t)))))

(ert-deftest cmacs-gowl-stage-test-ready-list ()
  "Ready puts a window at the head of the ready list; present or close clears it."
  (cmacs-gowl-stage-tests--with-fake (cmacs-gowl-stage-tests--two-agents)
    (cl-letf (((symbol-function 'run-at-time) (lambda (&rest _) nil)))
      (run-hook-with-args 'cmacs-gowl-stage-changed-functions 'win-a "ready" "done")
      (run-hook-with-args 'cmacs-gowl-stage-changed-functions 'win-b "ready" nil)
      (should (equal cmacs-gowl-stage--ready '(8 7)))
      (run-hook-with-args 'cmacs-gowl-stage-changed-functions 'win-b "presented" nil)
      (should (equal cmacs-gowl-stage--ready '(7)))
      (run-hook-with-args 'cmacs-gowl-stage-changed-functions 'win-a "closed" nil)
      (should (equal cmacs-gowl-stage--ready nil)))))

(ert-deftest cmacs-gowl-stage-test-unowned-is-the-persons ()
  "A window staged with no recorded owner belongs to the person."
  (cmacs-gowl-stage-tests--with-fake (cmacs-gowl-stage-tests--two-agents)
    (run-hook-with-args 'cmacs-gowl-stage-changed-functions 'win-u "staged" nil)
    (should (equal (cmacs-gowl-stage-owner 'win-u) "user"))
    (should (equal (cmacs-brigade-call-tool "stage_windows" "{}" "mcp") "[]"))
    (cmacs-gowl-stage-give 'win-u "mcp")
    (should (equal (mapcar (lambda (w) (alist-get 'id w))
                           (json-parse-string
                            (cmacs-brigade-call-tool "stage_windows" "{}" "mcp")
                            :object-type 'alist :array-type 'list))
                   '(9)))))

;;;; Hunt 3 (cmacs-elisp #2, #6)

(ert-deftest cmacs-gowl-stage-test-windows-redacted-by-pid ()
  "stage_windows asks the redaction rules with the pid, and leaves out
an excluded window instead of listing it with blank names."
  (cmacs-gowl-stage-tests--with-fake
      (list (list :client 'win-a :id 7 :pid 100 :app "librewolf" :title "A"
                  :staged t)
            (list :client 'win-s :id 8 :pid 666 :app "keepassxc"
                  :title "Vault" :staged t))
    (cmacs-gowl-stage-tests--own '((7 . "task-a") (8 . "task-a")))
    (let ((asked nil))
      (cl-letf (((symbol-function 'cmacs-redact-window)
                 (lambda (app title &optional pid &rest _)
                   (push pid asked)
                   (unless (eql pid 666) (cons app title)))))
        (let ((rows (json-parse-string
                     (cmacs-brigade-call-tool "stage_windows" "{}"
                                              'tester nil "task-a")
                     :object-type 'alist :array-type 'list)))
          (should (equal (mapcar (lambda (w) (alist-get 'id w)) rows) '(7)))
          (should (equal (sort asked #'<) '(100 666))))))))

(ert-deftest cmacs-gowl-stage-test-spawn-handed-off ()
  "A spawned program that exits without a staged window is reported once.
A single-instance program hands its request to the copy the person
runs, whose window opens on their screen; stage_windows said [] and
the agent retried."
  (cmacs-gowl-stage-tests--with-fake nil
    (cl-letf (((symbol-function 'cmacs-gowl-stage-tools--pid-gone-p)
               (lambda (&rest _) t)))
      (cmacs-brigade-call-tool "stage_spawn"
                               "{\"command\":\"librewolf https://x.org\"}"
                               'tester nil "task-a")
      ;; Not another task's business.
      (should (equal (cmacs-brigade-call-tool "stage_windows" "{}"
                                              'tester nil "task-b")
                     "[]"))
      (let ((answer (cmacs-brigade-call-tool "stage_windows" "{}"
                                             'tester nil "task-a")))
        (should (string-match-p "\\`Error: you have no staged windows" answer))
        (should (string-match-p "Process 4242 (librewolf https://x.org)"
                                answer))
        (should (string-match-p "--new-instance" answer)))
      ;; Said once.
      (should (equal (cmacs-brigade-call-tool "stage_windows" "{}"
                                              'tester nil "task-a")
                     "[]")))))

(ert-deftest cmacs-gowl-stage-test-spawn-with-a-window-is-no-handoff ()
  "A spawn whose window was staged is not reported when it exits."
  (cmacs-gowl-stage-tests--with-fake
      (list (list :client 'win-new :id 12 :pid 4242 :app "foot" :title "t"
                  :staged t))
    (cmacs-brigade-call-tool "stage_spawn" "{\"command\":\"foot\"}"
                             'tester nil "task-a")
    (run-hook-with-args 'cmacs-gowl-stage-changed-functions
                        'win-new "staged" nil)
    (should-not cmacs-gowl-stage-tools--spawns)))

(ert-deftest cmacs-gowl-stage-test-spawn-example-is-a-private-instance ()
  "stage_spawn's own example does not open the person's browser.
\"librewolf URL\" hands the page to the browser already running."
  (let* ((tool (cmacs-brigade-registry-get 'tool 'stage-spawn))
         (command (cl-find "command" (cmacs-brigade-tool-params tool)
                           :key (lambda (p) (format "%s" (plist-get p :name)))
                           :test #'equal))
         (text (format "%s" (plist-get command :doc))))
    (should (string-match-p "--new-instance --profile" text))
    (should (string-match-p "single-instance"
                            (cmacs-brigade-tool-description tool)))))

;;;; Pictures
;;;; Pictures

(ert-deftest cmacs-gowl-stage-test-screenshot-is-private ()
  "A picture of a staged window is a 0600 file in a 0700 directory."
  (cmacs-gowl-stage-tests--with-fake (cmacs-gowl-stage-tests--two-agents)
    (cmacs-gowl-stage-tests--own '((7 . "task-a")))
    (let ((answer (cmacs-brigade-call-tool "stage_screenshot" "{\"id\":7}"
                                           'tester nil "task-a")))
      (should (string-match "2x2 pixels, saved as \\(.*\\.png\\)\\." answer))
      (let ((file (match-string 1 answer)))
        (should (file-in-directory-p file cmacs-gowl-stage-shot-directory))
        (should (equal (file-modes file) #o600))
        (should (equal (file-modes cmacs-gowl-stage-shot-directory) #o700))))))

;;;; The C half is where the guards look

(ert-deftest cmacs-gowl-stage-test-defuns-take-the-lock ()
  "Every stage DEFUN takes the gowl lock before reaching the compositor.
The general guard in cmacs-gowl-tests.el covers them too; this one
fails by name if a stage DEFUN is ever moved out of cmacs-gowl.c."
  (let ((source (cmacs-gowl-stage-tests--source-file "cmacs/gowl/cmacs-gowl.c")))
    (skip-unless source)
    (with-temp-buffer
      (insert-file-contents source)
      (dolist (name '("gowl-stage-available-p" "gowl-stage-spawn" "gowl-stage-pid"
                      "gowl-stage-client" "gowl-present-client"
                      "gowl-staged-clients" "gowl-client-staged-p"
                      "gowl-stage-info" "gowl-stage-resize" "gowl-stage-ready"
                      "gowl-stage-pointer" "gowl-client-type-text"
                      "gowl-client-send-key"))
        (goto-char (point-min))
        (should (search-forward (format "DEFUN (\"%s\"" name) nil t))
        (let ((end (save-excursion
                     (if (re-search-forward "^DEFUN (" nil t)
                         (match-beginning 0)
                       (point-max)))))
          (should (search-forward "cmacs_gowl_lock_scoped ()" end t)))))))

;;;; End to end, in a second cmacs on gowl's headless backend

(defun cmacs-gowl-stage-tests--client ()
  "A program that maps a Wayland window, or nil."
  (seq-find #'executable-find '("gst" "foot" "weston-terminal" "kitty")))

(defconst cmacs-gowl-stage-tests--e2e-form
  '(progn
     (setq cmacs-gowl-ipc nil)
     (require 'cmacs-gowl)
     (if (not (gowl-start))
         (progn (princ "stage-e2e: no compositor\n") (kill-emacs 77))
       (require 'cmacs-gowl-stage)
       (cmacs-gowl--install-hook-bridges)
       (let ((events nil) (client nil) (deadline (+ (float-time) 30)))
         (add-hook 'cmacs-gowl-stage-changed-functions
                   (lambda (_c what _note) (push what events)))
         (unless (gowl-stage-available-p)
           (error "staging is not available"))
         (cmacs-gowl-stage-spawn (getenv "CMACS_GOWL_TEST_CLIENT")
                                 :width 640 :height 400 :owner "task-e2e")
         (while (and (null client) (< (float-time) deadline))
           (sit-for 0.1)
           (setq client (car (gowl-staged-clients))))
         (unless client (error "the spawned window never mapped staged"))
         ;; Let it draw a few frames on its stage.
         (dotimes (_ 20) (sit-for 0.1))
         ;; By id: two wrappers of one client are not `equal'.
         (when (eql (cmacs-gowl-stage-client-id (gowl-focused-client))
                    (cmacs-gowl-stage-client-id client))
           (error "a staged window took the focus"))
         (let ((info (gowl-stage-info client))
               (shot (gowl-screenshot-client client)))
           (unless (and (= (plist-get info :width) 640)
                        (= (plist-get info :height) 400))
             (error "stage size %S" info))
           (unless (and (= (nth 0 shot) 640) (= (nth 1 shot) 400))
             (error "screenshot size %S x %S" (nth 0 shot) (nth 1 shot)))
           (unless (seq-find (lambda (ch) (/= ch 0)) (nth 2 shot))
             (error "the screenshot is empty")))
         (unless (gowl-stage-pointer client '((:type click :x 20 :y 20)))
           (error "the click was not delivered"))
         (unless (gowl-client-type-text client "echo staged")
           (error "the text was not delivered"))
         (gowl-stage-ready client "the e2e test is done")
         (dotimes (_ 5) (sit-for 0.1))
         (unless (equal (cmacs-gowl-stage-owner client) "task-e2e")
           (error "owner %S" (cmacs-gowl-stage-owner client)))
         (unless (gowl-present-client client)
           (error "present refused"))
         (dotimes (_ 5) (sit-for 0.1))
         (when (gowl-client-staged-p client)
           (error "still staged after present"))
         (unless (eql (cmacs-gowl-stage-client-id (gowl-focused-client))
                      (cmacs-gowl-stage-client-id client))
           (error "a presented window was not focused"))
         (princ (format "stage-e2e: ok %S\n" (reverse events)))
         (gowl-close-client client)
         (dotimes (_ 5) (sit-for 0.1))
         (gowl-stop))))
  "What `cmacs-gowl-stage-test-end-to-end' runs in the second cmacs.")

(ert-deftest cmacs-gowl-stage-test-end-to-end ()
  "A real window stages, captures at its stage size, takes input, and presents.
Runs in a second cmacs on gowl's headless backend with a private runtime
directory -- never the live session."
  (skip-unless (fboundp 'gowl-start))
  (let ((parent (getenv "XDG_RUNTIME_DIR"))
        (program (cmacs-gowl-stage-tests--client)))
    (skip-unless (and parent (file-directory-p parent) program))
    (let* ((runtime (make-temp-file
                     (expand-file-name "cmacs-stage-test-" parent) t))
           (default-directory (file-name-as-directory runtime))
           (emacs (expand-file-name invocation-name invocation-directory))
           (timeout (executable-find "timeout"))
           (process-environment
            (append (list "WAYLAND_DISPLAY" "WAYLAND_SOCKET" "DISPLAY"
                          "GOWL_DISABLE_SYSTEMD=1"
                          (concat "CMACS_GOWL_TEST_CLIENT=" program)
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
                                 (append (and timeout (list "120" emacs))
                                         (list "--batch" "-Q"
                                               ;; Kept out of ~/.emacs.d: with XDG_CONFIG_HOME moved
                                               ;; and HOME not, that is where the child would make
                                               ;; its eln-cache, and the directory then hides the
                                               ;; person's ~/.config/emacs from every later Emacs.
                                               (concat "--init-directory="
                                                       (expand-file-name "emacs.d" runtime))
                                               "--eval"
                                               "(setq backtrace-on-error-noninteractive nil)"
                                               "--eval"
                                               (prin1-to-string
                                                cmacs-gowl-stage-tests--e2e-form))))))
              (ert-info ((buffer-string) :prefix "child output: ")
                (skip-when (eql status 77))
                (should (eql status 0))
                (should (string-search "stage-e2e: ok" (buffer-string)))
                (should (string-search "\"staged\"" (buffer-string)))
                (should (string-search "\"ready\"" (buffer-string)))
                (should (string-search "\"presented\"" (buffer-string))))))
        (delete-directory runtime t)))))

(provide 'cmacs-gowl-stage-tests)

;;; cmacs-gowl-stage-tests.el ends here
