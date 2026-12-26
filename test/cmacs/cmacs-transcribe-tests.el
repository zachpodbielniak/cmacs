;;; cmacs-transcribe-tests.el --- Tests for the batch transcriber -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for `cmacs-transcribe'.  Output-path naming, the srt/vtt/
;; timestamped segment formatters, the ffmpeg conversion-command builder,
;; kind detection, the process filter, and summary-template lookup are pure
;; functions, so these tests need no real ffmpeg/whisper/ai -- they run in
;; any build where cmacs-transcribe.el loaded.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs-transcribe nil t)

;; Evil is an external package; the keymap test skips without it.
(declare-function evil-change-state "evil-core" (state &optional message))
(declare-function evil-normalize-keymaps "evil-core" (&optional state))
(declare-function evil-snipe-local-mode "evil-snipe" (&optional arg))
(declare-function evil-snipe-override-local-mode "evil-snipe" (&optional arg))

(defmacro cmacs-transcribe-tests--skip-unless-loaded ()
  "Skip the test unless `cmacs-transcribe' loaded."
  '(skip-unless (featurep 'cmacs-transcribe)))

(defmacro cmacs-transcribe-tests--with-options (opts &rest body)
  "Run BODY in a temp buffer whose session OPTS are set."
  (declare (indent 1))
  `(with-temp-buffer
     (setq-local cmacs-transcribe--options ,opts)
     ,@body))

;;; ---------------------------------------------------------------------
;;; Output-path naming
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcribe-test-dest-append ()
  "`append' naming appends the suffix to the whole input name."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (should (equal (cmacs-transcribe--dest "/a/talk.mp4" ".txt" 'append nil)
                 "/a/talk.mp4.txt")))

