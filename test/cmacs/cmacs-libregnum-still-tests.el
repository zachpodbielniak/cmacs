;;; cmacs-libregnum-still-tests.el --- Path-traced stills  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Tiny pictures through the real child process: a level, a CAD part, a
;; refused level and a cancelled one.  CPU only, so they run headless.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs)
(require 'cmacs-libregnum-still nil t)

(defconst cmacs-still-tests--level "\
type: level
name: still-test
default_view: 3d
nodes:
  - name: Sun
    guid: 7e000000-0000-4000-8000-000000000001
    transform: {location: [0, 5, 0], rotation: [-0.9, 0.6, 0]}
    visual: {kind: light, params: {light_type: directional, cast_shadows: true}}
  - name: Box
    guid: 7e000000-0000-4000-8000-000000000002
    transform: {location: [0, 0.5, 0]}
    visual: {kind: primitive, primitive: cube}
%s"
  "A box in the sun, and room for more.")

(defconst cmacs-still-tests--part "\
(defpart plate
  (difference (box 40 30 8)
              (translate (10 10 -1) (cylinder :r 4 :h 12))))
"
  "A plate with a hole.")

(defmacro cmacs-still-tests--with-dir (dir &rest body)
  "Run BODY with DIR bound to a new directory, removed afterwards."
  (declare (indent 1))
  `(let ((,dir (file-name-as-directory (make-temp-file "cmacs-still" t))))
     (unwind-protect (progn ,@body)
       (when-let* ((job (cmacs-libregnum-still-running-p)))
         (cmacs-libregnum-still-cancel)
         (while (process-live-p (cmacs-libregnum-still-job-process job))
           (accept-process-output nil 0.05)))
       (delete-directory ,dir t))))

(defun cmacs-still-tests--wait (done)
  "Wait until DONE returns non-nil, two minutes at most; return it."
  (let ((deadline (+ (float-time) 120)) got)
    (while (and (not (setq got (funcall done))) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    got))

(defun cmacs-still-tests--render (starter spec output)
  "Call STARTER with SPEC and OUTPUT; return what its callback got."
  (let (answer)
    (funcall starter spec output (lambda (a) (setq answer a)))
    (cmacs-still-tests--wait (lambda () answer))))

(defun cmacs-still-tests--spread (file)
  "(WIDTH HEIGHT CONTRAST) of the picture FILE; CONTRAST from its reds."
  (let ((h (cmacs-imgedit-open file)) (low 255) (high 0))
    (unwind-protect
        (let ((w (cmacs-imgedit-width h)) (ht (cmacs-imgedit-height h)))
          (cl-loop for y below ht by 4 do
                   (cl-loop for x below w by 4
                            for r = (car (cmacs-imgedit-pixel-at h x y))
                            do (setq low (min low r) high (max high r))))
          (list w ht (- high low)))
      (cmacs-imgedit-free h))))

(ert-deftest cmacs-still-test-level ()
  "A level becomes a picture, with progress, and nothing is left over."
  (skip-unless (and (cmacs-libregnum-still-available-p)
                    (fboundp 'cmacs-imgedit-open)))
  (cmacs-still-tests--with-dir dir
    (let ((level (concat dir "a.rlevel")) (seen nil)
          (global-mode-string nil))
      (write-region (format cmacs-still-tests--level "") nil level nil 'silent)
      (cl-letf* ((show (symbol-function 'cmacs-libregnum-still--show))
                 ((symbol-function 'cmacs-libregnum-still--show)
                  (lambda (text) (push text seen) (funcall show text))))
        (let ((answer (cmacs-still-tests--render
                       #'cmacs-libregnum-still-start
                       (list :level level :width 96 :height 64 :samples 8
                             :position '(3 2.5 4) :target '(0 0.4 0)
                             :hour 18 :sky "cloudy" :scenery "meadow")
                       (concat dir "a.png"))))
          (ert-info ((format "%S" answer))
            (should-not (plist-get answer :error))
            (should (= (plist-get answer :samples) 8))
            (pcase-let ((`(,w ,h ,contrast)
                         (cmacs-still-tests--spread (plist-get answer :file))))
              (should (equal (cons w h) '(96 . 64)))
              (should (> contrast 40))))))
      (should (cl-some (lambda (s) (string-match-p "still:[0-9]+%" s)) seen))
      (should (equal cmacs-libregnum-still--lighter ""))
      (should-not (memq 'cmacs-libregnum-still--lighter global-mode-string))
      (should (equal (sort (directory-files dir nil "[^.]") #'string<)
                     '("a.png" "a.rlevel"))))))

(ert-deftest cmacs-still-test-camera-on-a-rig ()
  "The level's own camera is used where its rig puts it.
Without the rig it stays at the origin, inside the box, and the picture
is of one colour."
  (skip-unless (and (cmacs-libregnum-still-available-p)
                    (fboundp 'cmacs-imgedit-open)))
  (cmacs-still-tests--with-dir dir
    (let ((level (concat dir "r.rlevel")))
      (write-region (format cmacs-still-tests--level "\
  - name: Camera
    guid: 7e000000-0000-4000-8000-000000000003
    transform: {location: [0, 0.5, 0]}
    visual: {kind: camera, params: {near: 0.1, far: 100.0}}
    components:
      - type: orbit-rig
        props: {target: Box, distance: 5.0, yaw: 35.0, pitch: 25.0}
")
                    nil level nil 'silent)
      (let ((answer (cmacs-still-tests--render
                     #'cmacs-libregnum-still-start
                     (list :level level :width 96 :height 64 :samples 8)
                     (concat dir "r.png"))))
        (ert-info ((format "%S" answer))
          (should-not (plist-get answer :error))
          (should (> (nth 2 (cmacs-still-tests--spread
                             (plist-get answer :file)))
                     10)))))))

(ert-deftest cmacs-still-test-refuses-native-scripts ()
  "A level that names compiled code is refused unless allowed."
  (skip-unless (cmacs-libregnum-still-available-p))
  (cmacs-still-tests--with-dir dir
    (let ((level (concat dir "n.rlevel")))
      (write-region (format cmacs-still-tests--level "\
    scripts:
      - {language: native, script: evil.so, enabled: true}
")
                    nil level nil 'silent)
      (let ((answer (cmacs-still-tests--render
                     #'cmacs-libregnum-still-start
                     (list :level level :width 64 :height 48 :samples 1
                           :position '(3 2 4) :target '(0 0 0))
                     (concat dir "n.png"))))
        (should (string-match-p "compiled code (evil\\.so)"
                                (plist-get answer :error)))
        (should-not (file-exists-p (concat dir "n.png")))))))

(ert-deftest cmacs-still-test-cancel ()
  "Cancelling ends the child and leaves no picture."
  (skip-unless (cmacs-libregnum-still-available-p))
  (cmacs-still-tests--with-dir dir
    (let ((level (concat dir "c.rlevel")) (answer nil) (job nil))
      (write-region (format cmacs-still-tests--level "") nil level nil 'silent)
      (setq job (cmacs-libregnum-still-start
                 (list :level level :width 1600 :height 1200 :samples 4096
                       :position '(3 2 4) :target '(0 0 0))
                 (concat dir "c.png") (lambda (a) (setq answer a))))
      ;; One at a time.
      (should-error (cmacs-libregnum-still-start
                     (list :level level) (concat dir "d.png") #'ignore)
                    :type 'user-error)
      (cmacs-still-tests--wait
       (lambda () (> (cmacs-libregnum-still-job-fraction job) 0)))
      (cmacs-libregnum-still-cancel)
      (cmacs-still-tests--wait (lambda () answer))
      (should (equal answer '(:error "cancelled")))
      (should-not (process-live-p (cmacs-libregnum-still-job-process job)))
      (should (equal (directory-files dir nil "[^.]") '("c.rlevel"))))))

(ert-deftest cmacs-still-test-render-only-in-batch ()
  "The primitive that blocks refuses in an Emacs a person uses."
  (skip-unless (cmacs-libregnum-still-available-p))
  (let ((noninteractive nil))
    (should (string-match-p
             "batch"
             (error-message-string
              (should-error (cmacs-libregnum-still--render nil)))))))

(ert-deftest cmacs-still-test-cad-part ()
  "A part becomes a picture from its text, whatever is on disk."
  (skip-unless (and (cmacs-libregnum-still-available-p)
                    (fboundp 'cmacs-imgedit-open)
                    (fboundp 'cmacs-cad-supported-p)))
  (require 'cmacs-cad-render)
  (cmacs-still-tests--with-dir dir
    (let* ((path (concat dir "p.cad"))
           (answer
            (progn
              (write-region ";; nothing yet\n" nil path nil 'silent)
              (cmacs-still-tests--render
               (lambda (_spec output callback)
                 (cmacs-cad-render-start
                  path output callback :source cmacs-still-tests--part
                  :width 128 :height 96 :samples 8 :material "steel"))
               nil (concat dir "p.png")))))
      (ert-info ((format "%S" answer))
        (should-not (plist-get answer :error))
        (should (> (plist-get answer :triangles) 50))
        (should (> (nth 2 (cmacs-still-tests--spread
                           (plist-get answer :file)))
                   40))))))

(ert-deftest cmacs-still-test-cad-render-tool ()
  "cad_render_still answers with the file and touches no window."
  (skip-unless (and (cmacs-libregnum-still-available-p)
                    (fboundp 'cmacs-cad-supported-p)
                    (require 'cmacs-cad-tools nil t)))
  (cmacs-still-tests--with-dir dir
    (let ((path (concat dir "t.cad")) (cmacs-brigade-auto-approve t)
          (windows (current-window-configuration)) (buffer (current-buffer))
          status text)
      (write-region cmacs-still-tests--part nil path nil 'silent)
      (cmacs-brigade-call-tool-async
       "cad_render_still"
       `(("path" . ,path) ("width" . 96) ("height" . 72) ("samples" . 4)
         ("material" . "copper"))
       (lambda (s x) (setq status s text x)))
      (cmacs-still-tests--wait (lambda () text))
      (ert-info ((format "%S %S" status text))
        (should (string-match-p "t-still\\.png" text))
        (should (file-exists-p (concat dir "t-still.png"))))
      (should (compare-window-configurations windows
                                             (current-window-configuration)))
      (should (eq buffer (current-buffer)))
      (setq text nil)
      (cmacs-brigade-call-tool-async
       "cad_render_still" `(("path" . ,path) ("samples" . 0))
       (lambda (_s x) (setq text x)))
      (cmacs-still-tests--wait (lambda () text))
      (should (string-match-p "samples must be" text)))))

(ert-deftest cmacs-still-test-gltf ()
  "A part goes to a GLB in metres that the asset check accepts."
  (skip-unless (and (fboundp 'cmacs-cad--save-gltf)
                    (require 'cmacs-imgedit-cleanup nil t)))
  (require 'cmacs-cad-render)
  (cmacs-still-tests--with-dir dir
    (let ((path (concat dir "g.cad")) (out (concat dir "g.glb")) (said 'none))
      (write-region cmacs-still-tests--part nil path nil 'silent)
      (cmacs-cad-eval path)
      (cmacs-cad-export-gltf path out)
      (should (cmacs-imgedit-check-asset out (lambda (wrong) (setq said wrong))))
      (cmacs-still-tests--wait (lambda () (not (eq said 'none))))
      (should-not said)
      ;; 40 mm wide, so 0.04 m: the bounds are in the JSON part.
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally out)
        (should (looking-at-p "glTF"))
        (should (search-forward "plate" nil t)))
      (should-error (cmacs-cad-export-gltf path (concat dir "g.stl"))
                    :type 'user-error)
      (should-error (cmacs-cad-export-gltf path out "nosuch")))))

(ert-deftest cmacs-still-test-snapshot-keeps-windows ()
  "cad_snapshot's helper puts the user's windows back.
The workbench it opens deletes the others."
  (skip-unless (require 'cmacs-cad-mcp nil t))
  (require 'cmacs-cad-editor)
  (cmacs-still-tests--with-dir dir
    (let ((path (concat dir "s.cad")) (one (get-buffer-create "one"))
          (two (get-buffer-create "two")) (shot nil))
      (write-region cmacs-still-tests--part nil path nil 'silent)
      (save-window-excursion
        (delete-other-windows)
        (switch-to-buffer one)
        (set-window-buffer (split-window-right) two)
        (let ((before (mapcar #'window-buffer (window-list nil 'no))))
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                    ((symbol-function 'cmacs-cad-eval) #'ignore)
                    ((symbol-function 'cmacs-cad-workbench)
                     (lambda ()
                       (delete-other-windows)
                       (switch-to-buffer (get-buffer-create "editor"))
                       (setq cmacs-cad-editor--workbench (current-buffer))))
                    ((symbol-function 'cmacs-libregnum-snapshot)
                     (lambda (buffer file)
                       (setq shot (buffer-name buffer))
                       (write-region "" nil file nil 'silent))))
            (should (equal (cmacs-cad-mcp-snapshot path (concat dir "s.png"))
                           (concat dir "s.png"))))
          (should (equal shot "editor"))
          (should (equal before (mapcar #'window-buffer
                                        (window-list nil 'no))))))
      (when-let* ((b (find-buffer-visiting path))) (kill-buffer b))
      (mapc #'kill-buffer (list one two "editor")))))

(provide 'cmacs-libregnum-still-tests)

;;; cmacs-libregnum-still-tests.el ends here
