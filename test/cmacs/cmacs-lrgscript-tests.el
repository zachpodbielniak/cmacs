;;; cmacs-lrgscript-tests.el --- Tests for elisp libregnum scripting -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for the `cmacs-lrgscript' Emacs Lisp scripting backend for
;; libregnum.  These exercise the C backend end to end -- the LrgScripting
;; vtable, the GValue<->Lisp marshalling, hook-name translation, globals, and
;; per-frame error isolation -- entirely headlessly: the scripting bridge and
;; the libregnum scripting manager need no GL context.  Interactive node /
;; game scripting (which needs a display) is verified separately.
;;
;; Every test skips cleanly when the subsystem is not compiled in.

;;; Code:

(require 'ert)

(defmacro cmacs-lrgscript-tests--skip-unless-built ()
  "Skip unless the elisp scripting backend is compiled in and registered."
  '(skip-unless (and (bound-and-true-p IS-CMACS-LRGSCRIPT)
                     (fboundp 'cmacs-lrgscript-available-p)
                     (cmacs-lrgscript-available-p))))

(ert-deftest cmacs-lrgscript-test-feature-flag ()
  "The IS-CMACS-LRGSCRIPT flag and compiled-features agree."
  (skip-unless (fboundp 'cmacs-compiled-features))
  (should (eq (and (bound-and-true-p IS-CMACS-LRGSCRIPT) t)
              (and (memq 'lrgscript (cmacs-compiled-features)) t))))

(ert-deftest cmacs-lrgscript-test-backend-registered ()
  "The elisp backend is registered with libregnum's scripting manager."
  (cmacs-lrgscript-tests--skip-unless-built)
  (should (cmacs-lrgscript-available-p))
  ;; libregnum now reports elisp as language 5 alongside the compiled-in set.
  (when (fboundp 'cmacs-libregnum-scripting-languages)
    (should (equal (assoc "Emacs Lisp" (cmacs-libregnum-scripting-languages))
                   '("Emacs Lisp" . 5)))))

(ert-deftest cmacs-lrgscript-test-load-and-call ()
  "Loading a multi-form script and calling it round-trips scalar types."
  (cmacs-lrgscript-tests--skip-unless-built)
  (cmacs-lrgscript-eval
   "(defun cmacs-lrgscript-tests--id-int (n) n)
    (defun cmacs-lrgscript-tests--id-str (s) s)
    (defun cmacs-lrgscript-tests--id-flt (x) x)
    (defun cmacs-lrgscript-tests--yes () t)
    (defun cmacs-lrgscript-tests--no () nil)")
  (should (= 42 (cmacs-lrgscript-call "cmacs-lrgscript-tests--id-int" 42)))
  (should (equal "hello" (cmacs-lrgscript-call "cmacs-lrgscript-tests--id-str" "hello")))
  (should (= 2.5 (cmacs-lrgscript-call "cmacs-lrgscript-tests--id-flt" 2.5)))
  (should (eq t (cmacs-lrgscript-call "cmacs-lrgscript-tests--yes")))
  (should (eq nil (cmacs-lrgscript-call "cmacs-lrgscript-tests--no"))))

(ert-deftest cmacs-lrgscript-test-globals ()
  "get/set of a global variable cross the GValue boundary."
  (cmacs-lrgscript-tests--skip-unless-built)
  (cmacs-lrgscript-eval "(defvar cmacs-lrgscript-tests--v 0)")
  (cmacs-lrgscript-set "cmacs-lrgscript-tests--v" 7)
  (should (= 7 (cmacs-lrgscript-get "cmacs-lrgscript-tests--v")))
  (cmacs-lrgscript-set "cmacs-lrgscript-tests--v" "text")
  (should (equal "text" (cmacs-lrgscript-get "cmacs-lrgscript-tests--v"))))

(ert-deftest cmacs-lrgscript-test-hook-name-translation ()
  "A hyphenated hook is reachable by libregnum's underscore hook name.
LrgScriptComponent calls `lrg_script_update'; the backend also accepts the
idiomatic `lrg-script-update' an .el script defines."
  (cmacs-lrgscript-tests--skip-unless-built)
  (cmacs-lrgscript-eval
   "(defvar cmacs-lrgscript-tests--ticks 0)
    (defun lrg-script-update (_dt)
      (setq cmacs-lrgscript-tests--ticks (1+ cmacs-lrgscript-tests--ticks)))")
  (cmacs-lrgscript-call "lrg_script_update" 0.016)
  (cmacs-lrgscript-call "lrg_script_update" 0.016)
  (should (= 2 (cmacs-lrgscript-get "cmacs-lrgscript-tests--ticks")))
  (fmakunbound 'lrg-script-update))

(ert-deftest cmacs-lrgscript-test-error-isolation ()
  "A signalling script surfaces `cmacs-lrgscript-error', it does not abort."
  (cmacs-lrgscript-tests--skip-unless-built)
  (cmacs-lrgscript-eval "(defun cmacs-lrgscript-tests--boom () (error \"kaboom\"))")
  (should-error (cmacs-lrgscript-call "cmacs-lrgscript-tests--boom")
                :type 'cmacs-lrgscript-error)
  ;; calling an unbound function is also a clean signal, not a crash
  (should-error (cmacs-lrgscript-call "cmacs-lrgscript-tests--nope-nope")
                :type 'cmacs-lrgscript-error))

(ert-deftest cmacs-lrgscript-test-unavailable-when-absent ()
  "When the subsystem is absent, the elisp wrapper returns nil, not an error."
  (skip-unless (not (bound-and-true-p IS-CMACS-LRGSCRIPT)))
  (when (fboundp 'cmacs-lrgscript-available-p*)
    (should-not (cmacs-lrgscript-available-p*))))

;;; ------------------------------------------------------------------
;;; Game-authoring layer (headless where the engine is not required)
;;; ------------------------------------------------------------------

(ert-deftest cmacs-lrgscript-test-game-defuns-present ()
  "The game-loop commands are defined when the subsystem is built."
  (cmacs-lrgscript-tests--skip-unless-built)
  (should (fboundp 'cmacs-lrgscript-run-game))
  (should (fboundp 'cmacs-lrgscript-stop-game)))

(ert-deftest cmacs-lrgscript-test-breakout-logic ()
  "A complete game's simulation runs as pure elisp, driven by fixed-update.
This proves a whole game is authored in elisp without needing a GL display: we
tick the pure step function and assert the world evolves, bricks break, and the
game can be won -- exactly what the :fixed-update hook drives on-screen."
  (skip-unless (require 'cmacs-lrgscript-examples nil t))
  (let* ((s (cmacs-lrgscript-breakout--new-state))
         (x0 (plist-get s :ball-x))
         (y0 (plist-get s :ball-y)))
    ;; one tick moves the ball
    (setq s (cmacs-lrgscript-breakout--step s (/ 1.0 60)))
    (should-not (and (= (plist-get s :ball-x) x0) (= (plist-get s :ball-y) y0)))
    ;; the ball bounces off the ceiling (never escapes the top)
    (dotimes (_ 600) (setq s (cmacs-lrgscript-breakout--step s (/ 1.0 60))))
    (should (>= (plist-get s :ball-y) 0))
    ;; a full clear is a win: nuke the wall, place ball under a brick going up
    (let ((s2 (cmacs-lrgscript-breakout--new-state)))
      (fillarray (plist-get s2 :bricks) nil)
      (aset (plist-get s2 :bricks) 0 t)
      (pcase-let ((`(,rx ,ry ,rw ,_rh) (cmacs-lrgscript-breakout--brick-rect 0)))
        (setq s2 (plist-put s2 :ball-x (+ rx (/ rw 2.0))))
        (setq s2 (plist-put s2 :ball-y (+ ry 30)))
        (setq s2 (plist-put s2 :ball-vx 0.0))
        (setq s2 (plist-put s2 :ball-vy -400.0)))
      (let ((won nil))
        (dotimes (_ 120)
          (setq s2 (cmacs-lrgscript-breakout--step s2 (/ 1.0 60)))
          (when (eq (plist-get s2 :status) 'won) (setq won t)))
        (should won)))))

(ert-deftest cmacs-lrgscript-test-breakout-collision ()
  "The circle/rect overlap test the ball physics relies on is correct."
  (skip-unless (require 'cmacs-lrgscript-examples nil t))
  (should (cmacs-lrgscript-breakout--hit-rect-p 10 10 5 8 8 20 20))
  (should-not (cmacs-lrgscript-breakout--hit-rect-p 100 100 5 8 8 20 20)))

;;; Errors the guard has to hold

(ert-deftest cmacs-lrgscript-test-read-errors-stay-in-the-guard ()
  "A script that does not read is a script error like any other.
Only evaluation was guarded: a read error unwound through libregnum."
  (cmacs-lrgscript-tests--skip-unless-built)
  (dolist (text '("(defun cmacs-lrgscript-tests--open ("
                  "(quote . )"
                  "#<buffer x>"
                  "(setq cmacs-lrgscript-tests--ok 1) \"open"))
    (should-error (cmacs-lrgscript-eval text) :type 'cmacs-lrgscript-error))
  (should-error (cmacs-lrgscript-set "most-positive-fixnum" 1)
                :type 'cmacs-lrgscript-error)
  ;; Still in working order.
  (cmacs-lrgscript-eval "(defvar cmacs-lrgscript-tests--ok 3)")
  (should (= 3 (cmacs-lrgscript-get "cmacs-lrgscript-tests--ok"))))

(ert-deftest cmacs-lrgscript-test-throws-stay-in-the-guard ()
  "A `throw' out of a script is a script error, not a jump over GLib.
libregnum calls node scripts from the lrgeditor's frame, inside a GLib
dispatch, which never works again once it is jumped over."
  (cmacs-lrgscript-tests--skip-unless-built)
  (should (eq 'contained
              (catch 'cmacs-lrgscript-tests--tag
                (should-error
                 (cmacs-lrgscript-eval
                  "(throw 'cmacs-lrgscript-tests--tag 'escaped)")
                 :type 'cmacs-lrgscript-error)
                'contained)))
  ;; A script's own catch is its own business.
  (cmacs-lrgscript-eval
   "(defun cmacs-lrgscript-tests--catch () (catch 'a (throw 'a 7)))")
  (should (= 7 (cmacs-lrgscript-call "cmacs-lrgscript-tests--catch"))))

(ert-deftest cmacs-lrgscript-test-game-ends-itself-in-a-hook ()
  "A game may stop, replace or unload itself from any of its hooks.
Each freed the context that was rendering it.  In a child: it crashed.
MALLOC_PERTURB_ overwrites freed memory, so a use of it cannot pass."
  (cmacs-lrgscript-tests--skip-unless-built)
  (skip-unless (and (fboundp 'cmacs-lrgscript-run-game)
                    (or (getenv "WAYLAND_DISPLAY") (getenv "DISPLAY"))))
  (let ((process-environment (cons "MALLOC_PERTURB_=165"
                                   process-environment))
        (form
         '(let ((buf nil) (ticks 0))
            (require 'cmacs)
            (dolist (hooks
                     (list
                      ;; First, that a game ticks here at all.
                      (list :update (lambda (_) (setq ticks (1+ ticks))))
                      (list :update (lambda (_) (cmacs-lrgscript-stop-game buf)))
                      (list :draw (lambda () (cmacs-lrgscript-stop-game buf)))
                      (list :startup (lambda () (cmacs-lrgscript-stop-game buf)))
                      (list :update (lambda (_) (cmacs-libregnum-detach buf)))
                      (list :update (lambda (_) (cmacs-libregnum-unload-game buf)))
                      (list :update
                            (lambda (_)
                              (cmacs-lrgscript-run-game
                               buf (list :update #'ignore) "two" 320 240)))
                      (list :update (lambda (_)
                                      (cmacs-libregnum-resize buf 400 300)))
                      (list :update (lambda (_) (cmacs-lrgscript-stop-game buf))
                            :shutdown
                            (lambda () (cmacs-lrgscript-stop-game buf)))))
              (setq buf (generate-new-buffer "game"))
              (condition-case err
                  (cmacs-lrgscript-run-game buf hooks "one" 320 240)
                (error (princ (format "ERR %S\n" err))))
              (dotimes (_ 10)
                (cmacs-glib-iteration)
                (sleep-for 0.02))
              (ignore-errors (cmacs-libregnum-detach buf))
              (kill-buffer buf)
              (garbage-collect)
              (when (= ticks 0)
                (princ "NO-GL\n")
                (kill-emacs 0)))
            (princ "SURVIVED\n"))))
    (with-temp-buffer
      (let ((status (call-process
                     (expand-file-name invocation-name invocation-directory)
                     nil t nil "--batch" "-Q" "--eval"
                     (prin1-to-string form))))
        (when (string-match-p "^NO-GL$" (buffer-string))
          (ert-skip "no GL context reachable"))
        (should (equal status 0))
        (should (string-match-p "^SURVIVED$" (buffer-string)))))))

;;; Drawing and input, in a real frame

(defun cmacs-lrgscript-tests--in-child (form)
  "Evaluate FORM in a child cmacs that can draw; return what it printed.
FORM is wrapped so that an error is printed too.  Skips without a display."
  (unless (or (getenv "WAYLAND_DISPLAY") (getenv "DISPLAY"))
    (ert-skip "no display"))
  (let ((process-environment (cons "MALLOC_PERTURB_=165" process-environment))
        (lisp (file-name-directory (locate-library "cmacs-lrgscript"))))
    (with-temp-buffer
      (let ((status
             (call-process
              (expand-file-name invocation-name invocation-directory) nil t nil
              "--batch" "-Q" "-L" lisp "--eval"
              (prin1-to-string
               `(progn
                  (require 'cmacs)
                  (require 'cmacs-lrgscript-examples)
                  ;; Whole frames, until SECONDS are over or DONE says so.
                  (defun frames (seconds &optional done)
                    (let ((end (+ (float-time) seconds)))
                      (while (and (< (float-time) end)
                                  (not (and done (funcall done))))
                        ;; No window shows it here, so its timer rests.
                        (dolist (b (buffer-list))
                          (when (cmacs-libregnum-attached-p b)
                            (cmacs-libregnum-redraw b)))
                        (cmacs-glib-iteration)
                        (accept-process-output nil 0.01))))
                  (condition-case err ,form
                    (error (princ (format "\nERR %S\n" err)))))))))
        (cons status (buffer-string))))))

(ert-deftest cmacs-lrgscript-test-draws-and-reads-input ()
  "The draw helpers paint and the input helpers see what Emacs forwards.
None of the names they used existed, so nothing ever did either.  A key is
pressed in exactly one frame: the view advanced the input source twice per
frame, and the edge was gone before a game could ask."
  (cmacs-lrgscript-tests--skip-unless-built)
  (skip-unless (fboundp 'gi-call))
  (let ((out
         (cmacs-lrgscript-tests--in-child
          '(let ((pressed 0) (down 0) (at nil) (shot (make-temp-file "game" nil ".png"))
                 id buf)
             (setq id
                   (cmacs-lrgscript-play
                    :title "t" :width 320 :height 240
                    :update (lambda (_)
                              (when (cmacs-lrgscript-key-pressed-p 'left)
                                (setq pressed (1+ pressed)))
                              (when (cmacs-lrgscript-key-down-p 'left)
                                (setq down (1+ down)))
                              (setq at (cmacs-lrgscript-mouse-position)))
                    :draw (lambda ()
                            (cmacs-lrgscript-clear '(10 20 30))
                            (cmacs-lrgscript-draw-rect 100 100 50 50 '(200 40 60))
                            (cmacs-lrgscript-draw-circle 250 50 20 '(0 255 0))
                            (cmacs-lrgscript-draw-line 0 200 320 200 '(255 255 255))
                            (cmacs-lrgscript-draw-text "x" 10 10 20 '(1 2 3))
                            (error "after drawing")))
                   buf (get-buffer "*t*"))
             (cmacs-libregnum-resize buf 640 480)
             (frames 0.3)
             (cmacs-libregnum-game-key buf 263 t)
             (frames 0.3)
             (cmacs-libregnum-game-key buf 263 nil)
             (frames 0.2)
             (princ (format "\nPRESSED %d HELD %s MOUSE %S\n" pressed (> down 2) (consp at)))
             (cmacs-libregnum-snapshot buf shot)
             (let ((image (gi-call "Graylib" "Image.new_from_file" shot)))
               (dolist (p '((2 2) (250 250) (500 100)))
                 (let ((c (gi-method image "get_pixel" (car p) (cadr p))))
                   (princ (format "PIXEL %S\n"
                                  (list (gi-method c "get_r") (gi-method c "get_g")
                                        (gi-method c "get_b")))))))
             (delete-file shot)
             (princ (format "VIEW %S\n" (cmacs-lrgscript-game-view id)))
             (kill-buffer buf)
             (frames 0.1)
             (princ (format "GONE %S\n" (cmacs-lrgscript-game-view id)))))))
    (when (string-search "GL context" (cdr out))
      (ert-skip "no GL context reachable"))
    (ert-info ((cdr out) :prefix "child: ")
      (should (equal (car out) 0))
      (should (string-search "PRESSED 1 HELD t MOUSE t" (cdr out)))
      (should (string-search
               "PIXEL (10 20 30)\nPIXEL (200 40 60)\nPIXEL (0 255 0)"
               (cdr out)))
      (should (string-search "VIEW (640 480 2.0 0.0 0.0)" (cdr out)))
      (should (string-search "GONE nil" (cdr out)))
      ;; Reported, and once: it was the same error every frame.
      (should (= 1 (cl-count-if (lambda (l) (string-search "after drawing" l))
                                (split-string (cdr out) "\n")))))))

(ert-deftest cmacs-lrgscript-test-plays-a-level ()
  "A level is prepared in a child, loaded and handed to the hooks.
Its scripts are taken out unless the caller says otherwise.  (Left in,
they do nothing yet: libregnum 0.35 starts scripts in 2D worlds only.)"
  (cmacs-lrgscript-tests--skip-unless-built)
  (skip-unless (fboundp 'gi-call))
  (let* ((dir (make-temp-file "level" t))
         (level (expand-file-name "x.rlevel" dir))
         (script (expand-file-name "x.el" dir)))
    (unwind-protect
        (progn
          (with-temp-file script
            (insert "(defvar level-script-ran t)"))
          (with-temp-file level
            (insert "type: level\nname: x\ndefault_view: 3d\nnodes:\n"
                    "  - name: Box\n"
                    "    guid: 7a000000-0000-4000-8000-0000000000aa\n"
                    "    visual:\n      kind: primitive\n      primitive: cube\n"
                    "    scripts:\n      - language: elisp\n"
                    "        script: " script "\n"))
          (dolist (scripts '(nil t))
            (let ((out
                   (cmacs-lrgscript-tests--in-child
                    `(let ((ready nil) id)
                       (setq id (cmacs-lrgscript-play
                                 :title "l" :level ,level :scripts ,scripts
                                 :startup (lambda () (setq ready t))))
                       (princ (format "\nBEFORE %S\n" (cmacs-lrgscript-game-world id)))
                       (frames 60 (lambda () ready))
                       (frames 0.3)
                       (princ (format "READY %S SCRIPT %S\n" ready
                                      (boundp 'level-script-ran)))
                       (princ (format "BOX %S\n"
                                      (gi-method
                                       (gi-method (cmacs-lrgscript-game-world id)
                                                  "find_by_name" "Box")
                                       "get_name")))
                       (princ (format "QUALITY %S\n"
                                      (= (gi-method
                                          (gi-method
                                           (cmacs-lrgscript-game-renderer id)
                                           "get_quality")
                                          "get_level")
                                         (gi-enum "Libregnum" "RenderQualityLevel"
                                                  "low"))))
                       (kill-buffer "*l*")
                       (frames 0.1)
                       (princ "DONE\n")))))
              (ert-info ((cdr out) :prefix "child: ")
                (should (equal (car out) 0))
                (should (string-search "BEFORE nil" (cdr out)))
                (should (string-search "READY t" (cdr out)))
                (unless scripts
                  (should (string-search "SCRIPT nil" (cdr out))))
                (should (eq (null scripts)
                            (and (string-search "left out 1 script" (cdr out))
                                 t)))
                (should (string-search "BOX \"Box\"" (cdr out)))
                (should (string-search "QUALITY t" (cdr out)))
                (should (string-search "DONE" (cdr out)))))))
      (delete-directory dir t))))

(ert-deftest cmacs-lrgscript-test-hook-errors-are-shown-once ()
  "The same error every frame is one message, a new one another."
  (require 'cmacs-lrgscript)
  (let* ((messages nil) (n 0)
         (hook (cmacs-lrgscript--wrap-hook
                (lambda () (setq n (1+ n)) (error "e%d" (/ n 10))) "draw")))
    (cl-letf (((symbol-function 'message)
               (lambda (&rest args) (push (apply #'format args) messages))))
      (dotimes (_ 15) (should-not (funcall hook))))
    (should (= 2 (length messages)))))

(ert-deftest cmacs-lrgscript-test-baking-is-for-batch ()
  "What a level needs is never made by an Emacs somebody uses."
  (cmacs-lrgscript-tests--skip-unless-built)
  (let ((noninteractive nil))
    (should-error (cmacs-lrgscript--bake-level "/nonexistent.rlevel")))
  (should-error (cmacs-lrgscript--bake-level "/nonexistent.rlevel")
                :type 'cmacs-lrgscript-error))

(provide 'cmacs-lrgscript-tests)
;;; cmacs-lrgscript-tests.el ends here