(ert-deftest cmacs-transcribe-test-dest-base ()
  "`base' naming replaces the extension."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (should (equal (cmacs-transcribe--dest "/a/talk.mp4" ".txt" 'base nil)
                 "/a/talk.txt")))

(ert-deftest cmacs-transcribe-test-dest-dir-override ()
  "A DIR argument redirects the output while keeping the chosen name."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (should (equal (cmacs-transcribe--dest "/a/talk.mp4" ".srt" 'base "/out")
                 "/out/talk.srt")))

(ert-deftest cmacs-transcribe-test-txt-org-sub ()
  "txt/org/subtitle helpers honour naming + the dir options."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (cmacs-transcribe-tests--with-options
      '(:naming append :subtitle-naming base
        :output-dir "/out" :summary-dir "/notes")
    (should (equal (cmacs-transcribe--txt-for "/a/talk.mp4") "/out/talk.mp4.txt"))
    (should (equal (cmacs-transcribe--org-for "/a/talk.mp4") "/notes/talk.mp4.org"))
    (should (equal (cmacs-transcribe--sub-for "/a/talk.mp4" ".srt")
                   "/out/talk.srt"))))

(ert-deftest cmacs-transcribe-test-org-follows-output-dir ()
  "A nil summary-dir makes the Org follow the output-dir."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (cmacs-transcribe-tests--with-options
      '(:naming append :output-dir "/out" :summary-dir nil)
    (should (equal (cmacs-transcribe--org-for "/a/talk.mp4") "/out/talk.mp4.org"))))

;;; ---------------------------------------------------------------------
;;; Kind detection + process filter
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcribe-test-kind-of ()
  "Video extensions map to `video', others to `audio'."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (should (eq (cmacs-transcribe--kind-of "/a/clip.MP4") 'video))
  (should (eq (cmacs-transcribe--kind-of "/a/song.mp3") 'audio))
  (should (eq (cmacs-transcribe--kind-of "/a/voice.ogg") 'audio)))

(ert-deftest cmacs-transcribe-test-filter-status ()
  "The process filter marks jobs queued/skipped by transcript existence."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let ((present (make-temp-file "cmacs-transcribe-test-" nil ".txt"))
        (absent "/nonexistent/cmacs-transcribe-absent.txt"))
    (unwind-protect
        (progn
          (cmacs-transcribe-tests--with-options '(:process-filter missing)
            (should (eq (cmacs-transcribe--filter-status present) 'skipped))
            (should (eq (cmacs-transcribe--filter-status absent) 'queued)))
          (cmacs-transcribe-tests--with-options '(:process-filter existing)
            (should (eq (cmacs-transcribe--filter-status present) 'queued))
            (should (eq (cmacs-transcribe--filter-status absent) 'skipped)))
          (cmacs-transcribe-tests--with-options '(:process-filter nil)
            (should (eq (cmacs-transcribe--filter-status absent) 'queued))))
      (delete-file present))))

;;; ---------------------------------------------------------------------
;;; Conversion command builder
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcribe-test-convert-args ()
  "The conversion command extracts a 16 kHz mono S16LE WAV."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let ((cmacs-transcribe-ffmpeg-extra-args nil))
    (should (equal (cmacs-transcribe--convert-args '(:in "/in/a.mp4" :out "/tmp/x.wav"))
                   '("-y" "-i" "/in/a.mp4" "-vn" "-ac" "1" "-ar" "16000"
                     "-c:a" "pcm_s16le" "-f" "wav" "/tmp/x.wav")))))

(ert-deftest cmacs-transcribe-test-convert-args-extra ()
  "Extra ffmpeg args are inserted before the output path."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let ((cmacs-transcribe-ffmpeg-extra-args '("-af" "loudnorm")))
    (should (equal (cmacs-transcribe--convert-args '(:in "/in/a.wav" :out "/tmp/x.wav"))
                   '("-y" "-i" "/in/a.wav" "-vn" "-ac" "1" "-ar" "16000"
                     "-c:a" "pcm_s16le" "-f" "wav" "-af" "loudnorm" "/tmp/x.wav")))))

;;; ---------------------------------------------------------------------
;;; Segment formatters + duration
;;; ---------------------------------------------------------------------

(defconst cmacs-transcribe-tests--segments
  '(((:start . 0)    (:end . 1200) (:text . "hello"))
    ((:start . 1200) (:end . 2400) (:text . " world")))
  "A tiny two-segment result for the formatter tests.")

(ert-deftest cmacs-transcribe-test-ms-ts ()
  "Millisecond timestamps format with the requested separator."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (should (equal (cmacs-transcribe--ms->ts 3661500 ",") "01:01:01,500"))
  (should (equal (cmacs-transcribe--ms->ts 3661500 ".") "01:01:01.500"))
  (should (equal (cmacs-transcribe--ms->clock 3661500) "01:01:01")))

(ert-deftest cmacs-transcribe-test-srt ()
  "SubRip output numbers cues and uses comma timestamps."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (should (equal (cmacs-transcribe--segments->srt cmacs-transcribe-tests--segments)
                 (concat "1\n00:00:00,000 --> 00:00:01,200\nhello\n\n"
                         "2\n00:00:01,200 --> 00:00:02,400\nworld\n\n"))))

(ert-deftest cmacs-transcribe-test-vtt ()
  "WebVTT output has the header and dot timestamps."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (should (equal (cmacs-transcribe--segments->vtt cmacs-transcribe-tests--segments)
                 (concat "WEBVTT\n\n"
                         "00:00:00.000 --> 00:00:01.200\nhello\n\n"
                         "00:00:01.200 --> 00:00:02.400\nworld\n\n"))))

(ert-deftest cmacs-transcribe-test-timestamped ()
  "Timestamped text prefixes each segment with an [HH:MM:SS] clock."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (should (equal (cmacs-transcribe--segments->timestamped cmacs-transcribe-tests--segments)
                 "[00:00:00] hello\n[00:00:01] world\n")))

(ert-deftest cmacs-transcribe-test-duration ()
  "Duration is the ceiling of the last segment end, in seconds."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (should (= (cmacs-transcribe--duration cmacs-transcribe-tests--segments) 3))
  (should (= (cmacs-transcribe--duration nil) 0)))

;;; ---------------------------------------------------------------------
;;; Summary template lookup
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcribe-test-summary-prompt ()
  "The summary prompt resolves the session's template, falling back to general."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (cmacs-transcribe-tests--with-options '(:summary-type meeting)
    (should (equal (cmacs-transcribe--summary-prompt)
                   (cdr (assq 'meeting cmacs-transcribe-summary-templates)))))
  (cmacs-transcribe-tests--with-options '(:summary-type no-such-type)
    (should (equal (cmacs-transcribe--summary-prompt)
                   (cdr (assq 'general cmacs-transcribe-summary-templates))))))

;;; ---------------------------------------------------------------------
;;; Visit / retroactive-summary commands (operate on the job at point)
;;; ---------------------------------------------------------------------

(defun cmacs-transcribe-tests--goto-job-line ()
  "Move point onto the first job line in the current queue buffer."
  (goto-char (point-min))
  (while (and (not (cmacs-transcribe--job-at-point)) (not (eobp)))
    (forward-line 1)))

(ert-deftest cmacs-transcribe-test-visit-opens-done-txt ()
  "`cmacs-transcribe-visit' opens the transcript of a done job at point."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let ((txt (make-temp-file "cmacs-transcribe-test-" nil ".txt"))
        opened)
    (unwind-protect
        (with-temp-buffer
          (cmacs-transcribe-mode)
          (setq-local cmacs-transcribe--jobs
                      (list (cmacs-transcribe-job-create
                             :input "/x/a.mp3" :kind 'audio :txt txt :stage 'done)))
          (cmacs-transcribe--render (current-buffer))
          (cmacs-transcribe-tests--goto-job-line)
          (should (cmacs-transcribe--job-at-point))
          (cl-letf (((symbol-function 'find-file-other-window)
                     (lambda (f) (setq opened f))))
            (cmacs-transcribe-visit))
          (should (equal opened txt)))
      (delete-file txt))))

(ert-deftest cmacs-transcribe-test-visit-rejects-unfinished ()
  "`cmacs-transcribe-visit' refuses a job that is not done."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (with-temp-buffer
    (cmacs-transcribe-mode)
    (setq-local cmacs-transcribe--jobs
                (list (cmacs-transcribe-job-create
                       :input "/x/a.mp3" :kind 'audio :txt "/x/a.txt" :stage 'queued)))
    (cmacs-transcribe--render (current-buffer))
    (cmacs-transcribe-tests--goto-job-line)
    (should-error (cmacs-transcribe-visit) :type 'user-error)))

(ert-deftest cmacs-transcribe-test-summarize-at-point-rejects-unfinished ()
  "`cmacs-transcribe-summarize-at-point' refuses a job that is not done."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (with-temp-buffer
    (cmacs-transcribe-mode)
    (setq-local cmacs-transcribe--jobs
                (list (cmacs-transcribe-job-create
                       :input "/x/a.mp3" :kind 'audio :txt "/x/a.txt" :stage 'transcribing)))
    (cmacs-transcribe--render (current-buffer))
    (cmacs-transcribe-tests--goto-job-line)
    (should-error (cmacs-transcribe-summarize-at-point) :type 'user-error)))

(ert-deftest cmacs-transcribe-test-retroactive-summary ()
  "Retroactive summary (stubbed AI) writes the .org and fires the hook."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let ((txt (make-temp-file "cmacs-transcribe-test-" nil ".txt"))
        (dir (make-temp-file "cmacs-transcribe-test-out-" t))
        hook-org)
    (unwind-protect
        (let ((cmacs-transcribe-after-summary-functions
               (list (lambda (info) (setq hook-org (plist-get info :org-file))))))
          (with-temp-buffer
            (cmacs-transcribe-mode)
            (setq-local cmacs-transcribe--options
                        (list :naming 'base :output-dir dir :summary-dir dir
                              :summary-type 'general))
            (let ((job (cmacs-transcribe-job-create
                        :input "/x/talk.mp3" :kind 'audio :txt txt :stage 'done
                        :text "hello world transcript" :duration 3)))
              (setq-local cmacs-transcribe--jobs (list job))
              (cmacs-transcribe--render (current-buffer))
              (cmacs-transcribe-tests--goto-job-line)
              (cl-letf (((symbol-function 'cmacs-transcribe--ai-available-p)
                         (lambda () t))
                        ((symbol-function 'cmacs-ai-make-session)
                         (lambda (&rest _) (cons 'client 'session)))
                        ((symbol-function 'cmacs-ai-free-session) #'ignore)
                        ((symbol-function 'cmacs-ai-chat-stream)
                         (lambda (_session _prompt cb)
                           (funcall cb '(:delta "* TL;DR\nStub summary."))
                           (funcall cb '(:end :text "* TL;DR\nStub summary." :stop end)))))
                (cmacs-transcribe-summarize-at-point))
              (let ((org (expand-file-name "talk.org" dir)))
                (should (equal (cmacs-transcribe-job-org job) org))
                (should (file-exists-p org))
                (should (equal hook-org org))
                (let ((content (with-temp-buffer (insert-file-contents org)
                                                 (buffer-string))))
                  (should (string-match-p "Stub summary" content))
                  (should (string-match-p "hello world transcript" content))
                  (should (string-match-p "^\\* Transcript" content)))
                (should (eq (cmacs-transcribe-job-stage job) 'done))))))
      (delete-file txt)
      (ignore-errors (delete-directory dir t)))))

;;; ---------------------------------------------------------------------
;;; Remote execution helpers
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcribe-test-parse-whisper-json ()
  "`--parse-whisper-json' turns whisper-cli JSON into the result alist."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let* ((json (concat "{\"transcription\":["
                       "{\"offsets\":{\"from\":0,\"to\":1200},\"text\":\"hello\"},"
                       "{\"offsets\":{\"from\":1200,\"to\":2400},\"text\":\" world\"}]}"))
         (r (cmacs-transcribe--parse-whisper-json json))
         (segs (cdr (assq :segments r))))
    (should (equal (cdr (assq :text r)) "hello world"))
    (should (= (length segs) 2))
    (should (= (cmacs-transcribe--seg (car segs) :start) 0))
    (should (= (cmacs-transcribe--seg (car segs) :end) 1200))
    (should (equal (cmacs-transcribe--seg (nth 1 segs) :text) " world"))
    ;; The segments feed the existing formatters unchanged.
    (should (= (cmacs-transcribe--duration segs) 3))))

(ert-deftest cmacs-transcribe-test-remote-model ()
  "`--remote-model' joins the remote model dir and basename."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let ((cmacs-transcribe-model "ggml-base.en.bin")
        (cmacs-transcribe-remote-model-dir nil))
    (should (equal (cmacs-transcribe--remote-model) "ggml-base.en.bin")))
  (let ((cmacs-transcribe-model "ggml-base.en.bin")
        (cmacs-transcribe-remote-model-dir "/opt/models"))
    (should (equal (cmacs-transcribe--remote-model) "/opt/models/ggml-base.en.bin"))))

;;; ---------------------------------------------------------------------
;;; Keymap: no shadowed keys, under plain Emacs and under Evil/Doom
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcribe-test-keymap-commands-bound ()
  "Every key in the queue map is a real command, or a prefix holding them.

`g' is deliberately a prefix (`g r' refreshes) rather than a command:
a bare `g' in a map promoted to Evil intercept precedence takes the
whole `g' prefix, `gg' included."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (dolist (binding (cmacs-evil--own-bindings cmacs-transcribe-mode-map))
    (if (keymapp (cdr binding))
        (map-keymap (lambda (_event def) (should (commandp def)))
                    (cdr binding))
      (should (commandp (cdr binding))))))

(ert-deftest cmacs-transcribe-test-keymap-wins-under-evil ()
  "Under Evil every queue key resolves to its own command.
Regression: with only `evil-make-overriding-map', evil-snipe's minor-mode
maps stole `s'/`S' in normal state and `f'/`T' in motion state, so
summarise, summary-type, formats and tags did nothing under Doom."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (skip-unless (require 'evil nil t))
  (let ((buffer (generate-new-buffer " *cmacs-transcribe-keymap-test*")))
    (unwind-protect
        (with-current-buffer buffer
          (cmacs-transcribe-mode)
          ;; Force evil-snipe on even though `cmacs-transcribe-mode' is in
          ;; `evil-snipe-disabled-modes': the intercept map must win alone.
          (when (require 'evil-snipe nil t)
            (evil-snipe-local-mode 1)
            (evil-snipe-override-local-mode 1))
          (dolist (state '(normal motion))
            (evil-change-state state)
            (evil-normalize-keymaps)
            (dolist (binding (cmacs-evil--own-bindings cmacs-transcribe-mode-map))
              (should (eq (key-binding (vector (car binding)) t)
                          (cdr binding))))))
      (kill-buffer buffer))))

(ert-deftest cmacs-transcribe-test-session-execution ()
  "The session execution mode comes from the options plist, else the custom."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (cmacs-transcribe-tests--with-options '(:execution remote)
    (should (eq (cmacs-transcribe--session-execution) 'remote)))
  (cmacs-transcribe-tests--with-options '()
    (let ((cmacs-transcribe-execution 'local))
      (should (eq (cmacs-transcribe--session-execution) 'local)))))

;;; ---------------------------------------------------------------------
;;; Session options, and no output over another input's
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcribe-test-session-model-and-language ()
  "The model and language set in the queue buffer are the ones used.
The `c' and `n' keys set them there; only the defcustoms were read."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let ((cmacs-transcribe-model "ggml-default.bin")
        (cmacs-transcribe-language "en"))
    (cmacs-transcribe-tests--with-options
        '(:model "ggml-session.bin" :language "de")
      (should (equal (file-name-nondirectory (cmacs-transcribe--model))
                     "ggml-session.bin"))
      (should (equal (cmacs-transcribe--language) "de"))
      (should (string-suffix-p "ggml-session.bin"
                               (cmacs-transcribe--remote-model))))
    ;; Cleared, or no session: the defaults.
    (cmacs-transcribe-tests--with-options '(:model nil :language nil)
      (should (equal (file-name-nondirectory (cmacs-transcribe--model))
                     "ggml-default.bin"))
      (should (equal (cmacs-transcribe--language) "en")))))

(ert-deftest cmacs-transcribe-test-outputs-are-distinct ()
  "Two inputs of one name in one output directory both keep their results."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let ((dir (file-name-as-directory
              (file-truename (make-temp-file "cmacs-transcribe-" t))))
        (cmacs-transcode--written (make-hash-table :test #'equal))
        (cmacs-transcribe-diarize nil)
        (cmacs-transcribe-after-transcription-functions nil))
    (unwind-protect
        (with-temp-buffer
          (cmacs-transcribe-mode)
          (setq cmacs-transcribe--options
                (append (list :output-dir (concat dir "out") :naming 'base
                              :subtitle-naming 'base :summarize nil
                              :process-filter nil
                              :emit-srt t :emit-vtt t :emit-timestamped t)
                        cmacs-transcribe--options))
          (dolist (f '("x/talk.mp4" "y/talk.mp4" "y/talk.wav"))
            (cmacs-transcribe--enqueue-file (concat dir f)))
          (cmacs-transcribe--recompute-outputs)
          (cl-letf (((symbol-function 'cmacs-transcribe--advance) #'ignore)
                    ((symbol-function 'cmacs-transcribe--render) #'ignore))
            (dolist (j cmacs-transcribe--jobs)
              (let ((said (concat "said in " (cmacs-transcribe-job-input j))))
                (cmacs-transcribe--on-transcribed
                 (current-buffer) j
                 `((:text . ,said)
                   (:segments ((:t0-ms . 0) (:t1-ms . 900)
                               (:text . ,said))))))))
          ;; Three results of each kind, each with its own input's words.
          (let (files)
            (dolist (j cmacs-transcribe--jobs)
              (dolist (f (list (cmacs-transcribe-job-txt j)
                               (cmacs-transcribe-job-srt j)
                               (cmacs-transcribe-job-vtt j)
                               (cmacs-transcribe-job-ts j)))
                (push f files)
                (with-temp-buffer
                  (insert-file-contents f)
                  (should (search-forward
                           (concat "said in " (cmacs-transcribe-job-input j))
                           nil t)))))
            (should (= 12 (length (delete-dups files))))))
      (delete-directory dir t))))

(ert-deftest cmacs-transcribe-test-summary-spares-other-notes ()
  "A summary never replaces a note that is not this input's own summary."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let* ((dir (file-name-as-directory
               (file-truename (make-temp-file "cmacs-transcribe-" t))))
         (note (concat dir "talk.org"))
         (in "/in/talk.mp4")
         (cmacs-transcode--written (make-hash-table :test #'equal)))
    (unwind-protect
        (with-temp-buffer
          (write-region "* My own note\n" nil note nil 'silent)
          (let ((got (cmacs-transcribe--write-output in note ".org" "new\n")))
            (should-not (equal got note))
            (should (equal (with-temp-buffer (insert-file-contents note)
                                             (buffer-string))
                           "* My own note\n"))
            (should (file-exists-p got)))
          ;; One an earlier session wrote for this input is replaced.
          (write-region (format "- Source file: %s\n" in) nil note nil 'silent)
          (should (equal note (cmacs-transcribe--write-output
                               in note ".org" "new\n"))))
      (delete-directory dir t))))

(ert-deftest cmacs-transcribe-test-unknown-outputs ()
  "Only a file that may be another input's is asked about."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let ((dir (file-name-as-directory
              (file-truename (make-temp-file "cmacs-transcribe-" t))))
        (cmacs-transcode--written (make-hash-table :test #'equal)))
    (unwind-protect
        (dolist (case '((append "talk.mp4.txt" nil) (base "talk.txt" t)))
          (with-temp-buffer
            (cmacs-transcribe-mode)
            (setq cmacs-transcribe--options
                  (append (list :output-dir nil :naming (car case)
                                :process-filter nil :emit-srt nil :emit-vtt nil
                                :emit-timestamped nil)
                          cmacs-transcribe--options))
            (write-region "x" nil (concat dir (nth 1 case)) nil 'silent)
            (cmacs-transcribe--enqueue-file (concat dir "talk.mp4"))
            (should (equal (cmacs-transcribe--unknown-outputs)
                           (and (nth 2 case)
                                (list (concat dir (nth 1 case))))))))
      (delete-directory dir t))))

(ert-deftest cmacs-transcribe-test-unwritable-transcript ()
  "A transcript that cannot be written is kept, and the queue goes on."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (let ((dir (file-name-as-directory
              (file-truename (make-temp-file "cmacs-transcribe-" t))))
        (cmacs-transcode--written (make-hash-table :test #'equal))
        (cmacs-transcribe-diarize nil)
        (cmacs-transcribe-after-transcription-functions nil)
        (started nil))
    (unwind-protect
        (with-temp-buffer
          (cmacs-transcribe-mode)
          (setq cmacs-transcribe--options
                (append (list :summarize nil :parallel 1 :emit-srt t
                              :subtitle-naming 'base)
                        cmacs-transcribe--options))
          (write-region "" nil (concat dir "file") nil 'silent)
          (setq cmacs-transcribe--jobs
                (list (cmacs-transcribe-job-create
                       :input (concat dir "a.mp4") :stage 'transcribing
                       :txt (concat dir "file/no/a.txt"))
                      (cmacs-transcribe-job-create
                       :input (concat dir "b.mp4") :stage 'queued
                       :txt (concat dir "b.txt")))
                cmacs-transcribe--queue (cdr cmacs-transcribe--jobs))
          (cl-letf (((symbol-function 'cmacs-transcribe--start-job)
                     (lambda (_b j)
                       (push j started)
                       (setf (cmacs-transcribe-job-stage j) 'converting)))
                    ((symbol-function 'cmacs-transcribe--render) #'ignore))
            (cmacs-transcribe--on-transcribed
             (current-buffer) (car cmacs-transcribe--jobs)
             '((:text . "an hour of talk")))
            (should (equal (mapcar #'cmacs-transcribe-job-stage
                                   cmacs-transcribe--jobs)
                           '(failed converting)))
            (should (equal started (cdr cmacs-transcribe--jobs)))
            (let ((kept (get-buffer "*transcript: a.mp4*")))
              (should kept)
              (should (equal (with-current-buffer kept (buffer-string))
                             "an hour of talk\n"))
              (should (string-search
                       (buffer-name kept)
                       (cmacs-transcribe-job-note (car cmacs-transcribe--jobs))))
              (kill-buffer kept))))
      (delete-directory dir t))))

(ert-deftest cmacs-transcribe-test-pool ()
  "Starting again adds none, `d' takes one out, a job that cannot start fails."
  (cmacs-transcribe-tests--skip-unless-loaded)
  (with-temp-buffer
    (cmacs-transcribe-mode)
    (setq cmacs-transcribe--options
          (append (list :parallel 1) cmacs-transcribe--options)
          cmacs-transcribe--jobs
          (mapcar (lambda (n) (cmacs-transcribe-job-create
                               :input (format "/nonexistent/%d.mp4" n)
                               :stage 'queued))
                  '(0 1 2 3)))
    (cl-letf (((symbol-function 'cmacs-transcribe--start-job)
               (lambda (_b j)
                 (if (string-search "/2.mp4" (cmacs-transcribe-job-input j))
                     (error "No such directory")
                   (setf (cmacs-transcribe-job-stage j) 'converting))))
              ((symbol-function 'cmacs-transcribe--start-timer) #'ignore)
              ((symbol-function 'cmacs-transcribe--render) #'ignore))
      (let ((jobs cmacs-transcribe--jobs)
            (stages (lambda () (mapcar #'cmacs-transcribe-job-stage
                                       cmacs-transcribe--jobs))))
        (dotimes (_ 3) (cmacs-transcribe--run (current-buffer)))
        (should (equal (funcall stages) '(converting queued queued queued)))
        (cl-letf (((symbol-function 'cmacs-transcribe--job-at-point)
                   (lambda () (nth 1 jobs))))
          (cmacs-transcribe-remove))
        (setf (cmacs-transcribe-job-stage (car jobs)) 'done)
        (cmacs-transcribe--advance (current-buffer))
        (should (equal (funcall stages) '(done failed converting)))
        (dolist (j jobs) (setf (cmacs-transcribe-job-stage j) 'done))))))

(provide 'cmacs-transcribe-tests)
;;; cmacs-transcribe-tests.el ends here
