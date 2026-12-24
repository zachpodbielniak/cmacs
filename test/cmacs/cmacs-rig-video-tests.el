;;; cmacs-rig-video-tests.el --- Inline video on a real frame  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; A batch Emacs has no frame to paint on, so the unit tests cannot say
;; whether an inline video is drawn, where, and whether it goes away.
;; These look at pictures of a private headless session showing the
;; synthetic test pipeline (colour bars, no sound, no file).
;;
;;   CMACS_RIG=1 src/emacs --batch -Q -L lisp/cmacs -L test/cmacs \
;;     --eval '(setq load-prefer-newer t)' -l ert \
;;     -l test/cmacs/cmacs-rig-video-tests.el -f ert-run-tests-batch-and-exit
;;
;; Without CMACS_RIG every test skips.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-rig
         (expand-file-name
          "cmacs-rig"
          (file-name-directory
           (or load-file-name
               (bound-and-true-p byte-compile-current-file)
               buffer-file-name))))

(defvar cmacs-rig-video-tests--rig nil "The rig this file's tests share.")

(defun cmacs-rig-video-tests--rig ()
  "The shared rig, started on first use; skips when there is none."
  (unless (equal (getenv "CMACS_RIG") "1")
    (ert-skip "rig tests run only with CMACS_RIG=1 (`just test-rig')"))
  (unless (and (cmacs-feature-p 'video) (fboundp 'cmacs-imgedit-open))
    (ert-skip "needs video, and imgedit to read the pictures"))
  (when-let* ((why (cmacs-rig-available-p)))
    (when (stringp why) (ert-skip (format "no rig here: %s" why))))
  (unless (and cmacs-rig-video-tests--rig
               (cmacs-rig-alive-p cmacs-rig-video-tests--rig))
    (setq cmacs-rig-video-tests--rig (cmacs-rig-start)))
  cmacs-rig-video-tests--rig)

(add-hook 'kill-emacs-hook
          (lambda ()
            (when cmacs-rig-video-tests--rig
              (ignore-errors (cmacs-rig-stop cmacs-rig-video-tests--rig)))))

(defun cmacs-rig-video-tests--bar (rig)
  "Where RIG's screen shows the green colour bar: (LEFT TOP RIGHT BOTTOM).
In pixels, to within two; nil when it is not there.  The bar is the
fourth of seven, over the upper two thirds of the picture."
  (cmacs-rig-eval rig '(progn (redisplay t) t))
  (accept-process-output nil 0.4)
  (let ((file (expand-file-name "video.png" (cmacs-rig-base rig)))
        (coding-system-for-read 'binary)
        left top right bottom)
    (ignore-errors (delete-file file))
    (cmacs-rig-do rig `(progn (gowl-screenshot 'desktop ,file t) t))
    (with-timeout (10 (error "no picture"))
      (while (not (file-exists-p file)) (accept-process-output nil 0.1)))
    (let ((h (cmacs-imgedit-open file)))
      (unwind-protect
          (cl-loop
           for y from 0 below (cmacs-imgedit-height h) by 2 do
           (cl-loop
            for x from 0 below (cmacs-imgedit-width h) by 2 do
            (pcase-let ((`(,r ,g ,b . ,_) (cmacs-imgedit-pixel-at h x y)))
              (when (and (< r 40) (< b 40) (> g 180))
                (setq left (min x (or left x)) right (max x (or right x))
                      top (min y (or top y)) bottom (max y (or bottom y)))))))
        (cmacs-imgedit-free h)))
    (and left (list left top right bottom))))

