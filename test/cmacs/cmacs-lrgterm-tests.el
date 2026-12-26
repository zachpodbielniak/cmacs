;;; cmacs-lrgterm-tests.el --- ERT tests for output_lrg  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Tests for the independent libregnum/raylib display backend (output_lrg).
;;
;; Two tiers:
;;  - Presence tests run on any build with --with-cmacs-lrgterm (the `lrg'
;;    feature is provided at dump time), even under -batch / a non-lrg frame.
;;  - "Live" tests need an actual output_lrg frame and so `skip-unless' the
;;    selected frame's window-system is `lrg'.  Run them with:
;;        emacs --lrg -batch -l ert -l test/cmacs/cmacs-lrgterm-tests.el \
;;              -f ert-run-tests-batch-and-exit
;;    (or `make -C test check-cmacs TESTS=cmacs-lrgterm-tests' started under
;;    --lrg).  In the ordinary batch suite the live tests are skipped.
;;
;; Everything skips cleanly when the backend was not compiled in.

;;; Code:

(require 'ert)

(defun cmacs-lrgterm-tests--built-p ()
  "Non-nil when the output_lrg backend is compiled into this Emacs."
  (and (featurep 'lrg) (fboundp 'lrg-create-frame)))

(defun cmacs-lrgterm-tests--live-p ()
  "Non-nil when the selected frame is an output_lrg frame."
  (eq (framep-on-display) 'lrg))

;;;; Source guards ------------------------------------------------------

(defconst cmacs-lrgterm-tests--root
  (expand-file-name "../.." (file-name-directory
                             (or load-file-name buffer-file-name)))
  "Repository root, captured at load.")

(ert-deftest cmacs-lrgterm-glyph-keys-never-use-a-font-address ()
  "Glyph-atlas keys name a font by `lrg_font_atlas_id', not its address.
A closed font's address is reused by the next font opened, whose glyph
indices would then hit the old font's cached bitmaps and draw the wrong
letters."
  (let ((dir (expand-file-name "cmacs/lrgterm" cmacs-lrgterm-tests--root))
        (keys 0))
    (skip-unless (file-directory-p dir))
    (dolist (file (directory-files dir t "\\.c\\'"))
      (with-temp-buffer
        (insert-file-contents file)
        (while (re-search-forward "lrg_glyph_key_new *(\\([^,]*\\)," nil t)
          (setq keys (1+ keys))
          (should-not (string-match-p "uintptr_t\\|\\_<font\\_>"
                                      (match-string 1))))))
    (should (> keys 0))))

(ert-deftest cmacs-lrgterm-zink-reorder-off-before-the-context ()
  "lrg_window_create turns zink's upload reordering off before any surface.
zink reads ZINK_DEBUG when the GL context is made, inside the surface
constructor; set later, it does nothing.  With reordering on, raylib's
batch flushes hand glyph quads another batch's texture coordinates and
the text comes out scrambled."
  (let ((file (expand-file-name "cmacs/lrgterm/cmacs-lrgwindow.c"
                                cmacs-lrgterm-tests--root)))
    (skip-unless (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (should (re-search-forward "^lrg_window_create (" nil t))
      (let ((call (save-excursion
                    (re-search-forward "lrg_zink_disable_reorder ();" nil t)))
            (surface (save-excursion
                       (re-search-forward "lrg_[23]d_surface_new (" nil t))))
        (should call)
        (should surface)
        (should (< call surface))))))

(ert-deftest cmacs-lrgterm-modal-loops-drive-vr ()
  "Every modal loop in lrgterm drives the VR tick while it runs.
Nothing calls read_socket during a modal loop, and read_socket is where
headset frames render and the controllers and evdev keyboard are read.
`lrg-popup-menu' polled only the hidden window: in VR a context menu
froze the view and swallowed all input until its 96 s safety cap.  A
modal loop here is one that polls the window itself."
  (let ((file (expand-file-name "cmacs/lrgterm/cmacs-lrgterm.c"
                                cmacs-lrgterm-tests--root))
        (loops 0))
    (skip-unless (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      ;; Each top-level function body that polls the window in a loop.
      (goto-char (point-min))
      (while (re-search-forward "^\\(?:DEFUN (\\|[a-z_]+ (\\)" nil t)
        (let* ((start (match-beginning 0))
               (end (save-excursion
                      (if (re-search-forward "^}" nil t) (point) (point-max))))
               (body (buffer-substring-no-properties start end)))
          (when (and (string-match-p "while (!done)" body)
                     (string-match-p "grl_window_poll_events" body))
            (setq loops (1+ loops))
            (should (string-match-p "cmacs_lrgvr_tick (" body)))
          (goto-char end))))
    (should (> loops 0))))

;;;; Presence -----------------------------------------------------------

(ert-deftest cmacs-lrgterm-feature-provided ()
  "The `lrg' feature is provided by syms_of_cmacs_lrgterm."
  (skip-unless (cmacs-lrgterm-tests--built-p))
  (should (featurep 'lrg)))

(ert-deftest cmacs-lrgterm-defuns-present ()
  "The lrg C DEFUNs are defined."
  (skip-unless (cmacs-lrgterm-tests--built-p))
  (dolist (fn '(lrg-create-frame lrg-open-connection lrg-capture-screen
                lrg-display-pixel-size lrg-set-clipboard lrg-get-clipboard))
    (should (fboundp fn))))

(ert-deftest cmacs-lrgterm-win-support-loaded ()
  "lisp/term/lrg-win.el is loaded and registers a frame-creation method."
  (skip-unless (cmacs-lrgterm-tests--built-p))
  (should (or (featurep 'term/lrg-win) (featurep 'lrg-win)))
  ;; cl-generic method specialised on (window-system lrg) is installed.
  (should (boundp 'cmacs-lrg-render-mode)))

(ert-deftest cmacs-lrgterm-render-mode-default ()
  "The render mode defaults to 2d; only 2d/3d/3dvr are accepted tokens."
  (skip-unless (cmacs-lrgterm-tests--built-p))
  (should (member cmacs-lrg-render-mode '("2d" "3d" "3dvr")))
  (should (equal cmacs-lrg-render-mode "2d")))

;;;; Live (need an actual lrg frame) ------------------------------------

(ert-deftest cmacs-lrgterm-window-system ()
  "On an lrg frame `(window-system)' is `lrg'."
  (skip-unless (cmacs-lrgterm-tests--live-p))
  (should (eq (window-system) 'lrg)))

(ert-deftest cmacs-lrgterm-display-is-graphic-colour ()
  "An lrg frame is a graphical, truecolor display."
  (skip-unless (cmacs-lrgterm-tests--live-p))
  (should (display-graphic-p))
  (should (display-color-p))
  (should (>= (display-color-cells) 88))   ; gates the `(min-colors 88)' faces
  (should (eq (display-visual-class) 'true-color))
  (should (= (display-planes) 24)))

(ert-deftest cmacs-lrgterm-default-face-realises-colour ()
  "The default face resolves to a real monospace font, not the tty fallback."
  (skip-unless (cmacs-lrgterm-tests--live-p))
  ;; The classic regression was family=\"default\" / height=1 (tty poison).
  (should-not (equal (face-attribute 'default :family) "default"))
  (should (> (face-attribute 'default :height) 1))
  ;; font-lock faces gate on (class color)(min-colors 88); they must resolve.
  (should (color-defined-p (face-attribute 'font-lock-comment-face
                                           :foreground nil 'default))))

(ert-deftest cmacs-lrgterm-monitor-geometry ()
  "lrg-display-pixel-size returns a plausible monitor size."
  (skip-unless (cmacs-lrgterm-tests--live-p))
  (let ((sz (lrg-display-pixel-size)))
    (should (consp sz))
    (should (> (car sz) 0))
    (should (> (cdr sz) 0))
    (should (= (display-pixel-width) (car sz)))))

(ert-deftest cmacs-lrgterm-clipboard-roundtrip ()
  "Text put on the clipboard round-trips, including UTF-8."
  (skip-unless (cmacs-lrgterm-tests--live-p))
  (let ((s "lrg-clip-αβγ-✓-123"))
    (lrg-set-clipboard s)
    (should (equal (lrg-get-clipboard) s))
    ;; via the gui-selection machinery (kill/yank path):
    (gui-set-selection 'CLIPBOARD s)
    (should (equal (gui-get-selection 'CLIPBOARD 'STRING) s))))

(ert-deftest cmacs-lrgterm-capture-screen ()
  "lrg-capture-screen writes a non-trivial PNG of the frame."
  (skip-unless (cmacs-lrgterm-tests--live-p))
  (let ((png (make-temp-file "lrg-capture-" nil ".png")))
    (unwind-protect
        (progn
          (redisplay t)
          (lrg-capture-screen png)
          (should (file-exists-p png))
          ;; A real rendered frame is far larger than an empty/uniform image.
          (should (> (file-attribute-size (file-attributes png)) 1000)))
      (ignore-errors (delete-file png)))))

(ert-deftest cmacs-lrgterm-libregnum-renders-no-hang ()
  "A cmacs-libregnum 3D buffer opens and composites under --lrg, no hang.
Guards the regression where libregnum features (editor/gnuseye/CAD/STL)
hung under --lrg by opening a second raylib window.  Now they BORROW the
lrg window + GL context and blit their FBO into the buffer's window."
  (skip-unless (cmacs-lrgterm-tests--live-p))
  (skip-unless (and (fboundp 'cmacs-libregnum-gobject-graph)
                    (fboundp 'cmacs-libregnum-supported-p)
                    (ignore-errors (cmacs-libregnum-supported-p))))
  ;; The bug was an indefinite hang; assert it returns promptly.
  (with-timeout (10 (ert-fail "cmacs-libregnum-gobject-graph hung under --lrg"))
    (cmacs-libregnum-gobject-graph))
  (should (eq major-mode 'cmacs-libregnum-mode))
  (redisplay t)
  ;; The present composites the view's FBO into the window: the captured
  ;; frame is non-trivial (3D scene + text), not a blank backdrop.
  (let ((png (make-temp-file "lrg-libregnum-" nil ".png")))
    (unwind-protect
        (progn
          (sit-for 0.3)
          (redisplay t)
          (lrg-capture-screen png)
          (should (> (file-attribute-size (file-attributes png)) 4000)))
      (ignore-errors (delete-file png)))))

;;;; Window teardown (bottom-popup auto-close) --------------------------

(ert-deftest cmacs-lrgterm-bar-lines-are-numbers ()
  "lrg frames default menu/tab/tool-bar-lines to 0 (a number), never nil.
Regression: a nil `tab-bar-lines' made `window-deletable-p' signal
`(wrong-type-argument number-or-marker-p nil)' at its `(> tab-bar-lines 0)'
check, which aborted `window--delete' so `quit-window'/`quit-windows-on'
could not close a window -- so every bottom popup (which-key, transient,
*Completions*, *Help*) stayed open under --lrg."
  (skip-unless (cmacs-lrgterm-tests--live-p))
  (dolist (p '(menu-bar-lines tab-bar-lines tool-bar-lines))
    (should (integerp (frame-parameter nil p)))))

(ert-deftest cmacs-lrgterm-side-window-quits ()
  "A bottom side-window popup tears down via `quit-window' on an lrg frame.
This is the shared auto-close path for which-key (`quit-windows-on'),
transient, *Help* and *Completions*; the popup window must be deleted, not
merely have its buffer buried."
  (skip-unless (cmacs-lrgterm-tests--live-p))
  (let ((buf (get-buffer-create "*cmacs-lrgterm-popup-test*")))
    (unwind-protect
        (let ((win (display-buffer-in-side-window
                    buf '((side . bottom) (slot . 0)))))
          (should (window-live-p win))
          ;; window-deletable-p must not signal (the nil tab-bar-lines bug).
          (should (window-deletable-p win))
          (with-selected-window win (quit-window))
          (should-not (window-live-p win)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

;;;; Input layer (event-carried modifiers, timestamps) ------------------

(ert-deftest cmacs-lrgterm-input-mods-translation ()
  "GLFW event-modifier bits translate to the canonical Emacs bits.
Shift is derived via C-a vs C-S-a (shift stays a BIT on control chars;
on plain letters `event-convert-list' folds it into the case instead)."
  (skip-unless (cmacs-lrgterm-tests--built-p))
  (skip-unless (fboundp 'cmacs-lrgterm--mods-from-event-bits))
  (let* ((shift (- (event-convert-list '(shift control ?a))
                   (event-convert-list '(control ?a))))
         (ctrl  (- (event-convert-list '(control ?\s)) ?\s))
         (meta  (- (event-convert-list '(meta ?a)) ?a))
         (super (- (event-convert-list '(super ?a)) ?a)))
    ;; Single bits: 1 shift, 2 control, 4 alt(->meta), 8 super.
    (should (= (cmacs-lrgterm--mods-from-event-bits 1) shift))
    (should (= (cmacs-lrgterm--mods-from-event-bits 2) ctrl))
    (should (= (cmacs-lrgterm--mods-from-event-bits 4) meta))
    (should (= (cmacs-lrgterm--mods-from-event-bits 8) super))
    ;; Combinations compose by OR; unknown high bits are ignored.
    (should (= (cmacs-lrgterm--mods-from-event-bits 15)
               (logior shift ctrl meta super)))
    (should (= (cmacs-lrgterm--mods-from-event-bits (logior 8 2))
               (logior super ctrl)))
    (should (= (cmacs-lrgterm--mods-from-event-bits #x30) 0))
    (should (= (cmacs-lrgterm--mods-from-event-bits 0) 0))))

(ert-deftest cmacs-lrgterm-input-state-shape ()
  "The input diagnostics plist has the documented keys, all fixnums.
Headless (no lrg window): event mods/serial/focus-gen are 0, so the
modifier code is on its polled-state fallback."
  (skip-unless (cmacs-lrgterm-tests--built-p))
  (skip-unless (fboundp 'cmacs-lrgterm-input-state))
  (let ((st (cmacs-lrgterm-input-state)))
    (dolist (key '(:event-mods :serial :focus-gen :emacs-mods :timestamp-ms))
      (should (integerp (plist-get st key)))
      (should (>= (plist-get st key) 0)))
    (unless (cmacs-lrgterm-tests--live-p)
      (should (zerop (plist-get st :serial)))
      (should (zerop (plist-get st :event-mods))))))

(ert-deftest cmacs-lrgterm-input-timestamp-monotonic ()
  "Event timestamps come from a monotonic ms clock (never the constant 0
that broke double-click counting: every same-spot click looked to be
within double-click-time regardless of the real interval)."
  (skip-unless (cmacs-lrgterm-tests--built-p))
  (skip-unless (fboundp 'cmacs-lrgterm-input-state))
  (let ((t1 (plist-get (cmacs-lrgterm-input-state) :timestamp-ms)))
    (should (> t1 0))
    (sleep-for 0.02)
    (let ((t2 (plist-get (cmacs-lrgterm-input-state) :timestamp-ms)))
      (should (> t2 t1)))))

;; The in-world keyboard: either hand types, and a modifier held with
;; one trigger stays down for the other hand's keys.  The modifier hand's
;; trigger is otherwise a layer, so it could not press Meta at all.
(ert-deftest cmacs-lrgvr-keyboard-chords ()
  "Both hands type on the VR keyboard; a held modifier key chords."
  (let ((file (expand-file-name "cmacs/lrgterm/cmacs-lrgvr.c"
                                cmacs-lrgterm-tests--root)))
    (skip-unless (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (let ((src (buffer-string)))
        ;; The keyboard branch is not behind `!modhand'.
        (should (string-match-p
                 "if (hand->grab == GRAB_NONE && hand->kb_row >= 0" src))
        ;; vr_read_layer: a trigger on the keyboard is typing, not Shift.
        (should (string-match-p "!mh->kb_trigger" src))
        ;; A held modifier survives the key it modifies.
        (should (string-match-p "!kb_held (VK_META)" src))
        (should (string-match-p "kb_trigger_up (hand)" src))))))

(ert-deftest cmacs-lrgvr-unfocused-keys-are-dropped ()
  "What is typed while VR has not the focus never reaches Emacs.
The grab is off then and another program gets the keys: a password typed
there must not land in a buffer.  The modifier state is kept for when the
focus returns.  A source guard, needing a headset and /dev/input."
  (let ((kbd (expand-file-name "cmacs/lrgterm/cmacs-lrgvr-kbd.c"
                               cmacs-lrgterm-tests--root))
        (vr (expand-file-name "cmacs/lrgterm/cmacs-lrgvr.c"
                              cmacs-lrgterm-tests--root)))
    (skip-unless (and (file-readable-p kbd) (file-readable-p vr)))
    (with-temp-buffer
      (insert-file-contents vr)
      (should (search-forward "cmacs_lrgvr_kbd_read (f, hold_quit, focused)"
                              nil t)))
    (with-temp-buffer
      (insert-file-contents kbd)
      (goto-char (point-min))
      (should (re-search-forward "^cmacs_lrgvr_kbd_read (" nil t))
      (narrow-to-region (point) (save-excursion (re-search-forward "^}")))
      ;; What was queued before the focus came is not Emacs's either.
      (should (search-forward "emit = focused && kbd.was_focused;" nil t))
      (let ((n 0))
        (while (search-forward "emit_key (f" nil t)
          (setq n (1+ n))
          (should (string-search
                   "if (emit && (*sent & bit) != 0)"
                   (buffer-substring (- (line-beginning-position) 80)
                                     (point)))))
        (should (= n 1)))
      ;; Read and tracked whatever the focus.
      (goto-char (point-min))
      (should (re-search-forward
               "^ +if (ev\\[k\\].value == 1)\n +xkb_state_update_key" nil t))
      (should (re-search-forward
               "else if (ev\\[k\\].value == 0)\n +xkb_state_update_key"
               nil t)))))

(ert-deftest cmacs-lrgterm-function-keys-are-mapped ()
  "F1 to F12, Menu, Print, Pause and the keypad have their keysyms.
A key without one is dropped.  With Num Lock on a keypad digit is typed,
as text, so it must have none -- unless Control or Meta is held."
  (skip-unless (fboundp 'cmacs-lrgterm--keysym))
  (dotimes (i 12)                       ; GRL_KEY_F1 is 290
    (should (= (cmacs-lrgterm--keysym (+ 290 i)) (+ #xffbe i))))
  (should (= (cmacs-lrgterm--keysym 348) #xff67)) ; Menu
  (should (= (cmacs-lrgterm--keysym 283) #xff61)) ; Print
  (should (= (cmacs-lrgterm--keysym 284) #xff13)) ; Pause
  ;; GRL_KEY_KP_0 is 320.
  (should (= (cmacs-lrgterm--keysym 327 0 nil) #xff95)) ; KP_Home
  (should (= (cmacs-lrgterm--keysym 330 0 nil) #xff9f)) ; KP_Delete
  (should (= (cmacs-lrgterm--keysym 327 0 t) 0))
  (should (= (cmacs-lrgterm--keysym 334 0 nil) 0)) ; + is text either way
  (should (= (cmacs-lrgterm--keysym 327 (ash 1 26) t) #xffb7)) ; C-kp-7
  (should (= (cmacs-lrgterm--keysym 334 (ash 1 26) t) #xffab)) ; C-kp-add
  (should (= (cmacs-lrgterm--keysym 65) 0)))

(defun cmacs-lrgterm-tests--c-function (file name)
  "The text of the C function NAME in FILE of cmacs/lrgterm, or nil."
  (let ((path (expand-file-name (concat "cmacs/lrgterm/" file)
                                cmacs-lrgterm-tests--root)))
    (when (file-readable-p path)
      (with-temp-buffer
        (insert-file-contents path)
        (goto-char (point-min))
        (when (re-search-forward (concat "^" (regexp-quote name)
                                         " ([^;{]*{")
                                 nil t)
          (buffer-substring (match-beginning 0)
                            (progn (re-search-forward "^}") (point))))))))

(ert-deftest cmacs-lrgterm-window-takes-its-textures-along ()
  "Deleting the frame drops what lived in its window, and the focus.
The glyph atlas is the display's and outlived the GL context: the next
frame drew every letter as a block.  A source guard, needing a display."
  (let ((body (cmacs-lrgterm-tests--c-function "cmacs-lrgterm.c"
                                               "lrg_free_frame_resources")))
    (skip-unless body)
    (let ((gone (string-search "lrg_window_destroy (f);" body)))
      (should gone)
      ;; While the context is there to delete them in.
      (dolist (what '("g_clear_object (&dpyinfo->glyph_atlas);"
                      "free_frame_faces (f);"
                      "cmacs_gsurf_lrg_window_going ();"
                      "lrg_window_make_current ();"))
        (should (< (string-search what body) gone))))
    (should (string-search "pgtk.x_focus_frame = NULL;" body))
    (should (string-search "pgtk.highlight_frame = NULL;" body))))

(ert-deftest cmacs-lrgterm-stretch-under-the-cursor-has-its-colour ()
  "The box cursor on a TAB is filled with the cursor's colour."
  (let ((body (cmacs-lrgterm-tests--c-function "cmacs-lrgterm.c"
                                               "lrg_draw_glyph_string")))
    (skip-unless body)
    (let* ((start (string-search "case STRETCH_GLYPH:" body))
           (end (string-search "else" body start)))
      (should (string-search "lrg_color (s->xgcv.background)"
                             (substring body start end))))))

(ert-deftest cmacs-lrgterm-frame-parameters-have-handlers ()
  "`cursor-type' and `internal-border-width' do something on an lrg frame.
Without the first the cursor never blinks off."
  (let ((file (expand-file-name "cmacs/lrgterm/cmacs-lrgfns.c"
                                cmacs-lrgterm-tests--root)))
    (skip-unless (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (dolist (handler '("lrg_set_cursor_type" "lrg_set_internal_border_width"))
        (goto-char (point-min))
        (should (search-forward (concat "    " handler ",\n") nil t)))
      ;; And the first has a value from the start.
      (goto-char (point-min))
      (should (re-search-forward "gui_default_parameter (f, parms, Qcursor_type"
                                 nil t)))))

(ert-deftest cmacs-lrgterm-page-keys-repeat ()
  "A key held in a focused page repeats, and only on its own side.
The repeat scan knew just the keys that went to Emacs."
  (let ((route (cmacs-lrgterm-tests--c-function "cmacs-lrgterm.c"
                                                "lrg_route_keys_to_gsurf"))
        (read (cmacs-lrgterm-tests--c-function "cmacs-lrgterm.c"
                                               "lrg_read_socket")))
    (skip-unless (and route read))
    (should (string-search "lrg_repeat_key = k;" route))
    (should (string-search "lrg_repeat_to_page = true;" route))
    (should (string-search "to_page != lrg_repeat_to_page" read))
    (should (string-search "lrg_send_special_key_to_gsurf (f, lrg_repeat_key"
                           read))))

(ert-deftest cmacs-lrgterm-live-frame-parameters ()
  "The border insets the windows and the blinked-off cursor is none."
  (skip-unless (cmacs-lrgterm-tests--live-p))
  (unwind-protect
      (progn
        (set-frame-parameter nil 'internal-border-width 24)
        (redisplay t)
        (should (= (frame-parameter nil 'internal-border-width) 24))
        (should (= (car (window-pixel-edges (frame-first-window))) 24)))
    (set-frame-parameter nil 'internal-border-width 0)))

;; gnuseye under VR: text vanished in runs and the globe would not drag.
(ert-deftest cmacs-lrgterm-3d-views-leave-depth-test-off ()
  "A libregnum render never leaves the depth test on for the text pass.
The label pass turns it on; with it on, raylib's 2D draws after a batch
flush fail it, and whole runs of text go missing on every redraw."
  (let ((render (expand-file-name "cmacs/libregnum/cmacs-libregnum-render.c"
                                  cmacs-lrgterm-tests--root))
        (view (expand-file-name "cmacs/libregnum/cmacs-libregnum-view.c"
                                cmacs-lrgterm-tests--root))
        (surf (expand-file-name "deps/libregnum/src/term/lrg-3d-surface.c"
                                cmacs-lrgterm-tests--root)))
    (skip-unless (and (file-readable-p render) (file-readable-p view)))
    (with-temp-buffer
      (insert-file-contents render)
      (should (re-search-forward
               "render_to_bgra_1 (r, dst, dst_w, dst_h);\n  rlDisableDepthTest ();"
               nil t)))
    ;; The animation fallback renders into the FBO under --lrg.
    (with-temp-buffer
      (insert-file-contents view)
      (should (re-search-forward "^view_present_now" nil t))
      (should (re-search-forward "render_into_fbo" (+ (point) 600) t)))
    (when (file-readable-p surf)
      (with-temp-buffer
        (insert-file-contents surf)
        (should (re-search-forward "^content_target_bind" nil t))
        (should (re-search-forward "rlDisableDepthTest ();"
                                   (save-excursion
                                     (re-search-forward "^}" nil t))
                                   t))))))

(ert-deftest cmacs-lrgvr-offers-pointer-to-views ()
  "The VR trigger, laser and stick reach embedded views, as the mouse does."
  (let ((file (expand-file-name "cmacs/lrgterm/cmacs-lrgvr.c"
                                cmacs-lrgterm-tests--root)))
    (skip-unless (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (let ((src (buffer-string)))
        (should (string-search "cmacs_lrgterm_offer_button (vr.f, 1, true" src))
        (should (string-search "cmacs_lrgterm_offer_button (vr.f, 1, false" src))
        (should (string-search "cmacs_lrgterm_offer_motion (vr.f" src))
        (should (string-search "cmacs_lrgterm_offer_scroll (vr.f" src))))))

(provide 'cmacs-lrgterm-tests)
;;; cmacs-lrgterm-tests.el ends here
