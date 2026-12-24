;;; cmacs-audio-tests.el --- ERT for cmacs-audio  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Gated on (cmacs-feature-p 'audio).  Uses the synthetic
;; `audiotestsrc' capture source so no microphone hardware is required.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(when (cmacs-feature-p 'audio)
  (require 'cmacs-audio))

(ert-deftest cmacs-audio--supported-matches-feature ()
  "`cmacs-feature-p 'audio' agrees with `cmacs-audio-supported-p'."
  (skip-unless (fboundp 'cmacs-audio-supported-p))
  (should (eq (cmacs-feature-p 'audio)
              (and (cmacs-audio-supported-p) t))))

(ert-deftest cmacs-audio--capture-open-close ()
  "Open + close a synthetic capture stream; verify registry hygiene."
  (skip-unless (cmacs-feature-p 'audio))
  (let* ((before (length (cmacs-audio-list)))
         (h (cmacs-audio--capture-open-1 :source 'test
                                         :rate 16000 :channels 1)))
    (should (integerp h))
    (should (eq (cmacs-audio-state h) 'ready))
    (cmacs-audio-start h)
    (sleep-for 0.25)
    (let ((pcm (cmacs-audio-read-pcm h 1600)))
      (should (stringp pcm)))
    (cmacs-audio-close h)
    (should (= before (length (cmacs-audio-list))))))

(ert-deftest cmacs-audio--waveform-svg-format ()
  "Waveform renderer produces a parseable SVG fragment."
  (skip-unless (cmacs-feature-p 'audio))
  (let* ((pcm (make-string (* 2 16000) 0))   ;; 1 s of silence
         (svg (cmacs-audio-waveform-svg pcm 400 60)))
    (should (string-prefix-p "<svg " svg))
    (should (string-suffix-p "</svg>\n" svg))))

(defun cmacs-audio-tests--child (form)
  "Evaluate FORM in a child Emacs and return (EXIT . OUTPUT).
For what used to crash: EXIT is a signal name when it still does."
  (with-temp-buffer
    (cons (call-process (expand-file-name invocation-name invocation-directory)
                        nil t nil "-Q" "--batch" "--eval" (format "%S" form))
          (buffer-string))))

(defun cmacs-audio-tests--wait (pred seconds)
  "Wait up to SECONDS for PRED to return non-nil, and return its value."
  (let ((deadline (+ (float-time) seconds)) value)
    (while (and (not (setq value (funcall pred)))
                (< (float-time) deadline))
      (sleep-for 0.05))
    value))

(defmacro cmacs-audio-tests--with-capture (var &rest body)
  "Run BODY with VAR bound to a started synthetic capture stream."
  (declare (indent 1))
  `(let ((,var (cmacs-audio--capture-open-1 :source 'test
                                            :rate 16000 :channels 1)))
     (unwind-protect
         (progn (cmacs-audio-start ,var) ,@body)
       (when (memql ,var (cmacs-audio-list))
         (cmacs-audio-close ,var)))))

