;;; cmacs-imgedit-tools.el --- The image editor as registered capabilities  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The `imgedit_*' tools, written once.
;;
;; Twelve of them used to be handlers in cmacs/mcp/cmacs-mcp-tools-imgedit.c that
;; evaluated a printf-built Lisp form.  Here they are
;; `cmacs-brigade-deftool' forms (doc_org/cmacs/cmacs-capability.org has
;; the recipe), reaching in-process agents, MCP clients,
;; org.cmacs.Editor1.Tools and `emacsctl tool imgedit ...' from one
;; definition.  Wire names, parameter names and the required/optional
;; split are the C ones.  The C file is deleted; the schema it
;; published is frozen in test/cmacs/data/mcp-wire-schema.json, and
;; test/cmacs/cmacs-gsurf-lrg-cad-media-tools-tests.el fails when these
;; tools drift from it.
;;
;; Every tool works on a document HANDLE, the integer `imgedit_new' or
;; `imgedit_open' returned, so the model layer is driven headlessly: no
;; buffer, no window.
;;
;; What differs from the C handlers, on purpose:
;;
;;   - No argument is spliced into Lisp source.  The shape and kind
;;     names select from a fixed table here exactly as they selected a
;;     branch in C.
;;
;;   - A failure is a failure, on every surface.
;;
;;   - A string result is the string, not its `prin1' form in quotes.

;;; Code:

