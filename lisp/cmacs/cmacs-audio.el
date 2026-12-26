;;; cmacs-audio.el --- GStreamer audio capture/playback for cmacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Lisp layer for the cmacs-audio C subsystem.  Wraps the underlying
;; DEFUNs (cmacs-audio--capture-open-1, cmacs-audio--playback-open-*,
;; etc.) with user-facing defcustoms, a mode-line indicator, the
;; standalone `cmacs-audio-mode' player, and the M-x entry points
;; bound under the shared `cmacs-voice-map' (C-c v).
;;
;; Audio capture defaults to 16 kHz mono S16LE — whisper.cpp-ready, so
;; PCM drained via `cmacs-audio-read-pcm' goes straight into
;; `cmacs-whisper-transcribe-pcm' without resampling.
;;
;; Companion files:
;;   cmacs-audio-org.el           #+BEGIN_AUDIO block parsing + record flow
;;   cmacs-audio-transcribe.el    auto whisper transcript subblocks
;;   cmacs-whisper.el             offline STT (separate subsystem)
;;   cmacs-piper.el               offline TTS  (separate subsystem)

;;; Code:

(require 'cl-lib)
(require 'cmacs-evil)                   ;Evil/Doom keymap precedence
(require 'url-util)

(defgroup cmacs-audio nil
  "GStreamer-backed audio capture and playback."
  :group 'cmacs
  :prefix "cmacs-audio-")

;;;; ────────────────────── User-tunable knobs ──────────────────────

(defcustom cmacs-audio-capture-source 'auto
  "Default capture source kind.
`auto'      Prefer pipewiresrc, fall back to pulsesrc.
`pipewire'  Force pipewiresrc.
`pulse'     Force pulsesrc.
`coreaudio' macOS only.
`test'      Synthetic audiotestsrc (for tests)."
  :type '(choice (const auto) (const pipewire) (const pulse)
                 (const coreaudio) (const test))
  :group 'cmacs-audio)

(defcustom cmacs-audio-default-rate 16000
  "Default capture sample rate in Hz.
16000 matches whisper.cpp's expected input; bump to 44100/48000
for music capture if you do not need transcription."
  :type 'integer
  :group 'cmacs-audio)

(defcustom cmacs-audio-default-channels 1
  "Default number of capture channels (1 = mono, 2 = stereo)."
  :type 'integer
  :group 'cmacs-audio)

(defcustom cmacs-audio-default-device nil
  "Optional PipeWire / Pulse device hint.  Nil = system default."
  :type '(choice (const nil) string)
  :group 'cmacs-audio)

(defcustom cmacs-audio-output-dir
  (expand-file-name "Documents/notes/03_resources/cmacs-audio/" "~")
  "Directory where recorded WAV files and #+BEGIN_AUDIO sidecars live."
  :type 'directory
  :group 'cmacs-audio)

(defcustom cmacs-audio-mode-line-indicator t
  "Show a 🎤 / 🔊 indicator in the mode-line when streams are live."
  :type 'boolean
  :group 'cmacs-audio)

;;;; ────────────────────── State / mode line ──────────────────────

(defvar cmacs-audio--mode-line-state ""
  "Current contribution from cmacs-audio to `mode-line-misc-info'.")

;;;###autoload
(defun cmacs-audio--mode-line-update ()
  "Recompute the mode-line indicator from the live streams.
The C side calls this whenever any stream starts, stops, pauses, ends,
fails or closes, so every capture shows up here however it was opened.
It is autoloaded for the same reason: the voice engine records without
loading this file."
  (let ((capturing 0) (playing 0))
    (dolist (h (and (fboundp 'cmacs-audio-list) (cmacs-audio-list)))
      (cond ((ignore-errors (cmacs-audio-capturing-p h))
             (cl-incf capturing))
            ((eq (ignore-errors (cmacs-audio-state h)) 'playing)
             (cl-incf playing))))
    (setq cmacs-audio--mode-line-state
          (concat
           (when (> capturing 0)
             (propertize (format " 🎤%s" (if (> capturing 1) capturing ""))
                         'help-echo "cmacs-audio: the microphone is recording"))
           (when (> playing 0)
             (propertize (format " 🔊%s" (if (> playing 1) playing ""))
                         'help-echo "cmacs-audio: audio is playing"))))
    (force-mode-line-update t)))

(when cmacs-audio-mode-line-indicator
  (add-to-list 'mode-line-misc-info '(:eval cmacs-audio--mode-line-state) t))

;;;; ────────────────────── High-level wrappers ─────────────────────

;; Recording to a file is the one capture that does not go through the
;; voice engine (cmacs-voice.el): it records at whatever rate and
;; channel count you ask for, and keeps the whole history for the WAV.
;; It still tells the engine it holds the microphone (an `:external'
;; owner), so the always-on voice loop pauses rather than transcribing
;; -- and answering -- a voice memo.  Every other Lisp capture is the
;; engine's; test/cmacs/cmacs-voice-tests.el fails if one is not.

(declare-function cmacs-voice-acquire "cmacs-voice" (id &rest keys))
(declare-function cmacs-voice-release "cmacs-voice" (id))
(declare-function cmacs-voice-stop-all "cmacs-voice" ())

(defun cmacs-audio-open-recorder (&optional rate channels)
  "Open and start a capture stream for recording to a file.
RATE and CHANNELS default to `cmacs-audio-default-rate' and
`cmacs-audio-default-channels'.  Holds the voice engine's microphone
for as long as the stream is open; close it with
`cmacs-audio-close-recorder'.  Returns the handle."
  (let ((h (cmacs-audio--capture-open-1
            :source   cmacs-audio-capture-source
            :rate     (or rate cmacs-audio-default-rate)
            :channels (or channels cmacs-audio-default-channels)
            :device   cmacs-audio-default-device
            :level-meter nil)))
    (condition-case err
        (cmacs-audio-start h)
      (error (ignore-errors (cmacs-audio-close h))
             (signal (car err) (cdr err))))
    (when (or (fboundp 'cmacs-voice-acquire) (require 'cmacs-voice nil t))
      (ignore-errors
        (cmacs-voice-acquire (intern (format "recorder-%s" h)) :external t)))
    h))

(defun cmacs-audio-close-recorder (handle)
  "Close recorder HANDLE and give the voice engine its microphone back."
  (ignore-errors (cmacs-audio-close handle))
  (when (fboundp 'cmacs-voice-release)
    (cmacs-voice-release (intern (format "recorder-%s" handle)))))

(defun cmacs-audio--finish-recorder (handle path)
  "Stop recorder HANDLE, write it to PATH and close it.
The microphone is released first, so a failing write never leaves it
open.  The recording itself is only dropped once it is on disk: when the
write signals, HANDLE stays open (but stopped) and can be written again."
  (cmacs-audio-stop handle)
  (when (fboundp 'cmacs-voice-release)
    (cmacs-voice-release (intern (format "recorder-%s" handle))))
  (cmacs-audio-write-file handle path)
  (cmacs-audio-close-recorder handle))

(defvar cmacs-audio--pending-recording nil
  "Internal: (HANDLE . PATH) for the most recent open-ended recording.")

(defun cmacs-audio-record-to-file (path &optional seconds)
  "Capture PATH (WAV) for SECONDS.
Without SECONDS, until \\[cmacs-audio-finish-recording].  There is one such
recording at a time: that command would not know of a second one."
  (interactive "FOutput WAV: \nP")
  (setq path (expand-file-name path))
  (when (and (not (numberp seconds))
             cmacs-audio--pending-recording
             (memql (car cmacs-audio--pending-recording) (cmacs-audio-list)))
    (user-error "cmacs-audio: already recording to %s (M-x \
cmacs-audio-finish-recording ends it)"
                (cdr cmacs-audio--pending-recording)))
  (unless (file-directory-p (file-name-directory path))
    (make-directory (file-name-directory path) t))
  (let ((h (cmacs-audio-open-recorder)))
    (cond
     ((numberp seconds)
      (run-at-time seconds nil
                   (lambda ()
                     (condition-case err
                         ;; Gone when `cmacs-audio-stop-all' came first.
                         (when (memql h (cmacs-audio-list))
                           (cmacs-audio--finish-recorder h path)
                           (message "cmacs-audio: wrote %s" path))
                       (error
                        (setq cmacs-audio--pending-recording (cons h path))
                        (message "cmacs-audio: %s (M-x \
cmacs-audio-finish-recording tries again)"
                                 (error-message-string err)))))))
     (t
      (message "cmacs-audio: recording -> %s (M-x cmacs-audio-finish-recording to stop)" path)
      (setq cmacs-audio--pending-recording (cons h path))))
    h))

(defun cmacs-audio-finish-recording ()
  "Finish the recording started by `cmacs-audio-record-to-file' (no SECONDS)."
  (interactive)
  (pcase cmacs-audio--pending-recording
    (`(,h . ,path)
     (cmacs-audio--finish-recorder h path)
     (setq cmacs-audio--pending-recording nil)
     (message "cmacs-audio: wrote %s" path))
    (_ (user-error "cmacs-audio: no open recording"))))

(defun cmacs-audio--close-when-done (handle state)
  "Close playback HANDLE once STATE says it has nothing more to play."
  (when (memq state '(eos error))
    (ignore-errors (cmacs-audio-close handle))))

(defun cmacs-audio--uri (path)
  "PATH as a URI: itself when it is one, else that of the local file."
  (if (string-match-p "\\`[a-z]+://" path)
      path
    (concat "file://" (mapconcat #'url-hexify-string
                                 (split-string (expand-file-name path) "/")
                                 "/"))))

(defun cmacs-audio-play-file (path)
  "Play audio file PATH (file://) on the default sink.  Returns handle.
The stream closes itself, and its handle becomes invalid, when the file
ends or cannot be played."
  (interactive "fAudio file: ")
  (let ((h (cmacs-audio--playback-open-file-1 (cmacs-audio--uri path))))
    (cmacs-audio-add-state-handler h #'cmacs-audio--close-when-done)
    (cmacs-audio-start h)
    h))

(defun cmacs-audio-stop-all ()
  "Close every live cmacs-audio stream.
Whoever was using the microphone is told, so nothing goes on believing
that it listens: dictation ends and the always-on voice loop is turned
off (`cmacs-voice-loop-mode' starts it again)."
  (interactive)
  (when (fboundp 'cmacs-voice-stop-all)
    (cmacs-voice-stop-all))
  (dolist (h (cmacs-audio-list))
    (ignore-errors (cmacs-audio-close h)))
  (setq cmacs-audio--pending-recording nil))

;;;; ────────────────────── Standalone player mode ──────────────────

(defvar-local cmacs-audio-mode--handle nil)

(defvar-local cmacs-audio-mode--path nil
  "The file this player buffer plays.")

(defun cmacs-audio-mode-toggle ()
  "Pause or resume this buffer's file; once it has ended, play it again."
  (interactive)
  (cond ((and cmacs-audio-mode--handle
              (memql cmacs-audio-mode--handle (cmacs-audio-list)))
         (if (eq (cmacs-audio-state cmacs-audio-mode--handle) 'playing)
             (cmacs-audio-pause cmacs-audio-mode--handle)
           (cmacs-audio-start cmacs-audio-mode--handle)))
        (cmacs-audio-mode--path
         (setq cmacs-audio-mode--handle
               (cmacs-audio-play-file cmacs-audio-mode--path)))))

(defun cmacs-audio-mode--close ()
  "Close this player buffer's stream, from `kill-buffer-hook'."
  (when cmacs-audio-mode--handle
    (ignore-errors (cmacs-audio-close cmacs-audio-mode--handle))
    (setq cmacs-audio-mode--handle nil)))

(define-derived-mode cmacs-audio-mode special-mode "CmacsAudio"
  "Major mode for a single inline audio player."
  (setq cursor-type nil
        buffer-read-only t)
  (add-hook 'kill-buffer-hook #'cmacs-audio-mode--close nil t))

(define-key cmacs-audio-mode-map (kbd "SPC") #'cmacs-audio-mode-toggle)
(define-key cmacs-audio-mode-map (kbd "p") #'cmacs-audio-mode-toggle)
(define-key cmacs-audio-mode-map (kbd "q") #'kill-current-buffer)

;; Under Evil (Doom) `q' records a macro instead of closing the player, so
;; install the map as an Evil intercept map (see cmacs-evil.el).  SPC stays
;; the Doom leader there -- its override map outranks every Evil keymap --
;; `p' plays and pauses.
(cmacs-evil-setup-mode-map cmacs-audio-mode-map 'cmacs-audio-mode)

(defun cmacs-audio-open-buffer (path)
  "Open PATH in a new cmacs-audio-mode buffer."
  (interactive "fAudio file: ")
  (let ((buf (generate-new-buffer
              (format "*cmacs-audio: %s*" (file-name-nondirectory path)))))
    (with-current-buffer buf
      (cmacs-audio-mode)
      (let ((inhibit-read-only t))
        (insert (format "Audio: %s\nSPC play/pause   q quit\n" path)))
      (setq cmacs-audio-mode--path path
            cmacs-audio-mode--handle (cmacs-audio-play-file path)))
    (pop-to-buffer buf)
    buf))

;;;; ────────────────────── Shared voice keymap ─────────────────────
;;
;; All voice keys live under the `cmacs-voice-map' prefix bound to
;; `C-c v' globally.  The defvar + the prefix install + every binding
;; carry `;;;###autoload' cookies so the keymap exists in `loaddefs.el'
;; and is wired into `global-map' at Emacs startup -- BEFORE any
;; cmacs-audio / -whisper / -piper command has run.  That makes
;; `C-c v d', `C-c v s', etc. work the very first time you press
;; them, without first having to `M-x cmacs-whisper-dictate' (or
;; similar) to trigger the file load.
;;
;; The autoload-cookie forms in cmacs-whisper-dictate.el and
;; cmacs-piper.el reference `cmacs-voice-map' the same way; loaddefs
;; processes files alphabetically so this defvar lands first.

;;;###autoload
(defvar cmacs-voice-map (make-sparse-keymap)
  "Shared keymap for cmacs voice features (audio + whisper + piper).
Bound to `C-c v' globally.")

;;;###autoload (define-key global-map (kbd "C-c v") cmacs-voice-map)

;;;###autoload (define-key cmacs-voice-map (kbd "r") #'cmacs-audio-record-to-file)
;;;###autoload (define-key cmacs-voice-map (kbd "R") #'cmacs-audio-finish-recording)
;;;###autoload (define-key cmacs-voice-map (kbd "p") #'cmacs-audio-play-file)
;;;###autoload (define-key cmacs-voice-map (kbd "x") #'cmacs-audio-stop-all)

;;;; ────────────────────── Lifecycle hooks ─────────────────────────

(add-hook 'kill-emacs-hook
          (lambda ()
            (when (fboundp 'cmacs-audio-list)
              (dolist (h (cmacs-audio-list))
                (ignore-errors (cmacs-audio-close h))))))

(provide 'cmacs-audio)

;;; cmacs-audio.el ends here
