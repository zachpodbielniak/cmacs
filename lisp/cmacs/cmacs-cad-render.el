;;; cmacs-cad-render.el --- Photoreal pictures and glTF of CAD parts  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; `cmacs-cad-render-still' makes a product photograph of a part or an
;; assembly: path-traced on the CPU, on a studio sweep with soft lights
;; and a ground shadow.  A child process evaluates the part and renders
;; (cmacs-libregnum-still.el), so no window is touched and nothing waits.
;;
;; `cmacs-cad-export-gltf' writes the same solids with their materials to
;; a GLB, for Blender, a web page or a game.
;;
;; What a part is made of comes from `cmacs-cad-render-part-materials',
;; then, in an assembly, from the instance's own material when it is
;; called like one in `cmacs-cad-render-materials', then from
;; `cmacs-cad-render-default-materials' by turns.

;;; Code:

(require 'cl-lib)
(require 'cmacs-cad)
(require 'cmacs-libregnum-still)

(declare-function cmacs-cad--save-gltf "cmacs-libregnum-still-defuns.c"
                  (spec out))
(declare-function cmacs-cad-eval "cmacs-cad-defuns.c" (path &optional params))
(declare-function cmacs-cad-set-source "cmacs-cad-defuns.c" (path source))
(declare-function cmacs-cad-assembly-names "cmacs-cad-assembly.c" (path))
(declare-function cmacs-cad-part-names "cmacs-cad-defuns.c" (path))

(defgroup cmacs-cad-render nil
  "Photoreal pictures of CAD parts."
  :group 'cmacs-cad
  :prefix "cmacs-cad-render-")

(defcustom cmacs-cad-render-materials
  '(("steel"       :color (0.56 0.57 0.58) :metallic 1.0 :roughness 0.28)
    ("aluminium"   :color (0.81 0.82 0.83) :metallic 1.0 :roughness 0.36)
    ("black steel" :color (0.16 0.16 0.17) :metallic 1.0 :roughness 0.42)
    ("brass"       :color (0.78 0.57 0.23) :metallic 1.0 :roughness 0.24)
    ("copper"      :color (0.90 0.48 0.32) :metallic 1.0 :roughness 0.26)
    ("gold"        :color (0.94 0.68 0.27) :metallic 1.0 :roughness 0.18)
    ("pla"         :color (0.62 0.62 0.60) :roughness 0.55)
    ("abs"         :color (0.04 0.04 0.045) :roughness 0.45)
    ("red plastic"    :color (0.55 0.025 0.02) :roughness 0.35 :clearcoat 0.4)
    ("orange plastic" :color (0.75 0.17 0.015) :roughness 0.38 :clearcoat 0.4)
    ("blue plastic"   :color (0.02 0.10 0.42) :roughness 0.35 :clearcoat 0.4)
    ("rubber"      :color (0.02 0.02 0.02) :roughness 0.9)
    ("glass"       :color (0.95 0.97 0.97) :roughness 0.0 :transmission 1.0))
  "What parts can be made of: (NAME . PLIST), names in lower case.
:color is linear red, green and blue from 0 to 1; :metallic, :roughness,
:clearcoat and :transmission go from 0 to 1."
  :type '(alist :key-type string :value-type plist))

(defcustom cmacs-cad-render-default-materials
  '("aluminium" "orange plastic" "black steel" "brass" "blue plastic")
  "Materials, by turns, for parts nobody chose one for."
  :type '(repeat string))

(defcustom cmacs-cad-render-part-materials nil
  "Which part is made of what: an alist of part and material name."
  :type '(alist :key-type string :value-type string))

(defcustom cmacs-cad-render-size '(1600 . 1200)
  "Width and height of a picture of a part, in pixels."
  :type '(cons integer integer))

(defcustom cmacs-cad-render-samples 192
  "Light paths per pixel for a picture of a part."
  :type 'integer)

(defcustom cmacs-cad-render-units-per-meter 1000
  "How many units of a part make a metre; 1000 when parts are in mm.
glTF files are in metres."
  :type 'number)

(defun cmacs-cad-render--material (name)
  "The properties of the material NAME, or signal."
  (or (cdr (assoc (downcase name) cmacs-cad-render-materials))
      (user-error "No material %s; there are %s" name
                  (mapconcat #'car cmacs-cad-render-materials ", "))))

(defun cmacs-cad-render--materials (&optional chosen every)
  "The materials alist the renderer takes.
CHOSEN is an alist of part and material name that goes before
`cmacs-cad-render-part-materials'; EVERY names one for all other parts."
  (append
   (mapcar (lambda (c) (cons (car c) (cmacs-cad-render--material (cdr c))))
           (append chosen cmacs-cad-render-part-materials))
   (copy-sequence cmacs-cad-render-materials)
   (list (cons t (mapcar #'cmacs-cad-render--material
                         (if every (list every)
                           cmacs-cad-render-default-materials))))))

