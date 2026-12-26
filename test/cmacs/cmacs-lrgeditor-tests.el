;;; cmacs-lrgeditor-tests.el --- tests for the embedded lrgeditor shell  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Two tiers.  The key translation is pure and runs in batch.  The rest
;; hosts libregnum's real editor application in a view, which needs a GL
;; context (a display); those tests skip without one.  Run them under a
;; private headless compositor, never against a live desktop session.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-lrgeditor)

(defun cmacs-lrgeditor-tests--gl-skip-or ()
  "Skip unless a GL view can be hosted and the shell is built."
  (unless (and (display-graphic-p)
               (fboundp 'cmacs-libregnum-supported-p)
               (cmacs-libregnum-supported-p)
               (fboundp 'cmacs-lrgeditor--attach))
    (ert-skip "no display / lrgeditor shell not built")))

;;;; Key translation (batch).

(ert-deftest cmacs-lrgeditor-tests-translate-letters ()
  "Letters map to raylib KEY_A..KEY_Z and type themselves."
  (should (equal (cmacs-lrgeditor--translate ?w) '(87 0 "w")))
  ;; Upper case is the same key with shift.
  (should (equal (cmacs-lrgeditor--translate ?W) '(87 1 "W"))))

(ert-deftest cmacs-lrgeditor-tests-translate-control ()
  "C-s is KEY_S with the control bit and types nothing."
  (should (equal (cmacs-lrgeditor--translate ?\C-s) '(83 2 nil)))
  (should (equal (cmacs-lrgeditor--translate (aref (kbd "C-S-z") 0))
                 '(90 3 nil))))

(ert-deftest cmacs-lrgeditor-tests-translate-symbols ()
  "Function and editing keys map to their raylib codes."
  (should (equal (car (cmacs-lrgeditor--translate 'f5)) 294))
  (should (equal (car (cmacs-lrgeditor--translate 'S-f5)) 294))
  (should (= (cadr (cmacs-lrgeditor--translate 'S-f5)) 1))
  (should (equal (car (cmacs-lrgeditor--translate 'delete)) 261))
  (should (equal (car (cmacs-lrgeditor--translate ?\r)) 257))
  (should (equal (car (cmacs-lrgeditor--translate 'escape)) 256)))

(ert-deftest cmacs-lrgeditor-tests-translate-shifted-punctuation ()
  "Shifted punctuation is its base key plus shift, and types itself."
  (should (equal (cmacs-lrgeditor--translate ?!) '(49 1 "!")))
  (should (equal (cmacs-lrgeditor--translate ?:) '(59 1 ":"))))

(ert-deftest cmacs-lrgeditor-tests-translate-ignores-mouse ()
  "Mouse events are not keys."
  (should-not (cmacs-lrgeditor--translate 'mouse-1))
  (should-not (cmacs-lrgeditor--translate 'down-mouse-1)))

(ert-deftest cmacs-lrgeditor-tests-passthrough-keys ()
  "The prefix and pass-through keys are not the editor's."
  (with-temp-buffer
    (cmacs-lrgeditor--install-escapes)
    (should (keymapp (lookup-key cmacs-lrgeditor-mode-map
                                 (kbd cmacs-lrgeditor-prefix))))
    (should (eq (lookup-key cmacs-lrgeditor-prefix-map (kbd "a"))
                #'cmacs-lrgeditor-run-action))
    ;; An explicitly unbound key does not take the default binding.
    (should-not (lookup-key cmacs-lrgeditor-mode-map (kbd "M-x")))
    (should (eq (lookup-key cmacs-lrgeditor-mode-map (kbd "C-s") t)
                #'cmacs-lrgeditor-dispatch-key))))

;;;; Visiting assets with C-x C-f (batch).

(defun cmacs-lrgeditor-tests--example (rel)
  "Return libregnum example file REL, or skip when the submodule lacks it."
  (let ((f (expand-file-name (concat "deps/libregnum/" rel)
                             (or (bound-and-true-p source-directory) ""))))
    (unless (file-readable-p f)
      (ert-skip (format "no %s in the libregnum submodule" rel)))
    f))

(ert-deftest cmacs-lrgeditor-tests-visit-regexp ()
  "Asset types reach `cmacs-lrgeditor-visit-mode'; other files do not."
  (dolist (f '("/p/levels/a.rlevel" "/p/music/neon.rsong" "/p/fx/hit.rfoley"
               "/p/m/base.rmat" "/p/ai/guard.rbt" "/p/project.ryaml"
               "/p/s/intro.rseq"))
    (should (eq (assoc-default f auto-mode-alist #'string-match)
                'cmacs-lrgeditor-visit-mode)))
  (dolist (f '("/p/main.rs" "/p/notes.yaml" "/p/other.ryaml" "/p/x.rsongs"))
    (should-not (eq (assoc-default f auto-mode-alist #'string-match)
                    'cmacs-lrgeditor-visit-mode))))

(ert-deftest cmacs-lrgeditor-tests-can-open-p ()
  "The shell's own routing decides, from the file's format."
  (skip-unless (fboundp 'cmacs-lrgeditor-can-open-p))
  (should (cmacs-lrgeditor-can-open-p
           (cmacs-lrgeditor-tests--example "examples/data/music/neon-drive.rsong")))
  (should (cmacs-lrgeditor-can-open-p
           (cmacs-lrgeditor-tests--example
            "examples/data/levels/level-3d-runtime.rlevel")))
  (should-not (cmacs-lrgeditor-can-open-p
               (cmacs-lrgeditor-tests--example "README.org"))))

(ert-deftest cmacs-lrgeditor-tests-visit-guards ()
  "Visits from code, as text, or in a text frame keep the text buffer."
  (skip-unless (fboundp 'cmacs-lrgeditor-can-open-p))
  (let ((song (cmacs-lrgeditor-tests--example
               "examples/data/music/neon-drive.rsong")))
    (unwind-protect
        (progn
          ;; Asked for as text: never pending.
          (let ((this-command 'find-file)
                (cmacs-lrgeditor--visit-as-text t))
            (with-current-buffer (find-file-noselect song)
              (should-not cmacs-lrgeditor--pending-visit)
              (should buffer-file-name)))
          (kill-buffer (get-file-buffer song))
          ;; No command running (start-up, timers): never pending.
          (let ((this-command nil))
            (with-current-buffer (find-file-noselect song)
              (should-not cmacs-lrgeditor--pending-visit)))
          (kill-buffer (get-file-buffer song))
          ;; Interactive: pending.  In a text-only frame the take-over
          ;; then leaves the text buffer alone (a graphical run takes it
          ;; into the shell instead -- the GL test below covers that).
          (let ((this-command 'find-file))
            (find-file song))
          (should (buffer-local-value 'cmacs-lrgeditor--pending-visit
                                      (get-file-buffer song)))
          (unless (display-graphic-p)
            (cmacs-lrgeditor--take-pending-visits)
            (should (get-file-buffer song))
            (should-not (buffer-local-value 'cmacs-lrgeditor--pending-visit
                                            (get-file-buffer song)))))
      (remove-hook 'post-command-hook #'cmacs-lrgeditor--take-pending-visits)
      (when (get-file-buffer song) (kill-buffer (get-file-buffer song))))))

;;;; The real shell (needs GL).

(ert-deftest cmacs-lrgeditor-tests-find-file-opens-in-shell ()
  "An interactive visit of a .rsong lands in the shell, not a text buffer."
  (cmacs-lrgeditor-tests--gl-skip-or)
  (let* ((song (cmacs-lrgeditor-tests--example
                "examples/data/music/neon-drive.rsong"))
         (dir (make-temp-file "cmacs-lrgeditor-" t))
         (cmacs-lrgeditor-settings-file (expand-file-name "editor.yaml" dir))
         (cmacs-lrgeditor-start-server nil)
         (cmacs-lrgeditor-connect-libregnum-el nil))
    (unwind-protect
        (progn
          (let ((this-command 'find-file))
            (find-file song))
          (cmacs-lrgeditor--take-pending-visits)
          (should-not (get-file-buffer song))
          (should (eq (window-buffer (selected-window))
                      (get-buffer "*lrgeditor*")))
          (should (cmacs-lrgeditor-attached-p (get-buffer "*lrgeditor*"))))
      (when (get-buffer "*lrgeditor*")
        (let ((cmacs-lrgeditor-confirm-unsaved nil))
          (kill-buffer "*lrgeditor*")))
      (when (get-file-buffer song) (kill-buffer (get-file-buffer song)))
      (delete-directory dir t))))

(ert-deftest cmacs-lrgeditor-tests-symbols ()
  "The shell's primitives are defined when libregnum is built."
  (skip-unless (fboundp 'cmacs-libregnum-supported-p))
  (dolist (fn '(cmacs-lrgeditor--attach cmacs-lrgeditor-attached-p
                cmacs-lrgeditor--open cmacs-lrgeditor--new-project
                cmacs-lrgeditor--start-server cmacs-lrgeditor-socket
                cmacs-lrgeditor--key cmacs-lrgeditor--text
                cmacs-lrgeditor--release-all cmacs-lrgeditor--idle-seconds
                cmacs-lrgeditor-playing-p cmacs-lrgeditor-quit-requested-p
                cmacs-lrgeditor-status cmacs-lrgeditor-activate-action
                cmacs-lrgeditor-actions cmacs-lrgeditor-unsaved
                cmacs-lrgeditor--open-replaces-p
                cmacs-lrgeditor--needs-frame-p cmacs-lrgeditor--idle
                cmacs-lrgeditor--dispatch cmacs-lrgeditor--asset-cache))
    (should (fboundp fn))))

(ert-deftest cmacs-lrgeditor-tests-host-project-and-play ()
  "Host the shell, make a project, run actions, play and stop."
  (cmacs-lrgeditor-tests--gl-skip-or)
  (let* ((dir (make-temp-file "cmacs-lrgeditor-" t))
         (settings (expand-file-name "editor.yaml" dir))
         (cmacs-lrgeditor-settings-file settings)
         (cmacs-lrgeditor-start-server nil)
         (cmacs-lrgeditor-connect-libregnum-el nil)
         (buf nil))
    (unwind-protect
        (progn
          (setq buf (cmacs-lrgeditor))
          (should (cmacs-lrgeditor-attached-p buf))
          (should (member "file.save" (cmacs-lrgeditor-actions buf)))
          ;; The ids a tool may run are real ones.
          (require 'cmacs-libregnum-tools)
          (should-not (cl-set-difference cmacs-libregnum-tools-actions
                                         (cmacs-lrgeditor-actions buf)
                                         :test #'equal))
          (cmacs-lrgeditor--new-project buf (expand-file-name "game" dir)
                                        "game")
          (should (file-exists-p (expand-file-name "game/project.ryaml" dir)))
          ;; The shell's document is the one the older node DEFUNs edit.
          (should (cmacs-libregnum-editor-active-p buf))
          (let ((id (cmacs-libregnum-editor-add-primitive
                     buf cmacs-libregnum-primitive-cube "Box")))
            (should (integerp id)))
          ;; Keys and text reach it without error; a frame renders.
          (cmacs-lrgeditor--key buf 87 0 0)
          (cmacs-lrgeditor--key buf 87 2 0)
          (cmacs-lrgeditor--text buf "x")
          (redisplay t)
          ;; The editor's canvas really reaches the view: menus, docks and
          ;; panels leave ink across the frame, not one flat clear colour.
          (let ((bbox (cmacs-libregnum-ink-bbox buf)))
            (should bbox)
            (should (> (- (nth 2 bbox) (nth 0 bbox)) 100))
            (should (> (- (nth 3 bbox) (nth 1 bbox)) 100)))
          (should (cmacs-lrgeditor-activate-action buf "play.start"))
          (should (cmacs-lrgeditor-playing-p buf))
          (should (cmacs-lrgeditor-activate-action buf "play.stop"))
          (should-not (cmacs-lrgeditor-playing-p buf)))
      (when (buffer-live-p buf)
        (let ((cmacs-lrgeditor-confirm-unsaved nil)) (kill-buffer buf)))
      (delete-directory dir t))))

(ert-deftest cmacs-lrgeditor-tests-server-socket ()
  "The shell serves libregnum's editor protocol on a socket."
  (cmacs-lrgeditor-tests--gl-skip-or)
  (let* ((dir (make-temp-file "cmacs-lrgeditor-" t))
         (cmacs-lrgeditor-settings-file (expand-file-name "editor.yaml" dir))
         (cmacs-lrgeditor-start-server t)
         (cmacs-lrgeditor-socket (expand-file-name "ed.sock" dir))
         (cmacs-lrgeditor-connect-libregnum-el nil)
         (buf nil))
    ;; A shell left by another test was started without a server.
    (when (get-buffer "*lrgeditor*")
        (let ((cmacs-lrgeditor-confirm-unsaved nil))
          (kill-buffer "*lrgeditor*")))
    (unwind-protect
        (progn
          (setq buf (cmacs-lrgeditor))
          (should (equal (cmacs-lrgeditor-socket buf)
                         cmacs-lrgeditor-socket))
          (should (file-exists-p cmacs-lrgeditor-socket))
          ;; A JSON-lines round trip over the socket, answered while this
          ;; Emacs waits in accept-process-output -- the path libregnum.el's
          ;; synchronous requests take.
          (let* ((reply nil)
                 (proc (make-network-process
                        :name "lrgeditor-test" :family 'local
                        :service cmacs-lrgeditor-socket :noquery t
                        :filter (lambda (_p s) (setq reply (concat reply s))))))
            (unwind-protect
                (progn
                  (process-send-string
                   proc "{\"id\":1,\"method\":\"editor.info\"}\n")
                  (with-timeout (5 nil)
                    (while (not (and reply (string-match-p "\n" reply)))
                      (accept-process-output proc 0.05)))
                  (should reply)
                  (should (string-match-p "\"id\" *: *1" reply)))
              (delete-process proc))))
      (when (buffer-live-p buf)
        (let ((cmacs-lrgeditor-confirm-unsaved nil)) (kill-buffer buf)))
      (delete-directory dir t))))

;;;; Unsaved work (batch: the C half stubbed).

(defmacro cmacs-lrgeditor-tests--with-unsaved (names answers &rest body)
  "Run BODY in an editor buffer whose unsaved work is NAMES.
ANSWERS is a variable: what `yes-or-no-p' gives; each question is pushed
on `asked'.  Somebody is there to answer unless BODY says otherwise."
  (declare (indent 2) (debug t))
  `(let ((asked nil))
     (with-temp-buffer
       (setq major-mode 'cmacs-lrgeditor-mode)
       (cl-letf (((symbol-function 'cmacs-lrgeditor-attached-p)
                  (lambda (&rest _) t))
                 ((symbol-function 'cmacs-lrgeditor-quit-requested-p)
                  (lambda (&rest _) nil))
                 ((symbol-function 'cmacs-lrgeditor-unsaved)
                  (lambda (&rest _) ,names))
                 ((symbol-function 'yes-or-no-p)
                  (lambda (q) (push q asked) ,answers)))
         (let ((noninteractive nil) (inhibit-interaction nil)
               (cmacs-lrgeditor-confirm-unsaved t))
           ,@body)))))

(ert-deftest cmacs-lrgeditor-tests-kill-asks-once-by-name ()
  "Killing the buffer and leaving Emacs each ask once, with the names."
  (cmacs-lrgeditor-tests--with-unsaved '("levels/one.rlevel" "a.rpixel") nil
    (should-not (cmacs-lrgeditor--confirm-kill))
    (should (= (length asked) 1))
    (should (string-match-p "levels/one\\.rlevel, a\\.rpixel" (car asked)))
    (setq asked nil)
    (should-not (cmacs-lrgeditor--confirm-exit))
    (should (= (length asked) 1))
    (should (string-match-p "levels/one\\.rlevel" (car asked)))))

(ert-deftest cmacs-lrgeditor-tests-kill-does-not-ask-needlessly ()
  "Nothing unsaved, the option off, or a quit the shell confirmed: no question."
  (cmacs-lrgeditor-tests--with-unsaved nil nil
    (should (cmacs-lrgeditor--confirm-kill))
    (should (cmacs-lrgeditor--confirm-exit))
    (should-not asked))
  (cmacs-lrgeditor-tests--with-unsaved '("x") nil
    (let ((cmacs-lrgeditor-confirm-unsaved nil))
      (should (cmacs-lrgeditor--confirm-kill)))
    (cl-letf (((symbol-function 'cmacs-lrgeditor-quit-requested-p)
               (lambda (&rest _) t)))
      (should (cmacs-lrgeditor--confirm-kill))
      (should (cmacs-lrgeditor--confirm-exit)))
    (should-not asked)))

(ert-deftest cmacs-lrgeditor-tests-never-prompts-an-rpc ()
  "In batch, an RPC or a tool call unsaved work is an error, not a prompt."
  (cmacs-lrgeditor-tests--with-unsaved '("one.rlevel") t
    (let ((inhibit-interaction t))
      (should (string-match-p
               "one\\.rlevel"
               (cadr (should-error (cmacs-lrgeditor--confirm-kill)))))
      (should-error (cmacs-lrgeditor--confirm-exit)))
    (let ((noninteractive t))
      (should-error (cmacs-lrgeditor--confirm-kill)))
    (cl-progv '(cmacs-brigade-current-call) '(t)
      (should-error (cmacs-lrgeditor--confirm-kill)))
    (should-not asked)))

(ert-deftest cmacs-lrgeditor-tests-open-asks-only-when-it-replaces ()
  "Opening from Lisp asks when the level goes, and not otherwise."
  (let ((opened nil) (replaces t))
    (cmacs-lrgeditor-tests--with-unsaved '("one.rlevel") nil
      (cl-letf (((symbol-function 'cmacs-lrgeditor--open-replaces-p)
                 (lambda (&rest _) replaces))
                ((symbol-function 'cmacs-lrgeditor--open)
                 (lambda (_b p) (push p opened))))
        (cmacs-lrgeditor--open-asking (current-buffer) "/p/two.rlevel")
        (should-not opened)
        (should (= (length asked) 1))
        (setq replaces nil)
        (cmacs-lrgeditor--open-asking (current-buffer) "/p/a.rsong")
        (should (equal opened '("/p/a.rsong")))
        (should (= (length asked) 1))))))

;;;; The clock (batch).

(ert-deftest cmacs-lrgeditor-tests-tick-keeps-what-needs-frames ()
  "An idle editor stops, unless something in it needs frames."
  (let ((needs t) (animated 'unset) (idled 0))
    (cmacs-lrgeditor-tests--with-unsaved nil nil
      (cl-letf (((symbol-function 'cmacs-lrgeditor--idle-seconds)
                 (lambda (&rest _) 60.0))
                ((symbol-function 'cmacs-lrgeditor--needs-frame-p)
                 (lambda (&rest _) needs))
                ((symbol-function 'cmacs-lrgeditor--idle)
                 (lambda (&rest _) (cl-incf idled)))
                ((symbol-function 'cmacs-libregnum-set-animated)
                 (lambda (_b on &rest _) (setq animated on))))
        (cmacs-lrgeditor--tick (current-buffer))
        (should (eq animated t))
        (should (= idled 0))
        (setq needs nil)
        (cmacs-lrgeditor--tick (current-buffer))
        (should (eq animated nil))
        ;; Autosave still has a clock.
        (should (= idled 1))))))

(ert-deftest cmacs-lrgeditor-tests-asset-cache-options ()
  "The cache options reach libregnum in its units."
  (let ((got nil))
    (cl-letf (((symbol-function 'cmacs-lrgeditor--asset-cache)
               (lambda (&rest args) (setq got args) (list "/c" 0 t))))
      (let ((cmacs-lrgeditor-asset-cache-directory "/c")
            (cmacs-lrgeditor-asset-cache-size 3)
            (cmacs-lrgeditor-asset-cache nil))
        (cmacs-lrgeditor--set-up-asset-cache)
        (should (equal got (list "/c" (* 3 1024 1024) t))))
      (let ((cmacs-lrgeditor-asset-cache-directory nil)
            (cmacs-lrgeditor-asset-cache-size nil)
            (cmacs-lrgeditor-asset-cache t))
        (cmacs-lrgeditor--set-up-asset-cache)
        (should (equal got '(nil nil nil)))))))

;;;; The spend gate.

(ert-deftest cmacs-lrgeditor-tests-generate-refusal-in-source ()
  "The shell replaces both generate.* methods.
Read from the source, so it holds in a run without a display too; the
GL test below asks the real shell."
  (let ((f (expand-file-name "cmacs/libregnum/cmacs-libregnum-lrgeditor.c"
                             (or (bound-and-true-p source-directory) ""))))
    (skip-unless (file-readable-p f))
    (with-temp-buffer
      (insert-file-contents f)
      (dolist (re '("register_method (server, \"generate\\.start\",[ \n]*host_refuse_generate"
                    "register_method (server, \"generate\\.status\",[ \n]*host_generate_status"
                    "lrg_editor_app_set_hosted (self->app, TRUE)"
                    "lrg_editor_job_abandon_all (self->editor)"))
        (goto-char (point-min))
        (should (re-search-forward re nil t))))))

(ert-deftest cmacs-lrgeditor-tests-only-the-server-generates ()
  "No part of libregnum's editor starts a generator but generate.start.
A panel that called one itself would go around the refusal."
  (let ((dir (expand-file-name "deps/libregnum/src/editor"
                               (or (bound-and-true-p source-directory) ""))))
    (skip-unless (file-directory-p dir))
    (dolist (f (directory-files-recursively dir "\\.c\\'"))
      (with-temp-buffer
        (insert-file-contents f)
        (when (re-search-forward
               "asset_generator_\\(?:generate\\|new\\)\\|make_generator (" nil t)
          (should (equal (file-name-nondirectory f)
                         "lrg-editor-server-studio.c")))))))

(ert-deftest cmacs-lrgeditor-tests-real-unsaved-and-refusals ()
  "The real shell: what is unsaved, the refusals, a job, a quick close."
  (cmacs-lrgeditor-tests--gl-skip-or)
  (let* ((dir (make-temp-file "cmacs-lrgeditor-" t))
         (settings (expand-file-name "editor.yaml" dir))
         (cmacs-lrgeditor-settings-file settings)
         (cmacs-lrgeditor-start-server nil)
         (cmacs-lrgeditor-connect-libregnum-el nil)
         (buf nil))
    (when (get-buffer "*lrgeditor*")
        (let ((cmacs-lrgeditor-confirm-unsaved nil))
          (kill-buffer "*lrgeditor*")))
    ;; Even the free mock generator is refused: one answer for all.
    (with-temp-file settings (insert "asset-generator: mock\n"))
    (unwind-protect
        (progn
          (setq buf (cmacs-lrgeditor))
          (cmacs-lrgeditor--new-project buf (expand-file-name "game" dir) "g")
          (should-not (cmacs-lrgeditor-unsaved buf))
          (let ((r (cmacs-lrgeditor--dispatch
                    buf "{\"id\":1,\"method\":\"generate.start\",\"params\":{\"output\":\"assets\"}}")))
            (should (string-match-p "\"error\"" r))
            (should (string-match-p "cmacs-ai-media" r)))
          (should (string-match-p
                   "\"enabled\" *: *false"
                   (cmacs-lrgeditor--dispatch
                    buf "{\"id\":1,\"method\":\"generate.status\"}")))
          (should (string-match-p
                   "\"jobs\" *: *\\[\\]"
                   (cmacs-lrgeditor--dispatch
                    buf "{\"id\":1,\"method\":\"job.list\"}")))
          (cmacs-lrgeditor--dispatch
           buf "{\"id\":1,\"method\":\"node.create\",\"params\":{\"name\":\"K\"}}")
          (should (cmacs-lrgeditor-unsaved buf))
          ;; The shell asks before Quit; it did nothing of the kind while
          ;; it took itself for headless.
          (cmacs-lrgeditor-activate-action buf "file.quit")
          (should-not (cmacs-lrgeditor-quit-requested-p buf))
          (should (string-match-p
                   "\"dialog\" *: *\"confirm\""
                   (cmacs-lrgeditor--dispatch
                    buf "{\"id\":1,\"method\":\"ui.state\"}")))
          ;; Closing does not wait for the threads.
          (let ((cmacs-lrgeditor-confirm-unsaved nil)
                (start (float-time)))
            (kill-buffer buf)
            (should-not (buffer-live-p buf))
            (should (< (- (float-time) start) 3.0))))
      (when (buffer-live-p buf)
        (let ((cmacs-lrgeditor-confirm-unsaved nil)) (kill-buffer buf)))
      (delete-directory dir t))))

(provide 'cmacs-lrgeditor-tests)

;;; cmacs-lrgeditor-tests.el ends here
