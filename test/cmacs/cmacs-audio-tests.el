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

;; The compiler does not see the `require' above.  Without these a compiled
;; test would bind `cmacs-audio-capture-source' lexically, and record from
;; the microphone of whoever runs the suite.
(defvar cmacs-audio-capture-source)
(defvar cmacs-audio--mode-line-state)
(defvar cmacs-audio--pending-recording)
(defvar cmacs-voice--owners)
(defvar cmacs-voice--capture)
(defvar cmacs-voice--timer)
(defvar cmacs-voice-owner-change-functions)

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

(ert-deftest cmacs-audio--level-meter-reports ()
  "A stream with a level meter calls its handlers and answers a level."
  (skip-unless (cmacs-feature-p 'audio))
  (let ((h (cmacs-audio--capture-open-1 :source 'test :rate 16000 :channels 1
                                        :level-meter t))
        (seen nil))
    (unwind-protect
        (progn
          (cmacs-audio-add-level-handler
           h (lambda (handle peak rms) (push (list handle peak rms) seen)))
          (cmacs-audio-start h)
          (should (cmacs-audio-tests--wait (lambda () seen) 5))
          (pcase-let ((`(,handle ,peak ,rms) (car seen)))
            (should (eql handle h))
            ;; A tone, in dB below full scale.
            (should (< -60 rms peak 0.1)))
          (should-not (equal (cmacs-audio-level h) '(0.0 . 0.0))))
      (cmacs-audio-close h))))

(ert-deftest cmacs-audio--stop-all-tells-the-engine ()
  "After stop-all nobody believes that they hold the microphone."
  (skip-unless (and (cmacs-feature-p 'audio) (require 'cmacs-voice nil t)))
  (let ((cmacs-audio-capture-source 'test)
        (cmacs-voice--owners nil) (cmacs-voice--capture nil)
        (cmacs-voice--timer nil) (cmacs-voice-owner-change-functions nil)
        (log nil))
    (unwind-protect
        (progn
          (cmacs-voice-acquire 'loop :consumer #'ignore
                               :suspend (lambda () (push 'suspend log))
                               :resume (lambda () (push 'resume log))
                               :stop (lambda () (push 'stop log)
                                       (cmacs-voice-release 'loop)))
          (cmacs-audio-open-recorder)
          (should (cmacs-voice-mic-open-p))
          (setq log nil)
          (cmacs-audio-stop-all)
          (should-not (cmacs-voice-owners))
          (should-not (cmacs-voice-mic-open-p))
          (should-not (cmacs-audio-list))
          ;; Ended, not woken up first.
          (should (equal log '(stop))))
      (cmacs-voice-stop-all)
      (mapc #'cmacs-audio-close (cmacs-audio-list)))))

(ert-deftest cmacs-audio--one-open-ended-recording ()
  "A second recording without an end is refused; the first can be finished."
  (skip-unless (cmacs-feature-p 'audio))
  (let* ((cmacs-audio-capture-source 'test)
         (cmacs-audio--pending-recording nil)
         (dir (file-name-as-directory (make-temp-file "cmacs-audio-rec" t)))
         (default-directory dir))
    (unwind-protect
        (progn
          (cmacs-audio-record-to-file "first.wav")
          (let ((pending cmacs-audio--pending-recording))
            (should-error (cmacs-audio-record-to-file "second.wav")
                          :type 'user-error)
            (should (equal pending cmacs-audio--pending-recording)))
          (should (= (length (cmacs-audio-list)) 1))
          (sleep-for 0.3)
          (cmacs-audio-finish-recording)
          (should (file-exists-p (expand-file-name "first.wav" dir)))
          (should-not (cmacs-audio-list)))
      (mapc #'cmacs-audio-close (cmacs-audio-list))
      (delete-directory dir t))))

(ert-deftest cmacs-audio--file-names-become-uris ()
  "What means something in a URI is encoded in a file name, not in a URI."
  (should (equal (cmacs-audio--uri "/m/a#b 50% ü?.mp3")
                 "file:///m/a%23b%2050%25%20%C3%BC%3F.mp3"))
  (should (equal (cmacs-audio--uri "https://x/y?z#1") "https://x/y?z#1")))

;;;; Buffers

(ert-deftest cmacs-audio--capture-asks-pipewire-for-buffers ()
  "A capture does not make do with the one buffer pipewiresrc asks for.
With one, a quarter or more of the audio was lost from when another
program shortened the graph's cycle.  It takes a PipeWire server with
two clients to see, so only the setting is checked."
  (let ((file (expand-file-name "cmacs/audio/cmacs-audio-stream.c" source-directory)))
    (skip-unless (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (should (re-search-forward "^#define CMACS_AUDIO_PIPEWIRE_BUFFERS (\\([0-9]+\\))" nil t))
      (should (>= (string-to-number (match-string 1)) 8))
      (should (re-search-forward
               "g_object_set (e, \"min-buffers\", CMACS_AUDIO_PIPEWIRE_BUFFERS, NULL);"
               nil t)))))

;;;; Output monitors

(ert-deftest cmacs-audio--monitor-capture ()
  "Capturing a monitor opens, or says that this source has none."
  (skip-unless (and (fboundp 'cmacs-audio-supported-p) (cmacs-audio-supported-p)))
  (dolist (source '(pipewire pulse))
    (dolist (device '(nil "some_sink" "some_sink.monitor"))
      (let ((h (condition-case err
                   (cmacs-audio--capture-open-1 :source source :monitor t :strict t
                                                :device device)
                 (cmacs-audio-error
                  ;; The plugin is not installed here.
                  (should (string-match-p "output monitor" (format "%s" err)))
                  nil))))
        (when h
          ;; Not started: opening alone touches no device.
          (should-not (cmacs-audio-capturing-p h))
          (cmacs-audio-close h))))))

(ert-deftest cmacs-audio--asked-from-aside ()
  "Under an RPC, where nothing may prompt, nobody is asking."
  (skip-unless (fboundp 'cmacs-audio--asked-from-aside-p))
  (should-not (cmacs-audio--asked-from-aside-p))
  (let ((inhibit-interaction t))
    (should (cmacs-audio--asked-from-aside-p))))

(provide 'cmacs-audio-tests)

;;; cmacs-audio-tests.el ends here
