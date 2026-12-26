;;; cmacs-transcode-tests.el --- Tests for the native transcoder -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for `cmacs-transcode'.  The ffmpeg argument builders, backend
;; command assembly, path mapping, and output-filename logic are pure
;; functions, so these tests need no real ffmpeg/podman -- they run in any
;; build where cmacs-transcode.el loaded.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs-transcode nil t)

(defmacro cmacs-transcode-tests--skip-unless-loaded ()
  "Skip the test unless `cmacs-transcode' loaded."
  '(skip-unless (featurep 'cmacs-transcode)))

;;; ---------------------------------------------------------------------
;;; Video argument builder
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcode-test-video-default ()
  "Default video opts reproduce the --no-hwaccel --crf 26 h265/vorbis/mkv run."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((opts '(:video-codec "h265" :audio-codec "vorbis" :format "mkv"
                :quality "medium" :crf 26 :overwrite t :subtitles t
                :preserve-color nil))
        (io '(:in "/in/a.mp4" :out "/out/a.mkv" :same nil)))
    (should (equal (cmacs-transcode--video-args opts io '(:hw (none)))
                   '("-y" "-i" "/in/a.mp4" "-c:v" "libx265" "-crf" "26"
                     "-c:a" "libvorbis" "-q:a" "4"
                     "-map" "0:V" "-map" "0:a?" "-map" "0:s?" "-c:s" "copy"
                     "/out/a.mkv")))))