(ert-deftest cmacs-audio--pcm-calls-reject-bad-input ()
  "Pushing PCM to a file player, or draining a silly count, is an error.
The first divided by the channel count of a stream that has none."
  (skip-unless (cmacs-feature-p 'audio))
  (let ((r (cmacs-audio-tests--child
            '(let ((h (cmacs-audio--playback-open-file-1
                       "file:///nonexistent.wav")))
               (princ (list (condition-case nil (cmacs-audio-push-pcm h "abcd")
                              (cmacs-audio-error 'refused))
                            (condition-case nil (cmacs-audio-read-pcm h -1)
                              (error 'negative))))))))
    (should (equal r '(0 . "(refused negative)"))))
  (cmacs-audio-tests--with-capture h
    (sleep-for 0.3)
    ;; "Everything there is" allocates what there is.
    (let ((pcm (cmacs-audio-read-pcm h most-positive-fixnum)))
      (should (< 0 (length pcm) 320000)))))

(ert-deftest cmacs-audio--long-recording-is-complete ()
  "A recording longer than one buffer keeps every sample, in order.
The source is a 440 Hz sine, so a lost or repeated stretch shows as a
step larger than the sine ever takes."
  (skip-unless (cmacs-feature-p 'audio))
  (let ((wav (make-temp-file "cmacs-audio-" nil ".wav")) pos)
    (unwind-protect
        (cmacs-audio-tests--with-capture h
          (sleep-for 11.5)
          (setq pos (/ (car (cmacs-audio-position h)) 1e9))
          (cmacs-audio-stop h)
          (cmacs-audio-write-file h wav)
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally wav)
            (let* ((n (/ (- (buffer-size) 44) 2))
                   (at (lambda (i)
                         (let* ((p (+ 45 (* 2 i)))
                                (v (+ (char-after p)
                                      (* 256 (char-after (1+ p))))))
                           (if (> v 32767) (- v 65536) v))))
                   (prev (funcall at 0))
                   (peak 0) (step 0))
              ;; More than the 10 s that used to be kept.
              (should (> n (* 10.5 16000)))
              ;; The header says what the file holds.
              (should (= (* 2 n)
                         (cl-loop for i below 4
                                  sum (ash (char-after (+ 41 i)) (* 8 i)))))
              (dotimes (i n)
                (let ((v (funcall at i)))
                  (setq step (max step (abs (- v prev)))
                        peak (max peak (abs v))
                        prev v)))
              (should (> peak 10000))
              (should (< step (* peak 0.2)))
              (should (< (abs (- pos (/ n 16000.0))) 0.5)))))
      (delete-file wav))))

(ert-deftest cmacs-audio--indicator-follows-every-capture ()
  "The mode line shows the microphone for a capture however it is opened."
  (skip-unless (cmacs-feature-p 'audio))
  (let ((shown (lambda () (string-search "🎤" (or cmacs-audio--mode-line-state "")))))
    (should-not (funcall shown))
    ;; Straight at the primitive, as the voice engine does.
    (cmacs-audio-tests--with-capture h
      (should (cmacs-audio-capturing-p h))
      (should (funcall shown))
      (cmacs-audio-pause h)
      (should-not (funcall shown))
      (cmacs-audio-start h)
      (should (funcall shown))
      (cmacs-audio-stop h)
      (should-not (cmacs-audio-capturing-p h))
      (should-not (funcall shown))
      (cmacs-audio-start h)
      (should (funcall shown)))
    ;; Closed while recording.
    (should-not (funcall shown))
    (should (member '(:eval cmacs-audio--mode-line-state)
                    (default-value 'mode-line-misc-info)))))

(ert-deftest cmacs-audio--indicator-needs-no-library ()
  "A capture shows the indicator though cmacs-audio.el was never loaded."
  (skip-unless (cmacs-feature-p 'audio))
  (let ((r (cmacs-audio-tests--child
            '(let ((h (cmacs-audio--capture-open-1
                       :source 'test :rate 16000 :channels 1)))
               (cmacs-audio-start h)
               ;; By number: under LC_ALL=C, as the suite runs, the character
               ;; itself does not survive the child's command line.
               (princ (if (string-search (string (string-to-number "1F3A4" 16))
                                         cmacs-audio--mode-line-state)
                          "shown" "hidden"))
               (cmacs-audio-close h)))))
    (should (equal r '(0 . "shown")))))

(ert-deftest cmacs-audio--failed-write-releases-microphone ()
  "A recording that cannot be written stops, and can be written again."
  (skip-unless (cmacs-feature-p 'audio))
  (let ((wav (make-temp-file "cmacs-audio-" nil ".wav")))
    (unwind-protect
        (cmacs-audio-tests--with-capture h
          (sleep-for 0.4)
          (should-error (cmacs-audio--finish-recorder
                         h "/nonexistent-directory/x.wav"))
          (should-not (cmacs-audio-capturing-p h))
          (should (memql h (cmacs-audio-list)))
          (cmacs-audio--finish-recorder h wav)
          (should (> (file-attribute-size (file-attributes wav)) 5000))
          (should-not (memql h (cmacs-audio-list))))
      (delete-file wav))))

(ert-deftest cmacs-audio--file-player-closes-itself ()
  "A file player closes its stream when it ends or fails.
The file does not exist, so nothing is played."
  (skip-unless (cmacs-feature-p 'audio))
  (let ((h (cmacs-audio-play-file "/nonexistent-directory/x.wav")))
    (should (integerp h))
    (should (cmacs-audio-tests--wait
             (lambda () (not (memql h (cmacs-audio-list)))) 5)))
  (dolist (state '(eos error))
    (let (closed)
      (cl-letf (((symbol-function 'cmacs-audio-close)
                 (lambda (h) (push h closed))))
        (cmacs-audio--close-when-done 7 'playing)
        (should-not closed)
        (cmacs-audio--close-when-done 7 state)
        (should (equal closed '(7)))))))

(provide 'cmacs-audio-tests)

;;; cmacs-audio-tests.el ends here
