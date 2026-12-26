;;; cmacs-imgedit-tests.el --- Tests for the 2D image editor -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for the cmacs-imgedit-* C primitives (the image / sprite editor
;; model layer).  These exercise the LrgImageDocument-backed DEFUNs and run
;; headlessly -- no display required.  Skipped unless cmacs was built with
;; --with-cmacs-imgedit.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-imgedit nil t)

(defmacro cmacs-imgedit-tests--skip-unless ()
  "Skip the test unless the image editor is available."
  '(skip-unless (and (fboundp 'cmacs-imgedit-supported-p)
                     (cmacs-imgedit-supported-p))))

(defmacro cmacs-imgedit-tests--with-doc (var w h &rest body)
  "Bind VAR to a fresh WxH image handle, run BODY, then free it."
  (declare (indent 3))
  `(let ((,var (cmacs-imgedit-new ,w ,h)))
     (unwind-protect (progn ,@body)
       (cmacs-imgedit-free ,var))))

(ert-deftest cmacs-imgedit-new-dimensions ()
  (cmacs-imgedit-tests--skip-unless)
  (cmacs-imgedit-tests--with-doc h 64 48
    (should (= (cmacs-imgedit-width h) 64))
    (should (= (cmacs-imgedit-height h) 48))
    (should (= (cmacs-imgedit-n-layers h) 1))
    (should (= (cmacs-imgedit-active-layer h) 0))))

;; Pixel art (both sides <= 128) resizes nearest by default; a long
;; thin strip is not pixel art just because it is narrow.
(ert-deftest cmacs-imgedit-small-document-checks-both-sides ()
  (cmacs-imgedit-tests--skip-unless)
  (require 'cmacs-imgedit)
  (cmacs-imgedit-tests--with-doc h 64 48
    (should (cmacs-imgedit--small-document-p h)))
  (cmacs-imgedit-tests--with-doc h 128 128
    (should (cmacs-imgedit--small-document-p h)))
  (cmacs-imgedit-tests--with-doc h 64 1000
    (should-not (cmacs-imgedit--small-document-p h)))
  (cmacs-imgedit-tests--with-doc h 1000 64
    (should-not (cmacs-imgedit--small-document-p h))))

(ert-deftest cmacs-imgedit-layers ()
  (cmacs-imgedit-tests--skip-unless)
  (cmacs-imgedit-tests--with-doc h 8 8
    (should (= (cmacs-imgedit-add-layer h "Top") 1))
    (should (= (cmacs-imgedit-n-layers h) 2))
    (should (string= (cmacs-imgedit-layer-name h 1) "Top"))
    (should (cmacs-imgedit-move-layer h 1 0))
    (should (string= (cmacs-imgedit-layer-name h 0) "Top"))
    (should (= (cmacs-imgedit-duplicate-layer h 0) 1))
    (should (= (cmacs-imgedit-n-layers h) 3))
    (should (cmacs-imgedit-remove-layer h 0))
    (should (cmacs-imgedit-remove-layer h 0))
    ;; The last layer cannot be removed.
    (should-not (cmacs-imgedit-remove-layer h 0))))

(ert-deftest cmacs-imgedit-fill-and-pixel ()
  (cmacs-imgedit-tests--skip-unless)
  (cmacs-imgedit-tests--with-doc h 4 4
    (cmacs-imgedit-fill h 255 0 0 255)
    (should (equal (cmacs-imgedit-pixel-at h 0 0) '(255 0 0 255)))
    (should (equal (cmacs-imgedit-pixel-at h 3 3) '(255 0 0 255)))
    ;; Out of bounds -> nil.
    (should-not (cmacs-imgedit-pixel-at h 4 0))))

(ert-deftest cmacs-imgedit-draw-rect ()
  (cmacs-imgedit-tests--skip-unless)
  (cmacs-imgedit-tests--with-doc h 8 8
    ;; Filled blue rectangle covering the whole canvas.
    (cmacs-imgedit-set-color h 0 0 255 255)
    (cmacs-imgedit-draw-rect h 0 0 8 8 t 1)
    (should (equal (cmacs-imgedit-pixel-at h 4 4) '(0 0 255 255)))))

(ert-deftest cmacs-imgedit-flood-fill ()
  (cmacs-imgedit-tests--skip-unless)
  (cmacs-imgedit-tests--with-doc h 4 4
    (cmacs-imgedit-fill h 255 255 255 255)
    (cmacs-imgedit-flood-fill h 0 0 0 255 0 255 0)
    (should (equal (cmacs-imgedit-pixel-at h 2 2) '(0 255 0 255)))))

(ert-deftest cmacs-imgedit-layer-blend-over ()
  (cmacs-imgedit-tests--skip-unless)
  (cmacs-imgedit-tests--with-doc h 4 4
    (cmacs-imgedit-fill h 255 0 0 255)        ; layer 0 red
    (cmacs-imgedit-add-layer h "Top")
    (cmacs-imgedit-fill h 0 0 255 255)        ; layer 1 blue, OVER
    (should (equal (cmacs-imgedit-pixel-at h 0 0) '(0 0 255 255)))
    ;; Hide the top layer -> red shows through.
    (cmacs-imgedit-set-layer-visible h 1 nil)
    (should (equal (cmacs-imgedit-pixel-at h 0 0) '(255 0 0 255)))))

(ert-deftest cmacs-imgedit-undo-redo ()
  (cmacs-imgedit-tests--skip-unless)
  (cmacs-imgedit-tests--with-doc h 4 4
    (cmacs-imgedit-fill h 255 0 0 255)
    (should-not (cmacs-imgedit-can-undo-p h))
    (cmacs-imgedit-push-undo h)
    (cmacs-imgedit-fill h 0 0 255 255)
    (should (equal (cmacs-imgedit-pixel-at h 0 0) '(0 0 255 255)))
    (should (cmacs-imgedit-can-undo-p h))
    (should (cmacs-imgedit-undo h))
    (should (equal (cmacs-imgedit-pixel-at h 0 0) '(255 0 0 255)))
    (should (cmacs-imgedit-can-redo-p h))
    (should (cmacs-imgedit-redo h))
    (should (equal (cmacs-imgedit-pixel-at h 0 0) '(0 0 255 255)))))

(ert-deftest cmacs-imgedit-add-layer-rgba ()
  (cmacs-imgedit-tests--skip-unless)
  (cmacs-imgedit-tests--with-doc h 2 2
    ;; A 2x2 all-green RGBA buffer.
    (let ((rgba (apply #'unibyte-string
                       (apply #'append (make-list 4 '(0 255 0 255))))))
      (let ((idx (cmacs-imgedit-add-layer-rgba h 2 2 rgba "Pasted")))
        (should (>= idx 1))
        (should (equal (cmacs-imgedit-pixel-at h 0 0) '(0 255 0 255)))))))

(ert-deftest cmacs-imgedit-export-png-bytes ()
  (cmacs-imgedit-tests--skip-unless)
  (cmacs-imgedit-tests--with-doc h 4 4
    (cmacs-imgedit-fill h 10 20 30 255)
    (let ((png (cmacs-imgedit-export-png-bytes h)))
      (should (stringp png))
      (should (> (length png) 8))
      ;; PNG magic: 0x89 'P' 'N' 'G'.
      (should (= (aref png 0) #x89))
      (should (= (aref png 1) ?P)))))

(ert-deftest cmacs-imgedit-save-and-reopen ()
  (cmacs-imgedit-tests--skip-unless)
  (let ((path (make-temp-file "cmacs-imgedit-" nil ".png")))
    (unwind-protect
        (progn
          (cmacs-imgedit-tests--with-doc h 4 4
            (cmacs-imgedit-fill h 0 255 0 255)
            (should (cmacs-imgedit-save h path)))
          (should (file-exists-p path))
          (let ((h3 (cmacs-imgedit-open path)))
            (unwind-protect
                (progn
                  (should (= (cmacs-imgedit-width h3) 4))
                  (let ((px (cmacs-imgedit-pixel-at h3 0 0)))
                    (should (> (nth 1 px) 250))
                    (should (< (nth 0 px) 5))))
              (cmacs-imgedit-free h3))))
      (delete-file path))))

(ert-deftest cmacs-imgedit-gtk-clipboard-headless ()
  "The GTK clipboard degrades cleanly with no display: available-p nil,
get returns nil, set signals (never crashes)."
  (cmacs-imgedit-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-imgedit-clipboard-available-p))
  (skip-unless (not (cmacs-imgedit-clipboard-available-p))) ; headless only
  (should-not (cmacs-imgedit-clipboard-get-png))
  (should-error (cmacs-imgedit-clipboard-set-png "not-a-png")))

(ert-deftest cmacs-imgedit-annotation-shapes ()
  "Arrow (both directions), ellipse (outline + filled), text."
  (cmacs-imgedit-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-imgedit-draw-arrow))
  (cmacs-imgedit-tests--with-doc h 64 64
    ;; Arrow left->right: shaft and head pixels painted.
    (cmacs-imgedit-set-color h 255 0 0 255)
    (cmacs-imgedit-draw-arrow h 10 32 50 32 2)
    (should (equal (cmacs-imgedit-pixel-at h 25 32) '(255 0 0 255)))
    (should (equal (cmacs-imgedit-pixel-at h 48 32) '(255 0 0 255)))
    ;; Opposite direction: triangle winding must still fill the head.
    (cmacs-imgedit-set-color h 0 255 0 255)
    (cmacs-imgedit-draw-arrow h 50 10 10 10 2)
    (should (equal (cmacs-imgedit-pixel-at h 12 10) '(0 255 0 255)))
    ;; Ellipse outline: edge painted, centre untouched.
    (cmacs-imgedit-set-color h 0 0 255 255)
    (cmacs-imgedit-draw-ellipse h 32 48 20 8 nil 2)
    (should (equal (cmacs-imgedit-pixel-at h 12 48) '(0 0 255 255)))
    (should (equal (cmacs-imgedit-pixel-at h 32 48) '(0 0 0 0)))
    ;; Filled ellipse covers the centre.
    (cmacs-imgedit-draw-ellipse h 32 48 6 3 t 1)
    (should (equal (cmacs-imgedit-pixel-at h 32 48) '(0 0 255 255)))
    ;; Text: the embedded bitmap font sets pixels in the glyph box.
    (cmacs-imgedit-set-color h 255 255 0 255)
    (cmacs-imgedit-draw-text h 2 20 "Hi" 12)
    (should (cl-loop for x from 2 to 21 thereis
                     (cl-loop for y from 20 to 33 thereis
                              (equal (cmacs-imgedit-pixel-at h x y)
                                     '(255 255 0 255)))))))

(ert-deftest cmacs-imgedit-mouse-click-from-other-buffer ()
  "A canvas click must draw even when another window/buffer is selected.
Mouse commands run with the SELECTED window's buffer current (e.g. a side
panel after clicking a tool button); the handler must switch to the clicked
window's buffer or it silently no-ops on the panel's nil handle."
  (cmacs-imgedit-tests--skip-unless)
  (require 'cmacs-imgedit)
  (let* ((h (cmacs-imgedit-new 64 64))
         (canvas (generate-new-buffer "*imgedit-test-canvas*"))
         (panel (generate-new-buffer "*imgedit-test-panel*"))
         (cwin (frame-root-window))
         pwin)
    (unwind-protect
        (progn
          (setq pwin (split-window cwin))
          (with-current-buffer canvas
            (cmacs-imgedit-mode)
            (setq cmacs-imgedit--handle h
                  cmacs-imgedit--tool 'fill
                  cmacs-imgedit--color (list 255 0 0 255)))
          (set-window-buffer cwin canvas)
          (set-window-buffer pwin panel)
          (select-window pwin)          ; the state after a panel-button click
          (let* ((posn (list cwin 1 (cons 256 256) 0 nil 1 (cons 1 1) nil
                             (cons 256 256) (cons 512 512)))
                 (ev (list 'down-mouse-1 posn)))
            (cmacs-imgedit-mouse-1 ev))
          (should (equal (cmacs-imgedit-pixel-at h 32 32) '(255 0 0 255))))
      (when (window-live-p pwin) (delete-window pwin))
      ;; Detach the handle so killing the canvas buffer's cleanup hook does
      ;; not free it twice; free it ourselves below.
      (with-current-buffer canvas (setq cmacs-imgedit--handle nil))
      (kill-buffer canvas)
      (kill-buffer panel)
      (ignore-errors (cmacs-imgedit-free h)))))

(ert-deftest cmacs-imgedit-canvas-keymap-beats-emulation-maps ()
  "The canvas text-property keymap must win over emulation maps.
Evil (Doom) binds down-mouse-1 in its state maps, which outrank the
major-mode map — only a position `keymap' property outranks those.
Simulate that shadowing generically and assert the canvas still resolves
to the editor's handler."
  (cmacs-imgedit-tests--skip-unless)
  (require 'cmacs-imgedit)
  (let* ((h (cmacs-imgedit-new 16 16))
         (buf (generate-new-buffer "*imgedit-test-keymap*"))
         (shadow-map (make-sparse-keymap))
         ;; Key `t' = unconditionally active, like an enabled Evil state map.
         (emulation-mode-map-alists
          (cons (list (cons t shadow-map)) emulation-mode-map-alists)))
    (define-key shadow-map [down-mouse-1] #'ignore)
    (define-key shadow-map [down-mouse-3] #'ignore)
    (unwind-protect
        (progn
          ;; Without the canvas text property the emulation map shadows the
          ;; mode map — the exact pre-fix failure under Evil.
          (with-temp-buffer
            (cmacs-imgedit-mode)
            (should (eq (key-binding [down-mouse-1]) #'ignore)))
          ;; On the rendered canvas the position keymap outranks it.
          (with-current-buffer buf
            (cmacs-imgedit-mode)
            (setq cmacs-imgedit--handle h)
            (cmacs-imgedit--render)
            (should (eq (key-binding [down-mouse-1] nil nil (point-min))
                        'cmacs-imgedit-mouse-1))
            (should (eq (key-binding [down-mouse-3] nil nil (point-min))
                        'cmacs-imgedit-context-menu))))
      (with-current-buffer buf (setq cmacs-imgedit--handle nil))
      (kill-buffer buf)
      (ignore-errors (cmacs-imgedit-free h)))))

(ert-deftest cmacs-imgedit-drag-without-motion-events ()
  "A drag must commit at the RELEASE position even with no motion events.
Display backends may deliver zero mouse-movement events during
`track-mouse' (the --lrg backend did, before its mouse_moved fix); the
shape loops must then take the endpoint from the button-release event
itself instead of drawing a dot at the press position."
  (cmacs-imgedit-tests--skip-unless)
  (require 'cmacs-imgedit)
  (let* ((h (cmacs-imgedit-new 64 64))
         (canvas (generate-new-buffer "*imgedit-test-drag*"))
         (win (frame-root-window)))
    (unwind-protect
        (progn
          (with-current-buffer canvas
            (cmacs-imgedit-mode)
            (setq cmacs-imgedit--handle h
                  cmacs-imgedit--tool 'line
                  cmacs-imgedit--color (list 255 0 0 255)))
          (set-window-buffer win canvas)
          (select-window win)
          (let* ((down-posn (list win 1 (cons 64 64) 0 nil 1 (cons 1 1) nil
                                  (cons 64 64) (cons 512 512)))    ; -> (8,8)
                 (up-posn (list win 1 (cons 448 448) 0 nil 1 (cons 1 1) nil
                                (cons 448 448) (cons 512 512)))    ; -> (56,56)
                 ;; A cross-canvas drag terminates as `drag-mouse-1' with
                 ;; TWO posns: event-start = the PRESS, event-end = the
                 ;; release.  The loop must take the endpoint from
                 ;; event-end -- reading event-start rewound every drag
                 ;; to its press point (the --lrg "only a dot" bug).
                 (unread-command-events
                  (list (list 'drag-mouse-1 down-posn up-posn))))
            (cmacs-imgedit-mouse-1 (list 'down-mouse-1 down-posn)))
          ;; The line must reach the release point, not stop at the press.
          (should (equal (cmacs-imgedit-pixel-at h 56 56) '(255 0 0 255)))
          (should (equal (cmacs-imgedit-pixel-at h 32 32) '(255 0 0 255)))
          ;; A plain click (no drag detected): event-end = event-start.
          (with-current-buffer canvas
            (setq cmacs-imgedit--color (list 0 255 0 255)))
          (let* ((down2 (list win 1 (cons 64 448) 0 nil 1 (cons 1 1) nil
                              (cons 64 448) (cons 512 512)))       ; -> (8,56)
                 (unread-command-events (list (list 'mouse-1 down2 1))))
            (cmacs-imgedit-mouse-1 (list 'down-mouse-1 down2)))
          (should (equal (cmacs-imgedit-pixel-at h 8 56) '(0 255 0 255))))
      (with-current-buffer canvas (setq cmacs-imgedit--handle nil))
      (kill-buffer canvas)
      (ignore-errors (cmacs-imgedit-free h)))))

;; ── Adjustments / filters / flip / lock (headless model ops) ────────────

(ert-deftest cmacs-imgedit-tests-adjustments ()
  "Invert, brightness, grayscale, and color-replace transform pixels."
  (skip-unless (fboundp 'cmacs-imgedit-new))
  (let ((h (cmacs-imgedit-new 8 8)))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 200 100 50 255)
          (cmacs-imgedit-invert h)
          (should (equal (cmacs-imgedit-pixel-at h 4 4) '(55 155 205 255)))
          (cmacs-imgedit-fill h 100 100 100 255)
          (cmacs-imgedit-brightness h 50)
          (should (equal (cmacs-imgedit-pixel-at h 4 4) '(150 150 150 255)))
          (cmacs-imgedit-fill h 90 30 210 255)
          (cmacs-imgedit-grayscale h)
          (let ((p (cmacs-imgedit-pixel-at h 4 4)))    ; R==G==B after gray
            (should (= (nth 0 p) (nth 1 p)))
            (should (= (nth 1 p) (nth 2 p))))
          (cmacs-imgedit-fill h 10 20 30 255)
          (cmacs-imgedit-color-replace h '(10 20 30 255) '(90 80 70 255))
          (should (equal (cmacs-imgedit-pixel-at h 4 4) '(90 80 70 255))))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-flip ()
  "A whole-document horizontal flip mirrors pixels left-to-right."
  (skip-unless (fboundp 'cmacs-imgedit-new))
  (let ((h (cmacs-imgedit-new 4 1)))
    (unwind-protect
        (progn
          (cmacs-imgedit-set-pixel h 0 0 255 0 0 255)   ; red at x=0
          (cmacs-imgedit-set-pixel h 3 0 0 255 0 255)   ; green at x=3
          (cmacs-imgedit-flip h t)
          (should (equal (cmacs-imgedit-pixel-at h 3 0) '(255 0 0 255)))
          (should (equal (cmacs-imgedit-pixel-at h 0 0) '(0 255 0 255))))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-layer-lock ()
  "A locked layer refuses edits until unlocked."
  (skip-unless (fboundp 'cmacs-imgedit-set-layer-locked))
  (let ((h (cmacs-imgedit-new 4 4)))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 90 80 70 255)
          (cmacs-imgedit-set-layer-locked h 0 t)
          (should (cmacs-imgedit-layer-locked-p h 0))
          (cmacs-imgedit-fill h 1 2 3 255)              ; ignored while locked
          (should (equal (cmacs-imgedit-pixel-at h 2 2) '(90 80 70 255)))
          (cmacs-imgedit-set-layer-locked h 0 nil)
          (cmacs-imgedit-fill h 1 2 3 255)
          (should (equal (cmacs-imgedit-pixel-at h 2 2) '(1 2 3 255))))
      (cmacs-imgedit-free h))))

;; ── Transforms + pixel-buffer filters ──────────────────────────────────

(ert-deftest cmacs-imgedit-tests-transforms ()
  "Resize / crop / rotate change the document dimensions correctly."
  (skip-unless (fboundp 'cmacs-imgedit-resize))
  (let ((h (cmacs-imgedit-new 8 4)))
    (unwind-protect
        (progn
          (cmacs-imgedit-resize h 16 8)
          (should (= (cmacs-imgedit-width h) 16))
          (should (= (cmacs-imgedit-height h) 8))
          (cmacs-imgedit-crop h 2 1 10 6)
          (should (= (cmacs-imgedit-width h) 10))
          (should (= (cmacs-imgedit-height h) 6))
          (cmacs-imgedit-rotate h t)          ; 10x6 -> 6x10
          (should (= (cmacs-imgedit-width h) 6))
          (should (= (cmacs-imgedit-height h) 10)))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-pixel-filters ()
  "Threshold, posterize, and pixelate remap the active layer."
  (skip-unless (fboundp 'cmacs-imgedit-threshold))
  (let ((h (cmacs-imgedit-new 8 8)))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 200 200 200 255)
          (cmacs-imgedit-threshold h 128)
          (should (equal (cmacs-imgedit-pixel-at h 4 4) '(255 255 255 255)))
          (cmacs-imgedit-fill h 10 10 10 255)
          (cmacs-imgedit-threshold h 128)
          (should (equal (cmacs-imgedit-pixel-at h 4 4) '(0 0 0 255)))
          ;; posterize to 2 levels snaps a mid value to an endpoint
          (cmacs-imgedit-fill h 200 40 130 255)
          (cmacs-imgedit-posterize h 2)
          (let ((p (cmacs-imgedit-pixel-at h 4 4)))
            (dolist (c (list (nth 0 p) (nth 1 p) (nth 2 p)))
              (should (memq c '(0 255)))))
          ;; pixelate a checker -> a uniform block average (no crash, alpha kept)
          (cmacs-imgedit-pixelate h 8)
          (should (= (nth 3 (cmacs-imgedit-pixel-at h 4 4)) 255)))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-svg-import ()
  "Importing an SVG rect fills the active layer with its colour."
  (skip-unless (fboundp 'cmacs-imgedit-import-svg))
  (let ((svg (make-temp-file "cmie" nil ".svg"))
        (h (cmacs-imgedit-new 32 32)))
    (unwind-protect
        (progn
          (with-temp-file svg
            (insert "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"32\""
                    " height=\"32\"><rect x=\"4\" y=\"4\" width=\"24\""
                    " height=\"24\" fill=\"rgb(0,200,0)\"/></svg>"))
          (cmacs-imgedit-import-svg h svg 96)
          (let ((p (cmacs-imgedit-pixel-at h 16 16)))
            (should (> (nth 1 p) 150))    ; green channel high
            (should (< (nth 0 p) 60))))   ; red low
      (cmacs-imgedit-free h)
      (delete-file svg))))

(ert-deftest cmacs-imgedit-tests-gif-export ()
  "Export layers as an animated GIF; visibility is restored afterward."
  (skip-unless (fboundp 'cmacs-imgedit-export-gif))
  (let ((gif (make-temp-file "cmie" nil ".gif"))
        (h (cmacs-imgedit-new 16 16)))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 255 0 0 255)
          (cmacs-imgedit-add-layer h "f2") (cmacs-imgedit-fill h 0 255 0 255)
          (cmacs-imgedit-export-gif h gif 20)
          (should (> (file-attribute-size (file-attributes gif)) 0))
          ;; both layers visible again (top green shows)
          (should (equal (cmacs-imgedit-pixel-at h 8 8) '(0 255 0 255))))
      (cmacs-imgedit-free h)
      (delete-file gif))))

(ert-deftest cmacs-imgedit-tests-extended-blends ()
  "Screen lightens and multiply darkens two equal-grey layers."
  (skip-unless (fboundp 'cmacs-imgedit-set-layer-blend))
  (let ((h (cmacs-imgedit-new 4 4)))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 100 100 100 255)
          (cmacs-imgedit-add-layer h "top")
          (cmacs-imgedit-fill h 100 100 100 255)
          (cmacs-imgedit-set-layer-blend h 1 5) ; screen
          (should (> (nth 0 (cmacs-imgedit-pixel-at h 2 2)) 100))
          (cmacs-imgedit-set-layer-blend h 1 3) ; multiply
          (should (< (nth 0 (cmacs-imgedit-pixel-at h 2 2)) 100)))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-selection ()
  "Magic-wand select, constrained fill, and crop-to-selection."
  (skip-unless (fboundp 'cmacs-imgedit-select-wand))
  (let ((h (cmacs-imgedit-new 8 8)))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 255 0 0 255)             ; all red
          (cmacs-imgedit-set-color h 0 0 255 255)
          (cmacs-imgedit-draw-rect h 4 0 4 8 t 1)        ; right half blue
          (cmacs-imgedit-select-wand h 0 0 10)           ; select red half
          (should (equal (cmacs-imgedit-selection-bbox h) '(0 0 4 8)))
          (cmacs-imgedit-selection-fill h 0 255 0 255)   ; fill selection green
          (should (equal (cmacs-imgedit-pixel-at h 1 4) '(0 255 0 255)))
          (should (equal (cmacs-imgedit-pixel-at h 6 4) '(0 0 255 255)))
          (cmacs-imgedit-select-rect h 2 2 3 3)
          (cmacs-imgedit-selection-crop h)
          (should (= (cmacs-imgedit-width h) 3))
          (should (= (cmacs-imgedit-height h) 3)))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-histogram ()
  "A histogram counts every pixel into the right luma bin."
  (skip-unless (fboundp 'cmacs-imgedit-histogram))
  (let ((h (cmacs-imgedit-new 10 10)))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 128 128 128 255)
          (let ((hist (cmacs-imgedit-histogram h 0)))
            (should (= (length hist) 256))
            (should (= (aref hist 128) 100))
            (should (= (aref hist 0) 0))))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-slice-grid ()
  "Slice-to-grid turns an NxM image into COLS*ROWS frame layers."
  (skip-unless (fboundp 'cmacs-imgedit-slice-grid))
  (let ((h (cmacs-imgedit-new 4 4)))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 10 20 30 255)
          (should (cmacs-imgedit-slice-grid h 2 2))
          (should (= (cmacs-imgedit-width h) 2))
          (should (= (cmacs-imgedit-height h) 2))
          (should (= (cmacs-imgedit-n-layers h) 4)))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-palette-and-indexed ()
  "Palette extraction + colour-reduced PNG export round-trips colours."
  (skip-unless (fboundp 'cmacs-imgedit-palette))
  (let ((h (cmacs-imgedit-new 8 8))
        (png (make-temp-file "cmie-idx" nil ".png")))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 200 50 50 255)
          (cmacs-imgedit-set-color h 40 40 200 255)
          (cmacs-imgedit-draw-rect h 4 0 4 8 t 1)
          (should (>= (length (cmacs-imgedit-palette h 4)) 2))
          (cmacs-imgedit-export-indexed-png h png 4)
          (should (> (file-attribute-size (file-attributes png)) 0))
          (let ((h2 (cmacs-imgedit-open png)))
            (should (equal (cmacs-imgedit-pixel-at h2 1 4) '(200 50 50 255)))
            (cmacs-imgedit-free h2)))
      (cmacs-imgedit-free h)
      (delete-file png))))

(ert-deftest cmacs-imgedit-tests-onion-skin ()
  "Onion-skin toggling does not error and restores visibility."
  (skip-unless (fboundp 'cmacs-imgedit-onion-skin))
  (let ((h (cmacs-imgedit-new 4 4)))
    (unwind-protect
        (progn
          (cmacs-imgedit-add-layer h "f2")
          (cmacs-imgedit-onion-skin h t 0.3 0.3)
          (cmacs-imgedit-onion-skin h nil)
          (should (cmacs-imgedit-pixel-at h 2 2)))
      (cmacs-imgedit-free h))))

;; ── libregnum 0.14: SDF shapes, Gaussian blur, filtered resize, noise ──

(defun cmacs-imgedit-tests--reds (h w ht)
  "The distinct red values of the W x HT document H."
  (let (vals)
    (dotimes (y ht)
      (dotimes (x w)
        (cl-pushnew (car (cmacs-imgedit-pixel-at h x y)) vals)))
    vals))

(ert-deftest cmacs-imgedit-tests-antialias-shapes ()
  "Anti-aliased shapes get partial edge pixels; aliased ones never do."
  (cmacs-imgedit-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-imgedit-set-antialias))
  (dolist (draw (list (lambda (h) (cmacs-imgedit-draw-circle h 8 8 5 t 1))
                      (lambda (h) (cmacs-imgedit-draw-ellipse h 8 8 6 4 t 1))
                      (lambda (h) (cmacs-imgedit-draw-circle h 8 8 5 nil 2))))
    (cmacs-imgedit-tests--with-doc h 16 16
      (cmacs-imgedit-fill h 255 255 255 255)
      (cmacs-imgedit-set-color h 0 0 0 255)
      (should-not (cmacs-imgedit-antialias-p h))
      (funcall draw h)
      ;; Aliased: every pixel is the colour or the background.
      (should (null (cl-set-difference (cmacs-imgedit-tests--reds h 16 16)
                                       '(0 255)))))
    (cmacs-imgedit-tests--with-doc h 16 16
      (cmacs-imgedit-fill h 255 255 255 255)
      (cmacs-imgedit-set-color h 0 0 0 255)
      (cmacs-imgedit-set-antialias h t)
      (should (cmacs-imgedit-antialias-p h))
      (funcall draw h)
      ;; Anti-aliased: edge pixels are greys in between, alpha stays opaque
      ;; (OVER onto an opaque background), and far pixels are untouched.
      (should (cl-some (lambda (v) (< 0 v 255))
                       (cmacs-imgedit-tests--reds h 16 16)))
      (should (= (nth 3 (cmacs-imgedit-pixel-at h 8 3)) 255))
      (should (equal (cmacs-imgedit-pixel-at h 0 0) '(255 255 255 255)))))
  ;; A filled AA disc is solid in the middle.
  (cmacs-imgedit-tests--with-doc h 16 16
    (cmacs-imgedit-set-color h 0 0 0 255)
    (cmacs-imgedit-set-antialias h t)
    (cmacs-imgedit-draw-circle h 8 8 5 t 1)
    (should (equal (cmacs-imgedit-pixel-at h 8 8) '(0 0 0 255)))))

(ert-deftest cmacs-imgedit-tests-rounded-rect ()
  "A rounded rectangle leaves its corners and fills its middle."
  (cmacs-imgedit-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-imgedit-draw-rounded-rect))
  (cmacs-imgedit-tests--with-doc h 20 20
    (cmacs-imgedit-fill h 255 255 255 255)
    (cmacs-imgedit-set-color h 0 0 255 255)
    (cmacs-imgedit-draw-rounded-rect h 2 2 16 16 6 t)
    (should (equal (cmacs-imgedit-pixel-at h 10 10) '(0 0 255 255)))
    (should (equal (cmacs-imgedit-pixel-at h 10 3) '(0 0 255 255)))
    ;; The corner pixel is outside the rounding.
    (should (equal (cmacs-imgedit-pixel-at h 2 2) '(255 255 255 255)))
    (should (equal (cmacs-imgedit-pixel-at h 19 19) '(255 255 255 255)))))

(ert-deftest cmacs-imgedit-tests-gaussian-blur ()
  "A Gaussian blur spreads a dot symmetrically and keeps the far field."
  (cmacs-imgedit-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-imgedit-gaussian-blur))
  (cmacs-imgedit-tests--with-doc h 15 15
    (cmacs-imgedit-fill h 255 255 255 255)
    (cmacs-imgedit-set-pixel h 7 7 0 0 0 255)
    (should (cmacs-imgedit-gaussian-blur h 3))
    (let ((c (car (cmacs-imgedit-pixel-at h 7 7)))
          (l (car (cmacs-imgedit-pixel-at h 6 7)))
          (r (car (cmacs-imgedit-pixel-at h 8 7)))
          (u (car (cmacs-imgedit-pixel-at h 7 6)))
          (d (car (cmacs-imgedit-pixel-at h 7 8))))
      (should (< 0 c 255))                ; the dot spread out
      (should (< c l 255))                ; and fell off around it
      (should (= l r))                    ; symmetrically
      (should (= u d))
      (should (= l u)))
    (should (equal (cmacs-imgedit-pixel-at h 0 0) '(255 255 255 255))))
  ;; Nothing to do is not an error.
  (cmacs-imgedit-tests--with-doc h 4 4
    (should-not (cmacs-imgedit-gaussian-blur h 0))))

(ert-deftest cmacs-imgedit-tests-filtered-resize ()
  "Box / Lanczos shrinking averages in linear light; nearest stays crisp."
  (cmacs-imgedit-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-imgedit-gaussian-blur)) ; a 0.14 build
  (let ((checker
         (lambda (h)
           (cmacs-imgedit-fill h 255 255 255 255)
           (dotimes (y 32)
             (dotimes (x 32)
               (when (= (% (+ x y) 2) 0)
                 (cmacs-imgedit-set-pixel h x y 0 0 0 255)))))))
    (dolist (filter '(box mitchell lanczos3 "lanczos3"))
      (cmacs-imgedit-tests--with-doc h 32 32
        (funcall checker h)
        (cmacs-imgedit-resize h 8 8 filter)
        (should (= (cmacs-imgedit-width h) 8))
        (should (= (cmacs-imgedit-height h) 8))
        ;; A 1-px checkerboard is half the light: sRGB ~188, not 128.
        (let ((v (car (cmacs-imgedit-pixel-at h 4 4))))
          (should (<= 175 v 200)))))
    ;; A remainder after the whole-factor step is resized bilinearly.
    (cmacs-imgedit-tests--with-doc h 32 32
      (funcall checker h)
      (cmacs-imgedit-resize h 10 6 'lanczos3)
      (should (= (cmacs-imgedit-width h) 10))
      (should (= (cmacs-imgedit-height h) 6)))
    ;; Nearest keeps hard pixels.
    (cmacs-imgedit-tests--with-doc h 32 32
      (funcall checker h)
      (cmacs-imgedit-resize h 16 16 t)
      (should (memq (car (cmacs-imgedit-pixel-at h 3 3)) '(0 255))))))

(ert-deftest cmacs-imgedit-tests-procedural-noise ()
  "Simplex and fBm noise vary the layer, keep alpha and are seeded."
  (cmacs-imgedit-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-imgedit-gaussian-blur)) ; a 0.14 build
  (dolist (kind '(simplex fbm))
    (let ((a (cmacs-imgedit-new 24 24))
          (b (cmacs-imgedit-new 24 24)))
      (unwind-protect
          (progn
            (dolist (h (list a b))
              (cmacs-imgedit-fill h 128 128 128 200)
              (cmacs-imgedit-noise h 1.0 2.0 42 kind))
            (should (> (length (cmacs-imgedit-tests--reds a 24 24)) 4))
            (should (= (nth 3 (cmacs-imgedit-pixel-at a 5 5)) 200))
            ;; Same seed, same field.
            (dotimes (i 24)
              (should (equal (cmacs-imgedit-pixel-at a i (- 23 i))
                             (cmacs-imgedit-pixel-at b i (- 23 i))))))
        (cmacs-imgedit-free a)
        (cmacs-imgedit-free b))))
  ;; Zero amplitude changes nothing.
  (cmacs-imgedit-tests--with-doc h 8 8
    (cmacs-imgedit-fill h 100 150 200 255)
    (cmacs-imgedit-noise h 0.0 1.0 1 'simplex)
    (should (equal (cmacs-imgedit-pixel-at h 3 3) '(100 150 200 255))))
  (cmacs-imgedit-tests--with-doc h 4 4
    (should-error (cmacs-imgedit-noise h 0.2 1.0 1 'perlin)
                  :type 'cmacs-imgedit-error)))

(defun cmacs-imgedit-tests--child (form)
  "Evaluate FORM in a child Emacs and return (EXIT . OUTPUT).
For what used to crash: EXIT is a signal name when it still does."
  (with-temp-buffer
    (cons (call-process (expand-file-name invocation-name invocation-directory)
                        nil t nil "-Q" "--batch" "--eval" (format "%S" form))
          (buffer-string))))

(ert-deftest cmacs-imgedit-tests-wand-flat-canvas ()
  "The wand selects the whole of a flat canvas, however large.
Its stack was smaller than such a fill needs, and it wrote past it."
  (skip-unless (fboundp 'cmacs-imgedit-select-wand))
  (dolist (size '((64 . 64) (2400 . 1800)))
    (let ((r (cmacs-imgedit-tests--child
              `(let ((h (cmacs-imgedit-new ,(car size) ,(cdr size))))
                 (cmacs-imgedit-fill h 10 20 30 255)
                 ;; A corner, an edge and the middle grow differently.
                 (dolist (p '((0 . 0) (5 . 7)
                              (,(/ (car size) 2) . ,(/ (cdr size) 2))))
                   (cmacs-imgedit-select-wand h (car p) (cdr p) 10)
                   (princ (cmacs-imgedit-selection-bbox h)))
                 (cmacs-imgedit-free h)
                 (garbage-collect)))))
      (should (eql (car r) 0))
      (should (equal (cdr r)
                     (let ((box (format "(0 0 %d %d)" (car size) (cdr size))))
                       (concat box box box)))))))

;; ── Undo of the whole document, onion skin, blend modes (0.35) ─────────

(defun cmacs-imgedit-tests--tool (name &rest args)
  "Call the tool NAME with the plist ARGS; return its text."
  (cmacs-brigade-call-tool
   name (cl-loop for (k v) on args by #'cddr
                 collect (cons (substring (symbol-name k) 1) v))))

(defun cmacs-imgedit-tests--two-layers ()
  "A 6 x 4 document: red below, a half-covered blue layer above."
  (let ((h (cmacs-imgedit-new 6 4)))
    (cmacs-imgedit-fill h 255 0 0 255)
    (cmacs-imgedit-add-layer h "top")
    (cmacs-imgedit-set-color h 0 0 255 255)
    (cmacs-imgedit-draw-rect h 0 0 3 4 t 1)
    h))

(ert-deftest cmacs-imgedit-tests-flatten-after-enlarging ()
  "Flatten, enlarge, flatten: the composite follows the canvas.
The cached picture kept its old size and was written past its end."
  (let ((h (cmacs-imgedit-new 8 8)))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 10 20 30 255)
          (should (equal (cmacs-imgedit-pixel-at h 7 7) '(10 20 30 255)))
          (dolist (size '((512 . 300) (3 . 700) (640 . 640)))
            (cmacs-imgedit-resize h (car size) (cdr size) t)
            (should (equal (cmacs-imgedit-pixel-at
                            h (1- (car size)) (1- (cdr size)))
                           '(10 20 30 255)))
            (should (> (length (cmacs-imgedit-export-png-bytes h)) 60))))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-tool-flatten-after-enlarging ()
  "The same over the tools: save, resize larger, save."
  (skip-unless (require 'cmacs-imgedit-tools nil t))
  (let* ((dir (make-temp-file "cmacs-imgedit" t))
         (call #'cmacs-imgedit-tests--tool)
         (cmacs-brigade-auto-approve t)
         (h (string-to-number
             (substring (funcall call "imgedit_new" :width 8 :height 8) 7))))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 9 9 9 255)
          (funcall call "imgedit_save" :handle h
                   :path (expand-file-name "a.png" dir))
          (funcall call "imgedit_transform" :handle h :kind "resize"
                   :width 400 :height 300 :filter "nearest")
          (should (equal (funcall call "imgedit_save" :handle h
                                  :path (expand-file-name "b.png" dir))
                         "saved"))
          (should (string-prefix-p "400x300"
                                   (funcall call "imgedit_info" :handle h)))
          ;; One undo takes the whole transform back.
          (should (equal (funcall call "imgedit_undo" :handle h) "undone"))
          (should (string-prefix-p "8x8 "
                                   (funcall call "imgedit_info" :handle h))))
      (cmacs-imgedit-free h)
      (delete-directory dir t))))

(ert-deftest cmacs-imgedit-tests-undo-after-layer-moves ()
  "A step belongs to its layer after the stack changed."
  (let ((h (cmacs-imgedit-tests--two-layers)))
    (unwind-protect
        (progn
          ;; The step is of the upper layer, which then moves below.
          (cmacs-imgedit-push-undo h)
          (cmacs-imgedit-fill h 0 255 0 255)
          (cmacs-imgedit-move-layer h 1 0)
          (cmacs-imgedit-set-active-layer h 1)
          (should (cmacs-imgedit-undo h))
          (should (equal (cmacs-imgedit-layer-name h 0) "top"))
          (cmacs-imgedit-set-layer-visible h 1 nil)
          (should (equal (cmacs-imgedit-pixel-at h 0 0) '(0 0 255 255)))
          (should (equal (cmacs-imgedit-pixel-at h 5 0) '(0 0 0 0)))
          (cmacs-imgedit-set-layer-visible h 1 t)
          (should (equal (cmacs-imgedit-pixel-at h 0 0) '(255 0 0 255)))
          ;; A step of a layer that is gone touches no other layer.
          (cmacs-imgedit-set-active-layer h 0)
          (cmacs-imgedit-push-undo h)
          (cmacs-imgedit-remove-layer h 0)
          (should-not (cmacs-imgedit-can-undo-p h))
          (should-not (cmacs-imgedit-undo h))
          (should (equal (cmacs-imgedit-pixel-at h 0 0) '(255 0 0 255))))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-document-undo-transforms ()
  "Undoing a resize, crop, rotation or flip restores every layer."
  (dolist (change (list (lambda (h) (cmacs-imgedit-resize h 40 30 t))
                        (lambda (h) (cmacs-imgedit-crop h 1 1 2 2))
                        (lambda (h) (cmacs-imgedit-rotate h t))
                        (lambda (h) (cmacs-imgedit-flip h t))
                        (lambda (h) (cmacs-imgedit-slice-grid h 3 2))))
    (let* ((h (cmacs-imgedit-tests--two-layers))
           (before (cmacs-imgedit-export-png-bytes h)))
      (unwind-protect
          (let (after)
            (cmacs-imgedit-push-document-undo h)
            (funcall change h)
            (setq after (cmacs-imgedit-export-png-bytes h))
            (should-not (equal before after))
            (should (cmacs-imgedit-undo h))
            (should (equal (list (cmacs-imgedit-width h)
                                 (cmacs-imgedit-height h)
                                 (cmacs-imgedit-n-layers h))
                           '(6 4 2)))
            (should (equal before (cmacs-imgedit-export-png-bytes h)))
            ;; The lower layer too, not only what shows.
            (cmacs-imgedit-set-layer-visible h 1 nil)
            (should (equal (cmacs-imgedit-pixel-at h 5 3) '(255 0 0 255)))
            (cmacs-imgedit-set-layer-visible h 1 t)
            (should (cmacs-imgedit-redo h))
            (should (equal after (cmacs-imgedit-export-png-bytes h))))
        (cmacs-imgedit-free h)))))

(ert-deftest cmacs-imgedit-tests-layer-commands-undo ()
  "Deleting, merging, moving and duplicating a layer can be undone."
  (dolist (command (list (lambda ()
                           (let ((cmacs-imgedit-confirm-layer-delete nil))
                             (cmacs-imgedit-delete-layer 1)))
                         #'cmacs-imgedit-remove-active-layer
                         #'cmacs-imgedit-merge-layer-down
                         #'cmacs-imgedit-move-layer-down
                         #'cmacs-imgedit-duplicate-active-layer
                         (lambda () (cmacs-imgedit-add-layer-cmd "new"))
                         (lambda () (cmacs-imgedit-set-layer-blend-mode 13))
                         (lambda () (cmacs-imgedit-set-layer-opacity-cmd 0.2))))
    (with-temp-buffer
      (cl-letf (((symbol-function 'cmacs-imgedit--render) #'ignore))
        (let* ((h (cmacs-imgedit-tests--two-layers))
               (state (lambda ()
                        (list (cmacs-imgedit-export-png-bytes h)
                              (mapcar (lambda (i)
                                        (list (cmacs-imgedit-layer-name h i)
                                              (cmacs-imgedit-layer-blend h i)
                                              (cmacs-imgedit-layer-opacity h i)
                                              (cmacs-imgedit-layer-visible-p
                                               h i)))
                                      (number-sequence
                                       0 (1- (cmacs-imgedit-n-layers h)))))))
               (before (funcall state)))
          (setq-local cmacs-imgedit--handle h)
          (unwind-protect
              (progn
                (funcall command)
                (should-not (equal before (funcall state)))
                (cmacs-imgedit-undo-cmd)
                (should (equal before (funcall state)))
                (should-not (cmacs-imgedit-can-undo-p h)))
            (cmacs-imgedit-free h)))))))

(ert-deftest cmacs-imgedit-tests-undo-memory-bound ()
  "The number of undo steps follows from the size of the picture."
  (let ((small (cmacs-imgedit-new 16 16))
        (big (cmacs-imgedit-new 2048 1024))
        (cmacs-imgedit-undo-memory 64))
    (unwind-protect
        (progn
          (cmacs-imgedit-push-undo small)
          (should (= (cmacs-imgedit-undo-limit small) 256))
          (dotimes (_ 12) (cmacs-imgedit-push-undo big))
          (should (= (cmacs-imgedit-undo-limit big) 8))
          (let ((n 0))
            (while (cmacs-imgedit-undo big) (setq n (1+ n)))
            (should (= n 8)))
          (let ((cmacs-imgedit-undo-memory 1))
            (cmacs-imgedit-push-undo big)
            (should (= (cmacs-imgedit-undo-limit big) 4))))
      (cmacs-imgedit-free small)
      (cmacs-imgedit-free big))))

(ert-deftest cmacs-imgedit-tests-onion-skin-restores ()
  "Onion skin gives every layer its own visibility and opacity back."
  (let ((h (cmacs-imgedit-new 4 4))
        (look (lambda (h)
                (mapcar (lambda (i)
                          (list (cmacs-imgedit-layer-visible-p h i)
                                (round (* 100 (cmacs-imgedit-layer-opacity
                                               h i)))))
                        (number-sequence 0 (1- (cmacs-imgedit-n-layers h)))))))
    (unwind-protect
        (let (before)
          (dotimes (_ 3) (cmacs-imgedit-add-layer h "f"))
          (cmacs-imgedit-set-layer-opacity h 0 0.5)
          (cmacs-imgedit-set-layer-visible h 1 nil)
          (cmacs-imgedit-set-layer-opacity h 2 0.25)
          (setq before (funcall look h))
          (cmacs-imgedit-set-active-layer h 1)
          (cmacs-imgedit-onion-skin h t 0.3 0.4)
          (should (equal (funcall look h)
                         '((t 30) (t 100) (t 40) (nil 40))))
          ;; It follows the active frame, and turning it on twice is once.
          (cmacs-imgedit-set-active-layer h 3)
          (should (equal (mapcar #'car (funcall look h)) '(nil nil t t)))
          (cmacs-imgedit-onion-skin h t 0.3 0.4)
          ;; A step taken meanwhile does not remember the ghosts.
          (cmacs-imgedit-push-document-undo h)
          (cmacs-imgedit-remove-layer h 0)
          (should (cmacs-imgedit-undo h))
          (cmacs-imgedit-onion-skin h nil)
          (should (equal (funcall look h) before)))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-more-blend-modes ()
  "The ten modes from libregnum 0.34 mix as they are named."
  (let ((h (cmacs-imgedit-new 2 2)))
    (unwind-protect
        (progn
          (cmacs-imgedit-fill h 200 100 50 255)
          (cmacs-imgedit-add-layer h "top")
          (cmacs-imgedit-fill h 100 150 50 255)
          (pcase-dolist (`(,name . ,rgb)
                         '(("Darken" 100 100 50) ("Lighten" 200 150 50)
                           ("Difference" 100 50 0)
                           ("Exclusion" 144 133 81)
                           ("Divide" 255 170 255)))
            (cmacs-imgedit-set-layer-blend
             h 1 (cdr (assoc name cmacs-imgedit--blend-modes)))
            (cl-loop for got in (cmacs-imgedit-pixel-at h 0 0)
                     for want in rgb
                     do (should (<= (abs (- got want)) 1))))
          ;; Luminosity of a grey keeps the hue below: red stays largest.
          (cmacs-imgedit-fill h 60 60 60 255)
          (cmacs-imgedit-set-layer-blend h 1 19)
          (let ((px (cmacs-imgedit-pixel-at h 0 0)))
            (should (> (nth 0 px) (nth 1 px) (nth 2 px)))
            (should (<= (abs (- 60 (+ (* 0.3 (nth 0 px)) (* 0.59 (nth 1 px))
                                      (* 0.11 (nth 2 px)))))
                        2)))
          (should (= (length cmacs-imgedit--blend-modes) 20))
          (should (equal (cmacs-imgedit-blend-mode-name 7) "soft-light"))
          (should (eql (cmacs-imgedit-blend-mode-code "Hard-Light") 12))
          (should-error (cmacs-imgedit-set-layer-blend h 1 20)
                        :type 'args-out-of-range))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-blend-over-clear ()
  "Multiply over nothing shows only when asked for."
  (let ((h (cmacs-imgedit-new 2 2)))
    (unwind-protect
        (progn
          (cmacs-imgedit-add-layer h "top")
          (cmacs-imgedit-fill h 100 150 50 255)
          (cmacs-imgedit-set-layer-blend h 1 3)
          (should-not (cmacs-imgedit-blend-over-clear-p h))
          (should (= (nth 3 (cmacs-imgedit-pixel-at h 0 0)) 0))
          (cmacs-imgedit-set-blend-over-clear h t)
          (should (equal (cmacs-imgedit-pixel-at h 0 0) '(100 150 50 255))))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-imgedit-tests-set-layer-tool ()
  "imgedit_set_layer sets mode and opacity in one undo step."
  (skip-unless (require 'cmacs-imgedit-tools nil t))
  (let ((h (cmacs-imgedit-tests--two-layers))
        (cmacs-brigade-auto-approve t))
    (unwind-protect
        (progn
          (should (equal (cmacs-imgedit-tests--tool
                          "imgedit_set_layer" :handle h :layer 1
                          :blend "difference" :opacity 0.5)
                         "layer 1: blend=difference opacity=0.50"))
          (should (string-match-p "blend=difference"
                                  (cmacs-imgedit-tests--tool "imgedit_info"
                                                             :handle h)))
          (dolist (bad '((:blend "glow") (:layer 9 :blend "add")
                         (:opacity 3) nil))
            (should (string-prefix-p
                     "Error" (apply #'cmacs-imgedit-tests--tool
                                    "imgedit_set_layer" :handle h bad))))
          (should (cmacs-imgedit-undo h))
          (should (= (cmacs-imgedit-layer-blend h 1) 1))
          (should-not (cmacs-imgedit-can-undo-p h)))
      (cmacs-imgedit-free h))))

(defun cmacs-imgedit-tests--wait (done)
  "Run the main loop until DONE returns non-nil, a minute at most."
  (let ((deadline (+ (float-time) 60)) got)
    (while (and (not (setq got (funcall done))) (< (float-time) deadline))
      (accept-process-output nil 0.02)
      (when (fboundp 'cmacs-glib-iteration) (cmacs-glib-iteration)))
    got))

(defconst cmacs-imgedit-tests--sprite
  '("....................."
    "......kkkkkkk........"
    ".....krrrrrrrk......."
    "....krrwwrrrrrk......"
    "....krwwrrrrrrk......"
    "....krrrrrrrrrk......"
    "....kkkkkkkkkkk......"
    ".....kskskssk........"
    ".....kssssssk........"
    "......kkkkkk........."
    ".....kbbbbbbk........"
    "....kbbybbybbk......."
    "....kbbbbbbbbk......."
    "....kskbbbbksk......."
    ".....kkbkkbkk........"
    "......kbkkbk........."
    ".....kgkk.kgkk......."
    ".....kkkk.kkkk......."
    ".....................")
  "A small figure, one letter per pixel.")

(defconst cmacs-imgedit-tests--sprite-colors
  '((?. 236 232 220) (?k 32 24 44) (?r 204 52 52) (?w 250 240 230)
    (?s 236 180 132) (?b 52 92 196) (?y 244 208 64) (?g 96 72 56)))

(defun cmacs-imgedit-tests--fake-pixel-art (file size &optional rough)
  "Write the sprite to FILE as a generator would: SIZE times as large,
blurred, noisy, in thousands of colours; ROUGH makes that much worse.
Return (WIDTH . HEIGHT) of the sprite."
  (let* ((rows cmacs-imgedit-tests--sprite)
         (w (length (car rows))) (ht (length rows))
         (h (cmacs-imgedit-new w ht)))
    (unwind-protect
        (progn
          (cl-loop for row in rows for y from 0 do
                   (cl-loop for ch across row for x from 0
                            do (apply #'cmacs-imgedit-set-pixel h x y
                                      (append (cdr (assq ch cmacs-imgedit-tests--sprite-colors))
                                              '(255)))))
          (cmacs-imgedit-resize h (* size w) (* size ht) t)
          (cmacs-imgedit-gaussian-blur h 2 1.0)
          (cmacs-imgedit-noise h 0.12 9.0 7 'simplex)
          (when rough
            (cmacs-imgedit-gaussian-blur h 6 3.5)
            (cmacs-imgedit-noise h 0.45 14.0 3 'simplex)
            (cmacs-imgedit-noise h 0.25 1.0 5 'fbm))
          (cmacs-imgedit-save h file))
      (cmacs-imgedit-free h))
    (cons w ht)))

(ert-deftest cmacs-imgedit-tests-clean-up-pixel-art ()
  "Enlarged, blurred, noisy pixel art comes back at its true size.
The original is not changed and no file is ever written over."
  (let* ((dir (make-temp-file "cmacs-imgedit" t))
         (file (expand-file-name "fake.png" dir))
         (true (cmacs-imgedit-tests--fake-pixel-art file 11))
         (sum (lambda () (with-temp-buffer
                           (set-buffer-multibyte nil)
                           (insert-file-contents-literally file)
                           (secure-hash 'sha256 (current-buffer)))))
         (before (funcall sum)) answers)
    (unwind-protect
        (progn
          (dotimes (_ 2)
            (cmacs-imgedit-clean-up file (lambda (a) (push a answers)))
            (let ((n (length answers)))
              (cmacs-imgedit-tests--wait (lambda () (> (length answers) n)))))
          (setq answers (nreverse answers))
          (should-not (plist-get (car answers) :error))
          (should (equal (mapcar (lambda (a) (file-name-nondirectory
                                              (plist-get a :file)))
                                 answers)
                         '("fake-clean.png" "fake-clean-2.png")))
          (let ((a (car answers)))
            (should (= (plist-get a :source-width) (* 11 (car true))))
            (should (< (abs (- (plist-get a :grid) 11)) 0.1))
            (should (<= (plist-get a :colors) 32))
            (should (equal (cons (plist-get a :width) (plist-get a :height))
                           true))
            ;; The figure is there, the ground is not.
            (let ((h (cmacs-imgedit-open (plist-get a :file))))
              (unwind-protect
                  (progn
                    (should (= (nth 3 (cmacs-imgedit-pixel-at h 0 0)) 0))
                    (let ((px (cmacs-imgedit-pixel-at h 8 12)))
                      (should (= (nth 3 px) 255))
                      (should (> (nth 2 px) (nth 0 px)))))
                (cmacs-imgedit-free h))))
          (should (equal before (funcall sum)))
          (should-error (cmacs-imgedit-clean-up
                         file #'ignore :out (plist-get (car answers) :file)))
          ;; Nothing of the work is left lying around.
          (should (equal (directory-files dir nil "\\`[^.]\\|clean-")
                         '("fake-clean-2.png" "fake-clean.png" "fake.png"))))
      (delete-directory dir t))))

(defun cmacs-imgedit-tests--sprite-errors (file)
  "How the picture FILE differs from the sprite it should be.
A list of (X Y WANTED GOT), one per wrong pixel: the ground must be
transparent, everything else opaque and close to the colour drawn."
  (let ((h (cmacs-imgedit-open file)) wrong)
    (unwind-protect
        (cl-loop
         for row in cmacs-imgedit-tests--sprite for y from 0 do
         (cl-loop
          for ch across row for x from 0
          for want = (cdr (assq ch cmacs-imgedit-tests--sprite-colors))
          for got = (cmacs-imgedit-pixel-at h x y)
          unless (if (eq ch ?.) (= 0 (nth 3 got))
                   (and (= 255 (nth 3 got))
                        (< (cl-loop for a in want for b in got
                                    maximize (abs (- a b)))
                           28)))
          do (push (list x y ch got) wrong)))
      (cmacs-imgedit-free h))
    wrong))

(ert-deftest cmacs-imgedit-tests-clean-up-gives-the-sprite-back ()
  "The result is the sprite the picture was made from, pixel for pixel.
Also when grain hides the grid, and when the size is given by hand."
  (dolist (case '((11 nil nil) (22 t nil) (22 t 22)))
    (pcase-let* ((`(,size ,rough ,grid) case)
                 (dir (make-temp-file "cmacs-imgedit" t))
                 (file (expand-file-name "fake.png" dir))
                 (true (cmacs-imgedit-tests--fake-pixel-art file size rough))
                 (answer nil))
      (unwind-protect
          (progn
            (cmacs-imgedit-clean-up file (lambda (a) (setq answer a))
                                    :grid grid)
            (cmacs-imgedit-tests--wait (lambda () answer))
            (ert-info ((format "%S: %S" case answer))
              (should-not (plist-get answer :error))
              (should (equal (cons (plist-get answer :width)
                                   (plist-get answer :height))
                             true))
              (should (< (abs (- (plist-get answer :grid) size)) 0.2))
              ;; Eight colours were drawn; grain must not leave dozens.
              (should (<= (plist-get answer :colors) 12))
              (should-not (cmacs-imgedit-tests--sprite-errors
                           (plist-get answer :file)))))
        (delete-directory dir t)))))

(ert-deftest cmacs-imgedit-tests-clean-up-without-a-grid ()
  "Pictures that are no pixel art are refused, and no file is written."
  (let* ((dir (make-temp-file "cmacs-imgedit" t))
         (file (expand-file-name "photo.png" dir)))
    (unwind-protect
        ;; Smooth shading, soft discs and grain: edges, but no grid.
        (dotimes (k 8)
          (let ((h (cmacs-imgedit-new (+ 200 (* 37 k)) (+ 180 (* 23 k))))
                (answer nil))
            (cmacs-imgedit-gradient h '(40 90 160 255) '(230 190 140 255)
                                    (cl-oddp k))
            (cmacs-imgedit-set-antialias h t)
            (dotimes (j (1+ (* 2 k)))
              (cmacs-imgedit-set-color
               h (mod (* 71 (1+ j)) 256) (mod (* 113 (+ j k)) 256)
               (mod (* 37 j) 256) 255)
              (cmacs-imgedit-draw-circle h (mod (* 97 (1+ j)) 200)
                                         (mod (* 61 (1+ j)) 180)
                                         (+ 12 (* 5 j)) t 1))
            (cmacs-imgedit-noise h (* 0.06 k) 9.0 5 'simplex)
            (cmacs-imgedit-save h file)
            (cmacs-imgedit-free h)
            (cmacs-imgedit-clean-up file (lambda (a) (setq answer a)))
            (cmacs-imgedit-tests--wait (lambda () answer))
            (ert-info ((format "picture %d: %S" k answer))
              (should (string-match-p "No pixel grid"
                                      (or (plist-get answer :error) "")))
              (should (equal (directory-files dir nil "[^.]")
                             '("photo.png"))))))
      (delete-directory dir t))))

(ert-deftest cmacs-imgedit-tests-clean-up-failure ()
  "A file that is no picture is an answer, and leaves nothing behind."
  (let* ((dir (make-temp-file "cmacs-imgedit" t))
         (file (expand-file-name "not.png" dir)) answer)
    (unwind-protect
        (progn
          (write-region "\211PNG\r\n\032\nnonsense" nil file nil 'silent)
          (cmacs-imgedit-clean-up file (lambda (a) (setq answer a)))
          (cmacs-imgedit-tests--wait (lambda () answer))
          (should (stringp (plist-get answer :error)))
          (should (equal (directory-files dir nil "[^.]") '("not.png"))))
      (delete-directory dir t))))

(ert-deftest cmacs-imgedit-tests-check-asset ()
  "A truncated download is reported and kept; a good one is not."
  (let* ((dir (make-temp-file "cmacs-imgedit" t))
         (good (expand-file-name "good.png" dir))
         (cut (expand-file-name "cut.png" dir))
         (model (expand-file-name "bad.glb" dir))
         (said (make-hash-table :test 'equal)))
    (unwind-protect
        (progn
          (cmacs-imgedit-tests--fake-pixel-art good 4)
          (let ((coding-system-for-write 'binary))
            (with-temp-file cut
              (set-buffer-multibyte nil)
              (insert-file-contents-literally good)
              (delete-region (/ (point-max) 2) (point-max)))
            (write-region "glTF but not really" nil model nil 'silent))
          (dolist (f (list good cut model))
            (should (cmacs-imgedit-check-asset
                     f (lambda (wrong) (puthash f (list wrong) said)))))
          (cmacs-imgedit-tests--wait
           (lambda () (= (hash-table-count said) 3)))
          (should (equal (gethash good said) '(nil)))
          (should (stringp (car (gethash cut said))))
          (should (stringp (car (gethash model said))))
          (should (file-exists-p cut))
          (should-not (cmacs-imgedit-check-asset "a.fbx" #'ignore)))
      (delete-directory dir t))))

;;;; Sizes, layer geometry, saving

(defun cmacs-imgedit-tests--dot (h x y rgba)
  "Add to H a layer of one RGBA pixel at X, Y; return its index."
  (let ((i (cmacs-imgedit-add-layer-rgba h 1 1 (apply #'unibyte-string rgba))))
    (cmacs-imgedit-set-layer-offset h i x y)
    i))

(defun cmacs-imgedit-tests--where (h rgba)
  "Every (X Y) of H's picture that is RGBA."
  (let (out)
    (dotimes (y (cmacs-imgedit-height h))
      (dotimes (x (cmacs-imgedit-width h))
        (when (equal (cmacs-imgedit-pixel-at h x y) rgba)
          (push (list x y) out))))
    (nreverse out)))

(ert-deftest cmacs-imgedit-tests-huge-sizes-are-errors ()
  "A size nothing can hold is refused; it was a crash in raylib."
  (cmacs-imgedit-tests--skip-unless)
  (dolist (s '((40000 40000) (2000000000 2000000000) (4294967297 1) (0 5)
               (-1 5)))
    (should-error (apply #'cmacs-imgedit-new s) :type 'cmacs-imgedit-error))
  (cmacs-imgedit-tests--with-doc h 4 3
    (dolist (f '(nil t lanczos3))
      (should-error (cmacs-imgedit-resize h 2000000000 2000000000 f)
                    :type 'cmacs-imgedit-error))
    (should-error (cmacs-imgedit-crop h 0 0 40000 40000)
                  :type 'cmacs-imgedit-error)
    ;; A sound canvas whose layers would not be: a layer far wider than it.
    (cmacs-imgedit-add-layer-rgba h 4000 1 (make-string 16000 9 nil))
    (should-error (cmacs-imgedit-resize h 16000 16000 t)
                  :type 'cmacs-imgedit-error)
    (should (equal (list (cmacs-imgedit-width h) (cmacs-imgedit-height h))
                   '(4 3)))))

(ert-deftest cmacs-imgedit-tests-transforms-keep-small-layers ()
  "A pasted picture keeps its place and size relative to the canvas.
Every transform treated a layer as a full canvas and ignored its offset."
  (cmacs-imgedit-tests--skip-unless)
  (let ((red '(255 0 0 255)))
    (dolist (f '(t nil box lanczos3))
      (cmacs-imgedit-tests--with-doc h 4 4
        (cmacs-imgedit-tests--dot h 1 2 red)
        (cmacs-imgedit-resize h 8 8 f)
        (should (equal (cmacs-imgedit-tests--where h red)
                       '((2 4) (3 4) (2 5) (3 5))))))
    (pcase-dolist (`(,what ,want)
                   `((,(lambda (h) (cmacs-imgedit-flip h t)) (4 2))
                     (,(lambda (h) (cmacs-imgedit-flip h nil)) (1 1))
                     (,(lambda (h) (cmacs-imgedit-rotate h t)) (1 1))
                     (,(lambda (h) (cmacs-imgedit-rotate h nil)) (2 4))
                     (,(lambda (h) (cmacs-imgedit-crop h 1 1 3 3)) (0 1))
                     (,(lambda (h) (cmacs-imgedit-crop h -2 -1 8 8)) (3 3))))
      (cmacs-imgedit-tests--with-doc h 6 4
        (cmacs-imgedit-tests--dot h 1 2 red)
        (funcall what h)
        (should (equal (cmacs-imgedit-tests--where h red) (list want)))))
    ;; What was cut off is gone, and a layer that filled the canvas does so
    ;; still: the drawing tools paint in its own coordinates.
    (cmacs-imgedit-tests--with-doc h 6 4
      (cmacs-imgedit-tests--dot h 5 3 red)
      (cmacs-imgedit-crop h 1 1 3 2)
      (should-not (cmacs-imgedit-tests--where h red))
      (cmacs-imgedit-set-active-layer h 0)
      (cmacs-imgedit-set-pixel h 2 1 255 0 0 255)
      (should (equal (cmacs-imgedit-tests--where h red) '((2 1)))))))

(ert-deftest cmacs-imgedit-tests-exports-leave-onion-skin-out ()
  "What is written is the picture, not the ghosts of onion skin."
  (cmacs-imgedit-tests--skip-unless)
  (let ((dir (make-temp-file "cmie-onion" t)))
    (unwind-protect
        (cmacs-imgedit-tests--with-doc h 4 4
          (cmacs-imgedit-fill h 10 20 30 255)
          (cmacs-imgedit-add-layer h "f2")
          (cmacs-imgedit-onion-skin h t 0.3 0.3)
          (let ((plain (expand-file-name "a.png" dir))
                (indexed (expand-file-name "b.png" dir))
                (bytes (expand-file-name "c.png" dir))
                (coding-system-for-write 'binary))
            (cmacs-imgedit-save h plain)
            (cmacs-imgedit-export-indexed-png h indexed 8)
            (write-region (cmacs-imgedit-export-png-bytes h) nil bytes nil
                          'silent)
            (dolist (f (list plain indexed bytes))
              (let ((r (cmacs-imgedit-open f)))
                (unwind-protect
                    (should (equal (nth 3 (cmacs-imgedit-pixel-at r 1 1)) 255))
                  (cmacs-imgedit-free r)))))
          ;; The screen still shows them.
          (should-not (equal (cmacs-imgedit-export-png-bytes h)
                             (cmacs-imgedit-export-png-bytes h t)))
          (should (< (nth 3 (cmacs-imgedit-pixel-at h 1 1)) 200)))
      (delete-directory dir t))))

(ert-deftest cmacs-imgedit-tests-save-names-and-failures ()
  "A name is taken as Emacs takes it, and a failed save spoils nothing."
  (cmacs-imgedit-tests--skip-unless)
  (let* ((dir (file-name-as-directory (make-temp-file "cmie-save" t)))
         (process-environment (cons (concat "HOME=" dir) process-environment))
         (default-directory dir))
    (unwind-protect
        (cmacs-imgedit-tests--with-doc h 4 4
          (cmacs-imgedit-fill h 1 2 3 255)
          (cmacs-imgedit-save h "rel.png")
          (should (file-exists-p (expand-file-name "rel.png" dir)))
          (cmacs-imgedit-save h "~/home.png")
          (should (file-exists-p (expand-file-name "home.png" dir)))
          (cmacs-imgedit-free (cmacs-imgedit-open "~/home.png"))
          ;; The editor's command hands on what `read-file-name' returns.
          (with-temp-buffer
            (setq-local cmacs-imgedit--handle h)
            (setq-local cmacs-imgedit--path nil)
            (cmacs-imgedit-save-cmd "~/cmd.png")
            (should (equal cmacs-imgedit--path (expand-file-name "cmd.png" dir))))
          ;; An extension nothing can write leaves the old file, and no
          ;; half a file beside it.
          (write-region "old" nil "keep.nope" nil 'silent)
          (should-error (cmacs-imgedit-save h "keep.nope")
                        :type 'cmacs-imgedit-error)
          (should (equal (with-temp-buffer (insert-file-contents "keep.nope")
                                           (buffer-string))
                         "old"))
          (should-not (directory-files dir nil "cmacs-save"))
          ;; A link is written through, and the mode is kept.
          (set-file-modes "home.png" #o600)
          (make-symbolic-link "home.png" "link.png")
          (cmacs-imgedit-save h "link.png")
          (should (file-symlink-p "link.png"))
          (should (= (file-modes "home.png") #o600)))
      (delete-directory dir t))))

(ert-deftest cmacs-imgedit-tests-ai-edits-are-one-undo-step ()
  "Whatever a model does for one instruction, one undo takes it back."
  (cmacs-imgedit-tests--skip-unless)
  (skip-unless (require 'cmacs-imgedit-ai nil t))
  (cmacs-imgedit-tests--with-doc h 4 4
    (cmacs-imgedit-fill h 100 100 100 255)
    (cmacs-imgedit-set-pixel h 0 0 255 0 0 255)
    (cmacs-imgedit-add-layer h "second")
    (cmacs-imgedit-set-active-layer h 0)
    (let (tools)
      (cl-letf (((symbol-function 'cmacs-ai-define-tool)
                 (lambda (name _doc _params fn)
                   (push (cons name fn) tools))))
        (cmacs-imgedit-ai--tools h))
      (cl-flet ((run (name json) (funcall (cdr (assoc name tools))
                                          name json "id")))
        (should (string-match-p "2 layer" (run "describe_image" "{}")))
        (should-not (cmacs-imgedit-can-undo-p h))
        (run "flip" "{\"direction\": \"vertical\"}")
        (should (equal (cmacs-imgedit-pixel-at h 0 3) '(255 0 0 255)))
        (run "adjust_brightness" "{\"delta\": 40}")
        (run "crop" "{\"x\": 0, \"y\": 0, \"width\": 2, \"height\": 2}")
        (should (= (cmacs-imgedit-width h) 2)))
      (should (cmacs-imgedit-undo h))
      (should (= (cmacs-imgedit-width h) 4))
      (should (equal (cmacs-imgedit-pixel-at h 0 0) '(255 0 0 255)))
      (should (equal (cmacs-imgedit-pixel-at h 1 1) '(100 100 100 255)))
      (should-not (cmacs-imgedit-can-undo-p h)))))

(provide 'cmacs-imgedit-tests)
;;; cmacs-imgedit-tests.el ends here
