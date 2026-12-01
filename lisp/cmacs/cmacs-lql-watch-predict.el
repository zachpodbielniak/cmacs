;;; cmacs-lql-watch-predict.el --- Watches that see what is coming  -*- lexical-binding: t; -*-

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

;; A watch (cmacs-lql-watch.el) fires when a result changes.  With one of
;; these it also fires on what the result is going to be:
;;
;;   :forecast   a value is predicted to cross a line before too long
;;   :anomaly    the newest value is not what its history leads one to
;;               expect
;;
;;   (cmacs-lql-define-watch disk-full
;;     "exec \"df\", [\"-P\"] | ..."
;;     :every 600
;;     :forecast '(:column "used" :by "mount" :crosses 95 :within "2d"))
;;
;; The history comes from the result when it has a time column (:time),
;; and otherwise from samples: each run's value is kept, in memory and in
;; a file of numbers under $XDG_STATE_HOME/cmacs/lql-series, until there
;; is enough of it to say anything.
;;
;; A prediction is one sentence about the future from a model that was
;; not asked whether it knows, so this stays quiet unless there is reason
;; to speak: enough samples, a model that did better on the end it was
;; not shown than repeating the last value would have (its MASE), and a
;; crossing that was not already announced.  It is announced once, and
;; again only after it has been gone for two evaluations.  What is said
;; carries the interval, the method and the MASE.
;;
;; Nothing here fires for an agent's watch, and nothing hashes a drawing:
;; a watch's change is a change of its data.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'iso8601)
(require 'url-util)
(require 'cmacs-lql)
;; cmacs-lql-watch.el loads this file when it has finished loading; the
;; flag tells it not to when this one was loaded first.
(defvar cmacs-lql-watch-predict--loading nil
  "Non-nil while this file is loading cmacs-lql-watch.el.")
(eval-when-compile (require 'cmacs-lql-watch))
(let ((cmacs-lql-watch-predict--loading t))
  (require 'cmacs-lql-watch))

(declare-function cmacs-lql-watch--read "cmacs-lql-watch" (prompt))
(declare-function cmacs-lql-watch--run-hook "cmacs-lql-watch" (watch hook &rest args))
(declare-function cmacs-lql-watch--call "cmacs-lql-watch" (watch function &rest args))
(declare-function cmacs-lql-watch-get "cmacs-lql-watch" (name property))
(declare-function cmacs-lql-watch--rows "cmacs-lql-watch" (table))
(declare-function cmacs-lql-watch--get "cmacs-lql-watch" (name))
(declare-function cmacs-lql-watch--now "cmacs-lql-watch" ())
(declare-function gowl-bar-notify "cmacs-gowl.c" (summary &optional body panel))
(declare-function gowl-running-p "cmacs-gowl.c" ())
(declare-function cmacs-podomation-emit-event "cmacs-podomation.c" (event data))
(declare-function cmacs-podomation-running-p "cmacs-podomation.c" ())
(defvar cmacs-lql-watch-extra-keys)

(defcustom cmacs-lql-watch-predict-min-samples 12
  "Fewest values a series needs before anything is said of its future."
  :type 'natnum
  :group 'cmacs-lql-watch)

(defcustom cmacs-lql-watch-predict-max-mase 1.2
  "Worst error a model may have and still be listened to.
The MASE: its error on the end of the series it was not shown, as a
multiple of the error of repeating the last value.  A model that could
not be measured is listened to; one worse than this is not."
  :type 'number
  :group 'cmacs-lql-watch)

(defcustom cmacs-lql-watch-predict-max-samples 2000
  "Most samples kept of one watch."
  :type 'natnum
  :group 'cmacs-lql-watch)

(defcustom cmacs-lql-watch-predict-directory
  (expand-file-name "cmacs/lql-series"
                    (or (getenv "XDG_STATE_HOME") "~/.local/state"))
  "Where a sampled watch's history is kept between sessions.
Nil keeps it in memory only.  The files hold times, keys and numbers --
the :by value and the :column value of each sample -- and nothing else of
the result."
  :type '(choice (const :tag "Memory only" nil) directory)
  :group 'cmacs-lql-watch)

(defcustom cmacs-lql-prediction-event-name "on_lql_prediction"
  "The podomation event a watch with :event emits on a prediction."
  :type 'string
  :group 'cmacs-lql-watch)

(defvar cmacs-lql-watch-prediction-functions
  '(cmacs-lql-watch-predict-toast cmacs-lql-watch-predict-event)
  "Functions called with NAME and PREDICTION when a watch predicts something.
PREDICTION is a plist:
  :kind       `forecast' or `anomaly'
  :column :key   what it is of; :key is nil without a :by
  :now        the newest value
  :at         when (a float time): the crossing, or the anomaly
  :earliest :latest   when the interval's edges cross, or nil
  :value      the predicted value, or the anomalous one
  :threshold  the line; or what was expected, for an anomaly
  :score      how far off an anomaly is
  :method :mase :samples   what said so, and how much to believe it")

(dolist (key '(:forecast :anomaly :on-prediction))
  (add-to-list 'cmacs-lql-watch-extra-keys key))

;;;; History

(cl-defstruct (cmacs-lql-watch-predict--state
               (:constructor cmacs-lql-watch-predict--state-make))
  (samples nil)                         ; newest first: (TIME KEY VALUE)
  loaded
  pending                               ; a prediction query is out
  (active (make-hash-table :test #'equal)) ; (KIND . KEY) -> misses in a row
  (last nil)                            ; KEY -> the last prediction, an alist
  quiet)                                ; why nothing was said last time

(defvar cmacs-lql-watch-predict--states (make-hash-table :test #'equal)
  "Watch name -> its `cmacs-lql-watch-predict--state'.")

(defun cmacs-lql-watch-predict--state (name)
  "The state of watch NAME."
  (or (gethash name cmacs-lql-watch-predict--states)
      (puthash name (cmacs-lql-watch-predict--state-make)
               cmacs-lql-watch-predict--states)))

(defun cmacs-lql-watch-predict--file (name)
  "The file watch NAME's samples are kept in, or nil."
  (and cmacs-lql-watch-predict-directory
       (expand-file-name
        (concat (replace-regexp-in-string "[^[:alnum:]_.-]" "_" name)
                "-" (substring (secure-hash 'sha1 name) 0 8) ".csv")
        cmacs-lql-watch-predict-directory)))

(defun cmacs-lql-watch-predict--load (name state)
  "Read NAME's kept samples into STATE, once."
  (unless (cmacs-lql-watch-predict--state-loaded state)
    (setf (cmacs-lql-watch-predict--state-loaded state) t)
    (let ((file (cmacs-lql-watch-predict--file name)) out)
      (when (and file (file-readable-p file))
        (with-temp-buffer
          (insert-file-contents file)
          (while (re-search-forward
                  "^\\([0-9.]+\\),\\([-+0-9.e]+\\),\\(.*\\)$" nil t)
            ;; Out of the match first: decoding the key does matching too.
            (let ((at (string-to-number (match-string 1)))
                  (value (string-to-number (match-string 2)))
                  (key (match-string 3)))
              (push (list at
                          (and (not (string-empty-p key))
                               (decode-coding-string (url-unhex-string key t) 'utf-8))
                          value)
                    out))))
        (setf (cmacs-lql-watch-predict--state-samples state)
              (cl-subseq out 0 (min (length out)
                                    cmacs-lql-watch-predict-max-samples)))))))

(defun cmacs-lql-watch-predict--save (name state added)
  "Keep STATE's samples of NAME; ADDED are the newest ones, oldest first."
  (when-let* ((file (cmacs-lql-watch-predict--file name)))
    (condition-case err
        (let* ((line (lambda (s)
                       (format "%.3f,%s,%s\n" (nth 0 s) (nth 2 s)
                               (url-hexify-string (or (nth 1 s) "")))))
               (all (cmacs-lql-watch-predict--state-samples state))
               (coding-system-for-write 'utf-8-unix))
          (unless (file-directory-p (file-name-directory file))
            (make-directory (file-name-directory file) t)
            (set-file-modes (file-name-directory file) #o700))
          (if (and (file-exists-p file)
                   (< (file-attribute-size (file-attributes file))
                      (* 80 cmacs-lql-watch-predict-max-samples)))
              (write-region (mapconcat line added "") nil file t 'quiet)
            (with-file-modes #o600
              (write-region (mapconcat line (reverse all) "") nil file nil 'quiet))))
      (file-error (message "cmacs-lql-watch: %s's samples were not kept: %s" name
                           (error-message-string err))))))

(defun cmacs-lql-watch-predict--seconds (value)
  "VALUE, a duration such as \"2d\" or a number of seconds, in seconds."
  (cond ((numberp value) value)
        ((and (stringp value)
              (string-match "\\`\\([0-9.]+\\) *\\([smhdw]\\)\\'" value))
         (* (string-to-number (match-string 1 value))
            (pcase (match-string 2 value)
              ("s" 1) ("m" 60) ("h" 3600) ("d" 86400) ("w" 604800))))
        (t (error "A duration is seconds, or like 30m, 6h, 2d, not %S" value))))

(defun cmacs-lql-watch-predict--time (value)
  "VALUE of a time column as a float, or nil."
  (cond ((numberp value) (float value))
        ((stringp value)
         (ignore-errors (float-time (encode-time (iso8601-parse value)))))))


(defun cmacs-lql-watch-predict--cell (row column)
  "COLUMN of ROW, an alist."
  (cdr (assoc column row)))

(defun cmacs-lql-watch-predict--key (row by)
  "What tells ROW's series apart under BY, as text; nil without a BY."
  (and by (format "%s" (or (cmacs-lql-watch-predict--cell row by) ""))))

(defun cmacs-lql-watch-predict--observe (name spec rows)
  "Add ROWS, NAME's newest result, to its history under SPEC.
Returns the history, oldest first."
  (let* ((state (cmacs-lql-watch-predict--state name))
         (column (plist-get spec :column)) (by (plist-get spec :by))
         (time (plist-get spec :time)) (now (cmacs-lql-watch--now)) added)
    (if time
        ;; The result is the history.
        (sort (cl-loop for row in rows
                       for v = (cmacs-lql-watch-predict--cell row column)
                       for at = (cmacs-lql-watch-predict--time
                                 (cmacs-lql-watch-predict--cell row time))
                       when (and (numberp v) at)
                       collect (list at (cmacs-lql-watch-predict--key row by) v))
              (lambda (a b) (< (car a) (car b))))
      (cmacs-lql-watch-predict--load name state)
      (dolist (row rows)
        (let ((v (cmacs-lql-watch-predict--cell row column)))
          (when (numberp v)
            (push (list now (cmacs-lql-watch-predict--key row by) v) added))))
      (setq added (nreverse added))
      (let ((all (append (reverse added)
                         (cmacs-lql-watch-predict--state-samples state))))
        (setf (cmacs-lql-watch-predict--state-samples state)
              (if (> (length all) cmacs-lql-watch-predict-max-samples)
                  (cl-subseq all 0 cmacs-lql-watch-predict-max-samples)
                all)))
      (when added (cmacs-lql-watch-predict--save name state added))
      (reverse (cmacs-lql-watch-predict--state-samples state)))))

(defun cmacs-lql-watch-predict--bin (history step)
  "HISTORY, oldest first, as means over STEP seconds: (TIME KEY VALUE)."
  (let ((table (make-hash-table :test #'equal)) out)
    (dolist (s history)
      (let* ((slot (cons (floor (car s) step) (nth 1 s)))
             (acc (gethash slot table)))
        (puthash slot (cons (+ (nth 2 s) (or (car acc) 0)) (1+ (or (cdr acc) 0)))
                 table)))
    (maphash (lambda (slot acc)
               (push (list (* (car slot) step) (cdr slot)
                           (/ (float (car acc)) (cdr acc)))
                     out))
             table)
    (sort out (lambda (a b) (< (car a) (car b))))))

(defun cmacs-lql-watch-predict--step (history horizon)
  "Seconds between the points of HISTORY to forecast HORIZON seconds from.
Fine enough to place a crossing, coarse enough that the horizon is at
most a hundred steps and that a step has data in it."
  (let* ((times (delete-dups (mapcar #'car history)))
         (gaps (cl-loop for (a b) on times while b
                        when (> (- b a) 0) collect (- b a)))
         (median (if gaps (nth (/ (length gaps) 2) (sort (copy-sequence gaps) #'<)) 60)))
    (max 1 (ceiling (max median (/ horizon 100.0))))))

;;;; Asking

(defun cmacs-lql-watch-predict--iso (time)
  "TIME, a float, as ISO 8601."
  (format-time-string "%FT%T.%3NZ" time t))

(defvar cmacs-lql-watch-predict--asking nil
  "Non-nil while a prediction's own query is being submitted.")

(defun cmacs-lql-watch-predict--snapshot (points)
  "Make POINTS, (TIME KEY VALUE), what a query reads as `watch_series'."
  (cmacs-lql-define-source
   "watch_series" '(("t" timestamp) ("k" string) ("v" double))
   (lambda () (mapcar (lambda (p) (list :t (cmacs-lql-watch-predict--iso (car p))
                                        :k (or (nth 1 p) "")
                                        :v (float (nth 2 p))))
                      points))
   "The series of the watch being predicted; empty but for that."
   ;; The points are of the user's watch, whatever it watches.  Nothing is
   ;; shown to anybody but the run below, which asks from a callback where
   ;; it looks like a model asking.
   (lambda (rows) (and cmacs-lql-watch-predict--asking rows)))
  (puthash "watch_series"
           (let ((spec (gethash "watch_series" cmacs-lql--sources)))
             (plist-put spec :function
                        (let ((all (plist-get spec :function)))
                          (lambda () (and cmacs-lql-watch-predict--asking
                                          (funcall all))))))
           cmacs-lql--sources))

(defun cmacs-lql-watch-predict--run (name query callback)
  "Run QUERY for watch NAME; call CALLBACK with its rows, as alists."
  (let ((state (cmacs-lql-watch-predict--state name)))
    (unless (cmacs-lql-watch-predict--state-pending state)
      (setf (cmacs-lql-watch-predict--state-pending state) t)
      (condition-case err
         (let ((cmacs-lql-watch-predict--asking t))
          (cmacs-lql-run
           query
           (lambda (payload)
             (setf (cmacs-lql-watch-predict--state-pending state) nil)
             (when (cmacs-lql-watch--get name)
               (if (eq (car payload) :ok)
                   (funcall callback
                            (cmacs-lql-watch--rows (cmacs-lql-payload-table payload)))
                 (setf (cmacs-lql-watch-predict--state-quiet state)
                       (format "the prediction failed: %s" (or (cadr payload) "cancelled"))))))
           :timeout cmacs-lql-watch-timeout :max-rows 20000))
        (error
         (setf (cmacs-lql-watch-predict--state-pending state) nil
               (cmacs-lql-watch-predict--state-quiet state)
               (error-message-string err)))))))

(defun cmacs-lql-watch-predict--enough (history)
  "HISTORY without the series that are too short to say anything of."
  (let ((count (make-hash-table :test #'equal)))
    (dolist (p history) (cl-incf (gethash (nth 1 p) count 0)))
    (cl-remove-if (lambda (p) (< (gethash (nth 1 p) count)
                                 cmacs-lql-watch-predict-min-samples))
                  history)))

(defun cmacs-lql-watch-predict--horizon (spec rows)
  "How far ahead SPEC looks, in seconds: :within, or until :until in ROWS."
  (if-let* ((until (plist-get spec :until)))
      (let ((times (cl-loop for row in rows
                            for at = (cmacs-lql-watch-predict--time
                                      (cmacs-lql-watch-predict--cell row until))
                            when at collect at)))
        (and times (- (apply #'max times) (cmacs-lql-watch--now))))
    (cmacs-lql-watch-predict--seconds (or (plist-get spec :within) "1d"))))

(defun cmacs-lql-watch-predict--forecast (name spec history rows)
  "Forecast HISTORY of watch NAME under SPEC, whose newest result is ROWS."
  (let* ((state (cmacs-lql-watch-predict--state name))
         (horizon (cmacs-lql-watch-predict--horizon spec rows))
         (step (and horizon (> horizon 0) history
                    (cmacs-lql-watch-predict--step history horizon)))
         (points (and step (cmacs-lql-watch-predict--enough
                            (cmacs-lql-watch-predict--bin history step))))
         (steps (and step (max 1 (min 200 (ceiling horizon step))))))
    (cond
     ((null step)
      (setf (cmacs-lql-watch-predict--state-quiet state) "nothing to forecast"))
     ((null points)
      (setf (cmacs-lql-watch-predict--state-quiet state)
            (format "too few samples: a series needs %d, %s apart"
                    cmacs-lql-watch-predict-min-samples
                    (format-seconds "%yy %dd %hh %mm %z%ss" step)))
      ;; Silence is not a verdict: what was announced stays announced.
      nil)
     (t
      (cmacs-lql-watch-predict--snapshot points)
      (cmacs-lql-watch-predict--run
       name
       (format "fetch watch_series | forecast v, time: t, by: k, horizon: %d, step: %ds, method: %S, holdout: %d | filter _kind == \"forecast\""
               steps step (or (plist-get spec :method) "auto")
               (max 1 (min (/ (length points) 5) (max 1 (/ steps 2)))))
       (lambda (out)
         (cmacs-lql-watch-predict--crossings name spec points out rows)))))))

(defun cmacs-lql-watch-predict--crosses-p (value threshold down)
  "Non-nil when VALUE is past THRESHOLD, going DOWN or up."
  (and (numberp value) (if down (<= value threshold) (>= value threshold))))

(defun cmacs-lql-watch-predict--crossings (name spec points out rows)
  "Announce the crossings in OUT, the forecast of POINTS, of watch NAME.
SPEC is its :forecast, ROWS its newest result."
  (let* ((state (cmacs-lql-watch-predict--state name))
         (column (plist-get spec :column))
         (threshold (plist-get spec :crosses))
         (down (memq (plist-get spec :direction) '(down below falling)))
         (until (plist-get spec :until)) (by (plist-get spec :by))
         (keys (delete-dups (mapcar (lambda (p) (or (nth 1 p) "")) points)))
         (now (cmacs-lql-watch--now)) quiet)
    (dolist (key keys)
      (let* ((series (cl-remove-if-not (lambda (p) (equal (or (nth 1 p) "") key)) points))
             (newest (nth 2 (car (last series))))
             (future (cl-remove-if-not
                      (lambda (r) (equal (or (cdr (assoc "k" r)) "") key)) out))
             (mase (cdr (assoc "v_mase" (car future))))
             (limit (and until
                         (cl-loop for row in rows
                                  when (equal (or (cmacs-lql-watch-predict--key row by) "")
                                              key)
                                  return (cmacs-lql-watch-predict--time
                                          (cmacs-lql-watch-predict--cell row until)))))
             (at (lambda (field)
                   (cl-loop for r in future
                            for time = (cmacs-lql-watch-predict--time (cdr (assoc "t" r)))
                            when (and time (> time (- now 1))
                                      (or (null limit) (<= time limit))
                                      (cmacs-lql-watch-predict--crosses-p
                                       (cdr (assoc field r)) threshold down))
                            return (cons time r))))
             (hit (funcall at "v")))
        (cond
         ((cmacs-lql-watch-predict--crosses-p newest threshold down)
          (push (format "%s is already past it" (if (string-empty-p key) column key)) quiet)
          (cmacs-lql-watch-predict--clear state (cons 'forecast key)))
         ((and (numberp mase) (> mase cmacs-lql-watch-predict-max-mase))
          (push (format "the model is not to be believed (MASE %.2f)" mase) quiet))
         ((null hit)
          (push "no crossing is predicted" quiet)
          (cmacs-lql-watch-predict--miss state (cons 'forecast key)))
         (t
          (let ((early (funcall at (if down "v_lower" "v_upper")))
                (late (funcall at (if down "v_upper" "v_lower"))))
            (cmacs-lql-watch-predict--say
             name state
             (list :kind 'forecast :column column
                   :key (and (not (string-empty-p key)) key)
                   :now newest :at (car hit)
                   :earliest (car early) :latest (car late)
                   :value (cdr (assoc "v" (cdr hit))) :threshold threshold
                   :method (cdr (assoc "v_method" (cdr hit)))
                   :mase mase :samples (length series))))))))
    (setf (cmacs-lql-watch-predict--state-quiet state)
          (and quiet (string-join (delete-dups quiet) "; ")))))

(defun cmacs-lql-watch-predict--worth-saying (row points)
  "Non-nil when ROW's value is off by enough of POINTS' spread to matter.
A series that repeats itself to the last digit leaves the method no noise
to measure by, and then a rounding error is ten deviations out."
  (let* ((values (cl-loop for p in points
                          when (equal (or (nth 1 p) "") (or (cdr (assoc "k" row)) ""))
                          collect (nth 2 p)))
         (n (length values))
         (mean (/ (apply #'+ 0.0 values) (max 1 n)))
         (sd (sqrt (/ (apply #'+ 0.0 (mapcar (lambda (v) (expt (- v mean) 2)) values))
                      (max 1 n))))
         (v (cdr (assoc "v" row))) (expected (cdr (assoc "v_expected" row))))
    (and (numberp v) (numberp expected)
         (> (abs (- v expected)) (* 0.25 sd)))))

(defun cmacs-lql-watch-predict--anomaly (name spec history)
  "Say so when the newest value of HISTORY is not what was expected.
NAME is the watch and SPEC its :anomaly."
  (let* ((state (cmacs-lql-watch-predict--state name))
         (points (cmacs-lql-watch-predict--enough history)))
    (if (null points)
        (setf (cmacs-lql-watch-predict--state-quiet state) "too few samples")
      (cmacs-lql-watch-predict--snapshot points)
      (cmacs-lql-watch-predict--run
       name
       (format "fetch watch_series | anomalies v, time: t, by: k, threshold: %s%s | sort t DESC | dedup k"
               (or (plist-get spec :threshold) 4)
               (if (memq (plist-get spec :direction) '(up down))
                   (format ", direction: \"%s\"" (plist-get spec :direction)) ""))
       (lambda (out)
         (setf (cmacs-lql-watch-predict--state-quiet state) "nothing unusual")
         (dolist (r out)
           (let ((key (or (cdr (assoc "k" r)) "")))
             (if (not (and (eq t (cdr (assoc "v_anomaly" r)))
                           (cmacs-lql-watch-predict--worth-saying r points)))
                 (cmacs-lql-watch-predict--clear state (cons 'anomaly key))
               (setf (cmacs-lql-watch-predict--state-quiet state) nil)
               (cmacs-lql-watch-predict--say
                name state
                (list :kind 'anomaly :column (plist-get spec :column)
                      :key (and (not (string-empty-p key)) key)
                      :now (cdr (assoc "v" r)) :value (cdr (assoc "v" r))
                      :at (cmacs-lql-watch-predict--time (cdr (assoc "t" r)))
                      :threshold (cdr (assoc "v_expected" r))
                      :score (cdr (assoc "v_score" r))
                      :samples (length points)))))))))))

;;;; Saying

(defun cmacs-lql-watch-predict--clear (state slot)
  "Forget that SLOT was announced in STATE."
  (remhash slot (cmacs-lql-watch-predict--state-active state)))

(defun cmacs-lql-watch-predict--miss (state slot)
  "Note that SLOT was not predicted this time; forget it the second time.
A forecast that hovers at a line would otherwise announce itself every
other run."
  (let* ((active (cmacs-lql-watch-predict--state-active state))
         (n (gethash slot active)))
    (when n
      (if (>= n 1) (remhash slot active) (puthash slot (1+ n) active)))))

(defun cmacs-lql-watch-predict--say (name state prediction)
  "Announce PREDICTION of watch NAME, unless STATE says it has been."
  (let* ((slot (cons (plist-get prediction :kind) (or (plist-get prediction :key) "")))
         (known (gethash slot (cmacs-lql-watch-predict--state-active state)))
         (watch (cmacs-lql-watch--get name)))
    (puthash slot 0 (cmacs-lql-watch-predict--state-active state))
    (setf (alist-get (cdr slot) (cmacs-lql-watch-predict--state-last state)
                     nil nil #'equal)
          prediction)
    (unless (or known (null watch))
      (when-let* ((fn (cmacs-lql-watch-get name :on-prediction)))
        (cmacs-lql-watch--call watch fn name prediction))
      (cmacs-lql-watch--run-hook watch 'cmacs-lql-watch-prediction-functions
                                 name prediction))))

(defun cmacs-lql-watch-predict-sentence (name prediction)
  "PREDICTION of watch NAME as one sentence."
  (let* ((what (or (plist-get prediction :key) name))
         (number (lambda (v) (if (numberp v) (format "%.4g" v) "?")))
         (when* (lambda (time)
                  (format-seconds "%dd %hh %z%mm"
                                  (max 60 (- time (cmacs-lql-watch--now)))))))
    (if (eq (plist-get prediction :kind) 'anomaly)
        (format "%s: %s is %s, where %s was expected" what
                (plist-get prediction :column)
                (funcall number (plist-get prediction :value))
                (funcall number (plist-get prediction :threshold)))
      (format "%s: %s reaches %s in about %s (now %s)" what
              (plist-get prediction :column)
              (funcall number (plist-get prediction :threshold))
              (funcall when* (plist-get prediction :at))
              (funcall number (plist-get prediction :now))))))

(defun cmacs-lql-watch-predict-detail (prediction)
  "What PREDICTION rests on, as one line."
  (string-join
   (delq nil
         (list (and (plist-get prediction :earliest)
                    (format "between %s and %s"
                            (format-time-string "%a %H:%M" (plist-get prediction :earliest))
                            (if (plist-get prediction :latest)
                                (format-time-string "%a %H:%M" (plist-get prediction :latest))
                              "later than asked")))
               (plist-get prediction :method)
               (and (numberp (plist-get prediction :mase))
                    (format "MASE %.2f" (plist-get prediction :mase)))
               (and (numberp (plist-get prediction :score))
                    (format "%.1f deviations off" (plist-get prediction :score)))
               (format "%d samples" (plist-get prediction :samples))))
   ", "))

(defun cmacs-lql-watch-predict-toast (name prediction)
  "Tell the user PREDICTION of watch NAME: a toast, or a message."
  (let ((summary (cmacs-lql-watch-predict-sentence name prediction))
        (body (cmacs-lql-watch-predict-detail prediction)))
    (unless (and (fboundp 'gowl-bar-notify) (fboundp 'gowl-running-p)
                 (gowl-running-p)
                 (condition-case nil (progn (gowl-bar-notify summary body) t)
                   (error nil)))
      (message "%s (%s)" summary body))))

(defun cmacs-lql-watch-predict-event (name prediction)
  "Emit the podomation event for PREDICTION of watch NAME, if it has :event."
  (when (and (cmacs-lql-watch-get name :event)
             (fboundp 'cmacs-podomation-emit-event)
             (fboundp 'cmacs-podomation-running-p)
             (cmacs-podomation-running-p))
    (cmacs-podomation-emit-event
     cmacs-lql-prediction-event-name
     (cl-loop for key in '(:kind :column :key :now :value :threshold :at :earliest
                                 :latest :method :mase :score :samples)
              for v = (plist-get prediction key)
              collect (cons (substring (symbol-name key) 1) (format "%s" (or v "")))
              into out
              finally return
              (append `(("watch" . ,name)
                        ("text" . ,(cmacs-lql-watch-predict-sentence name prediction)))
                      out)))))

;;;; The hook

(defun cmacs-lql-watch-predict--spec (spec kind)
  "SPEC, a watch's KIND option, checked."
  (unless (and (consp spec) (keywordp (car spec)))
    (error "A watch's %s is a plist" kind))
  (unless (stringp (plist-get spec :column))
    (error "A watch's %s needs a :column" kind))
  (when (and (eq kind :forecast) (not (numberp (plist-get spec :crosses))))
    (error "A watch's :forecast needs :crosses, a number"))
  (cl-loop for key in spec by #'cddr
           unless (memq key '(:column :time :by :crosses :direction :within
                                      :until :method :threshold))
           do (error "A watch's %s has no %s" kind key))
  spec)

(defun cmacs-lql-watch-predict--ran (name rows)
  "Predict from ROWS, what watch NAME's run just returned."
  (unless (cmacs-lql-watch-get name :owner)
    (let ((forecast (cmacs-lql-watch-get name :forecast))
          (anomaly (cmacs-lql-watch-get name :anomaly)))
      (when forecast
        (cmacs-lql-watch-predict--spec forecast :forecast)
        (cmacs-lql-watch-predict--forecast
         name forecast (cmacs-lql-watch-predict--observe name forecast rows) rows))
      (when anomaly
        (cmacs-lql-watch-predict--spec anomaly :anomaly)
        (if forecast
            (when (plist-get anomaly :time)
              (cmacs-lql-watch-predict--anomaly
               name anomaly (cmacs-lql-watch-predict--observe name anomaly rows)))
          (cmacs-lql-watch-predict--anomaly
           name anomaly (cmacs-lql-watch-predict--observe name anomaly rows)))))))

(defun cmacs-lql-watch-predict--removed (name &rest _)
  "Forget what was kept in memory of watch NAME.  Its file stays."
  (remhash name cmacs-lql-watch-predict--states))

(add-hook 'cmacs-lql-watch-run-functions #'cmacs-lql-watch-predict--ran)
(add-hook 'cmacs-lql-watch-removed-functions #'cmacs-lql-watch-predict--removed)

(defun cmacs-lql-watch-predictions (name)
  "The last predictions of watch NAME, newest of each series.
The second value, for the curious, is why nothing was said last time."
  (let ((state (gethash name cmacs-lql-watch-predict--states)))
    (list (and state (mapcar #'cdr (cmacs-lql-watch-predict--state-last state)))
          (and state (cmacs-lql-watch-predict--state-quiet state)))))

(defun cmacs-lql-watch-forget-samples (name)
  "Delete the history kept of watch NAME, in memory and on disk."
  (interactive (list (cmacs-lql-watch--read "Forget the samples of: ")))
  (remhash name cmacs-lql-watch-predict--states)
  (when-let* ((file (cmacs-lql-watch-predict--file name)))
    (when (file-exists-p file)
      (when (or noninteractive
                (y-or-n-p (format "Delete %s's kept samples? " name)))
        (delete-file file t)))))

;;;; Sparklines and trends, for the bar

(defconst cmacs-lql-watch--blocks "▁▂▃▄▅▆▇█")

(defcustom cmacs-lql-watch-spark-width 10
  "How many characters a `{spark:COLUMN}' is."
  :type 'natnum
  :group 'cmacs-lql-watch)

(defun cmacs-lql-watch-spark (values &optional width)
  "VALUES as a sparkline WIDTH characters long, oldest first."
  (let* ((values (cl-remove-if-not #'numberp values))
         (n (length values))
         (width (min n (or width cmacs-lql-watch-spark-width)))
         ;; Means, not every n-th value: a spike between two picked
         ;; values would not be there.
         (means (cl-loop for i below width
                         for from = (/ (* i n) width)
                         for to = (max (1+ from) (/ (* (1+ i) n) width))
                         collect (/ (apply #'+ 0.0 (cl-subseq values from to))
                                    (- to from)))))
    (if (null means) ""
      (let* ((lo (apply #'min means)) (hi (apply #'max means)) (range (- hi lo)))
        (mapconcat (lambda (v)
                     (string (aref cmacs-lql-watch--blocks
                                   (if (zerop range) 3
                                     (min 7 (floor (* 8 (/ (- v lo) range))))))))
                   means "")))))

(defun cmacs-lql-watch-trend (values)
  "Which way VALUES, oldest first, are going: an arrow."
  (let* ((values (cl-remove-if-not #'numberp values))
         (n (length values)))
    (if (< n 2) ""
      ;; The correlation with time, not the ends: a value that only goes
      ;; up and down is going nowhere.
      (let* ((mx (/ (1- n) 2.0)) (my (/ (apply #'+ 0.0 values) n))
             (sxy 0.0) (sxx 0.0) (syy 0.0))
        (cl-loop for v in values for x from 0
                 do (cl-incf sxy (* (- x mx) (- v my)))
                 (cl-incf sxx (expt (- x mx) 2))
                 (cl-incf syy (expt (- v my) 2)))
        (let ((r (if (or (zerop sxx) (zerop syy)) 0 (/ sxy (sqrt (* sxx syy))))))
          (cond ((> r 0.4) "↗") ((< r -0.4) "↘") (t "→")))))))

(defun cmacs-lql-watch-predict-values (name column rows)
  "The values of COLUMN to draw for watch NAME, oldest first.
Those of ROWS when there are several, else the samples kept of it."
  (if (cdr rows)
      (mapcar (lambda (r) (cmacs-lql-watch-predict--cell r column)) rows)
    (let ((state (gethash name cmacs-lql-watch-predict--states)))
      (and state
           (mapcar (lambda (s) (nth 2 s))
                   (reverse (seq-take (cmacs-lql-watch-predict--state-samples state)
                                      120)))))))

(defun cmacs-lql-watch-predict-field (field name rows)
  "What a template's {FIELD} is for watch NAME and ROWS, or nil.
spark:COLUMN and trend:COLUMN draw the column; eta:KEY is how long until
the crossing last predicted of series KEY (or of the only one, eta:)."
  (cond
   ((string-prefix-p "spark:" field)
    (cmacs-lql-watch-spark (cmacs-lql-watch-predict-values
                            name (substring field 6) rows)))
   ((string-prefix-p "trend:" field)
    (cmacs-lql-watch-trend (cmacs-lql-watch-predict-values
                            name (substring field 6) rows)))
   ((string-prefix-p "eta:" field)
    (let* ((state (gethash name cmacs-lql-watch-predict--states))
           (p (and state
                   (cdr (assoc (substring field 4)
                               (cmacs-lql-watch-predict--state-last state)))))
           (at (and p (gethash (cons 'forecast (substring field 4))
                               (cmacs-lql-watch-predict--state-active state))
                    (plist-get p :at))))
      (if (and at (> at (cmacs-lql-watch--now)))
          (string-trim (format-seconds "%dd %hh %z%mm"
                                       (max 60 (- at (cmacs-lql-watch--now)))))
        "")))))

(provide 'cmacs-lql-watch-predict)

;;; cmacs-lql-watch-predict.el ends here
