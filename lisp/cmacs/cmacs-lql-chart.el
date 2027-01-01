;;; cmacs-lql-chart.el --- Charts of LQL results  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; Author: Zach Podbielniak
;; Keywords: data, tools
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;; CMacs is free software: you can redistribute it and/or modify it
;; under the terms of the GNU Affero General Public License as published
;; by the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; CMacs is distributed in the hope that it will be useful, but WITHOUT
;; ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
;; FITNESS FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public
;; License for more details.

;; You should have received a copy of the GNU Affero General Public
;; License along with CMacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A chart here is what a query's `chart' stage asked for, or what the
;; rows of a grid, an Org table or anything else suggest, kept with every
;; row it draws.  It can be drawn again at any size, in any theme and as
;; any other kind without the query being run again.
;;
;; On a graphical frame it is an SVG: hovering a point says what it is
;; and clicking one goes to its row.  In a terminal, or when Emacs has no
;; SVG, it is drawn with characters.  Either way the colours are the
;; current Emacs theme's, unless the query names a chart theme.
;;
;; This file is the part everything else uses: the object, the palette,
;; the drawing, and a buffer showing one chart.  The results grid's keys
;; are in cmacs-lql-chart-grid.el.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'image)
(require 'transient)
(require 'cmacs-lql)

(declare-function cmacs-lql--chart-new "cmacs-lql-defuns.c" (columns rows &optional spec))
(declare-function cmacs-lql--chart-respec "cmacs-lql-defuns.c" (id spec))
(declare-function cmacs-lql--chart-describe "cmacs-lql-defuns.c" (id))
(declare-function cmacs-lql--chart-draw "cmacs-lql-defuns.c" (id format &optional options))
(declare-function cmacs-lql--chart-free "cmacs-lql-defuns.c" (id))
(declare-function cmacs-lql--chart-themes "cmacs-lql-defuns.c" ())
(declare-function cmacs-lql-svg-to-png "cmacs-lql-defuns.c" (svg file))
(declare-function cmacs-gowl-palette-from-theme "cmacs-gowl-palette" ())

(defgroup cmacs-lql-chart nil
  "Charts of LQL results."
  :group 'cmacs-lql
  :prefix "cmacs-lql-chart-")

(defcustom cmacs-lql-chart-theme 'emacs
  "The colours charts are drawn in.
`emacs' takes them from the current Emacs theme and follows it when it
changes.  A string is the name of one of LQL's own chart themes (see
`cmacs-lql-chart-themes').  A query's own `chart ..., theme:' wins over
either."
  :type '(choice (const :tag "The Emacs theme's colours" emacs)
                 (string :tag "An LQL chart theme")))

(defcustom cmacs-lql-chart-style 'auto
  "How charts are drawn: `svg', `text', or `auto'.
`auto' is SVG on a graphical frame that can show one, else text."
  :type '(choice (const auto) (const svg) (const text)))

(defcustom cmacs-lql-chart-ascii nil
  "Non-nil draws text charts with ASCII only, for consoles without Braille."
  :type 'boolean)

(defcustom cmacs-lql-chart-max-points 20000
  "Most rows a chart that draws one mark per row may have.
Past this it is refused, with the advice to summarize: building a chart
cannot be interrupted, and a screen has fewer pixels than that anyway.
A histogram, a heatmap, a box plot or a density may have ten times as many."
  :type 'natnum)

(defcustom cmacs-lql-chart-max-hits 3000
  "Most points a chart may have and still be hovered and clicked.
Emacs looks an image's hot spots up one after another on every movement
of the mouse."
  :type 'natnum)

;;;; The object

(cl-defstruct (cmacs-lql-chart (:constructor cmacs-lql-chart--make)
                               (:copier nil))
  "A chart: ID names it to the C half; FINALIZER frees it there."
  id finalizer query)

(defun cmacs-lql-chart-adopt (id)
  "Take charge of chart ID, and free it when nothing refers to the result."
  (cmacs-lql-chart--make
   :id id :finalizer (make-finalizer (lambda () (cmacs-lql--chart-free id)))))

(defun cmacs-lql-chart-release (chart)
  "Give CHART's rows back now, and not when a collection gets to it.
Its rows are C memory, which a collection does not count."
  (cmacs-lql--chart-free (cmacs-lql-chart-id chart)))

(defun cmacs-lql-chart--spec-json (spec)
  "SPEC, a plist of chart settings, as the JSON the C half reads.
Values are strings, numbers, t, nil (\"not given\"), or lists of these;
:y may be one name, and :hlines numbers or (VALUE . LABEL)."
  (let (out)
    (cl-loop
     for (key value) on spec by #'cddr
     for name = (string-replace "-" "_" (substring (symbol-name key) 1))
     do (push (cons (intern name)
                    (pcase key
                      ((or :y :band)
                       (vconcat (if (stringp value) (list value) value)))
                      (:hlines
                       (vconcat
                        (mapcar (lambda (h)
                                  (if (consp h)
                                      (append (list (cons 'value (car h)))
                                              (and (cdr h)
                                                   (list (cons 'label (cdr h)))))
                                    h))
                                (ensure-list value))))
                      (:log-y (if value 1 0))
                      (_ (cond ((null value) "")
                               ((symbolp value) (symbol-name value))
                               (t value)))))
              out))
    (json-serialize (or (nreverse out) (make-hash-table)))))

(defun cmacs-lql-chart-from-rows (columns rows &optional spec)
  "Make a chart of ROWS, vectors under COLUMNS, an alist of (NAME . TYPE).
TYPE is LQL's name for the type, as in a result.  SPEC is a plist: :kind
:x :y :by :band :title :x-label :y-label :y-min :y-max :log-y :bins :mark
:hlines :facet :theme.  What it leaves out is inferred from the rows."
  (cmacs-lql--ensure)
  (let ((types (mapcar (lambda (c)
                         (cons (car c) (cmacs-lql--type-symbol (cdr c))))
                       columns)))
    (cmacs-lql-chart-adopt
     (cmacs-lql--chart-new
      (json-serialize
       (vconcat (mapcar (lambda (c) `((name . ,(car c))
                                      (type . ,(or (cdr c) "Any"))))
                        columns)))
      (json-serialize
       (vconcat (mapcar (lambda (row) (cmacs-lql--row-object row types))
                        (cmacs-lql--result-rows columns rows)))
       :null-object :null :false-object :false)
      (and spec (cmacs-lql-chart--spec-json spec))))))

(defun cmacs-lql-chart-with (chart spec)
  "A chart of CHART's rows, drawn as SPEC changes it.  CHART is left alone."
  (let ((new (cmacs-lql-chart-adopt
              (cmacs-lql--chart-respec (cmacs-lql-chart-id chart)
                                       (cmacs-lql-chart--spec-json spec)))))
    (setf (cmacs-lql-chart-query new) (cmacs-lql-chart-query chart))
    new))

(defun cmacs-lql-chart-describe (chart)
  "What CHART draws, as a plist (:kind :x :y :by ... :rows :columns)."
  (let ((doc (json-parse-string
              (cmacs-lql--chart-describe (cmacs-lql-chart-id chart))
              :object-type 'plist :array-type 'list
              :null-object nil :false-object nil)))
    (plist-put doc :columns
               (mapcar (lambda (c) (cons (plist-get c :name) (plist-get c :type)))
                       (plist-get doc :columns)))))

;;;; Colours

(defun cmacs-lql-chart-themes ()
  "The names of LQL's chart themes."
  (cmacs-lql--ensure)
  (cmacs-lql--chart-themes))

(defun cmacs-lql-chart--rgb (hex)
  "HEX, \"#rrggbb\", as the number 0xRRGGBB."
  (string-to-number (substring hex 1) 16))

(defun cmacs-lql-chart--mix (a b part)
  "The colour PART of the way from A to B, both \"#rrggbb\"."
  (apply #'format "#%02x%02x%02x"
         (cl-loop for i in '(1 3 5)
                  for x = (string-to-number (substring a i (+ i 2)) 16)
                  for y = (string-to-number (substring b i (+ i 2)) 16)
                  collect (round (+ x (* part (- y x)))))))

(defun cmacs-lql-chart--contrast (a b)
  "How far apart A and B, \"#rrggbb\", are in lightness: the WCAG ratio."
  (cl-flet ((lum (hex)
              (cl-loop for i in '(1 3 5) for w in '(0.2126 0.7152 0.0722)
                       for c = (/ (string-to-number (substring hex i (+ i 2)) 16)
                                  255.0)
                       sum (* w (if (<= c 0.03928) (/ c 12.92)
                                  (expt (/ (+ c 0.055) 1.055) 2.4))))))
    (let ((x (lum a)) (y (lum b)))
      (/ (+ (max x y) 0.05) (+ (min x y) 0.05)))))

(defun cmacs-lql-chart--visible (hex bg fg)
  "HEX, moved towards FG until it can be told from BG."
  (let ((c hex) (n 0))
    (while (and (< (cmacs-lql-chart--contrast c bg) 2.6) (< n 8))
      (setq c (cmacs-lql-chart--mix c fg 0.2) n (1+ n)))
    c))

(defconst cmacs-lql-chart--fallback
  '((dark  "#89b4fa" "#fab387" "#a6e3a1" "#f38ba8" "#cba6f7" "#94e2d5" "#f9e2af" "#9399b2")
    (light "#1e66f5" "#fe640b" "#40a02b" "#d20f39" "#8839ef" "#179299" "#df8e1d" "#6c6f85"))
  "Series colours to fill in with where a theme gives none, or one twice.")

(defun cmacs-lql-chart-palette ()
  "The Emacs theme's colours for a chart.
A list (DARK BG FG MUTED GRID SERIES...), the colours \"#rrggbb\", eight
series.  The series are read from the faces `cmacs-gowl-palette-face-map'
names.  A colour the theme leaves out, gives two series alike, or makes
too near the background to see is replaced, so eight series are always
eight colours."
  (require 'cmacs-gowl-palette)
  (let* ((theme (cmacs-gowl-palette-from-theme))
         (get (lambda (name) (cdr (assoc name theme))))
         (bg (or (funcall get "base")
                 (if (eq (frame-parameter nil 'background-mode) 'light)
                     "#ffffff" "#1e1e2e")))
         (dark (< (cmacs-lql-chart--contrast bg "#000000")
                  (cmacs-lql-chart--contrast bg "#ffffff")))
         (fg (or (funcall get "text") (if dark "#cdd6f4" "#333333")))
         (fg (if (> (cmacs-lql-chart--contrast fg bg) 2.6) fg
               (if dark "#e8e8e8" "#202020")))
         (spare (copy-sequence (alist-get (if dark 'dark 'light)
                                          cmacs-lql-chart--fallback)))
         series)
    (cl-flet ((taken (c) (cl-some (lambda (s) (< (cmacs-lql-chart--distance c s) 60))
                                  series)))
      (dolist (name '("blue" "peach" "green" "red" "mauve" "teal" "yellow" "overlay"))
        (let ((c (funcall get name)))
          (when c (setq c (cmacs-lql-chart--visible c bg fg)))
          (when (or (null c) (taken c))
            (setq c (or (cl-find-if-not #'taken spare) (car spare)))
            (setq spare (remove c spare)))
          (setq series (append series (list c))))))
    (append (list dark bg fg
                  (cmacs-lql-chart--mix bg fg 0.6)
                  (cmacs-lql-chart--mix bg fg 0.15))
            series)))

(defun cmacs-lql-chart--distance (a b)
  "How different colours A and B look, roughly, 0 to 765."
  (let* ((c (cl-loop for i in '(1 3 5)
                     collect (cons (string-to-number (substring a i (+ i 2)) 16)
                                   (string-to-number (substring b i (+ i 2)) 16))))
         (d (mapcar (lambda (p) (- (car p) (cdr p))) c))
         (r (/ (+ (caar c) (cdar c)) 2.0)))
    (sqrt (+ (* (+ 2 (/ r 256)) (expt (nth 0 d) 2))
             (* 4 (expt (nth 1 d) 2))
             (* (+ 2 (/ (- 255 r) 256)) (expt (nth 2 d) 2))))))

(defun cmacs-lql-chart--theme-arg (theme)
  "THEME (`emacs' or a name) as the C half takes it."
  (if (stringp theme)
      theme
    (let ((p (cmacs-lql-chart-palette)))
      (vconcat (list (car p)) (mapcar #'cmacs-lql-chart--rgb (cdr p))))))

;;;; Drawing

(defun cmacs-lql-chart-svg-p ()
  "Non-nil when charts are drawn as SVG on the selected frame."
  (pcase cmacs-lql-chart-style
    ('text nil)
    ('svg t)
    (_ (and (display-graphic-p) (image-type-available-p 'svg)))))

(defun cmacs-lql-chart-svg (chart &optional width height theme)
  "Draw CHART as SVG, WIDTH by HEIGHT pixels, in THEME.
Return (SVG HITS WIDTH HEIGHT); HITS are [SHAPE X Y W H ROW LABEL]."
  (let ((r (cmacs-lql--chart-draw
            (cmacs-lql-chart-id chart) 'svg
            (list :width (or width 800) :height (or height 400)
                  :max-points cmacs-lql-chart-max-points
                  :max-hits cmacs-lql-chart-max-hits
                  :theme (cmacs-lql-chart--theme-arg
                          (or theme cmacs-lql-chart-theme))))))
    (cons (car r)
          (cons (json-parse-string (cadr r) :array-type 'array)
                (cddr r)))))

(defun cmacs-lql-chart-png (chart file &optional width height theme)
  "Draw CHART as a PNG, WIDTH by HEIGHT pixels in THEME, into FILE."
  (cmacs-lql-svg-to-png (car (cmacs-lql-chart-svg chart width height theme))
                        file))

(defun cmacs-lql-chart--areas (hits)
  "HITS as the hot spots of an image's :map.
Later hits are on top, and the first area that holds the mouse is the
one, so they go in backwards."
  (let (out)
    (cl-loop
     for h across hits
     do (push (list (if (= (aref h 0) 0)
                        ;; A point is small; what is hit is larger.
                        (cons 'circle (cons (cons (aref h 1) (aref h 2))
                                            (max 7 (aref h 3))))
                      (cons 'rect
                            (cons (cons (aref h 1) (aref h 2))
                                  (cons (+ (aref h 1) (max 3 (aref h 3)))
                                        (+ (aref h 2) (max 3 (aref h 4)))))))
                    'lql-mark
                    (list 'help-echo (aref h 6) 'pointer 'hand))
              out))
    out))

(defun cmacs-lql-chart-image (chart &optional width height theme)
  "CHART as an image, WIDTH by HEIGHT pixels, hoverable.
Its :lql-hits property is the hits."
  (pcase-let* ((`(,svg ,hits ,_w ,_h)
                (cmacs-lql-chart-svg chart width height theme)))
    ;; `:scale 1': the hot spots are in the drawing's own pixels.
    (create-image svg 'svg t :scale 1 :ascent 'center
                  :map (cmacs-lql-chart--areas hits)
                  :lql-hits hits)))

(defun cmacs-lql-chart--role-face (role palette)
  "The face of text ROLE, in PALETTE (as `cmacs-lql-chart-palette')."
  (let ((series (nthcdr 5 palette)))
    (cond ((<= 0 role 7) (list :foreground (nth role series)))
          ((= role 16) (list :foreground (nth 3 palette)))
          ((= role 17) (list :foreground (nth 3 palette)))
          ((= role 18) (list :foreground
                             (cmacs-lql-chart--mix (nth 1 palette) (nth 1 series) 0.6)))
          ((= role 19) 'bold)
          ((= role 20) (list :foreground (nth 3 series)))
          ((= role 21) (list :foreground (nth 3 palette))))))

(defun cmacs-lql-chart-text (chart &optional width height plain)
  "CHART drawn with characters, WIDTH columns by HEIGHT rows, in faces.
PLAIN non-nil leaves the faces out."
  (pcase-let* ((`(,text ,runs ,_w ,_h)
                (cmacs-lql--chart-draw
                 (cmacs-lql-chart-id chart) 'text
                 (list :width (or width 80) :height height
                       :max-points cmacs-lql-chart-max-points
                       :ascii cmacs-lql-chart-ascii)))
               (palette (and (not plain) (cmacs-lql-chart-palette))))
    (unless plain
      (cl-loop for r across (json-parse-string runs :array-type 'array)
               for face = (cmacs-lql-chart--role-face (aref r 2) palette)
               when face
               do (put-text-property (aref r 0) (+ (aref r 0) (aref r 1))
                                     'face face text)))
    text))

(defun cmacs-lql-chart-string (chart &optional columns rows)
  "CHART as a string to insert: the image, or the text.
COLUMNS and ROWS are its size in characters of the default font."
  (let ((columns (or columns 80)) (rows (or rows 18)))
    (if (cmacs-lql-chart-svg-p)
        (propertize
         ;; What is copied, searched or saved is the text.
         (cmacs-lql-chart-text chart columns rows t)
         'display (cmacs-lql-chart-image chart
                                         (* columns (frame-char-width))
                                         (* rows (frame-char-height)))
         'cmacs-lql-chart chart)
      (cmacs-lql-chart-text chart columns rows))))

;;;; A buffer showing one chart

(defvar-local cmacs-lql-chart--chart nil "The chart this buffer shows.")
(defvar-local cmacs-lql-chart--original nil "The chart as the query made it.")
(defvar-local cmacs-lql-chart--size nil "(WIDTH . HEIGHT) last drawn at.")
(defvar-local cmacs-lql-chart--timer nil "Pending redraw.")
(defvar-local cmacs-lql-chart--theme nil "This buffer's theme, or nil.")
(defvar-local cmacs-lql-chart-row-function nil
  "Function a click on a point calls with the number of its row.")
(defvar-local cmacs-lql-chart-rerun-function nil
  "Function `cmacs-lql-chart-rerun' calls to run the query again.")

(defun cmacs-lql-chart--window ()
  "A window showing the current buffer, or nil."
  (get-buffer-window (current-buffer) 'visible))

(defun cmacs-lql-chart-draw ()
  "Draw this buffer's chart, at the size of its window."
  (interactive)
  (let* ((window (or (cmacs-lql-chart--window) (selected-window)))
         (frame (window-frame window))
         (inhibit-read-only t)
         (cmacs-lql-chart-theme (or cmacs-lql-chart--theme
                                    cmacs-lql-chart-theme)))
    (when (timerp cmacs-lql-chart--timer)
      (cancel-timer cmacs-lql-chart--timer))
    (setq cmacs-lql-chart--timer nil
          cmacs-lql-chart--size (cons (window-body-width window t)
                                      (window-body-height window t)))
    (condition-case err
        (with-selected-frame frame
          (if (cmacs-lql-chart-svg-p)
              (let ((image (cmacs-lql-chart-image
                            cmacs-lql-chart--chart
                            (max 160 (- (window-body-width window t) 4))
                            (max 90 (- (window-body-height window t) 4)))))
                ;; The same character with a new picture on it: erasing
                ;; and inserting flickers while a window is dragged.
                (if (and (> (point-max) 1)
                         (get-text-property (point-min) 'cmacs-lql-chart))
                    (put-text-property (point-min) (1+ (point-min))
                                       'display image)
                  (erase-buffer)
                  (insert (propertize " " 'display image 'cmacs-lql-chart t))))
            (erase-buffer)
            (insert (cmacs-lql-chart-text
                     cmacs-lql-chart--chart
                     (max 20 (1- (window-body-width window)))
                     (max 5 (1- (window-body-height window)))))))
      (cmacs-lql-error
       (erase-buffer)
       (insert (propertize (cadr err) 'face 'error) "\n")))
    (set-window-start window (point-min))
    (goto-char (point-min))
    (let ((what (ignore-errors (cmacs-lql-chart-describe cmacs-lql-chart--chart))))
      (setq mode-line-process
            (list (format " [%s, %s rows]" (plist-get what :kind)
                          (plist-get what :rows))))
      (force-mode-line-update))))

(defun cmacs-lql-chart--schedule (buffer)
  "Redraw BUFFER soon."
  (with-current-buffer buffer
    (unless cmacs-lql-chart--timer
      (setq cmacs-lql-chart--timer
            (run-with-timer 0.08 nil
                            (lambda ()
                              (when (buffer-live-p buffer)
                                (with-current-buffer buffer
                                  (cmacs-lql-chart-draw)))))))))

(defun cmacs-lql-chart--resized (window)
  "Redraw WINDOW's chart when its size is not the one it was drawn at."
  (with-current-buffer (window-buffer window)
    (unless (equal cmacs-lql-chart--size
                   (cons (window-body-width window t)
                         (window-body-height window t)))
      (cmacs-lql-chart--schedule (current-buffer)))))

(defun cmacs-lql-chart--theme-changed (&rest _)
  "Redraw every chart on screen in the new theme's colours."
  (dolist (b (buffer-list))
    (when (eq (buffer-local-value 'major-mode b) 'cmacs-lql-chart-mode)
      (cmacs-lql-chart--schedule b))))

(add-hook 'enable-theme-functions #'cmacs-lql-chart--theme-changed)
(add-hook 'disable-theme-functions #'cmacs-lql-chart--theme-changed)

(defun cmacs-lql-chart--hit-at (hits x y)
  "The topmost of HITS that holds the pixel X, Y, or nil."
  (cl-loop for i downfrom (1- (length hits)) to 0
           for h = (aref hits i)
           for hx = (aref h 1) for hy = (aref h 2)
           when (if (= (aref h 0) 0)
                    (<= (+ (expt (- x hx) 2) (expt (- y hy) 2))
                        (expt (max 7 (aref h 3)) 2))
                  (and (<= hx x (+ hx (max 3 (aref h 3))))
                       (<= hy y (+ hy (max 3 (aref h 4))))))
           return h))

(defun cmacs-lql-chart-click (event)
  "Go to the row of the point EVENT is on."
  (interactive "e")
  (let* ((posn (event-start event))
         (xy (posn-object-x-y posn))
         (image (posn-image posn))
         (hit (and image xy
                   (cmacs-lql-chart--hit-at
                    (plist-get (cdr image) :lql-hits) (car xy) (cdr xy)))))
    (when (windowp (posn-window posn))
      (with-current-buffer (window-buffer (posn-window posn))
        (cond ((null hit))
              ((and (>= (aref hit 5) 0)
                    (functionp cmacs-lql-chart-row-function))
               (funcall cmacs-lql-chart-row-function (aref hit 5)))
              (t (message "%s" (aref hit 6))))))))

(defvar-keymap cmacs-lql-chart-mode-map
  :doc "Keymap for `cmacs-lql-chart-mode'."
  :parent special-mode-map
  "<lql-mark> <mouse-1>" #'cmacs-lql-chart-click
  "<lql-mark> <down-mouse-1>" #'ignore
  "?"   #'cmacs-lql-chart-menu
  "K"   #'cmacs-lql-chart-set-kind
  "x"   #'cmacs-lql-chart-set-x
  "y"   #'cmacs-lql-chart-set-y
  "b"   #'cmacs-lql-chart-set-by
  "s"   #'cmacs-lql-chart-set-facet
  "L"   #'cmacs-lql-chart-toggle-log
  "B"   #'cmacs-lql-chart-set-bins
  "R"   #'cmacs-lql-chart-add-line
  "t"   #'cmacs-lql-chart-set-title
  "T"   #'cmacs-lql-chart-set-theme
  "u"   #'cmacs-lql-chart-reset
  "E"   #'cmacs-lql-chart-export
  "g r" #'cmacs-lql-chart-rerun)

(define-derived-mode cmacs-lql-chart-mode special-mode "LQL-Chart"
  "Major mode of a buffer showing one LQL chart.
Hover a point to see what it is, click it to go to its row.

\\{cmacs-lql-chart-mode-map}"
  :group 'cmacs-lql-chart
  (setq-local cursor-type nil
              truncate-lines t
              line-spacing 0)
  (add-hook 'window-size-change-functions #'cmacs-lql-chart--resized nil t)
  (add-hook 'window-buffer-change-functions #'cmacs-lql-chart--resized nil t))

(with-eval-after-load 'cmacs-evil
  (cmacs-evil-setup-mode-map cmacs-lql-chart-mode-map 'cmacs-lql-chart-mode))

(defun cmacs-lql-chart-show (chart buffer &optional action select)
  "Show CHART in BUFFER, a buffer or its name, displayed by ACTION.
SELECT non-nil selects its window.  Return the buffer."
  (let ((buf (get-buffer-create buffer)))
    (with-current-buffer buf
      (unless (derived-mode-p 'cmacs-lql-chart-mode) (cmacs-lql-chart-mode))
      (setq cmacs-lql-chart--chart chart
            cmacs-lql-chart--original chart))
    (let ((window (display-buffer buf action)))
      (with-current-buffer buf (cmacs-lql-chart-draw))
      (when (and select window) (select-window window)))
    buf))

;;;; Changing what it draws

(defconst cmacs-lql-chart-kinds
  '("line" "area" "bar" "stacked_bar" "hbar" "scatter" "histogram"
    "heatmap" "sparkline" "box" "qq" "density" "errorbar" "residual"
    "roc" "scree" "survival" "forest")
  "The kinds of chart.
Those from \"qq\" on are for statistics: most draw what one command
returns (residual for regress, roc for logistic, scree for pca and efa,
survival for survival, forest for meta).")

(defun cmacs-lql-chart--change (&rest spec)
  "Draw this buffer's chart as SPEC changes it, if that can be drawn."
  (unless cmacs-lql-chart--chart (user-error "No chart here"))
  (let ((new (condition-case err
                 (let ((c (cmacs-lql-chart-with cmacs-lql-chart--chart spec)))
                   ;; A chart that cannot be drawn is refused here, and
                   ;; the one on screen stays.
                   (cmacs-lql-chart-text c 20 5 t)
                   c)
               (cmacs-lql-error (user-error "%s" (cadr err))))))
    (setq cmacs-lql-chart--chart new)
    (cmacs-lql-chart-draw)))

(defun cmacs-lql-chart--column (prompt &optional none)
  "Ask for a column of this buffer's chart; NONE allows none."
  (let* ((cols (plist-get (cmacs-lql-chart-describe cmacs-lql-chart--chart)
                          :columns))
         (completion-extra-properties
          (list :annotation-function
                (lambda (c) (concat "  " (cdr (assoc c cols))))))
         (answer (completing-read (format "%s%s: " prompt
                                          (if none " (empty: none)" ""))
                                  (mapcar #'car cols) nil (if none 'confirm t))))
    (and (not (string-empty-p answer)) answer)))

(defun cmacs-lql-chart-set-kind (kind)
  "Draw this chart as KIND."
  (interactive (list (completing-read "Kind: " cmacs-lql-chart-kinds nil t)))
  (cmacs-lql-chart--change :kind kind))

(defun cmacs-lql-chart-set-x (column)
  "Put COLUMN on the x axis."
  (interactive (list (cmacs-lql-chart--column "x")))
  (cmacs-lql-chart--change :x column))

(defun cmacs-lql-chart-set-y (columns)
  "Draw COLUMNS, a list, on the y axis."
  (interactive
   (list (completing-read-multiple
          "y (comma-separated): "
          (mapcar #'car (plist-get (cmacs-lql-chart-describe cmacs-lql-chart--chart)
                                   :columns))
          nil t)))
  (cmacs-lql-chart--change :y columns :band nil :mark nil))

(defun cmacs-lql-chart-set-by (column)
  "Draw one series per value of COLUMN; none when nil."
  (interactive (list (cmacs-lql-chart--column "Series by" t)))
  (cmacs-lql-chart--change :by column))

(defun cmacs-lql-chart-set-facet (column)
  "Draw one small chart per value of COLUMN; one chart when nil."
  (interactive (list (cmacs-lql-chart--column "Small multiples by" t)))
  (cmacs-lql-chart--change :facet column))

(defun cmacs-lql-chart-toggle-log ()
  "Switch the y axis between linear and logarithmic."
  (interactive)
  (cmacs-lql-chart--change
   :log-y (not (plist-get (cmacs-lql-chart-describe cmacs-lql-chart--chart)
                          :log_y))))

(defun cmacs-lql-chart-set-bins (n)
  "Draw a histogram in N bins; 0 lets LQL choose."
  (interactive (list (read-number "Bins (0: choose): " 0)))
  (cmacs-lql-chart--change :bins n))

(defun cmacs-lql-chart-add-line (value label)
  "Draw a reference line at y VALUE, named LABEL."
  (interactive (list (read-number "Line at y: ")
                     (read-string "Label (empty: none): ")))
  (cmacs-lql-chart--change
   :hlines (list (cons value (and (not (string-empty-p label)) label)))))

(defun cmacs-lql-chart-set-title (title)
  "Title this chart TITLE."
  (interactive (list (read-string "Title: ")))
  (cmacs-lql-chart--change :title title))

(defun cmacs-lql-chart-set-theme (theme)
  "Draw this chart in THEME; \"emacs\" follows the Emacs theme."
  (interactive
   (list (completing-read "Chart theme: "
                          (cons "emacs" (cmacs-lql-chart-themes)) nil t)))
  (setq cmacs-lql-chart--theme (if (equal theme "emacs") 'emacs theme))
  ;; The query's own theme would win; the choice just made is later.
  (cmacs-lql-chart--change :theme nil))

(defun cmacs-lql-chart-reset ()
  "Draw this chart as its query asked for again."
  (interactive)
  (setq cmacs-lql-chart--chart cmacs-lql-chart--original
        cmacs-lql-chart--theme nil)
  (cmacs-lql-chart-draw))

(defun cmacs-lql-chart-rerun ()
  "Run the query this chart is of again."
  (interactive)
  (if (functionp cmacs-lql-chart-rerun-function)
      (funcall cmacs-lql-chart-rerun-function)
    (cmacs-lql-chart-draw)))

(defun cmacs-lql-chart-export (format destination)
  "Write this chart as FORMAT (svg, png or text) to DESTINATION.
DESTINATION is a file name, or `kill' for the kill ring (svg, text)."
  (interactive
   (let ((fmt (intern (completing-read "Export as: " '("png" "svg" "text") nil t))))
     (list fmt
           (if (and (not (eq fmt 'png))
                    (eq ?k (read-char-choice "To: (k)ill ring, (f)ile? " '(?k ?f))))
               'kill
             (expand-file-name
              (read-file-name "Export to file: " nil nil nil
                              (format "chart.%s" (if (eq fmt 'text) 'txt fmt))))))))
  (let ((chart cmacs-lql-chart--chart)
        (theme (or cmacs-lql-chart--theme cmacs-lql-chart-theme))
        (w (or (car cmacs-lql-chart--size) 800))
        (h (or (cdr cmacs-lql-chart--size) 400)))
    (when (and (stringp destination) (file-exists-p destination)
               (not (y-or-n-p (format "%s exists; overwrite? " destination))))
      (user-error "Not exported"))
    (if (eq format 'png)
        (cmacs-lql-chart-png chart destination w h theme)
      (let ((text (if (eq format 'svg)
                      (car (cmacs-lql-chart-svg chart w h theme))
                    (cmacs-lql-chart-text chart 100 25 t))))
        (if (eq destination 'kill)
            (kill-new text)
          (with-temp-file destination
            (setq buffer-file-coding-system 'utf-8-unix)
            (insert text)))))
    (message (if (eq destination 'kill) "Chart copied as %s" "Wrote %s")
             (if (eq destination 'kill) format destination))))

;;;###autoload (autoload 'cmacs-lql-chart-menu "cmacs-lql-chart" nil t)
(transient-define-prefix cmacs-lql-chart-menu ()
  "What to draw of this chart, and how."
  [["Draw"
    ("K" "kind" cmacs-lql-chart-set-kind)
    ("x" "x axis" cmacs-lql-chart-set-x)
    ("y" "y columns" cmacs-lql-chart-set-y)
    ("b" "series by" cmacs-lql-chart-set-by)
    ("s" "small multiples by" cmacs-lql-chart-set-facet)]
   ["Look"
    ("L" "log y" cmacs-lql-chart-toggle-log)
    ("B" "histogram bins" cmacs-lql-chart-set-bins)
    ("R" "reference line" cmacs-lql-chart-add-line)
    ("t" "title" cmacs-lql-chart-set-title)
    ("T" "theme" cmacs-lql-chart-set-theme)]
   ["Chart"
    ("u" "as the query asked" cmacs-lql-chart-reset)
    ("g" "run the query again" cmacs-lql-chart-rerun)
    ("E" "export" cmacs-lql-chart-export)]])

(provide 'cmacs-lql-chart)

;;; cmacs-lql-chart.el ends here
