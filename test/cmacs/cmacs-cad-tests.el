;;; cmacs-cad-tests.el --- ERT tests for the CAD subsystem -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Three tiers (the cmacs-libregnum-tests pattern):
;;   1. Pure Elisp: mode machinery, vocabulary fallbacks -- always run.
;;   2. Headless kernel: real cad-glib evaluation through the DEFUNs --
;;      skip-unless the subsystem is built in.  No display needed.
;;   3. Display-guarded: the part workbench in the libregnum editor --
;;      skipped in batch / CAD-less / libregnum-less builds.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'imenu)
(require 'cmacs)
(require 'cmacs-cad)
(require 'cmacs-cad-crispy)
(require 'cmacs-cad-gcode)
(require 'cmacs-cad-slicer)
(require 'cmacs-cad-printer)
(require 'cmacs-cad-mcp)
(require 'cmacs-cad-org-block)
(require 'cmacs-cad-sketch)
(require 'cmacs-cad-project)
(require 'cmacs-cad-model)
(require 'cmacs-cad-assembly nil t)

(declare-function cmacs-cad-assembly-names "cmacs-cad-assembly.c")
(declare-function cmacs-cad-assembly-info "cmacs-cad-assembly.c")
(declare-function cmacs-cad-assembly-bom "cmacs-cad-assembly.c")
(declare-function cmacs-cad-assembly-interference "cmacs-cad-assembly.c")
(declare-function cmacs-cad-assembly-joints "cmacs-cad-assembly.c")
(declare-function cmacs-cad-assembly-set-joint "cmacs-cad-assembly.c")

(defconst cmacs-cad-tests--bracket
  "(defparam thickness 4.0 :min 2 :max 10)
(defpart bracket
  (difference
    (box 40 20 thickness)
    (translate (10 10 -1) (cylinder :r 2.5 :h (+ thickness 2)))))\n")

(defconst cmacs-cad-tests--bracket-ccad
  "int main (void)
{
    double t = cad_param_double (\"thickness\", 4.0, 2, 10);
    CadSolid *body = cad_box (40, 20, t);
    body = cad_difference (body,
        cad_translate (cad_cylinder (2.5, t + 2), 10, 10, -1));
    cad_emit_named (\"bracket\", body);
    return 0;
}\n")

(defun cmacs-cad-tests--fixture (contents &optional extension)
  "Write CONTENTS to a temp part file; return its path."
  (let ((path (make-temp-file "cmacs-cad-test" nil
                              (or extension ".cad"))))
    (with-temp-file path (insert contents))
    path))

;;; Tier 1: pure Elisp

(ert-deftest cmacs-cad-tests-mode-machinery ()
  "Major modes, font-lock tables and imenu work without the subsystem."
  (with-temp-buffer
    (insert cmacs-cad-tests--bracket)
    (cmacs-cad-mode)
    (should (derived-mode-p 'lisp-data-mode))
    (should (equal cmacs-cad--language "sexp"))
    ;; imenu finds the part and param.
    (let ((index (imenu--make-index-alist t)))
      (should (assoc "Parts" index))
      (should (assoc "Params" index)))))

(ert-deftest cmacs-cad-tests-crispy-mode-machinery ()
  (with-temp-buffer
    (insert cmacs-cad-tests--bracket-ccad)
    (cmacs-cad-crispy-mode)
    (should (derived-mode-p 'c-mode))
    (should (equal cmacs-cad--language "crispy"))))

(ert-deftest cmacs-cad-tests-vocabulary-fallback ()
  "The static vocabulary serves capf even without the subsystem."
  (let ((vocab (if (cmacs-cad-available-p)
                   (cmacs-cad-vocabulary "sexp")
                 cmacs-cad--static-vocabulary)))
    (should (assoc "box" vocab))
    (should (assoc "difference" vocab))
    (should (assoc "defparam" vocab))))

(ert-deftest cmacs-cad-tests-auto-mode-alist ()
  (should (eq (cdr (assoc "\\.cad\\'" auto-mode-alist)) 'cmacs-cad-mode))
  (should (eq (cdr (assoc "\\.ccad\\'" auto-mode-alist))
              'cmacs-cad-crispy-mode)))

(ert-deftest cmacs-cad-tests-feature-arm ()
  "The cad feature arm exists and never errors."
  (should (memq (cmacs-feature-p 'cad) '(t nil))))

;;; Tier 1: G-code parser (pure Elisp, no subsystem)

(defconst cmacs-cad-tests--gcode
  (concat "G90\nM82\n"
          "G1 Z0.2\n"
          "G1 X0 Y0 E0\nG1 X10 Y0 E1\nG1 X10 Y10 E2\n"
          "G1 X0 Y10 E3\nG1 X0 Y0 E4\n"
          "G0 X5 Y5\n"                          ; travel, not extruding
          "G1 Z0.4\n"
          "G1 X0 Y0 E5\nG1 X10 Y0 E6\n"
          ";TIME:120\n;Filament used: 1.5m\n"))

(ert-deftest cmacs-cad-tests-gcode-parse ()
  "The G-code parser groups layers and reads footer stats."
  (let ((doc (cmacs-cad-gcode-parse cmacs-cad-tests--gcode)))
    (should (= 2 (length (cmacs-cad-gcode-doc-layers doc))))
    (should (= 120 (cmacs-cad-gcode-doc-time-seconds doc)))
    (should (= 1500.0 (cmacs-cad-gcode-doc-filament-mm doc)))
    (should (equal '(0 0 10 10) (cmacs-cad-gcode-doc-bbox doc)))))

(ert-deftest cmacs-cad-tests-gcode-no-footer ()
  "A part with no footer parses with nil stats, not an error."
  (let ((doc (cmacs-cad-gcode-parse
              "G90\nG1 Z0.2\nG1 X0 Y0 E0\nG1 X5 Y5 E1\n")))
    (should (= 1 (length (cmacs-cad-gcode-doc-layers doc))))
    (should-not (cmacs-cad-gcode-doc-time-seconds doc))
    (should-not (cmacs-cad-gcode-doc-filament-mm doc))))

(ert-deftest cmacs-cad-tests-gcode-obj-mesh ()
  "The toolpath OBJ writer emits a bead box (8 v, 12 f) per extruding move."
  (let* ((doc (cmacs-cad-gcode-parse cmacs-cad-tests--gcode))
         (obj (make-temp-file "cmacs-gcode" nil ".obj")))
    (unwind-protect
        (let ((n (cmacs-cad-gcode--write-obj doc 0 99 obj)))
          ;; 6 extruding moves in the fixture (the G0 travel is skipped).
          (should (= n 6))
          (let ((text (with-temp-buffer (insert-file-contents obj)
                                        (buffer-string))))
            ;; 8 vertices + 12 faces per move.
            (should (= (* n 8) (cl-count ?\n (mapconcat
                                             (lambda (l)
                                               (if (string-prefix-p "v " l)
                                                   "\n" ""))
                                             (split-string text "\n") ""))))
            (should (string-match-p "^f [0-9]+ [0-9]+ [0-9]+" text))))
      (delete-file obj))))

(ert-deftest cmacs-cad-tests-gcode-relative ()
  "Relative positioning (G91) accumulates moves correctly."
  (let* ((doc (cmacs-cad-gcode-parse
               "G91\nM83\nG1 Z0.2\nG1 X10 Y0 E1\nG1 X0 Y10 E1\n"))
         (moves (aref (cmacs-cad-gcode-doc-layers doc) 0)))
    ;; Two extruding moves; the second ends at (10,10).
    (should (= 2 (length moves)))
    (should (= 10 (cmacs-cad-gcode-move-x1 (nth 1 moves))))
    (should (= 10 (cmacs-cad-gcode-move-y1 (nth 1 moves))))))

;;; Tier 1: fabrication (slicer + printer, pure Elisp, no hardware)

(ert-deftest cmacs-cad-tests-slicer-overrides-ini ()
  "The overrides ini maps common params to backend ini keys, with
per-slice EXTRA winning over the defcustoms."
  (let ((backend (cmacs-cad-slicer--backend 'prusa))
        (cmacs-cad-slicer-layer-height 0.2)
        (cmacs-cad-slicer-infill 15)
        (path (make-temp-file "cmacs-slice" nil ".ini")))
    (unwind-protect
        (progn
          (cmacs-cad-slicer--write-overrides-ini
           backend path '((layer-height . 0.3)))
          (let ((text (with-temp-buffer (insert-file-contents path)
                                        (buffer-string))))
            ;; EXTRA wins: layer_height 0.3 not 0.2.
            (should (string-match-p "layer_height = 0.3" text))
            (should (string-match-p "fill_density = 15%" text))
            (should (string-match-p "perimeters = 3" text))))
      (delete-file path))))

(ert-deftest cmacs-cad-tests-slicer-argv ()
  "The slice argv loads the base then overrides (last wins) and names
input + output."
  (cmacs-cad-slicer-register
   (cmacs-cad-slicer-backend-create
    :name 'test-native
    :resolve (lambda () (cons "my-slicer" nil))
    :param-map '((layer-height . "layer_height"))))
  (let* ((backend (cmacs-cad-slicer--backend 'test-native))
         (cmacs-cad-slicer-base-profile nil)
         (argv (cmacs-cad-slicer-argv backend "/tmp/ov.ini"
                                      "/tmp/in.stl" "/tmp/out.gcode")))
    (should (equal (car argv) "my-slicer"))
    (should (member "--export-gcode" argv))
    (should (member "/tmp/in.stl" argv))
    (should (member "/tmp/out.gcode" argv))
    (should (member "--load" argv))))

(ert-deftest cmacs-cad-tests-slicer-staging-escape ()
  "A flatpak backend with staging outside $HOME is rejected."
  (cmacs-cad-slicer-register
   (cmacs-cad-slicer-backend-create
    :name 'test-flatpak
    :resolve (lambda () (cons "flatpak" '("run" "x")))
    :param-map nil))
  (let ((backend (cmacs-cad-slicer--backend 'test-flatpak))
        (cmacs-cad-slicer-staging-dir "/var/tmp/escape/"))
    (should-not (cmacs-cad-slicer--staging-ok-p backend)))
  (let ((backend (cmacs-cad-slicer--backend 'test-flatpak))
        (cmacs-cad-slicer-staging-dir (expand-file-name "~/x/slice/")))
    (should (cmacs-cad-slicer--staging-ok-p backend))))

(ert-deftest cmacs-cad-tests-slicer-estimate ()
  "Estimates come from the G-code footer."
  (let ((gc (make-temp-file "cmacs-est" nil ".gcode")))
    (unwind-protect
        (progn
          (with-temp-file gc
            (insert "G1 X0 Y0\n;TIME:3600\n;Filament used: 2.5m\n"))
          (let ((est (cmacs-cad-slicer-estimate gc)))
            (should (= 3600 (car est)))
            (should (= 2500.0 (cdr est)))))
      (delete-file gc))))

(ert-deftest cmacs-cad-tests-printer-curl-config ()
  "The curl config carries url, auth header and form fields, with the
key never in argv."
  (let ((cfg (cmacs-cad-printer--curl-config
              "http://printer/api/files/local" "POST"
              '(("X-Api-Key" . "SECRET"))
              '(("file" . "@/tmp/x.gcode") ("print" . "true")))))
    (should (string-match-p "url = \"http://printer/api/files/local\"" cfg))
    (should (string-match-p "request = \"POST\"" cfg))
    (should (string-match-p "header = \"X-Api-Key: SECRET\"" cfg))
    (should (string-match-p "form = \"file=@/tmp/x.gcode\"" cfg))
    (should (string-match-p "form = \"print=true\"" cfg))))

(ert-deftest cmacs-cad-tests-printer-start-needs-confirm ()
  "`cmacs-cad-printer-start' refuses without confirmation."
  (let ((cmacs-cad-printers
         '((:name "p" :type gcode :url "/tmp/cmacs-printer-test"))))
    (should-error (cmacs-cad-printer-start "p" "/tmp/x.gcode")
                  :type 'user-error)))

(ert-deftest cmacs-cad-tests-printer-gcode-sink ()
  "The `gcode' backend copies the file into the target directory, and
only starts (a no-op) when asked."
  (let* ((dir (make-temp-file "cmacs-printer" t))
         (src (make-temp-file "cmacs-print-src" nil ".gcode"))
         (cmacs-cad-printers (list (list :name "sink" :type 'gcode
                                         :url dir))))
    (unwind-protect
        (progn
          (with-temp-file src (insert "G1 X0 Y0\n"))
          (let ((dest (cmacs-cad-printer-upload "sink" src)))
            (should (file-exists-p dest))
            (should (equal (file-name-directory dest)
                           (file-name-as-directory dir)))))
      (ignore-errors (delete-file src))
      (ignore-errors (delete-directory dir t)))))

;;; Tier 1: project tooling (scaffolds + diff helpers, pure Elisp)

(ert-deftest cmacs-cad-tests-new-project ()
  "Scaffolding a project creates a part, .gitignore and README."
  (let ((dir (make-temp-file "cmacs-cad-proj" t)))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'find-file) #'ignore))
            (cmacs-cad-new-project dir))
          (let ((name (file-name-nondirectory (directory-file-name dir))))
            (should (file-exists-p (expand-file-name (concat name ".cad")
                                                     dir)))
            (should (file-exists-p (expand-file-name ".gitignore" dir)))
            (should (file-exists-p (expand-file-name "README.org" dir)))))
      (delete-directory dir t))))

(ert-deftest cmacs-cad-tests-param-diff ()
  "Parameter diffing reports changed, added and removed params."
  (let ((d (cmacs-cad--param-diff
            '((:name "s" :value 10) (:name "gone" :value 1))
            '((:name "s" :value 20) (:name "new" :value 5)))))
    (should (cl-find-if (lambda (l) (string-match-p "s: 10 -> 20" l)) d))
    (should (cl-find-if (lambda (l) (string-match-p "gone removed" l)) d))
    (should (cl-find-if (lambda (l) (string-match-p "new added" l)) d))))

;;; Tier 2: headless kernel (skip-unless built in)

(ert-deftest cmacs-cad-tests-eval-and-inspect ()
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--bracket)))
    (unwind-protect
        (progn
          (let ((info (cmacs-cad-doc-open path)))
            (should (equal (plist-get info :language) "sexp"))
            (should (memq :form-spans
                          (mapcar #'intern
                                  (mapcar #'symbol-name
                                          (plist-get info :capabilities))))))
          (cmacs-cad-eval path)
          (should (equal (cmacs-cad-part-names path) '("bracket")))
          (let ((info (cmacs-cad-inspect path)))
            ;; 40*20*4 minus one r=2.5 hole.
            (should (< 3100 (plist-get info :volume) 3200))
            (should (plist-get info :watertight))
            (should (> (plist-get info :triangles) 0))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-params-metadata ()
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--bracket)))
    (unwind-protect
        (progn
          (cmacs-cad-doc-open path)
          ;; Static params: present BEFORE eval for sexp.
          (let* ((params (cmacs-cad-params path))
                 (thickness (seq-find
                             (lambda (p)
                               (equal (plist-get p :name) "thickness"))
                             params)))
            (should thickness)
            (should (= (plist-get thickness :default) 4.0))
            (should (= (plist-get thickness :min) 2.0))
            (should (= (plist-get thickness :max) 10.0))
            (should (= (plist-get thickness :line) 1))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-param-override ()
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--bracket)))
    (unwind-protect
        (let (v4 v8)
          (cmacs-cad-eval path)
          (setq v4 (plist-get (cmacs-cad-inspect path) :volume))
          (cmacs-cad-eval path '(("thickness" . 8.0)))
          (setq v8 (plist-get (cmacs-cad-inspect path) :volume))
          (should (> v8 (* v4 1.5)))
          ;; Out-of-bounds override signals with the param name.
          (should-error (cmacs-cad-eval path '(("thickness" . 50.0)))
                        :type 'cmacs-cad-error))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-feature-tree-spans ()
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--bracket)))
    (unwind-protect
        (progn
          (cmacs-cad-eval path)
          (let* ((tree (cmacs-cad-feature-tree path))
                 (children (plist-get tree :children))
                 (diff (car children))
                 (span (plist-get diff :span)))
            (should (eq (plist-get tree :kind) 'group))
            (should (eq (plist-get diff :kind) 'boolean))
            (should (equal (plist-get diff :label) "difference"))
            ;; The span's substring re-reads as the difference form.
            (should (consp span))
            (with-temp-buffer
              (insert-file-contents path)
              (should (string-prefix-p
                       "(difference"
                       (buffer-substring-no-properties
                        (1+ (car span)) (1+ (cdr span))))))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-broken-source-diagnostics ()
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture
               "(defpart broken\n  (sphere :r -1))\n")))
    (unwind-protect
        (let ((err (should-error (cmacs-cad-eval path)
                                 :type 'cmacs-cad-error)))
          ;; Error message carries the span location (line 2).
          (should (string-match "line 2" (cadr err))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-set-source-without-saving ()
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--bracket)))
    (unwind-protect
        (progn
          (cmacs-cad-eval path)
          ;; Replace in-memory with a thicker bracket; file unchanged.
          (cmacs-cad-set-source
           path (replace-regexp-in-string "4\\.0" "9.0"
                                          cmacs-cad-tests--bracket))
          (cmacs-cad-eval path)
          (should (> (plist-get (cmacs-cad-inspect path) :volume) 6000)))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-export-stl ()
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--bracket))
        (out (make-temp-file "cmacs-cad-test" nil ".stl")))
    (unwind-protect
        (progn
          (cmacs-cad-eval path)
          (cmacs-cad-export path out 'stl)
          (should (> (file-attribute-size (file-attributes out)) 100)))
      (cmacs-cad-doc-close path)
      (delete-file path)
      (delete-file out))))

(ert-deftest cmacs-cad-tests-import-roundtrip ()
  "Export a part to STL, then import it from a part-relative path."
  (skip-unless (cmacs-cad-available-p))
  (let* ((dir (make-temp-file "cmacs-cad-import" t))
         (src (expand-file-name "box.cad" dir))
         (stl (expand-file-name "box.stl" dir))
         (imp (expand-file-name "imported.cad" dir)))
    (unwind-protect
        (progn
          ;; A 10mm cube, exported to a sibling STL.
          (with-temp-file src (insert "(defpart box (box 10 10 10))\n"))
          (cmacs-cad-eval src)
          (cmacs-cad-export src stl 'stl)
          (should (> (file-attribute-size (file-attributes stl)) 100))
          ;; A second part imports it by BARE relative name.
          (with-temp-file imp
            (insert "(defpart imported (import \"box.stl\"))\n"))
          (cmacs-cad-eval imp)
          (should (equal (cmacs-cad-part-names imp) '("imported")))
          (let ((info (cmacs-cad-inspect imp)))
            (should (< 990 (plist-get info :volume) 1010))
            (should (> (plist-get info :triangles) 0))))
      (cmacs-cad-doc-close src)
      (cmacs-cad-doc-close imp)
      (ignore-errors (delete-directory dir t)))))

(ert-deftest cmacs-cad-tests-import-in-vocabulary ()
  "The import form appears in the modeling vocabulary."
  (skip-unless (cmacs-cad-available-p))
  (should (assoc "import" (cmacs-cad-dsl-symbols "sexp"))))

(ert-deftest cmacs-cad-tests-inspect-mass-properties ()
  "Inspect reports center-of-mass and bbox for a centered unit cube."
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture "(defpart box (box 10 10 10))\n")))
    (unwind-protect
        (progn
          (cmacs-cad-eval path)
          (let* ((info (cmacs-cad-inspect path))
                 (com (plist-get info :center-of-mass))
                 (bbox (plist-get info :bbox)))
            (should com)
            (should (< (abs (- (nth 0 com) 5.0)) 0.1))
            (should (< (abs (- (nth 1 com) 5.0)) 0.1))
            (should (< (abs (- (nth 2 com) 5.0)) 0.1))
            (should (equal 6 (length bbox)))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-section ()
  "Sectioning a box at its mid-plane returns a closed outline; a plane
that misses the part returns nil."
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture "(defpart box (box 10 10 10))\n")))
    (unwind-protect
        (progn
          (cmacs-cad-eval path)
          (let* ((segs (cmacs-cad-section path 0 0 5 0 0 1))
                 (perim (apply #'+
                               (mapcar
                                (lambda (s)
                                  (let ((dx (- (nth 3 s) (nth 0 s)))
                                        (dy (- (nth 4 s) (nth 1 s)))
                                        (dz (- (nth 5 s) (nth 2 s))))
                                    (sqrt (+ (* dx dx) (* dy dy)
                                             (* dz dz)))))
                                segs))))
            (should (> (length segs) 0))
            ;; Each segment is a 6-tuple.
            (should (= 6 (length (car segs))))
            ;; The 10x10 outline has perimeter ~40.
            (should (< (abs (- perim 40.0)) 1.0)))
          (should-not (cmacs-cad-section path 0 0 100 0 0 1)))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-mcp-edit-loop ()
  "The MCP set-source / patch-source loop edits + re-evaluates a part."
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture "(defpart box (box 10 10 10))\n")))
    (unwind-protect
        (progn
          ;; set-source replaces + re-evals; geometry follows.
          (should (string-prefix-p "ok"
                                   (cmacs-cad-mcp-set-source
                                    path "(defpart box (box 8 8 8))\n")))
          (should (< (abs (- (plist-get (cmacs-cad-inspect path) :volume)
                             512.0))
                     1.0))
          ;; patch-source: a unique single-occurrence replace.
          (should (string-prefix-p "ok"
                                   (cmacs-cad-mcp-patch-source
                                    path "8 8 8" "12 8 8")))
          ;; an absent OLD is reported, not applied.
          (should (string-prefix-p "error"
                                   (cmacs-cad-mcp-patch-source
                                    path "no-such-text" "x")))
          ;; feature tree + section as text.
          (should (string-match-p "box"
                                  (cmacs-cad-mcp-feature-tree path)))
          (should (string-match-p "perimeter"
                                  (cmacs-cad-mcp-section path "z" 4))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-org-babel ()
  "Org Babel cad blocks return a mass-property table and honour :var."
  (skip-unless (cmacs-cad-available-p))
  (let ((tbl (org-babel-execute:cad "(defpart box (box 10 10 10))"
                                    '((:results . "table")))))
    (should (assoc "volume" tbl))
    (should (string-prefix-p "1000" (cadr (assoc "volume" tbl)))))
  (let ((tbl (org-babel-execute:cad
              "(defparam s 10 :min 1 :max 50)\n(defpart box (box s s s))"
              '((:var . (s . 20))))))
    ;; s=20 -> 20^3 = 8000.
    (should (string-prefix-p "8000" (cadr (assoc "volume" tbl))))))

(ert-deftest cmacs-cad-tests-sketch-solver ()
  "The sketch DEFUNs constrain + solve: a fixed, horizontal, length-10
line lands its free end at (10 0); DOF reaches 0."
  (skip-unless (cmacs-cad-available-p))
  (let ((sk (cmacs-cad-sketch-new)))
    (unwind-protect
        (let* ((a (cmacs-cad-sketch-add-point sk 0 0))
               (b (cmacs-cad-sketch-add-point sk 7 2))
               (l (cmacs-cad-sketch-add-line sk a b)))
          (cmacs-cad-sketch-constrain sk 'fixed a)
          (cmacs-cad-sketch-constrain sk 'horizontal l)
          (cmacs-cad-sketch-constrain sk 'distance a b 10.0)
          (cmacs-cad-sketch-solve sk)
          (should (= 0 (cmacs-cad-sketch-dof sk)))
          (let ((pa (cmacs-cad-sketch-point sk a))
                (pb (cmacs-cad-sketch-point sk b)))
            (should (< (abs (- (nth 0 pa) 0.0)) 1e-6))
            (should (< (abs (- (nth 1 pa) 0.0)) 1e-6))
            (should (< (abs (- (abs (- (nth 0 pb) (nth 0 pa))) 10.0)) 1e-4))
            (should (< (abs (- (nth 1 pb) (nth 1 pa))) 1e-4))))
      (cmacs-cad-sketch-free sk))))

(ert-deftest cmacs-cad-tests-sketch-overconstrained ()
  "Adding two conflicting distances reports a failing-constraint set."
  (skip-unless (cmacs-cad-available-p))
  (let ((sk (cmacs-cad-sketch-new)))
    (unwind-protect
        (let* ((a (cmacs-cad-sketch-add-point sk 0 0))
               (b (cmacs-cad-sketch-add-point sk 5 0)))
          (cmacs-cad-sketch-constrain sk 'fixed a)
          (cmacs-cad-sketch-constrain sk 'fixed b)
          (cmacs-cad-sketch-constrain sk 'distance a b 3.0)
          (ignore-errors (cmacs-cad-sketch-solve sk))
          ;; Either the solve signalled, or failed-constraints is non-empty.
          (should (or (cmacs-cad-sketch-failed sk)
                      (/= 0 (cmacs-cad-sketch-dof sk)))))
      (cmacs-cad-sketch-free sk))))

(ert-deftest cmacs-cad-tests-sketch-serialize ()
  "The sketcher serialises to a parseable `defsketch' form."
  (skip-unless (cmacs-cad-available-p))
  (with-temp-buffer
    (cmacs-cad-sketch-mode)
    (setq cmacs-cad-sketch--name "slot")
    (let ((p1 (cmacs-cad-sketch-add-point cmacs-cad-sketch--handle 0 0))
          (p2 (cmacs-cad-sketch-add-point cmacs-cad-sketch--handle 10 0)))
      (push (cons p1 (cons 0 0)) cmacs-cad-sketch--points)
      (push (cons p2 (cons 10 0)) cmacs-cad-sketch--points)
      (let ((id (cmacs-cad-sketch-add-line cmacs-cad-sketch--handle p1 p2)))
        (push (cons id (cons p1 p2)) cmacs-cad-sketch--lines)))
    (let ((form (cmacs-cad-sketch-serialize)))
      (should (string-prefix-p "(defsketch slot" form))
      (should (string-match-p "(pt p" form))
      (should (string-match-p "(line l" form))
      ;; It reads as a single balanced s-expression.
      (should (car (read-from-string form))))))

(ert-deftest cmacs-cad-tests-cad-diff-git ()
  "cmacs-cad-diff compares two git revisions of a part by parameters."
  (skip-unless (cmacs-cad-available-p))
  (skip-unless (executable-find "git"))
  (let ((dir (make-temp-file "cmacs-cad-git" t)))
    (unwind-protect
        (let ((default-directory dir))
          (call-process "git" nil nil nil "init" "-q")
          (call-process "git" nil nil nil "config" "user.email" "t@t")
          (call-process "git" nil nil nil "config" "user.name" "t")
          (let ((part (expand-file-name "p.cad" dir)))
            (with-temp-file part
              (insert "(defparam s 10.0)\n(defpart p (box s s s))\n"))
            (call-process "git" nil nil nil "add" "p.cad")
            (call-process "git" nil nil nil "commit" "-qm" "v1")
            (with-temp-file part
              (insert "(defparam s 20.0)\n(defpart p (box s s s))\n"))
            (let ((buf (find-file-noselect part)))
              (unwind-protect
                  (with-current-buffer buf
                    (let ((res (cmacs-cad-diff "HEAD" "")))
                      (should (plist-get res :same-shape))
                      (should (cl-find-if
                               (lambda (l) (string-match-p "10 -> 20" l))
                               (plist-get res :param-diff)))))
                (kill-buffer buf)))))
      (delete-directory dir t))))

(ert-deftest cmacs-cad-tests-model-import ()
  "Visiting an STL renders it via the generated import part: the part
imports the mesh and inspects to the source dimensions."
  (skip-unless (cmacs-cad-available-p))
  (let* ((src (cmacs-cad-tests--fixture "(defpart box (box 10 10 10))\n"))
         (stl (make-temp-file "cmacs-cad-model" nil ".stl")))
    (unwind-protect
        (progn
          (cmacs-cad-eval src)
          (cmacs-cad-export src stl 'stl)
          ;; The model viewer wraps the file in a generated import part.
          (with-temp-buffer
            (let ((cad (cmacs-cad-model--write-importer stl)))
              (should (file-exists-p cad))
              (cmacs-cad-eval cad)
              (let* ((i (cmacs-cad-inspect cad))
                     (bb (plist-get i :bbox)))
                (should (> (plist-get i :triangles) 0))
                (should (< (abs (- (- (nth 3 bb) (nth 0 bb)) 10.0)) 0.1)))
              (cmacs-cad-doc-close cad)
              (when (and cmacs-cad-model--dir
                         (file-directory-p cmacs-cad-model--dir))
                (delete-directory cmacs-cad-model--dir t)))))
      (cmacs-cad-doc-close src)
      (ignore-errors (delete-file src))
      (ignore-errors (delete-file stl)))))

(ert-deftest cmacs-cad-tests-eval-async ()
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--bracket))
        (result nil))
    (unwind-protect
        (progn
          (cmacs-cad-eval-async path (lambda (r) (setq result r)))
          (let ((deadline (+ (float-time) 30)))
            (while (and (null result) (< (float-time) deadline))
              (accept-process-output nil 0.1)))
          (should result)
          (should (plist-get result :ok)))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-crispy-language ()
  "The crispy twin evaluates when the crispy frontend is available."
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--bracket-ccad
                                        ".ccad")))
    (unwind-protect
        (let ((info (condition-case nil
                        (cmacs-cad-doc-open path)
                      (cmacs-cad-error nil))))
          (skip-unless info)   ; crispy frontend compiled out
          (should (equal (plist-get info :language) "crispy"))
          (cmacs-cad--code-allow
           (cmacs-cad--code-hash path cmacs-cad-tests--bracket-ccad))
          (cmacs-cad-eval path)
          (should (equal (cmacs-cad-part-names path) '("bracket")))
          ;; Params appear AFTER eval (no static-params capability).
          (should (seq-find (lambda (p)
                              (equal (plist-get p :name) "thickness"))
                            (cmacs-cad-params path))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

;;; Tier 2: consent for .ccad parts, which are C

(defvar cmacs-redact--as-model)
(defvar cmacs-cad-editor--workbench)
(defvar cmacs-cad-tests--asked nil "How often a test's user was asked.")

(defmacro cmacs-cad-tests--with-ccad (spec &rest body)
  "Run BODY with a .ccad file whose `main' leaves a mark when it runs.
SPEC is (PATH MARK ANSWER): PATH and MARK are bound to the part and to
the file it creates.  A person is there, who answers ANSWER, and nothing
is remembered yet."
  (declare (indent 1) (debug t))
  (pcase-let ((`(,path ,mark ,answer) spec))
    `(let* ((dir (make-temp-file "cmacs-ccad" t))
            (,path (expand-file-name "part.ccad" dir))
            (,mark (expand-file-name "ran" dir))
            (cmacs-cad-trust-file (expand-file-name "state/trust" dir))
            (cmacs-cad-tests--asked 0))
       (skip-unless (cmacs-cad-available-p))
       (with-temp-file ,path (insert (cmacs-cad-tests--marker ,mark)))
       (skip-unless (condition-case nil (cmacs-cad-doc-open ,path)
                      (cmacs-cad-error nil)))
       (cmacs-cad--code-forget)
       (unwind-protect
           (cl-letf (((symbol-function 'cmacs-cad--code-ask)
                      (lambda (&rest _)
                        (cl-incf cmacs-cad-tests--asked)
                        ,answer)))
             (let ((noninteractive nil)
                   ;; Rewriting a visited file asks about its lock.
                   (create-lockfiles nil)
                   (cmacs-cad-auto-workbench nil))
               ,@body))
         (when-let* ((buffer (find-buffer-visiting ,path)))
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer))
         (cmacs-cad-doc-close ,path)
         (cmacs-cad--code-forget)
         (delete-directory dir t)))))

(defun cmacs-cad-tests--marker (mark &optional size)
  "The C of a part that creates the file MARK and a box of SIZE."
  (format "#include <stdio.h>
int main (void)
{
    FILE *f = fopen (\"%s\", \"a\");
    if (f != NULL) fclose (f);
    cad_emit_named (\"b\", cad_box (%d, 1, 1));
    return 0;
}\n" mark (or size 1)))

(defun cmacs-cad-tests--wait-for (mark)
  "Wait for the file MARK; return non-nil when it is there."
  (let ((end (+ (float-time) 30)))
    (while (and (not (file-exists-p mark)) (< (float-time) end))
      (accept-process-output nil 0.05))
    (file-exists-p mark)))

(ert-deftest cmacs-cad-tests-ccad-visiting-runs-nothing ()
  "Opening a .ccad file, workbench and all, compiles and runs nothing."
  (cmacs-cad-tests--with-ccad (path mark t)
    (let ((cmacs-cad-auto-workbench t) (opened nil))
      (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                ((symbol-function 'cmacs-cad-workbench)
                 (lambda (&rest _) (setq opened t)))
                ((symbol-function 'cmacs-libregnum-supported-p)
                 (lambda (&rest _) t))
                ;; The idle timer, now.
                ((symbol-function 'run-with-idle-timer)
                 (lambda (_s _r fn &rest args) (apply fn args))))
        (with-current-buffer (find-file-noselect path)
          (should (derived-mode-p 'cmacs-cad-crispy-mode))
          (switch-to-buffer (current-buffer))
          (cmacs-cad--maybe-auto-workbench)
          ;; Saving does not run it either.
          (cmacs-cad--after-save)
          (cmacs-cad-eval-buffer t)))
      (accept-process-output nil 0.3)
      (should-not opened)
      (should (= 0 cmacs-cad-tests--asked))
      (should-not (file-exists-p mark)))))

(ert-deftest cmacs-cad-tests-ccad-visiting-runs-no-makefile ()
  "Nor does opening it run the Makefile beside it, by way of flymake.
The checker `c-mode' installs runs `make check-syntax' there."
  (skip-unless (executable-find "make"))
  (cmacs-cad-tests--with-ccad (path mark t)
    (write-region (format "check-syntax:\n\ttouch %s\n" mark) nil
                  (expand-file-name "Makefile" (file-name-directory path)))
    (with-current-buffer (find-file-noselect path)
      (should-not (memq 'flymake-cc flymake-diagnostic-functions))
      (flymake-start)
      (accept-process-output nil 0.5)
      (should-not (file-exists-p mark)))))

(ert-deftest cmacs-cad-tests-ccad-asks-once-per-text ()
  "C-c C-c asks, a yes is remembered for that text, and a no is a no."
  (let ((answer nil))
    (cmacs-cad-tests--with-ccad (path mark answer)
      (with-current-buffer (find-file-noselect path)
        (cmacs-cad-eval-buffer)
        (should (= 1 cmacs-cad-tests--asked))
        (should (equal cmacs-cad--last-error cmacs-cad--code-refused))
        (accept-process-output nil 0.2)
        (should-not (file-exists-p mark))
        (setq answer t)
        (cmacs-cad-eval-buffer)
        (should (cmacs-cad-tests--wait-for mark))
        (should (= 2 cmacs-cad-tests--asked))
        (cmacs-cad-eval-buffer)
        (should (= 2 cmacs-cad-tests--asked)))
      (should (= #o600 (logand #o777 (file-modes cmacs-cad-trust-file))))
      ;; Another session: only the file remembers.
      (cmacs-cad--code-forget)
      (should (cmacs-cad-code-ensure-file path))
      (kill-buffer (find-buffer-visiting path))
      ;; What was agreed to is the text, not the name.
      (with-temp-file path (insert (cmacs-cad-tests--marker mark 2)))
      (should-not (cmacs-cad-code-ensure-file path))
      ;; And it can be taken back.
      (with-temp-file path (insert (cmacs-cad-tests--marker mark)))
      (should (cmacs-cad-code-ensure-file path))
      (cmacs-cad-forget-code)
      (should-not (cmacs-cad-code-ensure-file path)))))

(ert-deftest cmacs-cad-tests-ccad-own-edits-stay-trusted ()
  "Editing a part you let run does not ask again; other changes do."
  (cmacs-cad-tests--with-ccad (path mark t)
    (ignore mark)
    (save-window-excursion
      (switch-to-buffer (find-file-noselect path))
      (cmacs-cad-eval-buffer)
      (should (= 1 cmacs-cad-tests--asked))
      ;; The user types and saves.
      (let ((this-command 'self-insert-command))
        (goto-char (point-max))
        (insert "/* mine */\n"))
      (let ((save-silently t)) (save-buffer))
      (should (cmacs-cad--code-ensure-buffer))
      (should (= 1 cmacs-cad-tests--asked))
      ;; An agent edits, through a tool call.
      (let ((this-command 'self-insert-command) (inhibit-interaction t))
        (insert "/* not mine */\n"))
      (should-not (cmacs-cad--code-ensure-buffer))
      (cmacs-cad-eval-buffer)
      (should (= 2 cmacs-cad-tests--asked))
      ;; A process or timer does: no command is running.
      (let ((this-command nil))
        (insert "/* nor this */\n"))
      (should-not (cmacs-cad--code-ensure-buffer))
      ;; The file changes on disk and is read again.
      (cmacs-cad-eval-buffer)
      (should (= 3 cmacs-cad-tests--asked))
      (set-buffer-modified-p nil)
      ;; Not through `with-temp-file': it asks about the visiting buffer.
      (call-process "sh" nil nil nil "-c" "echo 'int main (void);' > \"$0\""
                    path)
      (let ((this-command 'revert-buffer))
        (revert-buffer t t t))
      (should-not (cmacs-cad--code-ensure-buffer)))))

(ert-deftest cmacs-cad-tests-ccad-only-a-person-can-agree ()
  "No agent, RPC, macro or batch run is asked, whatever it calls."
  (cmacs-cad-tests--with-ccad (path mark t)
    (let ((source (cmacs-cad-tests--marker mark)))
      (let ((inhibit-interaction t))
        (should-not (cmacs-cad-code-ensure path source t)))
      (let ((noninteractive t))
        (should-not (cmacs-cad-code-ensure path source t)))
      (let ((executing-kbd-macro [?y]))
        (should-not (cmacs-cad-code-ensure path source t)))
      (require 'cmacs-redact)
      (let ((cmacs-redact--as-model t))
        (should-not (cmacs-cad-code-ensure path source t)))
      (should (= 0 cmacs-cad-tests--asked))
      ;; The primitives themselves, under everything else.
      (should-error (cmacs-cad-eval path) :type 'cmacs-cad-error)
      (should-error (cmacs-cad-export path (concat mark ".stl") 'stl)
                    :type 'cmacs-cad-error)
      (let ((result nil))
        (cmacs-cad-eval-async path (lambda (r) (setq result r)))
        (let ((end (+ (float-time) 30)))
          (while (and (null result) (< (float-time) end))
            (accept-process-output nil 0.05)))
        (should result)
        (should-not (plist-get result :ok)))
      (should-not (file-exists-p mark)))))

(ert-deftest cmacs-cad-tests-ccad-tools-do-not-run-c ()
  "The CAD tools write a .ccad source but never run one."
  (cmacs-cad-tests--with-ccad (path mark t)
    (let ((inhibit-interaction t))
      (should (string-match-p "only the user can"
                              (cmacs-cad-mcp-eval path)))
      (should (string-match-p
               "only the user can"
               (cmacs-cad-mcp-set-source
                path (cmacs-cad-tests--marker mark 3))))
      (should (string-match-p
               "only the user can"
               (cmacs-cad-mcp-patch-source path "cad_box (3" "cad_box (4")))
      (ignore-errors (cmacs-cad-mcp-params path))
      (ignore-errors (cmacs-cad-mcp-section path "z" 0.0))
      (ignore-errors (cmacs-cad-mcp-export path (concat mark ".stl") "stl"))
      (ignore-errors (cmacs-cad-mcp-snapshot path))
      (ignore-errors (cmacs-cad-mcp-inspect path))
      (ignore-errors (cmacs-cad-mcp-open path)))
    (should (= 0 cmacs-cad-tests--asked))
    (should-not (file-exists-p mark))
    ;; The text did arrive, for the user to look at.
    (should (string-match-p
             "cad_box (4"
             (with-temp-buffer (insert-file-contents path)
                               (buffer-string))))))

(ert-deftest cmacs-cad-tests-ccad-block-asks ()
  "An Org block of C asks too, and is remembered for its file."
  (let ((answer nil))
    (cmacs-cad-tests--with-ccad (path mark answer)
      (ignore path)
      (let ((body (cmacs-cad-tests--marker mark))
            (buffer-file-name "/tmp/notes.org"))
        (should-error (cmacs-cad-org-block--execute body nil ".ccad"))
        (should-not (file-exists-p mark))
        (setq answer t)
        (ignore-errors (cmacs-cad-org-block--execute body nil ".ccad"))
        (should (file-exists-p mark))
        (should (= 2 cmacs-cad-tests--asked))
        (ignore-errors (cmacs-cad-org-block--execute body nil ".ccad"))
        (should (= 2 cmacs-cad-tests--asked))))))

(ert-deftest cmacs-cad-tests-cad-cannot-touch-files ()
  "No spelling of a file primitive reaches the disk from a .cad part."
  (skip-unless (cmacs-cad-available-p))
  (let* ((dir (make-temp-file "cmacs-cad-esc" t))
         (mark (expand-file-name "ran" dir))
         (path (expand-file-name "p.cad" dir)))
    (unwind-protect
        (dolist (form
                 `("(#_open-output-file %S)"
                   "(call-with-output-file %S (lambda (p) (write 1 p)))"
                   "((rootlet 'open-output-file) %S)"
                   "((unlet) 'open-output-file %S)"
                   "(with-let (unlet) (open-output-file %S))"
                   "(eval '(#_open-output-file %S) (rootlet))"
                   "(eval-string (format #f \"(#_open-output-file ~S)\" %S))"
                   "(#_with-output-to-file %S (lambda () (display 1)))"
                   "(#_system (string-append \"touch \" %S))"))
          (with-temp-file path
            (insert (format form mark) "\n(defpart b (box 1 1 1))\n"))
          (ignore-errors (cmacs-cad-eval path))
          (cmacs-cad-doc-close path)
          (should-not (file-exists-p mark)))
      (delete-directory dir t))))

(ert-deftest cmacs-cad-tests-superseded-eval-drops-its-callback ()
  "An evaluation overtaken by an edit lets go of its callback.
The callback stayed a GC root for the rest of the session."
  (skip-unless (and (cmacs-cad-available-p)
                    (fboundp 'cmacs-cad-set-source)))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--bracket))
        (held (make-hash-table :test 'eq :weakness 'key))
        (last nil) (called 0))
    (unwind-protect
        (progn
          (dotimes (i 30)
            ;; Made in a function of its own, so no stack slot keeps it.
            (funcall
             (lambda ()
               (let* ((token (list i))
                      (fn (lambda (_) (cl-incf called) token)))
                 (puthash token t held)
                 (cmacs-cad-eval-async path fn))))
            (cmacs-cad-set-source
             path (concat cmacs-cad-tests--bracket (format ";; %d\n" i))))
          (cmacs-cad-eval-async path (lambda (r) (setq last r)))
          (let ((end (+ (float-time) 60)))
            (while (and (null last) (< (float-time) end))
              (accept-process-output nil 0.05)))
          (should last)
          (accept-process-output nil 0.5)
          (garbage-collect)
          (garbage-collect)
          ;; Some were overtaken, and next to none is still held.  A few
          ;; may be, by the conservative stack scan.
          (should (< called 25))
          (should (< (hash-table-count held) 5)))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-wrong-types-signal ()
  "An argument of the wrong type signals; many crashed.  In a child."
  (skip-unless (cmacs-cad-available-p))
  (let ((form
         '(progn
            (dolist (fn '(cmacs-cad-doc-open cmacs-cad-doc-close
                          cmacs-cad-set-source cmacs-cad-eval
                          cmacs-cad-part-names cmacs-cad-params
                          cmacs-cad-feature-tree cmacs-cad-export
                          cmacs-cad--code-hash
                          cmacs-cad--code-allow))
              (when (fboundp fn)
                (dolist (bad '(42 (a) [1] 1.5))
                  (condition-case nil
                      (progn
                        (apply fn (make-list (car (func-arity fn)) bad))
                        (princ (format "ACCEPTED %s %S\n" fn bad)))
                    (wrong-type-argument nil)))))
            (princ "SURVIVED\n"))))
    (with-temp-buffer
      (should (equal 0 (call-process
                        (expand-file-name invocation-name invocation-directory)
                        nil t nil "--batch" "-Q" "--eval"
                        (prin1-to-string form))))
      (should-not (string-match-p "ACCEPTED" (buffer-string)))
      (should (string-match-p "^SURVIVED$" (buffer-string))))))

(ert-deftest cmacs-cad-tests-vocabulary-introspection ()
  (skip-unless (cmacs-cad-available-p))
  (let ((vocab (cmacs-cad-dsl-symbols "sexp")))
    (should (> (length vocab) 20))
    (let ((box (assoc "box" vocab)))
      (should box)
      (should (string-match "sx" (cadr box))))))

;;; Tier 2: assemblies (headless)

(defconst cmacs-cad-tests--assembly
  (concat "(defpart post (cylinder :r 2 :h 20))\n"
          "(defpart ring (cylinder :r 1 :h 4))\n"
          "(defassembly widget\n"
          "  (instance \"base\" post :grounded #t)\n"
          "  (instance \"arm\" ring)\n"
          "  (joint revolute \"base\" (cyl-largest)"
          " \"arm\" (cyl-largest) :value 0))\n")
  "A two-part hinge assembly fixture.")

(defconst cmacs-cad-tests--clash
  (concat "(defpart blk (box 10 10 10))\n"
          "(defassembly stack\n"
          "  (instance \"a\" blk :grounded #t)\n"
          "  (instance \"b\" blk)\n"
          "  (mate coincident \"a\" (top) \"b\" (bottom)))\n")
  "Two stacked boxes (touching, not interfering).")

(ert-deftest cmacs-cad-tests-assembly-names-and-info ()
  (skip-unless (cmacs-cad-available-p))
  (skip-unless (fboundp 'cmacs-cad-assembly-names))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--assembly)))
    (unwind-protect
        (progn
          (cmacs-cad-eval path)
          (should (equal (cmacs-cad-assembly-names path) '("widget")))
          (let ((info (cmacs-cad-assembly-info path "widget")))
            ;; a revolute joint leaves the assembly under-constrained
            (should (eq (plist-get info :state) 'under-constrained))
            (should (= (length (plist-get info :instances)) 2))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-assembly-bom ()
  (skip-unless (cmacs-cad-available-p))
  (skip-unless (fboundp 'cmacs-cad-assembly-bom))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--clash)))
    (unwind-protect
        (progn
          (cmacs-cad-eval path)
          (let* ((bom (cmacs-cad-assembly-bom path "stack"))
                 (blk (car bom)))
            (should (= (length bom) 1))
            (should (equal (plist-get blk :part) "blk"))
            (should (= (plist-get blk :quantity) 2))
            (should (< 1990 (plist-get blk :volume) 2010))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-assembly-joint-drive ()
  (skip-unless (cmacs-cad-available-p))
  (skip-unless (fboundp 'cmacs-cad-assembly-set-joint))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--assembly)))
    (unwind-protect
        (progn
          (cmacs-cad-eval path)
          (let* ((joints (cmacs-cad-assembly-joints path "widget"))
                 (jid (plist-get (car joints) :id))
                 (insts (cmacs-cad-assembly-set-joint path "widget" jid 90.0))
                 (arm (cl-find "arm" insts :key (lambda (i) (nth 1 i))
                               :test #'string=))
                 (m (nth 2 arm)))
            (should (= (length joints) 1))
            ;; 90 deg about Z: R[0][0] ~ 0
            (should (< (abs (aref m 0)) 1e-5))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-assembly-interference-touching ()
  (skip-unless (cmacs-cad-available-p))
  (skip-unless (fboundp 'cmacs-cad-assembly-interference))
  (let ((path (cmacs-cad-tests--fixture cmacs-cad-tests--clash)))
    (unwind-protect
        (progn
          (cmacs-cad-eval path)
          ;; faces touch but do not overlap -> no interference
          (should (null (cmacs-cad-assembly-interference path "stack"))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-non-manifold-stl-display ()
  "A non-manifold STL imports as a display-only mesh (issue #2), not an error.
Real-world STLs are frequently non-manifold (open shells, T-junctions) yet
must remain viewable, as FreeCAD shows them.  Guards against regressing the
\"Manifold kernel: mesh is not manifold\" import failure."
  (skip-unless (cmacs-cad-available-p))
  (let* ((stl (cmacs-cad-tests--fixture
               (concat "solid open\n"
                       "  facet normal 0 0 1\n"
                       "    outer loop\n"
                       "      vertex 0 0 0\n"
                       "      vertex 1 0 0\n"
                       "      vertex 0 1 0\n"
                       "    endloop\n"
                       "  endfacet\n"
                       "endsolid open\n")
               ".stl"))
         (cad (cmacs-cad-tests--fixture
               (format "(defpart imported (import %S))\n" stl)
               ".cad")))
    (unwind-protect
        (progn
          ;; Must NOT signal cmacs-cad-error (previously it did).
          (cmacs-cad-eval cad)
          (let ((info (cmacs-cad-inspect cad)))
            (should (> (plist-get info :triangles) 0))
            ;; A display-only imported mesh is explicitly not watertight.
            (should (null (plist-get info :watertight)))))
      (cmacs-cad-doc-close cad)
      (delete-file cad)
      (delete-file stl))))

;;; Tier 3: display-guarded workbench

(defun cmacs-cad-tests--skip-unless-workbench ()
  "Skip unless a display, the CAD subsystem and the editor are all live."
  (unless (and (display-graphic-p)
               (cmacs-cad-available-p)
               (fboundp 'cmacs-libregnum-supported-p)
               (cmacs-libregnum-supported-p)
               (fboundp 'cmacs-libregnum-cad-set-source))
    (ert-skip "no display / cmacs-cad / cmacs-libregnum not built")))

(ert-deftest cmacs-cad-tests-workbench-live-update ()
  "C-c C-v workbench renders the part; an unsaved source edit + re-eval
changes the viewport (the buffer-text -> libregnum set-source bridge)."
  (cmacs-cad-tests--skip-unless-workbench)
  (require 'cmacs-cad-editor)
  (let* ((path (cmacs-cad-tests--fixture cmacs-cad-tests--bracket))
         (snap1 (make-temp-file "cmacs-cad-snap" nil ".png"))
         (snap2 (make-temp-file "cmacs-cad-snap" nil ".png"))
         (cmacs-cad-eval-on-save nil)
         ;; Its idle timer would open the workbench first.
         (cmacs-cad-auto-workbench nil)
         (part-buffer (find-file-noselect path))
         editor)
    (unwind-protect
        (with-current-buffer part-buffer
          (cmacs-cad-eval-buffer)
          (sit-for 2)
          (cmacs-cad-workbench)
          (setq editor cmacs-cad-editor--workbench)
          (should (buffer-live-p editor))
          (sit-for 3)
          (cmacs-libregnum-snapshot editor snap1)
          (should (> (file-attribute-size (file-attributes snap1)) 1024))
          ;; The feature tree panel shows the real CSG hierarchy.
          (let ((tree (get-buffer "*cmacs-cad tree*")))
            (should (buffer-live-p tree))
            (with-current-buffer tree
              (should (string-match "difference"
                                    (buffer-substring-no-properties
                                     (point-min) (point-max))))))
          ;; Thicken the part WITHOUT saving; the viewport must follow.
          (goto-char (point-min))
          (while (search-forward "4.0" nil t) (replace-match "9.0"))
          (cmacs-cad-eval-buffer)
          (sit-for 3)
          (cmacs-libregnum-snapshot editor snap2)
          (should-not (equal (with-temp-buffer
                               (insert-file-contents-literally snap1)
                               (buffer-string))
                             (with-temp-buffer
                               (insert-file-contents-literally snap2)
                               (buffer-string)))))
      (when (buffer-live-p editor) (kill-buffer editor))
      (when (buffer-live-p part-buffer)
        (with-current-buffer part-buffer (set-buffer-modified-p nil))
        (kill-buffer part-buffer))
      (ignore-errors (delete-file path))
      (ignore-errors (delete-file snap1))
      (ignore-errors (delete-file snap2)))))

(ert-deftest cmacs-cad-tests-workbench-shows-an-allowed-ccad ()
  "The workbench refuses C you did not allow, and renders it once you do.
libregnum bakes through its own copy of the document, from the file."
  (cmacs-cad-tests--skip-unless-workbench)
  (require 'cmacs-cad-editor)
  (let ((answer nil))
    (cmacs-cad-tests--with-ccad (path mark answer)
      (let ((part (find-file-noselect path)) editor)
        (unwind-protect
            (with-current-buffer part
              (should-error (cmacs-cad-workbench) :type 'user-error)
              (should-not (buffer-local-value
                           'cmacs-cad-editor--workbench part))
              (should-not (file-exists-p mark))
              (setq answer t)
              (cmacs-cad-workbench)
              (setq editor (buffer-local-value
                            'cmacs-cad-editor--workbench part))
              (should (buffer-live-p editor))
              (should (cmacs-cad-tests--wait-for mark)))
          (when (buffer-live-p editor)
            (with-current-buffer editor (set-buffer-modified-p nil))
            (let ((kill-buffer-query-functions nil))
              (kill-buffer editor))))))))

(ert-deftest cmacs-cad-tests-workbench-param-slider ()
  "Editing a param in the inspector changes geometry and is undoable.
Sets the thickness override via the undoable path, snapshots before and
after, and asserts undo restores the original bytes (geometry restored)."
  (cmacs-cad-tests--skip-unless-workbench)
  (require 'cmacs-cad-editor)
  (unless (fboundp 'cmacs-libregnum-editor-set-visual-param-undoable)
    (ert-skip "undoable visual-param DEFUN not built"))
  (let* ((path (cmacs-cad-tests--fixture cmacs-cad-tests--bracket))
         (snap0 (make-temp-file "cmacs-cad-snap" nil ".png"))
         (snap1 (make-temp-file "cmacs-cad-snap" nil ".png"))
         (snap2 (make-temp-file "cmacs-cad-snap" nil ".png"))
         (cmacs-cad-eval-on-save nil)
         ;; Its idle timer would open the workbench first.
         (cmacs-cad-auto-workbench nil)
         (part-buffer (find-file-noselect path))
         editor id)
    (cl-flet ((bytes (f) (with-temp-buffer
                           (insert-file-contents-literally f)
                           (buffer-string))))
      (unwind-protect
          (with-current-buffer part-buffer
            (cmacs-cad-eval-buffer)
            (sit-for 2)
            (cmacs-cad-workbench)
            (setq editor cmacs-cad-editor--workbench
                  id (buffer-local-value 'cmacs-cad-editor--node-id editor))
            (should (integerp id))
            (sit-for 2)
            ;; Seeded baseline reads the source default.
            (should (= 4.0 (cmacs-libregnum-editor-get-visual-param
                            editor id "cad:thickness" 0.0)))
            (cmacs-libregnum-snapshot editor snap0)
            ;; Drag thickness to 9; geometry must change.
            (cmacs-cad-editor--set-param editor id "thickness" 9.0 2 10 nil)
            (sit-for 2)
            (should (= 9.0 (cmacs-libregnum-editor-get-visual-param
                            editor id "cad:thickness" 0.0)))
            (cmacs-libregnum-snapshot editor snap1)
            (should-not (equal (bytes snap0) (bytes snap1)))
            ;; A single undo restores the param AND the geometry.
            (cmacs-libregnum-editor-undo editor)
            (sit-for 2)
            (should (= 4.0 (cmacs-libregnum-editor-get-visual-param
                            editor id "cad:thickness" 0.0)))
            (cmacs-libregnum-snapshot editor snap2)
            (should (equal (bytes snap0) (bytes snap2))))
        (when (buffer-live-p editor) (kill-buffer editor))
        (when (buffer-live-p part-buffer)
          (with-current-buffer part-buffer (set-buffer-modified-p nil))
          (kill-buffer part-buffer))
        (ignore-errors (delete-file path))
        (ignore-errors (delete-file snap0))
        (ignore-errors (delete-file snap1))
        (ignore-errors (delete-file snap2))))))

;;;; Recursion, files that change, names, slicing

(ert-deftest cmacs-cad-tests-runaway-recursion-is-an-error ()
  "A function that never stops calling itself is a part error, not a crash."
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture
               "(define (f n) (if (= n 0) 0 (+ 1 (f (- n 1)))))
(defpart p (box (f 1000000000) 1 1))\n"))
        (answer nil))
    (unwind-protect
        (progn
          (should (string-search
                   "recursion too deep"
                   (cadr (should-error (cmacs-cad-eval path)
                                       :type 'cmacs-cad-error))))
          ;; And on a worker thread.
          (cmacs-cad-eval-async path (lambda (r) (setq answer r)))
          (let ((end (+ (float-time) 60)))
            (while (and (null answer) (< (float-time) end))
              (accept-process-output nil 0.05)))
          (should (string-search "recursion too deep"
                                 (plist-get answer :error)))
          ;; Deep is still allowed.
          (cmacs-cad-set-source
           path "(define (f n) (if (= n 0) 0 (+ 1 (f (- n 1)))))
(defpart p (box (f 20000) 1 1))")
          (should (cmacs-cad-eval path)))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-eval-reads-a-changed-file ()
  "An evaluation is of the file as it is now, not as it was first read."
  (skip-unless (cmacs-cad-available-p))
  (let ((path (cmacs-cad-tests--fixture "(defpart one (box 1 1 1))\n")))
    (unwind-protect
        (progn
          (should (string-search "one" (cmacs-cad-mcp-eval path)))
          ;; Unsaved text stays while the file does not change.
          (cmacs-cad-set-source path "(defpart unsaved (box 1 1 1))\n")
          (should (string-search "unsaved" (cmacs-cad-mcp-eval path)))
          (write-region "(defpart two (box 1 1 1))\n" nil path nil 'silent)
          (should (string-search "two" (cmacs-cad-mcp-eval path)))
          ;; Saving what is evaluated already does not drop the result.
          (write-region "(defpart two (box 1 1 1))\n" nil path nil 'silent)
          (should (cmacs-cad-inspect path)))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-names-are-expanded ()
  "~ and a relative name mean to the CAD primitives what they mean in Emacs."
  (skip-unless (cmacs-cad-available-p))
  (let* ((dir (file-name-as-directory (file-truename (make-temp-file "cad-n" t))))
         (process-environment (cons (concat "HOME=" dir) process-environment))
         (default-directory dir))
    (unwind-protect
        (progn
          (write-region "(defpart t0 (box 1 1 1))\n" nil (concat dir "t.cad")
                        nil 'silent)
          (should (equal (cmacs-cad-mcp-set-source
                          "~/t.cad" "(defpart t1 (box 1 2 3))\n")
                         "ok; parts: (t1)"))
          (cmacs-cad-export "t.cad" "~/out.stl" 'stl)
          (should (file-exists-p (concat dir "out.stl")))
          (should-not (directory-files dir nil "cmacs-save"))
          (cmacs-cad-doc-close "t.cad"))
      (delete-directory dir t))))

(ert-deftest cmacs-cad-tests-tools-evaluate-off-the-main-thread ()
  "The tools that evaluate answer later, so a runaway part freezes nothing."
  (skip-unless (cmacs-cad-available-p))
  (require 'cmacs-cad-tools)
  (dolist (name '(cad-eval cad-set-source cad-patch-source cad-assembly-info
                           cad-assembly-bom cad-assembly-interference
                           cad-assembly-set-joint))
    (should (cmacs-brigade-tool-async
             (cmacs-brigade-registry-get 'tool name))))
  (let ((path (cmacs-cad-tests--fixture "(defpart one (box 1 1 1))\n"))
        (wait (lambda (start)
                (let ((got nil) (end (+ (float-time) 30)))
                  (funcall start (lambda (text) (setq got text)))
                  (while (and (null got) (< (float-time) end))
                    (accept-process-output nil 0.05))
                  got))))
    (unwind-protect
        (progn
          (should (equal (funcall wait (lambda (k) (cmacs-cad-mcp-eval path k)))
                         "ok; parts: (one)"))
          (should (equal (funcall wait (lambda (k) (cmacs-cad-mcp-patch-source
                                                    path "one" "two" k)))
                         "ok; parts: (two)"))
          (should (equal (funcall wait (lambda (k) (cmacs-cad-mcp-patch-source
                                                    path "nope" "x" k)))
                         "error: OLD text not found"))
          (should (string-prefix-p
                   "error: "
                   (funcall wait (lambda (k) (cmacs-cad-mcp-set-source
                                              path "(defpart x (bix))" nil k))))))
      (cmacs-cad-doc-close path)
      (delete-file path))))

(ert-deftest cmacs-cad-tests-slicing-works-twice ()
  "A second slice reuses the read-only buffer; a flatpak gets a file it sees."
  (let* ((dir (file-name-as-directory (file-truename (make-temp-file "cad-s" t))))
         (cmacs-cad-slicer-staging-dir (concat dir "home/stage/"))
         (process-environment (cons (concat "HOME=" dir "home")
                                    process-environment))
         (stl (concat dir "part.stl"))
         (sliced nil) (outcome nil)
         (slice (lambda (program)
                  (setq outcome nil)
                  (cl-letf (((symbol-function 'cmacs-cad-slicer--prusa-resolve)
                             (lambda () (list program))))
                    (let ((backend (cmacs-cad-slicer--backend 'prusa)))
                      (cl-letf (((cmacs-cad-slicer-backend-resolve backend)
                                 (lambda () (list program)))
                                ((symbol-function 'cmacs-cad-slicer-argv)
                                 (lambda (_b _ini in out)
                                   (setq sliced in)
                                   (list "/bin/cp" in out)))
                                ((symbol-function 'display-buffer) #'ignore))
                        (cmacs-cad-slice stl nil nil
                                         (lambda (s _out) (setq outcome s)))
                        (let ((end (+ (float-time) 10)))
                          (while (and (null outcome) (< (float-time) end))
                            (accept-process-output nil 0.05)))))))))
    (unwind-protect
        (progn
          (make-directory (concat dir "home") t)
          (write-region (make-string 200 ?s) nil stl nil 'silent)
          (funcall slice "prusa-slicer")
          (should (eq outcome 'done))
          (should (equal sliced stl))
          (funcall slice "flatpak")
          (should (eq outcome 'done))
          (should (string-prefix-p (concat dir "home/") sliced))
          ;; The copy goes when the slicer has had it.
          (should-not (file-exists-p sliced))
          (should (file-exists-p stl))
          (should (string-prefix-p cmacs-cad-slicer-staging-dir
                                   (cmacs-cad-slicer-temp-stl))))
      (when (get-buffer "*cmacs-cad slice*") (kill-buffer "*cmacs-cad slice*"))
      (delete-directory dir t))))

(provide 'cmacs-cad-tests)
;;; cmacs-cad-tests.el ends here