(defun cmacs-rig-video-tests--setup (rig &optional uri)
  "Show URI, or the test video, in the lower of two windows of RIG.
A 210x180 rectangle is reserved for it on the third line."
  (cmacs-rig-do
   rig
   `(progn
      (require 'cmacs-video)
      (when (get-buffer "*rig video*") (kill-buffer "*rig video*"))
      ;; The lower window: the pointer rests on the tool bar, and its
      ;; tooltip covers part of the upper one.
      (delete-other-windows)
      (select-window (split-window-below))
      (switch-to-buffer (get-buffer-create "*rig video*"))
      (insert "one\ntwo\n")
      (defvar rig-video-pos)
      (defvar rig-video-handle)
      (setq rig-video-pos (point))
      (insert (propertize "V" 'display '(space :width (210) :height (180)))
              "\n")
      (dotimes (i 200) (insert (format "line %d\n" i)))
      (goto-char (point-min))
      (setq rig-video-handle
            ,(if uri
                 `(cmacs-video-open ,uri :width 210 :height 180)
               '(cmacs-video--open-test-pipeline 210 180)))
      (save-excursion (goto-char rig-video-pos)
                      (cmacs-video-attach-to-point rig-video-handle 210 180))
      t))
  (cmacs-rig-wait-for rig '(> (cmacs-video-frames-decoded rig-video-handle) 2)))

(defun cmacs-rig-video-tests--expected (rig)
  "Where RIG's screen should show the green bar, going by its redisplay.
The bar is 30 pixels wide, 120 high, and 90 from the left of the
rectangle; what is above the window or below it is cut off."
  (pcase-let
      ((`(,x ,y ,top ,bottom)
        (cmacs-rig-eval
         rig
         '(let* ((window (get-buffer-window "*rig video*"))
                 (geom (alist-get
                        'geometry
                        (gowl-client-info
                         (cl-find-if (lambda (c) (string-search
                                                  "GNU Emacs"
                                                  (alist-get
                                                   'title (gowl-client-info c))))
                                     (gowl-list-clients)))))
                 ;; The menu and tool bars are above the native frame.
                 (x0 (car geom))
                 (y0 (- (+ (nth 1 geom) (nth 3 geom))
                        (frame-native-height)))
                 (edges (window-inside-pixel-edges window))
                 (xy (pos-visible-in-window-p rig-video-pos window t)))
            (list (+ x0 (nth 0 edges) (nth 0 xy))
                  (+ y0 (nth 1 edges) (- (nth 1 xy) (or (nth 2 xy) 0)))
                  (+ y0 (nth 1 edges)) (+ y0 (nth 3 edges)))))))
    (list (+ x 90) (max y top) (+ x 119) (min (+ y 119) (1- bottom)))))

(defun cmacs-rig-video-tests--should-match (rig)
  "Check that the video is where RIG's redisplay reserved room for it."
  (let ((want (cmacs-rig-video-tests--expected rig))
        (got (cmacs-rig-video-tests--bar rig)))
    (should (equal (list 'near want)
                   (if (and got (cl-every (lambda (a b) (<= (abs (- a b)) 5))
                                          got want))
                       (list 'near want)
                     (list 'got got))))
    got))

(defmacro cmacs-rig-video-tests--in-window (rig &rest body)
  "Run BODY in RIG with the video's window selected."
  (declare (indent 1))
  `(cmacs-rig-do ,rig '(with-selected-window (get-buffer-window "*rig video*")
                         ,@body
                         t)))

(ert-deftest cmacs-rig-video-test-inline-video-is-painted ()
  "An inline video is drawn in its place, scrolls, and goes when closed.
It was never drawn at all: the entry the paint hook read was not the
one the Lisp side made, and a new frame asked nobody to paint."
  (let ((rig (cmacs-rig-video-tests--rig)))
    (cmacs-rig-video-tests--setup rig)
    (let ((top (nth 1 (cmacs-rig-video-tests--should-match rig))))
      ;; A line up.
      (cmacs-rig-video-tests--in-window rig (scroll-up 1))
      (should (< (nth 1 (cmacs-rig-video-tests--should-match rig)) top)))
    ;; First on screen, and partly above the window.
    (cmacs-rig-video-tests--in-window rig (scroll-up 1))
    (cmacs-rig-video-tests--should-match rig)
    (cmacs-rig-video-tests--in-window rig (set-window-vscroll nil 60 t))
    (cmacs-rig-video-tests--should-match rig)
    ;; Off the screen.
    (cmacs-rig-video-tests--in-window rig
      (set-window-vscroll nil 0 t) (goto-char (point-max)) (recenter -1))
    (should-not (cmacs-rig-video-tests--bar rig))
    ;; And back.
    (cmacs-rig-video-tests--in-window rig
      (goto-char (point-min)) (set-window-start nil (point-min)))
    (cmacs-rig-video-tests--should-match rig)
    ;; Closed: the last picture does not stay behind.
    (cmacs-rig-do rig '(progn (cmacs-video-close rig-video-handle) t))
    (should-not (cmacs-rig-video-tests--bar rig))))

(ert-deftest cmacs-rig-video-test-frames-ask-for-paint ()
  "New frames of a playing file reach the screen with nothing else redrawn.
Watched through the snow in the corner of the test picture, which is
different in every frame.  The file has no sound."
  (skip-unless (executable-find "gst-launch-1.0"))
  (let* ((rig (cmacs-rig-video-tests--rig))
         (file (expand-file-name "snow.avi" (cmacs-rig-base rig)))
         (snow (lambda ()
                 (let* ((bar (cmacs-rig-video-tests--should-match rig))
                        ;; Right of the bars, in the lowest quarter.
                        (x (+ (nth 0 bar) 80)) (y (+ (nth 1 bar) 150))
                        (h (cmacs-imgedit-open
                            (expand-file-name "video.png"
                                              (cmacs-rig-base rig)))))
                   (unwind-protect
                       (cl-loop for i below 30 collect
                                (cmacs-imgedit-pixel-at h (+ x i) y))
                     (cmacs-imgedit-free h))))))
    (skip-unless
     (eql 0 (call-process "gst-launch-1.0" nil nil nil "-q"
                          "videotestsrc" "num-buffers=900" "pattern=smpte"
                          "!" "video/x-raw,width=210,height=180,framerate=30/1"
                          "!" "jpegenc" "!" "avimux"
                          "!" "filesink" (concat "location=" file))))
    (cmacs-rig-video-tests--setup rig (concat "file://" file))
    (let ((before (funcall snow)))
      (should-not (equal before (funcall snow)))
      ;; Paused, it stands still: the change above was the video's.
      (cmacs-rig-do rig '(progn (cmacs-video-pause rig-video-handle) t))
      (sleep-for 0.5)
      (setq before (funcall snow))
      (should (equal before (funcall snow))))
    (cmacs-rig-do rig '(progn (cmacs-video-close rig-video-handle) t))
    (should-not (cmacs-rig-video-tests--bar rig))))

(ert-deftest cmacs-rig-video-test-org-block-is-painted ()
  "A `#+BEGIN_VIDEO' block shows its video where its placeholder is.
With a caption and without: the overlay of a block without one used to
vanish, which left the video painted over the text for good."
  (let ((rig (cmacs-rig-video-tests--rig)))
    (dolist (caption '("A caption\n" ""))
      (cmacs-rig-do
       rig
       `(progn
          (require 'org)
          (require 'cmacs-video-org)
          (when (get-buffer "*rig video*") (kill-buffer "*rig video*"))
          (delete-other-windows)
          (select-window (split-window-below))
          (switch-to-buffer (get-buffer-create "*rig video*"))
          (insert "* Heading\n#+BEGIN_VIDEO :src \"test:\" :width 210 "
                  ":height 180\n" ,caption "#+END_VIDEO\nafter\n")
          (org-mode)
          (defvar rig-video-pos)
          (defvar rig-video-handle)
          (cl-letf (((symbol-function 'cmacs-video-open)
                     (lambda (&rest _)
                       (setq rig-video-handle
                             (cmacs-video--open-test-pipeline 210 180)))))
            (cmacs-video-org-render-buffer))
          (setq rig-video-pos
                (marker-position
                 (plist-get (cdar cmacs-video--streams) :marker)))
          t))
      (cmacs-rig-wait-for
       rig '(> (cmacs-video-frames-decoded rig-video-handle) 2))
      (cmacs-rig-video-tests--should-match rig)
      (cmacs-rig-shot rig (if (equal caption "") "org-bare" "org-caption"))
      ;; Room was made for it: the next line is below the picture.
      (should (cmacs-rig-eval
               rig '(with-current-buffer "*rig video*"
                      (let* ((window (get-buffer-window))
                             (next (pos-visible-in-window-p
                                    (save-excursion
                                      (goto-char (point-min))
                                      (search-forward "after"))
                                    window t)))
                        (or (null next) ; below the window, even
                            (>= (- (cadr next)
                                   (cadr (pos-visible-in-window-p
                                          rig-video-pos window t)))
                                180))))))
      (cmacs-rig-video-tests--in-window rig (cmacs-video-org-unrender-buffer))
      (should-not (cmacs-rig-video-tests--bar rig)))))

(provide 'cmacs-rig-video-tests)

;;; cmacs-rig-video-tests.el ends here
