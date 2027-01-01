;;; cmacs-lql-chart-tests.el --- ERT tests for LQL charts  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The chart object, its drawing and hit map, the two conversions that
;; have to survive a round trip for a chart of rebuilt rows to be right,
;; the grid's analysis keys, the RPC entry points and the cookbook.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs nil 'noerror)
(require 'cmacs-lql nil 'noerror)
(defvar cmacs-lql-chart-max-hits)
(defvar cmacs-lql-chart-max-points)
(defvar cmacs-lql-chart-ascii)
(defvar cmacs-lql-chart-theme)
(defvar cmacs-lql-chart-kinds)
(defvar cmacs-lql-babel-engine)
(defvar cmacs-lql-results--columns)
(defvar cmacs-lql-results--rows)
(defvar cmacs-lql-results-mode-map)
(defvar cmacs-lql-chart-mode-map)
(eval-and-compile (when (fboundp 'cmacs-lql--chart-draw)
  (require 'cmacs-gowl-palette nil 'noerror)
  (require 'cmacs-lql-chart)
  (require 'cmacs-lql-chart-grid)
  (require 'cmacs-lql-chart-tools)
  (require 'cmacs-lql-babel)))

(defconst cmacs-lql-chart-tests--columns
  '(("time" . "Timestamp") ("n" . "Int") ("host" . "String") ("F_anomaly" . "Boolean")))

(defun cmacs-lql-chart-tests--rows (n)
  (cl-loop for i below n
           collect (vector (format-time-string "%FT%TZ" (+ 1793000000 (* i 3600)) t)
                           (+ 10 (% i 24)) "a" :false)))

(defun cmacs-lql-chart-tests--run (query &rest options)
  (let ((p (apply #'cmacs-lql-run-sync query options)))
    (unless (eq (car p) :ok) (ert-fail (list query p)))
    (cmacs-lql-payload-table p)))

(ert-deftest cmacs-lql-chart-kinds-are-lqls ()
  "The kinds offered are the ones LQL draws, neither more nor fewer."
  (let ((file (expand-file-name "deps/libre-query-language/src/chart/lql-chart.c"
                                source-directory))
        kinds)
    (skip-unless (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (while (re-search-forward
              "{ LQL_CHART_[A-Z_]+, \"LQL_CHART_[A-Z_]+\", \"\\([a-z_]+\\)\" }"
              nil t)
        (push (match-string 1) kinds)))
    (should (> (length kinds) 10))
    (should (equal (sort kinds #'string<)
                   (sort (copy-sequence cmacs-lql-chart-kinds) #'string<)))))

(ert-deftest cmacs-lql-chart-test-false-and-null-round-trip ()
  "A cell out of a result goes back in as what it was."
  (skip-unless (fboundp 'cmacs-lql--json-value))
  (should (eq (cmacs-lql--json-value :false 'boolean) :false))
  (should (eq (cmacs-lql--json-value :null 'any) :null)))

(ert-deftest cmacs-lql-chart-test-time-axis-of-rebuilt-rows ()
  "ISO text in a Timestamp column is a time again, so the axis is one."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let* ((rows (list ["2026-11-01T00:00:00Z" 1] ["2026-11-02T00:00:00Z" 2]
                     ["2026-11-11T00:00:00Z" 3]))
         (c (cmacs-lql-chart-from-rows '(("t" . "Timestamp") ("n" . "Int")) rows))
         (hits (nth 1 (cmacs-lql-chart-svg c 1000 300 "nord")))
         (xs (mapcar (lambda (h) (aref h 1)) hits)))
    (should (= (length xs) 3))
    ;; Ten days and one day are not the same distance, as they are on a
    ;; category axis.
    (should (> (- (nth 2 xs) (nth 1 xs)) (* 8 (- (nth 1 xs) (nth 0 xs)))))))

(ert-deftest cmacs-lql-chart-test-refined-types ()
  "Times, booleans and durations survive a local refinement."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (cmacs-lql-chart-define-results
   '(("t" . "Timestamp") ("b" . "Boolean") ("d" . "Duration"))
   (list ["2026-11-01T00:00:00Z" :false 90000000]
         ["2026-11-01T01:00:00Z" t 30000000]))
  (unwind-protect
      (let ((table (cmacs-lql-chart-tests--run
                    "fetch results | filter not b | fields d, later = t + 1h")))
        (should (equal (plist-get table :rows)
                       (list (vector 90000000 "2026-11-01T01:00:00Z")))))
    (remhash "results" cmacs-lql--sources)))

(ert-deftest cmacs-lql-chart-test-query-chart ()
  "A query ending in `chart' gives its chart, over every row."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let* ((table (cmacs-lql-chart-tests--run
                 "data {t: 1, v: 2}, {t: 2, v: 5}, {t: 3, v: 4} | chart bar, x: t, y: v, title: \"T\""
                 :chart t :max-rows 1))
         (what (cmacs-lql-chart-describe (plist-get table :chart))))
    (should (= (length (plist-get table :rows)) 1))
    (should (equal (plist-get what :kind) "bar"))
    (should (equal (plist-get what :title) "T"))
    (should (= (plist-get what :rows) 3)))
  ;; No chart stage: none, unless one is asked for whatever the query did.
  (should-not (plist-get (cmacs-lql-chart-tests--run "data {v: 1}, {v: 2}" :chart t)
                         :chart))
  (should (plist-get (cmacs-lql-chart-tests--run "data {v: 1}, {v: 2}" :chart 'always)
                     :chart)))

(ert-deftest cmacs-lql-chart-test-hits-match-the-picture ()
  "Every point's hit is at the circle drawn for it, and knows its row."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let* ((c (cmacs-lql-chart-from-rows
             cmacs-lql-chart-tests--columns (cmacs-lql-chart-tests--rows 12)
             '(:kind "scatter" :x "time" :y "n")))
         (d (cmacs-lql-chart-svg c 640 320 "nord"))
         (hits (nth 1 d)))
    (should (= (length hits) 12))
    (should (equal (sort (mapcar (lambda (h) (aref h 5)) hits) #'<)
                   (number-sequence 0 11)))
    (seq-doseq (h hits)
      (should (string-match-p (format "cx=\"%d\\(?:\\.[0-9]\\)?\"\\|cx=\"%d\\.[5-9]\""
                                      (aref h 1) (1- (aref h 1)))
                              (car d))))
    ;; The same pixel, found the way a click finds it.
    (let ((h (aref hits 3)))
      (should (= 3 (aref (cmacs-lql-chart--hit-at hits (aref h 1) (aref h 2)) 5))))
    (should-not (cmacs-lql-chart--hit-at hits 0 0))))

(ert-deftest cmacs-lql-chart-test-image-map ()
  "Every point is a hot spot that says what it is."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let* ((c (cmacs-lql-chart-from-rows cmacs-lql-chart-tests--columns
                                       (cmacs-lql-chart-tests--rows 5)))
         (map (cmacs-lql-chart--areas (nth 1 (cmacs-lql-chart-svg c 400 200 "nord")))))
    (should (= (length map) 5))
    (should (eq 'circle (car (nth 0 (car map)))))
    (should (string-match-p "n" (plist-get (nth 2 (car map)) 'help-echo)))
    ;; Too many to look up: a picture with no hot spots, not a slow one.
    (let ((cmacs-lql-chart-max-hits 4))
      (should-not (cmacs-lql-chart--areas
                   (nth 1 (cmacs-lql-chart-svg c 400 200 "nord")))))))

(ert-deftest cmacs-lql-chart-test-too-many-rows-refused ()
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let ((cmacs-lql-chart-max-points 50)
        (rows (cmacs-lql-chart-tests--rows 60)))
    (let ((err (should-error
                (cmacs-lql-chart-text (cmacs-lql-chart-from-rows
                                       cmacs-lql-chart-tests--columns rows))
                :type 'cmacs-lql-error)))
      (should (string-match-p "summarize" (cadr err))))
    (should (stringp (cmacs-lql-chart-text
                      (cmacs-lql-chart-from-rows cmacs-lql-chart-tests--columns
                                                 rows '(:kind "histogram" :y "n"))
                      60 10 t)))))

(ert-deftest cmacs-lql-chart-test-heatmap-cells-refused ()
  "A heatmap is refused by its cells, which its rows say nothing about.
Two thousand rows on a diagonal are four million cells; the model makes
every one of them before anything can stop it."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let* ((rows (cl-loop for i below 2000 collect (vector (format "a%d" i) (format "b%d" i) 1)))
         (c (cmacs-lql-chart-from-rows
             '(("a" . "String") ("b" . "String") ("v" . "Int")) rows
             '(:kind "heatmap" :x "a" :by "b" :y "v")))
         (err (should-error (cmacs-lql-chart-text c) :type 'cmacs-lql-error)))
    (should (string-match-p "cells" (cadr err)))))

(ert-deftest cmacs-lql-chart-test-kinds-and-respec ()
  "Every kind draws, and changing a chart leaves the first alone."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let ((c (cmacs-lql-chart-from-rows
            cmacs-lql-chart-tests--columns (cmacs-lql-chart-tests--rows 30)
            '(:kind "line" :x "time" :y "n"))))
    (dolist (kind cmacs-lql-chart-kinds)
      (let* ((spec (if (equal kind "heatmap")
                       (list :kind kind :by "host" :x "time")
                     (list :kind kind)))
             (d (cmacs-lql-chart-with c spec)))
        (should (equal kind (plist-get (cmacs-lql-chart-describe d) :kind)))
        (should (string-prefix-p "<" (string-trim-left
                                      (car (cmacs-lql-chart-svg d 400 200 "nord")))))))
    (should (equal "line" (plist-get (cmacs-lql-chart-describe c) :kind)))
    (should-error (cmacs-lql-chart-with c '(:kind "pie")) :type 'cmacs-lql-error)
    (let ((d (cmacs-lql-chart-with (cmacs-lql-chart-with c '(:by "host")) '(:by nil))))
      (should-not (plist-get (cmacs-lql-chart-describe d) :by)))))

(ert-deftest cmacs-lql-chart-test-log-axis-of-stacked-bars ()
  "A log axis over stacked bytes is drawn at once, and has bars on it.
The top of the axis was the sum and not its logarithm: a tick for every
byte, in C on the editor's own thread."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let* ((c (cmacs-lql-chart-from-rows
             '(("d" . "String") ("m" . "String") ("bytes" . "Double"))
             ;; Small enough that the old code finishes, and fails here.
             (list (vector "a" "x" 1e5) (vector "a" "y" 5e4) (vector "b" "x" 1e5))
             '(:kind "stacked_bar" :x "d" :y "bytes" :by "m" :log-y t)))
         (text (cmacs-lql-chart-text c 60 10 t)))
    (should (string-search "█" text))
    (should (string-search "1M" text))
    (should (< (length (car (cmacs-lql-chart-svg c 400 200 "nord"))) 20000))))

(ert-deftest cmacs-lql-chart-test-text-roles ()
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let* ((c (cmacs-lql-chart-from-rows cmacs-lql-chart-tests--columns
                                       (cmacs-lql-chart-tests--rows 10)
                                       '(:kind "bar" :x "time" :y "n" :title "Title")))
         (s (cmacs-lql-chart-text c 60 10)))
    (should (string-search "Title" s))
    (should (eq 'bold (get-text-property (string-search "Title" s) 'face s)))
    (should-not (text-property-not-all 0 (length s) 'face nil
                                       (cmacs-lql-chart-text c 60 10 t)))
    (let ((cmacs-lql-chart-ascii t))
      (should-not (string-match-p "[^[:ascii:]]"
                                  (cmacs-lql-chart-text c 60 10 t))))))

(ert-deftest cmacs-lql-chart-test-palette-distinct ()
  "Eight series are eight colours that can be told from the background."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (require 'cmacs-gowl-palette)
  (dolist (theme '(nil
                   (("base" . "#ffffff") ("text" . "#000000"))
                   (("base" . "#101010") ("text" . "#101010") ("blue" . "#111111")
                    ("peach" . "#111111") ("green" . "#80ff80") ("red" . "#80ff80"))))
    (cl-letf (((symbol-function 'cmacs-gowl-palette-from-theme)
               (lambda (&rest _) theme)))
      (let* ((p (cmacs-lql-chart-palette))
             (bg (nth 1 p)) (series (nthcdr 5 p)))
        (should (= (length series) 8))
        (should (= 8 (length (delete-dups (copy-sequence series)))))
        (should (> (cmacs-lql-chart--contrast (nth 2 p) bg) 2.5))
        (dolist (c series) (should (> (cmacs-lql-chart--contrast c bg) 1.3)))))))

(ert-deftest cmacs-lql-chart-test-emacs-theme-in-svg ()
  "A chart is drawn in the Emacs theme's colours, unless its query says."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (cl-letf (((symbol-function 'cmacs-gowl-palette-from-theme)
             (lambda (&rest _) '(("base" . "#102030") ("text" . "#f0f0f0")
                                 ("blue" . "#4488ff")))))
    (let* ((cmacs-lql-chart-theme 'emacs)
           (c (cmacs-lql-chart-from-rows cmacs-lql-chart-tests--columns
                                         (cmacs-lql-chart-tests--rows 4))))
      (should (string-search "#102030" (car (cmacs-lql-chart-svg c))))
      (should (string-search "#4488ff" (car (cmacs-lql-chart-svg c))))
      (should-not (string-search
                   "#102030"
                   (car (cmacs-lql-chart-svg
                         (cmacs-lql-chart-with c '(:theme "nord")))))))))

(ert-deftest cmacs-lql-chart-test-png ()
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (skip-unless (image-type-available-p 'svg))
  (let ((file (make-temp-file "cmacs-lql-chart" nil ".png")))
    (unwind-protect
        (progn
          (cmacs-lql-chart-png
           (cmacs-lql-chart-from-rows cmacs-lql-chart-tests--columns
                                      (cmacs-lql-chart-tests--rows 4))
           file 300 200 "nord")
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally file)
            (should (equal (buffer-substring 2 5) "PNG"))))
      (delete-file file))))

(ert-deftest cmacs-lql-chart-test-freed ()
  "A chart nothing refers to gives its rows back."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let ((id (cmacs-lql--chart-new "[{\"name\":\"v\",\"type\":\"Int\"}]" "[{\"v\":1}]")))
    (let ((n (cmacs-lql--chart-count)))
      (cmacs-lql--chart-free id)
      (should (= (cmacs-lql--chart-count) (1- n))))
    (should-error (cmacs-lql--chart-describe id) :type 'cmacs-lql-error)
    (cmacs-lql--chart-free id)))

(ert-deftest cmacs-lql-chart-test-forecast-known-answer ()
  "A straight line forecasts as that line."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (cmacs-lql-chart-define-results
   '(("t" . "Timestamp") ("v" . "Double"))
   (cl-loop for i below 20
            collect (vector (format-time-string "%FT%TZ" (+ 1793000000 (* i 3600)) t)
                            (+ 100.0 (* 2 i)))))
  (unwind-protect
      (let* ((table (cmacs-lql-chart-tests--run
                     "fetch results | forecast v, time: t, horizon: 3, method: \"linear\" | filter _kind == \"forecast\" | fields v = round(v, 3)"))
             (vs (mapcar (lambda (r) (aref r 0)) (plist-get table :rows))))
        (should (equal (mapcar #'round vs) '(140 142 144))))
    (remhash "results" cmacs-lql--sources)))

(ert-deftest cmacs-lql-chart-test-anomaly-marks-survive ()
  "An outlier is flagged, its mark reaches the chart, FALSE stays FALSE."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (cmacs-lql-chart-define-results
   '(("t" . "Timestamp") ("v" . "Double"))
   (cl-loop for i below 60
            collect (vector (format-time-string "%FT%TZ" (+ 1793000000 (* i 3600)) t)
                            (if (= i 40) 900 (+ 100 (% i 3))))))
  (unwind-protect
      (let* ((table (cmacs-lql-chart-tests--run
                     "fetch results | anomalies v, time: t" :chart 'always))
             (i (cl-position "v_anomaly" (plist-get table :columns)
                             :key #'car :test #'equal))
             (flags (mapcar (lambda (r) (aref r i)) (plist-get table :rows))))
        (should (= 1 (cl-count t flags)))
        (should (= 59 (cl-count :false flags)))
        ;; And again through rows a grid holds.
        (let* ((again (cmacs-lql-chart-from-rows (plist-get table :columns)
                                                 (plist-get table :rows)
                                                 '(:x "t" :y "v" :mark "v_anomaly")))
               (svg (car (cmacs-lql-chart-svg again 600 300 "nord"))))
          (should (string-search "anomaly" svg))))
    (remhash "results" cmacs-lql--sources)))

(ert-deftest cmacs-lql-chart-test-grid-keys-ask-what-is-needed ()
  "The analysis keys find the time, the value and the series by themselves."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (with-temp-buffer
    (cmacs-lql-results-mode)
    (setq cmacs-lql-results--columns '(("when" . "Timestamp") ("n" . "Int"))
          cmacs-lql-results--rows (list ["2026-11-01T00:00:00Z" 1]))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (ert-fail "asked for the only answer"))))
      (should (equal (cmacs-lql-chart-grid--series) '("n" "when" nil))))
    ;; Columns a SQL server or a CSV file gives no types for.
    (setq cmacs-lql-results--columns '(("when" . "Any") ("n" . "Any")))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (ert-fail "asked for the only answer"))))
      (should (equal (cmacs-lql-chart-grid--series) '("n" "when" nil))))
    (setq cmacs-lql-results--columns '(("a" . "String"))
          cmacs-lql-results--rows (list ["x"]))
    (should-error (cmacs-lql-chart-grid--series) :type 'user-error))
  (should (equal (cmacs-lql-quote-field "n") "n"))
  (should (equal (cmacs-lql-quote-field "a b`c") "`a b``c`")))

(ert-deftest cmacs-lql-chart-test-rpc ()
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let ((q "data {t: 1, v: 2}, {t: 2, v: 5} | chart line, x: t, y: v"))
    (should (string-search "5" (cmacs-lql-chart-rpc q "text" "" 0 0)))
    (should (string-search "<svg" (cmacs-lql-chart-rpc q "svg" "nord" 300 200)))
    (should (string-prefix-p "error: " (cmacs-lql-chart-rpc q "gif" "" 0 0)))
    (should (string-prefix-p "error: " (cmacs-lql-chart-rpc q "svg" "nope" 0 0)))
    (should (string-prefix-p "error: " (cmacs-lql-chart-rpc "fetch nosuch" "text" "" 0 0)))))

(ert-deftest cmacs-lql-chart-test-rpc-is-redacted ()
  "A chart made for a model draws the rows a model may see, no others."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (require 'cmacs-redact)
  (cmacs-lql-define-source
   "lql_chart_secret" '(("name" string) ("n" int))
   (lambda () '((:name "public" :n 1) (:name "hidden" :n 2)))
   "Test rows."
   (lambda (rows) (cl-remove-if (lambda (r) (equal (cdr (assoc "name" r)) "hidden"))
                                rows)))
  (unwind-protect
      (let ((q "fetch lql_chart_secret | chart hbar, x: name, y: n"))
        (should (string-search "hidden" (cmacs-lql-chart-rpc q "svg" "nord" 0 0)))
        (cl-letf (((symbol-function 'cmacs-lql--model-facing-p) (lambda () t))
                  ((symbol-function 'cmacs-redact-ready-p) (lambda (&rest _) t)))
          (let ((svg (cmacs-lql-chart-rpc q "svg" "nord" 0 0)))
            (should (string-search "public" svg))
            (should-not (string-search "hidden" svg))))
        ;; Rules that cannot be read: nothing at all.
        (cl-letf (((symbol-function 'cmacs-lql--model-facing-p) (lambda () t))
                  ((symbol-function 'cmacs-redact-ready-p) (lambda (&rest _) nil)))
          (should-not (string-search "public" (cmacs-lql-chart-rpc q "svg" "nord" 0 0)))))
    (remhash "lql_chart_secret" cmacs-lql--sources)))

(ert-deftest cmacs-lql-chart-test-memory-budget ()
  "`cmacs-lql-max-bytes' ends a query that would take more."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let ((q "data {s: \"xxxxxxxxxxxxxxxxxxxx\"} | fields a = concat(s, s, s, s, s, s, s, s)"))
    (should (eq :error (car (cmacs-lql-run-sync q :max-bytes 64))))
    ;; The next run has its own budget again.
    (should (eq :ok (car (cmacs-lql-run-sync q))))))

(ert-deftest cmacs-lql-chart-test-babel-engine ()
  "A block runs in cmacs when only cmacs can run it."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (let ((cmacs-lql-babel-engine 'auto))
    (should (cmacs-lql-babel--here-p "fetch buffers" nil))
    (should (cmacs-lql-babel--here-p "read \"x.csv\"" '((:file . "a.svg"))))
    (should-not (cmacs-lql-babel--here-p "read \"x.csv\"" nil))
    (should-not (cmacs-lql-babel--here-p "fetch buffers" '((:engine . "program"))))
    (should-not (cmacs-lql-babel--here-p "fetch buffers" '((:var . "x=1"))))
    (should-error (cmacs-lql-babel--here-p "fetch t" '((:engine . "cmacs")
                                                       (:var . "t=tbl")))
                  :type 'user-error)))

(ert-deftest cmacs-lql-chart-test-babel-block ()
  "An Org block reads the editor's sources, and draws into its file."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (skip-unless (and (require 'org nil t) (cmacs-lql--load-lql-mode)
                    (require 'ob-lql nil t)))
  (let ((file (make-temp-file "cmacs-lql-babel" nil ".svg")))
    (unwind-protect
        (progn
          (let ((r (cmacs-lql-babel--execute
                    "fetch buffers | summarize n = count()"
                    '((:results . "replace") (:result-params "replace")))))
            (should (equal (car r) '("n")))
            (should (eq (cadr r) 'hline))
            (should (> (car (nth 2 r)) 0)))
          (cmacs-lql-babel--execute
           "fetch buffers | summarize n = count(), by: mode | chart hbar, x: mode, y: n"
           `((:file . ,file) (:chart-size . "60x10") (:chart-theme . "nord")
             (:result-params "file" "graphics")))
          (with-temp-buffer
            (insert-file-contents file)
            (should (search-forward "<svg" nil t))
            (goto-char (point-min))
            (should (search-forward "600" nil t))))
      (delete-file file))))

(ert-deftest cmacs-lql-chart-test-keymaps-leave-search-alone ()
  "No key an Evil intercept map must not take."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (dolist (map (list cmacs-lql-results-mode-map cmacs-lql-chart-mode-map))
    (dolist (key '("/" "SPC"))
      (should-not (cmacs-lql-chart-tests--own-binding map key)))
    (dolist (key '("j" "k" "h" "l" "n" "N"))
      (should-not (cmacs-lql-chart-tests--own-binding map key)))
    (should (keymapp (keymap-lookup map "g")))))

(defun cmacs-lql-chart-tests--own-binding (map key)
  "KEY's binding in MAP itself, not in its parent."
  (let ((m (copy-keymap map)))
    (set-keymap-parent m nil)
    (keymap-lookup m key)))

(ert-deftest cmacs-lql-chart-test-loads-after-org ()
  "Loading LQL into an Emacs that has Org already is not a recursive load.
The Babel half is loaded as soon as Org is, and it requires LQL."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (with-temp-buffer
    (let ((status (call-process (expand-file-name invocation-name invocation-directory)
                                nil t nil "-Q" "--batch"
                                "--eval" "(progn (require 'org) (require 'cmacs-lql) (require 'cmacs-lql-chart))")))
      (unless (eql status 0) (ert-fail (buffer-string))))))

;;;; The cookbook

(defun cmacs-lql-chart-tests--cookbook ()
  "The queries of doc_org/cmacs/lql-charts.org: (LINE . QUERY)."
  (let ((file (expand-file-name "doc_org/cmacs/lql-charts.org" source-directory))
        out)
    (with-temp-buffer
      (insert-file-contents file)
      (while (re-search-forward "^#\\+begin_src lql\\(.*\\)\n" nil t)
        (let ((start (point)) (line (line-number-at-pos)) (args (match-string 1)))
          (re-search-forward "^#\\+end_src")
          (unless (string-search ":eval never" args)
            (push (cons line (string-trim
                              (replace-regexp-in-string
                               "^,\\*" "*" (buffer-substring-no-properties
                                            start (match-beginning 0)))))
                  out)))))
    (nreverse out)))

(ert-deftest cmacs-lql-chart-test-cookbook-runs ()
  "Every query of the cookbook runs, and every one that charts draws."
  (skip-unless (fboundp 'cmacs-lql--chart-draw))
  (skip-unless (file-exists-p (expand-file-name
                               "deps/libre-query-language/tests/fixtures/metrics.jsonl"
                               source-directory)))
  (let ((queries (cmacs-lql-chart-tests--cookbook))
        (kinds nil))
    (should (> (length queries) 12))
    (dolist (q queries)
      (let* ((query (string-replace
                     "read \"metrics.jsonl\""
                     (format "read %S" (expand-file-name
                                        "deps/libre-query-language/tests/fixtures/metrics.jsonl"
                                        source-directory))
                     (string-replace
                      "read \"stats/"
                      (format "read \"%s"
                              (expand-file-name
                               "deps/libre-query-language/data/stats/"
                               source-directory))
                      (cdr q))))
             (p (cmacs-lql-run-sync query :chart t)))
        (unless (eq (car p) :ok)
          (ert-fail (list 'line (car q) (cdr q) (cadr p))))
        (let ((chart (plist-get (cmacs-lql-payload-table p) :chart)))
          (when (string-match-p "| *chart\\_>" (cdr q))
            (unless chart (ert-fail (list 'line (car q) "no chart")))
            (push (plist-get (cmacs-lql-chart-describe chart) :kind) kinds)
            (should (cmacs-lql-chart-text chart 60 10 t))
            (should (cmacs-lql-chart-svg chart 600 300 "nord"))))))
    ;; Every kind has its example.
    (dolist (k cmacs-lql-chart-kinds) (should (member k kinds)))))

(provide 'cmacs-lql-chart-tests)

;;; cmacs-lql-chart-tests.el ends here
