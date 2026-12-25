;;; cmacs-libregnum-still.el --- Path-traced pictures of levels  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Photoreal stills of libregnum levels, made on the CPU by following
;; light paths (LrgPathTracer).  No window and no GPU are used.
;;
;;   M-x cmacs-libregnum-render-still       a .rlevel file to a PNG
;;   M-x cmacs-libregnum-still-wallpaper    the same, as the wallpaper
;;   M-x cmacs-libregnum-still-cancel       stop it
;;
;; and of CAD parts in cmacs-cad-render.el, on top of the same functions.
;;
;; A picture takes from seconds to many minutes, so each is made by a
;; child process: this Emacs in batch mode, at low priority, on half of the
;; cores unless told otherwise.  The mode line shows how far it is.  The
;; picture appears under its name only when it is complete.
;;
;; A level may name compiled scripts, which building it would load.  Such
;; a level is refused unless `cmacs-libregnum-still-allow-native' is set.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function cmacs-libregnum-still--render
                  "cmacs-libregnum-still-defuns.c" (spec))
(declare-function cmacs-cad-set-source "cmacs-cad-defuns.c" (path source))
(declare-function cmacs-cad-eval "cmacs-cad-defuns.c" (path &optional params))
(declare-function cmacs-cad-code-ensure "cmacs-cad"
                  (path source &optional ask origin))
(declare-function cmacs-cad-code-ensure-file "cmacs-cad" (path &optional ask))
(declare-function gowl-set-wallpaper "cmacs-gowl.c" (image-path &optional mode))
(declare-function gowl-running-p "cmacs-gowl.c" ())
(declare-function gowl-list-monitors "cmacs-gowl.c" ())
(declare-function gowl-monitor-info "cmacs-gowl.c" (monitor))

(defgroup cmacs-libregnum-still nil
  "Path-traced still pictures."
  :group 'cmacs
  :prefix "cmacs-libregnum-still-")

(defcustom cmacs-libregnum-still-size '(1920 . 1080)
  "Width and height of a still, in pixels."
  :type '(cons integer integer))

(defcustom cmacs-libregnum-still-samples 128
  "Light paths per pixel.  Noise falls with the square root of this."
  :type 'integer)

(defcustom cmacs-libregnum-still-time-limit 600
  "Seconds after which a still is finished with the samples it has.
0 means no limit.  Reading the level and removing the noise come on top."
  :type 'natnum)

(defcustom cmacs-libregnum-still-threads nil
  "How many processor threads a still may use; nil for half of them."
  :type '(choice (const :tag "Half of them" nil) integer))

(defcustom cmacs-libregnum-still-allow-native nil
  "Whether a still may be made of a level that names compiled scripts.
Building such a level loads and runs that code with all of your rights,
in the child process.  Other scripts are never run for a still."
  :type 'boolean)

(defcustom cmacs-libregnum-still-directory
  (expand-file-name "cmacs/stills" (or (getenv "XDG_CACHE_HOME") "~/.cache"))
  "Where stills go that were not given a name, such as wallpapers."
  :type 'directory)

(defconst cmacs-libregnum-still-skies '("clear" "cloudy" "overcast" "sunset")
  "Skies a still can put over a level.")

(defconst cmacs-libregnum-still-sceneries
  '("none" "forest" "meadow" "mountains" "city" "waterside" "studio")
  "What a still can put around a level.")

(cl-defstruct (cmacs-libregnum-still-job
               (:constructor cmacs-libregnum-still--make-job)
               (:copier nil))
  "One picture being made."
  process output temp spec-file callback (fraction 0.0) (samples 0)
  answer (text "") cancelled)

(defvar cmacs-libregnum-still--job nil "The picture being made, or nil.")
(defvar cmacs-libregnum-still--lighter "" "Its progress for the mode line.")
(put 'cmacs-libregnum-still--lighter 'risky-local-variable t)

(defun cmacs-libregnum-still-available-p ()
  "Non-nil when this cmacs can make stills."
  (fboundp 'cmacs-libregnum-still--render))

(defun cmacs-libregnum-still-running-p ()
  "The job being worked on, or nil."
  (and cmacs-libregnum-still--job
       (process-live-p (cmacs-libregnum-still-job-process
                        cmacs-libregnum-still--job))
       cmacs-libregnum-still--job))

(defun cmacs-libregnum-still--show (text)
  "Put TEXT in the mode line, or take it away when it is empty."
  (setq cmacs-libregnum-still--lighter text)
  (setq global-mode-string
        (if (string-empty-p text)
            (delete 'cmacs-libregnum-still--lighter
                    (if (listp global-mode-string) global-mode-string
                      (list global-mode-string)))
          (cl-adjoin 'cmacs-libregnum-still--lighter
                     (cond ((null global-mode-string) '(""))
                           ((listp global-mode-string) global-mode-string)
                           (t (list global-mode-string))))))
  (force-mode-line-update t))

(defun cmacs-libregnum-still--filter (job text)
  "Take what the child of JOB printed, TEXT."
  (let ((all (concat (cmacs-libregnum-still-job-text job) text)))
    (while (string-match "\n" all)
      (let ((line (substring all 0 (match-beginning 0))))
        (setq all (substring all (match-end 0)))
        (cond
         ((string-match "\\`cmacs-still: progress \\([0-9.]+\\) \\([0-9]+\\)\\'"
                        line)
          (setf (cmacs-libregnum-still-job-fraction job)
                (string-to-number (match-string 1 line))
                (cmacs-libregnum-still-job-samples job)
                (string-to-number (match-string 2 line)))
          (cmacs-libregnum-still--show
           (format " still:%d%%"
                   (round (* 100 (cmacs-libregnum-still-job-fraction job))))))
         ((string-prefix-p "cmacs-still: answer " line)
          (setf (cmacs-libregnum-still-job-answer job)
                (ignore-errors
                  (read (substring line (length "cmacs-still: answer ")))))))))
    (setf (cmacs-libregnum-still-job-text job) all)))

