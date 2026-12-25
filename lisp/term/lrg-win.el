;;; lrg-win.el --- lrg (libregnum/raylib) window-system support  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; This file is part of cmacs, a fork of GNU Emacs.

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Lisp glue for the independent libregnum/raylib display backend
;; (output_lrg), a peer to pgtk.  Selected with `emacs --lrg[=MODE]' or by
;; setting `initial-window-system' to `lrg'.  Plain `emacs' still uses pgtk.

;;; Code:

;; cl-defmethod comes from the preloaded cl-generic; cl-lib is only needed at
;; compile time (cl-assert, cl-letf).  A runtime (require 'cl-lib) is rejected
;; while dumping, so keep it compile-only.  frame/faces are already preloaded.
(eval-when-compile (require 'cl-lib))

(declare-function lrg-open-connection "cmacs-lrgfns.c"
                  (display &optional xrm-string must-succeed))
(declare-function lrg-create-frame "cmacs-lrgfns.c" (params))
(declare-function lrg-display-list "cmacs-lrgfns.c" ())
(declare-function x-handle-args "common-win" (args))
(declare-function x-create-frame-with-faces "faces" (&optional parameters))
(declare-function create-default-fontset "fontset" ())
(declare-function create-fontset-from-fontset-spec "fontset" (spec &optional style-variant))

(defvar x-display-name)
(defvar x-command-line-resources)
(defvar x-resource-name)
(defvar standard-fontset-spec)

(defvar lrg-initialized nil
  "Non-nil once the lrg window system has been initialized.")

(defgroup cmacs-lrg nil
  "The libregnum/raylib display backend (output_lrg)."
  :group 'environment)

(defcustom cmacs-lrg-render-mode "2d"
  "Render mode for the lrg backend.
Only \"2d\" is implemented; \"3d\" and \"3dvr\" are reserved.  The
`--lrg=MODE' command-line flag overrides this."
  :type '(choice (const "2d") (const "3d") (const "3dvr"))
  :group 'cmacs-lrg
  :version "31.1")

