;;; cmacs-imgedit.el --- 2D image / sprite editor -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; A 2D raster image / sprite editor built on the cmacs-imgedit-* C primitives
;; (an LrgImageDocument with layers, blend modes, undo, and CPU drawing).
;;
;; This mode displays the composited document as a native Emacs image and
;; supports both command-driven editing and direct mouse painting.  It works
;; under pgtk and the terminal; an in-engine libregnum viewport (smooth
;; real-time brush) is a separate layer.  The right-click menu is built
;; from what was clicked (see `cmacs-imgedit-context-menu-functions') and
;; pops as a GTK menu under pgtk or the in-engine menu under --lrg.
;;
;; The model is also fully scriptable / MCP-driveable through the
;; `cmacs-imgedit-*' primitives, independent of this UI.

;;; Code:

(require 'cl-lib)
(require 'cmacs-libregnum)  ; live viewport hooks (image-* hook variables)
(require 'cmacs-imgedit-cleanup) ; generated art to sprites
(require 'cmacs-media-menu) ; context-built right-click menus (GTK + --lrg)
(require 'cmacs-evil)       ; Evil/Doom keymap precedence
(require 'transient)        ; `?' -> keybinding cheat-sheet menu

(defgroup cmacs-imgedit nil
  "2D image / sprite editor."
  :group 'cmacs
  :prefix "cmacs-imgedit-")

(defcustom cmacs-imgedit-default-width 64
  "Default width (px) for a new image."
  :type 'integer)

(defcustom cmacs-imgedit-default-height 64
  "Default height (px) for a new image."
  :type 'integer)

(defcustom cmacs-imgedit-default-zoom 8
  "Default integer zoom factor for the displayed image."
  :type 'integer)

(defcustom cmacs-imgedit-canvas-background "#bfbfbf"
  "Backdrop colour shown behind transparent canvas areas.
Without it a transparent canvas renders as the frame background, so dark
strokes are invisible on dark themes.  Set to nil for the frame background."
  :type '(choice (const :tag "Frame background" nil) color))

(defconst cmacs-imgedit--ui-version 5
  "Bumped when the interactive UI changes; shown in the header line so a
stale loaded copy of this file is recognisable at a glance.")

(defvar cmacs-imgedit-debug nil
  "When non-nil, log mouse-mapping diagnostics to *Messages*.")

(defvar-local cmacs-imgedit--handle nil
  "Opaque C handle for this buffer's image document.")
(defvar-local cmacs-imgedit--path nil
  "File the document was loaded from / last saved to.")
(defvar-local cmacs-imgedit--color '(0 0 0 255)
  "Current foreground colour as (R G B A), 0..255.")
(defvar-local cmacs-imgedit--brush-size 1
  "Brush / stroke thickness in pixels.")
(defvar-local cmacs-imgedit--zoom 8
  "Integer zoom factor for display.")
(defvar-local cmacs-imgedit--tool 'brush
  "Active tool: one of brush line rectangle circle fill eyedropper.")
(defvar-local cmacs-imgedit--shape-fill nil
  "When non-nil, the rectangle/circle tools fill instead of stroke.")
(defvar-local cmacs-imgedit--live nil
  "Non-nil when this buffer displays through a live libregnum GL viewport
instead of a native Emacs image.  Set at setup when a display + the
libregnum backend are available; nil falls back to the insert-image path.")
(defvar-local cmacs-imgedit--vp-prev nil
  "Previous document pixel of an in-progress viewport brush stroke.")
(defvar-local cmacs-imgedit--vp-start nil
  "Start document pixel of an in-progress viewport shape drag.")
(defvar-local cmacs-imgedit--canvas-buffer nil
  "In a panel buffer, the editor canvas buffer it controls.")
(defvar-local cmacs-imgedit--tools-panel nil
  "The tools/palette side-window buffer for this canvas.")
(defvar-local cmacs-imgedit--layers-panel nil
  "The layers side-window buffer for this canvas.")

(defconst cmacs-imgedit-tools
  '((brush      . "Brush")
    (line       . "Line")
    (arrow      . "Arrow")
    (rectangle  . "Rectangle")
    (circle     . "Circle")
    (ellipse    . "Ellipse")
    (text       . "Text")
    (fill       . "Bucket")
    (eyedropper . "Pick") (wand . "Wand"))
  "Tools and their display labels.")

(defcustom cmacs-imgedit-text-size 16
  "Font height (px) used by the text tool."
  :type 'integer)

(defcustom cmacs-imgedit-antialias nil
  "Non-nil draws rectangles, circles and ellipses anti-aliased.
Each new editor buffer starts with this; \\[cmacs-imgedit-toggle-antialias]
switches the current one.  Anti-aliased shapes are signed distance
fields with a one-pixel coverage ramp, smooth at any size, but their
edge pixels are blends of the colour and what is under it -- colours
outside the palette, which pixel art does not want.  Hence off by
default."
  :type 'boolean)

(defcustom cmacs-imgedit-resize-filter 'lanczos3
  "Filter `cmacs-imgedit-resize-image' shrinks with.
`lanczos3' keeps line art and text sharpest, `mitchell' is softer with
less ringing, `box' averages, `bilinear' is the old fast path and
`nearest' keeps hard pixels.  Small images (128 px or less on both
sides) are always resized nearest-neighbour unless the command is
given a prefix argument, which asks."
  :type '(choice (const lanczos3) (const mitchell) (const box)
                 (const bilinear) (const nearest)))

;; --------------------------------------------------------------------------
;; Rendering (composited document -> native Emacs image)
;; --------------------------------------------------------------------------

(defun cmacs-imgedit--checkerboard-p ()
  "Return non-nil if the display backend can show PNG images."
  (image-type-available-p 'png))

(defvar cmacs-imgedit--panel-row-map)   ; defined with the context menu

(defvar cmacs-imgedit--canvas-map (make-sparse-keymap)
  "Keymap applied as a text property over the rendered canvas.
A position `keymap' property outranks emulation maps (Evil state maps,
which bind down-mouse-1 to `evil-mouse-drag-region' under Doom) and
minor-mode maps (`context-menu-mode' binds down-mouse-3), so canvas
clicks reach the editor no matter what the surrounding config binds.")
;; Bound on every load, mutating the same object (the defvar body is a
;; no-op on reload) so already-rendered buffers pick up changes too.
(let ((map cmacs-imgedit--canvas-map))
  (define-key map [down-mouse-1] #'cmacs-imgedit-mouse-1)
  (define-key map [double-down-mouse-1] #'cmacs-imgedit-mouse-1)
  (define-key map [triple-down-mouse-1] #'cmacs-imgedit-mouse-1)
  ;; Swallow the stroke's residual click/drag events so Evil or global
  ;; bindings don't act on them after the tool handler returns.
  (define-key map [mouse-1] #'ignore)
  (define-key map [double-mouse-1] #'ignore)
  (define-key map [triple-mouse-1] #'ignore)
  (define-key map [drag-mouse-1] #'ignore)
  (define-key map [down-mouse-3] #'cmacs-imgedit-context-menu)
  (define-key map [mouse-3] #'ignore))

(defun cmacs-imgedit--render (&optional no-panels)
  "Redraw the buffer from the current document state.
With NO-PANELS non-nil, skip refreshing the side panels (used for fast
per-motion redraws while painting)."
  (when cmacs-imgedit--handle
    (if cmacs-imgedit--live
        ;; Live GL viewport: the document is bound zero-copy, so a refresh
        ;; re-flattens + re-uploads it and redraws the FBO -- no PNG encode,
        ;; no insert-image (the viewport blits over the whole window).
        (ignore-errors (cmacs-libregnum-image-refresh (current-buffer)))
      (let ((inhibit-read-only t)
            ;; As shown: with onion skin.
            (png (cmacs-imgedit-export-png-bytes cmacs-imgedit--handle t)))
        (erase-buffer)
        (if (cmacs-imgedit--checkerboard-p)
            (insert-image (apply #'create-image png 'png t
                                 :scale cmacs-imgedit--zoom
                                 :ascent 'center
                                 (and cmacs-imgedit-canvas-background
                                      (list :background
                                            cmacs-imgedit-canvas-background))))
          (insert (format "[%dx%d image; install PNG support to view]"
                          (cmacs-imgedit-width cmacs-imgedit--handle)
                          (cmacs-imgedit-height cmacs-imgedit--handle))))
        (insert "\n")
        ;; Claim the mouse over the whole canvas (replaces image.el's
        ;; `image-map' prop): a position keymap outranks Evil states and
        ;; context-menu-mode, which otherwise steal the clicks (Doom).
        (add-text-properties (point-min) (point-max)
                             (list 'keymap cmacs-imgedit--canvas-map))
        (goto-char (point-min))))
    (when (and (not no-panels) (fboundp 'cmacs-imgedit--refresh-panels))
      (cmacs-imgedit--refresh-panels))))

(defun cmacs-imgedit--event-doc-xy (event)
  "Return (X . Y) document pixel coords for mouse EVENT, clamped, or nil.

Scale-independent: the document pixel is derived from the click's fractional
position within the displayed image (object-x / object-width), so it is
correct regardless of how Emacs reports image pixel units for a scaled image.
Falls back to window-relative coordinates if the object geometry is missing."
  (when cmacs-imgedit--handle
    (let* ((posn (event-start event))
           (w (cmacs-imgedit-width cmacs-imgedit--handle))
           (h (cmacs-imgedit-height cmacs-imgedit--handle))
           (ox (ignore-errors (posn-object-x-y posn)))
           (wh (ignore-errors (posn-object-width-height posn)))
           (fx nil) (fy nil))
      (cond
       ;; Preferred: fraction within the image object (unit-agnostic).
       ((and ox wh (> (car wh) 0) (> (cdr wh) 0))
        (setq fx (/ (float (car ox)) (car wh))
              fy (/ (float (cdr ox)) (cdr wh))))
       ;; Fallback: window pixels minus the image's window origin, over the
       ;; displayed size (doc * zoom).
       (t
        (let* ((click (ignore-errors (posn-x-y posn)))
               (origin (ignore-errors (posn-x-y (posn-at-point (point-min)))))
               (zoom (max 1 cmacs-imgedit--zoom)))
          (when (and click origin)
            (setq fx (/ (float (- (car click) (car origin))) (* w zoom))
                  fy (/ (float (- (cdr click) (cdr origin))) (* h zoom)))))))
      (when cmacs-imgedit-debug
        (message "imgedit click: obj-xy=%s obj-wh=%s frac=(%s . %s)"
                 ox wh fx fy))
      (when (and fx fy)
        (cons (max 0 (min (1- w) (floor (* fx w))))
              (max 0 (min (1- h) (floor (* fy h)))))))))

;; --------------------------------------------------------------------------
;; Colour helpers
;; --------------------------------------------------------------------------

(defun cmacs-imgedit--apply-color ()
  "Push `cmacs-imgedit--color' to the document's draw colour."
  (apply #'cmacs-imgedit-set-color cmacs-imgedit--handle cmacs-imgedit--color))

(defun cmacs-imgedit-set-foreground-color (color)
  "Set the foreground COLOR (a name or #rrggbb), keeping current alpha."
  (interactive (list (read-color "Foreground colour: ")))
  (let ((rgb (color-values color)))
    (when rgb
      (setq cmacs-imgedit--color
            (list (/ (nth 0 rgb) 256) (/ (nth 1 rgb) 256) (/ (nth 2 rgb) 256)
                  (nth 3 cmacs-imgedit--color)))
      (cmacs-imgedit--apply-color)
      (message "Foreground: %s" cmacs-imgedit--color))))

(defun cmacs-imgedit-set-alpha (alpha)
  "Set the foreground ALPHA (0..255)."
  (interactive (list (read-number "Alpha (0..255): " 255)))
  (setf (nth 3 cmacs-imgedit--color) (max 0 (min 255 alpha)))
  (cmacs-imgedit--apply-color))

(defun cmacs-imgedit-set-brush-size (n)
  "Set the brush/stroke thickness to N pixels."
  (interactive (list (read-number "Brush size: " cmacs-imgedit--brush-size)))
  (setq cmacs-imgedit--brush-size (max 1 n)))

;; --------------------------------------------------------------------------
;; Drawing commands
;; --------------------------------------------------------------------------

(defun cmacs-imgedit--with-undo (fn)
  "Snapshot for undo, run FN, then re-render."
  (cmacs-imgedit-push-undo cmacs-imgedit--handle)
  (funcall fn)
  (cmacs-imgedit--render))

(defmacro cmacs-imgedit--with-document-edit (&rest body)
  "Snapshot the whole document for undo, run BODY, then re-render.
For changes that are more than an edit of the active layer: the canvas
size, or the layers themselves."
  `(when cmacs-imgedit--handle
     (cmacs-imgedit-push-document-undo cmacs-imgedit--handle)
     ,@body
     (cmacs-imgedit--render)))

(defun cmacs-imgedit-fill-layer ()
  "Fill the active layer with the foreground colour."
  (interactive)
  (cmacs-imgedit--with-undo
   (lambda () (apply #'cmacs-imgedit-fill cmacs-imgedit--handle
                     cmacs-imgedit--color))))

(defun cmacs-imgedit-pencil (x y)
  "Set the pixel at X,Y to the foreground colour."
  (interactive (list (read-number "x: ") (read-number "y: ")))
  (cmacs-imgedit--with-undo
   (lambda () (apply #'cmacs-imgedit-set-pixel cmacs-imgedit--handle x y
                     cmacs-imgedit--color))))

(defun cmacs-imgedit-flood-fill-at (x y &optional tolerance)
  "Flood-fill from X,Y with the foreground colour and TOLERANCE."
  (interactive (list (read-number "x: ") (read-number "y: ")
                     (read-number "tolerance: " 0)))
  (cmacs-imgedit--with-undo
   (lambda () (apply #'cmacs-imgedit-flood-fill cmacs-imgedit--handle x y
                     (append cmacs-imgedit--color (list (or tolerance 0)))))))

(defun cmacs-imgedit-draw-line-cmd (x1 y1 x2 y2)
  "Draw a line from X1,Y1 to X2,Y2 in the foreground colour."
  (interactive (list (read-number "x1: ") (read-number "y1: ")
                     (read-number "x2: ") (read-number "y2: ")))
  (cmacs-imgedit--apply-color)
  (cmacs-imgedit--with-undo
   (lambda () (cmacs-imgedit-draw-line cmacs-imgedit--handle x1 y1 x2 y2
                                       cmacs-imgedit--brush-size))))

(defun cmacs-imgedit-draw-rect-cmd (x y w h filled)
  "Draw rectangle X Y W H; FILLED with prefix arg."
  (interactive (list (read-number "x: ") (read-number "y: ")
                     (read-number "width: ") (read-number "height: ")
                     current-prefix-arg))
  (cmacs-imgedit--apply-color)
  (cmacs-imgedit--with-undo
   (lambda () (cmacs-imgedit-draw-rect cmacs-imgedit--handle x y w h
                                       (and filled t)
                                       cmacs-imgedit--brush-size))))

(defun cmacs-imgedit-draw-circle-cmd (cx cy radius filled)
  "Draw circle centred CX CY of RADIUS; FILLED with prefix arg."
  (interactive (list (read-number "cx: ") (read-number "cy: ")
                     (read-number "radius: ") current-prefix-arg))
  (cmacs-imgedit--apply-color)
  (cmacs-imgedit--with-undo
   (lambda () (cmacs-imgedit-draw-circle cmacs-imgedit--handle cx cy radius
                                         (and filled t)
                                         cmacs-imgedit--brush-size))))

(defun cmacs-imgedit-draw-rounded-rect-cmd (x y w h radius filled)
  "Draw a rectangle X Y W H with corners of RADIUS; FILLED with prefix arg.
Always anti-aliased."
  (interactive (list (read-number "x: ") (read-number "y: ")
                     (read-number "width: ") (read-number "height: ")
                     (read-number "corner radius: " 4)
                     current-prefix-arg))
  (cmacs-imgedit--apply-color)
  (cmacs-imgedit--with-undo
   (lambda () (cmacs-imgedit-draw-rounded-rect cmacs-imgedit--handle x y w h
                                               radius (and filled t)
                                               cmacs-imgedit--brush-size))))

(defun cmacs-imgedit-toggle-antialias ()
  "Switch anti-aliased rectangles, circles and ellipses in this buffer."
  (interactive)
  (let ((on (not (cmacs-imgedit-antialias-p cmacs-imgedit--handle))))
    (cmacs-imgedit-set-antialias cmacs-imgedit--handle on)
    (message "Anti-aliased shapes %s" (if on "on" "off"))))

(defun cmacs-imgedit-draw-arrow-cmd (x1 y1 x2 y2)
  "Draw an arrow from X1,Y1 to X2,Y2 (head at the end point)."
  (interactive (list (read-number "x1: ") (read-number "y1: ")
                     (read-number "x2: ") (read-number "y2: ")))
  (cmacs-imgedit--apply-color)
  (cmacs-imgedit--with-undo
   (lambda () (cmacs-imgedit-draw-arrow cmacs-imgedit--handle x1 y1 x2 y2
                                        cmacs-imgedit--brush-size))))

(defun cmacs-imgedit-draw-ellipse-cmd (cx cy rx ry filled)
  "Draw an ellipse centred CX CY with radii RX RY; FILLED with prefix arg."
  (interactive (list (read-number "cx: ") (read-number "cy: ")
                     (read-number "rx: ") (read-number "ry: ")
                     current-prefix-arg))
  (cmacs-imgedit--apply-color)
  (cmacs-imgedit--with-undo
   (lambda () (cmacs-imgedit-draw-ellipse cmacs-imgedit--handle cx cy rx ry
                                          (and filled t)
                                          cmacs-imgedit--brush-size))))

(defun cmacs-imgedit-draw-text-cmd (x y text)
  "Draw TEXT at X,Y in the foreground colour (`cmacs-imgedit-text-size')."
  (interactive (list (read-number "x: ") (read-number "y: ")
                     (read-string "Text: ")))
  (cmacs-imgedit--apply-color)
  (cmacs-imgedit--with-undo
   (lambda () (cmacs-imgedit-draw-text cmacs-imgedit--handle x y text
                                       cmacs-imgedit-text-size))))

(defun cmacs-imgedit-eyedropper (x y)
  "Pick the foreground colour from the pixel at X,Y."
  (interactive (list (read-number "x: ") (read-number "y: ")))
  (let ((px (cmacs-imgedit-pixel-at cmacs-imgedit--handle x y)))
    (when px
      (setq cmacs-imgedit--color px)
      (cmacs-imgedit--apply-color)
      (message "Picked %s" px))))

;; --------------------------------------------------------------------------
;; Tool selection
;; --------------------------------------------------------------------------

(defun cmacs-imgedit-set-tool (tool)
  "Set the active TOOL (a symbol from `cmacs-imgedit-tools')."
  (interactive
   (list (intern (completing-read
                  "Tool: " (mapcar (lambda (c) (symbol-name (car c)))
                                   cmacs-imgedit-tools)
                  nil t))))
  (setq cmacs-imgedit--tool tool)
  (cmacs-imgedit--refresh-panels)
  (force-mode-line-update)
  (message "Tool: %s" (alist-get tool cmacs-imgedit-tools)))

(defun cmacs-imgedit-use-brush () (interactive) (cmacs-imgedit-set-tool 'brush))
(defun cmacs-imgedit-use-line () (interactive) (cmacs-imgedit-set-tool 'line))
(defun cmacs-imgedit-use-arrow () (interactive) (cmacs-imgedit-set-tool 'arrow))
(defun cmacs-imgedit-use-rectangle () (interactive)
       (cmacs-imgedit-set-tool 'rectangle))
(defun cmacs-imgedit-use-circle () (interactive)
       (cmacs-imgedit-set-tool 'circle))
(defun cmacs-imgedit-use-ellipse () (interactive)
       (cmacs-imgedit-set-tool 'ellipse))
(defun cmacs-imgedit-use-text () (interactive) (cmacs-imgedit-set-tool 'text))
(defun cmacs-imgedit-use-bucket () (interactive) (cmacs-imgedit-set-tool 'fill))
(defun cmacs-imgedit-use-eyedropper () (interactive)
       (cmacs-imgedit-set-tool 'eyedropper))

(defun cmacs-imgedit-set-text-size (n)
  "Set the text tool's font height to N pixels."
  (interactive (list (read-number "Text size (px): " cmacs-imgedit-text-size)))
  (setq cmacs-imgedit-text-size (max 4 n))
  (cmacs-imgedit--refresh-panels))

(defun cmacs-imgedit-toggle-shape-fill ()
  "Toggle whether the rectangle/circle tools fill or stroke."
  (interactive)
  (setq cmacs-imgedit--shape-fill (not cmacs-imgedit--shape-fill))
  (cmacs-imgedit--refresh-panels)
  (message "Shapes: %s" (if cmacs-imgedit--shape-fill "filled" "outline")))

;; --------------------------------------------------------------------------
;; Mouse interaction (tool-aware: drag shapes, continuous brush, click ops)
;; --------------------------------------------------------------------------

(defun cmacs-imgedit--brush-dab (xy)
  "Paint a single brush dab (current colour/size) at XY on the active layer."
  (if (> cmacs-imgedit--brush-size 1)
      (cmacs-imgedit-draw-circle cmacs-imgedit--handle (car xy) (cdr xy)
                                 (max 1 (/ cmacs-imgedit--brush-size 2)) t 1)
    (apply #'cmacs-imgedit-set-pixel cmacs-imgedit--handle
           (car xy) (cdr xy) cmacs-imgedit--color)))

;; ── Live GL viewport: availability, hooks, tool dispatch ────────────────

(defun cmacs-imgedit--viewport-available-p ()
  "Non-nil when a live libregnum GL viewport can be used here.
Requires a graphical display and the libregnum backend; nil on tty /
headless / no-GL, where the native insert-image path is used instead."
  (and (fboundp 'cmacs-libregnum-supported-p)
       (cmacs-libregnum-supported-p)
       (fboundp 'cmacs-imgedit-viewport-bind)
       (or (display-graphic-p) (eq (framep-on-display) 'lrg))))

(defun cmacs-imgedit--vp-refresh ()
  "Re-upload the document to the viewport (cheap; no PNG round-trip)."
  (when cmacs-imgedit--live
    (ignore-errors (cmacs-libregnum-image-refresh (current-buffer)))))

(defun cmacs-imgedit--vp-commit-shape (tool start end)
  "Commit shape TOOL from doc point START to END (one undo step)."
  (cmacs-imgedit--apply-color)
  (cmacs-imgedit-push-undo cmacs-imgedit--handle)
  (let ((sx (car start)) (sy (cdr start)) (ex (car end)) (ey (cdr end)))
    (pcase tool
      ('line (cmacs-imgedit-draw-line cmacs-imgedit--handle sx sy ex ey
                                      cmacs-imgedit--brush-size))
      ('arrow (cmacs-imgedit-draw-arrow cmacs-imgedit--handle sx sy ex ey
                                        cmacs-imgedit--brush-size))
      ('rectangle (cmacs-imgedit-draw-rect cmacs-imgedit--handle
                    (min sx ex) (min sy ey)
                    (max 1 (abs (- ex sx))) (max 1 (abs (- ey sy)))
                    cmacs-imgedit--shape-fill cmacs-imgedit--brush-size))
      ('circle (let ((dx (- ex sx)) (dy (- ey sy)))
                 (cmacs-imgedit-draw-circle cmacs-imgedit--handle sx sy
                   (max 1 (round (sqrt (+ (* dx dx) (* dy dy)))))
                   cmacs-imgedit--shape-fill cmacs-imgedit--brush-size)))
      ('ellipse (cmacs-imgedit-draw-ellipse cmacs-imgedit--handle sx sy
                  (max 1 (abs (- ex sx))) (max 1 (abs (- ey sy)))
                  cmacs-imgedit--shape-fill cmacs-imgedit--brush-size)))))

(defun cmacs-imgedit--vp-press (buffer dx dy _button _mods)
  "Viewport left-press at doc (DX DY): brush dabs, shapes record the start."
  (with-current-buffer buffer
    (when cmacs-imgedit--handle
      (cmacs-imgedit--apply-color)
      (pcase cmacs-imgedit--tool
        ('brush
         (cmacs-imgedit-push-undo cmacs-imgedit--handle)
         (cmacs-imgedit--brush-dab (cons dx dy))
         (setq cmacs-imgedit--vp-prev (cons dx dy))
         (cmacs-imgedit--vp-refresh))
        ((or 'line 'arrow 'rectangle 'circle 'ellipse)
         (setq cmacs-imgedit--vp-start (cons dx dy)))
        (_ nil)))))          ; fill / eyedropper / text act on click

(defun cmacs-imgedit--vp-drag (buffer dx dy _button _mods)
  "Viewport left-drag to doc (DX DY): brush paints a segment."
  (with-current-buffer buffer
    (when (and cmacs-imgedit--handle (eq cmacs-imgedit--tool 'brush)
               cmacs-imgedit--vp-prev)
      (cmacs-imgedit-draw-line cmacs-imgedit--handle
                               (car cmacs-imgedit--vp-prev)
                               (cdr cmacs-imgedit--vp-prev) dx dy
                               cmacs-imgedit--brush-size)
      (setq cmacs-imgedit--vp-prev (cons dx dy))
      (cmacs-imgedit--vp-refresh))
    ;; brush-cursor overlay follows the pointer, zero Elisp-render latency
    (ignore-errors
      (cmacs-libregnum-image-set-cursor
       buffer dx dy (max 0.5 (/ cmacs-imgedit--brush-size 2.0))))))

(defun cmacs-imgedit--vp-release (buffer dx dy _button _mods)
  "Viewport left-release at doc (DX DY): commit a shape / finish a stroke."
  (with-current-buffer buffer
    (when cmacs-imgedit--handle
      (pcase cmacs-imgedit--tool
        ('brush (setq cmacs-imgedit--vp-prev nil) (cmacs-imgedit--vp-refresh))
        ((and (or 'line 'arrow 'rectangle 'circle 'ellipse) tool)
         (when cmacs-imgedit--vp-start
           (cmacs-imgedit--vp-commit-shape tool cmacs-imgedit--vp-start
                                           (cons dx dy))
           (setq cmacs-imgedit--vp-start nil)
           (cmacs-imgedit--vp-refresh)))
        (_ nil)))))

(defun cmacs-imgedit--vp-click (buffer dx dy _button _mods)
  "Viewport click at doc (DX DY): fill / eyedropper / text act here."
  (with-current-buffer buffer
    (when cmacs-imgedit--handle
      (cmacs-imgedit--apply-color)
      (pcase cmacs-imgedit--tool
        ('wand
         (cmacs-imgedit-select-wand cmacs-imgedit--handle dx dy 24)
         (cmacs-imgedit--update-marquee) (cmacs-imgedit--vp-refresh))
        ('fill
         (cmacs-imgedit-push-undo cmacs-imgedit--handle)
         (apply #'cmacs-imgedit-flood-fill cmacs-imgedit--handle dx dy
                (append cmacs-imgedit--color '(0)))
         (cmacs-imgedit--vp-refresh))
        ('eyedropper
         (let ((px (cmacs-imgedit-pixel-at cmacs-imgedit--handle dx dy)))
           (when px
             (setq cmacs-imgedit--color px)
             (cmacs-imgedit--apply-color)
             (cmacs-imgedit--refresh-panels))))
        ('text
         (let ((str (read-string "Text: ")))
           (unless (string-empty-p str)
             (cmacs-imgedit-push-undo cmacs-imgedit--handle)
             (cmacs-imgedit-draw-text cmacs-imgedit--handle dx dy str
                                      cmacs-imgedit-text-size)
             (cmacs-imgedit--vp-refresh))))
        (_ (cmacs-imgedit--vp-refresh))))))

(defun cmacs-imgedit--install-image-hooks (buffer)
  "Install the viewport input hook functions in BUFFER."
  (with-current-buffer buffer
    (setq cmacs-libregnum-image-press-function #'cmacs-imgedit--vp-press
          cmacs-libregnum-image-drag-function #'cmacs-imgedit--vp-drag
          cmacs-libregnum-image-release-function #'cmacs-imgedit--vp-release
          cmacs-libregnum-image-click-function #'cmacs-imgedit--vp-click
          cmacs-libregnum-image-context-menu-function
          #'cmacs-imgedit--vp-context-menu)))

(defun cmacs-imgedit--select-event-window (event)
  "Select the window EVENT happened in and return it.

CRITICAL: a mouse command is looked up in the *clicked* buffer's keymap but
runs with the *selected* window's buffer current.  After clicking any side
panel (a tool button, Pick colour…), the panel window is selected, so canvas
clicks used to run with the panel buffer current — where the buffer-local
document handle is nil — and silently did nothing.  Selecting the clicked
window first (standard mouse-command behaviour) puts the canvas buffer's
state in scope."
  (let ((win (posn-window (event-start event))))
    (when (and (windowp win) (window-live-p win))
      (select-window win)
      ;; select-window normally does this, but be explicit so the buffer is
      ;; right even when WIN was already selected with another buffer current.
      (set-buffer (window-buffer win)))
    win))

(defun cmacs-imgedit--event-end-xy (event win)
  "Document coords where mouse EVENT ENDED, when that is in WIN, else nil.
Used for the button-release that ends a drag.  CRITICAL: a cross-canvas
drag arrives as `drag-mouse-1' carrying TWO posns — `event-start' is the
PRESS point and `event-end' the release — so this must read `event-end'
(which equals `event-start' for plain clicks).  Reading the start posn
here silently rewound every drag to its press point.  Because Emacs
synthesizes the drag event from the two positions, this also reports the
true endpoint on backends that deliver no motion during `track-mouse'."
  (let ((posn (and (consp event) (ignore-errors (event-end event)))))
    (and posn
         (ignore-errors (eq (posn-window posn) win))
         ;; Re-wrap so --event-doc-xy (which reads `event-start') sees
         ;; the END posn.
         (ignore-errors
           (cmacs-imgedit--event-doc-xy (list 'mouse-1 posn))))))

(defun cmacs-imgedit--stroke-feedback (xy)
  "Echo what the last edit at XY produced, for instant triage."
  (let ((px (cmacs-imgedit-pixel-at cmacs-imgedit--handle (car xy) (cdr xy))))
    (message "imgedit: %s painted %S at %S (layer %d/%d)"
             cmacs-imgedit--tool px xy
             (cmacs-imgedit-active-layer cmacs-imgedit--handle)
             (cmacs-imgedit-n-layers cmacs-imgedit--handle))))

(defun cmacs-imgedit-mouse-1 (event)
  "Apply the active tool with the mouse, starting at EVENT.
Brush draws continuously while dragging; line/rectangle/circle draw on
release; bucket/eyedropper act on the click."
  (interactive "e")
  (let ((win (cmacs-imgedit--select-event-window event)))
    (unless cmacs-imgedit--handle
      (user-error "imgedit: this click did not land on an editor canvas"))
    (let ((start (cmacs-imgedit--event-doc-xy event)))
      (if (null start)
          (message "imgedit: click landed off the image")
        (cmacs-imgedit--apply-color)
        (pcase cmacs-imgedit--tool
        ('eyedropper
         (let ((px (cmacs-imgedit-pixel-at cmacs-imgedit--handle
                                           (car start) (cdr start))))
           (when px
             (setq cmacs-imgedit--color px)
             (cmacs-imgedit--apply-color)
             (cmacs-imgedit--refresh-panels)
             (message "Picked %s" px))))
        ('fill
         (cmacs-imgedit-push-undo cmacs-imgedit--handle)
         (apply #'cmacs-imgedit-flood-fill cmacs-imgedit--handle
                (car start) (cdr start) (append cmacs-imgedit--color '(0)))
         (cmacs-imgedit--render)
         (cmacs-imgedit--stroke-feedback start))
        ('text
         (let ((str (read-string "Text: ")))
           (unless (string-empty-p str)
             (cmacs-imgedit-push-undo cmacs-imgedit--handle)
             (cmacs-imgedit-draw-text cmacs-imgedit--handle
                                      (car start) (cdr start) str
                                      cmacs-imgedit-text-size)
             (cmacs-imgedit--render)
             (cmacs-imgedit--stroke-feedback start))))
        ('brush
         (cmacs-imgedit-push-undo cmacs-imgedit--handle)
         (let ((prev start) (n 0) (done nil))
           (cmacs-imgedit--brush-dab prev)
           (cmacs-imgedit--render t)        ; live feedback (skip panels)
           (track-mouse
             (while (not done)
               (let ((e (read-event)) cur)
                 (if (mouse-movement-p e)
                     ;; Only track motion over the canvas window; the coord
                     ;; fallback would misread panel-relative positions if
                     ;; the pointer strays.
                     (setq cur (and (eq (posn-window (event-start e)) win)
                                    (cmacs-imgedit--event-doc-xy e)))
                   ;; Button release ends the stroke; its own position is
                   ;; the last segment (and the only one on backends that
                   ;; deliver no motion during track-mouse).
                   (setq done t
                         cur (cmacs-imgedit--event-end-xy e win)))
                 (when (and prev cur (not (equal prev cur)))
                   (cmacs-imgedit-draw-line
                    cmacs-imgedit--handle (car prev) (cdr prev)
                    (car cur) (cdr cur) cmacs-imgedit--brush-size)
                   (setq prev cur)
                   ;; Throttle the live redraw (full-image PNG re-encode
                   ;; is costly for large canvases).
                   (when (and (not done) (zerop (mod (cl-incf n) 3)))
                     (cmacs-imgedit--render t))))))
           (cmacs-imgedit--render)
           (cmacs-imgedit--stroke-feedback prev)))
        ((or 'line 'arrow 'rectangle 'circle 'ellipse)
         ;; Drag to define the shape; commit on release.
         (let ((end start))
           (track-mouse
             (while (let ((e (read-event)))
                      (cond
                       ((mouse-movement-p e)
                        (let ((cur (and (eq (posn-window (event-start e)) win)
                                        (cmacs-imgedit--event-doc-xy e))))
                          (when cur (setq end cur)))
                        t)
                       ;; Button-up stops the drag; its position is the
                       ;; exact endpoint (and the only one on backends
                       ;; with no motion events during track-mouse).
                       (t (let ((cur (cmacs-imgedit--event-end-xy e win)))
                            (when cur (setq end cur)))
                          nil)))))
           (cmacs-imgedit-push-undo cmacs-imgedit--handle)
           (pcase cmacs-imgedit--tool
             ('line
              (cmacs-imgedit-draw-line cmacs-imgedit--handle
                                       (car start) (cdr start)
                                       (car end) (cdr end)
                                       cmacs-imgedit--brush-size))
             ('arrow
              (cmacs-imgedit-draw-arrow cmacs-imgedit--handle
                                        (car start) (cdr start)
                                        (car end) (cdr end)
                                        cmacs-imgedit--brush-size))
             ('ellipse
              (cmacs-imgedit-draw-ellipse cmacs-imgedit--handle
                                          (car start) (cdr start)
                                          (max 1 (abs (- (car end) (car start))))
                                          (max 1 (abs (- (cdr end) (cdr start))))
                                          cmacs-imgedit--shape-fill
                                          cmacs-imgedit--brush-size))
             ('rectangle
              (cmacs-imgedit-draw-rect cmacs-imgedit--handle
                                       (min (car start) (car end))
                                       (min (cdr start) (cdr end))
                                       (max 1 (abs (- (car end) (car start))))
                                       (max 1 (abs (- (cdr end) (cdr start))))
                                       cmacs-imgedit--shape-fill
                                       cmacs-imgedit--brush-size))
             ('circle
              (let ((dx (- (car end) (car start)))
                    (dy (- (cdr end) (cdr start))))
                (cmacs-imgedit-draw-circle cmacs-imgedit--handle
                                           (car start) (cdr start)
                                           (max 1 (round (sqrt (+ (* dx dx)
                                                                  (* dy dy)))))
                                           cmacs-imgedit--shape-fill
                                           cmacs-imgedit--brush-size))))
           (cmacs-imgedit--render)
           (cmacs-imgedit--stroke-feedback end))))))))

(defun cmacs-imgedit-diagnose ()
  "Report everything relevant to \"the mouse is not drawing\" in one line.
Run it (key `D' or \\[execute-extended-command]) inside an editor buffer.
Never signals; each probe reports OK or its failure."
  (interactive)
  (let ((parts '()))
    (cl-flet ((add (fmt &rest args) (push (apply #'format fmt args) parts)))
      (add "ui=v%d" cmacs-imgedit--ui-version)
      ;; Resolve the binding AT THE CANVAS position: Evil state maps and
      ;; minor modes can shadow the mode map, and the canvas text-property
      ;; keymap is position-dependent.
      (add "binding@canvas=%s"
           (let ((b (key-binding [down-mouse-1] nil nil (point-min))))
             (if (eq b 'cmacs-imgedit-mouse-1) "OK"
               (format "SHADOWED by %S (reload cmacs-imgedit.el)" b))))
      (when (and (boundp 'evil-state) evil-state)
        (add "evil-state=%s" evil-state))
      (if (null cmacs-imgedit--handle)
          (add "canvas=NO (run this in the *imgedit* canvas buffer)")
        (condition-case err
            (let* ((h cmacs-imgedit--handle)
                   (n (cmacs-imgedit-n-layers h))
                   (a (cmacs-imgedit-active-layer h)))
              (add "canvas=%dx%d zoom=%d tool=%s color=%s"
                   (cmacs-imgedit-width h) (cmacs-imgedit-height h)
                   cmacs-imgedit--zoom cmacs-imgedit--tool cmacs-imgedit--color)
              (add "layers=%d active=%d(%s%s)" n a
                   (or (cmacs-imgedit-layer-name h a) "?")
                   (if (cmacs-imgedit-layer-visible-p h a) "" " HIDDEN")))
          (error (add "canvas-probe=ERROR %S" err))))
      ;; End-to-end C draw probe on a throwaway 2x2 document.
      (condition-case err
          (let ((h (cmacs-imgedit-new 2 2)))
            (unwind-protect
                (progn
                  (cmacs-imgedit-set-color h 255 0 0 255)
                  (cmacs-imgedit-set-pixel h 0 0 255 0 0 255)
                  (add "C-draw=%s"
                       (if (equal (cmacs-imgedit-pixel-at h 0 0)
                                  '(255 0 0 255))
                           "OK" "BROKEN (rebuilt emacs needed?)")))
              (cmacs-imgedit-free h)))
        (error (add "C-draw=ERROR %S (session binary predates imgedit rework \
— restart the cmacs session)" err)))
      (add "loaded=%s" (or (locate-library "cmacs-imgedit") "??")))
    (message "imgedit-diagnose: %s" (string-join (nreverse parts) " | "))))

;; --------------------------------------------------------------------------
;; Layer commands
;; --------------------------------------------------------------------------

(defun cmacs-imgedit-add-layer-cmd (name)
  "Add a new transparent layer NAME on top."
  (interactive "sLayer name: ")
  ;; NOTE: distinct from the `cmacs-imgedit-add-layer' C primitive.
  (cmacs-imgedit-push-document-undo cmacs-imgedit--handle)
  (cmacs-imgedit-add-layer cmacs-imgedit--handle
                           (if (string-empty-p name) nil name))
  (cmacs-imgedit--render)
  (message "Layers: %d" (cmacs-imgedit-n-layers cmacs-imgedit--handle)))

(defun cmacs-imgedit-remove-active-layer ()
  "Remove the active layer."
  (interactive)
  (if (<= (cmacs-imgedit-n-layers cmacs-imgedit--handle) 1)
      (message "Cannot remove the only layer")
    (cmacs-imgedit--with-document-edit
     (cmacs-imgedit-remove-layer
      cmacs-imgedit--handle
      (cmacs-imgedit-active-layer cmacs-imgedit--handle)))))

(defun cmacs-imgedit-set-active-layer-cmd (index)
  "Make layer INDEX active."
  (interactive (list (read-number "Active layer: "
                                  (cmacs-imgedit-active-layer
                                   cmacs-imgedit--handle))))
  (cmacs-imgedit-set-active-layer cmacs-imgedit--handle index)
  (message "Active layer: %d (%s)" index
           (cmacs-imgedit-layer-name cmacs-imgedit--handle index)))

(defun cmacs-imgedit-toggle-layer-visible ()
  "Toggle visibility of the active layer."
  (interactive)
  (let ((i (cmacs-imgedit-active-layer cmacs-imgedit--handle)))
    (cmacs-imgedit-set-layer-visible
     cmacs-imgedit--handle i
     (not (cmacs-imgedit-layer-visible-p cmacs-imgedit--handle i)))
    (cmacs-imgedit--render)))

(defun cmacs-imgedit-set-layer-opacity-cmd (opacity)
  "Set the active layer OPACITY (0.0..1.0)."
  (interactive (list (read-number "Opacity (0..1): " 1.0)))
  (cmacs-imgedit--with-document-edit
   (cmacs-imgedit-set-layer-opacity
    cmacs-imgedit--handle (cmacs-imgedit-active-layer cmacs-imgedit--handle)
    opacity)))

(defun cmacs-imgedit-list-layers ()
  "Echo the layer stack."
  (interactive)
  (let ((n (cmacs-imgedit-n-layers cmacs-imgedit--handle))
        (active (cmacs-imgedit-active-layer cmacs-imgedit--handle))
        (out '()))
    (dotimes (i n)
      (push (format "%s%d:%s%s o=%.2f"
                    (if (= i active) "*" " ") i
                    (cmacs-imgedit-layer-name cmacs-imgedit--handle i)
                    (if (cmacs-imgedit-layer-visible-p cmacs-imgedit--handle i)
                        "" " (hidden)")
                    (cmacs-imgedit-layer-opacity cmacs-imgedit--handle i))
            out))
    (message "%s" (string-join (nreverse out) "  "))))

;; --------------------------------------------------------------------------
;; Undo / save / zoom
;; --------------------------------------------------------------------------

(defun cmacs-imgedit-undo-cmd ()
  "Undo the last edit."
  (interactive)
  ;; NOTE: distinct from the `cmacs-imgedit-undo' C primitive.
  (if (cmacs-imgedit-undo cmacs-imgedit--handle)
      (cmacs-imgedit--render)
    (message "Nothing to undo")))

(defun cmacs-imgedit-redo-cmd ()
  "Redo the last undone edit."
  (interactive)
  (if (cmacs-imgedit-redo cmacs-imgedit--handle)
      (cmacs-imgedit--render)
    (message "Nothing to redo")))

(defvar cmacs-imgedit-after-save-functions nil
  "Abnormal hook run after saving, with the saved file path.
Buffer-local additions fire only for that editor buffer.  The 3D editor
uses this to reload a sprite/tilemap texture after \"Edit sprite image…\".")

(defun cmacs-imgedit-save-cmd (&optional path)
  "Save the document to PATH (prompting if needed)."
  (interactive)
  ;; NOTE: distinct from the `cmacs-imgedit-save' C primitive.
  (let ((p (expand-file-name (or path cmacs-imgedit--path
                                 (read-file-name "Save image to: ")))))
    (cmacs-imgedit-save cmacs-imgedit--handle p)
    (setq cmacs-imgedit--path p)
    (set-buffer-modified-p nil)
    (message "Wrote %s" p)
    (run-hook-with-args 'cmacs-imgedit-after-save-functions p)))

(defun cmacs-imgedit-zoom-in ()
  "Increase the zoom factor."
  (interactive)
  (setq cmacs-imgedit--zoom (1+ cmacs-imgedit--zoom))
  (cmacs-imgedit--render))

(defun cmacs-imgedit-zoom-out ()
  "Decrease the zoom factor (min 1)."
  (interactive)
  (setq cmacs-imgedit--zoom (max 1 (1- cmacs-imgedit--zoom)))
  (cmacs-imgedit--render))

;; --------------------------------------------------------------------------
;; Clipboard + screenshot
;; --------------------------------------------------------------------------

(defun cmacs-imgedit--gtk-clipboard-p ()
  "Non-nil when Emacs's own GTK clipboard is usable (pgtk session)."
  (and (fboundp 'cmacs-imgedit-clipboard-available-p)
       (cmacs-imgedit-clipboard-available-p)))

(defun cmacs-imgedit-copy-to-clipboard ()
  "Copy the flattened image to the system clipboard as PNG.

Backend order: gowl's own clipboard when gowl runs, else Emacs's
own in-process GTK clipboard (works identically under gowl, GNOME/Mutter,
KDE or X11 — no external tools), else `wl-copy'."
  (interactive)
  (let ((png (cmacs-imgedit-export-png-bytes cmacs-imgedit--handle)))
    (cond
     ;; gowl's own clipboard, offered as image/png (a one-form
     ;; `gowl-clipboard-snapshot' put on the clipboard).
     ((and (fboundp 'gowl-clipboard-restore)
           (fboundp 'gowl-running-p)
           (ignore-errors (gowl-running-p))
           (stringp png) (> (length png) 0))
      (gowl-clipboard-restore
       (list 'gowl-clipboard-snapshot nil (list (cons "image/png" png))))
      (message "Copied image to clipboard (gowl)"))
     ((cmacs-imgedit--gtk-clipboard-p)
      (cmacs-imgedit-clipboard-set-png png)
      (message "Copied image to clipboard (GTK)"))
     ((executable-find "wl-copy")
      (let ((tmp (make-temp-file "cmacs-imgedit-copy-" nil ".png"))
            (coding-system-for-write 'binary))
        (unwind-protect
            (progn
              (write-region png nil tmp nil 'silent)
              (unless (zerop (call-process "wl-copy" tmp nil nil
                                           "--type" "image/png"))
                (user-error "wl-copy failed (no Wayland session?)")))
          (delete-file tmp)))
      (message "Copied image to clipboard (wl-copy)"))
     (t (user-error "No image-clipboard backend (install wl-clipboard)")))))

(defun cmacs-imgedit--write-png-bytes (bytes dest)
  "Write unibyte PNG BYTES to DEST; non-nil when non-empty."
  (when (and (stringp bytes) (> (length bytes) 0))
    (let ((coding-system-for-write 'binary))
      (write-region bytes nil dest nil 'silent))
    t))

(defun cmacs-imgedit--read-clipboard-png (dest)
  "Write a clipboard image to DEST as PNG.  Return non-nil on success.

Tries each backend in turn: gowl's native image clipboard, Emacs's own
GTK clipboard (any compositor / X11), then `wl-paste'."
  (or
   ;; gowl native: the clipboard's image/png form, read from the
   ;; compositor (nil when it offers none, or Emacs owns it).
   (and (fboundp 'gowl-clipboard-get-data)
        (fboundp 'gowl-running-p)
        (ignore-errors (gowl-running-p))
        (cmacs-imgedit--write-png-bytes
         (ignore-errors (gowl-clipboard-get-data "image/png")) dest))
   ;; In-process GTK clipboard: portable across compositors.
   (and (cmacs-imgedit--gtk-clipboard-p)
        (cmacs-imgedit--write-png-bytes
         (ignore-errors (cmacs-imgedit-clipboard-get-png)) dest))
   ;; wl-clipboard fallback (--lrg / tty Wayland sessions).
   (and (executable-find "wl-paste")
        (progn
          (ignore-errors
            (call-process "wl-paste" nil (list :file dest) nil
                          "--type" "image/png"))
          (and (file-exists-p dest)
               (> (file-attribute-size (file-attributes dest)) 0))))))

(defun cmacs-imgedit--paste-png-file (png-file name)
  "Add PNG-FILE as a new layer named NAME, then re-render."
  (when (and (file-exists-p png-file)
             (> (file-attribute-size (file-attributes png-file)) 0))
    (cmacs-imgedit--with-document-edit
     (cmacs-imgedit-add-layer-from-file cmacs-imgedit--handle png-file name))
    t))

(defun cmacs-imgedit-paste-from-clipboard ()
  "Paste an image from the clipboard as a new layer."
  (interactive)
  (let ((tmp (make-temp-file "cmacs-imgedit-paste-" nil ".png")))
    (unwind-protect
        (unless (and (cmacs-imgedit--read-clipboard-png tmp)
                     (cmacs-imgedit--paste-png-file tmp "Pasted"))
          (user-error "No image on the clipboard"))
      (delete-file tmp))))

(defun cmacs-imgedit-paste-screenshot ()
  "Capture a screenshot (gowl) and add it as a new layer."
  (interactive)
  (unless (fboundp 'gowl-screenshot-monitor)
    (user-error "Screenshot needs the gowl compositor (emacs --gowl)"))
  (let ((shot (gowl-screenshot-monitor)))
    (unless shot
      (user-error "Screenshot failed"))
    (cmacs-imgedit-add-layer-rgba cmacs-imgedit--handle
                                  (nth 0 shot) (nth 1 shot) (nth 2 shot)
                                  "Screenshot")
    (cmacs-imgedit--render)
    (message "Pasted %dx%d screenshot" (nth 0 shot) (nth 1 shot))))

;;;###autoload
(defun cmacs-imgedit-from-clipboard ()
  "Open the image on the system clipboard in a new image editor buffer."
  (interactive)
  (unless (and (fboundp 'cmacs-imgedit-supported-p)
               (cmacs-imgedit-supported-p))
    (user-error "cmacs was not built with --with-cmacs-imgedit"))
  (let ((tmp (make-temp-file "cmacs-imgedit-clip-" nil ".png")))
    (unwind-protect
        (progn
          (unless (cmacs-imgedit--read-clipboard-png tmp)
            (user-error "No image on the clipboard"))
          (cmacs-imgedit-open-file tmp))
      (delete-file tmp))))

;;;###autoload
(defun cmacs-imgedit-from-screenshot ()
  "Capture a screenshot (gowl) and open it in a new image editor buffer."
  (interactive)
  (unless (and (fboundp 'cmacs-imgedit-supported-p)
               (cmacs-imgedit-supported-p))
    (user-error "cmacs was not built with --with-cmacs-imgedit"))
  (unless (fboundp 'gowl-screenshot-monitor)
    (user-error "Screenshot needs the gowl compositor (emacs --gowl)"))
  (let ((shot (gowl-screenshot-monitor)))
    (unless shot
      (user-error "Screenshot failed"))
    (let* ((w (nth 0 shot)) (h (nth 1 shot))
           (handle (cmacs-imgedit-new w h))
           (buffer (generate-new-buffer "*imgedit: screenshot*")))
      (cmacs-imgedit-add-layer-rgba handle w h (nth 2 shot) "Screenshot")
      (cmacs-imgedit--setup-buffer buffer handle nil))))

;; --------------------------------------------------------------------------
;; Side panels (tools palette + layers) — opened like the 3D editor's panels
;; --------------------------------------------------------------------------

(require 'button)

(defun cmacs-imgedit--color-hex (rgba)
  "Return a #rrggbb string for the RGBA list."
  (format "#%02x%02x%02x" (nth 0 rgba) (nth 1 rgba) (nth 2 rgba)))

(defun cmacs-imgedit--panel-act (canvas fn)
  "Run FN in the CANVAS buffer, then re-render + refresh panels."
  (when (buffer-live-p canvas)
    (with-current-buffer canvas
      (funcall fn)
      (cmacs-imgedit--render))))

(defun cmacs-imgedit--build-tools-panel (canvas)
  "Render the tools palette for CANVAS into the current (panel) buffer."
  (let ((inhibit-read-only t)
        (tool  (buffer-local-value 'cmacs-imgedit--tool canvas))
        (color (buffer-local-value 'cmacs-imgedit--color canvas))
        (brush (buffer-local-value 'cmacs-imgedit--brush-size canvas))
        (fill  (buffer-local-value 'cmacs-imgedit--shape-fill canvas)))
    (erase-buffer)
    (insert (propertize " Tools\n" 'face 'bold))
    (dolist (tc cmacs-imgedit-tools)
      (let ((sym (car tc)))
        (insert " ")
        (insert-text-button
         (format "%s %s" (if (eq sym tool) "●" "○") (cdr tc))
         'action (lambda (_)
                   (cmacs-imgedit--panel-act
                    canvas (lambda () (cmacs-imgedit-set-tool sym))))
         'follow-link t 'help-echo (format "Use the %s tool" (cdr tc)))
        (insert "\n")))
    (insert "\n ")
    (insert-text-button (format "Shapes: %s" (if fill "filled" "outline"))
                        'action (lambda (_)
                                  (cmacs-imgedit--panel-act
                                   canvas #'cmacs-imgedit-toggle-shape-fill))
                        'follow-link t)
    (insert "\n\n")
    (insert (propertize " Colour " 'face 'bold))
    (insert (propertize "      " 'face `(:background ,(cmacs-imgedit--color-hex color))))
    (insert (format " %s a=%d\n " (cmacs-imgedit--color-hex color) (nth 3 color)))
    (insert-text-button "Pick colour…"
                        'action (lambda (_)
                                  (cmacs-imgedit--panel-act
                                   canvas
                                   (lambda ()
                                     (call-interactively
                                      #'cmacs-imgedit-set-foreground-color))))
                        'follow-link t)
    (insert "\n ")
    (insert-text-button (format "Brush: %d px" brush)
                        'action (lambda (_)
                                  (cmacs-imgedit--panel-act
                                   canvas
                                   (lambda ()
                                     (call-interactively
                                      #'cmacs-imgedit-set-brush-size))))
                        'follow-link t)
    (insert "\n ")
    (insert-text-button (format "Text: %d px" cmacs-imgedit-text-size)
                        'action (lambda (_)
                                  (cmacs-imgedit--panel-act
                                   canvas
                                   (lambda ()
                                     (call-interactively
                                      #'cmacs-imgedit-set-text-size))))
                        'follow-link t)
    (insert "\n\n")
    (insert (propertize " Edit\n" 'face 'bold))
    (dolist (b '(("Undo" . cmacs-imgedit-undo-cmd)
                 ("Redo" . cmacs-imgedit-redo-cmd)
                 ("Fill layer" . cmacs-imgedit-fill-layer)
                 ("Paste screenshot" . cmacs-imgedit-paste-screenshot)
                 ("Copy → clipboard" . cmacs-imgedit-copy-to-clipboard)
                 ("Save…" . cmacs-imgedit-save-cmd)))
      (let ((cmd (cdr b)))
        (insert " ")
        (insert-text-button (car b)
                            'action (lambda (_)
                                      (cmacs-imgedit--panel-act
                                       canvas (lambda () (call-interactively cmd))))
                            'follow-link t)
        (insert "\n")))))

(defun cmacs-imgedit--build-layers-panel (canvas)
  "Render the layers list for CANVAS into the current (panel) buffer."
  (let* ((inhibit-read-only t)
         (h (buffer-local-value 'cmacs-imgedit--handle canvas))
         (n (cmacs-imgedit-n-layers h))
         (active (cmacs-imgedit-active-layer h)))
    (erase-buffer)
    (insert (propertize " Layers\n" 'face 'bold))
    ;; Top layer first (like real editors).
    (cl-loop for i from (1- n) downto 0 do
      (let ((idx i))
        (insert " ")
        (insert-text-button
         (format "%s%s %-10s o=%.2f"
                 (if (= idx active) "▶" " ")
                 (if (cmacs-imgedit-layer-visible-p h idx) "◉" "○")
                 (cmacs-imgedit-layer-name h idx)
                 (cmacs-imgedit-layer-opacity h idx))
         'action (lambda (_)
                   (cmacs-imgedit--panel-act
                    canvas (lambda () (cmacs-imgedit-set-active-layer h idx))))
         'follow-link t
         'help-echo "mouse-1: select this layer  mouse-3: layer menu"
         'keymap cmacs-imgedit--panel-row-map
         'cmacs-imgedit-layer idx)
        (insert " ")
        (insert-text-button "[v]"
                            'action (lambda (_)
                                      (cmacs-imgedit--panel-act
                                       canvas
                                       (lambda ()
                                         (cmacs-imgedit-set-active-layer h idx)
                                         (cmacs-imgedit-toggle-layer-visible))))
                            'follow-link t 'help-echo "Toggle visibility"
                            'keymap cmacs-imgedit--panel-row-map
                            'cmacs-imgedit-layer idx)
        (insert "\n")))
    (insert "\n")
    (dolist (b '(("+ Add layer" . cmacs-imgedit-add-layer-cmd)
                 ("- Remove" . cmacs-imgedit-remove-active-layer)
                 ("Opacity…" . cmacs-imgedit-set-layer-opacity-cmd)))
      (let ((cmd (cdr b)))
        (insert " ")
        (insert-text-button (car b)
                            'action (lambda (_)
                                      (cmacs-imgedit--panel-act
                                       canvas (lambda () (call-interactively cmd))))
                            'follow-link t)
        (insert "\n")))))

(defun cmacs-imgedit--refresh-panels ()
  "Rebuild the side panels from the current canvas buffer's state."
  (let ((canvas (current-buffer)))
    (when (buffer-live-p cmacs-imgedit--tools-panel)
      (with-current-buffer cmacs-imgedit--tools-panel
        (cmacs-imgedit--build-tools-panel canvas)
        (cmacs-imgedit--claim-panel-mouse-3)))
    (when (buffer-live-p cmacs-imgedit--layers-panel)
      (with-current-buffer cmacs-imgedit--layers-panel
        (cmacs-imgedit--build-layers-panel canvas)
        (cmacs-imgedit--claim-panel-mouse-3)))))

(defun cmacs-imgedit--open-panels ()
  "Create + display the tools and layers side windows for this canvas."
  (let* ((canvas (current-buffer))
         (tbuf (get-buffer-create (format "*imgedit-tools[%s]*"
                                          (buffer-name canvas))))
         (lbuf (get-buffer-create (format "*imgedit-layers[%s]*"
                                          (buffer-name canvas)))))
    (setq cmacs-imgedit--tools-panel tbuf
          cmacs-imgedit--layers-panel lbuf)
    (dolist (b (list tbuf lbuf))
      (with-current-buffer b
        (unless (derived-mode-p 'special-mode) (special-mode))
        (setq-local cmacs-imgedit--canvas-buffer canvas)
        (setq-local cursor-type nil)
        (cmacs-media-menu-install-context-function
         #'cmacs-imgedit--context-menu-function)))
    (cmacs-imgedit--refresh-panels)
    (display-buffer-in-side-window tbuf '((side . left) (window-width . 22)
                                          (slot . 0)))
    (display-buffer-in-side-window lbuf '((side . right) (window-width . 30)
                                          (slot . 0)))))

;; --------------------------------------------------------------------------
;; Adjustments / filters / transforms (menu and key targets)
;; --------------------------------------------------------------------------

;; ── Adjustments / filters / flip (active layer, one undo step) ──────────

(defmacro cmacs-imgedit--with-edit (&rest body)
  "Push an undo snapshot, run BODY, then re-render."
  `(when cmacs-imgedit--handle
     (cmacs-imgedit-push-undo cmacs-imgedit--handle)
     ,@body
     (cmacs-imgedit--render)))

(defun cmacs-imgedit-flip-horizontal ()
  "Flip the whole image left-to-right."
  (interactive)
  (cmacs-imgedit--with-document-edit
   (cmacs-imgedit-flip cmacs-imgedit--handle t)))

(defun cmacs-imgedit-flip-vertical ()
  "Flip the whole image top-to-bottom."
  (interactive)
  (cmacs-imgedit--with-document-edit
   (cmacs-imgedit-flip cmacs-imgedit--handle nil)))

(defun cmacs-imgedit-adjust-brightness (amount)
  "Adjust active-layer brightness by AMOUNT (-255..255)."
  (interactive (list (read-number "Brightness (-255..255): " 20)))
  (cmacs-imgedit--with-edit
   (cmacs-imgedit-brightness cmacs-imgedit--handle amount)))

(defun cmacs-imgedit-adjust-contrast (amount)
  "Adjust active-layer contrast by AMOUNT (-100..100)."
  (interactive (list (read-number "Contrast (-100..100): " 20)))
  (cmacs-imgedit--with-edit
   (cmacs-imgedit-contrast cmacs-imgedit--handle amount)))

(defun cmacs-imgedit-invert-colors ()
  "Invert the active layer's colours."
  (interactive)
  (cmacs-imgedit--with-edit (cmacs-imgedit-invert cmacs-imgedit--handle)))

(defun cmacs-imgedit-desaturate ()
  "Desaturate the active layer to grayscale."
  (interactive)
  (cmacs-imgedit--with-edit (cmacs-imgedit-grayscale cmacs-imgedit--handle)))

(defun cmacs-imgedit-tint-layer (color)
  "Multiply the active layer by tint COLOR."
  (interactive (list (read-color "Tint colour: ")))
  (let ((rgb (color-values color)))
    (cmacs-imgedit--with-edit
     (cmacs-imgedit-tint cmacs-imgedit--handle
                         (/ (nth 0 rgb) 256) (/ (nth 1 rgb) 256)
                         (/ (nth 2 rgb) 256) 255))))

(defun cmacs-imgedit-blur-layer (radius)
  "Box-blur the active layer by RADIUS pixels."
  (interactive (list (read-number "Blur radius: " 2)))
  (cmacs-imgedit--with-edit (cmacs-imgedit-blur cmacs-imgedit--handle radius)))

(defun cmacs-imgedit-gaussian-blur-layer (radius &optional sigma)
  "Gaussian-blur the active layer by RADIUS pixels (SIGMA: RADIUS / 2).
Smoother than the box blur of `cmacs-imgedit-blur-layer': no square
artefacts around bright spots."
  (interactive (list (read-number "Gaussian radius: " 4)
                     (and current-prefix-arg (read-number "Sigma: " 2.0))))
  (cmacs-imgedit--with-edit
   (cmacs-imgedit-gaussian-blur cmacs-imgedit--handle radius sigma)))

(defun cmacs-imgedit-bloom-layer ()
  "Apply a bloom glow to the active layer."
  (interactive)
  (cmacs-imgedit--with-edit (cmacs-imgedit-bloom cmacs-imgedit--handle)))

(defun cmacs-imgedit-noise-layer (amplitude &optional kind frequency seed)
  "Overlay noise of AMPLITUDE on the active layer.
KIND is `value' (the default), `simplex' or `fbm' (fractal simplex);
FREQUENCY scales it (1: features about 16 px across for simplex and
fBm) and SEED picks the pattern.  Interactively a prefix argument asks
for KIND, FREQUENCY and SEED."
  (interactive
   (let ((amp (read-number "Noise amplitude (0..1): " 0.2)))
     (if current-prefix-arg
         (list amp
               (intern (completing-read "Noise: " '("value" "simplex" "fbm")
                                        nil t nil nil "fbm"))
               (read-number "Frequency: " 1.0)
               (read-number "Seed: " 1))
       (list amp))))
  (cmacs-imgedit--with-edit
   (cmacs-imgedit-noise cmacs-imgedit--handle amplitude (or frequency 1.0)
                        (or seed 1) kind)))

(defun cmacs-imgedit-threshold-layer (level)
  "Threshold the active layer to black/white at LEVEL."
  (interactive (list (read-number "Threshold (0..255): " 128)))
  (cmacs-imgedit--with-edit (cmacs-imgedit-threshold cmacs-imgedit--handle level)))

(defun cmacs-imgedit-posterize-layer (levels)
  "Reduce the active layer to LEVELS colours per channel."
  (interactive (list (read-number "Levels per channel: " 4)))
  (cmacs-imgedit--with-edit (cmacs-imgedit-posterize cmacs-imgedit--handle levels)))

(defun cmacs-imgedit-pixelate-layer (size)
  "Pixelate the active layer into SIZE-pixel blocks."
  (interactive (list (read-number "Block size: " 8)))
  (cmacs-imgedit--with-edit (cmacs-imgedit-pixelate cmacs-imgedit--handle size)))

(defun cmacs-imgedit-sharpen-layer ()
  "Sharpen the active layer."
  (interactive)
  (cmacs-imgedit--with-edit (cmacs-imgedit-sharpen cmacs-imgedit--handle)))

(defun cmacs-imgedit-edge-detect-layer ()
  "Edge-detect the active layer."
  (interactive)
  (cmacs-imgedit--with-edit (cmacs-imgedit-edge-detect cmacs-imgedit--handle)))

(defun cmacs-imgedit-emboss-layer ()
  "Emboss the active layer."
  (interactive)
  (cmacs-imgedit--with-edit (cmacs-imgedit-emboss cmacs-imgedit--handle)))

(defun cmacs-imgedit-adjust-saturation (factor)
  "Scale active-layer saturation by FACTOR."
  (interactive (list (read-number "Saturation (0..2): " 1.5)))
  (cmacs-imgedit--with-edit (cmacs-imgedit-saturation cmacs-imgedit--handle factor)))

(defun cmacs-imgedit-export-gif-file (file delay)
  "Export the layer stack as an animated GIF to FILE (DELAY centiseconds/frame)."
  (interactive (list (read-file-name "Export GIF: " nil "anim.gif")
                     (read-number "Delay (centiseconds/frame): " 10)))
  (cmacs-imgedit-export-gif cmacs-imgedit--handle (expand-file-name file) delay)
  (message "Wrote %s" file))

;; ── Vector: SVG import + Bézier curve ──

(defun cmacs-imgedit-import-svg-file (file dpi)
  "Render an SVG FILE onto the active layer at DPI."
  (interactive (list (read-file-name "Import SVG: " nil nil t)
                     (read-number "DPI: " 96)))
  (cmacs-imgedit--with-edit
   (cmacs-imgedit-import-svg cmacs-imgedit--handle (expand-file-name file) dpi)))

(defun cmacs-imgedit-draw-bezier-cmd (x0 y0 x1 y1 x2 y2 x3 y3)
  "Draw a cubic Bézier through (X0 Y0) (X1 Y1) (X2 Y2) (X3 Y3)."
  (interactive
   (list (read-number "Start x: ") (read-number "Start y: ")
         (read-number "Ctrl1 x: ") (read-number "Ctrl1 y: ")
         (read-number "Ctrl2 x: ") (read-number "Ctrl2 y: ")
         (read-number "End x: ") (read-number "End y: ")))
  (cmacs-imgedit--apply-color)
  (cmacs-imgedit--with-edit
   (cmacs-imgedit-bezier cmacs-imgedit--handle (cons x0 y0) (cons x1 y1)
                         (cons x2 y2) (cons x3 y3) cmacs-imgedit--brush-size)))

;; ── Geometric transforms + gradient ────────────────────────────────────

(defun cmacs-imgedit--filter-arg (filter)
  "The NEAREST argument of `cmacs-imgedit-resize' for FILTER."
  (pcase filter
    ('bilinear nil)
    ('nearest t)
    (_ filter)))

(defun cmacs-imgedit--small-document-p (handle)
  "Non-nil when HANDLE's document is 128 px or less on BOTH sides.
Such a document is pixel art, which resizes nearest-neighbour by
default.  Width alone is not enough: a 64 x 1000 strip is not a
sprite."
  (and (<= (cmacs-imgedit-width handle) 128)
       (<= (cmacs-imgedit-height handle) 128)))

(defun cmacs-imgedit-resize-image (width height &optional filter)
  "Resize the whole document to WIDTH x HEIGHT with FILTER.
FILTER is a symbol of `cmacs-imgedit-resize-filter' (that option when
nil, except that a document 128 px or less on both sides keeps hard
pixels with `nearest').  Interactively a prefix argument asks for the filter."
  (interactive
   (list (read-number "New width: " (cmacs-imgedit-width
                                     cmacs-imgedit--handle))
         (read-number "New height: " (cmacs-imgedit-height
                                      cmacs-imgedit--handle))
         (and current-prefix-arg
              (intern (completing-read
                       "Filter: " '("lanczos3" "mitchell" "box" "bilinear"
                                    "nearest")
                       nil t nil nil
                       (symbol-name cmacs-imgedit-resize-filter))))))
  (let ((filter (or filter
                    (if (cmacs-imgedit--small-document-p cmacs-imgedit--handle)
                        'nearest
                      cmacs-imgedit-resize-filter))))
    (cmacs-imgedit--with-document-edit
     (cmacs-imgedit-resize cmacs-imgedit--handle width height
                           (cmacs-imgedit--filter-arg filter))))
  (cmacs-imgedit--maybe-refit))

(defun cmacs-imgedit-crop-image (x y width height)
  "Crop the whole document to rectangle X Y WIDTH HEIGHT."
  (interactive
   (list (read-number "Crop x: " 0) (read-number "Crop y: " 0)
         (read-number "Crop width: " (cmacs-imgedit-width cmacs-imgedit--handle))
         (read-number "Crop height: " (cmacs-imgedit-height
                                       cmacs-imgedit--handle))))
  (cmacs-imgedit--with-document-edit
   (cmacs-imgedit-crop cmacs-imgedit--handle x y width height))
  (cmacs-imgedit--maybe-refit))

(defun cmacs-imgedit-rotate-cw ()
  "Rotate the whole document 90 degrees clockwise."
  (interactive)
  (cmacs-imgedit--with-document-edit
   (cmacs-imgedit-rotate cmacs-imgedit--handle t))
  (cmacs-imgedit--maybe-refit))

(defun cmacs-imgedit-rotate-ccw ()
  "Rotate the whole document 90 degrees counter-clockwise."
  (interactive)
  (cmacs-imgedit--with-document-edit
   (cmacs-imgedit-rotate cmacs-imgedit--handle nil))
  (cmacs-imgedit--maybe-refit))

(defun cmacs-imgedit--maybe-refit ()
  "Re-fit the viewport after a document-size change (live mode)."
  (when cmacs-imgedit--live
    (ignore-errors (cmacs-libregnum-image-fit (current-buffer)))))

(defun cmacs-imgedit-gradient-fill (a b radial)
  "Fill the active layer with a gradient from colour A to B (RADIAL if set)."
  (interactive
   (list (read-color "From colour: ") (read-color "To colour: ")
         (y-or-n-p "Radial? ")))
  (let ((ca (color-values a)) (cb (color-values b)))
    (cmacs-imgedit--with-edit
     (cmacs-imgedit-gradient
      cmacs-imgedit--handle
      (list (/ (nth 0 ca) 256) (/ (nth 1 ca) 256) (/ (nth 2 ca) 256) 255)
      (list (/ (nth 0 cb) 256) (/ (nth 1 cb) 256) (/ (nth 2 cb) 256) 255)
      radial))))

;; ── Layer operations (expose the existing model DEFUNs) ─────────────────

(defun cmacs-imgedit--active ()
  "Index of the active layer."
  (cmacs-imgedit-active-layer cmacs-imgedit--handle))

(defun cmacs-imgedit-move-layer-up ()
  "Move the active layer up one (towards the top of the stack)."
  (interactive)
  (let* ((i (cmacs-imgedit--active))
         (n (cmacs-imgedit-n-layers cmacs-imgedit--handle)))
    (when (< (1+ i) n)
      (cmacs-imgedit--with-document-edit
       (cmacs-imgedit-move-layer cmacs-imgedit--handle i (1+ i))
       (cmacs-imgedit-set-active-layer cmacs-imgedit--handle (1+ i))))))

(defun cmacs-imgedit-move-layer-down ()
  "Move the active layer down one (towards the bottom)."
  (interactive)
  (let ((i (cmacs-imgedit--active)))
    (when (> i 0)
      (cmacs-imgedit--with-document-edit
       (cmacs-imgedit-move-layer cmacs-imgedit--handle i (1- i))
       (cmacs-imgedit-set-active-layer cmacs-imgedit--handle (1- i))))))

(defun cmacs-imgedit-rename-layer (name)
  "Rename the active layer to NAME."
  (interactive (list (read-string "Layer name: ")))
  (cmacs-imgedit-set-layer-name cmacs-imgedit--handle (cmacs-imgedit--active)
                                name)
  (cmacs-imgedit--render))

(defun cmacs-imgedit-duplicate-active-layer ()
  "Duplicate the active layer and select the copy."
  (interactive)
  (cmacs-imgedit-push-document-undo cmacs-imgedit--handle)
  (let ((idx (cmacs-imgedit-duplicate-layer cmacs-imgedit--handle
                                            (cmacs-imgedit--active))))
    (when (>= idx 0)
      (cmacs-imgedit-set-active-layer cmacs-imgedit--handle idx))
    (cmacs-imgedit--render)))

(defun cmacs-imgedit-toggle-layer-lock ()
  "Toggle the lock on the active layer."
  (interactive)
  (let ((i (cmacs-imgedit--active)))
    (cmacs-imgedit-set-layer-locked
     cmacs-imgedit--handle i
     (not (cmacs-imgedit-layer-locked-p cmacs-imgedit--handle i)))
    (message "Layer %d %s" i
             (if (cmacs-imgedit-layer-locked-p cmacs-imgedit--handle i)
                 "locked" "unlocked"))
    (cmacs-imgedit--render)))

(defconst cmacs-imgedit--blend-modes
  '(("Replace" . 0) ("Normal" . 1) ("Add" . 2) ("Multiply" . 3)
    ("Subtract" . 4) ("Screen" . 5) ("Overlay" . 6) ("Soft light" . 7)
    ("Color dodge" . 8) ("Color burn" . 9) ("Darken" . 10)
    ("Lighten" . 11) ("Hard light" . 12) ("Difference" . 13)
    ("Exclusion" . 14) ("Divide" . 15) ("Hue" . 16) ("Saturation" . 17)
    ("Color" . 18) ("Luminosity" . 19))
  "Layer blend-mode names to codes.
0-4 are GrlImageBlendMode, the rest LrgImageLayerBlend.")

(defun cmacs-imgedit-blend-mode-name (mode)
  "The name of blend MODE as the tools spell it, such as \"soft-light\"."
  (let ((name (car (rassq mode cmacs-imgedit--blend-modes))))
    (and name (string-replace " " "-" (downcase name)))))

(defun cmacs-imgedit-blend-mode-code (name)
  "The code of the blend mode NAME (\"soft-light\"), or nil."
  (let ((case-fold-search t))
    (cl-loop for (label . code) in cmacs-imgedit--blend-modes
             when (string-equal-ignore-case
                   (string-replace " " "-" label)
                   (string-replace " " "-" name))
             return code)))

(defun cmacs-imgedit-set-layer-blend-mode (mode)
  "Set the active layer's blend MODE (completing-read)."
  (interactive
   (list (cdr (assoc (completing-read "Blend mode: "
                                      cmacs-imgedit--blend-modes nil t)
                     cmacs-imgedit--blend-modes))))
  (cmacs-imgedit--with-document-edit
   (cmacs-imgedit-set-layer-blend cmacs-imgedit--handle
                                  (cmacs-imgedit--active) mode)))

(defun cmacs-imgedit-toggle-blend-over-clear ()
  "Choose what blend modes do where nothing lies below a layer.
Off, a layer with a mode such as multiply only changes the colours under
it and shows nothing over transparency.  On, it shows as with the normal
mode there, as in Photoshop and Aseprite."
  (interactive)
  (let ((on (not (cmacs-imgedit-blend-over-clear-p cmacs-imgedit--handle))))
    (cmacs-imgedit--with-document-edit
     (cmacs-imgedit-set-blend-over-clear cmacs-imgedit--handle on))
    (message "Blend modes over transparency: %s"
             (if on "shown" "nothing shown"))))

(defun cmacs-imgedit--update-marquee ()
  "Show the selection bbox as a viewport marquee (live mode)."
  (when cmacs-imgedit--live
    (let ((bb (cmacs-imgedit-selection-bbox cmacs-imgedit--handle)))
      (ignore-errors
        (if bb
            (apply #'cmacs-libregnum-image-set-marquee (current-buffer) t bb)
          (cmacs-libregnum-image-set-marquee (current-buffer) nil))))))

(defun cmacs-imgedit-select-all-cmd ()
  "Select the whole canvas."
  (interactive)
  (cmacs-imgedit-select-all cmacs-imgedit--handle)
  (cmacs-imgedit--update-marquee) (cmacs-imgedit--render))

(defun cmacs-imgedit-deselect ()
  "Clear the selection."
  (interactive)
  (cmacs-imgedit-select-none cmacs-imgedit--handle)
  (cmacs-imgedit--update-marquee) (cmacs-imgedit--render))

(defun cmacs-imgedit-invert-selection ()
  "Invert the selection."
  (interactive)
  (cmacs-imgedit-select-invert cmacs-imgedit--handle)
  (cmacs-imgedit--update-marquee) (cmacs-imgedit--render))

(defun cmacs-imgedit-fill-selection ()
  "Fill the selection (or whole layer) with the foreground colour."
  (interactive)
  (cmacs-imgedit--with-edit
   (apply #'cmacs-imgedit-selection-fill cmacs-imgedit--handle
          cmacs-imgedit--color)))

(defun cmacs-imgedit-delete-selection ()
  "Clear the selected pixels (make them transparent)."
  (interactive)
  (cmacs-imgedit--with-edit
   (cmacs-imgedit-selection-fill cmacs-imgedit--handle 0 0 0 0)))

(defun cmacs-imgedit-crop-to-selection ()
  "Crop the document to the selection bounding box."
  (interactive)
  (cmacs-imgedit--with-document-edit
   (cmacs-imgedit-selection-crop cmacs-imgedit--handle))
  (cmacs-imgedit--update-marquee) (cmacs-imgedit--maybe-refit))

(defun cmacs-imgedit-magic-wand-select (x y)
  "Magic-wand select the region at doc pixel (X Y)."
  (interactive (list (read-number "X: ") (read-number "Y: ")))
  (cmacs-imgedit-select-wand cmacs-imgedit--handle x y 24)
  (cmacs-imgedit--update-marquee) (cmacs-imgedit--render))

(defun cmacs-imgedit-show-histogram (channel)
  "Show a histogram of the image (CHANNEL: luma/red/green/blue)."
  (interactive
   (list (cdr (assoc (completing-read "Channel: "
                                      '("luma" "red" "green" "blue") nil t "luma")
                     '(("luma" . 0) ("red" . 1) ("green" . 2) ("blue" . 3))))))
  (let* ((bins (cmacs-imgedit-histogram cmacs-imgedit--handle channel))
         (maxv (max 1 (apply #'max (append bins nil))))
         (w 256) (hh 100)
         (hg (cmacs-imgedit-new w hh)))
    (cmacs-imgedit-fill hg 20 20 24 255)
    (cmacs-imgedit-set-color hg 200 200 210 255)
    (dotimes (x w)
      (let ((bh (round (* hh (/ (float (aref bins x)) maxv)))))
        (when (> bh 0)
          (cmacs-imgedit-draw-rect hg x (- hh bh) 1 bh t 1))))
    (let ((png (cmacs-imgedit-export-png-bytes hg)))
      (cmacs-imgedit-free hg)
      (with-current-buffer (get-buffer-create "*imgedit histogram*")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert-image (create-image png 'png t :scale 2))
          (special-mode))
        (display-buffer (current-buffer))))))


(defun cmacs-imgedit-slice-to-frames (cols rows)
  "Slice the image into COLS x ROWS frame layers (sprite mode)."
  (interactive (list (read-number "Columns: " 4) (read-number "Rows: " 4)))
  (cmacs-imgedit--with-document-edit
   (cmacs-imgedit-slice-grid cmacs-imgedit--handle cols rows))
  (cmacs-imgedit--maybe-refit)
  (message "Sliced into %d frames" (* cols rows)))

(defvar-local cmacs-imgedit--onion nil "Onion-skin display state.")
(defun cmacs-imgedit-toggle-onion-skin ()
  "Toggle onion-skin (active frame solid, neighbours ghosted)."
  (interactive)
  (setq cmacs-imgedit--onion (not cmacs-imgedit--onion))
  (cmacs-imgedit-onion-skin cmacs-imgedit--handle cmacs-imgedit--onion 0.3 0.3)
  (cmacs-imgedit--render)
  (message "Onion-skin %s" (if cmacs-imgedit--onion "on" "off")))

(defun cmacs-imgedit-export-indexed (file colors)
  "Export a colour-reduced (COLORS) PNG to FILE."
  (interactive (list (read-file-name "Export indexed PNG: " nil "indexed.png")
                     (read-number "Max colours: " 16)))
  (cmacs-imgedit-export-indexed-png cmacs-imgedit--handle
                                    (expand-file-name file) colors)
  (message "Wrote %s (<=%d colours)" file colors))

(defun cmacs-imgedit-show-palette (colors)
  "Show the image's dominant COLORS palette; click a swatch to pick it."
  (interactive (list (read-number "Palette size: " 16)))
  (let ((pal (cmacs-imgedit-palette cmacs-imgedit--handle colors))
        (src (current-buffer)))
    (with-current-buffer (get-buffer-create "*imgedit palette*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (dolist (c pal)
          (let ((sw (propertize "   "
                     'face (list :background
                                 (format "#%02x%02x%02x"
                                         (nth 0 c) (nth 1 c) (nth 2 c)))
                     'mouse-face 'highlight
                     'help-echo (format "RGB %d %d %d" (nth 0 c) (nth 1 c) (nth 2 c))
                     'keymap (let ((m (make-sparse-keymap)) (col c) (b src))
                               (define-key m [mouse-1]
                                 (lambda () (interactive)
                                   (with-current-buffer b
                                     (apply #'cmacs-imgedit-set-color
                                            cmacs-imgedit--handle
                                            (append col '(255))))
                                   (message "Picked RGB %S" col)))
                               m))))
            (insert sw (format " %3d %3d %3d\n" (nth 0 c) (nth 1 c) (nth 2 c)))))
        (special-mode))
      (display-buffer (current-buffer)))))


;; ── Layer operations the menu needs beyond the layer commands above ────

(defcustom cmacs-imgedit-confirm-layer-delete t
  "Ask before deleting a layer from the right-click menu.
Undo brings a deleted layer back."
  :type 'boolean)

(defcustom cmacs-imgedit-menu-hit-test-max-layers 32
  "Most layers the right-click menu hit-tests to find the layer clicked.

Finding the layer under the pointer flattens the document once per
layer, from the top down, until one has a non-transparent pixel there.
Past this many layers the menu stops guessing and offers the active
layer instead, so a right-click never stalls on a huge stack."
  :type 'integer)

(defun cmacs-imgedit--layer-at (handle x y)
  "Index of the topmost visible layer of HANDLE painted at (X Y), or nil.

The model composites only the whole stack, so each candidate is shown
alone in turn -- with normal blending at full opacity, since a Multiply
layer composited over nothing comes out transparent -- and the flattened
pixel read back.  Every layer's visibility, blend mode and opacity are
restored afterwards whatever happens.  A layer counts as painted there
when that pixel's alpha is non-zero; a layer whose own opacity is 0 is
skipped."
  (let ((n (cmacs-imgedit-n-layers handle)))
    (when (and (integerp x) (integerp y)
               (<= n cmacs-imgedit-menu-hit-test-max-layers))
      (let ((vis (mapcar (lambda (i) (cmacs-imgedit-layer-visible-p handle i))
                         (number-sequence 0 (1- n))))
            (found nil))
        (unwind-protect
            (progn
              (dotimes (i n) (cmacs-imgedit-set-layer-visible handle i nil))
              (let ((i (1- n)))
                (while (and (>= i 0) (not found))
                  (when (and (nth i vis)
                             (> (cmacs-imgedit-layer-opacity handle i) 0.0))
                    (let ((blend (cmacs-imgedit-layer-blend handle i))
                          (opacity (cmacs-imgedit-layer-opacity handle i)))
                      (unwind-protect
                          (progn
                            (cmacs-imgedit-set-layer-blend handle i 1)
                            (cmacs-imgedit-set-layer-opacity handle i 1.0)
                            (cmacs-imgedit-set-layer-visible handle i t)
                            (let ((px (cmacs-imgedit-pixel-at handle x y)))
                              (when (and px (> (nth 3 px) 0))
                                (setq found i))))
                        (cmacs-imgedit-set-layer-blend handle i blend)
                        (cmacs-imgedit-set-layer-opacity handle i opacity)
                        (cmacs-imgedit-set-layer-visible handle i nil))))
                  (setq i (1- i)))))
          (let ((i 0))
            (dolist (v vis)
              (cmacs-imgedit-set-layer-visible handle i (and v t))
              (setq i (1+ i)))))
        found))))

(defun cmacs-imgedit-delete-layer (&optional index)
  "Delete layer INDEX (default: the active layer), asking first.
See `cmacs-imgedit-confirm-layer-delete'.  The last layer is kept."
  (interactive)
  (let* ((h cmacs-imgedit--handle)
         (i (or index (cmacs-imgedit-active-layer h))))
    (cond
     ((<= (cmacs-imgedit-n-layers h) 1)
      (user-error "imgedit: cannot delete the only layer"))
     ((or (not cmacs-imgedit-confirm-layer-delete)
          (yes-or-no-p (format "Delete layer %d \"%s\"? "
                               i (cmacs-imgedit-layer-name h i))))
      (cmacs-imgedit--with-document-edit
       (cmacs-imgedit-remove-layer h i))
      (message "Deleted layer %d" i)))))

(defun cmacs-imgedit-merge-layer-down (&optional index)
  "Merge layer INDEX (default: the active layer) into the layer below.

The two layers are composited exactly as they show -- each layer's own
opacity, blend mode, offset and visibility -- into one new layer that
takes the lower layer's place and name, with normal blending at full
opacity.  The model has no merge primitive, so this flattens just the
pair (every other layer hidden for the moment), loads the result back as
a layer, and removes the two originals.  It is one undo step."
  (interactive)
  (let* ((h cmacs-imgedit--handle)
         (i (or index (cmacs-imgedit-active-layer h)))
         (n (cmacs-imgedit-n-layers h)))
    (when (<= i 0)
      (user-error "imgedit: there is no layer below layer %d" i))
    (when (or (cmacs-imgedit-layer-locked-p h i)
              (cmacs-imgedit-layer-locked-p h (1- i)))
      (user-error "imgedit: unlock both layers before merging"))
    (let ((vis (mapcar (lambda (k) (cmacs-imgedit-layer-visible-p h k))
                       (number-sequence 0 (1- n))))
          (name (cmacs-imgedit-layer-name h (1- i)))
          (file (make-temp-file "cmacs-imgedit-merge" nil ".png"))
          (png nil))
      (cmacs-imgedit-push-document-undo h)
      (unwind-protect
          (progn
            ;; 1. Flatten only the pair, each still honouring its own
            ;;    visibility.
            (dotimes (k n)
              (cmacs-imgedit-set-layer-visible
               h k (and (memq k (list i (1- i))) (nth k vis) t)))
            (setq png (cmacs-imgedit-export-png-bytes h))
            ;; 2. Put every layer's visibility back before the stack moves.
            (let ((k 0))
              (dolist (v vis)
                (cmacs-imgedit-set-layer-visible h k (and v t))
                (setq k (1+ k))))
            ;; 3. The pair becomes one layer in the lower one's slot.
            (let ((coding-system-for-write 'binary))
              (with-temp-file file
                (set-buffer-multibyte nil)
                (insert png)))
            (let ((new (cmacs-imgedit-add-layer-from-file h file name)))
              (cmacs-imgedit-remove-layer h i)
              (cmacs-imgedit-remove-layer h (1- i))
              ;; The new layer was appended on top: N + 1 - 2 = N - 1.
              (ignore new)
              (cmacs-imgedit-move-layer h (- n 2) (1- i))
              (cmacs-imgedit-set-active-layer h (1- i))))
        (ignore-errors (delete-file file))))
    (cmacs-imgedit--render)
    (message "Merged layer %d down" i)))

;; --------------------------------------------------------------------------
;; Right-click context menu (GTK under pgtk, in-engine under --lrg)
;; --------------------------------------------------------------------------
;;
;; The menu is a function of the click context, built by
;; cmacs-media-menu.el.  Every section below is an ordinary member of
;; `cmacs-imgedit-context-menu-functions'; other code -- the AI layer in
;; cmacs-imgedit-ai.el, a user's init -- adds items with `add-hook' in
;; exactly the same way.

(defvar cmacs-imgedit-context-menu-functions
  '(cmacs-imgedit-menu-layer-items
    cmacs-imgedit-menu-edit-items
    cmacs-imgedit-menu-tool-items
    cmacs-imgedit-menu-image-items
    cmacs-imgedit-menu-file-items)
  "Functions that contribute items to the imgedit right-click menu.

Each is called with the click CONTEXT, a plist:

  :editor    the symbol `imgedit'
  :buffer    the editor (canvas) buffer
  :handle    its document handle
  :x :y      the document pixel clicked, or nil (keyboard, panels)
  :layer     the layer the menu is about: the one painted under the
             pointer, the panel row clicked, or the active layer
  :layer-hit non-nil when :layer was found under the pointer
  :selection the selection bounding box (X Y W H), or nil
  :source    `canvas', `viewport', `layers-panel' or `keyboard'

and returns a list of menu items in the shape `cmacs-media-menu.el'
documents (`:label' + `:command'/`:action'/`:items', `:enable',
`:visible', `:id'/`:in').  Items are shown in hook order; use `add-hook'
with a depth to place new ones, and `:in' with one of the submenu ids
below to extend an existing submenu:

  tools  edit  select  transform  adjust  filter  draw  sprite  file")

(defvar cmacs-imgedit-menu-opacity-steps '(0.25 0.5 0.75 1.0)
  "Opacity presets offered in the layer menu's Opacity submenu.")

(defvar cmacs-imgedit-menu-brush-sizes '(1 2 4 8 16 32)
  "Brush sizes offered in the Tools menu's Brush size submenu.")

(defun cmacs-imgedit-menu-context (&optional x y source layer)
  "Build the click context for the current editor buffer.
X Y is the document pixel clicked (nil when the menu was opened from the
keyboard or a panel); SOURCE says where; LAYER, when given, is the layer
the menu is about -- otherwise the one painted at X Y, else the active
layer.  See `cmacs-imgedit-context-menu-functions'."
  (let* ((h cmacs-imgedit--handle)
         (hit (and (null layer) (cmacs-imgedit--layer-at h x y))))
    (list :editor 'imgedit
          :buffer (current-buffer)
          :handle h
          :x x :y y
          :source (or source 'canvas)
          :layer (or layer hit (cmacs-imgedit-active-layer h))
          :layer-hit (and (or layer hit) t)
          :selection (cmacs-imgedit-selection-bbox h))))

(defun cmacs-imgedit--menu-on-layer (ctx fn)
  "Make CTX's layer active, then call FN (a command or a function)."
  (cmacs-imgedit-set-active-layer (plist-get ctx :handle)
                                  (plist-get ctx :layer))
  (if (commandp fn) (call-interactively fn) (funcall fn)))

(defun cmacs-imgedit--menu-layer-action (fn)
  "A menu :action running FN with the clicked layer made active."
  (lambda (ctx) (cmacs-imgedit--menu-on-layer ctx fn)))

(defun cmacs-imgedit--menu-unlocked-p (ctx)
  "Non-nil when CTX's layer accepts pixel edits."
  (not (cmacs-imgedit-layer-locked-p (plist-get ctx :handle)
                                     (plist-get ctx :layer))))

(defun cmacs-imgedit--menu-current (label currentp)
  "LABEL, marked as the current choice when CURRENTP."
  (if currentp (format "%s (current)" label) label))

(defun cmacs-imgedit-menu-layer-items (ctx)
  "Menu section for the layer CTX is about: select, rename, show/hide,
lock, opacity, blend mode, duplicate, merge down, reorder, delete."
  (let* ((h (plist-get ctx :handle))
         (i (plist-get ctx :layer))
         (n (cmacs-imgedit-n-layers h))
         (active (cmacs-imgedit-active-layer h))
         (visible (cmacs-imgedit-layer-visible-p h i))
         (locked (cmacs-imgedit-layer-locked-p h i))
         (opacity (cmacs-imgedit-layer-opacity h i))
         (blend (cmacs-imgedit-layer-blend h i)))
    `((:label ,(format "Layer %d: %s" i (cmacs-imgedit-layer-name h i))
       :enable nil)
      (:label ,(if (= i active) "Select (active)" "Select")
       :enable ,(/= i active)
       :action ,(lambda (c)
                  (cmacs-imgedit-set-active-layer h (plist-get c :layer))
                  (cmacs-imgedit--render)))
      (:label "Rename…"
       :action ,(cmacs-imgedit--menu-layer-action #'cmacs-imgedit-rename-layer))
      (:label ,(if visible "Hide" "Show")
       :action ,(cmacs-imgedit--menu-layer-action
                 #'cmacs-imgedit-toggle-layer-visible))
      (:label ,(if locked "Unlock" "Lock")
       :action ,(cmacs-imgedit--menu-layer-action
                 #'cmacs-imgedit-toggle-layer-lock))
      (:label "Opacity"
       :items
       (,@(mapcar
           (lambda (o)
             (list :label (cmacs-imgedit--menu-current
                           (format "%d%%" (round (* 100 o)))
                           (< (abs (- o opacity)) 0.005))
                   :action (lambda (c)
                             (cmacs-imgedit-push-document-undo h)
                             (cmacs-imgedit-set-layer-opacity
                              h (plist-get c :layer) o)
                             (cmacs-imgedit--render))))
           cmacs-imgedit-menu-opacity-steps)
        (:sep)
        (:label "Custom…"
         :action ,(cmacs-imgedit--menu-layer-action
                   #'cmacs-imgedit-set-layer-opacity-cmd))))
      (:label "Blend mode"
       :items
       ,(mapcar
         (lambda (m)
           (list :label (cmacs-imgedit--menu-current (car m)
                                                     (eql (cdr m) blend))
                 :action (lambda (c)
                           (cmacs-imgedit-push-document-undo h)
                           (cmacs-imgedit-set-layer-blend
                            h (plist-get c :layer) (cdr m))
                           (cmacs-imgedit--render))))
         cmacs-imgedit--blend-modes))
      (:label "Duplicate"
       :action ,(cmacs-imgedit--menu-layer-action
                 #'cmacs-imgedit-duplicate-active-layer))
      (:label "Merge down"
       :enable ,(and (> i 0) (not locked)
                     (not (cmacs-imgedit-layer-locked-p h (max 0 (1- i)))))
       :action ,(lambda (c)
                  (cmacs-imgedit-merge-layer-down (plist-get c :layer))))
      (:label "Move up" :enable ,(< (1+ i) n)
       :action ,(cmacs-imgedit--menu-layer-action
                 #'cmacs-imgedit-move-layer-up))
      (:label "Move down" :enable ,(> i 0)
       :action ,(cmacs-imgedit--menu-layer-action
                 #'cmacs-imgedit-move-layer-down))
      (:label "Delete layer…" :enable ,(> n 1)
       :action ,(lambda (c) (cmacs-imgedit-delete-layer (plist-get c :layer))))
      (:label "New layer…" :command cmacs-imgedit-add-layer-cmd)
      (:sep))))

(defun cmacs-imgedit-menu-edit-items (ctx)
  "Menu section: undo/redo (enabled from the model), clipboard, select."
  (let* ((h (plist-get ctx :handle))
         (x (plist-get ctx :x)) (y (plist-get ctx :y))
         (sel (plist-get ctx :selection)))
    `((:label "Undo" :enable ,(cmacs-imgedit-can-undo-p h)
       :command cmacs-imgedit-undo-cmd :keys "u")
      (:label "Redo" :enable ,(cmacs-imgedit-can-redo-p h)
       :command cmacs-imgedit-redo-cmd :keys "U")
      (:sep)
      (:id edit :label "Clipboard"
       :items
       ((:label "Copy image" :command cmacs-imgedit-copy-to-clipboard)
        (:label "Paste image as layer"
         :command cmacs-imgedit-paste-from-clipboard)
        (:label "Paste screenshot" :command cmacs-imgedit-paste-screenshot)))
      (:id select :label "Select"
       :items
       ((:label "Select all" :command cmacs-imgedit-select-all-cmd)
        (:label "Deselect" :enable ,(and sel t)
         :command cmacs-imgedit-deselect)
        (:label "Invert selection" :command cmacs-imgedit-invert-selection)
        (:label "Magic wand here" :enable ,(and x y t)
         :command cmacs-imgedit-magic-wand-select :args (,x ,y))
        (:label "Magic wand…" :command cmacs-imgedit-magic-wand-select)
        (:sep)
        (:label "Fill selection" :command cmacs-imgedit-fill-selection)
        (:label "Delete selection" :enable ,(and sel t)
         :command cmacs-imgedit-delete-selection)
        (:label "Crop to selection" :enable ,(and sel t)
         :command cmacs-imgedit-crop-to-selection))))))

(defun cmacs-imgedit-menu-tool-items (ctx)
  "Menu section: the active tool, brush size, colours, text size."
  (let ((x (plist-get ctx :x)) (y (plist-get ctx :y)))
    `((:id tools :label "Tools"
       :items
       (,@(mapcar
           (lambda (tc)
             (list :label (cmacs-imgedit--menu-current
                           (cdr tc) (eq (car tc) cmacs-imgedit--tool))
                   :command #'cmacs-imgedit-set-tool :args (list (car tc))))
           cmacs-imgedit-tools)
        (:sep)
        (:label "Brush size"
         :items
         (,@(mapcar
             (lambda (n)
               (list :label (cmacs-imgedit--menu-current
                             (format "%d px" n)
                             (= n cmacs-imgedit--brush-size))
                     :command #'cmacs-imgedit-set-brush-size :args (list n)))
             cmacs-imgedit-menu-brush-sizes)
          (:sep)
          (:label "Custom…" :command cmacs-imgedit-set-brush-size)))
        (:label ,(format "Shapes: %s (toggle)"
                         (if cmacs-imgedit--shape-fill "filled" "outline"))
         :command cmacs-imgedit-toggle-shape-fill)
        (:label "Text size…" :command cmacs-imgedit-set-text-size)
        (:sep)
        (:label "Foreground colour…"
         :command cmacs-imgedit-set-foreground-color)
        (:label "Alpha…" :command cmacs-imgedit-set-alpha)
        (:label "Pick colour here" :enable ,(and x y t)
         :command cmacs-imgedit-eyedropper :args (,x ,y)))))))

(defun cmacs-imgedit-menu-image-items (ctx)
  "Menu section: transforms, adjustments, filters, drawing and sprites.
Adjustments and filters act on the layer CTX is about, which they make
active, and are greyed out while that layer is locked."
  (let* ((x (plist-get ctx :x)) (y (plist-get ctx :y))
         (sel (plist-get ctx :selection))
         (editable (cmacs-imgedit--menu-unlocked-p ctx))
         (on-layer (lambda (cmd)
                     (list :action (cmacs-imgedit--menu-layer-action cmd)
                           :enable editable))))
    `((:id transform :label "Transform"
       :items
       ((:label "Flip horizontal" :command cmacs-imgedit-flip-horizontal)
        (:label "Flip vertical" :command cmacs-imgedit-flip-vertical)
        (:label "Rotate 90° clockwise" :command cmacs-imgedit-rotate-cw)
        (:label "Rotate 90° counter-clockwise"
         :command cmacs-imgedit-rotate-ccw)
        (:sep)
        (:label "Resize…" :command cmacs-imgedit-resize-image)
        (:label "Crop…" :command cmacs-imgedit-crop-image)
        (:label "Crop to selection" :enable ,(and sel t)
         :command cmacs-imgedit-crop-to-selection)))
      (:id adjust :label "Adjust"
       :items
       ((:label "Brightness…" ,@(funcall on-layer
                                         #'cmacs-imgedit-adjust-brightness))
        (:label "Contrast…" ,@(funcall on-layer
                                       #'cmacs-imgedit-adjust-contrast))
        (:label "Saturation…" ,@(funcall on-layer
                                         #'cmacs-imgedit-adjust-saturation))
        (:label "Invert" ,@(funcall on-layer #'cmacs-imgedit-invert-colors))
        (:label "Grayscale" ,@(funcall on-layer #'cmacs-imgedit-desaturate))
        (:label "Threshold…" ,@(funcall on-layer
                                        #'cmacs-imgedit-threshold-layer))
        (:label "Posterize…" ,@(funcall on-layer
                                        #'cmacs-imgedit-posterize-layer))
        (:label "Tint…" ,@(funcall on-layer #'cmacs-imgedit-tint-layer))
        (:sep)
        (:label "Histogram…" :command cmacs-imgedit-show-histogram)))
      (:id filter :label "Filter"
       :items
       ((:label "Blur…" ,@(funcall on-layer #'cmacs-imgedit-blur-layer))
        (:label "Bloom" ,@(funcall on-layer #'cmacs-imgedit-bloom-layer))
        (:label "Sharpen" ,@(funcall on-layer #'cmacs-imgedit-sharpen-layer))
        (:label "Edge detect" ,@(funcall on-layer
                                         #'cmacs-imgedit-edge-detect-layer))
        (:label "Emboss" ,@(funcall on-layer #'cmacs-imgedit-emboss-layer))
        (:label "Pixelate…" ,@(funcall on-layer
                                       #'cmacs-imgedit-pixelate-layer))
        (:label "Noise…" ,@(funcall on-layer #'cmacs-imgedit-noise-layer))))
      (:id draw :label "Draw"
       :items
       ((:label "Fill layer" ,@(funcall on-layer #'cmacs-imgedit-fill-layer))
        (:label "Flood fill here" :enable ,(and x y editable t)
         :action ,(lambda (c)
                    (cmacs-imgedit--menu-on-layer
                     c (lambda ()
                         (cmacs-imgedit-flood-fill-at (plist-get c :x)
                                                      (plist-get c :y) 0)))))
        (:label "Gradient fill…" ,@(funcall on-layer
                                            #'cmacs-imgedit-gradient-fill))
        (:sep)
        (:label "Line…" :command cmacs-imgedit-draw-line-cmd)
        (:label "Arrow…" :command cmacs-imgedit-draw-arrow-cmd)
        (:label "Rectangle…" :command cmacs-imgedit-draw-rect-cmd)
        (:label "Circle…" :command cmacs-imgedit-draw-circle-cmd)
        (:label "Ellipse…" :command cmacs-imgedit-draw-ellipse-cmd)
        (:label "Bézier curve…" :command cmacs-imgedit-draw-bezier-cmd)
        (:label "Text…" :command cmacs-imgedit-draw-text-cmd)
        (:label "Import SVG…" :command cmacs-imgedit-import-svg-file)))
      (:id sprite :label "Sprite"
       :items
       ((:label "Slice into frames…" :command cmacs-imgedit-slice-to-frames)
        (:label ,(format "Onion-skin: %s (toggle)"
                         (if cmacs-imgedit--onion "on" "off"))
         :command cmacs-imgedit-toggle-onion-skin)
        (:label "Palette…" :command cmacs-imgedit-show-palette)
        (:label "Clean up generated art (a file)…"
         :command cmacs-imgedit-clean-up-file)
        (:label ,(format "Blend modes over transparency: %s (toggle)"
                         (if (cmacs-imgedit-blend-over-clear-p
                              cmacs-imgedit--handle)
                             "shown" "not shown"))
         :command cmacs-imgedit-toggle-blend-over-clear))))))

(defun cmacs-imgedit-menu-file-items (_ctx)
  "Menu section: save, export, zoom."
  `((:sep)
    (:id file :label "File"
     :items
     ((:label ,(if cmacs-imgedit--path
                   (format "Save %s" (file-name-nondirectory
                                      cmacs-imgedit--path))
                 "Save…")
       :command cmacs-imgedit-save-cmd :keys "s")
      (:label "Save as…"
       :action ,(lambda (_c)
                  (cmacs-imgedit-save-cmd
                   (read-file-name "Save image as: " nil nil nil
                                   (and cmacs-imgedit--path
                                        (file-name-nondirectory
                                         cmacs-imgedit--path))))))
      (:sep)
      (:label "Export GIF (layers as frames)…"
       :command cmacs-imgedit-export-gif-file)
      (:label "Export indexed PNG…" :command cmacs-imgedit-export-indexed)))
    (:label "Zoom in" :command cmacs-imgedit-zoom-in :keys "+")
    (:label "Zoom out" :enable ,(> cmacs-imgedit--zoom 1)
     :command cmacs-imgedit-zoom-out :keys "-")))

(defun cmacs-imgedit-context-menu-keymap (ctx)
  "The imgedit right-click menu for click context CTX, as a menu keymap.
Collects every function on `cmacs-imgedit-context-menu-functions'."
  (with-current-buffer (plist-get ctx :buffer)
    (cmacs-media-menu-keymap
     "Image editor"
     (cmacs-media-menu-collect 'cmacs-imgedit-context-menu-functions ctx)
     ctx)))

(defun cmacs-imgedit--click-context (event)
  "The click context for mouse EVENT, with the canvas buffer current.

EVENT may land on the canvas (the document pixel and the layer painted
there) or in one of the side panels (a layers-panel row gives that row's
layer, anywhere else the active layer).  Returns nil when it is none of
these."
  (let* ((posn (event-start event))
         (win (posn-window posn))
         (buf (and (windowp win) (window-buffer win))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (cond
         (cmacs-imgedit--handle
          (let ((xy (cmacs-imgedit--event-doc-xy event)))
            (cmacs-imgedit-menu-context (car xy) (cdr xy) 'canvas)))
         ((buffer-live-p cmacs-imgedit--canvas-buffer)
          (let ((layer (and (integer-or-marker-p (posn-point posn))
                            (get-text-property (posn-point posn)
                                               'cmacs-imgedit-layer))))
            (with-current-buffer cmacs-imgedit--canvas-buffer
              (and cmacs-imgedit--handle
                   (cmacs-imgedit-menu-context nil nil 'layers-panel
                                               layer))))))))))

(defun cmacs-imgedit--context-menu-function (menu click)
  "`context-menu-functions' entry: add the imgedit items for CLICK to MENU."
  (let ((ctx (cmacs-media-menu-context-for 'imgedit click
                                           #'cmacs-imgedit--click-context)))
    (if ctx
        (cmacs-media-menu-fill-context-menu
         menu (cmacs-imgedit-context-menu-keymap ctx))
      menu)))

(defun cmacs-imgedit-context-menu (event)
  "Pop the image-editor menu for mouse EVENT, built from what was clicked.

The menu is a GTK menu under pgtk and the in-engine menu under --lrg.
With `context-menu-mode' on (and `cmacs-media-menu-use-context-menu-mode'),
it is built through `context-menu-map', so the buffer's
`context-menu-functions' contribute too."
  (interactive "e")
  (cmacs-imgedit--select-event-window event)  ; commands need the canvas
  (let ((ctx (cmacs-imgedit--click-context event)))
    (unless ctx
      (user-error "imgedit: this click did not land on an editor canvas"))
    (cmacs-media-menu-show ctx #'cmacs-imgedit-context-menu-keymap event)))

(defun cmacs-imgedit-context-menu-at-point ()
  "Open the image-editor menu from the keyboard.
It describes the active layer, since there is no pointer to read."
  (interactive)
  (let ((buf (if cmacs-imgedit--handle (current-buffer)
               cmacs-imgedit--canvas-buffer)))
    (unless (and (buffer-live-p buf)
                 (buffer-local-value 'cmacs-imgedit--handle buf))
      (user-error "imgedit: not in an image editor"))
    (let ((pos (cmacs-media-menu-position)))
      (with-current-buffer buf
        (cmacs-media-menu-show (cmacs-imgedit-menu-context nil nil 'keyboard)
                               #'cmacs-imgedit-context-menu-keymap pos)))))

(defun cmacs-imgedit--vp-context-menu (buffer dx dy fx fy &optional _clip)
  "Pop the imgedit menu for a live-viewport right-click.
DX DY is the document pixel under the pointer, FX FY the frame pixel.
This runs inside the pselect wait, so the pop is scheduled onto the
command loop with a 0-delay timer (the 3D editor does the same)."
  (run-at-time
   0 nil
   (lambda ()
     (when (buffer-live-p buffer)
       (with-current-buffer buffer
         (when cmacs-imgedit--handle
           (let* ((w (cmacs-imgedit-width cmacs-imgedit--handle))
                  (h (cmacs-imgedit-height cmacs-imgedit--handle))
                  (inside (and (integerp dx) (integerp dy)
                               (>= dx 0) (>= dy 0) (< dx w) (< dy h)))
                  (win (get-buffer-window buffer t)))
             (cmacs-media-menu-show
              (cmacs-imgedit-menu-context (and inside dx) (and inside dy)
                                          'viewport)
              #'cmacs-imgedit-context-menu-keymap
              (list (list fx fy)
                    (if win (window-frame win) (selected-frame)))))))))))

(defvar cmacs-imgedit--panel-row-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map button-map)
    (define-key map [down-mouse-3] #'cmacs-imgedit-context-menu)
    (define-key map [mouse-3] #'ignore)
    map)
  "Keymap of a layers-panel row: a button that also takes mouse-3.")

(defvar cmacs-imgedit--panel-map
  (let ((map (make-sparse-keymap)))
    (define-key map [down-mouse-3] #'cmacs-imgedit-context-menu)
    (define-key map [mouse-3] #'ignore)
    map)
  "Keymap over the parts of a side panel that are not buttons.")

(defun cmacs-imgedit--claim-panel-mouse-3 ()
  "Give mouse-3 to the editor menu everywhere in the current panel.
Buttons keep their own keymap (a layer row's already takes mouse-3);
the gaps between them get `cmacs-imgedit--panel-map'.  A position
`keymap' property outranks Evil's state maps and `context-menu-mode',
exactly as on the canvas."
  (let ((inhibit-read-only t) (pos (point-min)))
    (while (< pos (point-max))
      (let ((next (next-single-property-change pos 'keymap nil (point-max))))
        (unless (get-text-property pos 'keymap)
          (put-text-property pos next 'keymap cmacs-imgedit--panel-map))
        (setq pos next)))))

;; --------------------------------------------------------------------------
;; Mode
;; --------------------------------------------------------------------------

(transient-define-prefix cmacs-imgedit-help ()
  "Keybinding cheat-sheet for `cmacs-imgedit-mode'.
Press a key to run its command, or q / C-g to dismiss."
  [:description "cmacs-imgedit — image / sprite editor  (right-click for Adjust/Filter/Select/Sprite…)"
   ["Tools"
    ("b" "Brush" cmacs-imgedit-use-brush)
    ("p" "Pencil" cmacs-imgedit-pencil)
    ("l" "Line" cmacs-imgedit-use-line)
    (">" "Arrow" cmacs-imgedit-use-arrow)
    ("r" "Rectangle" cmacs-imgedit-use-rectangle)
    ("c" "Circle" cmacs-imgedit-use-circle)
    ("E" "Ellipse" cmacs-imgedit-use-ellipse)
    ("t" "Text" cmacs-imgedit-use-text)
    ("k" "Bucket" cmacs-imgedit-use-bucket)
    ("e" "Eyedropper" cmacs-imgedit-use-eyedropper)
    ("B" "Flood fill…" cmacs-imgedit-flood-fill-at)]
   ["Brush / colour"
    ("C" "Foreground colour…" cmacs-imgedit-set-foreground-color)
    ("A" "Alpha…" cmacs-imgedit-set-alpha)
    ("z" "Brush size…" cmacs-imgedit-set-brush-size)
    ("T" "Text size…" cmacs-imgedit-set-text-size)
    ("x" "Toggle shape fill" cmacs-imgedit-toggle-shape-fill)
    ("f" "Fill layer" cmacs-imgedit-fill-layer)]]
  [["Layers"
    ("L" "Add layer…" cmacs-imgedit-add-layer-cmd)
    ("K" "Remove layer" cmacs-imgedit-remove-active-layer)
    ("a" "Select layer…" cmacs-imgedit-set-active-layer-cmd)
    ("v" "Toggle visibility" cmacs-imgedit-toggle-layer-visible)
    ("o" "Opacity…" cmacs-imgedit-set-layer-opacity-cmd)
    ("i" "List layers" cmacs-imgedit-list-layers)]
   ["Edit"
    ("u" "Undo" cmacs-imgedit-undo-cmd)
    ("U" "Redo" cmacs-imgedit-redo-cmd)
    ("s" "Save…" cmacs-imgedit-save-cmd)
    ("y" "Copy" cmacs-imgedit-copy-to-clipboard)
    ("C-y" "Paste" cmacs-imgedit-paste-from-clipboard)
    ("P" "Paste screenshot" cmacs-imgedit-paste-screenshot)]
   ["View"
    ("+" "Zoom in" cmacs-imgedit-zoom-in)
    ("-" "Zoom out" cmacs-imgedit-zoom-out)]])

(defvar cmacs-imgedit-mode-map (make-sparse-keymap)
  "Keymap for `cmacs-imgedit-mode'.")

;; Bind on EVERY load (not just the first), reusing the same keymap object, so
;; reloading the file refreshes the keys even in already-open editor buffers.
;; The `defvar' above is a no-op once the symbol is bound, which is why the
;; bindings must live in a separate top-level form.
(let ((map cmacs-imgedit-mode-map))
    ;; Tool selection (the mouse then draws with the active tool).
    (define-key map (kbd "b") #'cmacs-imgedit-use-brush)
    (define-key map (kbd "l") #'cmacs-imgedit-use-line)
    (define-key map (kbd ">") #'cmacs-imgedit-use-arrow)
    (define-key map (kbd "r") #'cmacs-imgedit-use-rectangle)
    (define-key map (kbd "c") #'cmacs-imgedit-use-circle)
    (define-key map (kbd "E") #'cmacs-imgedit-use-ellipse)
    (define-key map (kbd "t") #'cmacs-imgedit-use-text)
    (define-key map (kbd "T") #'cmacs-imgedit-set-text-size)
    (define-key map (kbd "F") #'cmacs-imgedit-use-bucket)
    (define-key map (kbd "e") #'cmacs-imgedit-use-eyedropper)
    (define-key map (kbd "x") #'cmacs-imgedit-toggle-shape-fill)
    (define-key map (kbd "C") #'cmacs-imgedit-set-foreground-color)
    (define-key map (kbd "A") #'cmacs-imgedit-set-alpha)
    (define-key map (kbd "z") #'cmacs-imgedit-set-brush-size)
    (define-key map (kbd "f") #'cmacs-imgedit-fill-layer)
    (define-key map (kbd "p") #'cmacs-imgedit-pencil)
    (define-key map (kbd "B") #'cmacs-imgedit-flood-fill-at)
    (define-key map (kbd "L") #'cmacs-imgedit-add-layer-cmd)
    (define-key map (kbd "K") #'cmacs-imgedit-remove-active-layer)
    (define-key map (kbd "a") #'cmacs-imgedit-set-active-layer-cmd)
    (define-key map (kbd "v") #'cmacs-imgedit-toggle-layer-visible)
    (define-key map (kbd "o") #'cmacs-imgedit-set-layer-opacity-cmd)
    (define-key map (kbd "i") #'cmacs-imgedit-list-layers)
    (define-key map (kbd "?") #'cmacs-imgedit-help)
    (define-key map (kbd "u") #'cmacs-imgedit-undo-cmd)
    (define-key map (kbd "U") #'cmacs-imgedit-redo-cmd)
    (define-key map (kbd "C-/") #'cmacs-imgedit-undo-cmd)
    (define-key map (kbd "s") #'cmacs-imgedit-save-cmd)
    ;; `y' = yank the image ONTO the clipboard (evil semantics: y = copy):
    ;; the annotation round-trip is  -from-clipboard -> mark up -> y -> paste
    ;; into the chat/mail.  C-y (Emacs yank) pastes an image as a new layer.
    (define-key map (kbd "y") #'cmacs-imgedit-copy-to-clipboard)
    (define-key map (kbd "w") #'cmacs-imgedit-copy-to-clipboard)
    (define-key map (kbd "C-y") #'cmacs-imgedit-paste-from-clipboard)
    (define-key map (kbd "P") #'cmacs-imgedit-paste-screenshot)
    (define-key map (kbd "+") #'cmacs-imgedit-zoom-in)
    (define-key map (kbd "-") #'cmacs-imgedit-zoom-out)
    (define-key map (kbd "<down-mouse-1>") #'cmacs-imgedit-mouse-1)
    (define-key map (kbd "<down-mouse-3>") #'cmacs-imgedit-context-menu)
    (define-key map (kbd "<mouse-3>") #'ignore)
    ;; The same menu from the keyboard (the menu key, and GTK's S-F10).
    (define-key map (kbd "<menu>") #'cmacs-imgedit-context-menu-at-point)
    (define-key map (kbd "S-<f10>") #'cmacs-imgedit-context-menu-at-point)
    (define-key map (kbd "D") #'cmacs-imgedit-diagnose))

(defun cmacs-imgedit--cleanup ()
  "Free the document handle + panel buffers when the buffer is killed."
  (when (buffer-live-p cmacs-imgedit--tools-panel)
    (kill-buffer cmacs-imgedit--tools-panel))
  (when (buffer-live-p cmacs-imgedit--layers-panel)
    (kill-buffer cmacs-imgedit--layers-panel))
  ;; Detach the viewport BEFORE freeing the document: the render ctx holds a
  ;; borrowed pointer to the document, so tearing the view down first avoids a
  ;; use-after-free on the next frame.
  (when (and cmacs-imgedit--live
             (fboundp 'cmacs-libregnum-attached-p)
             (cmacs-libregnum-attached-p (current-buffer)))
    (ignore-errors (cmacs-libregnum-detach (current-buffer))))
  (when (and cmacs-imgedit--handle (fboundp 'cmacs-imgedit-free))
    (ignore-errors (cmacs-imgedit-free cmacs-imgedit--handle))
    (setq cmacs-imgedit--handle nil)))

(define-derived-mode cmacs-imgedit-mode special-mode "ImgEdit"
  "Major mode for the 2D image / sprite editor."
  (setq-local cursor-type nil)
  (setq-local cmacs-imgedit--zoom cmacs-imgedit-default-zoom)
  (buffer-disable-undo)
  (cmacs-media-menu-install-context-function
   #'cmacs-imgedit--context-menu-function)
  (add-hook 'kill-buffer-hook #'cmacs-imgedit--cleanup nil t))

;; --------------------------------------------------------------------------
;; Entry points
;; --------------------------------------------------------------------------

(defun cmacs-imgedit--fit-zoom (handle)
  "Pick an integer zoom so HANDLE's image is a sensible on-screen size.
Big images (e.g. a clipboard screenshot) would be unusable at the default
sprite zoom, so scale down as the image grows."
  (let ((maxdim (max (cmacs-imgedit-width handle)
                     (cmacs-imgedit-height handle))))
    (cond ((<= maxdim 64) 8)
          ((<= maxdim 128) 4)
          ((<= maxdim 256) 2)
          (t 1))))

(defun cmacs-imgedit--setup-buffer (buffer handle path)
  "Initialise BUFFER as an image editor for HANDLE loaded from PATH."
  (with-current-buffer buffer
    (cmacs-imgedit-mode)
    (setq cmacs-imgedit--handle handle
          cmacs-imgedit--path path
          cmacs-imgedit--zoom (cmacs-imgedit--fit-zoom handle))
    (when (fboundp 'cmacs-imgedit-set-antialias)
      (cmacs-imgedit-set-antialias handle cmacs-imgedit-antialias))
    (cmacs-imgedit--apply-color)
    (setq header-line-format
          '(:eval (format " imgedit v%d %dx%d  tool=%s  fg=%s  brush=%d  zoom=%dx  [mouse-1 draw, mouse-3/menu key: menu, D diagnose]"
                          cmacs-imgedit--ui-version
                          (cmacs-imgedit-width cmacs-imgedit--handle)
                          (cmacs-imgedit-height cmacs-imgedit--handle)
                          (alist-get cmacs-imgedit--tool cmacs-imgedit-tools)
                          (cmacs-imgedit--color-hex cmacs-imgedit--color)
                          cmacs-imgedit--brush-size cmacs-imgedit--zoom))))
  (switch-to-buffer buffer)
  ;; Open the tools + layers side panels (like the 3D editor's panels).
  (with-current-buffer buffer
    (cmacs-imgedit--open-panels)
    ;; Try the live GL viewport (gnuseye/CAD hosting pattern); on any failure
    ;; or no display, fall back to the native insert-image path.
    (cmacs-imgedit--maybe-attach-viewport buffer handle)
    (cmacs-imgedit--render))
  buffer)

(defun cmacs-imgedit--maybe-attach-viewport (buffer handle)
  "Attach a live libregnum viewport to BUFFER for HANDLE, if available.
Sets `cmacs-imgedit--live' on success; leaves it nil (native path) otherwise."
  (when (cmacs-imgedit--viewport-available-p)
    (condition-case _err
        (let ((win (get-buffer-window buffer)))
          ;; Size the FBO to the window BODY (text area), not the full window,
          ;; so the FBO matches the paint + click-mapping region (which use
          ;; window-body dimensions) and nothing spills onto the modeline.
          (cmacs-libregnum-attach
           buffer
           (max 64 (if win (window-body-width win t) 640))
           (max 64 (if win (window-body-height win t) 480)))
          (when (cmacs-imgedit-viewport-bind handle buffer)
            (cmacs-libregnum-image-enter buffer t)
            (cmacs-libregnum-image-set-checker buffer t)
            (cmacs-libregnum-image-set-grid buffer t)
            (cmacs-imgedit--install-image-hooks buffer)
            (cmacs-libregnum-image-fit buffer)
            (setq cmacs-imgedit--live t)
            ;; refit when the window is resized (the shared size-change hook
            ;; drives cmacs-libregnum-resize; refit keeps the image centred).
            (add-hook 'window-size-change-functions
                      #'cmacs-imgedit--on-size-change nil t)))
      (error (setq cmacs-imgedit--live nil)))))

(defun cmacs-imgedit--on-size-change (&rest _)
  "Refit the image to the (resized) viewport window."
  (when (and cmacs-imgedit--live (get-buffer-window (current-buffer)))
    (ignore-errors (cmacs-libregnum-image-fit (current-buffer)))))

;;;###autoload
(defun cmacs-imgedit-new-image (width height)
  "Create a new WIDTH x HEIGHT image editor buffer."
  (interactive (list (read-number "Width: " cmacs-imgedit-default-width)
                     (read-number "Height: " cmacs-imgedit-default-height)))
  (unless (and (fboundp 'cmacs-imgedit-supported-p)
               (cmacs-imgedit-supported-p))
    (user-error "cmacs was not built with --with-cmacs-imgedit"))
  (let ((handle (cmacs-imgedit-new width height))
        (buffer (generate-new-buffer "*imgedit*")))
    (cmacs-imgedit--setup-buffer buffer handle nil)))

;;;###autoload
(defun cmacs-imgedit-open-file (file)
  "Open image FILE in a new image editor buffer."
  (interactive "fOpen image: ")
  (unless (and (fboundp 'cmacs-imgedit-supported-p)
               (cmacs-imgedit-supported-p))
    (user-error "cmacs was not built with --with-cmacs-imgedit"))
  (let ((handle (cmacs-imgedit-open (expand-file-name file)))
        (buffer (generate-new-buffer
                 (format "*imgedit: %s*" (file-name-nondirectory file)))))
    (cmacs-imgedit--setup-buffer buffer handle (expand-file-name file))))

;;;###autoload
(defun cmacs-imgedit (&optional file)
  "Open the image editor.  With FILE (or prefix arg) open an existing image."
  (interactive
   (list (when current-prefix-arg (read-file-name "Open image: "))))
  (if file
      (cmacs-imgedit-open-file file)
    (call-interactively #'cmacs-imgedit-new-image)))

;; Under Evil (Doom), the motion/normal state maps shadow the mode map
;; (emulation maps outrank major modes): down-mouse-1 runs
;; `evil-mouse-drag-region' and the tool letters run motions.  An Evil
;; *overriding* map is not enough -- it still loses to Evil's minor-mode
;; maps, and evil-snipe owns `s' (save) in normal state plus `f' (fill),
;; `t'/`T' (text tool / size) in motion state.  Install the map as an Evil
;; intercept map instead, so every tool key fires.  Canvas mouse clicks are
;; further protected by the `keymap' text property, which outranks Evil
;; regardless.
(cmacs-evil-setup-mode-map cmacs-imgedit-mode-map 'cmacs-imgedit-mode)

(provide 'cmacs-imgedit)
;;; cmacs-imgedit.el ends here