(require 'cmacs-brigade-registry)

(declare-function cmacs-imgedit-new "cmacs-imgedit-defuns.c" (width height))
(declare-function cmacs-imgedit-open "cmacs-imgedit-defuns.c" (path))
(declare-function cmacs-imgedit-save "cmacs-imgedit-defuns.c" (handle path))
(declare-function cmacs-imgedit-width "cmacs-imgedit-defuns.c" (handle))
(declare-function cmacs-imgedit-height "cmacs-imgedit-defuns.c" (handle))
(declare-function cmacs-imgedit-n-layers "cmacs-imgedit-defuns.c" (handle))
(declare-function cmacs-imgedit-active-layer "cmacs-imgedit-defuns.c"
                  (handle))
(declare-function cmacs-imgedit-layer-name "cmacs-imgedit-defuns.c"
                  (handle index))
(declare-function cmacs-imgedit-layer-visible-p "cmacs-imgedit-defuns.c"
                  (handle index))
(declare-function cmacs-imgedit-layer-opacity "cmacs-imgedit-defuns.c"
                  (handle index))
(declare-function cmacs-imgedit-add-layer "cmacs-imgedit-defuns.c"
                  (handle &optional name))
(declare-function cmacs-imgedit-set-color "cmacs-imgedit-defuns.c"
                  (handle r g b &optional a))
(declare-function cmacs-imgedit-push-undo "cmacs-imgedit-defuns.c" (handle))
(declare-function cmacs-imgedit-push-document-undo "cmacs-imgedit-defuns.c"
                  (handle))
(declare-function cmacs-imgedit-undo "cmacs-imgedit-defuns.c" (handle))
(declare-function cmacs-imgedit-layer-blend "cmacs-imgedit-defuns.c"
                  (handle index))
(declare-function cmacs-imgedit-set-layer-blend "cmacs-imgedit-defuns.c"
                  (handle index mode))
(declare-function cmacs-imgedit-set-layer-opacity "cmacs-imgedit-defuns.c"
                  (handle index opacity))
(declare-function cmacs-imgedit-set-layer-visible "cmacs-imgedit-defuns.c"
                  (handle index visible))
(declare-function cmacs-imgedit-blend-over-clear-p "cmacs-imgedit-defuns.c"
                  (handle))
(declare-function cmacs-imgedit-set-blend-over-clear "cmacs-imgedit-defuns.c"
                  (handle on))
(declare-function cmacs-imgedit-blend-mode-code "cmacs-imgedit" (name))
(declare-function cmacs-imgedit-blend-mode-name "cmacs-imgedit" (mode))
(declare-function cmacs-imgedit-clean-up "cmacs-imgedit-cleanup"
                  (file callback &rest keys))
(declare-function cmacs-imgedit-cleanup-name "cmacs-imgedit-cleanup" (file))
(declare-function cmacs-imgedit-cleanup-report "cmacs-imgedit-cleanup"
                  (answer))
(declare-function cmacs-brigade-undo-capture-file-arg
                  "cmacs-brigade-undo-capture" (path))
(declare-function cmacs-redact-file-p "cmacs-redact" (file))
(declare-function cmacs-imgedit-draw-line "cmacs-imgedit-defuns.c"
                  (handle x1 y1 x2 y2 &optional thickness))
(declare-function cmacs-imgedit-draw-arrow "cmacs-imgedit-defuns.c"
                  (handle x1 y1 x2 y2 &optional thickness))
(declare-function cmacs-imgedit-draw-rect "cmacs-imgedit-defuns.c"
                  (handle x y w h &optional filled thickness))
(declare-function cmacs-imgedit-draw-circle "cmacs-imgedit-defuns.c"
                  (handle cx cy radius &optional filled thickness))
(declare-function cmacs-imgedit-draw-ellipse "cmacs-imgedit-defuns.c"
                  (handle cx cy rx ry &optional filled thickness))
(declare-function cmacs-imgedit-draw-text "cmacs-imgedit-defuns.c"
                  (handle x y text &optional size))
(declare-function cmacs-imgedit-brightness "cmacs-imgedit-defuns.c"
                  (handle amount))
(declare-function cmacs-imgedit-contrast "cmacs-imgedit-defuns.c"
                  (handle amount))
(declare-function cmacs-imgedit-saturation "cmacs-imgedit-defuns.c"
                  (handle amount))
(declare-function cmacs-imgedit-threshold "cmacs-imgedit-defuns.c"
                  (handle amount))
(declare-function cmacs-imgedit-posterize "cmacs-imgedit-defuns.c"
                  (handle amount))
(declare-function cmacs-imgedit-invert "cmacs-imgedit-defuns.c" (handle))
(declare-function cmacs-imgedit-grayscale "cmacs-imgedit-defuns.c" (handle))
(declare-function cmacs-imgedit-blur "cmacs-imgedit-defuns.c"
                  (handle radius))
(declare-function cmacs-imgedit-pixelate "cmacs-imgedit-defuns.c"
                  (handle radius))
(declare-function cmacs-imgedit-sharpen "cmacs-imgedit-defuns.c" (handle))
(declare-function cmacs-imgedit-edge-detect "cmacs-imgedit-defuns.c"
                  (handle))
(declare-function cmacs-imgedit-emboss "cmacs-imgedit-defuns.c" (handle))
(declare-function cmacs-imgedit-bloom "cmacs-imgedit-defuns.c" (handle))
(declare-function cmacs-imgedit-flip "cmacs-imgedit-defuns.c"
                  (handle horizontal))
(declare-function cmacs-imgedit-rotate "cmacs-imgedit-defuns.c"
                  (handle clockwise))
(declare-function cmacs-imgedit-gaussian-blur "cmacs-imgedit-defuns.c"
                  (handle radius &optional sigma))
(declare-function cmacs-imgedit-noise "cmacs-imgedit-defuns.c"
                  (handle &optional amplitude frequency seed kind octaves))
(declare-function cmacs-imgedit-resize "cmacs-imgedit-defuns.c"
                  (handle width height &optional nearest))
(declare-function cmacs-imgedit-set-antialias "cmacs-imgedit-defuns.c"
                  (handle on))
(declare-function cmacs-imgedit-antialias-p "cmacs-imgedit-defuns.c"
                  (handle))
(declare-function cmacs-imgedit-draw-rounded-rect "cmacs-imgedit-defuns.c"
                  (handle x y w h radius &optional filled thickness))

(defun cmacs-imgedit-tools--int (value what &optional default)
  "Return VALUE as an integer, DEFAULT when it is nil, else signal for WHAT."
  (cond ((integerp value) value)
        ((and (null value) default) default)
        (t (error "%s must be an integer" what))))

(defun cmacs-imgedit-tools--path (path)
  "Return PATH expanded, or signal when it is missing."
  (when (or (null path) (string-empty-p path))
    (error "Missing path"))
  (expand-file-name path))

(defun cmacs-imgedit-tools--choice (value what choices)
  "Return VALUE if it is one of CHOICES, else signal naming WHAT.
The message is the C handler's: WHAT must be A|B|C."
  (unless (member value choices)
    (error "%s must be %s" what (string-join choices "|")))
  value)

(cmacs-brigade-deftool imgedit-new
    "Create a WIDTHxHEIGHT image document; returns its handle."
    ((width integer "Width in pixels")
     (height integer "Height in pixels"))
  :group 'imgedit
  :example "emacsctl tool imgedit new --width 256 --height 256"
  (format "handle %d"
          (cmacs-imgedit-new (cmacs-imgedit-tools--int width "width")
                             (cmacs-imgedit-tools--int height "height"))))

(cmacs-brigade-deftool imgedit-open
    "Open an image file (png/jpg/bmp/...); returns handle and size."
    ((path string "Image file to open"))
  :group 'imgedit
  :example "emacsctl tool imgedit open --path ~/Pictures/shot.png"
  (let ((h (cmacs-imgedit-open (cmacs-imgedit-tools--path path))))
    (format "handle %d (%dx%d)" h
            (cmacs-imgedit-width h) (cmacs-imgedit-height h))))

(cmacs-brigade-deftool imgedit-save
    "Flatten and save the document (format by extension)."
    ((handle integer "Document handle")
     (path string "Destination file; the extension picks the format"))
  :group 'imgedit
  :destructive t
  :undo 'cmacs-brigade-undo-capture-imgedit-save
  :example "emacsctl tool imgedit save --handle 1 --path /tmp/out.png"
  (cmacs-imgedit-save (cmacs-imgedit-tools--int handle "handle")
                      (cmacs-imgedit-tools--path path))
  "saved")

(cmacs-brigade-deftool imgedit-info
    "Describe the document: size, active layer, layer stack."
    ((handle integer "Document handle"))
  :group 'imgedit
  :example "emacsctl tool imgedit info --handle 1"
  (let* ((h (cmacs-imgedit-tools--int handle "handle"))
         (layers nil))
    (dotimes (i (cmacs-imgedit-n-layers h))
      (push (format "%d:%s%s o=%.2f%s" i (cmacs-imgedit-layer-name h i)
                    (if (cmacs-imgedit-layer-visible-p h i) "" " hidden")
                    (cmacs-imgedit-layer-opacity h i)
                    ;; Normal is what a layer has unless somebody chose.
                    (let ((blend (cmacs-imgedit-layer-blend h i)))
                      (if (eql blend 1) ""
                        (require 'cmacs-imgedit)
                        (format " blend=%s"
                                (cmacs-imgedit-blend-mode-name blend)))))
            layers))
    (format "%dx%d active=%d layers: %s"
            (cmacs-imgedit-width h) (cmacs-imgedit-height h)
            (cmacs-imgedit-active-layer h)
            (string-join (nreverse layers) " | "))))

(cmacs-brigade-deftool imgedit-set-color
    "Set the draw colour (RGBA 0..255) used by the shape/text tools."
    ((handle integer "Document handle")
     (r integer "Red, 0-255")
     (g integer "Green, 0-255")
     (b integer "Blue, 0-255")
     (a integer "Alpha, 0-255 (default 255)" :optional t))
  :group 'imgedit
  :destructive t
  :undo '(irreversible "the draw colour has no reader to restore from")
  :example "emacsctl tool imgedit set-color --handle 1 --r 255 --g 0 --b 0"
  (cmacs-imgedit-set-color (cmacs-imgedit-tools--int handle "handle")
                           (cmacs-imgedit-tools--int r "r")
                           (cmacs-imgedit-tools--int g "g")
                           (cmacs-imgedit-tools--int b "b")
                           (cmacs-imgedit-tools--int a "a" 255))
  "ok")

(cmacs-brigade-deftool imgedit-draw-shape
    "Draw on the active layer (one undo step).  SHAPE: line|arrow (x1,y1 \
-> x2,y2), rect (corners x1,y1 / x2,y2), circle (centre x1,y1, radius \
x2), ellipse (centre x1,y1, radii x2,y2), rounded-rect (corners, RADIUS \
corners; always anti-aliased).  FILLED for \
rect/circle/ellipse/rounded-rect.  ANTIALIAS draws a rect, circle or \
ellipse with smooth (SDF) edges."
    ((handle integer "Document handle")
     (shape string "line, arrow, rect, circle, ellipse or rounded-rect")
     (x1 integer "First x")
     (y1 integer "First y")
     (x2 integer "Second x, or the radius (default 0)" :optional t)
     (y2 integer "Second y, or the y radius (default 0)" :optional t)
     (filled boolean "Fill a rect, circle, ellipse or rounded-rect"
             :optional t)
     (thickness integer "Stroke width in pixels (default 1)" :optional t)
     (antialias boolean "Smooth edges for this shape (default: the \
document's setting)" :optional t)
     (radius integer "Corner radius of a rounded-rect (default 4)"
             :optional t))
  :group 'imgedit
  :destructive t
  :undo 'cmacs-brigade-undo-capture-imgedit-edit
  :example "emacsctl tool imgedit draw-shape --handle 1 --shape rect \
--x1 10 --y1 10 --x2 90 --y2 60 --filled true"
  (let* ((h (cmacs-imgedit-tools--int handle "handle"))
         (shape (cmacs-imgedit-tools--choice
                 shape "shape" '("line" "arrow" "rect" "circle" "ellipse"
                                 "rounded-rect")))
         (x1 (cmacs-imgedit-tools--int x1 "x1"))
         (y1 (cmacs-imgedit-tools--int y1 "y1"))
         (x2 (cmacs-imgedit-tools--int x2 "x2" 0))
         (y2 (cmacs-imgedit-tools--int y2 "y2" 0))
         (th (cmacs-imgedit-tools--int thickness "thickness" 1))
         (rad (cmacs-imgedit-tools--int radius "radius" 4))
         (filled (and filled t))
         ;; Only an explicit ANTIALIAS overrides the document, and only
         ;; for this one shape.
         (was (and antialias (fboundp 'cmacs-imgedit-antialias-p)
                   (cmacs-imgedit-antialias-p h))))
    (cmacs-imgedit-push-undo h)
    (when antialias
      (cmacs-imgedit-set-antialias h t))
    (unwind-protect
        (pcase shape
          ("line" (cmacs-imgedit-draw-line h x1 y1 x2 y2 th))
          ("arrow" (cmacs-imgedit-draw-arrow h x1 y1 x2 y2 th))
          ;; The tool takes two corners; the primitive takes a corner and
          ;; a size.
          ("rect" (cmacs-imgedit-draw-rect h x1 y1 (- x2 x1) (- y2 y1)
                                           filled th))
          ;; x2 is the radius.
          ("circle" (cmacs-imgedit-draw-circle h x1 y1 x2 filled th))
          ("ellipse" (cmacs-imgedit-draw-ellipse h x1 y1 x2 y2 filled th))
          ("rounded-rect" (cmacs-imgedit-draw-rounded-rect
                           h x1 y1 (- x2 x1) (- y2 y1) rad filled th)))
      (when antialias
        (cmacs-imgedit-set-antialias h was)))
    "drawn"))

(cmacs-brigade-deftool imgedit-adjust
    "Adjust the active layer.  KIND: \
brightness|contrast|saturation|threshold|posterize (with AMOUNT) or \
invert|grayscale."
    ((handle integer "Document handle")
     (kind string "Which adjustment")
     (amount number "Strength, for the kinds that take one (default 0)"
             :optional t))
  :group 'imgedit
  :destructive t
  :undo 'cmacs-brigade-undo-capture-imgedit-edit
  :example "emacsctl tool imgedit adjust --handle 1 --kind contrast \
--amount 1.2"
  (let ((h (cmacs-imgedit-tools--int handle "handle"))
        (kind (cmacs-imgedit-tools--choice
               kind "kind" '("brightness" "contrast" "saturation"
                             "threshold" "posterize" "invert" "grayscale")))
        (amount (cond ((null amount) 0.0)
                      ((numberp amount) amount)
                      (t (error "amount must be a number")))))
    (cmacs-imgedit-push-undo h)
    (pcase kind
      ;; Brightness, threshold and posterize take whole steps.
      ("brightness" (cmacs-imgedit-brightness h (truncate amount)))
      ("contrast" (cmacs-imgedit-contrast h amount))
      ("saturation" (cmacs-imgedit-saturation h amount))
      ("threshold" (cmacs-imgedit-threshold h (truncate amount)))
      ("posterize" (cmacs-imgedit-posterize h (truncate amount)))
      ("invert" (cmacs-imgedit-invert h))
      ("grayscale" (cmacs-imgedit-grayscale h)))
    "ok"))

(cmacs-brigade-deftool imgedit-filter
    "Filter the active layer.  KIND: blur|pixelate (RADIUS), gaussian \
(RADIUS, optional SIGMA), noise (AMPLITUDE, FREQUENCY, NOISE \
value|simplex|fbm) or sharpen|edge|emboss|bloom."
    ((handle integer "Document handle")
     (kind string "Which filter")
     (radius integer "Radius for blur, gaussian and pixelate (default 2)"
             :optional t)
     (sigma number "Gaussian standard deviation (default radius / 2)"
            :optional t)
     (noise string "Noise field: value (default), simplex or fbm"
            :optional t)
     (amplitude number "Noise strength 0..1 (default 0.2)" :optional t)
     (frequency number "Noise scale; 1 = features about 16 px (default 1)"
                :optional t))
  :group 'imgedit
  :destructive t
  :undo 'cmacs-brigade-undo-capture-imgedit-edit
  :example "emacsctl tool imgedit filter --handle 1 --kind blur --radius 4"
  (let ((h (cmacs-imgedit-tools--int handle "handle"))
        (kind (cmacs-imgedit-tools--choice
               kind "kind" '("blur" "gaussian" "pixelate" "sharpen" "edge"
                             "emboss" "bloom" "noise")))
        (radius (cmacs-imgedit-tools--int radius "radius" 2))
        (field (if (or (null noise) (string-empty-p noise)) "value"
                 (cmacs-imgedit-tools--choice
                  noise "noise" '("value" "simplex" "fbm")))))
    (dolist (n (list (cons sigma "sigma") (cons amplitude "amplitude")
                     (cons frequency "frequency")))
      (unless (or (null (car n)) (numberp (car n)))
        (error "%s must be a number" (cdr n))))
    (cmacs-imgedit-push-undo h)
    (pcase kind
      ("blur" (cmacs-imgedit-blur h radius))
      ("gaussian" (cmacs-imgedit-gaussian-blur h radius sigma))
      ("pixelate" (cmacs-imgedit-pixelate h radius))
      ("sharpen" (cmacs-imgedit-sharpen h))
      ("edge" (cmacs-imgedit-edge-detect h))
      ("emboss" (cmacs-imgedit-emboss h))
      ("bloom" (cmacs-imgedit-bloom h))
      ("noise" (cmacs-imgedit-noise h (or amplitude 0.2) (or frequency 1.0)
                                    1 (intern field))))
    "ok"))

(cmacs-brigade-deftool imgedit-transform
    "Transform the whole document.  KIND: \
flip-h|flip-v|rotate-cw|rotate-ccw, or resize to WIDTH x HEIGHT with \
FILTER lanczos3 (default)|mitchell|box|bilinear|nearest."
    ((handle integer "Document handle")
     (kind string "Which transform")
     (width integer "New width, for resize" :optional t)
     (height integer "New height, for resize" :optional t)
     (filter string "Resize filter (default lanczos3)" :optional t))
  :group 'imgedit
  :destructive t
  :undo 'cmacs-brigade-undo-capture-imgedit-edit
  :example "emacsctl tool imgedit transform --handle 1 --kind rotate-cw"
  (let ((h (cmacs-imgedit-tools--int handle "handle"))
        (kind (cmacs-imgedit-tools--choice
               kind "kind" '("flip-h" "flip-v" "rotate-cw" "rotate-ccw"
                             "resize"))))
    (when (equal kind "resize")
      (unless (and (integerp width) (> width 0)
                   (integerp height) (> height 0))
        (error "resize needs a positive width and height")))
    (let ((flt (if (or (null filter) (string-empty-p filter)) "lanczos3"
                 (cmacs-imgedit-tools--choice
                  filter "filter" '("lanczos3" "mitchell" "box" "bilinear"
                                    "nearest")))))
      ;; Every layer changes, and the canvas with them.
      (cmacs-imgedit-push-document-undo h)
      (pcase kind
        ("flip-h" (cmacs-imgedit-flip h t))
        ("flip-v" (cmacs-imgedit-flip h nil))
        ("rotate-cw" (cmacs-imgedit-rotate h t))
        ("rotate-ccw" (cmacs-imgedit-rotate h nil))
        ("resize" (cmacs-imgedit-resize h width height
                                        (pcase flt
                                          ("bilinear" nil)
                                          ("nearest" t)
                                          (_ (intern flt)))))))
    "ok"))

(cmacs-brigade-deftool imgedit-draw-text
    "Draw TEXT at X,Y in the current colour (SIZE px; one undo step)."
    ((handle integer "Document handle")
     (x integer "Left edge of the text")
     (y integer "Top edge of the text")
     (text string "Text to draw")
     (size integer "Font size in pixels (default 16)" :optional t))
  :group 'imgedit
  :destructive t
  :undo 'cmacs-brigade-undo-capture-imgedit-edit
  :example "emacsctl tool imgedit draw-text --handle 1 --x 8 --y 8 \
--text Hello"
  (let ((h (cmacs-imgedit-tools--int handle "handle")))
    (cmacs-imgedit-push-undo h)
    (cmacs-imgedit-draw-text h (cmacs-imgedit-tools--int x "x")
                             (cmacs-imgedit-tools--int y "y") text
                             (cmacs-imgedit-tools--int size "size" 16))
    "drawn"))

(cmacs-brigade-deftool imgedit-add-layer
    "Append a transparent layer (becomes active); returns its index."
    ((handle integer "Document handle")
     (name string "Name for the layer" :optional t))
  :group 'imgedit
  :destructive t
  :undo 'cmacs-brigade-undo-capture-imgedit-add-layer
  :example "emacsctl tool imgedit add-layer --handle 1 --name Notes"
  (format "layer %d"
          (cmacs-imgedit-add-layer (cmacs-imgedit-tools--int handle "handle")
                                   name)))

(cmacs-brigade-deftool imgedit-set-layer
    "Set how a layer is composited (one undo step): BLEND mode, OPACITY, \
VISIBLE.  Modes: replace, normal, add, multiply, subtract, screen, \
overlay, soft-light, color-dodge, color-burn, darken, lighten, \
hard-light, difference, exclusion, divide, hue, saturation, color, \
luminosity.  OVER_CLEAR is of the whole document: whether a layer with a \
mode shows where nothing lies below it."
    ((handle integer "Document handle")
     (layer integer "Layer index, 0 is the bottom (default: the active one)"
            :optional t)
     (blend string "Blend mode" :optional t)
     (opacity number "0 to 1" :optional t)
     (visible string "yes or no" :optional t)
     (over-clear string "yes or no" :optional t))
  :group 'imgedit
  :destructive t
  :undo 'cmacs-brigade-undo-capture-imgedit-edit
  :example "emacsctl tool imgedit set-layer --handle 1 --layer 1 \
--blend multiply --opacity 0.6"
  (require 'cmacs-imgedit)
  (let* ((h (cmacs-imgedit-tools--int handle "handle"))
         (i (cmacs-imgedit-tools--int layer "layer"
                                      (cmacs-imgedit-active-layer h)))
         (mode (and blend
                    (or (cmacs-imgedit-blend-mode-code blend)
                        (error "Unknown blend mode: %s" blend)))))
    (unless (< -1 i (cmacs-imgedit-n-layers h))
      (error "There is no layer %d" i))
    (unless (or (null opacity)
                (and (numberp opacity) (<= 0 opacity 1)))
      (error "opacity must be 0 to 1"))
    (dolist (flag (list visible over-clear))
      (when flag (cmacs-imgedit-tools--choice flag "a flag" '("yes" "no"))))
    (unless (or mode opacity visible over-clear)
      (error "Nothing to set"))
    (cmacs-imgedit-push-document-undo h)
    (when mode (cmacs-imgedit-set-layer-blend h i mode))
    (when opacity (cmacs-imgedit-set-layer-opacity h i opacity))
    (when visible
      (cmacs-imgedit-set-layer-visible h i (equal visible "yes")))
    (when over-clear
      (cmacs-imgedit-set-blend-over-clear h (equal over-clear "yes")))
    (format "layer %d: blend=%s opacity=%.2f%s" i
            (cmacs-imgedit-blend-mode-name (cmacs-imgedit-layer-blend h i))
            (cmacs-imgedit-layer-opacity h i)
            (if (cmacs-imgedit-layer-visible-p h i) "" " hidden"))))

(defun cmacs-imgedit-tools--undo-clean-up (path &rest _)
  "Take away the file cleaning up PATH makes."
  (require 'cmacs-imgedit-cleanup)
  (and (stringp path) (not (string-empty-p path))
       (cmacs-brigade-undo-capture-file-arg
        (cmacs-imgedit-cleanup-name path))))

(cmacs-brigade-deftool imgedit-clean-up
    "Turn a generated picture into an asset: always a new file \
NAME-clean.png beside it, the original is not changed.  KIND pixel \
(default): enlarged, blurred pixel art to its true resolution, one pixel \
per art pixel, with a small palette and a transparent background; \
sprite: background removed, cropped; tile: made to repeat.  Returns the \
new file with the grid size and confidence found, or an error and no file \
when there is no grid."
    ((path string "The picture: png, jpg, bmp or gif")
     (kind string "pixel, sprite or tile" :optional t)
     (colors integer "Most colours for pixel, 0 for all (default 32)"
             :optional t)
     (grid number "Size of an art pixel when known (default: find it)"
           :optional t)
     (background string "yes or no: make the ground transparent (pixel; \
default yes)" :optional t))
  :group 'imgedit
  :destructive t
  :undo #'cmacs-imgedit-tools--undo-clean-up
  :async t
  :example "emacsctl tool imgedit clean-up --path ~/sprites/knight.png"
  (require 'cmacs-imgedit-cleanup)
  (when (or (null path) (string-empty-p path))
    (error "Missing path"))
  (when (and (fboundp 'cmacs-redact-file-p) (cmacs-redact-file-p path))
    (error "That file is not shown to agents"))
  (when kind
    (cmacs-imgedit-tools--choice kind "kind" '("pixel" "sprite" "tile")))
  (when background
    (cmacs-imgedit-tools--choice background "background" '("yes" "no")))
  (when colors
    (unless (and (integerp colors) (<= 0 colors 256))
      (error "colors must be 0 to 256")))
  (when (and grid (not (and (numberp grid) (>= grid 1))))
    (error "grid must be 1 or more"))
  (cmacs-imgedit-clean-up
   path
   (lambda (answer)
     (funcall done
              (if (plist-get answer :error)
                  (format "Error: %s" (plist-get answer :error))
                (cmacs-imgedit-cleanup-report answer))))
   :kind (intern (or kind "pixel")) :colors colors :grid grid
   :steps (if (equal background "no") '(alpha orphans)
            '(background alpha orphans))))

(cmacs-brigade-deftool imgedit-undo
    "Undo the last edit on the document."
    ((handle integer "Document handle"))
  :group 'imgedit
  :destructive t
  :undo 'cmacs-brigade-undo-capture-imgedit-undo
  :example "emacsctl tool imgedit undo --handle 1"
  ;; An empty undo stack is an answer, not a failure.
  (if (cmacs-imgedit-undo (cmacs-imgedit-tools--int handle "handle"))
      "undone"
    "nothing"))

(provide 'cmacs-imgedit-tools)

;;; cmacs-imgedit-tools.el ends here
