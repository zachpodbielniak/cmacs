;;; cmacs-handtrack.el --- Camera hand tracking for cmacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; This file is part of cmacs, a fork of GNU Emacs.

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Hands seen by a desktop camera, as gestures.  MediaPipe's two
;; networks -- a palm detector and a hand landmark model, in their ONNX
;; conversions (Apache-2.0) -- run through onnxruntime on a thread of
;; their own; each result becomes the same libregnum hand a VR headset
;; reports, and goes through the same pinch latch and the same gesture
;; classifier as headset hands do.  Continuous gestures act in C at the
;; camera's frame rate:
;;
;;   pinch and move       orbit the libregnum scene in the selected window
;;                        (roamgraph, the second brain, gnuseye, ...)
;;   both hands, stretch  zoom it
;;
;; and the discrete ones are events, bound in `cmacs-handtrack-mode-map':
;;
;;   <hand-left-pinch>      <hand-right-pinch>       a quick pinch
;;   <hand-left-palm-up>    <hand-right-palm-up>     palm turned up
;;   <hand-left-palm-down>  <hand-right-palm-down>   ... and back
;;   <hand-zoom-in>         <hand-zoom-out>          a stretch ended
;;
;; With `cmacs-handtrack-pointer-mode' one hand is the gowl desktop's
;; pointer instead -- moved, clicked and scrolled in C at the camera's
;; rate through gowl's injected-input path:
;;
;;   hand moves                       the pointer follows (smoothed)
;;   thumb + index tap                left click
;;   thumb + index pinch, moved       drag (left button held)
;;   thumb + index + middle, moved    scroll (the content follows)
;;   thumb + index + middle tap       right click
;;
;; A hand that leaves view, a camera that stops, or turning the mode off
;; releases any held button.
;;
;; Without pointer mode a hand can still POINT, for `cmacs-deixis'
;; ("move that there"): index finger out, the other three curled.  While
;; deixis is listening, the fingertip's place on the screen is noted per
;; camera frame in a ring in memory (cmacs-handtrack-point-history.c),
;; stamped with the frame's time, and read back by the time of the
;; spoken word.  See the `cmacs-handtrack-point' options and
;; \\[cmacs-handtrack-point-calibrate].
;;
;; Models are not shipped and never fetched behind your back:
;; \\[cmacs-handtrack-download-models] puts them in
;; `cmacs-handtrack-models-directory' when you ask.  The camera opens
;; with `cmacs-handtrack-mode' and closes with it (cmacs-camera.el's
;; indicator shows while it is open).

;;; Code:

