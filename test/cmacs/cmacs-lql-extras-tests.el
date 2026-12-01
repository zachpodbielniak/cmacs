;;; cmacs-lql-extras-tests.el --- ERT tests for what is built on LQL charts  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Chart anything, predictive watches, Org dashboards and the clawtilla
;; sources.  Nothing here connects to a fleet or calls a model.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs nil 'noerror)
(eval-and-compile
  (when (fboundp 'cmacs-lql--chart-draw)
    (require 'cmacs-lql)
    (require 'cmacs-lql-chart-any)
    (require 'cmacs-lql-watch)
    (require 'cmacs-lql-watch-predict)
    (require 'cmacs-lql-dashboard)
    (require 'cmacs-clawtilla nil t)
    (require 'cmacs-clawtilla-lql)))

(defvar cmacs-redact--as-model)
(defvar org-inhibit-startup)
(defvar cmacs-lql-watch-run-functions)
(declare-function cmacs-dbexplorer-result-action "cmacs-dbexplorer-model" (name))
(declare-function cmacs-dbexplorer-result-create "cmacs-dbexplorer-model" (&rest args))
(defvar cmacs-lql-chart-any-max-lines)
(defvar cmacs-lql-watch--inhibit-timer)
(defvar cmacs-lql-watch-predict-directory)
(defvar cmacs-lql-watch-prediction-functions)
(defvar cmacs-lql-watch-predict--states)
(defvar cmacs-lql-dashboard-trust-file)
(defvar cmacs-lql-dashboard--panels)
(defvar cmacs-lql-dashboard--trusted)
(defvar cmacs-lql-dashboard-mode)
(defvar cmacs-clawtilla-lql-expose-to-agents)
(defvar cmacs-clawtilla-lql-history-file)
(defvar cmacs-clawtilla-lql--history)
(defvar cmacs-clawtilla-lql--history-loaded)
(defvar cmacs-clawtilla-lql--tables)
(defvar cmacs-clawtilla-lql--sources)

(defmacro cmacs-lql-extras-tests--deftest (name doc &rest body)
  "Define test NAME, documented DOC, of BODY, where LQL is built in."
  (declare (indent 1))
  `(ert-deftest ,(intern (format "cmacs-lql-extras-test-%s" name)) ()
     ,doc
     (skip-unless (fboundp 'cmacs-lql--chart-draw))
     ,@body))

;;;; Chart anything

(cmacs-lql-extras-tests--deftest cell-types
  "A cell of text is what it looks like."
  (dolist (c '(("12" . int) ("-3" . int) ("1,204" . int) ("3.5" . double)
               ("1e9" . double) ("$40" . double) ("12%" . double)
               ("2026-11-01" . timestamp) ("<2026-11-01 Sun 10:30>" . timestamp)
               ("2026-11-01T10:30:00Z" . timestamp) ("yes" . boolean)
               ("hello" . string) ("v1.2.3" . string) ("12 GB" . string)
               ("." . string) ("-" . string) ("10.0.0.1" . string)))
    (should (equal (cons (car c) (cmacs-lql-chart-any--cell-type (car c))) c)))
  (should (eq 'double (cmacs-lql-chart-any--type '("1" "2.5" ""))))
  ;; One cell that is not a number and the column is text.
  (should (eq 'string (cmacs-lql-chart-any--type '("1" "2" "n/a"))))
  (should (equal 1204 (cmacs-lql-chart-any--cell "1,204" 'int)))
  (should (equal :false (cmacs-lql-chart-any--cell "no" 'boolean)))
  (should (equal "2026-11-01T10:30:00Z"
                 (cmacs-lql-chart-any--cell "2026-11-01 10:30Z" 'timestamp)))
  (should-not (cmacs-lql-chart-any--cell "  " 'int)))

(cmacs-lql-extras-tests--deftest org-table
  "An Org table is a typed table, whatever its header says."
  (require 'org)
  (with-temp-buffer
    (let ((org-inhibit-startup t)) (org-mode))
    (insert "| day        | miles | who |\n|------------+-------+-----|\n"
            "| 2026-11-01 |   3.1 | a   |\n| 2026-11-02 |   4   |     |\n")
    (goto-char (point-min))
    (let ((table (cdr (cmacs-lql-chart-any-org))))
      (should (equal (plist-get table :columns)
                     '(("day" . "Timestamp") ("miles" . "Double") ("who" . "String"))))
      (should (equal (aref (nth 1 (plist-get table :rows)) 2) nil))
      (should (equal (aref (nth 0 (plist-get table :rows)) 1) 3.1))
      (should (stringp (cmacs-lql-chart-text
                        (cmacs-lql-chart-from-rows (plist-get table :columns)
                                                   (plist-get table :rows))
                        60 10 t))))))

(cmacs-lql-extras-tests--deftest a-day-stays-that-day
  "A date with no clock is not moved by the time zone."
  (should (equal "2026-11-01T00:00:00Z"
                 (cmacs-lql-chart-any--cell "<2026-11-01 Sun>" 'timestamp))))

(cmacs-lql-extras-tests--deftest several-series-are-several-lines
  "Two people's rows are two lines, and one person's one."
  (let* ((columns '(("day" . "Timestamp") ("who" . "String") ("n" . "Int")))
         (rows (list ["2026-11-01T00:00:00Z" "a" 1] ["2026-11-01T00:00:00Z" "b" 5]
                     ["2026-11-02T00:00:00Z" "a" 2] ["2026-11-02T00:00:00Z" "b" 6])))
    (cl-flet ((by (rows) (plist-get
                          (cmacs-lql-chart-describe
                           (cmacs-lql-chart-grid--split
                            (cmacs-lql-chart-from-rows columns rows) columns rows))
                          :by)))
      (should (equal "who" (by rows)))
      (should-not (by (list (nth 0 rows) (nth 2 rows)))))))

(cmacs-lql-extras-tests--deftest delimited
  "Quotes, doubled quotes, separators inside them, and names that repeat."
  (should (equal (cmacs-lql-chart-any--split "a,\"b,c\",\"d\"\"e\"," ?,)
                 '("a" "b,c" "d\"e" "")))
  (with-temp-buffer
    (setq buffer-file-name "/nonexistent/x.csv")
    (unwind-protect
        (progn
          (insert "n,n,\n1,2,3\n4,5,6\n")
          (let ((table (cdr (cmacs-lql-chart-any-delimited))))
            (should (equal (mapcar #'car (plist-get table :columns))
                           '("n" "n_2" "column_3"))))
          (let ((cmacs-lql-chart-any-max-lines 2))
            (should-error (cmacs-lql-chart-any-delimited) :type 'user-error)))
      (set-buffer-modified-p nil)
      (setq buffer-file-name nil)))
  ;; A buffer that is not one is not guessed to be one.
  (with-temp-buffer
    (insert "one, two\nthree, four\n")
    (should-not (cmacs-lql-chart-any-delimited))))

(cmacs-lql-extras-tests--deftest tabulated
  "Any tabulated list is a table."
  (with-temp-buffer
    (tabulated-list-mode)
    (setq tabulated-list-format [("Name" 10 t) ("Size" 6 t)]
          tabulated-list-entries '((1 ["a" "10"]) (2 [("b" . (face bold)) "20"])))
    (let ((table (cdr (cmacs-lql-chart-any-tabulated))))
      (should (equal (plist-get table :columns) '(("Name" . "String") ("Size" . "Int"))))
      (should (equal (plist-get table :rows) '(["a" 10] ["b" 20]))))))

(cmacs-lql-extras-tests--deftest dbexplorer
  "A database result's cells are text; NULL is a gap and not a zero."
  (skip-unless (require 'cmacs-dbexplorer-model nil t))
  (let ((table (cdr (cmacs-lql-chart-any--dbexplorer-table
                     (cmacs-dbexplorer-result-create
                      :sql "SELECT x" :columns [(:name "d" :type "date") (:name "n" :type "int4")]
                      :rows [["2026-11-01" "4"] ["2026-11-02" :null]])))))
    (should (equal (plist-get table :columns) '(("d" . "Timestamp") ("n" . "Int"))))
    (should-not (aref (nth 1 (plist-get table :rows)) 1)))
  (should (cmacs-dbexplorer-result-action 'chart)))

(cmacs-lql-extras-tests--deftest ask-sends-no-values
  "A model is told the columns and the wish, and nothing in the rows."
  (require 'cmacs-redact)
  (let ((sent (cmacs-lql-chart-ask--prompt '(("salary" . "Int")) "a histogram")))
    (should (string-search "histogram" sent))
    (should (string-search "(Int)" sent)))
  ;; A name the rules rewrite is sent rewritten.
  (cl-letf (((symbol-function 'cmacs-redact-text)
             (lambda (s) (and (bound-and-true-p cmacs-redact--as-model)
                              (if (equal s "salary") "X" s)))))
    (should (string-search "- X (Int)"
                           (cmacs-lql-chart-ask--prompt '(("salary" . "Int")) "w")))))

(cmacs-lql-extras-tests--deftest ask-cleans-an-answer
  "What a model wraps a pipeline in is taken off."
  (dolist (a '("summarize n = count() | chart bar"
               "fetch results | summarize n = count() | chart bar"
               "```lql\nsummarize n = count()\n| chart bar\n```"
               "| summarize n = count() | chart bar"))
    (should (equal (cmacs-lql-chart-ask--clean a)
                   "summarize n = count() | chart bar")))
  (should (equal "" (cmacs-lql-chart-ask--clean nil))))

(cmacs-lql-extras-tests--deftest ask-runs-nothing-unread
  "A proposal comes into a buffer nobody is typing in, and waits there."
  (let (ran)
    (cl-letf (((symbol-function 'cmacs-lql-results-refine) (lambda (q) (setq ran q)))
              ((symbol-function 'read-string) (lambda (&rest _) (ert-fail "asked"))))
      (save-window-excursion
        (let ((window (selected-window)))
          (cmacs-lql-chart-ask--offer (current-buffer) "chart bar")
          (should (eq window (selected-window)))
          (should-not ran)
          (with-current-buffer "*LQL proposal*"
            (should (string-search "chart bar" (buffer-string)))
            (cmacs-lql-chart-ask-run))
          (should (equal ran "chart bar")))))))

(cmacs-lql-extras-tests--deftest headerless-csv-has-no-header
  "A first row of data is not names, and so is not sent to a model."
  (with-temp-buffer
    (setq buffer-file-name "/nonexistent/x.csv")
    (unwind-protect
        (progn (insert "alice,52000\nbob,61000\n")
               (let ((table (cdr (cmacs-lql-chart-any-delimited))))
                 (should (equal (mapcar #'car (plist-get table :columns))
                                '("column_1" "column_2")))
                 (should (= 2 (plist-get table :total)))))
      (set-buffer-modified-p nil)
      (setq buffer-file-name nil))))

;;;; Predictive watches

(defmacro cmacs-lql-extras-tests--with-watch (&rest body)
  "Run BODY with no timers, no files, and predictions collected in `said'."
  `(let ((cmacs-lql-watch--inhibit-timer t)
         (cmacs-lql-watch-predict-directory nil)
         (cmacs-lql-watch-predict--states (make-hash-table :test #'equal))
         (said nil))
     (let ((cmacs-lql-watch-prediction-functions
            (list (lambda (name p) (push (cons name p) said)))))
       (unwind-protect (progn ,@body)
         (cmacs-lql-unwatch "predict-test")))))

(defun cmacs-lql-extras-tests--wait (name)
  "Wait for the prediction query of watch NAME."
  (let ((n 0) (state (cmacs-lql-watch-predict--state name)))
    (while (and (cmacs-lql-watch-predict--state-pending state) (< n 400))
      (accept-process-output nil 0.02)
      (cl-incf n))))

(defun cmacs-lql-extras-tests--series (f n step)
  "N rows of F of their number, STEP seconds apart, ending now."
  (let ((now (float-time)))
    (cl-loop for i below n
             collect (list (cons "t" (format-time-string
                                      "%FT%TZ" (- now (* step (- n 1 i))) t))
                           (cons "v" (funcall f i))))))

(cmacs-lql-extras-tests--deftest forecast-crossing
  "A line that is going to cross is announced, once, with its reasons."
  (cmacs-lql-extras-tests--with-watch
   (cmacs-lql-watch "predict-test" "data {v: 1}" :paused t
                    :forecast '(:column "v" :time "t" :crosses 100 :within "12h"
                                        :method "linear"))
   ;; Two an hour from 50: it passes 100 in five hours or so.
   (let ((rows (cmacs-lql-extras-tests--series (lambda (i) (+ 50 (* 2 i))) 24 3600)))
     (cmacs-lql-watch-predict--ran "predict-test" rows)
     (cmacs-lql-extras-tests--wait "predict-test")
     (should (= (length said) 1))
     (let ((p (cdar said)))
       (should (eq (plist-get p :kind) 'forecast))
       (should (< 0 (- (plist-get p :at) (float-time)) (* 5 3600)))
       (should (= (plist-get p :threshold) 100))
       (should (stringp (plist-get p :method)))
       (should (>= (plist-get p :samples) 20))
       (should (string-search "reaches 100"
                              (cmacs-lql-watch-predict-sentence "predict-test" p)))
       (should (string-search "samples" (cmacs-lql-watch-predict-detail p))))
     ;; Again, the same: nothing new to say.
     (cmacs-lql-watch-predict--ran "predict-test" rows)
     (cmacs-lql-extras-tests--wait "predict-test")
     (should (= (length said) 1))
     ;; Gone for two evaluations, and back: worth saying again.
     (dotimes (_ 2)
       (cmacs-lql-watch-predict--ran
        "predict-test" (cmacs-lql-extras-tests--series (lambda (i) (+ 50 (% i 2))) 24 3600))
       (cmacs-lql-extras-tests--wait "predict-test"))
     (cmacs-lql-watch-predict--ran "predict-test" rows)
     (cmacs-lql-extras-tests--wait "predict-test")
     (should (= (length said) 2)))))

(cmacs-lql-extras-tests--deftest forecast-quiet
  "Too little to go on, already there, or nowhere near: nothing is said."
  (cmacs-lql-extras-tests--with-watch
   (cmacs-lql-watch "predict-test" "data {v: 1}" :paused t
                    :forecast '(:column "v" :time "t" :crosses 100 :within "2h"
                                        :method "linear"))
   (dolist (rows (list (cmacs-lql-extras-tests--series (lambda (i) (+ 50 (* 20 i))) 3 3600)
                       (cmacs-lql-extras-tests--series (lambda (i) (+ 90 i)) 24 3600)
                       (cmacs-lql-extras-tests--series (lambda (i) (+ 1 (* 0.1 i))) 24 3600)
                       nil))
     (cmacs-lql-watch-predict--ran "predict-test" rows)
     (cmacs-lql-extras-tests--wait "predict-test")
     (should-not said)
     (should (stringp (cadr (cmacs-lql-watch-predictions "predict-test")))))))

(cmacs-lql-extras-tests--deftest forecast-falling-and-keyed
  "A fall is a crossing too, and each series has its own."
  (cmacs-lql-extras-tests--with-watch
   (cmacs-lql-watch "predict-test" "data {v: 1}" :paused t
                    :forecast '(:column "v" :time "t" :by "host" :crosses 10
                                        :direction down :within "12h" :method "linear"))
   (let ((rows (append
                (mapcar (lambda (r) (cons '("host" . "a") r))
                        (cmacs-lql-extras-tests--series (lambda (i) (- 64 (* 2 i))) 24 3600))
                (mapcar (lambda (r) (cons '("host" . "b") r))
                        (cmacs-lql-extras-tests--series (lambda (_) 64) 24 3600)))))
     (cmacs-lql-watch-predict--ran "predict-test" rows)
     (cmacs-lql-extras-tests--wait "predict-test")
     (should (equal (mapcar (lambda (s) (plist-get (cdr s) :key)) said) '("a"))))))

(cmacs-lql-extras-tests--deftest anomaly
  "An outlier at the end is announced; an ordinary value is not."
  (cmacs-lql-extras-tests--with-watch
   (cmacs-lql-watch "predict-test" "data {v: 1}" :paused t
                    :anomaly '(:column "v" :time "t"))
   (cmacs-lql-watch-predict--ran
    "predict-test" (cmacs-lql-extras-tests--series (lambda (i) (+ 10 (% i 3))) 40 60))
   (cmacs-lql-extras-tests--wait "predict-test")
   (should-not said)
   (cmacs-lql-watch-predict--ran
    "predict-test" (cmacs-lql-extras-tests--series
                    (lambda (i) (if (= i 39) 500 (+ 10 (% i 3)))) 40 60))
   (cmacs-lql-extras-tests--wait "predict-test")
   (should (= (length said) 1))
   (should (= 500 (plist-get (cdar said) :value)))))

(cmacs-lql-extras-tests--deftest samples-kept
  "A watch with no time column is sampled, and the file is only its numbers."
  (let* ((dir (make-temp-file "cmacs-lql-series" t))
         (cmacs-lql-watch-predict-directory (expand-file-name "s" dir))
         (cmacs-lql-watch--inhibit-timer t)
         (cmacs-lql-watch-predict--states (make-hash-table :test #'equal))
         (spec '(:column "used" :by "mount" :crosses 95)))
    (unwind-protect
        (progn
          (cmacs-lql-watch-predict--observe
           "w" spec '((("used" . 10) ("mount" . "/a, \"b\"\n") ("secret" . "hunter2"))))
          (cmacs-lql-watch-predict--observe "w" spec '((("used" . 12.5) ("mount" . "/c"))))
          (let ((file (cmacs-lql-watch-predict--file "w")))
            (should (= #o600 (file-modes file)))
            (with-temp-buffer
              (insert-file-contents file)
              (should-not (string-search "hunter2" (buffer-string)))))
          ;; Another session.
          (clrhash cmacs-lql-watch-predict--states)
          (let ((h (cmacs-lql-watch-predict--observe "w" spec nil)))
            (should (equal (mapcar (lambda (s) (list (nth 1 s) (nth 2 s))) h)
                           '(("/a, \"b\"\n" 10) ("/c" 12.5)))))
          (cmacs-lql-watch-forget-samples "w")
          (should-not (file-exists-p (cmacs-lql-watch-predict--file "w"))))
      (delete-directory dir t))))

(cmacs-lql-extras-tests--deftest predict-refuses-typos
  "An option that means nothing is an error on the watch, not silence."
  (should-error (cmacs-lql-watch-predict--spec '(:column "v") :forecast))
  (should-error (cmacs-lql-watch-predict--spec '(:crosses 1) :forecast))
  (should-error (cmacs-lql-watch-predict--spec '(:column "v" :crosses 1 :withn "1d")
                                               :forecast))
  (should-error (cmacs-lql-watch-predict--seconds "soon"))
  (should (= 172800 (cmacs-lql-watch-predict--seconds "2d"))))

(cmacs-lql-extras-tests--deftest predict-not-for-agents
  "An agent's watch predicts nothing: its options cannot even be given."
  (cmacs-lql-extras-tests--with-watch
   (cmacs-lql-watch "predict-test" "data {v: 1}" :paused t :owner "task-1"
                    :forecast '(:column "v" :crosses 1))
   (let (observed)
     (cl-letf (((symbol-function 'cmacs-lql-watch-predict--observe)
                (lambda (&rest _) (setq observed t) nil)))
       (cmacs-lql-watch-predict--ran "predict-test" '((("v" . 1))))
       (should-not observed)))))

(cmacs-lql-extras-tests--deftest run-hook-fires-on-every-result
  "A consumer that samples is told of a result that did not change."
  (cmacs-lql-extras-tests--with-watch
   (let* ((n 0) (cmacs-lql-watch-run-functions (list (lambda (&rest _) (cl-incf n)))))
     (cmacs-lql-watch "predict-test" "data {v: 1}" :paused t)
     (let ((w (cmacs-lql-watch--get "predict-test"))
           (json "{\"columns\":[{\"name\":\"v\",\"type\":\"Int\"}],\"rows\":[[1]],\"total\":1}"))
       (cmacs-lql-watch--result w json)
       (cmacs-lql-watch--result w json))
     (should (= n 2)))))

(cmacs-lql-extras-tests--deftest spark-and-trend
  "The bar's little drawings."
  (should (equal "▁▄█" (cmacs-lql-watch-spark '(1 2.4 4) 3)))
  (should (equal "▄▄" (cmacs-lql-watch-spark '(5 5) 4)))
  (should (equal "" (cmacs-lql-watch-spark nil)))
  ;; A spike between two sampled points still shows.
  (should (string-search "█" (cmacs-lql-watch-spark
                              (append (make-list 50 1) '(90) (make-list 49 1)) 10)))
  (should (equal "↗" (cmacs-lql-watch-trend '(1 2 3 4))))
  (should (equal "↘" (cmacs-lql-watch-trend '(4 3 2 1))))
  (should (equal "→" (cmacs-lql-watch-trend '(1 2 1 2 1 2))))
  (should (equal "x ▁█ ↗"
                 (cmacs-lql-watch-format "x {spark:v} {trend:v}" "w"
                                         '((("v" . 1)) (("v" . 2)))))))

(cmacs-lql-extras-tests--deftest series-is-nobodys-to-read
  "What a prediction reads is not a source anyone else can read."
  (cmacs-lql-watch-predict--snapshot '((1793000000 "private.app" 5)))
  (let ((p (cmacs-lql-run-sync "fetch watch_series")))
    (should (eq :ok (car p)))
    (should (= 0 (plist-get (cdr p) :rows))))
  (cl-letf (((symbol-function 'cmacs-lql--model-facing-p) (lambda () t)))
    (should (= 0 (plist-get (cdr (cmacs-lql-run-sync "fetch watch_series")) :rows)))))

;;;; Dashboards

(defmacro cmacs-lql-extras-tests--with-dashboard (text &rest body)
  "Run BODY in an Org buffer visiting a file of TEXT."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "cmacs-lql-dash" t))
          (file (expand-file-name "d.org" dir))
          (cmacs-lql-dashboard-trust-file (expand-file-name "trust" dir))
          (buffer nil))
     (unwind-protect
         (progn
           (with-temp-file file (insert ,text))
           (setq buffer (find-file-noselect file))
           (with-current-buffer buffer ,@body))
       (when (buffer-live-p buffer)
         (with-current-buffer buffer (set-buffer-modified-p nil))
         (kill-buffer buffer))
       (delete-directory dir t))))

(defconst cmacs-lql-extras-tests--dash
  "* A\n#+begin_lql :live 5m :height 8 :title \"Two words\"\ndata {a: 1}, {a: 2} | chart bar, y: a\n#+end_lql\ntext\n#+begin_src lql\nfetch buffers\n#+end_src\n#+begin_src lql :live 30s\nfetch buffers | limit 1\n#+end_src\n")

(cmacs-lql-extras-tests--deftest dashboard-scan
  "Panels are found, and a block that is Babel's is not one."
  (cmacs-lql-extras-tests--with-dashboard cmacs-lql-extras-tests--dash
    (let ((found (cmacs-lql-dashboard-scan)))
      (should (= (length found) 2))
      (should (equal (plist-get (nth 2 (car found)) :title) "Two words"))
      (should (equal (plist-get (nth 2 (car found)) :every) 300))
      (should (equal (plist-get (nth 2 (car found)) :height) 8))
      (should (equal (plist-get (nth 2 (cadr found)) :every) 30)))
    (should-not (cmacs-lql-dashboard--seconds "5 m"))
    (should-not (cmacs-lql-dashboard--seconds "no"))
    ;; No faster than the least interval.
    (should (= 5 (cmacs-lql-dashboard--seconds "1s")))))

(cmacs-lql-extras-tests--deftest dashboard-runs-nothing-untrusted
  "Opening a file and turning the mode on runs nothing without a yes."
  (cmacs-lql-extras-tests--with-dashboard cmacs-lql-extras-tests--dash
    (let (ran)
      (cl-letf (((symbol-function 'cmacs-lql-run) (lambda (&rest _) (setq ran t) 1)))
        (cmacs-lql-dashboard-mode 1)
        (dolist (p cmacs-lql-dashboard--panels) (ignore p))
        (cmacs-lql-dashboard--tick (current-buffer))
        (should-not cmacs-lql-dashboard--panels)
        (should-not ran)
        (cmacs-lql-dashboard-maybe)
        (should-not ran)
        (cmacs-lql-dashboard-mode -1)))))

(cmacs-lql-extras-tests--deftest dashboard-agent-cannot-say-yes
  "In a tool call there is no asking, so there is no yes."
  (cmacs-lql-extras-tests--with-dashboard cmacs-lql-extras-tests--dash
    (let ((asked nil))
      (cl-letf (((symbol-function 'cmacs-lql-dashboard--ask)
                 (lambda (&rest _) (setq asked t))))
        (let ((noninteractive nil) (inhibit-interaction t))
          (should-not (cmacs-lql-dashboard--may-run-p (cmacs-lql-dashboard-scan))))
        (should-not asked)
        (let ((noninteractive nil))
          (should (cmacs-lql-dashboard--may-run-p (cmacs-lql-dashboard-scan)))
          (should asked))))))

(cmacs-lql-extras-tests--deftest dashboard-trust-is-of-the-queries
  "A yes is for these queries in this file, and for no others."
  (cmacs-lql-extras-tests--with-dashboard cmacs-lql-extras-tests--dash
    (cl-letf (((symbol-function 'cmacs-lql-dashboard--ask) (lambda (&rest _) t)))
      (let ((noninteractive nil))
        (should (cmacs-lql-dashboard--may-run-p (cmacs-lql-dashboard-scan)))))
    (should (= #o600 (file-modes cmacs-lql-dashboard-trust-file)))
    ;; Text around them may change.
    (goto-char (point-max)) (insert "more\n")
    (setq cmacs-lql-dashboard--trusted nil)
    (should (cmacs-lql-dashboard--may-run-p (cmacs-lql-dashboard-scan)))
    ;; A query may not.
    (goto-char (point-min)) (search-forward "{a: 2}") (insert ", {a: 3}")
    (should-not (cmacs-lql-dashboard--may-run-p (cmacs-lql-dashboard-scan)))
    (undo-boundary)))

(cmacs-lql-extras-tests--deftest dashboard-never-writes
  "A panel is drawn, and neither the text nor the modified flag moves."
  (cmacs-lql-extras-tests--with-dashboard cmacs-lql-extras-tests--dash
    (let ((before (buffer-string)))
      (cl-letf (((symbol-function 'cmacs-lql-dashboard--may-run-p) (lambda (_) t)))
        (setq cmacs-lql-dashboard--trusted (cmacs-lql-dashboard--hash))
        (cmacs-lql-dashboard-mode 1))
      (should (= 2 (length cmacs-lql-dashboard--panels)))
      (let ((panel (car cmacs-lql-dashboard--panels)) (n 0))
        (cmacs-lql-dashboard--run panel)
        (while (and (cmacs-lql-dashboard-panel-running panel) (< n 400))
          (accept-process-output nil 0.02) (cl-incf n))
        (should (cmacs-lql-dashboard-panel-chart panel))
        (should (string-search
                 "Two words"
                 (overlay-get (cmacs-lql-dashboard-panel-overlay panel) 'after-string))))
      (should (equal before (buffer-string)))
      (should-not (buffer-modified-p))
      (cmacs-lql-dashboard-mode -1)
      (should-not (cl-some (lambda (o) (overlay-get o 'after-string))
                           (overlays-in (point-min) (1+ (point-max)))))
      (should-not cmacs-lql-dashboard--timer))))
(defvar cmacs-lql-dashboard--timer)

(cmacs-lql-extras-tests--deftest dashboard-edited-stops
  "A query edited under a running dashboard is not run."
  (cmacs-lql-extras-tests--with-dashboard cmacs-lql-extras-tests--dash
    (let (ran)
      (cl-letf (((symbol-function 'cmacs-lql-dashboard--may-run-p) (lambda (_) t))
                ((symbol-function 'cmacs-lql-run) (lambda (&rest _) (setq ran t) 1))
                ((symbol-function 'get-buffer-window) (lambda (&rest _) (selected-window))))
        (setq cmacs-lql-dashboard--trusted (cmacs-lql-dashboard--hash))
        (cmacs-lql-dashboard-mode 1)
        (goto-char (point-min)) (search-forward "{a: 2}")
        (insert " | exec [\"rm\"]")
        (dolist (p cmacs-lql-dashboard--panels)
          (setf (cmacs-lql-dashboard-panel-due p) 0))
        (cmacs-lql-dashboard--tick (current-buffer))
        (should-not ran)
        (should (string-search "changed" (cmacs-lql-dashboard-panel-error
                                          (car cmacs-lql-dashboard--panels))))
        (cmacs-lql-dashboard-mode -1)))))

(cmacs-lql-extras-tests--deftest dashboard-snapshot
  "Asked for, a chart goes beside the file and a link into it."
  (cmacs-lql-extras-tests--with-dashboard cmacs-lql-extras-tests--dash
    (cl-letf (((symbol-function 'cmacs-lql-dashboard--may-run-p) (lambda (_) t)))
      (cmacs-lql-dashboard-mode 1))
    (let ((panel (car cmacs-lql-dashboard--panels)))
      (cmacs-lql-dashboard--take
       panel (cmacs-lql-run-sync (cmacs-lql-dashboard-panel-query panel) :chart t) nil)
      (goto-char (point-min)) (search-forward "{a: 1}")
      (cmacs-lql-dashboard-snapshot)
      (goto-char (point-min))
      (should (re-search-forward "^\\[\\[file:\\(d-charts/.*\\.svg\\)\\]\\]" nil t))
      (should (file-exists-p (expand-file-name (match-string 1)))))
    (cmacs-lql-dashboard-mode -1)))

(cmacs-lql-extras-tests--deftest dashboard-panels-parse
  "Every ready-made panel is one panel, and its query is LQL."
  (pcase-dolist (`(,name . ,text) cmacs-lql-dashboard-panels)
    (with-temp-buffer
      (insert text "\n")
      (let ((found (cmacs-lql-dashboard-scan)))
        (should (= 1 (length found)))
        (let* ((json (cmacs-lql--diagnose (plist-get (nth 2 (car found)) :query)))
               (errors (cl-remove-if
                        (lambda (d) (string-match-p "no source\\|unknown source"
                                                    (alist-get 'message d)))
                        (json-parse-string json :object-type 'alist :array-type 'list))))
          (when errors (ert-fail (list name errors))))))))
(defvar cmacs-lql-dashboard-panels)

;;;; The fleet's tables

(defmacro cmacs-lql-extras-tests--with-fleet (&rest body)
  "Run BODY with one fleet connected, whose answers are what `cached' holds."
  `(let ((cmacs-clawtilla-lql--tables (make-hash-table :test #'equal))
         (cmacs-clawtilla-lql--history nil)
         (cmacs-clawtilla-lql--history-loaded t)
         (cmacs-clawtilla-lql-history-file nil)
         (fetched nil))
     (cl-letf (((symbol-function 'cmacs-clawtilla-lql--connections) (lambda () '(conn)))
               ((symbol-function 'cmacs-clawtilla-connection-handle) (lambda (_) 1))
               ((symbol-function 'cmacs-clawtilla-connection-name) (lambda (_) "home"))
               ((symbol-function 'cmacs-clawtilla-lql--fetch)
                (lambda (_c frame) (push frame fetched))))
       ,@body)))

(cmacs-lql-extras-tests--deftest fleet-never-waits
  "A query of a table nothing is known of answers at once, and asks."
  (skip-unless (featurep 'cmacs-clawtilla))
  (cmacs-lql-extras-tests--with-fleet
   (should-not (cmacs-clawtilla-lql--agents))
   (should (equal fetched '("agent.list")))
   (puthash '(1 . "agent.list")
            (cons (float-time) '((agents ((id . "ada") (name . "Ada") (busy . t)))))
            cmacs-clawtilla-lql--tables)
   (setq fetched nil)
   (let ((rows (cmacs-clawtilla-lql--agents)))
     (should (equal (plist-get (car rows) :fleet) "home"))
     (should (equal (plist-get (car rows) :id) "ada"))
     (should (numberp (plist-get (car rows) :as_of))))
   ;; Fresh: not asked again.
   (should-not fetched)
   ;; Old: asked again, and answered meanwhile from what there is.
   (puthash '(1 . "agent.list")
            (cons (- (float-time) 3600) '((agents ((id . "ada")))))
            cmacs-clawtilla-lql--tables)
   (should (cmacs-clawtilla-lql--agents))
   (should (equal fetched '("agent.list")))))

(cmacs-lql-extras-tests--deftest fleet-not-for-agents
  "A model sees no rows of the fleet unless you said it may."
  (skip-unless (featurep 'cmacs-clawtilla))
  (pcase-dolist (`(,name . ,_) cmacs-clawtilla-lql--sources)
    (let ((redact (plist-get (gethash name cmacs-lql--sources) :redaction)))
      (should (functionp redact))
      (let ((cmacs-clawtilla-lql-expose-to-agents nil))
        (should-not (funcall redact '((("id" . "ada"))))))))
  (should (assoc "clawt_usage" cmacs-lql-watch-agent-gated-sources)))
(defvar cmacs-lql-watch-agent-gated-sources)

(cmacs-lql-extras-tests--deftest fleet-withheld-without-the-rules
  "With the privacy rules off, a model still sees nothing of the fleet."
  (skip-unless (featurep 'cmacs-clawtilla))
  (cmacs-lql-extras-tests--with-fleet
   (puthash '(1 . "agent.list") (cons (float-time) '((agents ((id . "ada")))))
            cmacs-clawtilla-lql--tables)
   (cl-letf (((symbol-function 'cmacs-lql--model-facing-p) (lambda () nil)))
     (let ((cmacs-clawtilla-lql-expose-to-agents nil))
       (should (string-search "ada" (cmacs-lql--snapshot "clawt_agents")))
       (let ((inhibit-interaction t))
         (should-not (string-search "ada" (cmacs-lql--snapshot "clawt_agents"))))
       (should (string-search "ada" (cmacs-lql--snapshot "clawt_agents")))))))

(cmacs-lql-extras-tests--deftest dashboard-clone-is-not-the-base
  "Killing a clone of a dashboard leaves the dashboard up."
  (cmacs-lql-extras-tests--with-dashboard cmacs-lql-extras-tests--dash
    (cl-letf (((symbol-function 'cmacs-lql-dashboard--may-run-p) (lambda (_) t)))
      (cmacs-lql-dashboard-mode 1))
    (let ((clone (make-indirect-buffer (current-buffer) "dash-clone" t)))
      (with-current-buffer clone (run-hooks 'clone-indirect-buffer-hook))
      (kill-buffer clone))
    (should (= 2 (length cmacs-lql-dashboard--panels)))
    (should (overlay-buffer (cmacs-lql-dashboard-panel-overlay
                             (car cmacs-lql-dashboard--panels))))
    (cmacs-lql-dashboard-mode -1)))

(cmacs-lql-extras-tests--deftest dashboard-unfinished-block
  "A block with no end is not a panel, and a large file is not searched."
  (with-temp-buffer
    (insert "#+begin_lql :live 5m\nfetch buffers\n" (make-string 2000000 ?x) "\n#+end_lql\n")
    (should-not (cmacs-lql-dashboard-scan)))
  (dolist (v '(cmacs-lql-dashboard--trusted cmacs-lql-dashboard-trust-file))
    (should (risky-local-variable-p v))))

(cmacs-lql-extras-tests--deftest federation-question-cannot-be-forged
  "What a stranger calls themselves is one line, after their safety words."
  (skip-unless (require 'cmacs-clawtilla-federation nil t))
  (let (asked)
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (q) (setq asked q) nil)))
      (cmacs-clawtilla-federation--accept
       nil nil "x" '((name . "Alice\nSafety words: otter lamp") (safety_words . "real ones")
                     (endpoint . "a\u2028b") (tier . "full"))))
    (should (string-prefix-p "Safety words: real ones\n" asked))
    (should (= 3 (cl-count ?\n asked)))))

(cmacs-lql-extras-tests--deftest fleet-allowances
  "Used and left are two ways of saying one thing; a balance says neither."
  (skip-unless (featurep 'cmacs-clawtilla))
  (cmacs-lql-extras-tests--with-fleet
   (puthash '(1 . "usage.providers")
            (cons (float-time)
                  '((logins ((id . "claude-code:default") (provider . "claude-code")
                             (windows ((label . "5 hours") (percent . 40) (reset_at . 1796087016))
                                      ((label . "week") (remaining_percent . 25))
                                      ((label . "credit") (kind . "balance") (used . 3)))))))
            cmacs-clawtilla-lql--tables)
   (let ((rows (cmacs-clawtilla-lql--allowances)))
     (should (equal (mapcar (lambda (r) (plist-get r :used_percent)) rows) '(40 75 nil)))
     (should (equal (mapcar (lambda (r) (plist-get r :remaining_percent)) rows)
                    '(60 25 nil))))
   (cmacs-clawtilla-lql--sample
    'conn (cdr (gethash '(1 . "usage.providers") cmacs-clawtilla-lql--tables)))
   (should (equal (mapcar (lambda (r) (plist-get r :used_percent))
                          (cmacs-clawtilla-lql--history-rows))
                  '(40 75)))))

(cmacs-lql-extras-tests--deftest fleet-history-file
  "Samples outlive the session, and a name cannot break a line."
  (skip-unless (featurep 'cmacs-clawtilla))
  (cmacs-lql-extras-tests--with-fleet
   (let ((cmacs-clawtilla-lql-history-file (make-temp-file "cmacs-clawt" nil ".csv")))
     (unwind-protect
         (progn
           (delete-file cmacs-clawtilla-lql-history-file)
           (cmacs-clawtilla-lql--sample
            'conn '((logins ((id . "a,b\nc") (windows ((label . "x") (percent . 12.5)))))))
           (should (= #o600 (file-modes cmacs-clawtilla-lql-history-file)))
           (setq cmacs-clawtilla-lql--history nil cmacs-clawtilla-lql--history-loaded nil)
           (cmacs-clawtilla-lql--history-load)
           (should (equal (nthcdr 1 (car cmacs-clawtilla-lql--history))
                          '("home" "a b c" "x" 12.5 nil))))
       (delete-file cmacs-clawtilla-lql-history-file)))))

;;;; The shipped examples

(cmacs-lql-extras-tests--deftest examples-load
  "The example file loads, and what it defines is what it says."
  (let ((cmacs-lql-watch--inhibit-timer t)
        (cmacs-lql-watch-predict-directory nil))
    (unwind-protect
        (progn
          (load (expand-file-name "etc/cmacs/examples/lql-examples.el" source-directory)
                nil t)
          (dolist (name '("disk" "plan" "many-buffers"))
            (should (cmacs-lql-watch--get name))
            (dolist (kind '(:forecast :anomaly))
              (when-let* ((spec (cmacs-lql-watch-get name kind)))
                (should (cmacs-lql-watch-predict--spec spec kind)))))
          (let ((p (cmacs-lql-run-sync "fetch disks")))
            (should (eq :ok (car p)))
            (should (> (plist-get (cdr p) :rows) 0))))
      (mapc #'cmacs-lql-unwatch '("disk" "plan" "many-buffers"))
      (remhash "disks" cmacs-lql--sources))))

(cmacs-lql-extras-tests--deftest example-dashboard
  "The example dashboard's queries are LQL."
  (with-temp-buffer
    (insert-file-contents (expand-file-name "etc/cmacs/examples/lql-dashboard.org"
                                            source-directory))
    (let ((found (cmacs-lql-dashboard-scan)))
      (should (= 5 (length found)))
      (dolist (p found)
        (let ((bad (cl-remove-if
                    (lambda (d) (string-match-p "no source" (alist-get 'message d)))
                    (json-parse-string (cmacs-lql--diagnose (plist-get (nth 2 p) :query))
                                       :object-type 'alist :array-type 'list))))
          (when bad (ert-fail (list (nth 2 p) bad))))))))

(provide 'cmacs-lql-extras-tests)

;;; cmacs-lql-extras-tests.el ends here