(cl-defun cmacs-cad-render-start (path output callback &rest options
                                       &key source part assembly material
                                       materials params width height samples
                                       azimuth elevation orthographic
                                       &allow-other-keys)
  "Render the CAD file PATH into the PNG file OUTPUT; return the job.
SOURCE is the text to use instead of what is in the file.  PART or
ASSEMBLY names what to show; without them it is every part, or the only
assembly.  MATERIAL is one material for everything, MATERIALS an alist of
part and material names.  PARAMS overrides parameters.  AZIMUTH and
ELEVATION are the camera's angles in degrees, 0 from the front.
CALLBACK is as for `cmacs-libregnum-still-start'; other OPTIONS go there."
  (ignore part assembly params azimuth elevation orthographic source)
  (let ((extra (cl-loop for (k v) on options by #'cddr
                        unless (memq k '(:material :materials :width :height
                                         :samples))
                        append (list k v))))
    (cmacs-libregnum-still-start
     (append (list :cad (expand-file-name path)
                   :materials (cmacs-cad-render--materials materials material)
                   :width (or width (car cmacs-cad-render-size))
                   :height (or height (cdr cmacs-cad-render-size))
                   :samples (or samples cmacs-cad-render-samples))
             extra)
     output callback)))

(defun cmacs-cad-render--read-what (path)
  "Ask which part or assembly of the evaluated PATH to show.
Returns (:part NAME), (:assembly NAME) or nil for every part."
  (let* ((assemblies (and (fboundp 'cmacs-cad-assembly-names)
                          (ignore-errors (cmacs-cad-assembly-names path))))
         (parts (ignore-errors (cmacs-cad-part-names path)))
         (choices (append (mapcar (lambda (a) (cons (format "assembly %s" a)
                                                    (list :assembly a)))
                                  assemblies)
                          (and (cdr parts)
                               (mapcar (lambda (p) (cons (format "part %s" p)
                                                         (list :part p)))
                                       parts)))))
    (cond ((null choices) nil)
          ((null (cdr choices)) (cdar choices))
          (t (cdr (assoc (completing-read "Render: " choices nil t nil nil
                                          (caar choices))
                         choices))))))

;;;###autoload
(defun cmacs-cad-render-still (output &optional options)
  "Photograph this buffer's part or assembly into the PNG file OUTPUT.
The text of the buffer counts, saved or not.  A child process does the
work; the mode line shows how far it is, and
`cmacs-libregnum-still-cancel' stops it.  Interactively a prefix argument
asks for a material and the camera's angles.  OPTIONS is a plist as for
`cmacs-cad-render-start'."
  (interactive
   (let* ((path (cmacs-cad--buffer-path))
          (what (progn
                  (unless (cmacs-cad--code-ensure-buffer t)
                    (user-error "CAD: %s" cmacs-cad--code-refused))
                  (cmacs-cad-set-source path (buffer-substring-no-properties
                                              (point-min) (point-max)))
                  (cmacs-cad-eval path)
                  (cmacs-cad-render--read-what path)))
          (output (read-file-name
                   "Picture: " nil nil nil
                   (concat (file-name-base path) "-still.png")))
          (more (and current-prefix-arg
                     (let ((material (completing-read
                                      "Material (empty: as set): "
                                      cmacs-cad-render-materials nil t)))
                       (append
                        (unless (string-empty-p material)
                          (list :material material))
                        (list :azimuth (read-number "Around, degrees: " 35)
                              :elevation (read-number "Above, degrees: " 25)))))))
     (when (and (file-exists-p output)
                (not (y-or-n-p (format "Replace %s? " output))))
       (user-error "Not replaced"))
     (list output (append what more))))
  (apply #'cmacs-cad-render-start (cmacs-cad--buffer-path) output
         #'cmacs-libregnum-still--done
         :source (buffer-substring-no-properties (point-min) (point-max))
         options)
  (message "Rendering %s; the mode line shows how far it is"
           (file-name-nondirectory output)))

(defun cmacs-cad-export-gltf (path out &optional part assembly)
  "Write the evaluated CAD document PATH to OUT, a .glb or .gltf file.
Every part becomes a mesh of its own with its material, y up and in
metres (see `cmacs-cad-render-units-per-meter').  PART or ASSEMBLY names
one thing to write; an assembly keeps its parts where they are placed."
  (unless (string-match-p "\\.gl\\(b\\|tf\\)\\'" out)
    (user-error "A glTF file ends in .glb or .gltf"))
  (cmacs-cad--save-gltf
   (list :cad (expand-file-name path) :part part :assembly assembly
         :materials (cmacs-cad-render--materials)
         :units-per-meter cmacs-cad-render-units-per-meter)
   out))

(provide 'cmacs-cad-render)

;;; cmacs-cad-render.el ends here