(ert-deftest cmacs-transcode-test-video-skips-cover-art ()
  "Video mapping and probes use capital V, so cover art is never encoded.
Lowercase `v' also selects attached pictures; ffmpeg then tries to run
the video encoder over the cover image and the job fails."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((opts '(:video-codec "h265" :audio-codec "vorbis" :format "mkv"
                 :crf 26 :subtitles nil :preserve-color nil))
         (io '(:in "/in/a.mkv" :out "/out/a.mkv" :same nil))
         (args (cmacs-transcode--video-args opts io '(:hw (none))))
         (probes nil))
    (should (member "0:V" args))
    (should-not (member "0:v" args))
    (cl-letf (((symbol-function 'cmacs-transcode--ffprobe)
               (lambda (_kind _in &rest probe-args)
                 (push probe-args probes)
                 nil)))
      (cmacs-transcode--probe-width 'host "/in/a.mkv")
      (cmacs-transcode--probe-color 'host "/in/a.mkv"))
    (should (= (length probes) 2))
    (dolist (probe probes)
      (should (equal (cadr (member "-select_streams" probe)) "V:0")))))

(ert-deftest cmacs-transcode-test-video-no-subtitles-webm ()
  "webm output and disabled subtitles omit the subtitle mapping."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((opts '(:video-codec "vp9" :audio-codec "opus" :format "webm"
                :crf 30 :overwrite nil :subtitles nil :preserve-color nil
                :resolution "1280x720"))
        (io '(:in "/in/a.mkv" :out "/out/a.webm" :same nil)))
    (should (equal (cmacs-transcode--video-args opts io '(:hw (none)))
                   '("-n" "-i" "/in/a.mkv" "-c:v" "libvpx-vp9" "-vf" "scale=1280x720"
                     "-crf" "30" "-c:a" "libopus" "-b:a" "128k"
                     "-map" "0:V" "-map" "0:a?" "/out/a.webm")))))

(ert-deftest cmacs-transcode-test-video-quality-preset ()
  "A nil CRF falls back to the named quality preset."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((opts '(:video-codec "h264" :audio-codec "copy" :format "mp4"
                :quality "high" :crf nil :overwrite t :subtitles nil
                :preserve-color nil))
        (io '(:in "/in/a.mp4" :out "/out/a.mp4" :same nil)))
    (should (member "-crf" (cmacs-transcode--video-args opts io '(:hw (none)))))
    (should (member "18"                 ; high => CRF 18
                    (cmacs-transcode--video-args opts io '(:hw (none)))))
    (should (member "copy"
                    (cmacs-transcode--video-args opts io '(:hw (none)))))))

(ert-deftest cmacs-transcode-test-video-vaapi ()
  "VAAPI uses the hevc_vaapi encoder + hwupload filter + device init."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((opts '(:video-codec "h265" :audio-codec "aac" :format "mp4"
                :crf 26 :overwrite t :subtitles nil :preserve-color nil))
        (io '(:in "/in/a.mp4" :out "/out/a.mp4" :same nil)))
    (should (equal (cmacs-transcode--video-args opts io '(:hw (vaapi)))
                   '("-y" "-vaapi_device" "/dev/dri/renderD128" "-i" "/in/a.mp4"
                     "-c:v" "hevc_vaapi" "-vf" "format=nv12|vaapi,hwupload"
                     "-crf" "26" "-c:a" "aac"
                     "-map" "0:V" "-map" "0:a?" "/out/a.mp4")))))

(ert-deftest cmacs-transcode-test-video-vaapi-qp ()
  "VAAPI with a QP value emits -qp instead of -crf."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((opts '(:video-codec "h264" :audio-codec "aac" :format "mp4"
                 :qp 24 :overwrite t :subtitles nil :preserve-color nil))
         (io '(:in "/in/a.mp4" :out "/out/a.mp4" :same nil))
         (args (cmacs-transcode--video-args opts io '(:hw (vaapi)))))
    (should (member "-qp" args))
    (should (member "24" args))
    (should-not (member "-crf" args))
    (should (member "h264_vaapi" args))))

(ert-deftest cmacs-transcode-test-video-vulkan ()
  "Vulkan uses hevc_vulkan + a bitrate from the quality preset."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((opts '(:video-codec "h265" :audio-codec "aac" :format "mp4"
                 :quality "high" :crf 26 :overwrite t :subtitles nil
                 :preserve-color nil))
         (io '(:in "/in/a.mp4" :out "/out/a.mp4" :same nil))
         (args (cmacs-transcode--video-args opts io '(:hw (vulkan . "intel")))))
    (should (member "hevc_vulkan" args))
    (should (member "-init_hw_device" args))
    (should (member "-b:v" args))
    (should (member "10M" args))          ; high => 10M
    (should-not (member "-crf" args))))

(ert-deftest cmacs-transcode-test-video-color-probed ()
  "Preserved colour metadata emits colour flags and x265-params for sw h265."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((opts '(:video-codec "h265" :audio-codec "vorbis" :format "mkv"
                 :crf 26 :overwrite t :subtitles nil :preserve-color t))
         (io '(:in "/in/a.mp4" :out "/out/a.mkv" :same nil))
         (args (cmacs-transcode--video-args
                opts io '(:hw (none) :color ("bt709" "bt709" "bt709" "tv")))))
    (should (member "-color_primaries" args))
    (should (member "bt709" args))
    (should (member "-color_range" args))
    (should (member "tv" args))
    (should (member "-x265-params" args))
    (should (member "colorprim=bt709:transfer=bt709:colormatrix=bt709" args))))

(ert-deftest cmacs-transcode-test-video-color-override ()
  "Explicit colour overrides take precedence over probed metadata."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((opts '(:video-codec "h264" :audio-codec "aac" :format "mp4"
                 :crf 26 :overwrite t :subtitles nil :preserve-color t
                 :color-primaries "bt2020"))
         (io '(:in "/in/a.mp4" :out "/out/a.mp4" :same nil))
         (args (cmacs-transcode--video-args
                opts io '(:hw (none) :color ("bt709" "bt709" "bt709" "tv")))))
    (should (member "bt2020" args))       ; override wins
    (should-not (member "bt709" args))    ; probed ignored when any override set
    (should-not (member "-x265-params" args)))) ; x265-params only for h265

(ert-deftest cmacs-transcode-test-video-bitrate ()
  "An explicit bitrate overrides CRF/QP."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((opts '(:video-codec "h265" :audio-codec "aac" :format "mp4"
                 :crf 26 :bitrate "8M" :overwrite t :subtitles nil
                 :preserve-color nil))
         (io '(:in "/in/a.mp4" :out "/out/a.mp4" :same nil))
         (args (cmacs-transcode--video-args opts io '(:hw (none)))))
    (should (member "-b:v" args))
    (should (member "8M" args))
    (should-not (member "-crf" args))))

(ert-deftest cmacs-transcode-test-video-auto-quality ()
  "Auto-quality picks a CRF from the probed width."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((opts '(:video-codec "h265" :audio-codec "aac" :format "mp4"
                 :auto-quality t :crf nil :overwrite t :subtitles nil
                 :preserve-color nil))
         (io '(:in "/in/a.mp4" :out "/out/a.mp4" :same nil))
         (args (cmacs-transcode--video-args opts io '(:hw (none) :width 3840))))
    (should (member "-crf" args))
    (should (member "28" args))))          ; width > 1920 => CRF 28

;;; ---------------------------------------------------------------------
;;; Audio argument builder
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcode-test-audio-mp3 ()
  "Default audio opts produce a 320k MP3 (high preset)."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((opts '(:audio-format "mp3" :audio-quality "high" :overwrite t))
        (io '(:in "/in/a.wav" :out "/out/a.mp3" :same nil)))
    (should (equal (cmacs-transcode--audio-args opts io)
                   '("-y" "-i" "/in/a.wav" "-c:a" "libmp3lame" "-b:a" "320k"
                     "-vn" "-map" "0:a" "-map_metadata" "0" "/out/a.mp3")))))

(ert-deftest cmacs-transcode-test-audio-ogg ()
  "OGG output uses the Vorbis quality scale."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((opts '(:audio-format "ogg" :audio-quality "high" :overwrite t))
        (io '(:in "/in/a.flac" :out "/out/a.ogg" :same nil)))
    (should (equal (cmacs-transcode--audio-args opts io)
                   '("-y" "-i" "/in/a.flac" "-c:a" "libvorbis" "-q:a" "7"
                     "-vn" "-map" "0:a" "-map_metadata" "0" "/out/a.ogg")))))

(ert-deftest cmacs-transcode-test-audio-custom-bitrate ()
  "A custom bitrate overrides the preset."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((opts '(:audio-format "mp3" :audio-quality "high"
                 :audio-bitrate "256k" :overwrite nil))
         (io '(:in "/in/a.wav" :out "/out/a.mp3" :same nil))
         (args (cmacs-transcode--audio-args opts io)))
    (should (member "256k" args))
    (should-not (member "320k" args))
    ;; Neither flag and ffmpeg asks, with nobody there to answer.
    (should-not (member "-y" args))
    (should (equal (car args) "-n"))))

(ert-deftest cmacs-transcode-test-overwrite-off-keeps-the-file ()
  "With overwrite off a job whose output exists is skipped, and that is all.
Without -y or -n ffmpeg asked whether to overwrite, and waited."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((there (make-temp-file "cmacs-transcode-there"))
        (buf (generate-new-buffer " *transcode-overwrite*"))
        (spawned nil))
    (unwind-protect
        (with-current-buffer buf
          (cmacs-transcode-mode)
          (cl-letf (((symbol-function 'cmacs-transcode--spawn)
                     (lambda (_buffer job)
                       (push (cmacs-transcode-job-output job) spawned)
                       (setf (cmacs-transcode-job-status job) 'running)))
                    ((symbol-function 'cmacs-transcode--render) #'ignore)
                    ((symbol-function 'cmacs-transcode--start-timer) #'ignore))
            (dolist (case `((nil 0 ("/nonexistent/b.mp3") skipped)
                            ;; An earlier attempt left nothing there: a
                            ;; file with that name is not its own.
                            (nil 1 ("/nonexistent/b.mp3") skipped)
                            (t 0 ("/nonexistent/b.mp3" ,there) running)))
              (pcase-let ((`(,overwrite ,tries ,want ,status) case))
                (setq spawned nil
                      cmacs-transcode--options
                      (list :overwrite overwrite :parallel 2)
                      cmacs-transcode--jobs
                      (list (cmacs-transcode-job-create
                             :input "/in/a.wav" :output there :tries tries)
                            (cmacs-transcode-job-create
                             :input "/in/b.wav" :output "/nonexistent/b.mp3")))
                (cmacs-transcode--run buf)
                (should (equal want spawned))
                (should (eq status (cmacs-transcode-job-status
                                    (car cmacs-transcode--jobs))))))))
      (kill-buffer buf)
      (delete-file there))))

(ert-deftest cmacs-transcode-test-audio-flac-opus-aac ()
  "flac/opus/aac map to the right encoders."
  (cmacs-transcode-tests--skip-unless-loaded)
  (dolist (case '(("flac" "flac") ("opus" "libopus") ("aac" "aac")))
    (let* ((opts (list :audio-format (car case) :audio-quality "high" :overwrite t))
           (io '(:in "/in/a.wav" :out "/out/a.x" :same nil))
           (args (cmacs-transcode--audio-args opts io)))
      (should (member (cadr case) args)))))

(ert-deftest cmacs-transcode-test-audio-default-quality-veryhigh ()
  "The shipped default audio quality is `veryhigh' (max per format)."
  (cmacs-transcode-tests--skip-unless-loaded)
  (should (equal cmacs-transcode-audio-quality "veryhigh"))
  (should (equal (plist-get (cmacs-transcode--default-options 'audio)
                            :audio-quality)
                 "veryhigh")))

(ert-deftest cmacs-transcode-test-audio-veryhigh-max-bitrate ()
  "At `veryhigh', every lossy format encodes at its maximum quality."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((io '(:in "/in/a.flac" :out "/out/a.x" :same nil)))
    ;; MP3 -> 320k, OGG/Vorbis -> -q:a 10, Opus -> 256k, AAC -> 320k.
    (dolist (case '(("mp3"    "-b:a" "320k")
                    ("vorbis" "-q:a" "10")
                    ("ogg"    "-q:a" "10")
                    ("opus"   "-b:a" "256k")
                    ("aac"    "-b:a" "320k")))
      (let* ((opts (list :audio-format (nth 0 case)
                         :audio-quality "veryhigh" :overwrite t))
             (args (cmacs-transcode--audio-args opts io))
             (tail (member (nth 1 case) args)))
        (should tail)
        (should (equal (cadr tail) (nth 2 case)))))))

;;; ---------------------------------------------------------------------
;;; Path mapping + command assembly
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcode-test-io-host ()
  "Host IO keeps real paths."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((io (cmacs-transcode--io 'host "/media/a.mp4" "/out/a.mkv")))
    (should (equal (plist-get io :in) "/media/a.mp4"))
    (should (equal (plist-get io :out) "/out/a.mkv"))
    (should-not (plist-get io :same))))

(ert-deftest cmacs-transcode-test-io-container-diff ()
  "Container IO with distinct dirs maps to /input and /output."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((io (cmacs-transcode--io 'podman "/media/x/a.mp4" "/media/out/a.mkv")))
    (should (equal (plist-get io :in) "/input/a.mp4"))
    (should (equal (plist-get io :out) "/output/a.mkv"))
    (should-not (plist-get io :same))))

(ert-deftest cmacs-transcode-test-io-container-same ()
  "Container IO with a shared dir maps both sides to /config."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((io (cmacs-transcode--io 'docker "/media/a.mp4" "/media/a.mkv")))
    (should (equal (plist-get io :in) "/config/a.mp4"))
    (should (equal (plist-get io :out) "/config/a.mkv"))
    (should (plist-get io :same))))

(ert-deftest cmacs-transcode-test-command-podman ()
  "The podman command mounts both dirs and appends the ffmpeg args."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((io (cmacs-transcode--io 'podman "/media/x/a.mp4" "/media/out/a.mkv"))
         (cmd (cmacs-transcode--command
               'podman 'ffmpeg io nil '("-i" "/input/a.mp4" "/output/a.mkv"))))
    (should (equal (seq-take cmd 5)
                   '("podman" "run" "--rm" "--security-opt" "label=disable")))
    (should (member "/media/x:/input:z" cmd))
    (should (member "/media/out:/output:z" cmd))
    (should (member "docker.io/linuxserver/ffmpeg:latest" cmd))
    (should (equal (last cmd 3) '("-i" "/input/a.mp4" "/output/a.mkv")))
    (should-not (member "--entrypoint" cmd))))

(ert-deftest cmacs-transcode-test-command-name ()
  "A container name is threaded through as --name for later force-removal."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((io (cmacs-transcode--io 'podman "/media/a.mp4" "/media/a.mkv"))
         (cmd (cmacs-transcode--command
               'podman 'ffmpeg io nil '("-i" "x") "cmacs-transcode-1-2")))
    (should (member "--name" cmd))
    (should (member "cmacs-transcode-1-2" cmd))
    ;; --name comes right after `run --rm'.
    (should (equal (seq-take cmd 5)
                   '("podman" "run" "--rm" "--name" "cmacs-transcode-1-2"))))
  ;; No name => no --name flag (backwards compatible).
  (let* ((io (cmacs-transcode--io 'podman "/media/a.mp4" "/media/a.mkv"))
         (cmd (cmacs-transcode--command 'podman 'ffmpeg io nil '("-i" "x"))))
    (should-not (member "--name" cmd))))

(ert-deftest cmacs-transcode-test-command-ffprobe ()
  "ffprobe under a container sets --entrypoint ffprobe."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((io (cmacs-transcode--io 'podman "/media/a.mp4"))
         (cmd (cmacs-transcode--command 'podman 'ffprobe io nil '("-show_streams"))))
    (should (member "--entrypoint" cmd))
    (should (member "ffprobe" cmd))
    (should (member "/media:/input:z" cmd))))

(ert-deftest cmacs-transcode-test-command-host ()
  "The host command is the program followed by the raw ffmpeg args."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((io (cmacs-transcode--io 'host "/media/a.mp4" "/out/a.mkv"))
         (cmd (cmacs-transcode--command 'host 'ffmpeg io nil '("-i" "x" "y"))))
    (should (stringp (car cmd)))
    (should (equal (cdr cmd) '("-i" "x" "y")))))

(ert-deftest cmacs-transcode-test-hw-run-args ()
  "Hwaccel device passthrough args match the requested type."
  (cmacs-transcode-tests--skip-unless-loaded)
  (should (equal (cmacs-transcode--hw-run-args '(vaapi))
                 '("--device=/dev/dri/renderD128:/dev/dri/renderD128")))
  (should (equal (cmacs-transcode--hw-run-args '(vulkan . "intel"))
                 '("--device=/dev/dri:/dev/dri" "-e" "ANV_VIDEO_DECODE=1")))
  (should (equal (cmacs-transcode--hw-run-args '(vulkan . "amd"))
                 '("--device=/dev/dri:/dev/dri" "-e" "RADV_PERFTEST=video_decode")))
  (should (null (cmacs-transcode--hw-run-args '(none)))))

;;; ---------------------------------------------------------------------
;;; Auto-quality + backend resolution
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcode-test-auto-quality ()
  "Auto-quality maps widths to CRF (GPU adds +2)."
  (cmacs-transcode-tests--skip-unless-loaded)
  (should (= (cmacs-transcode--auto-quality 3840 nil) 28))
  (should (= (cmacs-transcode--auto-quality 1921 nil) 28))
  (should (= (cmacs-transcode--auto-quality 1920 nil) 26)) ; > 1280
  (should (= (cmacs-transcode--auto-quality 1500 nil) 26))
  (should (= (cmacs-transcode--auto-quality 1280 nil) 24)) ; not > 1280
  (should (= (cmacs-transcode--auto-quality nil nil) 24))
  (should (= (cmacs-transcode--auto-quality 1000 t) 26))) ; base 24 +2

(ert-deftest cmacs-transcode-test-env-runtime ()
  "The container-runtime env override is read as a symbol."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((process-environment
         (cons "CMACS_TRANSCODE_CONTAINER_RUNTIME=docker" process-environment)))
    (should (eq (cmacs-transcode--env-runtime) 'docker)))
  (let ((process-environment
         (cons "CMACS_TRANSCODE_CONTAINER_RUNTIME=" process-environment)))
    (should (null (cmacs-transcode--env-runtime)))))

(ert-deftest cmacs-transcode-test-resolve-range ()
  "Backend resolution returns a known backend or nil."
  (cmacs-transcode-tests--skip-unless-loaded)
  (should (memq (cmacs-transcode--resolve t) '(nil podman docker host))))

(ert-deftest cmacs-transcode-test-color-overridden-p ()
  "`cmacs-transcode--color-overridden-p' detects any override."
  (cmacs-transcode-tests--skip-unless-loaded)
  (should-not (cmacs-transcode--color-overridden-p '(:preserve-color t)))
  (should (cmacs-transcode--color-overridden-p '(:color-trc "bt709")))
  (should (cmacs-transcode--color-overridden-p '(:color-range "pc"))))

;;; ---------------------------------------------------------------------
;;; Output filename + process filter (needs a session buffer)
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcode-test-output-for ()
  "Output paths use the session output dir and format extension."
  (cmacs-transcode-tests--skip-unless-loaded)
  (with-temp-buffer
    (setq-local cmacs-transcode--kind 'video)
    (setq-local cmacs-transcode--options '(:format "mkv" :output-dir "/tmp/tc-out"))
    (should (equal (cmacs-transcode--output-for "/in/movie.mp4")
                   "/tmp/tc-out/movie.mkv"))
    (should (equal (cmacs-transcode--output-for "/in/movie.mp4" "season1")
                   "/tmp/tc-out/season1/movie.mkv")))
  (with-temp-buffer
    (setq-local cmacs-transcode--kind 'audio)
    (setq-local cmacs-transcode--options '(:audio-format "vorbis" :output-dir "/tmp/tc-out"))
    (should (equal (cmacs-transcode--output-for "/in/song.wav")
                   "/tmp/tc-out/song.ogg"))))

(ert-deftest cmacs-transcode-test-recursive-seed ()
  "`cmacs-transcode-recursive' seeds :recursive for both kinds; the obsolete
audio-only var still enables audio for backward compatibility."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((cmacs-transcode-recursive t))
    (should (plist-get (cmacs-transcode--default-options 'video) :recursive))
    (should (plist-get (cmacs-transcode--default-options 'audio) :recursive)))
  (let ((cmacs-transcode-recursive nil)
        (cmacs-transcode-audio-recursive t))
    (should-not (plist-get (cmacs-transcode--default-options 'video) :recursive))
    (should (plist-get (cmacs-transcode--default-options 'audio) :recursive))))

(ert-deftest cmacs-transcode-test-expand-recursive-mirror ()
  "Recursive expansion preserves each file's subdir, and `--output-for'
mirrors it under the output directory (the album/season use case)."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((root (make-temp-file "cmacs-tc-rec" t))
         (a1 (expand-file-name "album_01" root))
         (a2 (expand-file-name "album_02" root)))
    (unwind-protect
        (progn
          (make-directory a1)
          (make-directory a2)
          (with-temp-file (expand-file-name "01-song.flac" a1) (insert "x"))
          (with-temp-file (expand-file-name "01-song.flac" a2) (insert "x"))
          (with-temp-buffer
            (setq-local cmacs-transcode--kind 'audio)
            (setq-local cmacs-transcode--options
                        '(:audio-format "mp3" :output-dir "/tmp/tc-out"))
            (let* ((entries (cmacs-transcode--expand-input root t))
                   (subs (sort (mapcar #'cdr entries) #'string<)))
              (should (= (length entries) 2))
              (should (equal subs '("album_01" "album_02")))
              (dolist (e entries)
                (should (equal (cmacs-transcode--output-for (car e) (cdr e))
                               (expand-file-name (concat (cdr e) "/01-song.mp3")
                                                 "/tmp/tc-out/"))))
              ;; Non-recursive add of the same root yields nothing (no direct files).
              (should-not (cmacs-transcode--expand-input root nil)))))
      (delete-directory root t))))

(ert-deftest cmacs-transcode-test-empty-add-hint ()
  "Adding a directory that matches nothing diagnoses kind/recursion."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let* ((root (make-temp-file "cmacs-tc-hint" t))
         (disc (expand-file-name "Album/Disc1" root)))
    (unwind-protect
        (progn
          (make-directory disc t)
          (with-temp-file (expand-file-name "01-song.flac" disc) (insert "x"))
          ;; Video session, recursive add: nothing matches, but audio files exist.
          (with-temp-buffer
            (setq-local cmacs-transcode--kind 'video)
            (setq-local cmacs-transcode--options '(:audio-format "mp3"))
            (let ((hint (cmacs-transcode--empty-add-hint root t nil)))
              (should (string-match-p "no video files" hint))
              (should (string-match-p "switch to audio" hint))))
          ;; Audio session, non-recursive add: files are nested, so hint recursion.
          (with-temp-buffer
            (setq-local cmacs-transcode--kind 'audio)
            (setq-local cmacs-transcode--options '(:audio-format "mp3"))
            (let ((hint (cmacs-transcode--empty-add-hint root nil nil)))
              (should (string-match-p "no audio files" hint))
              (should (string-match-p "recurse" hint)))))
      (delete-directory root t))))

(ert-deftest cmacs-transcode-test-toggle-recursive ()
  "`cmacs-transcode-toggle-recursive' flips the session :recursive option."
  (cmacs-transcode-tests--skip-unless-loaded)
  (with-temp-buffer
    (cmacs-transcode-mode)
    (should-not (plist-get cmacs-transcode--options :recursive))
    (cmacs-transcode-toggle-recursive)
    (should (plist-get cmacs-transcode--options :recursive))
    (cmacs-transcode-toggle-recursive)
    (should-not (plist-get cmacs-transcode--options :recursive))))

(ert-deftest cmacs-transcode-test-filter-status ()
  "process-missing/existing filters classify jobs by output existence."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((existing (make-temp-file "cmacs-tc-existing"))
        (missing "/tmp/cmacs-tc-does-not-exist.mkv"))
    (unwind-protect
        (with-temp-buffer
          (setq-local cmacs-transcode--kind 'video)
          ;; No filter: everything queued.
          (setq-local cmacs-transcode--options '(:process-filter nil))
          (should (eq (cmacs-transcode--filter-status existing) 'queued))
          (should (eq (cmacs-transcode--filter-status missing) 'queued))
          ;; Missing-only: skip files whose output already exists.
          (setq-local cmacs-transcode--options '(:process-filter missing))
          (should (eq (cmacs-transcode--filter-status existing) 'skipped))
          (should (eq (cmacs-transcode--filter-status missing) 'queued))
          ;; Existing-only: skip files whose output is absent.
          (setq-local cmacs-transcode--options '(:process-filter existing))
          (should (eq (cmacs-transcode--filter-status existing) 'queued))
          (should (eq (cmacs-transcode--filter-status missing) 'skipped)))
      (ignore-errors (delete-file existing)))))

;;; ---------------------------------------------------------------------
;;; TRAMP / remote execution helpers
;;; ---------------------------------------------------------------------

(ert-deftest cmacs-transcode-test-io-strips-tramp ()
  "`--io' strips the TRAMP prefix from command + container-mount paths."
  (cmacs-transcode-tests--skip-unless-loaded)
  (let ((h (cmacs-transcode--io 'host "/ssh:box:/a/in.mp4" "/ssh:box:/a/out.mkv")))
    (should (equal (plist-get h :in) "/a/in.mp4"))
    (should (equal (plist-get h :out) "/a/out.mkv"))
    (should (equal (plist-get h :in-dir) "/a/"))
    (should (plist-get h :same)))
  (let ((c (cmacs-transcode--io 'podman "/ssh:box:/a/in.mp4" "/ssh:box:/b/out.mkv")))
    (should (equal (plist-get c :in) "/input/in.mp4"))
    (should (equal (plist-get c :out) "/output/out.mkv"))
    (should (equal (plist-get c :in-dir) "/a/"))
    (should (equal (plist-get c :out-dir) "/b/"))
    (should-not (plist-get c :same))))

(ert-deftest cmacs-transcode-test-exec-dir ()
  "`--exec-dir' resolves the execution host from MODE x input remoteness."
  (cmacs-transcode-tests--skip-unless-loaded)
  (should (null (cmacs-transcode--exec-dir "/home/u/a.mp4" 'auto)))
  (should (null (cmacs-transcode--exec-dir "/home/u/a.mp4" 'local)))
  (should (null (cmacs-transcode--exec-dir "/ssh:box:/a/f.mp4" 'local)))
  (should-error (cmacs-transcode--exec-dir "/home/u/a.mp4" 'remote) :type 'user-error)
  (dolist (mode '(auto remote))
    (let ((d (cmacs-transcode--exec-dir "/ssh:box:/a/f.mp4" mode)))
      (should (equal (file-remote-p d 'method) "ssh"))
      (should (equal (file-remote-p d 'host) "box"))
      (should (equal (file-remote-p d 'localname) "/a/")))))

(ert-deftest cmacs-transcode-test-stage-in-p ()
  "`--stage-in-p' is true only for a remote input under `local' execution."
  (cmacs-transcode-tests--skip-unless-loaded)
  (should (cmacs-transcode--stage-in-p "/ssh:box:/a/f.mp4" 'local))
  (should-not (cmacs-transcode--stage-in-p "/ssh:box:/a/f.mp4" 'auto))
  (should-not (cmacs-transcode--stage-in-p "/home/u/f.mp4" 'local)))

;;; ---------------------------------------------------------------------
;;; No output is written over another input's
;;; ---------------------------------------------------------------------

(defmacro cmacs-transcode-tests--with-queue (dir options &rest body)
  "Run BODY in a queue buffer with OPTIONS and DIR bound to a temp directory."
  (declare (indent 2))
  `(let ((,dir (file-name-as-directory
                (file-truename (make-temp-file "cmacs-transcode-" t))))
         (cmacs-transcode--written (make-hash-table :test #'equal)))
     (unwind-protect
         (with-temp-buffer
           (cmacs-transcode-mode)
           (setq cmacs-transcode--options
                 (append (list ,@options) cmacs-transcode--options))
           ,@body)
       (delete-directory ,dir t))))

(defun cmacs-transcode-tests--touch (&rest files)
  "Create FILES and return them."
  (dolist (f files) (make-directory (file-name-directory f) t)
          (write-region "x" nil f nil 'silent))
  files)

(defun cmacs-transcode-tests--outputs ()
  "The base names of the queue's outputs, in order."
  (mapcar (lambda (j) (file-name-nondirectory (cmacs-transcode-job-output j)))
          cmacs-transcode--jobs))

(ert-deftest cmacs-transcode-test-outputs-are-distinct ()
  "Inputs that want one output each get their own, also when options change."
  (cmacs-transcode-tests--skip-unless-loaded)
  (cmacs-transcode-tests--with-queue
      dir (:output-dir (concat dir "out") :format "mkv" :overwrite t
                       :process-filter nil)
    (let ((ins (list (concat dir "x/talk.mov") (concat dir "x/talk.mp4")
                     (concat dir "y/talk.mp4") (concat dir "z/talk.mp4")))
          (want '("talk.mkv" "talk.mp4.mkv" "talk.mp4-2.mkv" "talk.mp4-3.mkv")))
      (mapc #'cmacs-transcode--enqueue-file ins)
      (should (equal (cmacs-transcode-tests--outputs) want))
      (cmacs-transcode--recompute-outputs)
      (should (equal (cmacs-transcode-tests--outputs) want))
      (setq cmacs-transcode--options
            (append '(:format "mp4") cmacs-transcode--options))
      ;; One that already runs keeps its name, and nobody else gets it.
      (setf (cmacs-transcode-job-status (car (last cmacs-transcode--jobs)))
            'running)
      (setf (cmacs-transcode-job-output (car (last cmacs-transcode--jobs)))
            (concat dir "out/talk.mp4"))
      (cmacs-transcode--recompute-outputs)
      (let ((outs (cmacs-transcode-tests--outputs)))
        (should (equal (car (last outs)) "talk.mp4"))
        (should (= 4 (length (delete-dups (copy-sequence outs)))))))))

(ert-deftest cmacs-transcode-test-output-is-never-an-input ()
  "No job writes over a queued input, whichever was queued first."
  (cmacs-transcode-tests--skip-unless-loaded)
  (dolist (order '(("a.mov" "a.mkv") ("a.mkv" "a.mov")))
    (cmacs-transcode-tests--with-queue
        dir (:output-dir nil :format "mkv" :overwrite t :process-filter nil)
      (setq cmacs-transcode--options
            (append (list :output-dir dir) cmacs-transcode--options))
      (dolist (f order) (cmacs-transcode--enqueue-file (concat dir f)))
      (let ((ins (mapcar #'cmacs-transcode-job-input cmacs-transcode--jobs))
            (outs (mapcar #'cmacs-transcode-job-output cmacs-transcode--jobs)))
        (should-not (cl-intersection ins outs :test #'equal))
        (should-not (equal (car outs) (cadr outs)))))))

(ert-deftest cmacs-transcode-test-existing-output-of-another-input ()
  "A result made earlier from another input keeps its file."
  (cmacs-transcode-tests--skip-unless-loaded)
  (cmacs-transcode-tests--with-queue
      dir (:output-dir (concat dir "out") :format "mkv" :overwrite t
                       :process-filter nil)
    (let ((a (concat dir "x/talk.mov")) (b (concat dir "y/talk.mov")))
      (cmacs-transcode-tests--touch (concat dir "out/talk.mkv"))
      (cmacs-transcode--record-output (concat dir "out/talk.mkv") a)
      (cmacs-transcode--enqueue-file b)
      (cmacs-transcode--enqueue-file a)
      ;; Its own input may make it again.
      (should (equal (cmacs-transcode-tests--outputs)
                     '("talk.mov.mkv" "talk.mkv")))
      (should-not (cmacs-transcode--unknown-outputs)))))

(ert-deftest cmacs-transcode-test-start-asks-before-replacing ()
  "Files this session did not make are replaced only after a yes."
  (cmacs-transcode-tests--skip-unless-loaded)
  (cmacs-transcode-tests--with-queue
      dir (:output-dir (concat dir "out") :format "mkv" :overwrite t
                       :process-filter nil)
    (let (asked ran (answer nil))
      (cmacs-transcode-tests--touch (concat dir "out/talk.mkv"))
      (cmacs-transcode--enqueue-file (concat dir "talk.mov"))
      (cl-letf (((symbol-function 'yes-or-no-p)
                 (lambda (p) (push p asked) answer))
                ((symbol-function 'cmacs-transcode--resolve) (lambda () 'host))
                ((symbol-function 'cmacs-transcode--run)
                 (lambda (_) (setq ran t))))
        (should-error (call-interactively #'cmacs-transcode-start)
                      :type 'user-error)
        (should (string-search "talk.mkv" (car asked)))
        (should-not ran)
        (setq answer t)
        (call-interactively #'cmacs-transcode-start)
        (should ran)
        ;; A program that starts the queue is never asked.
        (setq asked nil ran nil)
        (cmacs-transcode-start)
        (should ran)
        (should-not asked)
        ;; Nothing to replace, nothing to ask.
        (delete-file (concat dir "out/talk.mkv"))
        (call-interactively #'cmacs-transcode-start)
        (should-not asked)))))

;;;; The pool

(defmacro cmacs-transcode-tests--with-pool (n parallel &rest body)
  "Run BODY in a session of N jobs, PARALLEL at once, with a sleeping ffmpeg.
Binds `dir' and `jobs'.  The command is a shell that writes half a file
under the name it is given and then waits for \"go\" to appear in `dir'."
  (declare (indent 2) (debug t))
  `(let* ((dir (file-name-as-directory
                (file-truename (make-temp-file "cmacs-pool" t))))
          (cmacs-transcode--written (make-hash-table :test #'equal))
          (buf (generate-new-buffer " *transcode-pool*")))
     (unwind-protect
         (with-current-buffer buf
           (cmacs-transcode-mode)
           (setq cmacs-transcode--kind 'audio
                 cmacs-transcode--backend 'host
                 cmacs-transcode--options
                 (plist-put (plist-put (cmacs-transcode--default-options 'audio)
                                       :parallel ,parallel)
                            :overwrite t)
                 cmacs-transcode--jobs
                 (cl-loop for i below ,n collect
                          (cmacs-transcode-job-create
                           :input (format "%sin%d.wav" dir i)
                           :output (format "%sout%d.mp3" dir i))))
           (cl-letf (((symbol-function 'cmacs-transcode--session-execution)
                      (lambda () 'local))
                     ((symbol-function 'cmacs-transcode--command)
                      (lambda (_kind _tool io &rest _)
                        (list "/bin/sh" "-c"
                              "echo half > \"$1\"; while [ ! -e \"$2\" ]; \
do sleep 0.05; done; echo whole >> \"$1\""
                              "sh" (plist-get io :out) (concat dir "go"))))
                     ((symbol-function 'message) #'ignore))
             (let ((jobs cmacs-transcode--jobs))
               ,@body)))
       (kill-buffer buf)
       (delete-directory dir t))))

(defun cmacs-transcode-tests--status ()
  "The status of every job of the session."
  (mapcar #'cmacs-transcode-job-status cmacs-transcode--jobs))

(defun cmacs-transcode-tests--until (pred)
  "Wait up to ten seconds for PRED."
  (let ((end (+ (float-time) 10)))
    (while (and (not (funcall pred)) (< (float-time) end))
      (accept-process-output nil 0.05))
    (should (funcall pred))))

(ert-deftest cmacs-transcode-test-pool-counts-what-runs ()
  "Starting again does not run more than was asked for, and `d' removes."
  (cmacs-transcode-tests--skip-unless-loaded)
  (cmacs-transcode-tests--with-pool 4 1
    (cmacs-transcode--run buf)
    (cmacs-transcode--run buf)
    (cmacs-transcode--run buf)
    (should (equal (cmacs-transcode-tests--status)
                   '(running queued queued queued)))
    ;; The next in line is taken out while the first runs.
    (cl-letf (((symbol-function 'cmacs-transcode--job-at-point)
               (lambda () (nth 1 jobs))))
      (cmacs-transcode-remove))
    ;; Raising the number tops the pool up.
    (setq cmacs-transcode--options
          (plist-put cmacs-transcode--options :parallel 2))
    (cmacs-transcode--run buf)
    (should (equal (cmacs-transcode-tests--status) '(running running queued)))
    (write-region "" nil (concat dir "go") nil 'silent)
    (cmacs-transcode-tests--until
     (lambda () (equal (cmacs-transcode-tests--status) '(done done done))))
    (should-not (file-exists-p (concat dir "out1.mp3")))
    (should (file-exists-p (concat dir "out3.mp3")))))

(ert-deftest cmacs-transcode-test-pool-blames-the-right-job ()
  "A job that cannot start fails itself, and the rest go on."
  (cmacs-transcode-tests--skip-unless-loaded)
  (cmacs-transcode-tests--with-pool 3 1
    (write-region "" nil (concat dir "file") nil 'silent)
    (setf (cmacs-transcode-job-output (nth 1 jobs))
          (concat dir "file/below/x.mp3"))
    (write-region "" nil (concat dir "go") nil 'silent)
    (cmacs-transcode--run buf)
    (cmacs-transcode-tests--until
     (lambda () (equal (cmacs-transcode-tests--status) '(done failed done))))))

(ert-deftest cmacs-transcode-test-half-a-file-has-no-name ()
  "A killed job leaves neither half an output nor the old one spoiled."
  (cmacs-transcode-tests--skip-unless-loaded)
  (cmacs-transcode-tests--with-pool 2 2
    (write-region "old" nil (concat dir "out1.mp3") nil 'silent)
    (cmacs-transcode--run buf)
    (cmacs-transcode-tests--until
     (lambda () (= 2 (length (directory-files dir nil "\\`\\.cmacs-transcode")))))
    (should-not (file-exists-p (concat dir "out0.mp3")))
    (dolist (j jobs)
      (cl-letf (((symbol-function 'cmacs-transcode--job-at-point)
                 (lambda () j)))
        (cmacs-transcode-kill)))
    (cmacs-transcode-tests--until
     (lambda () (equal (cmacs-transcode-tests--status) '(failed failed))))
    (should-not (file-exists-p (concat dir "out0.mp3")))
    (should (equal (with-temp-buffer
                     (insert-file-contents (concat dir "out1.mp3"))
                     (buffer-string))
                   "old"))
    (should-not (directory-files dir nil "\\`\\.cmacs-transcode"))
    ;; And it is still somebody else's file, to be asked about.
    (should (cmacs-transcode--unknown-file-p (concat dir "out1.mp3")))))

(provide 'cmacs-transcode-tests)
;;; cmacs-transcode-tests.el ends here
