;;; cmacs-whisper-tests.el --- ERT for cmacs-whisper  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Most tests skip unless a whisper model file is present locally.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(when (cmacs-feature-p 'whisper)
  (require 'cmacs-whisper))

;; Capture this file's directory at LOAD time: `load-file-name' is nil while
;; ERT runs the test, so computing it then yields (file-name-directory nil).
(defconst cmacs-whisper-tests--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Directory of this test file, for locating fixtures.")

(ert-deftest cmacs-whisper--supported ()
  (skip-unless (fboundp 'cmacs-whisper-supported-p))
  (should (cmacs-whisper-supported-p)))

(ert-deftest cmacs-whisper--system-info ()
  (skip-unless (cmacs-feature-p 'whisper))
  (should (eq t (cmacs-whisper-print-system-info))))

(ert-deftest cmacs-whisper--transcribe-fixture ()
  "Transcribe the JFK 5s fixture if both model and WAV are present."
  (skip-unless (cmacs-feature-p 'whisper))
  (let ((model (cmacs-whisper-model-path))
        (wav   (expand-file-name "fixtures/whisper-jfk-5s.wav"
                                 cmacs-whisper-tests--dir)))
    (skip-unless (and (file-exists-p model) (file-exists-p wav)))
    (let* ((res (cmacs-whisper-transcribe-file model wav "en"))
           (text (cdr (assq :text res))))
      (should (stringp text))
      (should (> (length text) 0)))))

;;; CPU portability (venture #274)
;;
;; The image is installed on every generation of x86_64 and on aarch64.
;; ggml used to be linked in, compiled -march=native for the builder,
;; and SIGILLed on any CPU without the builder's extensions.  It is now
;; shared, with one libggml-cpu-<level>.so per instruction level chosen
;; at run time.  These run in a CHILD Emacs: the backend load happens
;; once per process, and the failure case must not poison this one.

(defconst cmacs-whisper-tests--root
  (expand-file-name "../../" cmacs-whisper-tests--dir)
  "The source tree this test file belongs to.")

(defun cmacs-whisper-tests--child (form &rest env)
  "Evaluate FORM in a child of this Emacs with ENV added; return its output.
Output is stdout and stderr together, where batch `message' goes."
  (let ((process-environment (append env process-environment)))
    (with-temp-buffer
      (call-process (expand-file-name invocation-name invocation-directory)
                    nil t nil "-Q" "--batch"
                    "--eval" (prin1-to-string form))
      (buffer-string))))

(ert-deftest cmacs-whisper--cpu-backend-loaded ()
  "A ggml CPU backend this CPU can run is found and registered.
`whisper_print_system_info' lists a CPU section only for a registered
CPU backend, so its absence means the dynamic load found nothing."
  (skip-unless (cmacs-feature-p 'whisper))
  (let ((out (cmacs-whisper-tests--child
              '(cmacs-whisper-print-system-info))))
    (should (string-match-p "CPU : " out))
    (should-not (string-match-p "no ggml CPU backend" out))))

(ert-deftest cmacs-whisper--no-backend-is-an-error-not-a-crash ()
  "With no CPU backend to load, a transcription is an error, not an abort.
whisper.cpp asserts on a missing CPU backend; the load check must answer
first.  CMACS_GGML_BACKEND_DIR pointing at an empty directory is the
installed-without-the-variants case."
  (skip-unless (cmacs-feature-p 'whisper))
  ;; The WAV is read before the model is loaded, so it must be real;
  ;; the model need not exist, because the backend check comes first.
  (let* ((wav (expand-file-name "deps/whisper.cpp/samples/jfk.wav"
                                cmacs-whisper-tests--root))
         (empty (progn (skip-unless (file-readable-p wav))
                       (make-temp-file "cmacs-whisper-nobackend" t)))
         (model (expand-file-name "no-such-model.bin" empty)))
    (unwind-protect
        (let ((out (cmacs-whisper-tests--child
                    `(progn
                       (princ (format "%S" (cmacs-whisper-transcribe-file
                                            ,model ,wav "en" 1)))
                       (kill-emacs 0))
                    (concat "CMACS_GGML_BACKEND_DIR=" empty))))
          (should (string-match-p "(:error \\. \"cmacs-whisper: no ggml CPU backend"
                                  out)))
      (delete-directory empty t))))

(ert-deftest cmacs-whisper--build-is-never-native ()
  "The bundled ggml build selects the CPU at run time, never at build time.
A source guard on src/Makefile.in: dropping GGML_BACKEND_DL, or turning
GGML_NATIVE back on, brings back an image that only runs on CPUs like
the one that built it."
  (let ((mk (expand-file-name "src/Makefile.in" cmacs-whisper-tests--root)))
    (skip-unless (file-readable-p mk))
    (with-temp-buffer
      (insert-file-contents mk)
      (let ((args (and (re-search-forward
                        "^CMACS_WHISPER_CMAKE_ARGS = \\(\\(?:.*\\\\\n\\)*.*\\)$" nil t)
                       (match-string 1))))
        (should args)
        (should (string-match-p "-DGGML_NATIVE=OFF" args))
        (should (string-match-p "-DGGML_BACKEND_DL=ON" args))
        (should (string-match-p "-DBUILD_SHARED_LIBS=ON" args))
        (should-not (string-match-p "march\\|-mavx\\|GGML_NATIVE=ON" args)))
      (goto-char (point-min))
      (should (re-search-forward
               "^CMACS_WHISPER_GGML_CPU = -DGGML_CPU_ALL_VARIANTS=ON$" nil t)))))

(ert-deftest cmacs-whisper--shipped-code-is-baseline-isa ()
  "No AVX/AVX-512 (or SVE) in this Emacs or its libraries, outside ggml's
per-level CPU variants and allow-listed runtime-dispatched functions.
Runs admin/cmacs-isa-check.sh, the same check the Containerfile runs
over the staged image."
  (let ((script (expand-file-name "admin/cmacs-isa-check.sh"
                                  cmacs-whisper-tests--root))
        (emacs (expand-file-name invocation-name invocation-directory))
        (libs (expand-file-name "deps/whisper.cpp/build/bin"
                                cmacs-whisper-tests--root)))
    (skip-unless (and (file-executable-p script)
                      (executable-find "bash")
                      (executable-find "objdump")
                      (member (car (split-string system-configuration "-"))
                              '("x86_64" "amd64" "aarch64"))))
    (with-temp-buffer
      (let ((rc (apply #'call-process script nil t nil emacs
                       (and (file-directory-p libs) (list libs)))))
        (should (equal (list rc (buffer-string))
                       (list 0 (buffer-string))))
        (should (string-match-p "clean for the" (buffer-string)))))))

;; What GCC makes of target_clones passes, because its own resolver asks
;; the CPU.  The same code without a resolver must not.
(ert-deftest cmacs-whisper--isa-check-knows-target-clones ()
  "The ISA check lets a `target_clones' version through and nothing else.
libregnum 0.36 compiles its air and liquid solvers that way."
  (let ((script (expand-file-name "admin/cmacs-isa-check.sh"
                                  cmacs-whisper-tests--root))
        (dir (make-temp-file "cmacs-isa-" t)))
    (unwind-protect
        (progn
          (skip-unless (and (file-executable-p script)
                            (executable-find "bash")
                            (executable-find "objdump")
                            (executable-find "gcc")
                            (string-prefix-p "x86_64" system-configuration)))
          (cl-labels ((check (attribute name &optional prototype)
                      (let ((src (expand-file-name (concat name ".c") dir))
                            (out (expand-file-name (concat name ".so") dir)))
                        (write-region
                         (concat (or prototype "")
                                 "__attribute__ ((" attribute ")) void\n"
                                 "add_row (float *a, const float *b, int n)\n"
                                 "{ int i; for (i = 0; i < n; i++) a[i] += b[i]; }\n")
                         nil src nil 'silent)
                        (skip-unless
                         (eq 0 (call-process "gcc" nil nil nil "-O3" "-fPIC"
                                             "-shared" "-o" out src)))
                        (with-temp-buffer
                          (list (call-process script nil t nil out)
                                (buffer-string))))))
            (let ((clones (check "target_clones (\"arch=x86-64-v3\", \"default\")"
                                 "clones"))
                  (bare (check "target (\"avx2\")" "bare"))
                  ;; A name that only looks like a version has no resolver.
                  (fake (check "target (\"avx2\")" "fake"
                               (concat "void add_row (float *, const float *, int)"
                                       " __asm__ (\"add_row.arch_x86_64_v3\");\n"))))
              (should (equal (list 0 (cadr clones)) clones))
              (should (equal (car bare) 1))
              (should (string-match-p "add_row" (cadr bare)))
              (should (equal (car fake) 1))
              (should (string-match-p "add_row\\.arch" (cadr fake))))))
      (delete-directory dir t))))

(defun cmacs-whisper-tests--wav (file rate channels seconds)
  "Write FILE: a 400 Hz square wave at RATE with CHANNELS, SECONDS long."
  (let* ((n (round (* rate seconds)))
         (le (lambda (v n) (apply #'unibyte-string
                                  (cl-loop for i below n collect
                                           (logand (ash v (* -8 i)) 255)))))
         (hi (apply #'concat (make-list channels (funcall le 8000 2))))
         (lo (apply #'concat (make-list channels (funcall le -8000 2))))
         (bytes (* n channels 2))
         (coding-system-for-write 'binary))
    (write-region
     (concat "RIFF" (funcall le (+ 36 bytes) 4) "WAVEfmt "
             (funcall le 16 4) (funcall le 1 2) (funcall le channels 2)
             (funcall le rate 4) (funcall le (* rate channels 2) 4)
             (funcall le (* channels 2) 2) (funcall le 16 2)
             "data" (funcall le bytes 4)
             (mapconcat (lambda (i)
                          (if (cl-evenp (floor (* i 800) rate)) hi lo))
                        (number-sequence 0 (1- n)) ""))
     nil file nil 'silent)))

(ert-deftest cmacs-whisper--wav-is-resampled ()
  "A WAV file reaches whisper at 16 kHz mono whatever it was recorded at.
The rate in the header used to be ignored, so 48 kHz speech was heard at
a third of its speed."
  (skip-unless (cmacs-feature-p 'whisper))
  (let ((file (make-temp-file "cmacs-whisper-" nil ".wav")))
    (unwind-protect
        (dolist (case '((16000 1) (48000 1) (44100 2) (8000 1)))
          (cmacs-whisper-tests--wav file (car case) (cadr case) 0.5)
          (let* ((pcm (cmacs-whisper--read-wav file))
                 (n (/ (length pcm) 2))
                 (flips 0) (prev nil))
            (should (<= (abs (- n 8000)) 2))
            ;; 400 Hz still: 800 sign changes a second.
            (dotimes (i n)
              (let ((neg (> (aref pcm (1+ (* 2 i))) 127)))
                (when (and prev (not (eq neg (cdr prev)))) (cl-incf flips))
                (setq prev (cons t neg))))
            (should (<= (abs (- flips 399)) 2))))
      (delete-file file))))

(provide 'cmacs-whisper-tests)

;;; cmacs-whisper-tests.el ends here
