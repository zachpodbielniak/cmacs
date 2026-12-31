;;; cmacs-transcribe-realtime-tests.el --- Tests for the live transcript  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Sessions run against fake devices, a fake detector, fake recognizers
;; and a clock the test moves, so nothing here records, needs a model or
;; depends on how fast the machine is.  The timer is never started: a
;; test calls the tick itself.
;;
;; Fake audio is readable: a frame filled with byte 100 is speech and a
;; frame of zeros is silence, which is all the fake detector looks at.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs nil t)
(require 'cmacs-transcribe-realtime nil t)

(defvar cmacs-ai-textops-provider)
(defvar cmacs-ai-textops-model)
(defvar cmacs-ai-default-provider)
(defvar cmacs-ai-default-model)

(defvar cmacs-rt-tests--now 0.0 "The time, as the code under test sees it.")
(defvar cmacs-rt-tests--taps nil "Alist (TAP . PCM waiting, or `dead').")
(defvar cmacs-rt-tests--opened nil "(DEVICE MONITOR) of every tap opened, newest first.")
(defvar cmacs-rt-tests--closed nil "Taps closed.")
(defvar cmacs-rt-tests--heard nil "(PCM . CALLBACK) given to the recognizer, newest first.")
(defvar cmacs-rt-tests--answers nil "Texts the recognizer gives, in order; `wait' holds one back.")
(defvar cmacs-rt-tests--streams nil "Plists given to the streaming recognizer, newest first.")
(defvar cmacs-rt-tests--fed nil "(STREAM . PCM) fed to it, newest first.")
(defvar cmacs-rt-tests--ffmpeg nil "Argument lists ffmpeg was run with, newest first.")
(defvar cmacs-rt-tests--ffmpeg-fails nil "What ffmpeg says when it is to fail.")

(defun cmacs-rt-tests--audio (seconds &optional speech)
  "SECONDS of silence, or of SPEECH, in whole frames.
Not one value all through: that is a microphone that is off."
  (let ((pcm (make-string (* 1024 (round (/ (* seconds 1000) 32)))
                          (if speech 100 0))))
    (unless (string-empty-p pcm) (aset pcm (1- (length pcm)) 1))
    pcm))

(defmacro cmacs-rt-tests--with (streaming offline &rest body)
  "Run BODY in a world of fakes, in a directory of its own.
STREAMING and OFFLINE say which recognizers are installed."
  (declare (indent 2) (debug t))
  `(let* ((cmacs-transcribe-realtime-directory (make-temp-file "cmacs-rt" t))
          (cmacs-transcribe-realtime--session nil)
          (cmacs-voice--owners nil) (cmacs-voice--capture nil) (cmacs-voice--timer nil)
          (cmacs-voice-owner-change-functions nil)
          (cmacs-transcribe-after-transcription-functions nil)
          (cmacs-transcribe-realtime-finished-functions nil)
          (cmacs-transcribe-realtime-inputs '(default))
          (cmacs-transcribe-realtime-outputs '(default))
          (cmacs-transcribe-realtime-text-mode 'corrected)
          (cmacs-transcribe-realtime-diarize nil)
          (cmacs-transcribe-realtime-save-audio t)
          (cmacs-transcribe-realtime-auto-summarize nil)
          (cmacs-transcribe-realtime-echo-similarity 0.7)
          (cmacs-transcribe-realtime-timestamps 'elapsed)
          (cmacs-transcribe-realtime-labels '((input . "Me") (output . "Them")))
          (cmacs-rt-tests--now 1000000.0)
          (cmacs-rt-tests--taps nil) (cmacs-rt-tests--opened nil)
          (cmacs-rt-tests--closed nil) (cmacs-rt-tests--heard nil)
          (cmacs-rt-tests--answers nil) (cmacs-rt-tests--streams nil)
          (cmacs-rt-tests--fed nil) (cmacs-rt-tests--ffmpeg nil)
          (cmacs-rt-tests--ffmpeg-fails nil)
          (inhibit-message t)
          (buffers (buffer-list)))
     (cl-letf (((symbol-function 'cmacs-transcribe-realtime--now)
                (lambda () cmacs-rt-tests--now))
               ((symbol-function 'cmacs-audio-supported-p) (lambda () t))
               ((symbol-function 'cmacs-audio--asked-from-aside-p) #'ignore)
               ((symbol-function 'cmacs-audio-list) #'ignore)
               ((symbol-function 'cmacs-voice-tap-open)
                (lambda (&optional device monitor)
                  (let ((tap (length cmacs-rt-tests--opened)))
                    (push (list device monitor) cmacs-rt-tests--opened)
                    (push (cons tap "") cmacs-rt-tests--taps)
                    tap)))
               ((symbol-function 'cmacs-voice-tap-read)
                (lambda (tap)
                  (let ((cell (assq tap cmacs-rt-tests--taps)))
                    (if (stringp (cdr cell)) (prog1 (cdr cell) (setcdr cell "")) nil))))
               ((symbol-function 'cmacs-voice-tap-close)
                (lambda (tap) (push tap cmacs-rt-tests--closed)))
               ((symbol-function 'cmacs-speech-vad-open) (lambda (&rest _) 'vad))
               ((symbol-function 'cmacs-speech-vad-close) #'ignore)
               ((symbol-function 'cmacs-speech-vad-feed)
                (lambda (_vad pcm callback)
                  (funcall callback
                           (list (cons :probs
                                       (vconcat (cl-loop for i from 0 below (length pcm) by 1024
                                                         collect (if (= (aref pcm i) 100) 0.9 0.0))))))))
               ((symbol-function 'cmacs-speech-can-p)
                (lambda (component &rest _)
                  (pcase component
                    ('stt-live (and ,offline '(:backend fake :model "fake-model")))
                    ('stt-stream (and ,streaming '(:backend fake)))
                    ('diarize '(:backend fake)))))
               ((symbol-function 'cmacs-speech-transcribe)
                (lambda (pcm callback &rest _)
                  (push (cons pcm callback) cmacs-rt-tests--heard)
                  (let ((answer (if cmacs-rt-tests--answers
                                    (pop cmacs-rt-tests--answers) "words")))
                    (unless (eq answer 'wait)
                      (funcall callback (if (consp answer) answer
                                          (list (cons :text answer))))))))
               ((symbol-function 'cmacs-speech-stream-open)
                (lambda (&rest plist)
                  (when ,streaming (push plist cmacs-rt-tests--streams) plist)))
               ((symbol-function 'cmacs-speech-stream-feed)
                (lambda (stream pcm) (push (cons stream pcm) cmacs-rt-tests--fed)))
               ((symbol-function 'cmacs-speech-stream-finish) #'ignore)
               ((symbol-function 'cmacs-speech-stream-close) #'ignore)
               ((symbol-function 'cmacs-transcribe-realtime--levels)
                (lambda (pcm)
                  (vconcat (cl-loop for i from 0 below (length pcm) by 1024
                                    collect (pcase (aref pcm i)
                                              (0 -80.0) (50 -40.0) (_ -30.0))))))
               ((symbol-function 'cmacs-transcribe-realtime--start-timer)
                (lambda (s)
                  (setf (cmacs-transcribe-realtime--session-last-tick s)
                        cmacs-rt-tests--now)
                  (cmacs-transcribe-realtime--update-header s)))
               ((symbol-function 'cmacs-transcribe-realtime--run-ffmpeg)
                (lambda (args callback)
                  (push args cmacs-rt-tests--ffmpeg)
                  (unless cmacs-rt-tests--ffmpeg-fails
                    (write-region "audio" nil
                                  (string-remove-prefix "file:" (car (last args)))
                                  nil 'silent))
                  (funcall callback cmacs-rt-tests--ffmpeg-fails)
                  nil)))
       (unwind-protect (progn ,@body)
         (when cmacs-transcribe-realtime--session
           (setf (cmacs-transcribe-realtime--session-state
                  cmacs-transcribe-realtime--session)
                 'done))
         (dolist (b (cl-set-difference (buffer-list) buffers))
           (with-current-buffer b (setq-local kill-buffer-query-functions nil))
           (kill-buffer b))
         (delete-directory cmacs-transcribe-realtime-directory t)))))

(defmacro cmacs-rt-tests--deftest (name doc &rest body)
  "An ERT test NAME with DOC and BODY, skipped without the feature."
  (declare (indent 1) (doc-string 2))
  `(ert-deftest ,name () ,doc
     (skip-unless (featurep 'cmacs-transcribe-realtime))
     ,@body))

(defun cmacs-rt-tests--start (&optional title)
  "Begin a session on the configured devices, called TITLE."
  (cmacs-transcribe-realtime--begin cmacs-transcribe-realtime-inputs
                                    cmacs-transcribe-realtime-outputs title))

(defun cmacs-rt-tests--source (s role)
  "The source of session S with ROLE."
  (cl-find role (cmacs-transcribe-realtime--session-sources s)
           :key #'cmacs-transcribe-realtime--src-role))

(defun cmacs-rt-tests--pass (s seconds &rest pcm)
  "Let SECONDS go by in session S, then tick.
PCM is (ROLE STRING ...): what each source captured meanwhile.  A source
not named captured silence; one given nil captured nothing at all."
  (cl-incf cmacs-rt-tests--now seconds)
  (dolist (src (cmacs-transcribe-realtime--session-sources s))
    (let* ((role (cmacs-transcribe-realtime--src-role src))
           (cell (assq (cmacs-transcribe-realtime--src-tap src) cmacs-rt-tests--taps)))
      (when (stringp (cdr cell))
        (setcdr cell (if (plist-member pcm role) (or (plist-get pcm role) "")
                       (cmacs-rt-tests--audio seconds))))))
  (cmacs-transcribe-realtime--on-tick s))

(defun cmacs-rt-tests--say (s role seconds answer)
  "In session S, ROLE speaks for SECONDS and is then quiet for one.
ANSWER is what the recognizer makes of it."
  (setq cmacs-rt-tests--answers (append cmacs-rt-tests--answers (list answer)))
  (cmacs-rt-tests--pass s seconds role (cmacs-rt-tests--audio seconds t))
  (cmacs-rt-tests--pass s 1))

(defun cmacs-rt-tests--texts (s)
  "The texts of the speech in session S, oldest first."
  (cl-loop for e in (cmacs-transcribe-realtime--sorted s)
           when (eq (cmacs-transcribe-realtime--entry-kind e) 'speech)
           collect (cmacs-transcribe-realtime--entry-text e)))

(defun cmacs-rt-tests--buffer (s)
  "The text of the buffer of session S."
  (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
    (buffer-substring-no-properties (point-min) (point-max))))

(defun cmacs-rt-tests--tail (s)
  "The words shown as not final in session S."
  (when-let* ((x (overlay-get (cmacs-transcribe-realtime--session-overlay s)
                              'after-string)))
    (substring-no-properties x)))

(defun cmacs-rt-tests--finish (s)
  "Stop session S and tick until it is done."
  (cmacs-transcribe-realtime--finish s)
  (dotimes (_ 6)
    (unless (eq (cmacs-transcribe-realtime--session-state s) 'done)
      (cl-incf cmacs-rt-tests--now 1)
      (cmacs-transcribe-realtime--on-tick s))))

(defun cmacs-rt-tests--file (s name)
  "The contents of NAME in the directory of session S, or nil."
  (let ((f (cmacs-transcribe-realtime--path s name)))
    (and (file-exists-p f)
         (with-temp-buffer (insert-file-contents f) (buffer-string)))))

;;;; Devices

(cmacs-rt-tests--deftest cmacs-rt-test-default-devices
  "By default one default input and one default output are opened."
  (cmacs-rt-tests--with t t
    (cmacs-rt-tests--start)
    (should (equal (reverse cmacs-rt-tests--opened) '((nil nil) (nil t))))))

(cmacs-rt-tests--deftest cmacs-rt-test-nothing-to-listen-to
  "No input and no output is refused before anything is made."
  (cmacs-rt-tests--with t t
    (should-error (cmacs-transcribe-realtime-specific nil nil) :type 'user-error)
    (should-not cmacs-transcribe-realtime--session)
    (should-not (directory-files cmacs-transcribe-realtime-directory nil "[^.]"))))

(cmacs-rt-tests--deftest cmacs-rt-test-parse-devices
  "Monitors are outputs under the sink's own name."
  (should (equal (cmacs-transcribe-realtime--parse-devices
                  "[{\"name\":\"alsa_output.x.monitor\",\"description\":\"Monitor of Speakers\",\"monitor_source\":\"alsa_output.x\"},
                    {\"name\":\"alsa_input.y\",\"description\":\"Webcam, C920\",\"monitor_source\":\"\"},
                    {\"name\":\"bare\",\"description\":null,\"monitor_source\":null}]")
                 '((output "alsa_output.x" "Speakers")
                   (input "alsa_input.y" "Webcam, C920")
                   (input "bare" "bare")))))

(cmacs-rt-tests--deftest cmacs-rt-test-unknown-device-refused
  "A named device that is not there is an error, not the default device."
  (cmacs-rt-tests--with t t
    (cl-letf (((symbol-function 'cmacs-transcribe-realtime--devices)
               (lambda () '((input "mic" "A mic") (output "out" "Speakers")))))
      (should-error (cmacs-transcribe-realtime--begin '("gone") nil nil)
                    :type 'user-error)
      ;; An output's name is not an input's.
      (should-error (cmacs-transcribe-realtime--begin '("out") nil nil)
                    :type 'user-error)
      (should-not cmacs-rt-tests--opened)
      (let ((s (cmacs-transcribe-realtime--begin '("mic") '("out.monitor") nil)))
        (should (equal (reverse cmacs-rt-tests--opened) '(("mic" nil) ("out" t))))
        (should (equal (mapcar #'cmacs-transcribe-realtime--src-name
                               (cmacs-transcribe-realtime--session-sources s))
                       '("A mic" "Speakers")))))))

(cmacs-rt-tests--deftest cmacs-rt-test-read-devices
  "Picking offers none and default, and tells twins apart."
  (let ((devices '((input "a" "Webcam") (input "b" "Webcam") (output "c" "Speakers")))
        offered)
    (cl-letf (((symbol-function 'completing-read-multiple)
               (lambda (_prompt table &rest _)
                 (setq offered table)
                 (list "Webcam <b>" "default input"))))
      (should (equal (cmacs-transcribe-realtime--read-devices 'input devices)
                     '("b" default)))
      (should (equal offered '("default input" "none" "Webcam <a>" "Webcam <b>"))))
    (cl-letf (((symbol-function 'completing-read-multiple)
               (lambda (&rest _) (list "none"))))
      (should-not (cmacs-transcribe-realtime--read-devices 'output devices)))))

(cmacs-rt-tests--deftest cmacs-rt-test-open-failure-leaves-nothing
  "When the second device cannot be opened the first is let go."
  (cmacs-rt-tests--with t t
    (let ((open (symbol-function 'cmacs-voice-tap-open)))
      (cl-letf (((symbol-function 'cmacs-voice-tap-open)
                 (lambda (&optional device monitor)
                   (if monitor (error "No such device") (funcall open device monitor)))))
        (should-error (cmacs-rt-tests--start) :type 'user-error)
        (should (equal cmacs-rt-tests--closed '(0)))
        (should-not (cmacs-voice-owners))
        (should-not cmacs-transcribe-realtime--session)
        (should-not (directory-files cmacs-transcribe-realtime-directory nil "[^.]"))))))

(cmacs-rt-tests--deftest cmacs-rt-test-only-a-person-starts
  "An agent, an RPC client or a timer cannot start or resume a recording."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
        (cmacs-transcribe-realtime-toggle)
        (cl-letf (((symbol-function 'cmacs-audio--asked-from-aside-p) (lambda () t)))
          (should-error (cmacs-transcribe-realtime-toggle))
          (should (eq (cmacs-transcribe-realtime--session-state s) 'paused))
          (setq cmacs-transcribe-realtime--session nil)
          (should-error (cmacs-transcribe-realtime))
          (should-error (cmacs-transcribe-realtime-specific '(default) nil))
          (should-not cmacs-transcribe-realtime--session))))))

(cmacs-rt-tests--deftest cmacs-rt-test-no-speech-events
  "What is heard does not reach the hooks that drive automation."
  (let* ((events nil)
         (cmacs-speech-event-functions (list (lambda (e _) (push e events)))))
    (cmacs-speech-emit 'transcription :text "open the door" :feature 'transcribe-realtime)
    (should-not events)
    (cmacs-speech-emit 'transcription :text "open the door" :feature 'dictate)
    (should (equal events '(transcription)))))

(cmacs-rt-tests--deftest cmacs-rt-test-lost-device
  "A device that goes silent is reported once, retried, and comes back.
The other source goes on, and time stays right."
  (cmacs-rt-tests--with t t
    (let* ((s (cmacs-rt-tests--start))
           (out (cmacs-rt-tests--source s 'output)))
      (setcdr (assq (cmacs-transcribe-realtime--src-tap out) cmacs-rt-tests--taps) 'dead)
      (dotimes (_ 7) (cmacs-rt-tests--pass s 1 'output nil))
      (should (cmacs-transcribe-realtime--src-lost out))
      (should (= (cl-count '(nil t) cmacs-rt-tests--opened :test #'equal) 2))
      (should (string-match-p "nothing arrives from default output" (cmacs-rt-tests--buffer s)))
      (dotimes (_ 6) (cmacs-rt-tests--pass s 1 'output nil))
      (should (= (cl-count-if (lambda (e) (string-match-p
                                           "nothing arrives"
                                           (or (cmacs-transcribe-realtime--entry-text e) "")))
                              (cmacs-transcribe-realtime--session-entries s))
                 1))
      (cmacs-rt-tests--say s 'output 2 "hello again everyone")
      (should-not (cmacs-transcribe-realtime--src-lost out))
      (should (string-match-p "default output is back" (cmacs-rt-tests--buffer s)))
      (let ((e (car (last (cl-remove 'speech (cmacs-transcribe-realtime--sorted s)
                                     :key #'cmacs-transcribe-realtime--entry-kind
                                     :test-not #'eq)))))
        (should (< (abs (- (cmacs-transcribe-realtime--entry-start e) 13000)) 700))))))

;;;; Clock and cutting

(cmacs-rt-tests--deftest cmacs-rt-test-idle-source-is-padded
  "A source that delivers nothing keeps up with the clock in silence."
  (cmacs-rt-tests--with t t
    (let* ((s (cmacs-rt-tests--start))
           (out (cmacs-rt-tests--source s 'output)))
      (dotimes (_ 20) (cmacs-rt-tests--pass s 0.2 'output nil))
      (should (< (abs (- (cmacs-transcribe-realtime--ms
                          (cmacs-transcribe-realtime--src-bytes out))
                         4000))
                 700))
      (should (zerop (% (cmacs-transcribe-realtime--src-bytes out) 2))))))

(cmacs-rt-tests--deftest cmacs-rt-test-utterance-is-cut
  "One utterance is one line, starting just before the speech does."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--pass s 3)
      (cmacs-rt-tests--say s 'input 2 " Hello [BLANK_AUDIO] there. ")
      (should (= (length cmacs-rt-tests--heard) 1))
      (should (equal (cmacs-rt-tests--texts s) '("Hello there.")))
      (let ((e (car (cmacs-transcribe-realtime--session-entries s))))
        (should (<= 2500 (cmacs-transcribe-realtime--entry-start e) 3000)))
      (should (string-match-p "^\\[00:00:02\\] Me: Hello there\\.$"
                              (cmacs-rt-tests--buffer s))))))

(cmacs-rt-tests--deftest cmacs-rt-test-click-is-not-speech
  "A sound shorter than a word is not sent to the recognizer."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--pass s 0.13 'input (cmacs-rt-tests--audio 0.13 t))
      (cmacs-rt-tests--pass s 1)
      (should-not cmacs-rt-tests--heard))))

(cmacs-rt-tests--deftest cmacs-rt-test-short-utterance-is-padded
  "whisper answers nothing for less than a second, so it gets more."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--say s 'input 0.3 "yes")
      (should (>= (length (caar cmacs-rt-tests--heard)) 32000)))))

;; A byte of 50 is sound that the voice detector does not take for speech.

(defun cmacs-rt-tests--noise (seconds)
  "SECONDS of sound without voice."
  (let ((pcm (cmacs-rt-tests--audio seconds)))
    (dotimes (i (length pcm)) (aset pcm i 50))
    (aset pcm (1- (length pcm)) 1)
    pcm))

(cmacs-rt-tests--deftest cmacs-rt-test-output-sound-is-transcribed
  "What an output plays is recognised when it does not sound like talking.
An input, and an output when so configured, goes by the voice detector."
  (pcase-dolist (`(,role ,detection ,texts)
                 '((output sound ("a song")) (output voice nil) (input sound nil)))
    (cmacs-rt-tests--with nil t
      (let* ((cmacs-transcribe-realtime-output-detection detection)
             (s (cmacs-rt-tests--start)))
        (setq cmacs-rt-tests--answers '("a song"))
        (cmacs-rt-tests--pass s 3 role (cmacs-rt-tests--noise 3))
        (cmacs-rt-tests--pass s 1)
        (should (equal (cmacs-rt-tests--texts s) texts))))))

(cmacs-rt-tests--deftest cmacs-rt-test-output-noise-does-not-hold-a-line
  "A pause in the speech ends the line though the noise behind it goes on.
A word or two is not enough: singing would be cut to pieces."
  (cmacs-rt-tests--with nil t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--pass s 3 'output (concat (cmacs-rt-tests--noise 1)
                                               (cmacs-rt-tests--audio 2 t)))
      (should-not cmacs-rt-tests--heard)
      (cmacs-rt-tests--pass s 1 'output (cmacs-rt-tests--noise 1))
      (should (= (length cmacs-rt-tests--heard) 1))))
  (cmacs-rt-tests--with nil t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--pass s 4 'output (concat (cmacs-rt-tests--noise 1)
                                               (cmacs-rt-tests--audio 0.3 t)
                                               (cmacs-rt-tests--noise 2.7)))
      (should-not cmacs-rt-tests--heard)
      ;; Sound without voice is cut sooner than somebody talking.
      (cmacs-rt-tests--pass s 8 'output (cmacs-rt-tests--noise 8))
      (should (= (length cmacs-rt-tests--heard) 1)))))

(cmacs-rt-tests--deftest cmacs-rt-test-dead-microphone
  "An input that never made a sound is reported once; a gated one is not."
  (cmacs-rt-tests--with nil t
    (let ((s (cmacs-rt-tests--start))
          (dead (make-string 32000 128)))
      (dotimes (_ 12) (cmacs-rt-tests--pass s 1 'input dead 'output dead))
      (should (= (cl-count-if
                  (lambda (e) (string-match-p "sends no sound"
                                              (cmacs-transcribe-realtime--entry-text e)))
                  (cmacs-transcribe-realtime--session-entries s))
                 1))
      (should (= (cmacs-transcribe-realtime--src-level (cmacs-rt-tests--source s 'input))
                 -90.0))))
  (cmacs-rt-tests--with nil t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--pass s 1)
      (dotimes (_ 12) (cmacs-rt-tests--pass s 1 'input (make-string 32000 0)))
      (should-not (string-match-p "sends no sound" (cmacs-rt-tests--buffer s))))))

(cmacs-rt-tests--deftest cmacs-rt-test-monologue-is-cut
  "Somebody who does not pause is cut, and no audio is lost or doubled."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (dotimes (_ 50) (cmacs-rt-tests--pass s 1 'input (cmacs-rt-tests--audio 0.992 t)))
      (cmacs-rt-tests--pass s 1)
      (cmacs-rt-tests--pass s 1)
      (let ((heard (cl-loop for (pcm . _) in cmacs-rt-tests--heard
                            sum (cl-count 100 pcm))))
        (should (>= (length cmacs-rt-tests--heard) 3))
        (should (= heard (* 50 (cl-count 100 (cmacs-rt-tests--audio 0.992 t)))))))))

(cmacs-rt-tests--deftest cmacs-rt-test-detector-failure
  "When the detector fails loudness takes over, and nothing is lost."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (cl-letf (((symbol-function 'cmacs-speech-vad-feed)
                 (lambda (_ _ callback) (funcall callback '((:error . "broken")))))
                ((symbol-function 'cmacs-transcribe-realtime--levels)
                 (lambda (pcm) (vconcat (cl-loop for i from 0 below (length pcm) by 1024
                                                 collect (if (= (aref pcm i) 100) -20.0 -80.0))))))
        (cmacs-rt-tests--pass s 1)
        (cmacs-rt-tests--say s 'input 2 "still here")
        (should-not (cmacs-transcribe-realtime--src-vad (cmacs-rt-tests--source s 'input)))
        (should (equal (cmacs-rt-tests--texts s) '("still here")))))))

(cmacs-rt-tests--deftest cmacs-rt-test-opens-in-the-selected-window
  "Starting takes the window it was asked in, and splits nothing."
  (cmacs-rt-tests--with t t
    (save-window-excursion
      (delete-other-windows)
      (switch-to-buffer "*scratch*")
      (let ((window (selected-window)))
        (cmacs-transcribe-realtime)
        (should (one-window-p))
        (should (eq (selected-window) window))
        (should (eq (window-buffer window)
                    (cmacs-transcribe-realtime--session-buffer
                     cmacs-transcribe-realtime--session)))
        ;; Asked again from elsewhere, the same.
        (switch-to-buffer "*scratch*")
        (cmacs-transcribe-realtime)
        (should (one-window-p))
        (should (derived-mode-p 'cmacs-transcribe-realtime-mode))))))

(cmacs-rt-tests--deftest cmacs-rt-test-header-from-the-first-moment
  "The state is shown before anything has ticked."
  (cmacs-rt-tests--with t t
    (cl-letf (((symbol-function 'cmacs-transcribe-realtime--start-timer) #'ignore))
      (let ((s (cmacs-rt-tests--start)))
        (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
          (should (string-match-p "TRANSCRIBING" header-line-format)))
        ;; A second buffer for the session gets one as well.
        (with-current-buffer (cmacs-transcribe-realtime--make-buffer s)
          (should (string-match-p "TRANSCRIBING" header-line-format)))))))

(cmacs-rt-tests--deftest cmacs-rt-test-failing-mode-hook
  "A mode hook that signals does not leave a session nobody drives.
It did: no timer, no header, and nothing written, until C-c C-c."
  (cmacs-rt-tests--with t t
    (let ((timers 0) (start (symbol-function 'cmacs-transcribe-realtime--start-timer))
          (cmacs-transcribe-realtime-mode-hook (list (lambda () (error "Broken hook")))))
      (cl-letf (((symbol-function 'cmacs-transcribe-realtime--start-timer)
                 (lambda (s) (cl-incf timers) (funcall start s))))
        (let ((s (cmacs-rt-tests--start)))
          (should (= timers 1))
          (should (file-exists-p (cmacs-transcribe-realtime--path s "transcript.org")))
          (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
            (should (derived-mode-p 'cmacs-transcribe-realtime-mode))
            (should (string-match-p "TRANSCRIBING" header-line-format)))
          (cmacs-rt-tests--say s 'input 2 "heard")
          (should (equal (cmacs-rt-tests--texts s) '("heard"))))))))

(cmacs-rt-tests--deftest cmacs-rt-test-failed-start-leaves-nothing
  "When starting fails half way, the devices are closed and nothing stays."
  (cmacs-rt-tests--with t t
    (dolist (broken '(cmacs-transcribe-realtime--make-buffer
                      cmacs-transcribe-realtime--open-detector
                      cmacs-transcribe-realtime--start-timer))
      (setq cmacs-rt-tests--opened nil cmacs-rt-tests--closed nil)
      (let ((before (buffer-list)))
        (cl-letf (((symbol-function broken) (lambda (&rest _) (error "No"))))
          (should-error (cmacs-rt-tests--start)))
        (should-not cmacs-transcribe-realtime--session)
        (should-not (cmacs-voice-owners))
        (should (= (length cmacs-rt-tests--closed) (length cmacs-rt-tests--opened) 2))
        (should-not (cl-set-difference (buffer-list) before))
        (should-not (directory-files cmacs-transcribe-realtime-directory
                                     nil directory-files-no-dot-files-regexp))))))

(cmacs-rt-tests--deftest cmacs-rt-test-pause-is-not-recorded
  "Pausing closes the devices, and the clock stands still meanwhile."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--say s 'input 2 "before")
      (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
        (setq cmacs-rt-tests--answers '("cut off"))
        (cmacs-rt-tests--pass s 1 'input (cmacs-rt-tests--audio 1 t))
        (cmacs-transcribe-realtime-toggle)
        ;; What was being said is not lost.
        (should (equal (cmacs-rt-tests--texts s) '("before" "cut off")))
        (should (= (length cmacs-rt-tests--closed) 2))
        (should-not (cmacs-voice-owners))
        (should (string-match-p "PAUSED" header-line-format))
        (cl-incf cmacs-rt-tests--now 600)
        (cmacs-transcribe-realtime--on-tick s)
        (should (< (abs (- (cmacs-transcribe-realtime--elapsed s) 4)) 0.1))
        (cmacs-transcribe-realtime-toggle)
        (should (string-match-p "TRANSCRIBING" header-line-format))
        (should (cmacs-voice-owners))
        (cmacs-rt-tests--say s 'input 2 "after")
        (should (string-match-p "paused from" (cmacs-rt-tests--buffer s)))
        (let ((e (car (cmacs-transcribe-realtime--session-entries s))))
          (should (equal (cmacs-transcribe-realtime--entry-text e) "after"))
          (should (< 3000 (cmacs-transcribe-realtime--entry-start e) 5000))
          ;; Its time of day has the pause in it.
          (should (> (cmacs-transcribe-realtime--wall
                      s (cmacs-transcribe-realtime--entry-start e))
                     1000600.0)))))))

(cmacs-rt-tests--deftest cmacs-rt-test-pauses-do-not-drift
  "Pausing in the middle of a frame moves nothing that comes after it."
  (cmacs-rt-tests--with t t
    (let* ((s (cmacs-rt-tests--start))
           (in (cmacs-rt-tests--source s 'input)))
      (dotimes (_ 10)
        (cmacs-rt-tests--pass s 0.05 'input (make-string 1500 0))
        (cmacs-transcribe-realtime--pause s)
        (should (= (cmacs-transcribe-realtime--src-bytes in)
                   (* 1024 (cmacs-transcribe-realtime--src-frames in))))
        (cmacs-transcribe-realtime--continue s))
      ;; Speech from the very first frame on is still after the pause.
      (cmacs-rt-tests--say s 'input 1 "straight away")
      (should (equal (cmacs-transcribe-realtime--entry-text
                      (car (cmacs-transcribe-realtime--session-entries s)))
                     "straight away")))))

(cmacs-rt-tests--deftest cmacs-rt-test-suspend-is-not-recorded
  "An hour asleep is not an hour of silence; an hour busy is an hour heard."
  (cmacs-rt-tests--with t t
    (let* ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--pass s 1)
      (cl-incf cmacs-rt-tests--now 3600)
      (cmacs-transcribe-realtime--on-tick s)
      (should (< (cmacs-transcribe-realtime--elapsed s) 3))
      (should (< (cmacs-transcribe-realtime--src-bytes (cmacs-rt-tests--source s 'input))
                 200000))
      (should (string-match-p "nothing recorded from" (cmacs-rt-tests--buffer s)))
      ;; Emacs hung for 40 s; the devices kept what was said.
      (cmacs-rt-tests--pass s 40)
      (should (> (cmacs-transcribe-realtime--elapsed s) 40))
      (should (= (cl-count 'event (cmacs-transcribe-realtime--session-entries s)
                           :key #'cmacs-transcribe-realtime--entry-kind)
                 1)))))

;;;; Text

(cmacs-rt-tests--deftest cmacs-rt-test-live-words-are-replaced
  "Live words are an overlay only, and give way to the final text."
  (cmacs-rt-tests--with t t
    (let* ((s (cmacs-rt-tests--start))
           (in (cmacs-rt-tests--source s 'input))
           (stream (cmacs-transcribe-realtime--src-stream in)))
      (setq cmacs-rt-tests--answers '(wait))
      (cmacs-rt-tests--pass s 1 'input (cmacs-rt-tests--audio 1 t))
      (funcall (plist-get stream :on-partial) "HELLO WORLD")
      (should (equal (cmacs-rt-tests--tail s) "Me: Hello world …"))
      (should-not (string-match-p "Hello" (cmacs-rt-tests--buffer s)))
      (cmacs-rt-tests--pass s 1)
      ;; Spoken, not recognised yet.
      (should (equal (cmacs-rt-tests--tail s) "Me: Hello world"))
      ;; A late answer about it is not about the next utterance.
      (funcall (plist-get stream :on-partial) "HELLO WORLD STALE")
      (should (equal (cmacs-rt-tests--tail s) "Me: Hello world"))
      (funcall (cdar cmacs-rt-tests--heard) '((:text . "Hello, world.")))
      (should-not (cmacs-rt-tests--tail s))
      (should (equal (cmacs-rt-tests--texts s) '("Hello, world."))))))

(cmacs-rt-tests--deftest cmacs-rt-test-order-of-speakers
  "Whoever began first comes first, whoever is recognised first."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (setq cmacs-rt-tests--answers '("quick interruption here" "a long remark that began first"))
      (cmacs-rt-tests--pass s 1 'output (cmacs-rt-tests--audio 1 t))
      (cmacs-rt-tests--pass s 1 'output (cmacs-rt-tests--audio 1 t)
                            'input (cmacs-rt-tests--audio 1 t))
      (cmacs-rt-tests--pass s 1 'output (cmacs-rt-tests--audio 1 t))
      (cmacs-rt-tests--pass s 1)
      (should (equal (cmacs-rt-tests--texts s)
                     '("a long remark that began first" "quick interruption here")))
      (should (string-match-p "Them: a long.*\n.*Me: quick" (cmacs-rt-tests--buffer s))))))

(cmacs-rt-tests--deftest cmacs-rt-test-sentences-mode
  "Without live words no streaming recognizer is opened."
  (cmacs-rt-tests--with t t
    (let* ((cmacs-transcribe-realtime-text-mode 'sentences)
           (s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--say s 'input 2 "only this")
      (should-not cmacs-rt-tests--streams)
      (should (equal (cmacs-rt-tests--texts s) '("only this"))))))

(cmacs-rt-tests--deftest cmacs-rt-test-streaming-mode
  "Only the streaming recognizer is used, with the times it gives."
  (cmacs-rt-tests--with t t
    (let* ((cmacs-transcribe-realtime-text-mode 'streaming)
           (s (cmacs-rt-tests--start))
           (in (cmacs-rt-tests--source s 'input)))
      (cmacs-rt-tests--pass s 5 'input (cmacs-rt-tests--audio 5 t))
      (should cmacs-rt-tests--fed)
      (should-not cmacs-rt-tests--heard)
      (cl-letf (((symbol-function 'cmacs-speech-can-p) #'ignore))
        (funcall (plist-get (cmacs-transcribe-realtime--src-stream in) :on-final)
                 '((:text . "GOOD MORNING") (:start . 0) (:end . 4000)
                   (:words ("GOOD" 3000 3400) ("MORNING" 3400 4000)))))
      (should (string-match-p "\\[00:00:03\\] Me: Good morning" (cmacs-rt-tests--buffer s)))
      ;; Recovery starts behind it.
      (should (<= 3900 (cmacs-transcribe-realtime--ms
                        (cmacs-transcribe-realtime--settled s in))
                  4000))
      (cmacs-rt-tests--finish s)
      (should (eq (cmacs-transcribe-realtime--session-state s) 'done)))))

(cmacs-rt-tests--deftest cmacs-rt-test-missing-models
  "A mode without its model falls back and says so; without any, no session."
  ;; The engine that is missing is not reported as a missing model: the
  ;; model may well be there.
  (dolist (case '((t . "no streaming model is installed")
                  (nil . "built without sherpa")))
    (cl-letf (((symbol-function 'cmacs-speech-sherpa-available-p)
               (lambda (&rest _) (car case))))
      (cmacs-rt-tests--with nil t
        (let ((s (cmacs-rt-tests--start)))
          (should (eq (cmacs-transcribe-realtime--session-mode s) 'sentences))
          (should (string-match-p (cdr case) (cmacs-rt-tests--buffer s)))))))
  (cmacs-rt-tests--with t nil
    (let ((s (cmacs-rt-tests--start)))
      (should (eq (cmacs-transcribe-realtime--session-mode s) 'streaming))
      (should (string-match-p "only a streaming model" (cmacs-rt-tests--buffer s)))))
  (cmacs-rt-tests--with nil nil
    (should-error (cmacs-rt-tests--start) :type 'user-error)
    (should-not cmacs-rt-tests--opened)))

(cmacs-rt-tests--deftest cmacs-rt-test-stream-failure
  "When live words fail the text still comes."
  (cmacs-rt-tests--with t t
    (let* ((s (cmacs-rt-tests--start))
           (in (cmacs-rt-tests--source s 'input)))
      (funcall (plist-get (cmacs-transcribe-realtime--src-stream in) :on-error) "no memory")
      (cmacs-rt-tests--say s 'input 2 "regardless")
      (should (string-match-p "no live words (no memory)" (cmacs-rt-tests--buffer s)))
      (should (equal (cmacs-rt-tests--texts s) '("regardless"))))))

(cmacs-rt-tests--deftest cmacs-rt-test-backlog
  "A slow recognizer costs live words, never audio."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (setq cmacs-rt-tests--answers '(wait))
      (dotimes (i 8)
        (cmacs-rt-tests--pass s 2 'input (cmacs-rt-tests--audio 2 t))
        (when (= i 5) (setq cmacs-rt-tests--fed nil))
        (cmacs-rt-tests--pass s 1))
      (should (= (length (cmacs-transcribe-realtime--waiting s)) 8))
      (should-not cmacs-rt-tests--fed)
      (should (string-match-p "s behind"
                              (buffer-local-value
                               'header-line-format
                               (cmacs-transcribe-realtime--session-buffer s))))
      (funcall (cdar cmacs-rt-tests--heard) '((:text . "first")))
      (should (= (length (cmacs-rt-tests--texts s)) 8)))))

(cmacs-rt-tests--deftest cmacs-rt-test-recognizer-error
  "An utterance that cannot be recognised keeps its live words, or says so."
  (cmacs-rt-tests--with t t
    (let* ((s (cmacs-rt-tests--start))
           (in (cmacs-rt-tests--source s 'input)))
      (setq cmacs-rt-tests--answers (list '((:error . "boom")) '((:error . "boom"))))
      (cmacs-rt-tests--pass s 1 'input (cmacs-rt-tests--audio 1 t))
      (funcall (plist-get (cmacs-transcribe-realtime--src-stream in) :on-partial) "roughly this")
      (cmacs-rt-tests--pass s 1)
      (cmacs-rt-tests--pass s 1 'input (cmacs-rt-tests--audio 1 t))
      (cmacs-rt-tests--pass s 1)
      (should (equal (cmacs-rt-tests--texts s) '("roughly this" "<not transcribed>"))))))

(cmacs-rt-tests--deftest cmacs-rt-test-echo
  "What the microphone hears of the speakers is dropped, in either order."
  (cmacs-rt-tests--with t t
    (dolist (first '(output input))
      (let ((s (cmacs-rt-tests--start)))
        (dolist (role (if (eq first 'output) '(output input) '(input output)))
          (cmacs-transcribe-realtime--add-speech
           s role 1000 4000 (if (eq role 'output) "Can you send me the quarterly report today?"
                              "can you send me a quarterly report today")))
        (should (equal (cmacs-rt-tests--texts s)
                       '("Can you send me the quarterly report today?")))
        (should-not (string-match-p "Me:" (cmacs-rt-tests--buffer s)))
        ;; Speaking over somebody is not an echo of them...
        (cmacs-transcribe-realtime--add-speech s 'input 2000 4000 "sure I will do that after lunch")
        ;; ...nor is a short answer that they also happened to say...
        (cmacs-transcribe-realtime--add-speech s 'input 3000 3500 "today")
        ;; ...nor the same words an hour later.
        (cmacs-transcribe-realtime--add-speech
         s 'input 3600000 3603000 "can you send me the quarterly report today")
        (should (= (length (cmacs-rt-tests--texts s)) 4)))))
  (cmacs-rt-tests--with t t
    (let ((cmacs-transcribe-realtime-echo-similarity nil)
          (s (cmacs-rt-tests--start)))
      (cmacs-transcribe-realtime--add-speech s 'output 0 1000 "the very same words")
      (cmacs-transcribe-realtime--add-speech s 'input 0 1000 "the very same words")
      (should (= (length (cmacs-rt-tests--texts s)) 2)))))

;;;; Buffer

(cmacs-rt-tests--deftest cmacs-rt-test-following
  "A window at the end follows; one that was moved up stays where it is."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (save-window-excursion
        (switch-to-buffer (cmacs-transcribe-realtime--session-buffer s))
        (goto-char (point-max))
        (cmacs-rt-tests--say s 'input 2 "one")
        (should (= (point) (point-max)))
        ;; On the last line, where Evil's G leaves point.
        (forward-line -1)
        (cmacs-rt-tests--say s 'input 2 "two")
        (should (= (point) (point-max)))
        (forward-line -2)
        (let ((here (point)))
          (cmacs-rt-tests--say s 'input 2 "three")
          (should (= (point) here)))
        (goto-char (point-max))
        (cmacs-transcribe-realtime-toggle-follow)
        (should (string-match-p "not following" header-line-format))
        (let ((here (point)))
          (cmacs-rt-tests--say s 'input 2 "four")
          (should (= (point) here)))
        (cmacs-transcribe-realtime-toggle-follow)
        (should (= (point) (point-max)))))))

(cmacs-rt-tests--deftest cmacs-rt-test-buffer-is-read-only
  "Nobody types into the transcript, and it never looks modified."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--say s 'input 2 "text")
      (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
        (should-error (insert "x") :type 'buffer-read-only)
        (should-not (buffer-modified-p))))))

(cmacs-rt-tests--deftest cmacs-rt-test-motion-keys-are-free
  "The keys Evil moves with are bound neither here nor in the parent.
An overriding map takes its parent's keys from Evil as well."
  (dolist (key '("h" "j" "k" "l" "g" "G" "0" "$" "w" "b" "n" "N" "/" ";" "," "v" "V" "y"))
    (should (equal (cons key nil)
                   (cons key (lookup-key cmacs-transcribe-realtime-mode-map (kbd key))))))
  ;; `define-derived-mode' puts its own parent on a map without one.
  (with-temp-buffer
    (cmacs-transcribe-realtime-mode)
    (should-not (lookup-key (current-local-map) "g"))
    (should (derived-mode-p 'special-mode))))

(cmacs-rt-tests--deftest cmacs-rt-test-marks
  "Bookmarks and notes are lines, and are listed in the file."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--say s 'output 2 "the deadline is Friday")
      (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
        (cmacs-transcribe-realtime-bookmark)
        (cl-letf (((symbol-function 'read-string)
                   (lambda (&rest _) (cl-incf cmacs-rt-tests--now 20) "ask\nPriya")))
          (call-interactively #'cmacs-transcribe-realtime-note))
        (should-error (cmacs-transcribe-realtime-note "  ") :type 'user-error))
      ;; Placed when it was begun, not when it was done.
      (should (string-match-p "\\[00:00:03\\] ★ Bookmark\n\\[00:00:03\\] ✎ ask Priya"
                              (cmacs-rt-tests--buffer s)))
      (cmacs-rt-tests--finish s)
      (should (string-match-p "\\* Marked\n- =00:00:03= ★ \\*Bookmark\\*\n- =00:00:03= ✎ \\*Note:\\* ask Priya"
                              (cmacs-rt-tests--file s "transcript.org")))
      ;; Afterwards a mark belongs to the line at point, and is saved.
      (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
        (goto-char (point-min))
        (search-forward "deadline")
        (cmacs-transcribe-realtime-note "later thought"))
      (should (string-match-p "later thought" (cmacs-rt-tests--file s "transcript.org"))))))

(cmacs-rt-tests--deftest cmacs-rt-test-clock-timestamps
  "Lines can show the time of day; the file always has the elapsed time."
  (cmacs-rt-tests--with t t
    (let* ((cmacs-transcribe-realtime-timestamps 'clock)
           (s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--pass s 60)
      (cmacs-rt-tests--say s 'input 2 "now")
      (should (string-match-p
               (regexp-quote (format-time-string
                              "[%H:%M:%S] Me: now"
                              (cmacs-transcribe-realtime--wall
                               s (cmacs-transcribe-realtime--entry-start
                                  (car (cmacs-transcribe-realtime--session-entries s))))))
               (cmacs-rt-tests--buffer s)))
      (cmacs-rt-tests--finish s)
      (should (string-match-p "=00:00:59= \\*Me:\\* now\\|=00:01:00= \\*Me:\\* now"
                              (cmacs-rt-tests--file s "transcript.org"))))))

(cmacs-rt-tests--deftest cmacs-rt-test-play
  "RET plays from the line, during the meeting and after it; again stops."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)) (played nil) (closed nil) (playing '(77)))
      (cl-letf (((symbol-function 'cmacs-audio-play-file)
                 (lambda (f) (push f played) 77))
                ((symbol-function 'cmacs-audio-list) (lambda () playing))
                ((symbol-function 'cmacs-audio-close) (lambda (h) (push h closed)))
                ((symbol-function 'run-with-timer) #'ignore))
        (cmacs-rt-tests--pass s 4)
        (cmacs-rt-tests--say s 'output 3 "we ship the new version in March")
        (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
          (goto-char (point-min))
          (search-forward "March")
          (cmacs-transcribe-realtime-play)
          (let ((args (car cmacs-rt-tests--ffmpeg)))
            (should (= (cl-count "-i" args :test #'equal) 2))
            (should (< 3.4 (string-to-number (cadr (member "-ss" args))) 4.1)))
          (should (string-match-p "playing" header-line-format))
          ;; The speakers are listened to: their echo is not new speech.
          (cmacs-rt-tests--say s 'output 3 "we ship the new version in March")
          (should (= (length (cmacs-rt-tests--texts s)) 1))
          (cmacs-transcribe-realtime-play)
          (should (equal closed '(77)))
          (should-not (file-exists-p (car played)))
          (cl-incf cmacs-rt-tests--now 10)
          (cmacs-rt-tests--finish s)
          (goto-char (point-min))
          (search-forward "March")
          (cmacs-transcribe-realtime-play)
          (should (member (concat "file:" (cmacs-transcribe-realtime--path s "audio.ogg"))
                          (car cmacs-rt-tests--ffmpeg)))
          ;; It ended by itself: the next RET plays again.
          (setq playing nil)
          (cmacs-transcribe-realtime-play)
          (should (= (length played) 3)))))))

(cmacs-rt-tests--deftest cmacs-rt-test-play-in-mpv
  "S-RET opens mpv at the line: on a copy while recording, else on the .ogg."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)) (runs nil))
      (should (eq (lookup-key cmacs-transcribe-realtime-mode-map (kbd "S-<return>"))
                  #'cmacs-transcribe-realtime-play-in-mpv))
      (cl-letf (((symbol-function 'executable-find) (lambda (&rest _) t))
                ((symbol-function 'process-status) (lambda (_) 'exit))
                ((symbol-function 'process-exit-status) (lambda (_) 0))
                ((symbol-function 'make-process) (lambda (&rest p) (push p runs) 'mpv)))
        (cmacs-rt-tests--pass s 4)
        (cmacs-rt-tests--say s 'output 3 "we ship the new version in March")
        (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
          (goto-char (point-min))
          (search-forward "March")
          (cmacs-transcribe-realtime-play-in-mpv)
          (let* ((args (car cmacs-rt-tests--ffmpeg))
                 (command (plist-get (car runs) :command))
                 (copy (car (last command))))
            ;; All of it, or there would be nothing to seek in.
            (should (equal (cadr (member "-ss" args)) "0.000"))
            (should-not (member "-t" args))
            (should (equal (car command) "mpv"))
            (should (cl-some (lambda (a) (string-match-p "\\`--start=[34]\\." a)) command))
            (should (file-exists-p copy))
            ;; What mpv plays is no new speech; what is said meanwhile is.
            (cmacs-rt-tests--say s 'output 3 "we ship the new version in March")
            (cmacs-rt-tests--say s 'output 1 "in March")
            (cmacs-rt-tests--say s 'output 3 "who writes the release notes")
            (should (equal (cmacs-rt-tests--texts s)
                           '("we ship the new version in March" "in March"
                             "who writes the release notes")))
            (funcall (plist-get (car runs) :sentinel) 'mpv "finished")
            (should-not (file-exists-p copy)))
          (cmacs-rt-tests--pass s 10)
          (cmacs-rt-tests--say s 'output 3 "we ship the new version in March")
          (should (= (length (cmacs-rt-tests--texts s)) 4))
          (cmacs-rt-tests--finish s)
          (goto-char (point-min))
          (search-forward "March")
          (cmacs-transcribe-realtime-play-in-mpv)
          (let ((ogg (cmacs-transcribe-realtime--path s "audio.ogg")))
            (should (equal (car (last (plist-get (car runs) :command))) ogg))
            (funcall (plist-get (car runs) :sentinel) 'mpv "finished")
            (should (file-exists-p ogg))))))))

;;;; Files

(cmacs-rt-tests--deftest cmacs-rt-test-files
  "A finished session is a transcript and an .ogg, private, and no spool."
  (cmacs-rt-tests--with t t
    (let* ((infos nil)
           (cmacs-transcribe-after-transcription-functions
            (list (lambda (i) (push i infos))))
           (s (cmacs-rt-tests--start "Weekly Sync / Q3")))
      (cmacs-rt-tests--say s 'input 2 "* not a heading")
      (cmacs-rt-tests--pass s 6)
      (should (string-match-p "not a heading" (cmacs-rt-tests--file s "transcript.org")))
      (should (cmacs-rt-tests--file s "input-1.s16"))
      (let ((dir (cmacs-transcribe-realtime--session-dir s)))
        (should (string-match-p "_weekly_sync_q3\\'" dir))
        (should (= (file-modes dir) #o700))
        (dolist (f (directory-files dir t "[^.]"))
          (should (= (file-modes f) #o600)))
        (cmacs-rt-tests--finish s)
        (should (eq (cmacs-transcribe-realtime--session-state s) 'done))
        (should (equal (directory-files dir nil "[^.]") '("audio.ogg" "transcript.org"))))
      (let ((org (cmacs-rt-tests--file s "transcript.org")))
        (should (string-match-p "\\`#\\+title: Weekly Sync / Q3\n" org))
        (should (string-match-p "\\[\\[file:audio\\.ogg\\]\\]" org))
        (should-not (string-match-p "^\\* not" org)))
      (should-not cmacs-transcribe-realtime--session)
      (should-not (cmacs-voice-owners))
      (let ((i (car infos)))
        (should (= (length infos) 1))
        (should (equal (plist-get i :source) "cmacs-transcribe-realtime"))
        (should (equal (file-name-nondirectory (plist-get i :input-file)) "audio.ogg"))
        (should (file-exists-p (plist-get i :text-file)))
        (should (= (length (plist-get i :segments)) 1))
        (should (equal (plist-get i :model) "fake-model"))))))

(cmacs-rt-tests--deftest cmacs-rt-test-no-audio-kept
  "With the .ogg off no audio is left behind."
  (cmacs-rt-tests--with t t
    (let* ((cmacs-transcribe-realtime-save-audio nil)
           (s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--say s 'input 2 "text")
      (cmacs-rt-tests--finish s)
      (should-not cmacs-rt-tests--ffmpeg)
      (should (equal (directory-files (cmacs-transcribe-realtime--session-dir s) nil "[^.]")
                     '("transcript.org"))))))

(cmacs-rt-tests--deftest cmacs-rt-test-failed-encode-keeps-audio
  "The raw audio is deleted only when the .ogg was made."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--say s 'input 2 "text")
      (setq cmacs-rt-tests--ffmpeg-fails "Unknown encoder 'libopus'")
      (cmacs-rt-tests--finish s)
      (should (eq (cmacs-transcribe-realtime--session-state s) 'done))
      (should (cmacs-rt-tests--file s "input-1.s16"))
      (should (string-match-p "Unknown encoder" (cmacs-rt-tests--file s "transcript.org")))
      ;; So that it can be finished later.
      (should (equal (cmacs-transcribe-realtime--unfinished)
                     (list (cmacs-transcribe-realtime--session-dir s)))))))

(cmacs-rt-tests--deftest cmacs-rt-test-edited-transcript
  "A transcript edited meanwhile is left alone."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--say s 'input 2 "one")
      (cmacs-rt-tests--pass s 6)
      (write-region "my own words" nil (cmacs-transcribe-realtime--path s "transcript.org")
                    nil 'silent)
      (cmacs-rt-tests--say s 'input 2 "two")
      (cmacs-rt-tests--finish s)
      (should (equal (cmacs-rt-tests--file s "transcript.org") "my own words"))
      (should (string-match-p "one\\(.\\|\n\\)*two" (cmacs-rt-tests--file s "transcript-2.org"))))))

(cmacs-rt-tests--deftest cmacs-rt-test-unwritable-spool
  "Audio that cannot be written stays in memory for a while, then says so."
  (cmacs-rt-tests--with t t
    (let* ((s (cmacs-rt-tests--start))
           (in (cmacs-rt-tests--source s 'input)))
      (setf (cmacs-transcribe-realtime--src-spool in) "/nonexistent/dir/x.s16")
      (cmacs-rt-tests--say s 'input 2 "text")
      (should (cmacs-transcribe-realtime--src-unspooled in))
      (dotimes (_ 4) (cmacs-rt-tests--pass s 20))
      (should-not (cmacs-transcribe-realtime--src-unspooled in))
      (should (string-match-p "no longer saved" (cmacs-rt-tests--buffer s)))
      (should (equal (cmacs-rt-tests--texts s) '("text"))))))

(cmacs-rt-tests--deftest cmacs-rt-test-recover
  "A crash loses nothing: what had no text yet is recognised afterwards."
  (cmacs-rt-tests--with t t
    (let* ((s (cmacs-rt-tests--start "Standup"))
           (dir (cmacs-transcribe-realtime--session-dir s)))
      (cmacs-rt-tests--say s 'output 2 "said and recognised")
      (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
        (cmacs-transcribe-realtime-bookmark))
      (setq cmacs-rt-tests--answers '(wait))
      (cmacs-rt-tests--pass s 2 'output (cmacs-rt-tests--audio 2 t))
      (cmacs-rt-tests--pass s 5)
      (cmacs-transcribe-realtime--save-now)
      ;; The crash.
      (setq cmacs-transcribe-realtime--session nil
            cmacs-rt-tests--heard nil
            cmacs-rt-tests--answers '("said but not recognised"))
      (should (equal (cmacs-transcribe-realtime--unfinished) (list dir)))
      (save-window-excursion (cmacs-transcribe-realtime-recover dir))
      (let ((r cmacs-transcribe-realtime--session))
        (should (= (length cmacs-rt-tests--heard) 1))
        (should (equal (cmacs-rt-tests--texts r)
                       '("said and recognised" "said but not recognised")))
        (let ((e (car (cl-remove-if-not
                       (lambda (e) (equal (cmacs-transcribe-realtime--entry-text e)
                                          "said but not recognised"))
                       (cmacs-transcribe-realtime--session-entries r)))))
          (should (<= 2500 (cmacs-transcribe-realtime--entry-start e) 3300)))
        (dotimes (_ 5)
          (cl-incf cmacs-rt-tests--now 1)
          (cmacs-transcribe-realtime--on-tick r))
        (should (eq (cmacs-transcribe-realtime--session-state r) 'done))
        (should (string-match-p "Bookmark\\(.\\|\n\\)*said but not recognised"
                                (cmacs-rt-tests--file r "transcript.org")))
        (should-not (cmacs-transcribe-realtime--unfinished))))))

;;;; Speakers

(cmacs-rt-tests--deftest cmacs-rt-test-speakers
  "Afterwards the output side is split by voice; one voice stays \"Them\"."
  (cmacs-rt-tests--with t t
    (dolist (voices '(2 1))
      (let ((cmacs-transcribe-realtime-diarize t)
            (s (cmacs-rt-tests--start)))
        (cl-letf (((symbol-function 'cmacs-speech-diarize)
                   (lambda (pcm callback &rest _)
                     (should (> (length pcm) 100000))
                     (funcall callback
                              `((:segments ((:start . 0) (:end . 3000) (:speaker . 7))
                                           ((:start . 3000) (:end . 9000)
                                            (:speaker . ,(if (= voices 2) 0 7)))))))))
          (cmacs-rt-tests--say s 'output 2 "first person talking")
          (cmacs-rt-tests--say s 'output 2 "second person talking")
          (cmacs-rt-tests--say s 'input 2 "my answer")
          (cmacs-rt-tests--finish s))
        (should (eq (cmacs-transcribe-realtime--session-state s) 'done))
        (let ((text (cmacs-rt-tests--file s "transcript.org")))
          (dolist (where (list text (cmacs-rt-tests--buffer s)))
            (should (string-match-p "Me:\\*? my answer" where))
            (if (= voices 2)
                (should (string-match-p
                         "Speaker 1:\\*? first\\(.\\|\n\\)*Speaker 2:\\*? second" where))
              (should-not (string-match-p "Speaker" where)))))))))

(cmacs-rt-tests--deftest cmacs-rt-test-skip-speakers
  "Stopping again while voices are told apart goes on without them."
  (cmacs-rt-tests--with t t
    (let ((cmacs-transcribe-realtime-diarize t) (answer nil)
          (s (cmacs-rt-tests--start)))
      (cl-letf (((symbol-function 'cmacs-speech-diarize)
                 (lambda (_ callback &rest _) (setq answer callback))))
        (cmacs-rt-tests--say s 'output 2 "somebody")
        (cmacs-rt-tests--finish s)
        (should (eq (cmacs-transcribe-realtime--session-stage s) 'speakers))
        (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
          (cmacs-transcribe-realtime-stop))
        (cmacs-transcribe-realtime--on-tick s)
        (should (eq (cmacs-transcribe-realtime--session-state s) 'done))
        ;; The late answer changes nothing.
        (funcall answer '((:segments)))
        (should (= (length cmacs-rt-tests--ffmpeg) 1))))))

;;;; Sessions

(cmacs-rt-tests--deftest cmacs-rt-test-one-session
  "Starting again shows the session there is."
  (cmacs-rt-tests--with t t
    (save-window-excursion
      (cmacs-transcribe-realtime)
      (let ((s cmacs-transcribe-realtime--session))
        (switch-to-buffer "*scratch*")
        (cmacs-transcribe-realtime)
        (should (eq cmacs-transcribe-realtime--session s))
        (should (eq (current-buffer) (cmacs-transcribe-realtime--session-buffer s)))
        (should (= (length cmacs-rt-tests--opened) 2))
        (should-error (cmacs-transcribe-realtime-specific '(default) nil)
                      :type 'user-error)))))

(cmacs-rt-tests--deftest cmacs-rt-test-killing-the-buffer
  "Killing the buffer asks, and yes finishes the session without it."
  (cmacs-rt-tests--with t t
    (let* ((s (cmacs-rt-tests--start))
           (buffer (cmacs-transcribe-realtime--session-buffer s)))
      (cmacs-rt-tests--say s 'input 2 "kept")
      (cl-letf (((symbol-function 'yes-or-no-p) #'ignore))
        (should-not (kill-buffer buffer))
        (should (eq (cmacs-transcribe-realtime--session-state s) 'recording)))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
        (should (kill-buffer buffer)))
      (dotimes (_ 5)
        (cl-incf cmacs-rt-tests--now 1)
        (cmacs-transcribe-realtime--on-tick s))
      (should (eq (cmacs-transcribe-realtime--session-state s) 'done))
      (should (string-match-p "kept" (cmacs-rt-tests--file s "transcript.org"))))))

(cmacs-rt-tests--deftest cmacs-rt-test-stop-all-finishes
  "`cmacs-audio-stop-all' ends the session as stopping it does."
  (cmacs-rt-tests--with t t
    (let ((s (cmacs-rt-tests--start)))
      (cmacs-rt-tests--say s 'input 2 "text")
      (cmacs-voice-stop-all)
      (should (eq (cmacs-transcribe-realtime--session-state s) 'finishing))
      (should-not (cmacs-voice-owners)))))

(cmacs-rt-tests--deftest cmacs-rt-test-voice-loop-is-quiet
  "The always-on loop is suspended while recording, not while paused."
  (cmacs-rt-tests--with t t
    (let ((events nil))
      (cl-letf (((symbol-function 'cmacs-voice--open-capture) #'ignore))
        (cmacs-voice-acquire 'loop :consumer #'ignore
                             :suspend (lambda () (push 'suspend events))
                             :resume (lambda () (push 'resume events)))
        (let ((s (cmacs-rt-tests--start)))
          (should (equal events '(suspend)))
          (cmacs-transcribe-realtime--pause s)
          (should (equal events '(resume suspend)))
          (cmacs-transcribe-realtime--continue s)
          (should (equal events '(suspend resume suspend))))))))

;;;; Summaries

(defmacro cmacs-rt-tests--with-ai (&rest body)
  "Run BODY with `asked' collecting what the model is asked."
  (declare (debug t))
  `(let ((asked nil)
         (cmacs-ai-default-provider 'default-provider)
         (cmacs-ai-default-model "default-model")
         (cmacs-ai-textops-provider 'textops) (cmacs-ai-textops-model "textops")
         (cmacs-transcribe-summary-provider nil) (cmacs-transcribe-summary-model nil))
     (ignore asked)
     (cl-letf (((symbol-function 'cmacs-transcribe--ai-available-p) (lambda () t))
               ((symbol-function 'cmacs-ai-textops-stream)
                (lambda (title _sub system prompt &optional retry _images done)
                  (push (list :title title :system system :prompt prompt
                              :provider cmacs-ai-textops-provider
                              :model cmacs-ai-textops-model :retry retry :done done)
                        asked))))
       ,@body)))

(cmacs-rt-tests--deftest cmacs-rt-test-summary
  "The default model of cmacs-ai gets the text and the marks; every answer is kept."
  (skip-unless (require 'cmacs-ai-textops nil t))
  (cmacs-rt-tests--with t t
    (cmacs-rt-tests--with-ai
     (let ((s (cmacs-rt-tests--start "Plan")))
       (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
         (should-error (cmacs-transcribe-realtime-summarize) :type 'user-error)
         (cmacs-rt-tests--say s 'output 2 "we decided on Postgres")
         (cmacs-transcribe-realtime-note "check the licence")
         (cmacs-transcribe-realtime-summarize)
         (let ((a (car asked)))
           (should (eq (plist-get a :provider) 'default-provider))
           (should (equal (plist-get a :model) "default-model"))
           (should (string-match-p "Action items" (plist-get a :system)))
           (should (string-match-p "still going on" (plist-get a :prompt)))
           (should (string-match-p "Them: we decided on Postgres" (plist-get a :prompt)))
           (should (string-match-p "note: check the licence" (plist-get a :prompt)))
           (funcall (plist-get a :done) "*TL;DR* Postgres." nil)
           (funcall (plist-get a :done) "Second answer." nil)
           (funcall (plist-get a :done) "Half an ans" "stream error"))
         (should (string-match-p "Postgres" (cmacs-rt-tests--file s "summary.org")))
         (should (string-match-p "Second answer" (cmacs-rt-tests--file s "summary-2.org")))
         (should-not (cmacs-rt-tests--file s "summary-3.org"))
         ;; The configured summary model beats the default one.
         (let ((cmacs-transcribe-summary-provider 'ollama)
               (cmacs-transcribe-summary-model "local"))
           (cmacs-transcribe-realtime-summarize)
           (should (eq (plist-get (car asked) :provider) 'ollama))
           (should (equal (plist-get (car asked) :model) "local"))
           ;; And the one asked for beats both.
           (cl-letf (((symbol-function 'cmacs-ai--read-provider) (lambda (&rest _) 'claude))
                     ((symbol-function 'cmacs-ai--read-model) (lambda (&rest _) "big")))
             (cmacs-transcribe-realtime-summarize '(4))
             (should (eq (plist-get (car asked) :provider) 'claude))
             (should (equal (plist-get (car asked) :model) "big")))))))))

(cmacs-rt-tests--deftest cmacs-rt-test-catch-up
  "Only the last minutes are sent."
  (skip-unless (require 'cmacs-ai-textops nil t))
  (cmacs-rt-tests--with t t
    (cmacs-rt-tests--with-ai
     (let ((s (cmacs-rt-tests--start)))
       (cmacs-rt-tests--say s 'output 2 "an old matter")
       (dotimes (_ 30) (cmacs-rt-tests--pass s 20))
       (with-current-buffer (cmacs-transcribe-realtime--session-buffer s)
         (should-error (cmacs-transcribe-realtime-catch-up) :type 'user-error)
         (cmacs-rt-tests--say s 'output 2 "a recent matter")
         (cmacs-transcribe-realtime-catch-up)
         (should (string-match-p "a recent matter" (plist-get (car asked) :prompt)))
         (should-not (string-match-p "an old matter" (plist-get (car asked) :prompt)))
         (cmacs-transcribe-realtime-catch-up 60)
         (should (string-match-p "an old matter" (plist-get (car asked) :prompt))))))))

(cmacs-rt-tests--deftest cmacs-rt-test-auto-summary
  "A summary is asked for by itself only when that is turned on."
  (skip-unless (require 'cmacs-ai-textops nil t))
  (cmacs-rt-tests--with t t
    (cmacs-rt-tests--with-ai
     (dolist (on '(nil t))
       (let ((cmacs-transcribe-realtime-auto-summarize on)
             (s (cmacs-rt-tests--start)))
         (cmacs-rt-tests--say s 'input 2 "text")
         (cmacs-rt-tests--finish s)
         (should (= (length asked) (if on 1 0))))))))

(cmacs-rt-tests--deftest cmacs-rt-test-hidden-from-models
  "The buffer is not offered to a chat as something on the screen."
  (skip-unless (require 'cmacs-ai-view nil t))
  (should (memq 'cmacs-transcribe-realtime-mode
                (default-value 'cmacs-ai-view-exclude-modes))))

;;;; ffmpeg, for real

(cmacs-rt-tests--deftest cmacs-rt-test-ffmpeg-commands
  "The commands make an .ogg of the right length, and cut a piece of it."
  (skip-unless (and (executable-find "ffmpeg") (executable-find "ffprobe")))
  (let* ((dir (make-temp-file "cmacs-rt" t))
         (default-directory dir)
         (in (list (expand-file-name "a.s16" dir) (expand-file-name "b.s16" dir)))
         (ogg (expand-file-name "x.ogg" dir)) (wav (expand-file-name "x.wav" dir))
         (run (lambda (args)
                (with-temp-buffer
                  (unless (eq 0 (apply #'call-process "ffmpeg" nil t nil args))
                    (ert-fail (buffer-string))))))
         (seconds (lambda (f)
                    (string-to-number
                     (car (process-lines "ffprobe" "-v" "error" "-show_entries"
                                         "format=duration" "-of" "csv=p=0" f))))))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'no-conversion))
            (write-region (make-string 160000 0) nil (car in) nil 'silent)
            (write-region (make-string 96000 1) nil (cadr in) nil 'silent))
          (funcall run (cmacs-transcribe-realtime--ffmpeg-args in ogg))
          (should (< 4.9 (funcall seconds ogg) 5.2))
          (funcall run (cmacs-transcribe-realtime--ffmpeg-args (list ogg) wav 1.0 2))
          (should (< 1.9 (funcall seconds wav) 2.1))
          (funcall run (cmacs-transcribe-realtime--ffmpeg-args in wav 1.0 2))
          (should (< 1.9 (funcall seconds wav) 2.1)))
      (delete-directory dir t))))

(provide 'cmacs-transcribe-realtime-tests)
;;; cmacs-transcribe-realtime-tests.el ends here
