;;; cmacs-whisper-dictate.el --- Live STT into the current buffer  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; M-x cmacs-whisper-dictate toggles dictation: capture from the
;; microphone, transcribe in ~3 s windows, and insert each finalised
;; window at point.  Voice commands ("new line", "period", "delete
;; word") can be intercepted before insertion.
;;
;; Bound to `C-c v d' via `cmacs-voice-map'.
;;
;; While you talk, the window in progress is re-transcribed every
;; `cmacs-whisper-dictate-partial-interval' seconds and shown at the
;; insertion point, dimmed, as an overlay -- insert-as-you-talk -- until
;; the window is final and its text is inserted for real.
;;
;; The microphone belongs to the shared voice engine (cmacs-voice.el):
;; dictation is an exclusive client of it, so the always-on loop pauses
;; while you dictate, and a push-to-talk command elsewhere (VR, the
;; brigade, C-c v v) ends the dictation rather than fighting it for the
;; device.  Windows are transcribed one at a time, so text is inserted
;; in the order it was said; a window with no sound in it is not sent
;; to whisper at all.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-audio)
(require 'cmacs-whisper)
(require 'cmacs-voice)

(defvar cmacs-voice-energy-floor-db)

(defgroup cmacs-whisper-dictate nil
  "Live dictation into the current buffer via whisper.cpp."
  :group 'cmacs-whisper
  :prefix "cmacs-whisper-dictate-")

(defcustom cmacs-whisper-dictate-window-seconds 3.0
  "Length (s) of each PCM window handed to whisper for transcription."
  :type 'number
  :group 'cmacs-whisper-dictate)

(defcustom cmacs-whisper-dictate-partial-interval 1.0
  "Seconds between partial transcripts of the window in progress.
The partial is shown at the insertion point until the window is final.
nil turns partials off."
  :type '(choice (const :tag "No partials" nil) number)
  :group 'cmacs-whisper-dictate)

(defcustom cmacs-whisper-dictate-auto-punctuate t
  "When non-nil, capitalise the first letter of inserted segments and
ensure trailing punctuation."
  :type 'boolean
  :group 'cmacs-whisper-dictate)

(defcustom cmacs-whisper-dictate-command-words
  '(("new line"   . newline)
    ("new paragraph" . (lambda () (newline) (newline)))
    ("period"     . (lambda () (insert ?.)))
    ("question mark" . (lambda () (insert ??)))
    ("delete word" . backward-kill-word)
    ("undo"       . undo))
  "Alist of (PHRASE . COMMAND) intercepted before text is inserted.
COMMAND may be a function symbol or a lambda."
  :type '(alist :key-type string :value-type sexp)
  :group 'cmacs-whisper-dictate)

(defface cmacs-whisper-dictate-partial
  '((t :inherit shadow :slant italic))
  "Face for the not-yet-final words shown at the insertion point.")

(defvar-local cmacs-whisper-dictate--handle nil
  "Non-nil in the buffer being dictated into.
Kept for compatibility: it was the capture handle; the engine owns the
microphone now and this is just the engine client id.")
(defvar-local cmacs-whisper-dictate--timer  nil
  "Unused since the engine drains the microphone; kept for compatibility.")
(defvar-local cmacs-whisper-dictate--state  'idle)   ; idle | recording | thinking

(defvar cmacs-whisper-dictate--target nil
  "Marker where the dictation in progress is inserted.
Recognition answers later, from whatever buffer is current then and
perhaps after dictation has moved on, so every window of speech and every
stream keeps the marker it was spoken for and hands it to the functions
below as TARGET.")
(defvar cmacs-whisper-dictate--buffer nil
  "The buffer dictation is going into, or nil.  One at a time: one mic.")
(defvar cmacs-whisper-dictate--chunks nil "PCM of the window in progress, newest first.")
(defvar cmacs-whisper-dictate--bytes 0 "Bytes in the window in progress.")
(defvar cmacs-whisper-dictate--queue nil "Final windows waiting for whisper, in order: (PCM . TARGET).")
(defvar cmacs-whisper-dictate--busy nil "Non-nil while whisper has a window.")
(defvar cmacs-whisper-dictate--partial-at 0.0 "When the last partial started.")
(defvar cmacs-whisper-dictate--overlay nil "Overlay showing the partial text.")
(defvar cmacs-whisper-dictate--gen 0 "Bumped per final window; stale partials drop.")
(defvar cmacs-whisper-dictate--stream nil
  "The `cmacs-speech' streaming recognizer while dictating with one.")

(defcustom cmacs-whisper-dictate-streaming t
  "Dictate through a streaming recognizer when \\[cmacs-speech] has one.
Words then appear while you speak and each utterance is final the moment
you pause, instead of whisper transcribing fixed windows.  nil always
uses the windowed whisper path."
  :type 'boolean
  :group 'cmacs-whisper)

(defun cmacs-whisper-dictate--tidy (text)
  "TEXT in sentence case when a recognizer gave it in capitals.
Streaming English models emit upper case without punctuation."
  (if (and (string-match-p "[[:alpha:]]" text)
           (not (string-match-p "[[:lower:]]" text)))
      (let ((s (downcase text)))
        (concat (upcase (substring s 0 1)) (substring s 1)))
    text))

(defun cmacs-whisper-dictate--stream-final (alist target)
  "A streamed utterance ended: punctuate if possible, insert it at TARGET."
  (let ((text (cmacs-voice-clean (alist-get :text alist))))
    (cmacs-whisper-dictate--clear-partial)
    (unless (or (string-empty-p text) (cmacs-whisper-dictate--maybe-command text target))
      (if (and cmacs-whisper-dictate-auto-punctuate
               (cmacs-speech-can-p 'punctuate 'dictate :run))
          (cmacs-speech-punctuate
           (downcase text)
           (lambda (r)
             (cmacs-whisper-dictate--insert
              (or (and (not (assq :error r)) (alist-get :text r))
                  (cmacs-whisper-dictate--tidy text))
              target))
           :feature 'dictate)
        (cmacs-whisper-dictate--insert (cmacs-whisper-dictate--tidy text)
                                       target)))))

(defun cmacs-whisper-dictate--stream-ingest (pcm)
  "Engine consumer while streaming: hand PCM to the recognizer."
  (when cmacs-whisper-dictate--stream
    (cmacs-speech-stream-feed cmacs-whisper-dictate--stream pcm)))

(defun cmacs-whisper-dictate--active-p ()
  "Non-nil while dictation holds the microphone."
  (and (memq 'dictate (cmacs-voice-owners)) t))

(defun cmacs-whisper-dictate--mode-line-glyph ()
  (pcase cmacs-whisper-dictate--state
    ('recording " 🎤")
    ('thinking  " 🎤…")
    (_          "")))

(defun cmacs-whisper-dictate--set-state (state)
  "Set the dictated buffer's STATE and refresh the mode line."
  (when (buffer-live-p cmacs-whisper-dictate--buffer)
    (with-current-buffer cmacs-whisper-dictate--buffer
      (setq-local cmacs-whisper-dictate--state state)))
  (force-mode-line-update t))

(defun cmacs-whisper-dictate--run-command (command)
  "Run COMMAND, a function or a form, at point.
A command that needs an argument, like `backward-kill-word', gets the
one it has when it is called with a key."
  (cond
   ((not (functionp command)) (eval command t))
   ((and (commandp command) (> (car (func-arity command)) 0))
    (let ((current-prefix-arg nil))
      (call-interactively command)))
   (t (funcall command))))

(defun cmacs-whisper-dictate--maybe-command (text target)
  "Run a registered voice command at TARGET if TEXT matches one.
Return non-nil if matched.  When the dictated buffer is gone nothing is
run: the command was not meant for any other."
  (let ((clean (downcase (string-trim text "[ \t\n.,!?]+" "[ \t\n.,!?]+"))))
    (catch 'matched
      (dolist (entry cmacs-whisper-dictate-command-words)
        (when (string= clean (car entry))
          (when (and (markerp target) (marker-buffer target))
            (with-current-buffer (marker-buffer target)
              (save-excursion
                (goto-char target)
                (cmacs-whisper-dictate--run-command (cdr entry))
                (set-marker target (point)))))
          (throw 'matched t)))
      nil)))

(defun cmacs-whisper-dictate--insert (text target)
  "Insert TEXT at TARGET (with auto-punctuation if enabled)."
  (let ((buf (and (markerp target) (marker-buffer target))))
    (when buf
      (with-current-buffer buf
        (save-excursion
          (goto-char target)
          (let* ((trimmed (string-trim text))
                 (final   (if cmacs-whisper-dictate-auto-punctuate
                              (concat (when (and (not (bobp))
                                                 (not (memq (char-before) '(?\s ?\n))))
                                        " ")
                                      (capitalize (substring trimmed 0 1))
                                      (substring trimmed 1))
                            trimmed)))
            (undo-boundary)
            (insert final)
            (set-marker target (point))))))))

(defun cmacs-whisper-dictate--show-partial (text target)
  "Show not-yet-final TEXT at TARGET."
  (let* ((mk target)
         (buf (and (markerp mk) (marker-buffer mk))))
    (when buf
      (with-current-buffer buf
        (unless (overlayp cmacs-whisper-dictate--overlay)
          (setq cmacs-whisper-dictate--overlay (make-overlay mk mk buf nil t)))
        (move-overlay cmacs-whisper-dictate--overlay mk mk buf)
        ;; An after-string, not text: nothing reaches the buffer (or its
        ;; undo list) until the window is final.
        (overlay-put cmacs-whisper-dictate--overlay 'after-string
                     (propertize (concat " " text " …")
                                 'face 'cmacs-whisper-dictate-partial))))))

(defun cmacs-whisper-dictate--clear-partial ()
  "Remove the partial text."
  (when (overlayp cmacs-whisper-dictate--overlay)
    (delete-overlay cmacs-whisper-dictate--overlay))
  (setq cmacs-whisper-dictate--overlay nil))

(defun cmacs-whisper-dictate--on-result (result target)
  "Callback after whisper finishes one window spoken for TARGET."
  (let* ((text (cmacs-voice-clean (cdr (assq :text result))))
         (err  (cdr (assq :error result))))
    (cmacs-whisper-dictate--clear-partial)
    (cond
     (err (message "cmacs-whisper-dictate: %s" err))
     ((string-empty-p text) nil)
     ((cmacs-whisper-dictate--maybe-command text target) nil)
     (t (cmacs-whisper-dictate--insert text target)))))

(defun cmacs-whisper-dictate--silent-p (pcm)
  "Non-nil when no window of PCM rises above the energy floor."
  (let ((levels (ignore-errors (cmacs-whisper-pcm-levels pcm))))
    (and levels (> (length levels) 0)
         (< (apply #'max (append levels nil)) cmacs-voice-energy-floor-db))))

(defun cmacs-whisper-dictate--pump ()
  "Send the next final window to whisper, one at a time, in order."
  (when (and cmacs-whisper-dictate--queue (not cmacs-whisper-dictate--busy))
    (pcase-let ((`(,pcm . ,target) (pop cmacs-whisper-dictate--queue)))
      (if (cmacs-whisper-dictate--silent-p pcm)
          (progn (fillarray pcm 0) (cmacs-whisper-dictate--pump))
        (setq cmacs-whisper-dictate--busy t)
        (cl-incf cmacs-whisper-dictate--gen)
        (when cmacs-whisper-dictate--buffer
          (cmacs-whisper-dictate--set-state 'thinking))
        (cmacs-voice-transcribe
         pcm
         (lambda (result)
           (setq cmacs-whisper-dictate--busy nil)
           (cmacs-whisper-dictate--on-result result target)
           (cmacs-whisper-dictate--set-state
            (if (cmacs-whisper-dictate--active-p) 'recording
              (if cmacs-whisper-dictate--queue 'thinking 'idle)))
           (cmacs-whisper-dictate--pump)) :feature 'dictate)))))

(defun cmacs-whisper-dictate--cut ()
  "Close the window in progress and queue it."
  (when cmacs-whisper-dictate--chunks
    (let ((pcm (apply #'concat (reverse cmacs-whisper-dictate--chunks))))
      (cmacs-voice-wipe cmacs-whisper-dictate--chunks)
      (setq cmacs-whisper-dictate--chunks nil
            cmacs-whisper-dictate--bytes 0)
      (setq cmacs-whisper-dictate--queue
            (append cmacs-whisper-dictate--queue
                    (list (cons pcm cmacs-whisper-dictate--target))))
      (cmacs-whisper-dictate--pump))))

(defun cmacs-whisper-dictate--ingest (pcm)
  "Engine consumer: add PCM to the window; cut it when full."
  (push pcm cmacs-whisper-dictate--chunks)
  (cl-incf cmacs-whisper-dictate--bytes (length pcm))
  (when (>= cmacs-whisper-dictate--bytes
            (* 2 cmacs-voice-rate cmacs-whisper-dictate-window-seconds))
    (cmacs-whisper-dictate--cut)))

(defun cmacs-whisper-dictate--tick ()
  "Engine tick: show a partial of the window in progress when one is due."
  (when (and cmacs-whisper-dictate-partial-interval
             (null cmacs-whisper-dictate--stream)
             (cmacs-whisper-dictate--active-p)
             (not cmacs-whisper-dictate--busy)
             (null cmacs-whisper-dictate--queue)
             (>= cmacs-whisper-dictate--bytes cmacs-voice-rate) ; 0.5 s
             (>= (- (float-time) cmacs-whisper-dictate--partial-at)
                 cmacs-whisper-dictate-partial-interval))
    (let ((pcm (apply #'concat (reverse cmacs-whisper-dictate--chunks)))
          (gen cmacs-whisper-dictate--gen)
          (target cmacs-whisper-dictate--target))
      (setq cmacs-whisper-dictate--partial-at (float-time))
      (unless (cmacs-whisper-dictate--silent-p pcm)
        (setq cmacs-whisper-dictate--busy t)
        (cmacs-voice-transcribe
         pcm
         (lambda (result)
           (setq cmacs-whisper-dictate--busy nil)
           (let ((text (cmacs-voice-clean (cdr (assq :text result)))))
             (when (and (= gen cmacs-whisper-dictate--gen)
                        (cmacs-whisper-dictate--active-p)
                        (not (string-empty-p text)))
               (cmacs-whisper-dictate--show-partial text target)))
           (cmacs-whisper-dictate--pump)) :feature 'dictate)))))

(defun cmacs-whisper-dictate--start ()
  "Start dictating into the current buffer at point."
  (require 'cmacs-speech)
  (let ((target (copy-marker (point) t)))
    (setq cmacs-whisper-dictate--target target
          cmacs-whisper-dictate--stream
          (and cmacs-whisper-dictate-streaming
               (cmacs-speech-stream-available-p 'dictate)
               (cmacs-speech-stream-open
                :feature 'dictate
                :on-partial (lambda (p)
                              (unless (or (string-empty-p p)
                                          (not (eq target cmacs-whisper-dictate--target)))
                                (cmacs-whisper-dictate--show-partial
                                 (cmacs-whisper-dictate--tidy p) target)))
                :on-final (lambda (alist)
                            (cmacs-whisper-dictate--stream-final alist target))
                :on-error (lambda (e)
                            (message "cmacs-whisper-dictate: %s" e))))))
  (unless (or cmacs-whisper-dictate--stream
              (file-exists-p (cmacs-whisper-model-path))
              (cmacs-speech-can-p 'stt-live 'dictate :transcribe))
    (user-error "No speech model installed: M-x cmacs-speech to get one"))
  (setq cmacs-whisper-dictate--buffer (current-buffer)
        cmacs-whisper-dictate--chunks nil
        cmacs-whisper-dictate--bytes 0
        cmacs-whisper-dictate--partial-at (float-time))
  (condition-case err
      (cmacs-voice-acquire 'dictate :exclusive t
                           :consumer (if cmacs-whisper-dictate--stream
                                         #'cmacs-whisper-dictate--stream-ingest
                                       #'cmacs-whisper-dictate--ingest)
                           :preempt #'cmacs-whisper-dictate--stop)
    (error (setq cmacs-whisper-dictate--buffer nil)
           (signal (car err) (cdr err))))
  (setq-local cmacs-whisper-dictate--handle 'dictate)
  ;; The microphone is not left open for a buffer that is gone.
  (add-hook 'kill-buffer-hook #'cmacs-whisper-dictate--buffer-killed nil t)
  (add-hook 'cmacs-voice-tick-functions #'cmacs-whisper-dictate--tick)
  (cmacs-whisper-dictate--set-state 'recording)
  (add-to-list 'mode-line-misc-info
               '(:eval (cmacs-whisper-dictate--mode-line-glyph)) t)
  (message "cmacs-whisper-dictate: recording%s (C-c v d to stop)"
           (if cmacs-whisper-dictate--stream ", streaming" "")))

(defun cmacs-whisper-dictate--stop ()
  "Stop dictating; what is left of the last window is still transcribed."
  (when (cmacs-whisper-dictate--active-p)
    (remove-hook 'cmacs-voice-tick-functions #'cmacs-whisper-dictate--tick)
    (cmacs-voice--drain)
    (cmacs-voice-release 'dictate)
    (when cmacs-whisper-dictate--stream
      ;; Flush the last utterance, then let it go once that has landed.
      (let ((s cmacs-whisper-dictate--stream))
        (setq cmacs-whisper-dictate--stream nil)
        (cmacs-speech-stream-finish s)
        (run-at-time 3 nil #'cmacs-speech-stream-close s)))
    (if (>= cmacs-whisper-dictate--bytes cmacs-voice-rate)
        (cmacs-whisper-dictate--cut)
      (cmacs-voice-wipe cmacs-whisper-dictate--chunks)
      (setq cmacs-whisper-dictate--chunks nil
            cmacs-whisper-dictate--bytes 0))
    (cl-incf cmacs-whisper-dictate--gen)
    (cmacs-whisper-dictate--clear-partial)
    (when (buffer-live-p cmacs-whisper-dictate--buffer)
      (with-current-buffer cmacs-whisper-dictate--buffer
        (remove-hook 'kill-buffer-hook
                     #'cmacs-whisper-dictate--buffer-killed t)
        (setq-local cmacs-whisper-dictate--handle nil)))
    (cmacs-whisper-dictate--set-state
     (if (or cmacs-whisper-dictate--busy cmacs-whisper-dictate--queue) 'thinking 'idle))
    (message "cmacs-whisper-dictate: stopped")))

(defun cmacs-whisper-dictate--buffer-killed ()
  "Stop dictating when the buffer dictated into is killed."
  (when (eq cmacs-whisper-dictate--buffer (current-buffer))
    (cmacs-whisper-dictate--stop)))

;;;###autoload
(defun cmacs-whisper-dictate ()
  "Toggle live dictation into the current buffer.
One dictation at a time (there is one microphone): toggling in another
buffer moves dictation there."
  (interactive)
  (cond
   ((and (cmacs-whisper-dictate--active-p)
         (eq cmacs-whisper-dictate--buffer (current-buffer)))
    (cmacs-whisper-dictate--stop))
   (t
    (when (cmacs-whisper-dictate--active-p)
      (cmacs-whisper-dictate--stop))
    (cmacs-whisper-dictate--start))))

;; C-c v d binding is installed via an autoload cookie below so it
;; works at startup BEFORE this file is loaded.  The cookie references
;; `cmacs-voice-map' which is itself autoload-cookied in cmacs-audio.el
;; -- loaddefs processes files alphabetically so the defvar lands
;; ahead of this define-key.
;;
;;;###autoload (define-key cmacs-voice-map (kbd "d") #'cmacs-whisper-dictate)

(provide 'cmacs-whisper-dictate)

;;; cmacs-whisper-dictate.el ends here