(defun cmacs-libregnum-still--finish (job)
  "The child of JOB ended: name the picture or say why there is none."
  (let* ((process (cmacs-libregnum-still-job-process job))
         (temp (cmacs-libregnum-still-job-temp job))
         (answer (cmacs-libregnum-still-job-answer job))
         (error
          (cond ((cmacs-libregnum-still-job-cancelled job) "cancelled")
                ((plist-get answer :error))
                ((null answer)
                 (format "the renderer ended (%s %d)" (process-status process)
                         (process-exit-status process)))
                ((not (file-exists-p temp)) "there is no picture"))))
    (setq cmacs-libregnum-still--job nil)
    (cmacs-libregnum-still--show "")
    (unless error
      (condition-case err
          (progn (set-file-modes temp (logand #o666 (default-file-modes)))
                 (rename-file temp (cmacs-libregnum-still-job-output job) t))
        (error (setq error (error-message-string err)))))
    (dolist (f (list temp (cmacs-libregnum-still-job-spec-file job)))
      (when (file-exists-p f) (delete-file f)))
    (funcall (cmacs-libregnum-still-job-callback job)
             (if error (list :error error)
               (append (list :file (cmacs-libregnum-still-job-output job))
                       answer)))))

(defun cmacs-libregnum-still-start (spec output callback)
  "Make the picture SPEC describes, as the file OUTPUT; return the job.
SPEC is a plist: :level FILE, or :cad FILE with the keys of
cmacs-cad-render.el, and any of :width, :height, :samples, :time-limit,
:threads, :exposure, :camera, :position, :target, :fov, :hour, :sky,
:scenery.  CALLBACK gets (:file OUTPUT :samples N :seconds S :triangles N
:left-out LINES) or (:error MESSAGE).  A file OUTPUT is replaced when the
picture is complete.  One picture is made at a time."
  (unless (cmacs-libregnum-still-available-p)
    (user-error "This cmacs was built without libregnum"))
  (when (cmacs-libregnum-still-running-p)
    (user-error "A still is being made already (M-x cmacs-libregnum-still-cancel)"))
  (setq output (expand-file-name output))
  (unless (string-match-p "\\.png\\'" output)
    (user-error "A still is a .png file"))
  (make-directory (file-name-directory output) t)
  (let* ((width (or (plist-get spec :width) (car cmacs-libregnum-still-size)))
         (height (or (plist-get spec :height) (cdr cmacs-libregnum-still-size)))
         (temp (make-temp-file (expand-file-name
                                ".cmacs-still-" (file-name-directory output))
                               nil ".png"))
         (job-file (make-temp-file "cmacs-still-" nil ".eld"))
         (whole (append
                 (list :output temp :width width :height height
                       :samples (or (plist-get spec :samples)
                                    cmacs-libregnum-still-samples)
                       :time-limit (or (plist-get spec :time-limit)
                                       cmacs-libregnum-still-time-limit)
                       :threads (or (plist-get spec :threads)
                                    cmacs-libregnum-still-threads
                                    (max 1 (/ (num-processors) 2))))
                 spec))
         (job (cmacs-libregnum-still--make-job
               :output output :temp temp :spec-file job-file
               :callback callback))
         ;; No display: nothing here may open a window, whatever a level's
         ;; code tries.
         (process-environment
          (append '("DISPLAY" "WAYLAND_DISPLAY" "WAYLAND_SOCKET")
                  process-environment))
         (default-directory (file-name-directory output))
         (started nil))
    (unwind-protect
        (progn
          (with-temp-file job-file
            (let ((print-length nil) (print-level nil) (print-circle nil)
                  (coding-system-for-write 'utf-8-emacs-unix))
              (prin1 whole (current-buffer))))
          (setf (cmacs-libregnum-still-job-process job)
                (make-process
                 :name "cmacs-still" :noquery t :connection-type 'pipe
                 :coding 'utf-8-unix
                 :command (list (expand-file-name invocation-name
                                                  invocation-directory)
                                "-Q" "--batch"
                                "-L" (file-name-directory
                                      (locate-library "cmacs-libregnum-still"))
                                "-l" "cmacs-libregnum-still"
                                "-f" "cmacs-libregnum-still--child" job-file)
                 :stderr (get-buffer-create " *cmacs-still*")
                 :filter (lambda (_p text)
                           (cmacs-libregnum-still--filter job text))
                 :sentinel (lambda (p _event)
                             (unless (process-live-p p)
                               (cmacs-libregnum-still--finish job)))))
          (setq started t
                cmacs-libregnum-still--job job)
          (cmacs-libregnum-still--show " still:0%"))
      (unless started
        (dolist (f (list temp job-file))
          (when (file-exists-p f) (delete-file f)))))
    job))

(defun cmacs-libregnum-still-cancel ()
  "Stop the still that is being made.  No picture is left."
  (interactive)
  (let ((job (cmacs-libregnum-still-running-p)))
    (unless job (user-error "No still is being made"))
    (setf (cmacs-libregnum-still-job-cancelled job) t)
    (delete-process (cmacs-libregnum-still-job-process job))))

;;;; The child

(defun cmacs-libregnum-still--child ()
  "Make the picture the job file on the command line describes, and exit.
This runs in the batch Emacs `cmacs-libregnum-still-start' started."
  (let* ((file (pop command-line-args-left))
         (spec (with-temp-buffer
                 (let ((coding-system-for-read 'utf-8-emacs-unix))
                   (insert-file-contents file))
                 (read (current-buffer))))
         (answer
          (condition-case err
              (progn
                (when (plist-get spec :cad)
                  (cmacs-libregnum-still--child-eval spec))
                (cmacs-libregnum-still--render spec))
            (error (list :error (error-message-string err))))))
    ;; Batch `princ' writes to standard output, as the renderer does.
    (princ (format "cmacs-still: answer %s\n"
                   (let ((print-escape-newlines t))
                     (prin1-to-string answer))))
    (kill-emacs (if (plist-get answer :error) 1 0))))

(defun cmacs-libregnum-still--child-eval (spec)
  "Evaluate the CAD part SPEC names, so that its solids can be rendered.
The gate for .ccad parts holds here too: this process knows only what you
let run before, and nobody is here to ask."
  (require 'cmacs-cad)
  (let ((path (plist-get spec :cad))
        (source (plist-get spec :source)))
    (unless (if source (cmacs-cad-code-ensure path source)
              (cmacs-cad-code-ensure-file path))
      (error "This .ccad part is C you have not let run: evaluate it first"))
    (when source (cmacs-cad-set-source path source))
    (cmacs-cad-eval path (plist-get spec :params))))

;;;; Commands

(defun cmacs-libregnum-still-report (answer)
  "One line about the finished still ANSWER."
  (if (plist-get answer :error)
      (format "Still: %s" (plist-get answer :error))
    (concat (format "%s: %d samples in %.0f s"
                    (abbreviate-file-name (plist-get answer :file))
                    (plist-get answer :samples) (plist-get answer :seconds))
            (when-let* ((missing (plist-get answer :left-out)))
              (format "; not shown: %s" (string-join missing "; "))))))

(defun cmacs-libregnum-still--done (answer)
  "Say how the still ended, ANSWER, and show the picture."
  (message "%s" (cmacs-libregnum-still-report answer))
  (when (and (plist-get answer :file) (display-images-p))
    (display-buffer (find-file-noselect (plist-get answer :file)))))

(defun cmacs-libregnum-still--read-options ()
  "Ask for the hour, the size and the samples; return them as a plist."
  (let ((hour (read-string "Hour of the day, 0-24 (empty: as in the level): "))
        (size (read-string "Size: " (format "%dx%d"
                                            (car cmacs-libregnum-still-size)
                                            (cdr cmacs-libregnum-still-size))))
        (samples (read-number "Samples per pixel: "
                              cmacs-libregnum-still-samples)))
    (append (unless (string-empty-p hour)
              (list :hour (string-to-number hour)))
            (when (string-match "\\`\\([0-9]+\\)x\\([0-9]+\\)\\'" size)
              (list :width (string-to-number (match-string 1 size))
                    :height (string-to-number (match-string 2 size))))
            (list :samples samples))))

;;;###autoload
(defun cmacs-libregnum-render-still (level output &optional options)
  "Make a photoreal picture of the .rlevel file LEVEL in the PNG OUTPUT.
It is path-traced on the CPU by a child process; the mode line shows how
far it is and `cmacs-libregnum-still-cancel' stops it.  The camera is the
level's active one.  Interactively a prefix argument asks for the hour of
the day, the size and the number of samples.  OPTIONS is a plist as for
`cmacs-libregnum-still-start'."
  (interactive
   (let* ((level (read-file-name "Level: " nil nil t nil
                                 (lambda (f) (or (file-directory-p f)
                                                 (string-suffix-p ".rlevel" f)))))
          (output (read-file-name
                   "Picture: " nil nil nil
                   (concat (file-name-base level) ".png"))))
     (when (and (file-exists-p output)
                (not (y-or-n-p (format "Replace %s? " output))))
       (user-error "Not replaced"))
     (list level output
           (and current-prefix-arg (cmacs-libregnum-still--read-options)))))
  (cmacs-libregnum-still-start
   (append options (list :level (expand-file-name level)
                         :allow-native cmacs-libregnum-still-allow-native))
   output #'cmacs-libregnum-still--done)
  (message "Rendering %s; the mode line shows how far it is"
           (file-name-nondirectory output)))

(defun cmacs-libregnum-still--gowl-p ()
  "Non-nil when this Emacs runs the compositor."
  (and (fboundp 'gowl-set-wallpaper) (fboundp 'gowl-running-p)
       (gowl-running-p)))

(defun cmacs-libregnum-still--screen-size ()
  "The size of the largest screen as (WIDTH . HEIGHT)."
  (let ((best nil))
    (dolist (m (and (cmacs-libregnum-still--gowl-p)
                    (fboundp 'gowl-list-monitors) (gowl-list-monitors)))
      (let* ((info (ignore-errors (gowl-monitor-info m)))
             ;; The mode is in device pixels; the geometry, in layout
             ;; units, says which way round the screen stands.
             (mode (alist-get 'current-mode info))
             (geometry (alist-get 'geometry info))
             (turned (and mode geometry
                          (not (eq (> (nth 0 mode) (nth 1 mode))
                                   (> (nth 2 geometry) (nth 3 geometry))))))
             (w (nth (if turned 1 0) mode))
             (h (nth (if turned 0 1) mode)))
        (when (and (integerp w) (integerp h) (> w 0) (> h 0)
                   (or (null best) (> (* w h) (* (car best) (cdr best)))))
          (setq best (cons w h)))))
    (or best cmacs-libregnum-still-size)))

;;;###autoload
(defun cmacs-libregnum-still-wallpaper (level &optional options)
  "Make a photoreal picture of the .rlevel file LEVEL the wallpaper.
The picture has the size of the largest screen and is kept in
`cmacs-libregnum-still-directory'.  With a prefix argument ask for the
hour of the day, the size and the samples.  OPTIONS is as for
`cmacs-libregnum-still-start'."
  (interactive
   (list (read-file-name "Level: " nil nil t nil
                         (lambda (f) (or (file-directory-p f)
                                         (string-suffix-p ".rlevel" f))))
         (and current-prefix-arg (cmacs-libregnum-still--read-options))))
  (unless (cmacs-libregnum-still--gowl-p)
    (user-error "The wallpaper needs the gowl compositor (emacs --gowl)"))
  (let ((size (cmacs-libregnum-still--screen-size)))
    (cmacs-libregnum-still-start
     (append options
             (list :width (car size) :height (cdr size)
                   :level (expand-file-name level)
                   :allow-native cmacs-libregnum-still-allow-native))
     ;; A name of its own each time: the wallpaper module keeps pictures
     ;; by name.
     (expand-file-name (format "%s-%s.png" (file-name-base level)
                               (format-time-string "%Y%m%dT%H%M%S"))
                       cmacs-libregnum-still-directory)
     (lambda (answer)
       (message "%s" (cmacs-libregnum-still-report answer))
       (when (and (plist-get answer :file) (cmacs-libregnum-still--gowl-p))
         (gowl-set-wallpaper (plist-get answer :file) "fill"))))))

(provide 'cmacs-libregnum-still)

;;; cmacs-libregnum-still.el ends here