(defun cmacs-lrg--ensure-window-system (&optional display xrm must-succeed)
  "Open the lrg connection and run the one-time window-system setup, if needed.
Idempotent: a no-op once `lrg-initialized' is set.  DISPLAY, XRM and
MUST-SUCCEED are forwarded to `lrg-open-connection'.  Shared by the startup
path (`window-system-initialization') and the on-demand path
(`cmacs-lrg-attach')."
  (unless lrg-initialized
    ;; Fontsets: lrg reuses Emacs's FreeType/Cairo font machinery.  Guard the
    ;; default-fontset creation -- another backend (pgtk in a daemon) may have
    ;; created it already, in which case it would error.
    (condition-case nil (create-default-fontset) (error nil))
    (condition-case err
        (create-fontset-from-fontset-spec standard-fontset-spec t)
      (error (display-warning
              'initialization
              (format "Creation of the standard fontset failed: %s" err)
              :error)))

    (lrg-open-connection (or display "lrg") xrm must-succeed)

    ;; No GUI menus/dialogs yet (Phase 7 interim): route dialogs to the
    ;; minibuffer and use `tmm-menubar' / F10 for keyboard menu access.
    (setq use-dialog-box nil
          use-file-dialog nil)

    ;; Runtime 3D control: interactive commands, the `C-c 3' keymap, and
    ;; depth-of-field focus that follows the selected window.  Required at
    ;; runtime (not top level) because lrg-win.el is dumped and a top-level
    ;; `require' is rejected while dumping.  Harmless under 2d.
    (when (require 'cmacs-lrg-3d nil t)
      (cmacs-lrg-3d-mode 1))

    ;; The desktop's input method and the clipboard.
    (when (require 'cmacs-lrg-input nil t)
      (cmacs-lrg-input-setup))

    ;; VR (`--lrg=3dvr'): controller button bindings, the in-world keyboard,
    ;; recenter.  Its keys only arrive from controllers, so enabling it on
    ;; any lrg frame costs nothing.
    (when (and (fboundp 'cmacs-lrg-vr-supported-p)
               (require 'cmacs-lrg-vr nil t))
      (cmacs-lrg-vr-mode 1))

    (setq lrg-initialized t)))

(cl-defmethod window-system-initialization (&context (window-system lrg)
                                            &optional display)
  "Initialize the lrg window system.
DISPLAY is the name of the display Emacs should connect to."
  (cl-assert (not lrg-initialized))

  (setq command-line-args (x-handle-args command-line-args))

  (when (boundp 'x-resource-name)
    (unless (stringp x-resource-name)
      (let (i)
        (setq x-resource-name (copy-sequence invocation-name))
        (while (setq i (string-match "[.*]" x-resource-name))
          (aset x-resource-name i ?-)))))

  (cmacs-lrg--ensure-window-system
   display
   (and (boundp 'x-command-line-resources) x-command-line-resources)
   (= (length (frame-list)) 0)))

(declare-function cmacs-lrg-set-render-mode "cmacs-lrgterm.c" (mode))

;;;###autoload
(defun cmacs-lrg-attach (&optional mode)
  "Open the libregnum (output_lrg) window in THIS Emacs and select an lrg frame.
Lets a running Emacs -- including a daemon started inside a graphical
session -- host the single raylib window on demand, instead of only at
startup via `emacs --lrg'.  Optional MODE is the render mode: \"2d\"
(default), \"3d\" or \"3dvr\".

output_lrg is one OS window per process, so calling this when an lrg frame
already exists simply raises that frame.  Signals an error when there is no
graphical display (e.g. a headless daemon), because GLFW cannot create a
window then -- start the Emacs that should own the lrg window inside a
graphical session."
  (interactive)
  (let ((existing nil))
    (dolist (fr (frame-list))
      (when (eq (framep fr) 'lrg) (setq existing fr)))
    (cond
     (existing
      (select-frame-set-input-focus existing)
      existing)
     ((not (or (getenv "WAYLAND_DISPLAY") (getenv "DISPLAY")))
      (error "cmacs-lrg-attach: no graphical display (DISPLAY/WAYLAND_DISPLAY) \
to host the lrg window"))
     (t
      ;; Set the render mode before creating the frame (the C side reads it at
      ;; frame creation).  `make-frame' opens the lrg connection on demand the
      ;; first time, via `window-system-initialization' -- so do NOT initialise
      ;; here (that would trip its `(not lrg-initialized)' assertion).
      (when (and mode (fboundp 'cmacs-lrg-set-render-mode))
        (cmacs-lrg-set-render-mode mode))
      (let ((frame (make-frame '((window-system . lrg) (display . "lrg")))))
        (select-frame-set-input-focus frame)
        frame)))))

(cl-defmethod handle-args-function (args &context (window-system lrg))
  (x-handle-args args))

(cl-defmethod frame-creation-function (params &context (window-system lrg))
  ;; Reuse the generic face-aware frame builder, but redirect the actual
  ;; frame creation to lrg-create-frame (x-create-frame belongs to pgtk in
  ;; this build).
  (cl-letf (((symbol-function 'x-create-frame) #'lrg-create-frame))
    (x-create-frame-with-faces params)))

;; Clipboard/selection.  graylib (raylib/GLFW) can put text on the system
;; clipboard, which maps to Emacs's CLIPBOARD selection; reading it, pictures
;; included, is cmacs-lrgwindow.c's and lisp/cmacs/cmacs-lrg-input.el's, with a
;; limit on how long the owner may take.  PRIMARY is not supported by the
;; windowing layer, so it is a no-op.
(declare-function lrg-set-clipboard "cmacs-lrgwindow.c" (text))
(declare-function lrg-clipboard-owned-p "cmacs-lrgwindow.c" ())
(declare-function cmacs-lrg-input-setup "cmacs-lrg-input" ())
(declare-function cmacs-lrg-input-get-selection "cmacs-lrg-input" (target))
(declare-function cmacs-lrg-input-selection-exists-p "cmacs-lrg-input" ())

(cl-defmethod gui-backend-get-selection (selection-symbol target-type
                                         &context (window-system lrg))
  (when (and (eq selection-symbol 'CLIPBOARD)
             (require 'cmacs-lrg-input nil t))
    (cmacs-lrg-input-get-selection target-type)))

(cl-defmethod gui-backend-set-selection (selection value
                                         &context (window-system lrg))
  (when (and (eq selection 'CLIPBOARD) (stringp value))
    (lrg-set-clipboard value))
  ;; Returning non-nil tells the selection machinery we took ownership.
  (eq selection 'CLIPBOARD))

(cl-defmethod gui-backend-selection-owner-p (selection
                                             &context (window-system lrg))
  (and (eq selection 'CLIPBOARD) (lrg-clipboard-owned-p)))

(cl-defmethod gui-backend-selection-exists-p (selection
                                              &context (window-system lrg))
  (and (eq selection 'CLIPBOARD)
       (require 'cmacs-lrg-input nil t)
       (cmacs-lrg-input-selection-exists-p)
       t))

;;; Frame geometry --------------------------------------------------
;;
;; `frame-geometry'/`frame-edges' (frame.el) dispatch per backend.  The
;; pgtk implementations read GTK widgets an lrg frame doesn't have, and the
;; tty fallback aborts on a non-tty frame (FRAME_TTY -> emacs_abort) -- which
;; crashed cmacs when e.g. corfu asked an lrg child frame for its edges.  lrg
;; frames carry real pixel geometry, so derive edges/geometry from the generic
;; frame fields here and let frame.el route 'lrg through these.

(defun cmacs-lrg--frame-left-top (frame)
  "Return (LEFT . TOP), FRAME's pixel position, for geometry computations.
Handles the integer and (+ N)/(- N) forms of the `left'/`top' frame
parameters; a top-level lrg frame reports (0 . 0) (its OS-window position is
not tracked, matching the tty geometry convention)."
  (let ((left (frame-parameter frame 'left))
        (top  (frame-parameter frame 'top)))
    (cons
     (cond ((integerp left) left)
           ((and (consp left) (integerp (cadr left)))
            (if (eq (car left) '-) (- (cadr left)) (cadr left)))
           (t 0))
     (cond ((integerp top) top)
           ((and (consp top) (integerp (cadr top)))
            (if (eq (car top) '-) (- (cadr top)) (cadr top)))
           (t 0)))))

(defun cmacs-lrg-frame-edges (&optional frame type)
  "Return the edges of lrg FRAME as (LEFT TOP RIGHT BOTTOM).
TYPE is `outer-edges', `native-edges' (the default) or `inner-edges', as for
`frame-edges'.  Outer and native edges coincide (lrg draws no window-manager
border); inner edges inset by the internal border width."
  (let* ((frame (window-normalize-frame frame))
         (lt   (cmacs-lrg--frame-left-top frame))
         (left (car lt)) (top (cdr lt))
         (w    (frame-pixel-width frame))
         (h    (frame-pixel-height frame))
         (ibw  (or (frame-parameter frame 'internal-border-width) 0)))
    (if (eq type 'inner-edges)
        (list (+ left ibw) (+ top ibw) (- (+ left w) ibw) (- (+ top h) ibw))
      (list left top (+ left w) (+ top h)))))

(defun cmacs-lrg-frame-geometry (&optional frame)
  "Return geometric attributes of lrg FRAME (see `frame-geometry').
Computed from the frame's generic pixel geometry; lrg has no external
border, title bar, menu bar or tool bar."
  (let* ((frame (window-normalize-frame frame))
         (lt   (cmacs-lrg--frame-left-top frame))
         (left (car lt)) (top (cdr lt))
         (w    (frame-pixel-width frame))
         (h    (frame-pixel-height frame))
         (ibw  (or (frame-parameter frame 'internal-border-width) 0)))
    (list (cons 'outer-position (cons left top))
          (cons 'outer-size (cons w h))
          (cons 'outer-border-width 0)
          (cons 'external-border-size (cons 0 0))
          (cons 'title-bar-size (cons 0 0))
          (cons 'menu-bar-external nil)
          (cons 'menu-bar-size (cons 0 0))
          (cons 'tab-bar-size (cons 0 0))
          (cons 'tool-bar-external nil)
          (cons 'tool-bar-position 'top)
          (cons 'tool-bar-size (cons 0 0))
          (cons 'internal-border-width ibw))))

;;; Child-frame UIs -------------------------------------------------
;;
;; output_lrg is one OS window per process, but child frames (corfu/company
;; popups, posframe, tooltips) are supported: lrg-create-frame makes a child
;; frame WITHOUT its own OS window, and the parent's present pass composites it
;; as an in-window overlay at its (left, top) -- see lrg_composite_child_frames
;; in cmacs-lrgterm.c.  So corfu uses its normal child-frame popup here; no
;; override is needed (an earlier corfu--popup-support-p -> nil workaround that
;; forced the *Completions* fallback has been removed).

(provide 'lrg-win)
(provide 'term/lrg-win)

;;; lrg-win.el ends here
