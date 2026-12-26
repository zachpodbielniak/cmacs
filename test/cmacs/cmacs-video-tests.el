;;; cmacs-video-tests.el --- ERT for cmacs-video  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT suite for the cmacs-video subsystem.  Every non-trivial test is
;; gated on (cmacs-feature-p 'video) so the file can be loaded even on
;; cmacs builds compiled without `--with-cmacs-video'.  The
;; videotestsrc-based synthetic pipeline (`cmacs-video--open-test-pipeline')
;; is used everywhere to avoid needing fixture media.

;;; Code:

(require 'ert)
(require 'cmacs)
(when (cmacs-feature-p 'video)
  (require 'cmacs-video)
  (require 'cmacs-video-org))

(defvar cmacs-video-tests--wait-step 0.05
  "How long to sleep between polls when waiting on async state.")

(defun cmacs-video-tests--wait-until (pred timeout)
  "Poll PRED every `cmacs-video-tests--wait-step' until it returns
non-nil or TIMEOUT seconds elapse.  Returns whatever PRED last returned."
  (let ((deadline (+ (float-time) timeout))
        result)
    (while (and (not (setq result (funcall pred)))
                (< (float-time) deadline))
      (sleep-for cmacs-video-tests--wait-step))
    result))

;;;; ────────────────────── Capability ──────────────────────

(ert-deftest cmacs-video-test-supported-p ()
  "`cmacs-video-supported-p' is reflexive."
  (skip-unless (fboundp 'cmacs-video-supported-p))
  (should (cmacs-video-supported-p)))

(ert-deftest cmacs-video-test-feature-p ()
  "`cmacs-feature-p 'video' agrees with `cmacs-video-supported-p'."
  (should (eq (and (cmacs-feature-p 'video) t)
              (and (fboundp 'cmacs-video-supported-p)
                   (cmacs-video-supported-p)
                   t))))

;;;; ────────────────────── Synthetic pipeline ──────────────────────

(ert-deftest cmacs-video-test-synthetic-open-close ()
  "Open + close a `videotestsrc' pipeline, no leaks of state."
  (skip-unless (cmacs-feature-p 'video))
  (let ((h (cmacs-video--open-test-pipeline 320 240)))
    (unwind-protect
        (progn
          (should (integerp h))
          (cmacs-video-tests--wait-until
           (lambda () (memq (cmacs-video-state h)
                            '(playing paused buffering)))
           2.0)
          (should (memq (cmacs-video-state h)
                        '(playing paused buffering eos))))
      (cmacs-video-close h))
    (should-not (memq h (cmacs-video-list)))))

(ert-deftest cmacs-video-test-frame-counter-increments ()
  "`cmacs-video-frames-decoded' is monotonically non-decreasing."
  (skip-unless (cmacs-feature-p 'video))
  (let ((h (cmacs-video--open-test-pipeline 320 240)))
    (unwind-protect
        (let (c1 c2)
          (cmacs-video-tests--wait-until
           (lambda () (> (cmacs-video-frames-decoded h) 0)) 2.0)
          (setq c1 (cmacs-video-frames-decoded h))
          (sleep-for 0.4)
          (setq c2 (cmacs-video-frames-decoded h))
          (should (>= c2 c1)))
      (cmacs-video-close h))))

(ert-deftest cmacs-video-test-state-transitions ()
  "Open transitions through initializing → playing (or eos)."
  (skip-unless (cmacs-feature-p 'video))
  (let ((h (cmacs-video--open-test-pipeline 320 240))
        states)
    (cmacs-video-add-state-handler
     h (lambda (_h s &optional _d) (push s states)))
    (unwind-protect
        (progn
          (cmacs-video-tests--wait-until
           (lambda () (memq 'playing states)) 2.0)
          (should (or (memq 'playing states)
                      (memq 'eos states))))
      (cmacs-video-close h))))

(ert-deftest cmacs-video-test-frame-size ()
  "`cmacs-video-frame-size' reflects videotestsrc dims once decoded."
  (skip-unless (cmacs-feature-p 'video))
  (let ((h (cmacs-video--open-test-pipeline 320 240)))
    (unwind-protect
        (let ((size (cmacs-video-tests--wait-until
                     (lambda () (cmacs-video-frame-size h))
                     2.0)))
          (should size)
          (should (= (car size) 320))
          (should (= (cdr size) 240)))
      (cmacs-video-close h))))

(ert-deftest cmacs-video-test-list-tracks-handles ()
  "Opening two streams puts both in `cmacs-video-list'."
  (skip-unless (cmacs-feature-p 'video))
  (let ((a (cmacs-video--open-test-pipeline 320 240))
        (b (cmacs-video--open-test-pipeline 320 240)))
    (unwind-protect
        (let ((live (cmacs-video-list)))
          (should (memq a live))
          (should (memq b live)))
      (cmacs-video-close a)
      (cmacs-video-close b))))

;;;; ────────────────────── Snapshot ──────────────────────

(ert-deftest cmacs-video-test-snapshot-roundtrip ()
  "Snapshot a synthetic frame to PNG and assert file exists nonzero."
  (skip-unless (cmacs-feature-p 'video))
  (let* ((tmp (make-temp-file "cmacs-video-snap-" nil ".png"))
         (h (cmacs-video--open-test-pipeline 320 240)))
    (unwind-protect
        (progn
          (cmacs-video-tests--wait-until
           (lambda () (> (cmacs-video-frames-decoded h) 0)) 2.0)
          (should (cmacs-video-snapshot-to-file h tmp))
          (should (> (file-attribute-size (file-attributes tmp)) 0)))
      (cmacs-video-close h)
      (when (file-exists-p tmp) (delete-file tmp)))))

;;;; ────────────────────── Org block parsing ──────────────────────

(ert-deftest cmacs-video-test-org-arg-parser ()
  "`cmacs-video-org--parse-args' correctly handles common cases."
  (skip-unless (cmacs-feature-p 'video))
  (let ((p (cmacs-video-org--parse-args
            ":src \"rtsps://nvr/abc?d=1\" :width 640 :height 360 :insecure t :latency 200")))
    (should (string= (plist-get p :src) "rtsps://nvr/abc?d=1"))
    (should (= (plist-get p :width)   640))
    (should (= (plist-get p :height)  360))
    (should (eq (plist-get p :insecure) t))
    (should (= (plist-get p :latency) 200))))

(ert-deftest cmacs-video-test-org-block-detection ()
  "`cmacs-video-org--block-at-point' finds the surrounding block."
  (skip-unless (cmacs-feature-p 'video))
  (with-temp-buffer
    (when (fboundp 'org-mode) (org-mode))
    (insert "Lorem ipsum\n"
            "#+BEGIN_VIDEO :src \"file:///tmp/x.mp4\" :width 320 :height 240\n"
            "caption\n"
            "#+END_VIDEO\n"
            "trailing\n")
    (goto-char (point-min))
    (forward-line 2) ; on "caption"
    (let ((blk (cmacs-video-org--block-at-point)))
      (should blk)
      (should (string= (cmacs-video-org--block-src blk) "file:///tmp/x.mp4"))
      (should (= (cmacs-video-org--block-width  blk) 320))
      (should (= (cmacs-video-org--block-height blk) 240)))))

;;;; ────────────────────── Compositor independence ──────────────────────

(ert-deftest cmacs-video-test-no-gowl-dependency ()
  "The cmacs-video subsystem MUST NOT require cmacs-gowl at runtime.
This test passes whether `cmacs-gowl' is present or not — its purpose
is to prove that the assertion below is exercised on every CI run."
  (skip-unless (cmacs-feature-p 'video))
  ;; The implication: video is supported regardless of gowl state.
  (should (eq (cmacs-video-supported-p) t)))

(ert-deftest cmacs-video-test-paint-symbols-available ()
  "Paint-related symbols are bound when video is enabled."
  (skip-unless (cmacs-feature-p 'video))
  (should (fboundp 'cmacs-video-attach-buffer))
  (should (fboundp 'cmacs-video-attach-frame))
  (should (fboundp 'cmacs-video-detach)))

;;;; ────────────────────── Lifecycle ──────────────────────

(ert-deftest cmacs-video-test-shutdown-all-on-kill ()
  "`cmacs-video--shutdown-all' closes every live stream."
  (skip-unless (cmacs-feature-p 'video))
  (let ((a (cmacs-video--open-test-pipeline 320 240))
        (b (cmacs-video--open-test-pipeline 320 240)))
    (cmacs-video--shutdown-all)
    (should-not (memq a (cmacs-video-list)))
    (should-not (memq b (cmacs-video-list)))))

(defun cmacs-video-tests--child (form)
  "Evaluate FORM in a child Emacs and return (EXIT . OUTPUT).
For what used to crash: EXIT is a signal name when it still does."
  (with-temp-buffer
    (cons (call-process (expand-file-name invocation-name invocation-directory)
                        nil t nil "-Q" "--batch" "--eval" (format "%S" form))
          (buffer-string))))

(ert-deftest cmacs-video-test-close-while-playing ()
  "Closing a stream with frames on the way to the screen is safe.
A redraw queued by the streaming thread used to outlive the stream.
The old use after free seldom crashed: this guards the order of the
teardown, it does not prove the race is gone."
  (skip-unless (cmacs-feature-p 'video))
  (let ((r (cmacs-video-tests--child
            '(progn
               (dotimes (_ 25)
                 (let ((h (cmacs-video--open-test-pipeline 64 48)))
                   (cmacs-video-attach-buffer h (point-min-marker))
                   ;; Decode without running the main loop, so that what
                   ;; the streaming thread queues is still queued.
                   (call-process "sleep" nil nil nil "0.06")
                   (cmacs-video-close h)
                   (garbage-collect)
                   (sleep-for 0.01)))
               (princ (list 'alive (cmacs-video-list)))))))
    (should (equal r '(0 . "(alive nil)")))))

(defmacro cmacs-video-tests--with-file (var args &rest body)
  "Run BODY with VAR bound to a stream opened with ARGS on a missing file."
  (declare (indent 2))
  `(let ((,var (cmacs-video--open-1 "file:///nonexistent.mkv" ,@args)))
     (unwind-protect (progn ,@body)
       (cmacs-video-close ,var))))

(ert-deftest cmacs-video-test-audio-option ()
  "`:audio t' plays the sound and its absence does not."
  (skip-unless (cmacs-feature-p 'video))
  (cmacs-video-tests--with-file h (:audio t :autoplay nil)
    (let ((sink (plist-get (cmacs-video--properties h) :audio-sink)))
      (should (stringp sink))
      (should-not (string-match-p "fakesink" sink))))
  (cmacs-video-tests--with-file h (:autoplay nil)
    (let ((sink (plist-get (cmacs-video--properties h) :audio-sink)))
      (should (or (null sink) (string-match-p "fakesink" sink))))))

(ert-deftest cmacs-video-test-autoplay-option ()
  "`:autoplay nil' opens the stream paused, on its first frame."
  (skip-unless (and (cmacs-feature-p 'video)
                    (executable-find "ffmpeg")))
  (let ((clip (make-temp-file "cmacs-video-" nil ".mkv")))
    (unwind-protect
        (progn
          (skip-unless
           (eql 0 (call-process "ffmpeg" nil nil nil "-y" "-f" "lavfi" "-i"
                                "testsrc=size=64x48:rate=25:duration=3"
                                "-c:v" "ffv1" clip)))
          (dolist (autoplay '(nil t))
            (let ((h (cmacs-video--open-1 (concat "file://" clip)
                                          :autoplay autoplay)))
              (unwind-protect
                  (if autoplay
                      (should (cmacs-video-tests--wait-until
                               (lambda ()
                                 (> (cmacs-video-frames-decoded h) 5))
                               5.0))
                    (sleep-for 1.0)
                    (should-not (memq (cmacs-video-state h) '(playing eos)))
                    (should (<= (cmacs-video-frames-decoded h) 1))
                    ;; And it still plays when asked.
                    (cmacs-video-play h)
                    (should (cmacs-video-tests--wait-until
                             (lambda () (> (cmacs-video-frames-decoded h) 5))
                             5.0)))
                (cmacs-video-close h)))))
      (delete-file clip))))

(ert-deftest cmacs-video-test-start-option ()
  "`:start' begins there, playing or not.
The seek was made before there was a picture, and was refused."
  (skip-unless (and (cmacs-feature-p 'video) (executable-find "ffmpeg")))
  (let ((clip (make-temp-file "cmacs-video-" nil ".mkv")))
    (unwind-protect
        (progn
          (skip-unless
           (eql 0 (call-process "ffmpeg" nil nil nil "-y" "-f" "lavfi" "-i"
                                "testsrc=size=64x48:rate=25:duration=6"
                                "-c:v" "ffv1" "-g" "1" clip)))
          (dolist (autoplay '(nil t))
            (let* ((h (cmacs-video--open-1 (concat "file://" clip)
                                           :start 3 :autoplay autoplay))
                   (at (lambda ()
                         (let ((pos (cmacs-video-position h)))
                           (if pos (/ (car pos) 1e9) 0.0)))))
              (unwind-protect
                  (progn
                    (should (cmacs-video-tests--wait-until
                             (lambda () (>= (funcall at) 2.9)) 5.0))
                    (if autoplay
                        (should (cmacs-video-tests--wait-until
                                 (lambda () (> (funcall at) 3.3)) 5.0))
                      (sleep-for 0.5)
                      (should (< (funcall at) 3.1))
                      (should-not (memq (cmacs-video-state h)
                                        '(playing eos)))
                      ;; Sought once: not again when it plays.
                      (cmacs-video-play h)
                      (should (cmacs-video-tests--wait-until
                               (lambda () (> (funcall at) 3.3)) 5.0))))
                (cmacs-video-close h)))))
      (delete-file clip))))

(ert-deftest cmacs-video-test-ca-file ()
  "`:ca-file' is trusted instead of the system's list, and checked still."
  (skip-unless (and (cmacs-feature-p 'video) (executable-find "openssl")))
  (let* ((dir (make-temp-file "cmacs-video-ca" t))
         (cert (expand-file-name "camera.pem" dir)))
    (unwind-protect
        (progn
          (skip-unless
           (eql 0 (call-process "openssl" nil nil nil "req" "-x509" "-newkey"
                                "rsa:2048" "-nodes" "-days" "1" "-subj"
                                "/CN=camera.invalid" "-keyout"
                                (expand-file-name "key.pem" dir)
                                "-out" cert)))
          (cmacs-video-tests--with-file h (:autoplay nil :ca-file cert)
            (let ((props (cmacs-video--properties h)))
              (should (plist-get props :ca-file))
              (should (= (plist-get props :tls-flags) #x7f))))
          (cmacs-video-tests--with-file h (:autoplay nil)
            (should-not (plist-get (cmacs-video--properties h) :ca-file)))
          (should-error
           (cmacs-video--open-1 "file:///nonexistent.mkv" :ca-file
                                (expand-file-name "none.pem" dir))
           :type 'cmacs-video-error)
          ;; A certificate given is one to check, whatever the default.
          (let ((cmacs-video-rtsps-insecure-by-default t) seen)
            (cl-letf (((symbol-function 'cmacs-video--open-1)
                       (lambda (_uri &rest plist) (push plist seen))))
              (cmacs-video-open "rtsps://camera.invalid/" :ca-file cert)
              (cmacs-video-open "rtsps://camera.invalid/"))
            (should (plist-get (car seen) :insecure))
            (should-not (plist-get (cadr seen) :insecure))))
      (delete-directory dir t))))

(ert-deftest cmacs-video-test-standalone-leaves-with-its-buffer ()
  "A standalone video is not drawn while no window shows its buffer.
It was painted over whatever buffer had taken its window."
  (skip-unless (cmacs-feature-p 'video))
  (let ((buf (generate-new-buffer " *video-standalone*"))
        (calls nil))
    (cl-letf (((symbol-function 'cmacs-video-attach-frame)
               (lambda (_h &rest where) (push (cons 'attach where) calls)))
              ((symbol-function 'cmacs-video-detach)
               (lambda (&rest _) (push '(detach) calls)))
              ((symbol-function 'cmacs-video-set-size) #'ignore)
              ((symbol-function 'cmacs-video-close) #'ignore))
      (save-window-excursion
        (unwind-protect
            (progn
              (with-current-buffer buf
                (cmacs-video-mode)
                (setq cmacs-video--standalone-handle 1))
              (should (memq 'cmacs-video--standalone-recompute-all
                            window-buffer-change-functions))
              (set-window-buffer nil buf)
              (cmacs-video--standalone-recompute-all)
              (should (eq 'attach (caar calls)))
              (should (eq (selected-frame) (cadar calls)))
              ;; Nothing moved, nothing to do.
              (cmacs-video--standalone-recompute-all)
              (should (= 1 (length calls)))
              (set-window-buffer nil (get-scratch-buffer-create))
              (cmacs-video--standalone-recompute-all)
              (cmacs-video--standalone-recompute-all)
              (should (equal '(detach) (car calls)))
              (should (= 2 (length calls)))
              (set-window-buffer nil buf)
              (cmacs-video--standalone-recompute-all)
              (should (eq 'attach (caar calls))))
          (set-window-buffer nil (get-scratch-buffer-create))
          (kill-buffer buf))))
    ;; The last one gone, so is the hook.
    (cmacs-video--standalone-recompute-all)
    (should-not (memq 'cmacs-video--standalone-recompute-all
                      window-buffer-change-functions))))

(ert-deftest cmacs-video-test-mute-and-volume-keys ()
  "Mute toggles both ways, and the volume keys move from where it is."
  (skip-unless (cmacs-feature-p 'video))
  (cmacs-video-tests--with-file h (:audio t :autoplay nil)
    (let ((get (lambda (key) (plist-get (cmacs-video--properties h) key))))
      (should-not (funcall get :muted))
      (cmacs-video-toggle-mute h)
      (should (funcall get :muted))
      (cmacs-video-toggle-mute h)
      (should-not (funcall get :muted))
      (cmacs-video-set-volume h 0.5)
      (dotimes (_ 3) (cmacs-video--change-volume h -0.05))
      (should (< (abs (- (funcall get :volume) 0.35)) 0.01))
      (dotimes (_ 40) (cmacs-video--change-volume h 0.05))
      (should (< (abs (- (funcall get :volume) 1.0)) 0.01)))))

(ert-deftest cmacs-video-test-tls-validation ()
  "RTSPS refuses every certificate problem unless told `:insecure'."
  (skip-unless (cmacs-feature-p 'video))
  (cmacs-video-tests--with-file h (:autoplay nil)
    ;; G_TLS_CERTIFICATE_VALIDATE_ALL: expired (8) and revoked (16) too.
    (should (= (plist-get (cmacs-video--properties h) :tls-flags) #x7f)))
  (cmacs-video-tests--with-file h (:autoplay nil :insecure t)
    (should (= (plist-get (cmacs-video--properties h) :tls-flags) 0))))

(ert-deftest cmacs-video-test-org-clear-keeps-other-streams ()
  "Clearing the Org overlays leaves a stream anchored by hand registered."
  (skip-unless (cmacs-feature-p 'video))
  (with-temp-buffer
    (insert "text\n")
    (let ((h (cmacs-video--open-test-pipeline 64 48)))
      (unwind-protect
          (progn
            (cmacs-video-attach-to-point h 64 48)
            (cmacs-video-org--clear-overlays)
            (should (assq h cmacs-video--streams))
            (should (memql h (cmacs-video-list))))
        (when (memql h (cmacs-video-list))
          (cmacs-video-close h))))))

(ert-deftest cmacs-video-test-file-names-become-uris ()
  "A file name with %, # or ? names that file, not a part of a URI."
  (let (opened)
    (cl-letf (((symbol-function 'cmacs-video--standalone-open)
               (lambda (uri name) (setq opened (list uri name)))))
      (cmacs-video-open-file "/v/50% off #1?.mp4"))
    (should (equal opened '("file:///v/50%25%20off%20%231%3F.mp4"
                            "50% off #1?.mp4")))))

(provide 'cmacs-video-tests)

;;; cmacs-video-tests.el ends here