(require 'cl-lib)
(require 'cmacs-camera)

(declare-function cmacs-handtrack-available-p "cmacs-handtrack-defuns.c")
(declare-function cmacs-handtrack-open "cmacs-handtrack-defuns.c"
                  (palm-model landmark-model &optional threads mirror))
(declare-function cmacs-handtrack-close "cmacs-handtrack-defuns.c")
(declare-function cmacs-handtrack-status "cmacs-handtrack-defuns.c")
(declare-function cmacs-handtrack-hands "cmacs-handtrack-defuns.c")
(declare-function cmacs-handtrack-set-target "cmacs-handtrack-defuns.c" (target))
(declare-function cmacs-handtrack-set-option "cmacs-handtrack-defuns.c"
                  (key value))
(declare-function cmacs-handtrack-event-codes "cmacs-handtrack-defuns.c")
(declare-function cmacs-handtrack-point-history-now "cmacs-handtrack-defuns.c")
(declare-function cmacs-handtrack-point-history-status
                  "cmacs-handtrack-defuns.c")

(defvar cmacs-handtrack-pointer-mode)

(defgroup cmacs-handtrack nil
  "Camera hand tracking (MediaPipe models on onnxruntime)."
  :group 'cmacs
  :prefix "cmacs-handtrack-")

(defun cmacs-handtrack--set (key &optional needs)
  "A :set function that also pushes the value to C option KEY.
NEEDS, a function symbol, names a primitive that came in with KEY: the
value is pushed only when it is there, so a binary older than this file
is not handed an option it would refuse."
  (lambda (sym value)
    (set-default-toplevel-value sym value)
    (when (and (fboundp 'cmacs-handtrack-set-option)
               (or (null needs) (fboundp needs)))
      (cmacs-handtrack-set-option key value))))

(defcustom cmacs-handtrack-models-directory
  (expand-file-name ".local/share/cmacs/handtrack-models/" "~")
  "Where `cmacs-handtrack-download-models' writes the models."
  :type 'directory)

(defcustom cmacs-handtrack-models-search-path
  (list cmacs-handtrack-models-directory
        "/usr/share/cmacs/handtrack-models/")
  "Directories searched for the model files, earliest first."
  :type '(repeat directory))

(defcustom cmacs-handtrack-palm-model "palm_detection_mediapipe_2023feb.onnx"
  "The palm detector: MediaPipe's palm detection, ONNX, 192 x 192 input."
  :type 'string)

(defcustom cmacs-handtrack-landmark-model
  "handpose_estimation_mediapipe_2023feb.onnx"
  "The hand landmark model: MediaPipe's, ONNX, 224 x 224 input."
  :type 'string)

(defcustom cmacs-handtrack-download-base-urls
  '(("palm_detection_mediapipe_2023feb.onnx"
     . "https://huggingface.co/opencv/palm_detection_mediapipe/resolve/main/")
    ("handpose_estimation_mediapipe_2023feb.onnx"
     . "https://huggingface.co/opencv/handpose_estimation_mediapipe/resolve/main/"))
  "Where `cmacs-handtrack-download-models' fetches each model from.
The defaults are OpenCV Zoo's conversions of MediaPipe's models
\(Apache-2.0)."
  :type '(alist :key-type string :value-type string))

(defcustom cmacs-handtrack-threads 2
  "onnxruntime threads per network."
  :type 'natnum)

(defcustom cmacs-handtrack-mirror t
  "Non-nil: the networks see the mirrored (selfie) image.
MediaPipe's left/right labels and this package's user-space mapping
assume it; turn it off only for a camera that already mirrors."
  :type 'boolean)

(defcustom cmacs-handtrack-swap-hands nil
  "Non-nil: take the model's left hand for the right, and the reverse."
  :type 'boolean
  :set (cmacs-handtrack--set 'swap-hands))

(defcustom cmacs-handtrack-palm-threshold 0.5
  "Palm detector score a palm needs (0..1)."
  :type 'number
  :set (cmacs-handtrack--set 'palm-threshold))

(defcustom cmacs-handtrack-presence-threshold 0.5
  "Landmark model's hand score a tracked hand needs to stay (0..1)."
  :type 'number
  :set (cmacs-handtrack--set 'presence-threshold))

(defcustom cmacs-handtrack-orbit-gain 2500
  "How far a pinch-drag turns the scene: mouse-drag pixels per metre."
  :type 'number
  :set (cmacs-handtrack--set 'orbit-gain))

(defcustom cmacs-handtrack-zoom-gain 9.5
  "How far a two-hand stretch zooms: wheel ticks per e-fold."
  :type 'number
  :set (cmacs-handtrack--set 'zoom-gain))

(defcustom cmacs-handtrack-target 'auto
  "What a pinch-drag orbits and a stretch zooms.
`auto' is the libregnum scene in the selected window; `none' leaves
scenes alone (events still arrive)."
  :type '(choice (const auto) (const none))
  :set (lambda (sym value)
         (set-default-toplevel-value sym value)
         (when (fboundp 'cmacs-handtrack-set-target)
           (cmacs-handtrack-set-target value))))

(defgroup cmacs-handtrack-pointer nil
  "A camera hand as the gowl desktop's pointer."
  :group 'cmacs-handtrack
  :prefix "cmacs-handtrack-pointer-")

(defcustom cmacs-handtrack-pointer-hand 'right
  "The hand that drives the pointer in `cmacs-handtrack-pointer-mode'."
  :type '(choice (const left) (const right))
  :set (cmacs-handtrack--set 'pointer-hand))

(defcustom cmacs-handtrack-pointer-region '(0.2 0.2 0.8 0.8)
  "The part of the camera image mapped onto the output, (X0 Y0 X1 Y1).
Fractions of the mirrored image: a hand at the region's edge puts the
pointer at the output's edge, so a smaller region needs less reach."
  :type '(list number number number number)
  :set (cmacs-handtrack--set 'pointer-region))

(defcustom cmacs-handtrack-pointer-output nil
  "The output the pointer moves on, by name, or nil for the one it is on."
  :type '(choice (const :tag "Under the pointer" nil) string)
  :set (cmacs-handtrack--set 'pointer-output))

(defcustom cmacs-handtrack-pointer-deadzone 1.5
  "Pixels the smoothed pointer must move before it is sent."
  :type 'number
  :set (cmacs-handtrack--set 'pointer-deadzone))

(defcustom cmacs-handtrack-pointer-min-cutoff 1.2
  "One-Euro minimum cutoff in Hz: lower holds a still hand steadier."
  :type 'number
  :set (cmacs-handtrack--set 'pointer-min-cutoff))

(defcustom cmacs-handtrack-pointer-beta 0.02
  "One-Euro speed coefficient: higher follows fast motion with less lag."
  :type 'number
  :set (cmacs-handtrack--set 'pointer-beta))

(defgroup cmacs-handtrack-point nil
  "A bare camera hand pointing at the screen, for `cmacs-deixis'.
One camera sees where a fingertip is in its image, not where the finger
is aimed, so the fingertip is a cursor held in the air: it is mapped
onto the screen through `cmacs-handtrack-pointer-region' and
`cmacs-handtrack-pointer-output', exactly as the hand cursor is."
  :group 'cmacs-handtrack
  :prefix "cmacs-handtrack-point-")

(defcustom cmacs-handtrack-point-hand 'any
  "The hand whose pointing is noted: `left', `right' or `any'.
The hand driving the pointer in `cmacs-handtrack-pointer-mode' is never
noted; it is the pointer."
  :type '(choice (const any) (const left) (const right))
  :set (cmacs-handtrack--set 'point-hand
                             'cmacs-handtrack-point-history-enable))

(defcustom cmacs-handtrack-point-extend 0.055
  "How straight the index finger must be to be pointing.
Metres, on a hand scaled to a standard palm (0.094 m from the wrist to
the middle knuckle, so the distance to the camera does not matter): how
much further from the wrist the fingertip must be than its own knuckle.
A straight index finger measures about 0.075; lower this if pointing is
missed, raise it if a relaxed hand is taken for pointing."
  :type 'number
  :set (cmacs-handtrack--set 'point-extend
                             'cmacs-handtrack-point-history-enable))

(defcustom cmacs-handtrack-point-curl 0.035
  "How curled the middle, ring and little fingers must be.
The same measure as `cmacs-handtrack-point-extend': the most any of the
three fingertips may reach past its knuckle.  A finger folded into the
palm measures about zero or less."
  :type 'number
  :set (cmacs-handtrack--set 'point-curl
                             'cmacs-handtrack-point-history-enable))

(defcustom cmacs-handtrack-point-min-confidence 0.5
  "Confidence a frame's pointing pose needs to be noted (0..1).
A pose exactly on both thresholds is 0.5 and one 0.02 m clear of them
is 1.0; nothing under 0.5 is ever pointing."
  :type 'number
  :set (cmacs-handtrack--set 'point-min-confidence
                             'cmacs-handtrack-point-history-enable))

(defcustom cmacs-handtrack-point-dwell-ms 120
  "Milliseconds a pointing hand must rest on one spot to mean it.
A hand passing through the pointing pose on its way somewhere else
rests nowhere this long and refers to nothing."
  :type 'natnum
  :set (cmacs-handtrack--set 'point-dwell
                             'cmacs-handtrack-point-history-enable))

(defcustom cmacs-handtrack-point-radius 96
  "Layout pixels within which a pointing fingertip is resting on one spot.
Twice what the mouse gets: a hand held in the air is not that still."
  :type 'number
  :set (cmacs-handtrack--set 'point-radius
                             'cmacs-handtrack-point-history-enable))

(defcustom cmacs-handtrack-point-latency-ms 40
  "Milliseconds between the camera seeing a frame and cmacs receiving it.
Taken off each pointing sample's time, so that it lines up with the
spoken word.  The time the networks take is NOT in this -- a sample is
stamped when its frame arrives, before inference -- only the camera's
own exposure, readout and transport.  The default is an assumption for
a 30 frames-a-second USB camera, not a measurement:
\\[cmacs-handtrack-point-calibrate] measures it on yours."
  :type 'integer
  :set (cmacs-handtrack--set 'point-latency
                             'cmacs-handtrack-point-history-enable))

(defcustom cmacs-handtrack-point-min-cutoff 1.2
  "One-Euro minimum cutoff for the pointing fingertip, in Hz.
Lower holds a still finger steadier, at the price of lag."
  :type 'number
  :set (cmacs-handtrack--set 'point-min-cutoff
                             'cmacs-handtrack-point-history-enable))

(defcustom cmacs-handtrack-point-beta 0.02
  "One-Euro speed coefficient for the pointing fingertip."
  :type 'number
  :set (cmacs-handtrack--set 'point-beta
                             'cmacs-handtrack-point-history-enable))

(defun cmacs-handtrack-built-p ()
  "Return non-nil when this build has hand tracking."
  (fboundp 'cmacs-handtrack-open))

(defun cmacs-handtrack-model-path (name)
  "The first file NAME along `cmacs-handtrack-models-search-path', or nil."
  (cl-some (lambda (dir)
             (let ((p (expand-file-name name dir)))
               (and (file-readable-p p) p)))
           cmacs-handtrack-models-search-path))

(defun cmacs-handtrack-models-present-p ()
  "Return non-nil when both models are installed."
  (and (cmacs-handtrack-model-path cmacs-handtrack-palm-model)
       (cmacs-handtrack-model-path cmacs-handtrack-landmark-model)))

;;;###autoload
(defun cmacs-handtrack-download-models ()
  "Download the two models into `cmacs-handtrack-models-directory'.
Only ever run by you: nothing in cmacs fetches a model by itself."
  (interactive)
  (make-directory cmacs-handtrack-models-directory t)
  (dolist (name (list cmacs-handtrack-palm-model
                      cmacs-handtrack-landmark-model))
    (let ((base (cdr (assoc name cmacs-handtrack-download-base-urls)))
          (dest (expand-file-name name cmacs-handtrack-models-directory)))
      (unless base
        (user-error "No download URL for %s in `cmacs-handtrack-download-base-urls'"
                    name))
      (unless (file-exists-p dest)
        (message "cmacs-handtrack: downloading %s%s ..." base name)
        (url-copy-file (concat base name) dest))))
  (message "cmacs-handtrack: models in %s" cmacs-handtrack-models-directory))

(defun cmacs-handtrack--install-translations ()
  "Name the gesture keystrokes: `key-CODE' becomes <hand-...>."
  (pcase-dolist (`(,name . ,code) (cmacs-handtrack-event-codes))
    (define-key function-key-map (vector (intern (format "key-%d" code)))
                (vector name))))

(defun cmacs-handtrack--apply-options ()
  (when (fboundp 'cmacs-handtrack-set-option)
    (cmacs-handtrack-set-option 'swap-hands cmacs-handtrack-swap-hands)
    (cmacs-handtrack-set-option 'palm-threshold cmacs-handtrack-palm-threshold)
    (cmacs-handtrack-set-option 'presence-threshold
                                cmacs-handtrack-presence-threshold)
    (cmacs-handtrack-set-option 'orbit-gain cmacs-handtrack-orbit-gain)
    (cmacs-handtrack-set-option 'zoom-gain cmacs-handtrack-zoom-gain)
    (cmacs-handtrack-set-option 'pointer-hand cmacs-handtrack-pointer-hand)
    (cmacs-handtrack-set-option 'pointer-region cmacs-handtrack-pointer-region)
    (cmacs-handtrack-set-option 'pointer-output cmacs-handtrack-pointer-output)
    (cmacs-handtrack-set-option 'pointer-deadzone cmacs-handtrack-pointer-deadzone)
    (cmacs-handtrack-set-option 'pointer-min-cutoff
                                cmacs-handtrack-pointer-min-cutoff)
    (cmacs-handtrack-set-option 'pointer-beta cmacs-handtrack-pointer-beta)
    (when (fboundp 'cmacs-handtrack-point-history-enable)
      (cmacs-handtrack-set-option 'point-hand cmacs-handtrack-point-hand)
      (cmacs-handtrack-set-option 'point-extend cmacs-handtrack-point-extend)
      (cmacs-handtrack-set-option 'point-curl cmacs-handtrack-point-curl)
      (cmacs-handtrack-set-option 'point-min-confidence
                                  cmacs-handtrack-point-min-confidence)
      (cmacs-handtrack-set-option 'point-dwell cmacs-handtrack-point-dwell-ms)
      (cmacs-handtrack-set-option 'point-radius cmacs-handtrack-point-radius)
      (cmacs-handtrack-set-option 'point-latency
                                  cmacs-handtrack-point-latency-ms)
      (cmacs-handtrack-set-option 'point-min-cutoff
                                  cmacs-handtrack-point-min-cutoff)
      (cmacs-handtrack-set-option 'point-beta cmacs-handtrack-point-beta))
    (cmacs-handtrack-set-target cmacs-handtrack-target)))

;;;###autoload
(defun cmacs-handtrack-describe ()
  "Say whether hands are tracked, and how fast."
  (interactive)
  (if (not (cmacs-handtrack-built-p))
      (message "This build has no hand tracking (--with-cmacs-handtrack)")
    (let ((st (cmacs-handtrack-status)))
      (message "Hands: %s; %d frames, %d hands now, %.1f ms; %s"
               (cond ((not (plist-get st :inference))
                      "no onnxruntime in this build")
                     ((plist-get st :running) "tracking")
                     (t "off"))
               (plist-get st :frames) (plist-get st :hands)
               (plist-get st :latency-ms)
               (mapconcat (lambda (h)
                            (format "%s%s%s" (car h)
                                    (if (plist-get (cdr h) :pinched) " pinched" "")
                                    (if (plist-get (cdr h) :palm-up) " palm-up" "")))
                          (cmacs-handtrack-hands) ", ")))))

(defvar cmacs-handtrack-mode)

(defvar cmacs-handtrack--camera-timer nil
  "Timer waiting for a camera the desktop asks the user about, or nil.")

(defun cmacs-handtrack--camera-pending-p ()
  "Non-nil while the camera portal has not answered."
  (plist-get (cmacs-camera-status) :pending))

(defun cmacs-handtrack--give-up ()
  "Turn hand tracking off again: it could not start."
  (setq cmacs-handtrack-mode nil)
  (cmacs-camera-release 'cmacs-handtrack)
  (force-mode-line-update t))

(defun cmacs-handtrack--open ()
  "Track the hands of the open camera; on an error, give up and signal it."
  (condition-case err
      (cmacs-handtrack-open
       (cmacs-handtrack-model-path cmacs-handtrack-palm-model)
       (cmacs-handtrack-model-path cmacs-handtrack-landmark-model)
       cmacs-handtrack-threads
       (if cmacs-handtrack-mirror t 'no))
    (error
     (cmacs-handtrack--give-up)
     (signal (car err) (cdr err)))))

(defun cmacs-handtrack--stop-waiting ()
  "Stop waiting for the camera portal."
  (when cmacs-handtrack--camera-timer
    (cancel-timer cmacs-handtrack--camera-timer)
    (setq cmacs-handtrack--camera-timer nil)))

(defun cmacs-handtrack--wait-for-camera ()
  "Start tracking once the camera portal has let us have the camera.
In a Flatpak the desktop asks the user, and the camera opens later."
  (cmacs-handtrack--stop-waiting)
  (message "Hands: waiting for permission to use the camera")
  (setq cmacs-handtrack--camera-timer
        (run-with-timer 0.25 0.25 #'cmacs-handtrack--camera-tick)))

(defun cmacs-handtrack--camera-tick ()
  "Start tracking when the camera has opened, give up when it has not."
  (cond
   ((not cmacs-handtrack-mode) (cmacs-handtrack--stop-waiting))
   ((cmacs-handtrack--camera-pending-p))
   (t
    (cmacs-handtrack--stop-waiting)
    (let ((status (cmacs-camera-status)))
      (condition-case err
          (if (plist-get status :open)
              (cmacs-handtrack--open)
            (cmacs-handtrack--give-up)
            (message "Hands: no camera%s"
                     (if (plist-get status :error)
                         (format " (%s)" (plist-get status :error))
                       "")))
        (error (message "Hands: %s" (error-message-string err))))))))

(defvar-keymap cmacs-handtrack-mode-map
  :doc "Keymap for `cmacs-handtrack-mode': the camera's hand gestures."
  "<hand-left-palm-up>"    #'cmacs-handtrack-describe
  "<hand-right-palm-up>"   #'ignore
  "<hand-left-palm-down>"  #'ignore
  "<hand-right-palm-down>" #'ignore
  "<hand-left-pinch>"      #'ignore
  "<hand-right-pinch>"     #'ignore
  "<hand-zoom-in>"         #'ignore
  "<hand-zoom-out>"        #'ignore)

;;;###autoload
(define-minor-mode cmacs-handtrack-mode
  "Track hands with the camera, as gestures.
Opens the camera (its indicator shows) and runs MediaPipe's hand models
on onnxruntime.  Needs the models: \\[cmacs-handtrack-download-models]."
  :global t
  :keymap cmacs-handtrack-mode-map
  :group 'cmacs-handtrack
  (cond
   ((not cmacs-handtrack-mode)
    (cmacs-handtrack--stop-waiting)
    (when cmacs-handtrack-pointer-mode
      (cmacs-handtrack-pointer-mode -1))
    (when (cmacs-handtrack-built-p)
      (cmacs-handtrack-close))
    (when (fboundp 'cmacs-camera-release)
      (cmacs-camera-release 'cmacs-handtrack)))
   ((not (cmacs-handtrack-built-p))
    (setq cmacs-handtrack-mode nil)
    (user-error "This build has no hand tracking (--with-cmacs-handtrack)"))
   ((not (cmacs-handtrack-available-p))
    (setq cmacs-handtrack-mode nil)
    (user-error "This build has no onnxruntime; install onnxruntime-devel and reconfigure"))
   ((not (cmacs-handtrack-models-present-p))
    (setq cmacs-handtrack-mode nil)
    (user-error "No hand models in %s; M-x cmacs-handtrack-download-models"
                (car cmacs-handtrack-models-search-path)))
   (t
    (cmacs-handtrack--install-translations)
    (cmacs-handtrack--apply-options)
    (cmacs-camera-acquire 'cmacs-handtrack)
    (if (cmacs-handtrack--camera-pending-p)
        (cmacs-handtrack--wait-for-camera)
      (cmacs-handtrack--open)))))

;;;###autoload
(define-minor-mode cmacs-handtrack-pointer-mode
  "Make a camera hand the gowl desktop's pointer.
Turns on `cmacs-handtrack-mode' if it is off.  The hand moves the
pointer; a thumb-index tap clicks, the same pinch moved drags; with the
middle finger in the pinch too, moving scrolls and a tap right-clicks.
Off by default; turning it off releases anything held."
  :global t
  :group 'cmacs-handtrack-pointer
  (cond
   ((not cmacs-handtrack-pointer-mode)
    (when (fboundp 'cmacs-handtrack-set-option)
      (cmacs-handtrack-set-option 'pointer nil)))
   ((not (fboundp 'gowl-pointer-warp))
    (setq cmacs-handtrack-pointer-mode nil)
    (user-error "This build has no gowl compositor to point at"))
   (t
    (condition-case err
        (progn
          (unless cmacs-handtrack-mode
            (cmacs-handtrack-mode 1))
          (cmacs-handtrack--apply-options)
          (cmacs-handtrack-set-option 'pointer t))
      (error
       (setq cmacs-handtrack-pointer-mode nil)
       (signal (car err) (cdr err)))))))


;;;; Calibrating the pointing history's clock

(defconst cmacs-handtrack--point-calibration-reach 1500
  "Milliseconds either side of the key press a pinch may be and count.")

(defun cmacs-handtrack--point-calibration (press status)
  "The camera delay a key press at PRESS and STATUS's last pinch imply.
PRESS is on the clock of `cmacs-handtrack-point-history-now'; STATUS is
`cmacs-handtrack-point-history-status'.  Return (OFFSET . LATENCY), or
nil when no hand closed a pinch near PRESS.  OFFSET is how many
milliseconds after the key the pinch was stamped, with the latency
correction now in force; LATENCY is the value of
`cmacs-handtrack-point-latency-ms' that would have made it zero."
  (let* ((pinches (delq nil (list (plist-get status :pinch-left)
                                  (plist-get status :pinch-right))))
         (near (cl-remove-if
                (lambda (ms)
                  (> (abs (- ms press))
                     cmacs-handtrack--point-calibration-reach))
                pinches))
         ;; Both hands pinched: the one nearer the key is the one meant.
         (pinch (car (sort near (lambda (a b)
                                  (< (abs (- a press)) (abs (- b press))))))))
    (when pinch
      (let ((offset (- pinch press)))
        (cons offset (+ (or (plist-get status :latency-ms) 0) offset))))))

(defun cmacs-handtrack--point-calibration-report (press)
  "Say what the pinch nearest the key press at PRESS measured."
  (let ((cal (cmacs-handtrack--point-calibration
              press (cmacs-handtrack-point-history-status))))
    (if (null cal)
        (message "Hands: no pinch seen near the key press; is a hand in view?")
      (message "Hands: the pinch was stamped %+d ms from the key.  \
For that to be 0, set `cmacs-handtrack-point-latency-ms' to %d \
(a camera frame is %d ms, so repeat and take the middle)."
               (car cal) (cdr cal) 33))))

;;;###autoload
(defun cmacs-handtrack-point-calibrate ()
  "Measure the delay between the camera and the pointing history's clock.
With hands tracked (`cmacs-handtrack-mode'), close a thumb-index pinch
with one hand and press a key with the other at the same instant.  The
frame in which the pinch closed is stamped the way pointing samples
are; its distance from the key press is shown, with the value of
`cmacs-handtrack-point-latency-ms' that would make it zero.

Your own timing and the camera's frame interval (33 ms at 30 frames a
second) are in that figure, so repeat it a few times and take the
middle.  It is the companion of `cmacs-deixis-calibrate', which
measures the same thing for the spoken word."
  (interactive)
  (unless (fboundp 'cmacs-handtrack-point-history-status)
    (user-error "This build has no pointing history"))
  (unless (plist-get (cmacs-handtrack-status) :running)
    (user-error "Turn on `cmacs-handtrack-mode' first"))
  (read-event "Pinch with one hand and press a key with the other, \
at the same instant: ")
  (let ((press (cmacs-handtrack-point-history-now)))
    ;; The frame holding the pinch may still be in the networks; ask
    ;; once it has had time to come out, without blocking anything.
    (run-at-time 0.7 nil #'cmacs-handtrack--point-calibration-report press)
    (message "Hands: looking for the pinch...")))

(provide 'cmacs-handtrack)

;;; cmacs-handtrack.el ends here
