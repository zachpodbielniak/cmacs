;;; cmacs-vidstudio-tests.el --- Tests for the video editor -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for the cmacs-vidstudio-* C primitives (the Reel-based video
;; editor model).  Timeline math and headless CPU frame rendering run with no
;; display; export tests are gated on the `ffmpeg' binary.  Skipped unless
;; cmacs was built with --with-cmacs-vidstudio.

;;; Code:

(require 'ert)
(require 'cl-lib)
;; Some tests use the Elisp layer's helpers (cmacs-vidstudio--build-from-sexp,
;; --cache-ppm) rather than only the C DEFUNs (which live in the dump).  Load
;; it so `make check-cmacs' -- which does not -l the subsystem -- has them.
;; Soft (nil t) so a vidstudio-less build still loads this file (its tests then
;; skip via cmacs-vidstudio-tests--skip-unless).
(require 'cmacs-vidstudio nil t)

(defmacro cmacs-vidstudio-tests--skip-unless ()
  '(skip-unless (and (fboundp 'cmacs-vidstudio-supported-p)
                     (cmacs-vidstudio-supported-p))))

(defmacro cmacs-vidstudio-tests--with-proj (var w h fps &rest body)
  (declare (indent 4))
  `(let ((,var (cmacs-vidstudio-new ,w ,h ,fps)))
     (unwind-protect (progn ,@body)
       (cmacs-vidstudio-free ,var))))

(ert-deftest cmacs-vidstudio-new ()
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 320 240 30.0
    (should (= (cmacs-vidstudio-width p) 320))
    (should (= (cmacs-vidstudio-height p) 240))
    (should (= (cmacs-vidstudio-n-tracks p) 1))   ; starts with one track
    (should (= (cmacs-vidstudio-total-frames p) 0))))

(ert-deftest cmacs-vidstudio-tracks-and-clips ()
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 320 240 30.0
    (let ((a (cmacs-vidstudio-add-solid-clip p 0 10 255 0 0 255))
          (b (cmacs-vidstudio-add-solid-clip p 0 10 0 0 255 255)))
      (should (>= a 0))
      (should (>= b 0))
      (should (= (cmacs-vidstudio-track-clip-count p 0) 2))
      ;; No transition: total = sum of durations.
      (should (= (cmacs-vidstudio-total-frames p) 20))
      (should (= (cmacs-vidstudio-clip-duration p a) 10))
      (should (= (cmacs-vidstudio-clip-start-frame p a) 0))
      (should (= (cmacs-vidstudio-clip-start-frame p b) 10)))))

(ert-deftest cmacs-vidstudio-transition-overlap ()
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 320 240 30.0
    (let ((a (cmacs-vidstudio-add-solid-clip p 0 10 255 0 0 255))
          (b (cmacs-vidstudio-add-solid-clip p 0 10 0 0 255 255)))
      (ignore a)
      ;; Dissolve before B with a 4-frame overlap.
      (should (cmacs-vidstudio-set-transition p b 1 4 0))
      (should (= (cmacs-vidstudio-total-frames p) 16))     ; 10 + 10 - 4
      (should (= (cmacs-vidstudio-clip-start-frame p b) 6))))) ; 10 - 4

(ert-deftest cmacs-vidstudio-render-solid ()
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 64 48 30.0
    (cmacs-vidstudio-add-solid-clip p 0 10 255 0 0 255)  ; full-frame red
    (let ((px (cmacs-vidstudio-frame-pixel p 0 32 24)))
      (should px)
      (should (> (nth 0 px) 250))     ; red
      (should (< (nth 2 px) 5)))))    ; not blue

(ert-deftest cmacs-vidstudio-two-track-composite ()
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 64 48 30.0
    (cmacs-vidstudio-add-solid-clip p 0 10 255 0 0 255)  ; track 0: red
    (let ((t1 (cmacs-vidstudio-add-track p)))
      (cmacs-vidstudio-add-solid-clip p t1 10 0 0 255 255) ; track 1: blue over
      (let ((px (cmacs-vidstudio-frame-pixel p 0 32 24)))
        (should px)
        (should (> (nth 2 px) 250))   ; blue wins (opaque, on top)
        (should (< (nth 0 px) 5))))))

(ert-deftest cmacs-vidstudio-effect-and-text ()
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 64 48 30.0
    (let ((a (cmacs-vidstudio-add-solid-clip p 0 10 100 150 200 255)))
      (should (cmacs-vidstudio-add-effect p a 0))         ; blur
      (should (cmacs-vidstudio-add-effect p a 3))         ; vignette
      ;; Still renders a frame after effects.
      (should (cmacs-vidstudio-frame-pixel p 0 10 10)))
    (let ((tx (cmacs-vidstudio-add-text-clip p 0 "Title" 10 255 255 255 255)))
      (should (>= tx 0)))))

(ert-deftest cmacs-vidstudio-split ()
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 64 48 30.0
    (let* ((a (cmacs-vidstudio-add-solid-clip p 0 20 0 255 0 255))
           (tail (cmacs-vidstudio-split-clip p a 8)))
      (should tail)
      (should (= (cmacs-vidstudio-clip-duration p a) 8))
      (should (= (cmacs-vidstudio-clip-duration p tail) 12))
      (should (= (cmacs-vidstudio-track-clip-count p 0) 2))
      ;; Total length is preserved by the split.
      (should (= (cmacs-vidstudio-total-frames p) 20)))))

(ert-deftest cmacs-vidstudio-remove-ripple ()
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 64 48 30.0
    (let ((a (cmacs-vidstudio-add-solid-clip p 0 10 255 0 0 255))
          (b (cmacs-vidstudio-add-solid-clip p 0 10 0 255 0 255)))
      (ignore b)
      (should (cmacs-vidstudio-remove-clip p a t))   ; ripple
      (should (= (cmacs-vidstudio-track-clip-count p 0) 1))
      (should (= (cmacs-vidstudio-total-frames p) 10)))))

(ert-deftest cmacs-vidstudio-render-png ()
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 64 48 30.0
    (cmacs-vidstudio-add-solid-clip p 0 5 10 20 30 255)
    (let ((png (cmacs-vidstudio-render-png p 0)))
      (should (stringp png))
      (should (> (length png) 8))
      (should (= (aref png 0) #x89))
      (should (= (aref png 1) ?P)))))

(ert-deftest cmacs-vidstudio-export-gif ()
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (executable-find "ffmpeg"))  ; reel video path uses ffmpeg tooling
  (cmacs-vidstudio-tests--with-proj p 64 48 30.0
    (cmacs-vidstudio-add-solid-clip p 0 6 200 100 50 255)
    (let ((path (make-temp-file "cmacs-vidstudio-" nil ".gif")))
      (unwind-protect
          (progn
            (should (cmacs-vidstudio-export-gif p path))
            (should (file-exists-p path))
            (should (> (file-attribute-size (file-attributes path)) 0)))
        (delete-file path)))))

(ert-deftest cmacs-vidstudio-render-ppm ()
  "PPM preview: P6 magic, downscale honours MAX-WIDTH, pixels real."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-vidstudio-render-ppm))
  (cmacs-vidstudio-tests--with-proj p 640 360 30.0
    (cmacs-vidstudio-add-solid-clip p 0 5 200 30 30 255)
    ;; Full size.
    (let ((d (cmacs-vidstudio-render-ppm p 0 nil)))
      (should (string-prefix-p "P6\n640 360\n255\n" d))
      (should (= (length d) (+ 15 (* 640 360 3)))))
    ;; Downscaled to 320 wide (aspect kept -> 180 high).
    (let ((d (cmacs-vidstudio-render-ppm p 0 320)))
      (should (string-prefix-p "P6\n320 180\n255\n" d))
      ;; A pixel from the body matches the solid clip (red-ish).
      (let ((off 15))                   ; header length
        (should (> (aref d off) 150))         ; R
        (should (< (aref d (+ off 1)) 80))))  ; G
    ;; MAX-WIDTH larger than the frame: no upscale.
    (let ((d (cmacs-vidstudio-render-ppm p 0 4096)))
      (should (string-prefix-p "P6\n640 360\n255\n" d)))))

(ert-deftest cmacs-vidstudio-async-video-decode ()
  "Video import must not block: placeholder until the worker decodes.
Adding a video clip returns after the (fast) probe; the preview
composites a dark placeholder while a worker thread decodes; readiness
flips once the decode lands and real frames replace the placeholder."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (and (executable-find "ffmpeg") (executable-find "ffprobe")))
  (let ((clip (make-temp-file "cmacs-vidstudio-clip" nil ".mp4")))
    (unwind-protect
        (progn
          (should (zerop (call-process
                          "ffmpeg" nil nil nil "-y" "-v" "error"
                          "-f" "lavfi" "-i"
                          "testsrc=duration=2:size=128x72:rate=30" clip)))
          (cmacs-vidstudio-tests--with-proj p 128 72 30.0
            (let* ((t0 (float-time))
                   (id (cmacs-vidstudio-add-video-clip p 0 clip 60)))
              ;; Import returns in probe time, not decode time.
              (should (< (- (float-time) t0) 2.0))
              (should (>= id 0))
              ;; Rendering during the decode must not block on the clip.
              (should (stringp (cmacs-vidstudio-render-png p 0)))
              ;; The worker finishes; readiness becomes t.
              (let ((deadline (+ (float-time) 30.0)))
                (while (and (not (cmacs-vidstudio-clip-ready-p p id))
                            (< (float-time) deadline))
                  (sleep-for 0.1)))
              (should (cmacs-vidstudio-clip-ready-p p id))
              ;; Real frames now: testsrc content is not the placeholder.
              (should-not (equal (cmacs-vidstudio-frame-pixel p 0 64 36)
                                 '(24 24 24 255))))))
      (delete-file clip))))

;; ── Import: whole-video + in/out slicing ───────────────────────────────

(defun cmacs-vidstudio-tests--make-video (path secs fps)
  "Write a SECS-second test video at PATH (FPS), or return nil if no ffmpeg."
  (and (executable-find "ffmpeg")
       (zerop (call-process
               "ffmpeg" nil nil nil "-y" "-f" "lavfi" "-i"
               (format "testsrc=duration=%s:size=160x120:rate=%s" secs fps)
               "-pix_fmt" "yuv420p" path))
       path))

(ert-deftest cmacs-vidstudio-tests-import-whole-and-slice ()
  "Blank in/out imports the whole video; in/out slices it; frames match."
  (cmacs-vidstudio-tests--skip-unless)
  (let ((v (make-temp-file "cmvs-import" nil ".mp4")))
    (unless (cmacs-vidstudio-tests--make-video v 4 30)
      (delete-file v) (ert-skip "ffmpeg not available"))
    (unwind-protect
        (cmacs-vidstudio-tests--with-proj p 160 120 30.0
          ;; whole video: 4 s * 30 fps = 120 frames
          (let ((id (cmacs-vidstudio-add-video-clip p 0 v nil nil nil)))
            (should (= (cmacs-vidstudio-clip-duration p id) 120)))
          ;; slice 1..2.5 s -> 1.5 s -> 45 frames
          (let ((id (cmacs-vidstudio-add-video-clip p 0 v nil 1.0 2.5)))
            (should (= (cmacs-vidstudio-clip-duration p id) 45)))
          ;; out before in is a fat-finger: keep IN, run to source end (never
          ;; zero/negative frames) -- here 3..4 s = 30 frames.
          (let ((id (cmacs-vidstudio-add-video-clip p 0 v nil 3.0 1.0)))
            (should (= (cmacs-vidstudio-clip-duration p id) 30)))
          ;; back-compat: a positive DURATION with no in/out = that many frames
          (let ((id (cmacs-vidstudio-add-video-clip p 0 v 60)))
            (should (= (cmacs-vidstudio-clip-duration p id) 60))))
      (delete-file v))))

(defun cmacs-vidstudio-tests--solid-png (path r g b)
  "Write a 100x100 solid RGB PNG to PATH (via imgedit); return PATH."
  (let ((h (cmacs-imgedit-new 100 100)))
    (cmacs-imgedit-fill h r g b 255)
    (cmacs-imgedit-save h path)
    (cmacs-imgedit-free h)
    path))

(ert-deftest cmacs-vidstudio-trim-in-out ()
  "Re-slicing a video clip's in/out points recomputes its on-timeline length;
the on-timeline duration is independent of the slice; both round-trip through
serialization."
  (skip-unless (executable-find "ffmpeg"))
  (let ((vid (make-temp-file "vs-clip" nil ".mp4")))
    (unwind-protect
        (progn
          (call-process "ffmpeg" nil nil nil "-y" "-v" "error" "-f" "lavfi"
                        "-i" "color=c=red:s=64x48:d=2:r=30"
                        "-pix_fmt" "yuv420p" vid)
          (let ((h (cmacs-vidstudio-new 64 48 30.0)))
            (unwind-protect
                (let ((id (cmacs-vidstudio-add-video-clip h 0 vid nil)))
                  (should (equal (cmacs-vidstudio-clip-slice h id)
                                 '(0.0 2.0 2.0)))
                  (should (= (cmacs-vidstudio-clip-duration h id) 60))
                  ;; re-slice to a 1s window -> duration follows
                  (should (cmacs-vidstudio-set-clip-trim h id 0.5 1.5))
                  (should (equal (cmacs-vidstudio-clip-slice h id)
                                 '(0.5 1.5 2.0)))
                  (should (= (cmacs-vidstudio-clip-duration h id) 30))
                  ;; on-timeline duration is independent (freeze-hold)
                  (should (cmacs-vidstudio-set-clip-duration h id 90))
                  (should (= (cmacs-vidstudio-clip-duration h id) 90))
                  (should (equal (cmacs-vidstudio-clip-slice h id)
                                 '(0.5 1.5 2.0)))
                  ;; both round-trip through serialize/reload
                  (let ((h2 (cmacs-vidstudio--build-from-sexp
                             (car (read-from-string
                                   (cmacs-vidstudio-serialize h))))))
                    (unwind-protect
                        (progn
                          (should (equal (cmacs-vidstudio-clip-slice h2 id)
                                         '(0.5 1.5 2.0)))
                          (should (= (cmacs-vidstudio-clip-duration h2 id) 90)))
                      (cmacs-vidstudio-free h2))))
              (cmacs-vidstudio-free h))))
      (ignore-errors (delete-file vid)))))

(ert-deftest cmacs-vidstudio-picture-in-picture ()
  "A clip with a destination box renders as an overlay window (video-in-
video), compositing over the tracks beneath it, and the box survives a
serialize/reload round-trip."
  (skip-unless (fboundp 'cmacs-imgedit-new))
  (let* ((red (cmacs-vidstudio-tests--solid-png
               (make-temp-file "vs-red" nil ".png") 200 0 0))
         (green (cmacs-vidstudio-tests--solid-png
                 (make-temp-file "vs-green" nil ".png") 0 200 0))
         (h (cmacs-vidstudio-new 100 100 30.0)))
    (unwind-protect
        (progn
          (cmacs-vidstudio-add-image-clip h 0 red 30)             ; red base
          (let ((ov (cmacs-vidstudio-add-image-clip
                     h (cmacs-vidstudio-add-track h) green 30)))  ; green overlay
            (should (cmacs-vidstudio-set-clip-box h ov 60 60 30 30))
            ;; base shows outside the box; overlay shows inside it
            (should (equal (cmacs-vidstudio-frame-pixel h 0 10 10)
                           '(200 0 0 255)))
            (should (equal (cmacs-vidstudio-frame-pixel h 0 75 75)
                           '(0 200 0 255)))
            ;; box round-trips through serialization
            (should (string-match-p "(box 60 60 30 30)"
                                    (cmacs-vidstudio-serialize h)))
            ;; clearing the box (w/h 0) restores the full frame
            (should (cmacs-vidstudio-set-clip-box h ov 0 0 0 0))
            (should (equal (cmacs-vidstudio-frame-pixel h 0 10 10)
                           '(0 200 0 255)))))
      (cmacs-vidstudio-free h)
      (ignore-errors (delete-file red) (delete-file green)))))

;; ── Per-clip transform / effect / export setters ───────────────────────

(ert-deftest cmacs-vidstudio-tests-clip-setters ()
  "Opacity, transform, blend, effect-param, and video-only guards."
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 64 48 30.0
    (let ((id (cmacs-vidstudio-add-solid-clip p 0 30 200 40 40 255)))
      (should (cmacs-vidstudio-set-opacity p id 0.5))
      (should (cmacs-vidstudio-set-transform p id 5 5 2.0 2.0))
      (should (cmacs-vidstudio-set-rotation p id 0.5))
      (should (cmacs-vidstudio-set-anchor p id 0.0 0.0))
      (should (cmacs-vidstudio-set-blend-mode p id 5))
      ;; video-only setters return nil on a solid clip
      (should (null (cmacs-vidstudio-set-video-rate p id 2.0)))
      (should (null (cmacs-vidstudio-set-video-fit p id 2)))
      ;; effect param after adding an effect
      (cmacs-vidstudio-add-effect p id 0)         ; blur, index 0
      (should (cmacs-vidstudio-set-effect-param p id 0 (cons "radius" 8.0)))
      ;; bad effect index -> nil
      (should (null (cmacs-vidstudio-set-effect-param p id 9
                                                      (cons "radius" 1.0)))))))

(ert-deftest cmacs-vidstudio-tests-export-still ()
  "A still export writes a decodable image file."
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 32 24 30.0
    (cmacs-vidstudio-add-solid-clip p 0 10 10 200 50 255)
    (let ((png (make-temp-file "cmvs-still" nil ".png")))
      (unwind-protect
          (progn
            (cmacs-vidstudio-export-still p 0 png)
            (should (> (file-attribute-size (file-attributes png)) 0)))
        (delete-file png)))))

;; ── Audio lane ─────────────────────────────────────────────────────────

(ert-deftest cmacs-vidstudio-tests-audio ()
  "Add an audio file, tweak it, mix + export a WAV, then remove it."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (executable-find "ffmpeg"))
  (let ((tone (make-temp-file "cmvs-tone" nil ".wav")))
    (unless (zerop (call-process "ffmpeg" nil nil nil "-y" "-f" "lavfi" "-i"
                                 "sine=frequency=440:duration=1" "-ar" "44100"
                                 tone))
      (delete-file tone) (ert-skip "ffmpeg tone gen failed"))
    (unwind-protect
        (cmacs-vidstudio-tests--with-proj p 32 24 30.0
          (cmacs-vidstudio-add-solid-clip p 0 30 20 20 20 255)
          (let ((aid (cmacs-vidstudio-add-audio-file p tone 0 0.8 0.0 0.0)))
            (should (>= aid 0))
            (should (= (cmacs-vidstudio-audio-count p) 1))
            (should (cmacs-vidstudio-set-audio-volume p aid 0.5))
            (should (cmacs-vidstudio-set-audio-fade p aid (cons 0.2 0.2)))
            (let ((wav (make-temp-file "cmvs-mix" nil ".wav")))
              (unwind-protect
                  (progn
                    (cmacs-vidstudio-export-audio p wav 0)
                    (should (> (file-attribute-size (file-attributes wav)) 0)))
                (delete-file wav)))
            (should (cmacs-vidstudio-remove-audio p aid))
            (should (= (cmacs-vidstudio-audio-count p) 0))))
      (delete-file tone))))

;; ── Keyframing ─────────────────────────────────────────────────────────

(ert-deftest cmacs-vidstudio-tests-keyframes ()
  "An opacity keyframe ramp animates the composited alpha per frame."
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 16 16 30.0
    (let ((id (cmacs-vidstudio-add-solid-clip p 0 30 255 0 0 255)))
      ;; opacity 0 -> 1 across frames 0..29
      (cmacs-vidstudio-add-keyframe p id 0 0 0.0)
      (cmacs-vidstudio-add-keyframe p id 0 29 1.0)
      (should (= (cmacs-vidstudio-keyframe-count p id) 2))
      (let ((a0 (nth 3 (cmacs-vidstudio-frame-pixel p 0 8 8)))
            (a15 (nth 3 (cmacs-vidstudio-frame-pixel p 15 8 8)))
            (a29 (nth 3 (cmacs-vidstudio-frame-pixel p 29 8 8))))
        (should (< a0 20))          ; ~transparent at the start
        (should (and (> a15 90) (< a15 170)))  ; ~half-way
        (should (> a29 240)))       ; ~opaque at the end
      ;; clearing restores the static default (opaque)
      (cmacs-vidstudio-clear-keyframes p id)
      (should (= (cmacs-vidstudio-keyframe-count p id) 0))
      (should (> (nth 3 (cmacs-vidstudio-frame-pixel p 0 8 8)) 240)))))

;; ── What a clip is saved with ─────────────────────────────────────────

(defun cmacs-vidstudio-tests--reopened (p)
  "Serialize P, build it again, and return (TEXT . TEXT-OF-THE-COPY)."
  (let* ((text (cmacs-vidstudio-serialize p))
         (q (cmacs-vidstudio--build-from-sexp (car (read-from-string text)))))
    (unwind-protect (cons text (cmacs-vidstudio-serialize q))
      (cmacs-vidstudio-free q))))

(ert-deftest cmacs-vidstudio-anchor-is-saved ()
  "The point a clip turns about comes back with it."
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 64 48 30.0
    (let ((id (cmacs-vidstudio-add-solid-clip p 0 30 200 40 40 255)))
      (should-not (string-search "(anchor" (cmacs-vidstudio-serialize p)))
      (cmacs-vidstudio-set-anchor p id 0.0 0.25)
      (pcase-let ((`(,was . ,is) (cmacs-vidstudio-tests--reopened p)))
        (should (string-search "(anchor 0 0.25)" was))
        (should (equal was is))))))

(ert-deftest cmacs-vidstudio-video-settings-are-saved ()
  "A video clip's fit, rate and looping come back with it.
They were set, and gone when the project was opened again."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (executable-find "ffmpeg"))
  (let ((clip (make-temp-file "cmacs-vidstudio-" nil ".mp4")))
    (unwind-protect
        (progn
          (skip-unless
           (eql 0 (call-process "ffmpeg" nil nil nil "-y" "-f" "lavfi" "-i"
                                "testsrc=size=32x32:rate=30:duration=1"
                                "-pix_fmt" "yuv420p" clip)))
          (cmacs-vidstudio-tests--with-proj p 64 48 30.0
            (let ((id (cmacs-vidstudio-add-video-clip p 0 clip nil 0.0 1.0)))
              (should (>= id 0))
              (should-not (string-match-p "(fit\\|(rate\\|(loop"
                                          (cmacs-vidstudio-serialize p)))
              (should (cmacs-vidstudio-set-video-fit p id 0))
              (should (cmacs-vidstudio-set-video-rate p id 0.5))
              (should (cmacs-vidstudio-set-video-loop p id t))
              (pcase-let ((`(,was . ,is) (cmacs-vidstudio-tests--reopened p)))
                (dolist (form '("(fit 0)" "(rate 0.5)" "(loop t)"))
                  (should (string-search form was)))
                (should (equal was is))))))
      (delete-file clip))))

(ert-deftest cmacs-vidstudio-caption-without-a-colour-is-white ()
  "It was drawn in black, which on the usual background is nothing."
  (cmacs-vidstudio-tests--skip-unless)
  (let ((srt (make-temp-file "cmacs-vidstudio-" nil ".srt"
                             "1\n00:00:00,000 --> 00:00:02,000\nHELLO\n")))
    (unwind-protect
        (cmacs-vidstudio-tests--with-proj p 160 90 30.0
          (cmacs-vidstudio-add-caption p 0 srt 10)
          (cmacs-vidstudio-add-caption p 0 srt 10 '(24))
          (cmacs-vidstudio-add-caption p 0 srt 10 '(24 10 20 30 40))
          (let ((text (cmacs-vidstudio-serialize p)))
            (should (= 2 (1- (length (split-string
                                      text "(color 255 255 255 255)")))))
            (should (string-search "(color 10 20 30 40)" text))))
      (delete-file srt))))

;; ── Save / load (.vstudio) round-trip ──────────────────────────────────

(ert-deftest cmacs-vidstudio-tests-serialize-roundtrip ()
  "serialize -> build-from-sexp -> serialize is bit-identical."
  (cmacs-vidstudio-tests--skip-unless)
  (require 'cmacs-vidstudio)
  (cmacs-vidstudio-tests--with-proj p 320 240 30.0
    (let ((id (cmacs-vidstudio-add-solid-clip p 0 60 200 40 40 255)))
      (cmacs-vidstudio-set-opacity p id 0.7)
      (cmacs-vidstudio-set-blend-mode p id 2)
      (cmacs-vidstudio-set-transition p id 0 12 0)
      (cmacs-vidstudio-set-transform p id 5 7 2.0 2.0 0.5)
      (cmacs-vidstudio-add-effect p id 0)
      (cmacs-vidstudio-set-effect-param p id 0 (cons "radius" 6.0))
      (cmacs-vidstudio-add-keyframe p id 3 0 1.0)
      (cmacs-vidstudio-add-keyframe p id 3 30 2.0))
    (cmacs-vidstudio-add-text-clip p 0 "Hi" 30 255 255 255 255)
    (let* ((s1 (cmacs-vidstudio-serialize p))
           (data (car (read-from-string s1)))
           (p2 (cmacs-vidstudio--build-from-sexp data))
           (s2 (cmacs-vidstudio-serialize p2)))
      (unwind-protect
          (should (string= s1 s2))
        (cmacs-vidstudio-free p2)))))

(ert-deftest cmacs-vidstudio-tests-gradient-clip ()
  "A linear gradient clip ramps dark->light top to bottom."
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 32 32 30.0
    (cmacs-vidstudio-add-gradient-clip p 0 30 '(0 0 0 255) '(255 255 255 255))
    (should (< (nth 0 (cmacs-vidstudio-frame-pixel p 0 16 2))
               (nth 0 (cmacs-vidstudio-frame-pixel p 0 16 29))))))

(ert-deftest cmacs-vidstudio-tests-shape-clip ()
  "A filled rect shape clip paints inside and is transparent outside."
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 32 32 30.0
    (cmacs-vidstudio-add-shape-rect p 0 10 8 8 16 16 '(0 255 0 255))
    (should (equal (cmacs-vidstudio-frame-pixel p 0 16 16) '(0 255 0 255)))
    (should (= (nth 3 (cmacs-vidstudio-frame-pixel p 0 2 2)) 0))))

(ert-deftest cmacs-vidstudio-tests-sequence-clips ()
  "Loop + freeze sequence clips wrap a video source and add to the timeline."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (executable-find "ffmpeg"))
  (let ((mp4 (make-temp-file "cmvs-seq" nil ".mp4")))
    (unwind-protect
        (progn
          (call-process "ffmpeg" nil nil nil "-y" "-v" "error" "-f" "lavfi"
                        "-i" "testsrc=duration=2:size=64x48:rate=30" mp4)
          (cmacs-vidstudio-tests--with-proj p 64 48 30.0
            (cmacs-vidstudio-add-loop-clip p 0 mp4 60 0.5)
            (cmacs-vidstudio-add-freeze-clip p 0 mp4 30 1.0)
            (should (= (cmacs-vidstudio-track-clip-count p 0) 2))
            (should (= (cmacs-vidstudio-total-frames p) 90))))
      (delete-file mp4))))

(ert-deftest cmacs-vidstudio-tests-rich-text-clip ()
  "An animated text clip rasterises glyphs; effects animate per character."
  (cmacs-vidstudio-tests--skip-unless)
  (cl-flet ((glyphs (h fr w ht)
              (let ((n 0) (colored 0))
                (dotimes (y ht)
                  (dotimes (x w)
                    (let ((px (cmacs-vidstudio-frame-pixel h fr x y)))
                      (when (and px (> (nth 3 px) 0))
                        (setq n (1+ n))
                        (when (> (abs (- (nth 0 px) (nth 2 px))) 40)
                          (setq colored (1+ colored)))))))
                (cons n colored))))
    ;; rainbow: glyphs render AND get per-character colours
    (cmacs-vidstudio-tests--with-proj p 200 60 30.0
      (cmacs-vidstudio-add-rich-text p 0 "HELLO WORLD" 30 28 3
                                     '(255 255 255 255))
      (let ((g (glyphs p 5 200 60)))
        (should (> (car g) 0))
        (should (> (cdr g) 0))))       ; rainbow colours present
    ;; typewriter reveals more glyphs at a later frame than at frame 0
    (cmacs-vidstudio-tests--with-proj p 200 60 30.0
      (cmacs-vidstudio-add-rich-text p 0 "HELLO WORLD" 60 28 4
                                     '(255 255 255 255))
      (should (< (car (glyphs p 0 200 60))
                 (car (glyphs p 40 200 60)))))))
(ert-deftest cmacs-vidstudio-tests-extracted-audio-serialize ()
  "Clip-extracted audio serializes (via the video path) and round-trips."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (executable-find "ffmpeg"))
  (let ((mp4 (make-temp-file "cmvs-av" nil ".mp4")))
    (unwind-protect
        (progn
          (call-process "ffmpeg" nil nil nil "-y" "-v" "error"
                        "-f" "lavfi" "-i" "testsrc=duration=2:size=64x48:rate=30"
                        "-f" "lavfi" "-i" "sine=frequency=440:duration=2"
                        "-shortest" mp4)
          (cmacs-vidstudio-tests--with-proj p 64 48 30.0
            (let ((vid (cmacs-vidstudio-add-video-clip p 0 mp4 -1.0)))
              (cmacs-vidstudio-add-audio-from-clip p vid 0 1.0))
            (let* ((s1 (cmacs-vidstudio-serialize p)))
              (should (string-match-p "extract" s1))
              (let* ((h2 (cmacs-vidstudio--build-from-sexp
                          (car (read-from-string s1))))
                     (s2 (cmacs-vidstudio-serialize h2)))
                (should (string= s1 s2))
                (cmacs-vidstudio-free h2)))))
      (delete-file mp4))))

(ert-deftest cmacs-vidstudio-tests-frame-cache ()
  "The playback frame cache returns rendered PPM and reuses it on a hit."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-vidstudio-render-ppm))
  (with-temp-buffer
    (setq cmacs-vidstudio--handle (cmacs-vidstudio-new 64 48 30.0)
          cmacs-vidstudio--preview-scale 0.5)
    (unwind-protect
        (progn
          (cmacs-vidstudio-add-solid-clip cmacs-vidstudio--handle 0 30
                                          200 50 50 255)
          (let ((fresh (cmacs-vidstudio--cache-ppm 5)))
            (should (> (length fresh) 0))
            (setq cmacs-vidstudio--frame-cache (make-hash-table :test 'eq))
            (let ((miss (cmacs-vidstudio--cache-ppm 5))    ; render + cache
                  (hit (cmacs-vidstudio--cache-ppm 5)))    ; same object
              (should (eq miss hit))
              (should (equal miss fresh)))))
      (cmacs-vidstudio-free cmacs-vidstudio--handle))))

(ert-deftest cmacs-vidstudio-tests-whole-video-duration ()
  "Whole-video import (nil/nil or -1) gets the full length; refresh is a
safe no-op on an already-resolved clip and refresh-all never errors."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (and (executable-find "ffmpeg") (executable-find "ffprobe")))
  (let ((mp4 (make-temp-file "cmvs-wv" nil ".mp4")))
    (unwind-protect
        (progn
          (call-process "ffmpeg" nil nil nil "-y" "-v" "error" "-f" "lavfi"
                        "-i" "testsrc=duration=2:size=64x48:rate=30" mp4)
          (cmacs-vidstudio-tests--with-proj p 64 48 30.0
            (let ((a (cmacs-vidstudio-add-video-clip p 0 mp4 nil nil nil))
                  (b (cmacs-vidstudio-add-video-clip p 0 mp4 -1)))
              ;; both whole-video forms -> ~2s @ 30 = ~60 frames
              (should (>= (cmacs-vidstudio-clip-duration p a) 55))
              (should (>= (cmacs-vidstudio-clip-duration p b) 55))
              ;; refresh is a no-op on an already-resolved clip
              (should-not (cmacs-vidstudio-refresh-video-duration p a))
              ;; refresh-all never errors
              (cmacs-vidstudio-refresh-video-duration p nil))))
      (delete-file mp4))))

;; ── Skeleton2D characters (libregnum 0.14) ────────────────────────────

(defconst cmacs-vidstudio-tests--face
  "rskel2d: 2
name: face
bones:
  - name: root
    length: 10
slots:
  - name: mouth
    bone: root
    attachment: mouth
    color: [1, 0, 0, 1]
skins:
  - name: default
    attachments:
      - slot: mouth
        name: mouth
        vertices:
          - [0, 0, 0, 0]
          - [20, 0, 1, 0]
          - [0, 6, 0, 1]
          - [20, 6, 1, 1]
        weights:
          - [root, 1]
          - [root, 1]
          - [root, 1]
          - [root, 1]
        triangles:
          - [0, 1, 2]
          - [1, 3, 2]
        shapes:
          - name: A
            offsets:
              - [2, 0, 14]
              - [3, 0, 14]
animations:
  - name: idle
    duration: 1
"
  "A red 20x6 mouth whose `A' blend shape drops its lower edge 14 px.
Placed at (10, 10): pixel (20, 13) is always red, (20, 24) only while
the mouth is open.")

(defmacro cmacs-vidstudio-tests--with-face (file &rest body)
  "Bind FILE to a temporary .rskel2d of the test face and run BODY."
  (declare (indent 1))
  `(let ((,file (make-temp-file "cmvs-face" nil ".rskel2d"
                                cmacs-vidstudio-tests--face)))
     (unwind-protect (progn ,@body)
       (delete-file ,file))))

(defun cmacs-vidstudio-tests--red-p (p frame x y)
  "Non-nil when FRAME of P is (mostly) red at X, Y."
  (let ((px (cmacs-vidstudio-frame-pixel p frame x y)))
    (and px (> (nth 0 px) 200) (< (nth 1 px) 60))))

(defun cmacs-vidstudio-tests--face-project (p file)
  "Black background on track 0, the face from FILE on track 1 at (10, 10)."
  (cmacs-vidstudio-add-solid-clip p 0 10 0 0 0 255)
  (cmacs-vidstudio-add-track p)
  (let ((id (cmacs-vidstudio-add-skeleton2d-clip p 1 file "idle")))
    (should (cmacs-vidstudio-set-skeleton2d-placement p id 10 10 1.0))
    id))

(defun cmacs-vidstudio-tests--write-wav (file seconds loud-until)
  "Write a mono 16-bit 8 kHz WAV FILE, SECONDS long, loud until LOUD-UNTIL."
  (let* ((rate 8000) (n (round (* seconds rate)))
         (data (make-string (* 2 n) 0)))
    (dotimes (i n)
      (let* ((v (if (< (/ (float i) rate) loud-until)
                    (round (* 20000 (sin (/ (* 2 float-pi 220 i) rate))))
                  0))
             (u (logand v #xffff)))
        (aset data (* 2 i) (logand u #xff))
        (aset data (1+ (* 2 i)) (ash u -8))))
    (cl-flet ((le32 (x) (unibyte-string (logand x #xff) (logand (ash x -8) #xff)
                                        (logand (ash x -16) #xff)
                                        (logand (ash x -24) #xff)))
              (le16 (x) (unibyte-string (logand x #xff)
                                        (logand (ash x -8) #xff))))
      (let ((coding-system-for-write 'binary))
        (with-temp-file file
          (set-buffer-multibyte nil)
          (insert "RIFF" (le32 (+ 36 (* 2 n))) "WAVEfmt " (le32 16)
                  (le16 1) (le16 1) (le32 rate) (le32 (* 2 rate)) (le16 2)
                  (le16 16) "data" (le32 (* 2 n)) data))))))

(ert-deftest cmacs-vidstudio-tests-skeleton2d-file-info ()
  "The file describes its animations, slots and bones."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-vidstudio-skeleton2d-file-info))
  (cmacs-vidstudio-tests--with-face f
    (let ((info (cmacs-vidstudio-skeleton2d-file-info f)))
      (should (equal (plist-get info :animations) '("idle")))
      (should (equal (plist-get info :slots) '("mouth")))
      (should (= (plist-get info :bones) 1))))
  (should-error (cmacs-vidstudio-skeleton2d-file-info "/nonexistent.rskel2d")
                :type 'cmacs-vidstudio-error))

(ert-deftest cmacs-vidstudio-tests-skeleton2d-clip ()
  "A skeleton clip renders, defaults to one pass, and is placeable."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-vidstudio-add-skeleton2d-clip))
  (cmacs-vidstudio-tests--with-face f
    (cmacs-vidstudio-tests--with-proj p 48 48 10.0
      (let ((id (cmacs-vidstudio-tests--face-project p f)))
        ;; One pass of the 1 s animation at 10 fps.
        (should (= (cmacs-vidstudio-clip-duration p id) 10))
        (should (cmacs-vidstudio-tests--red-p p 0 20 13))
        (should-not (cmacs-vidstudio-tests--red-p p 0 20 24))
        (should-not (cmacs-vidstudio-tests--red-p p 0 5 5))
        (let ((info (cmacs-vidstudio-skeleton2d-info p id)))
          (should (equal (plist-get info :animation) "idle"))
          (should (= (plist-get info :x) 10.0))
          (should (= (plist-get info :lip-keys) 0)))
        ;; Playback: unknown animation refused, setup pose accepted.
        (should-not (cmacs-vidstudio-set-skeleton2d-playback p id "nope"))
        (should (cmacs-vidstudio-set-skeleton2d-playback p id "" 2.0 'off))
        (let ((info (cmacs-vidstudio-skeleton2d-info p id)))
          (should-not (plist-get info :animation))
          (should (= (plist-get info :speed) 2.0))
          (should-not (plist-get info :loop)))
        ;; Not a skeleton clip.
        (should-not (cmacs-vidstudio-skeleton2d-info p 0))
        (should-not (cmacs-vidstudio-set-skeleton2d-placement p 0 1 1))))))

(ert-deftest cmacs-vidstudio-tests-skeleton2d-shape-key ()
  "A keyed `A' weight opens the mouth; clearing the keys closes it."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-vidstudio-add-skeleton2d-shape-key))
  (cmacs-vidstudio-tests--with-face f
    (cmacs-vidstudio-tests--with-proj p 48 48 10.0
      (let ((id (cmacs-vidstudio-tests--face-project p f)))
        (should (cmacs-vidstudio-add-skeleton2d-shape-key p id "mouth" "A"
                                                         0.0 1.0))
        (should (cmacs-vidstudio-tests--red-p p 0 20 24))
        (should (= (plist-get (cmacs-vidstudio-skeleton2d-info p id)
                              :shape-keys)
                   1))
        (should (cmacs-vidstudio-clear-skeleton2d-shape-keys p id))
        (should-not (cmacs-vidstudio-tests--red-p p 0 20 24))))))

(ert-deftest cmacs-vidstudio-tests-skeleton2d-lip-sync-phonemes ()
  "A phoneme alignment opens the mouth on a vowel and closes it after."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-vidstudio-skeleton2d-lip-sync))
  (cmacs-vidstudio-tests--with-face f
    (let ((csv (make-temp-file "cmvs-phon" nil ".csv"
                               "start,end,phoneme\n0,0.5,AA\n0.5,1,sil\n")))
      (unwind-protect
          (cmacs-vidstudio-tests--with-proj p 48 48 10.0
            (let ((id (cmacs-vidstudio-tests--face-project p f)))
              ;; Crossfade 0: stepped keys, so frame 2 is fully open.
              (should (> (cmacs-vidstudio-skeleton2d-lip-sync
                          p id "mouth" nil csv 0.0 nil 0.0)
                         0))
              (should (cmacs-vidstudio-tests--red-p p 2 20 24))
              (should-not (cmacs-vidstudio-tests--red-p p 8 20 24))
              ;; START shifts the line later on the clip.
              (cmacs-vidstudio-skeleton2d-lip-sync p id "mouth" nil csv 0.5
                                                   nil 0.0)
              (should-not (cmacs-vidstudio-tests--red-p p 2 20 24))
              (should (cmacs-vidstudio-tests--red-p p 7 20 24))
              ;; No source switches it off.
              (should (= (cmacs-vidstudio-skeleton2d-lip-sync p id "mouth")
                         0))
              (should-not (cmacs-vidstudio-tests--red-p p 7 20 24))
              ;; A mouth slot is required.
              (should-error (cmacs-vidstudio-skeleton2d-lip-sync
                             p id nil nil csv)
                            :type 'cmacs-vidstudio-error)))
        (delete-file csv)))))

(ert-deftest cmacs-vidstudio-tests-skeleton2d-lip-sync-audio ()
  "An audio clip's loudness opens the mouth, timed by its placement."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-vidstudio-skeleton2d-lip-sync))
  (cmacs-vidstudio-tests--with-face f
    (let ((wav (make-temp-file "cmvs-line" nil ".wav")))
      (unwind-protect
          (cmacs-vidstudio-tests--with-proj p 48 48 10.0
            (cmacs-vidstudio-tests--write-wav wav 1.0 0.5)
            (let* ((id (cmacs-vidstudio-tests--face-project p f))
                   (aid (cmacs-vidstudio-add-audio-file p wav 0 1.0 0.0
                                                        0.0)))
              (should (> (cmacs-vidstudio-skeleton2d-lip-sync
                          p id "mouth" aid nil nil 0.03 0.0)
                         0))
              (should (cmacs-vidstudio-tests--red-p p 2 20 24))
              (should-not (cmacs-vidstudio-tests--red-p p 8 20 24))
              (should (> (plist-get (cmacs-vidstudio-skeleton2d-info p id)
                                    :lip-keys)
                         0))
              ;; Round trip: the lip sync comes back once the audio lane
              ;; is rebuilt, still driving the mouth.
              (let* ((data (car (read-from-string
                                 (cmacs-vidstudio-serialize p))))
                     (p2 (cmacs-vidstudio--build-from-sexp data)))
                (unwind-protect
                    (let ((id2 (cmacs-vidstudio-clip-at p2 1 0)))
                      (should (> (plist-get
                                  (cmacs-vidstudio-skeleton2d-info p2 id2)
                                  :lip-keys)
                                 0))
                      (should (cmacs-vidstudio-tests--red-p p2 2 20 24))
                      (should-not (cmacs-vidstudio-tests--red-p p2 8 20 24))
                      (should (string= (cmacs-vidstudio-serialize p)
                                       (cmacs-vidstudio-serialize p2))))
                  (cmacs-vidstudio-free p2)))))
        (delete-file wav)))))

(ert-deftest cmacs-vidstudio-tests-skeleton2d-procedural ()
  "Blink and breathe layers are added, validated and removed."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-vidstudio-skeleton2d-blink))
  (cmacs-vidstudio-tests--with-face f
    (cmacs-vidstudio-tests--with-proj p 48 48 10.0
      (let ((id (cmacs-vidstudio-tests--face-project p f)))
        (should (cmacs-vidstudio-skeleton2d-blink p id "mouth" 1.0 2.0 0.2
                                                  7))
        (should (cmacs-vidstudio-skeleton2d-breathe p id "mouth" 3.0 0.4))
        (should (= (plist-get (cmacs-vidstudio-skeleton2d-info p id)
                              :procedural-layers)
                   2))
        ;; Out of range (max below min) is refused and changes nothing.
        (should-not (cmacs-vidstudio-skeleton2d-blink p id "mouth" 3.0 1.0))
        (should (= (plist-get (cmacs-vidstudio-skeleton2d-info p id)
                              :procedural-layers)
                   2))
        ;; Rendering with the layers on is fine.
        (should (cmacs-vidstudio-tests--red-p p 5 20 13))
        ;; Saved and restored.
        (let ((sexp (cmacs-vidstudio-serialize p)))
          (should (string-match-p "(blink \"mouth\" 1 2 0.2 7)" sexp))
          (should (string-match-p "(breathe \"mouth\" 3 0.4)" sexp)))
        (should (cmacs-vidstudio-skeleton2d-blink p id nil))
        (should (cmacs-vidstudio-skeleton2d-breathe p id ""))
        (should (= (plist-get (cmacs-vidstudio-skeleton2d-info p id)
                              :procedural-layers)
                   0))))))

(ert-deftest cmacs-vidstudio-tests-export-threads ()
  "The export thread count is a project setting."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (fboundp 'cmacs-vidstudio-set-export-threads))
  (cmacs-vidstudio-tests--with-proj p 16 16 10.0
    (should (= (cmacs-vidstudio-export-threads p) 0))
    (cmacs-vidstudio-set-export-threads p 4)
    (should (= (cmacs-vidstudio-export-threads p) 4))
    (cmacs-vidstudio-set-export-threads p nil)
    (should (= (cmacs-vidstudio-export-threads p) 0))))

(ert-deftest cmacs-vidstudio-tests-export-reports-encoder ()
  "A video export answers with the encoder ffmpeg ran."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (executable-find "ffmpeg"))
  (cmacs-vidstudio-tests--with-proj p 32 32 10.0
    (cmacs-vidstudio-add-solid-clip p 0 5 0 128 255 255)
    (let ((out (make-temp-file "cmvs-enc" nil ".mp4")))
      (unwind-protect
          (let ((enc (condition-case err
                         (cmacs-vidstudio-export-video p out 0)
                       (cmacs-vidstudio-error
                        ;; An ffmpeg with no H.264 encoder says so.
                        (should (string-match-p "encoder" (cadr err)))
                        nil))))
            (when enc
              (should (stringp enc))
              (should (string-match-p "264" enc))))
        (delete-file out)))))

;;; Saving and reopening every kind of clip

(defun cmacs-vidstudio-tests--clips (h)
  "The (clip ...) forms of project H, without their :from and ids."
  (let ((data (car (read-from-string (cmacs-vidstudio-serialize h)))) out)
    (cl-labels ((walk (x)
                  (when (consp x)
                    (if (eq (car x) 'clip)
                        (push x out)
                      (while (consp x) (walk (pop x)))))))
      (walk data))
    (nreverse out)))

(ert-deftest cmacs-vidstudio-generated-clips-survive-reopening ()
  "Shapes, captions, gradients and rich text come back as they were saved.
They used to be written as solids of zero opacity: a saved project
reopened without them."
  (cmacs-vidstudio-tests--skip-unless)
  (let ((srt (make-temp-file "cmacs-vidstudio-" nil ".srt"
                             "1\n00:00:00,000 --> 00:00:02,000\nHELLO\n")))
    (unwind-protect
        (cmacs-vidstudio-tests--with-proj p 160 90 30.0
          (dolist (id (list
                       (cmacs-vidstudio-add-shape-rect p 0 10 20 10 60 40
                                                       '(255 0 0 255))
                       (cmacs-vidstudio-add-shape-circle p 0 10 80 45 30
                                                         '(0 255 0 255))
                       (cmacs-vidstudio-add-caption p 0 srt 10
                                                    '(24 255 255 0 255))
                       (cmacs-vidstudio-add-gradient-clip
                        p 0 10 '(255 0 0 255) '(0 0 255 255) nil)
                       (cmacs-vidstudio-add-gradient-clip
                        p 0 10 '(255 0 0 255) '(0 0 255 255) t)
                       (cmacs-vidstudio-add-rich-text p 0 "RICH" 10 28 2
                                                      '(0 255 255 255))))
            (should (>= id 0)))
          (let* ((text (cmacs-vidstudio-serialize p))
                 (q (cmacs-vidstudio--build-from-sexp
                     (car (read-from-string text)))))
            (unwind-protect
                (progn
                  (should (= (cmacs-vidstudio-total-frames q) 60))
                  (should (equal (cmacs-vidstudio-tests--clips q)
                                 (cmacs-vidstudio-tests--clips p)))
                  ;; The same pictures, clip by clip.
                  (dolist (frame '(5 15 25 35 45 55))
                    (should (equal (cmacs-vidstudio-render-ppm q frame)
                                   (cmacs-vidstudio-render-ppm p frame))))
                  (should (equal (cmacs-vidstudio-frame-pixel q 5 40 30)
                                 '(255 0 0 255)))
                  (should (equal (cmacs-vidstudio-frame-pixel q 15 80 45)
                                 '(0 255 0 255)))
                  ;; The caption draws something.
                  (should (string-match-p
                           "[^\0]"
                           (substring (cmacs-vidstudio-render-ppm q 25) 20))))
              (cmacs-vidstudio-free q))))
      (delete-file srt))))

(ert-deftest cmacs-vidstudio-old-project-still-loads ()
  "A project file from before the new clip kinds opens unchanged."
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 64 48 30.0
    (cmacs-vidstudio-add-solid-clip p 0 10 255 0 0 255)
    (cmacs-vidstudio-add-text-clip p 0 "HI" 10 0 255 0 255)
    ;; Only what an old file could hold.
    (let* ((text (cmacs-vidstudio-serialize p))
           (old (replace-regexp-in-string
                 " *(\\(?:params\\|color2\\)[^()]*)" "" text))
           (q (cmacs-vidstudio--build-from-sexp (car (read-from-string old)))))
      (unwind-protect
          (progn
            (should (= (cmacs-vidstudio-total-frames q) 20))
            (dolist (frame '(5 15))
              (should (equal (cmacs-vidstudio-render-ppm q frame)
                             (cmacs-vidstudio-render-ppm p frame)))))
        (cmacs-vidstudio-free q)))))

(ert-deftest cmacs-vidstudio-audio-follows-the-timeline ()
  "The mixed audio is as long as the timeline is now.
The first mix used to be kept when clips were added after it."
  (cmacs-vidstudio-tests--skip-unless)
  (let ((in (make-temp-file "cmacs-vidstudio-" nil ".wav"))
        (out (make-temp-file "cmacs-vidstudio-" nil ".wav"))
        (coding-system-for-write 'binary)
        (le (lambda (v n) (apply #'unibyte-string
                                 (cl-loop for i below n collect
                                          (logand (ash v (* -8 i)) 255))))))
    (unwind-protect
        (cmacs-vidstudio-tests--with-proj p 32 32 30.0
          ;; Half a second of 8 kHz mono.
          (write-region
           (concat "RIFF" (funcall le (+ 36 8000) 4) "WAVEfmt "
                   (funcall le 16 4) (funcall le 1 2) (funcall le 1 2)
                   (funcall le 8000 4) (funcall le 16000 4)
                   (funcall le 2 2) (funcall le 16 2)
                   "data" (funcall le 8000 4)
                   (apply #'concat (make-list 4000 (unibyte-string 0 32))))
           nil in nil 'silent)
          (let ((size (lambda ()
                        (cmacs-vidstudio-export-audio p out 0)
                        (- (file-attribute-size (file-attributes out)) 44.0)))
                one two)
            (cmacs-vidstudio-add-solid-clip p 0 30 255 0 0 255)
            (should (>= (cmacs-vidstudio-add-audio-file p in 0 1.0) 0))
            (setq one (funcall size))
            (cmacs-vidstudio-add-solid-clip p 0 60 0 255 0 255)
            (setq two (funcall size))
            (should (> one 0))
            (should (< 2.9 (/ two one) 3.1))))
      (delete-file in)
      (delete-file out))))

(ert-deftest cmacs-vidstudio-keyframe-keeps-the-transform ()
  "Keyframing one thing leaves the clip's own position alone."
  (cmacs-vidstudio-tests--skip-unless)
  (dolist (param '(0 2))                ; opacity, y
    (cmacs-vidstudio-tests--with-proj p 100 100 30.0
      (let ((c (cmacs-vidstudio-add-shape-rect p 0 30 0 0 20 20
                                               '(255 0 0 255)))
            (red (lambda (x y)
                   (> (nth 0 (cmacs-vidstudio-frame-pixel p 10 x y)) 200))))
        (cmacs-vidstudio-set-transform p c 50.0 0.0 1.0 1.0 0.0)
        (let ((before (list (funcall red 60 10) (funcall red 10 10)))
              (value (if (= param 0) 1.0 0.0)))
          (should (member before '((t nil))))
          (cmacs-vidstudio-add-keyframe p c param 0 value)
          (cmacs-vidstudio-add-keyframe p c param 29 value)
          (should (equal before (list (funcall red 60 10)
                                      (funcall red 10 10)))))))))

;;;; Files without a video, saving, exports, splitting

(defun cmacs-vidstudio-tests--make-red (file &optional source)
  "Make the video FILE of SOURCE (default: two seconds of red) with ffmpeg."
  (should (eq 0 (call-process "ffmpeg" nil nil nil "-y" "-v" "error"
                              "-f" "lavfi" "-i"
                              (or source "color=red:size=32x32:rate=10:duration=2")
                              "-pix_fmt" "yuv420p" file))))

(defun cmacs-vidstudio-tests--gif-pixel (file)
  "The first pixel of the first frame of FILE, as (R G B)."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (call-process "ffmpeg" nil '(t nil) nil "-v" "error" "-i" file
                  "-frames:v" "1" "-f" "rawvideo" "-pix_fmt" "rgb24" "-")
    (list (char-after 1) (char-after 2) (char-after 3))))

(ert-deftest cmacs-vidstudio-tests-no-video-is-an-error ()
  "A missing file and one without a picture are errors on every way in.
libregnum searched the empty answer of ffprobe through a NULL pointer."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (executable-find "ffprobe"))
  (let* ((dir (make-temp-file "cmvs-none" t))
         (wav (expand-file-name "tone.wav" dir))
         (txt (expand-file-name "notes.txt" dir))
         (gone (expand-file-name "gone.mp4" dir)))
    (unwind-protect
        (cmacs-vidstudio-tests--with-proj p 32 32 10.0
          (cmacs-vidstudio-tests--write-wav wav 0.5 0.1)
          (write-region "only words" nil txt nil 'silent)
          (dolist (f (list wav txt gone))
            (should-error (cmacs-vidstudio-add-video-clip p 0 f nil)
                          :type 'cmacs-vidstudio-error)
            (should-error (cmacs-vidstudio-add-loop-clip p 0 f 10 0.5)
                          :type 'cmacs-vidstudio-error)
            (should-error (cmacs-vidstudio-add-freeze-clip p 0 f 10 0.5)
                          :type 'cmacs-vidstudio-error)
            (should-error (cmacs-vidstudio-add-audio-extract-file p f)
                          :type 'cmacs-vidstudio-error))
          (should (= (cmacs-vidstudio-track-clip-count p 0) 0))
          ;; A project whose video has gone opens without it, and says so.
          (let* ((cmacs-vidstudio--load-problems nil)
                 (h (cmacs-vidstudio--build-from-sexp
                     `(vstudio (width 32) (height 32) (fps 10)
                               (tracks (track
                                        (clip (kind 2) (asset ,gone) (dur 5))
                                        (clip (kind 0) (dur 5)
                                              (color 1 2 3 255))))
                               (audio (seg (source ,gone) (extract t)))))))
            (unwind-protect
                (progn
                  (should (= (cmacs-vidstudio-track-clip-count h 0) 1))
                  (should (= (length cmacs-vidstudio--load-problems) 2))
                  (should (string-search
                           "gone.mp4" (car cmacs-vidstudio--load-problems))))
              (cmacs-vidstudio-free h))))
      (delete-directory dir t))))

(ert-deftest cmacs-vidstudio-tests-huge-frame-is-an-error ()
  "A frame size nothing can hold is refused."
  (cmacs-vidstudio-tests--skip-unless)
  (dolist (s '((40000 40000) (2000000000 2) (4294967297 1)))
    (should-error (cmacs-vidstudio-new (car s) (cadr s) 30)
                  :type 'cmacs-vidstudio-error)))

(ert-deftest cmacs-vidstudio-tests-save-and-autosave ()
  "The save commands write the project, whole or not at all."
  (cmacs-vidstudio-tests--skip-unless)
  (let* ((dir (file-name-as-directory (make-temp-file "cmvs-save" t)))
         (default-directory dir)
         (file (expand-file-name "p.vstudio" dir))
         (read (lambda (f) (with-temp-buffer (insert-file-contents f)
                                             (read (current-buffer))))))
    (unwind-protect
        (cmacs-vidstudio-tests--with-proj p 32 32 10.0
          (cmacs-vidstudio-add-solid-clip p 0 10 1 2 3 255)
          (with-temp-buffer
            (setq-local cmacs-vidstudio--handle p)
            (cmacs-vidstudio-save-as "p.vstudio")
            (should (equal cmacs-vidstudio--file file))
            (should (eq (car (funcall read file)) 'vstudio))
            ;; Unchanged: nothing to autosave.  Changed: FILE~.
            (cmacs-vidstudio--autosave)
            (should-not (file-exists-p (concat file "~")))
            (cmacs-vidstudio-add-solid-clip p 0 10 9 9 9 255)
            (let ((cmacs-vidstudio-autosave-interval nil))
              (cmacs-vidstudio--autosave)
              (should-not (file-exists-p (concat file "~"))))
            (cmacs-vidstudio--autosave)
            (should (string-search "9 9 9" (format "%S" (funcall read (concat file "~")))))
            (should-not (string-search "9 9 9" (format "%S" (funcall read file))))
            ;; A project that cannot be serialized leaves the file alone.
            (cl-letf (((symbol-function 'cmacs-vidstudio-serialize)
                       (lambda (_) (error "No"))))
              (should-error (cmacs-vidstudio-save)))
            (should (eq (car (funcall read file)) 'vstudio))
            ;; What could not be loaded is not dropped without a word.
            (setq cmacs-vidstudio--unloaded '("no such file: x.mp4"))
            (cl-letf (((symbol-function 'yes-or-no-p) #'ignore))
              (should-error (cmacs-vidstudio-save) :type 'user-error))
            (should-not (string-search "9 9 9" (format "%S" (funcall read file))))
            (cl-letf (((symbol-function 'yes-or-no-p) #'always))
              (cmacs-vidstudio-save))
            (should (string-search "9 9 9" (format "%S" (funcall read file)))))
          (should-not (directory-files dir nil "cmacs-save")))
      (delete-directory dir t))))

(ert-deftest cmacs-vidstudio-tests-autosave-timer-ends-with-the-buffer ()
  "A project buffer has one idle autosave timer, gone when it is killed."
  (cmacs-vidstudio-tests--skip-unless)
  (let ((before (length timer-idle-list)))
    ;; Not a temporary buffer: those run no `kill-buffer-hook'.
    (with-current-buffer (generate-new-buffer " *vs*")
      (cmacs-vidstudio-mode)
      (cmacs-vidstudio--autosave-start)
      (cmacs-vidstudio--autosave-start)
      (should (= (length timer-idle-list) (1+ before)))
      (kill-buffer))
    (should (= (length timer-idle-list) before))))

(ert-deftest cmacs-vidstudio-tests-nested-video-is-waited-for ()
  "Loop and freeze clips are not ready, or exported, before their video is.
The first exported frame was the dark placeholder."
  (cmacs-vidstudio-tests--skip-unless)
  (skip-unless (and (executable-find "ffmpeg") (executable-find "ffprobe")))
  (let* ((dir (make-temp-file "cmvs-nest" t))
         (red (expand-file-name "red.mp4" dir)))
    (unwind-protect
        (progn
          ;; Large enough that the decode is still running when asked.
          (cmacs-vidstudio-tests--make-red
           red "color=red:size=1280x720:rate=30:duration=4")
          (dolist (add (list (lambda (p) (cmacs-vidstudio-add-loop-clip
                                          p 0 red 4 0.5))
                             (lambda (p) (cmacs-vidstudio-add-freeze-clip
                                          p 0 red 4 0.5))))
            (cmacs-vidstudio-tests--with-proj p 32 32 10.0
              (let ((id (funcall add p))
                    (out (expand-file-name "o.gif" dir))
                    (still (make-temp-name (expand-file-name "o" dir))))
                (setq still (concat still ".png"))
                (should-not (cmacs-vidstudio-clip-ready-p p id))
                ;; A still does not wait on this thread, but says why.
                (should-error (cmacs-vidstudio-export-still p 0 still)
                              :type 'cmacs-vidstudio-error)
                (should-not (file-exists-p still))
                (cmacs-vidstudio-export-gif p out)
                (should (cmacs-vidstudio-clip-ready-p p id))
                (pcase-let ((`(,r ,g ,b) (cmacs-vidstudio-tests--gif-pixel out)))
                  (should (> r 200))
                  (should (< (max g b) 60)))
                (cmacs-vidstudio-export-still p 0 still)
                (should (file-exists-p still))))))
      (delete-directory dir t))))

(ert-deftest cmacs-vidstudio-tests-animated-text-exports-alike ()
  "Parallel export draws animated text the same every time.
Its threads advanced one shared effect."
  (cmacs-vidstudio-tests--skip-unless)
  (let ((dir (make-temp-file "cmvs-text" t))
        (sums nil))
    (unwind-protect
        (progn
          (dotimes (i 4)
            (cmacs-vidstudio-tests--with-proj p 160 48 30.0
              (cmacs-vidstudio-add-rich-text p 0 "typewriter text" 60 20 4
                                             '(255 255 255 255))
              (let ((f (expand-file-name (format "%d.gif" i) dir)))
                (cmacs-vidstudio-export-gif p f)
                (push (with-temp-buffer
                        (set-buffer-multibyte nil)
                        (insert-file-contents-literally f)
                        (secure-hash 'sha256 (current-buffer)))
                      sums))))
          (should (= (length (delete-dups sums)) 1)))
      (delete-directory dir t))))

(ert-deftest cmacs-vidstudio-tests-split-makes-two-clips ()
  "Head and tail are changed apart, whatever kind of clip was split."
  (cmacs-vidstudio-tests--skip-unless)
  (let ((png (make-temp-file "cmvs-img" nil ".png"))
        (srt (make-temp-file "cmvs-srt" nil ".srt")))
    (unwind-protect
        (progn
          (cmacs-vidstudio-tests--with-proj q 8 8 10.0
            (cmacs-vidstudio-add-solid-clip q 0 1 200 0 0 255)
            (cmacs-vidstudio-export-still q 0 png))
          (write-region "1\n00:00:00,000 --> 00:00:05,000\nHI\n\n" nil srt
                        nil 'silent)
          (dolist (add (list
                        (lambda (p) (cmacs-vidstudio-add-solid-clip
                                     p 0 20 0 200 0 255))
                        (lambda (p) (cmacs-vidstudio-add-image-clip p 0 png 20))
                        (lambda (p) (cmacs-vidstudio-add-text-clip
                                     p 0 "words" 20 1 2 3 255))
                        (lambda (p) (cmacs-vidstudio-add-shape-rect
                                     p 0 20 1 2 9 8 '(5 6 7 255)))
                        (lambda (p) (cmacs-vidstudio-add-shape-circle
                                     p 0 20 9 9 5 '(5 6 7 255)))
                        (lambda (p) (cmacs-vidstudio-add-caption
                                     p 0 srt 20 '(12 9 8 7 255)))
                        (lambda (p) (cmacs-vidstudio-add-gradient-clip
                                     p 0 20 '(1 2 3 255) '(200 100 50 255)))
                        (lambda (p) (cmacs-vidstudio-add-rich-text
                                     p 0 "abc" 20 14 2 '(9 9 9 255)))))
            (cmacs-vidstudio-tests--with-proj p 64 48 10.0
              (let* ((id (funcall add p))
                     (_ (cmacs-vidstudio-set-transform p id 3 4 1.5 1.5 10))
                     (_ (cmacs-vidstudio-add-effect p id 0))
                     (_ (cmacs-vidstudio-set-effect-param p id 0 '("radius" . 3)))
                     (tail (cmacs-vidstudio-split-clip p id 8))
                     (sx (lambda (i)
                           (cl-remove-if
                            (lambda (e) (memq (car-safe e) '(id dur)))
                            (let ((cmacs-vidstudio--handle p))
                              (cmacs-vidstudio--clip-sexp i))))))
                (should tail)
                ;; The same clip twice ...
                (should (equal (funcall sx id) (funcall sx tail)))
                (should (equal (cmacs-vidstudio-render-png p 0)
                               (cmacs-vidstudio-render-png p 8)))
                ;; ... and not one clip.
                (cmacs-vidstudio-set-opacity p tail 0.25)
                (cmacs-vidstudio-set-effect-param p tail 0 '("radius" . 7))
                (should (string-search "(opacity 1)"
                                       (replace-regexp-in-string
                                        "1\\.0" "1" (format "%S" (funcall sx id)))))
                (should-not (equal (assq 'effects (funcall sx id))
                                   (assq 'effects (funcall sx tail))))))))
      (delete-file png)
      (delete-file srt))))

(ert-deftest cmacs-vidstudio-tests-split-divides-the-keyframes ()
  "After a split every frame looks as before, easing across the cut too."
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 8 8 10.0
    (let* ((id (cmacs-vidstudio-add-solid-clip p 0 20 200 200 200 255))
           (look (lambda () (mapcar (lambda (f)
                                      (cmacs-vidstudio-frame-pixel p f 4 4))
                                    (append (number-sequence 0 19)
                                            '(12 3 8 7)))))
           before tail)
      (cmacs-vidstudio-add-keyframe p id 0 0 1.0 2)
      (cmacs-vidstudio-add-keyframe p id 0 4 0.8 3)
      (cmacs-vidstudio-add-keyframe p id 0 16 0.1 0)
      (cmacs-vidstudio-add-keyframe p id 0 19 0.6 0)
      (setq before (funcall look)
            tail (cmacs-vidstudio-split-clip p id 8))
      (should (equal before (funcall look)))
      (should (equal (list (cmacs-vidstudio-keyframe-count p id)
                           (cmacs-vidstudio-keyframe-count p tail))
                     '(3 3)))
      ;; The keys of one are not those of the other.
      (cmacs-vidstudio-clear-keyframes p id)
      (should (= (cmacs-vidstudio-keyframe-count p tail) 3))
      ;; They survive the file, the one before the cut included.
      (let ((h (cmacs-vidstudio--build-from-sexp
                (car (read-from-string (cmacs-vidstudio-serialize p))))))
        (unwind-protect
            (should (equal (cmacs-vidstudio-frame-pixel h 12 4 4)
                           (nth 12 before)))
          (cmacs-vidstudio-free h))))))

(ert-deftest cmacs-vidstudio-tests-split-video-and-skeleton ()
  "The tail of a video needs no second decode, and a rig keeps its layers."
  (cmacs-vidstudio-tests--skip-unless)
  (when (and (executable-find "ffmpeg") (executable-find "ffprobe"))
    (let ((red (make-temp-file "cmvs-red" nil ".mp4")))
      (unwind-protect
          (cmacs-vidstudio-tests--with-proj p 32 32 10.0
            (cmacs-vidstudio-tests--make-red red)
            (let ((v (cmacs-vidstudio-add-video-clip p 0 red nil))
                  (end (+ (float-time) 30)))
              (while (and (not (cmacs-vidstudio-clip-ready-p p v))
                          (< (float-time) end))
                (sleep-for 0.05))
              (delete-file red)
              (let ((tail (cmacs-vidstudio-split-clip p v 5)))
                (should (cmacs-vidstudio-clip-ready-p p tail))
                (cmacs-vidstudio-set-opacity p v 0.0)
                (should (> (nth 0 (cmacs-vidstudio-frame-pixel p 6 9 9)) 200))
                (should (= (nth 3 (cmacs-vidstudio-frame-pixel p 1 9 9)) 0)))))
        (ignore-errors (delete-file red)))))
  (skip-unless (fboundp 'cmacs-vidstudio-skeleton2d-blink))
  (cmacs-vidstudio-tests--with-face f
    (cmacs-vidstudio-tests--with-proj p 48 48 10.0
      (let* ((id (cmacs-vidstudio-tests--face-project p f))
             (_ (cmacs-vidstudio-skeleton2d-blink p id "mouth" 1.0 2.0 0.2 7))
             (tail (cmacs-vidstudio-split-clip p id 5))
             (info (lambda (i) (cmacs-vidstudio-skeleton2d-info p i))))
        (should (equal (funcall info id) (funcall info tail)))
        (cmacs-vidstudio-skeleton2d-blink p tail nil)
        (should (= (plist-get (funcall info id) :procedural-layers) 1))
        (should (= (plist-get (funcall info tail) :procedural-layers) 0))
        (should (cmacs-vidstudio-tests--red-p p 7 20 13))
        ;; Either may go first.
        (cmacs-vidstudio-remove-clip p id nil)
        (should (cmacs-vidstudio-tests--red-p p 7 20 13))))))

(ert-deftest cmacs-vidstudio-tests-export-settings-reach-the-child ()
  "Quality and threads belong to the open project, and the child gets them."
  (cmacs-vidstudio-tests--skip-unless)
  (cmacs-vidstudio-tests--with-proj p 16 16 10.0
    (should (equal (cmacs-vidstudio-export-quality p) '(nil)))
    (cmacs-vidstudio-set-export-quality p 31 900)
    (cmacs-vidstudio-set-export-threads p 3)
    (let (form)
      (with-temp-buffer
        (setq-local cmacs-vidstudio--handle p)
        (cl-letf (((symbol-function 'cmacs-vidstudio--export-async)
                   (lambda (_path f _what) (setq form f))))
          (cmacs-vidstudio-export-video-cmd "/x.mp4" 1 "fast")))
      ;; Run what the child runs, up to the export.
      (cmacs-vidstudio-tests--with-proj h 16 16 10.0
        (cl-letf (((symbol-function 'cmacs-vidstudio-export-video) #'ignore))
          (eval `(let ((h ,h) (out "/x.mp4")) (ignore h out)
                      ,(car (read-from-string form)))
                t))
        (should (equal (cmacs-vidstudio-export-quality h) '(31 . 900)))
        (should (= (cmacs-vidstudio-export-threads h) 3))))))

(ert-deftest cmacs-vidstudio-tests-failed-export-spares-the-file ()
  "An export that fails leaves the file it was to replace."
  (cmacs-vidstudio-tests--skip-unless)
  (let* ((dir (file-name-as-directory (make-temp-file "cmvs-exp" t)))
         (default-directory dir))
    (unwind-protect
        (cmacs-vidstudio-tests--with-proj p 16 16 10.0
          (cmacs-vidstudio-add-solid-clip p 0 2 1 2 3 255)
          (write-region "old" nil "s.nope" nil 'silent)
          (should-error (cmacs-vidstudio-export-still p 0 "s.nope"))
          (should (equal (with-temp-buffer (insert-file-contents "s.nope")
                                           (buffer-string))
                         "old"))
          ;; A relative name is one of `default-directory'.
          (cmacs-vidstudio-export-still p 0 "s.png")
          (should (file-exists-p (expand-file-name "s.png" dir)))
          (should-not (directory-files dir nil "cmacs-save"))
          ;; What a killed child leaves goes with it, and nothing else.
          (write-region "" nil ".cmacs-save-4711-0.mp4" nil 'silent)
          (write-region "" nil ".cmacs-save-47-0.mp4" nil 'silent)
          (cmacs-vidstudio--delete-partial (expand-file-name "o.mp4" dir) 4711)
          (should (equal (directory-files dir nil "cmacs-save")
                         '(".cmacs-save-47-0.mp4"))))
      (delete-directory dir t))))

(provide 'cmacs-vidstudio-tests)
;;; cmacs-vidstudio-tests.el ends here
