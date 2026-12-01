;;; cmacs-lql-chart-grid.el --- Charting an LQL results grid  -*- lexical-binding: t; -*-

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

;; The chart beside a results grid, and the grid's keys that make one:
;; C charts the rows, f forecasts a column, A marks its anomalies, P
;; finds where it changed.  The last three are ordinary LQL run over the
;; rows shown (`cmacs-lql-results-refine'), in a grid of their own whose
;; query can be read, edited and run again: nothing is fetched twice and
;; nothing is hidden.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-lql-chart)
(require 'cmacs-lql-results)

(defcustom cmacs-lql-chart-grid-height 0.6
  "Part of the grid's window a chart drawn above it takes."
  :type 'number
  :group 'cmacs-lql-chart)

(defvar-local cmacs-lql-chart-grid--buffer nil
  "The chart buffer beside this grid.")

(defun cmacs-lql-chart-grid--fit (window)
  "Give a chart's new WINDOW its part of the height, and the grid six lines."
  (let* ((total (+ (window-total-height window)
                   (let ((below (window-in-direction 'below window)))
                     (if below (window-total-height below) 0))))
         (want (max 6 (min (round (* total cmacs-lql-chart-grid-height))
                           (- total 6)))))
    (ignore-errors (window-resize window (- want (window-total-height window))))))

(defun cmacs-lql-chart-grid-goto (grid row)
  "Go to ROW in results buffer GRID, in a window."
  (if (not (buffer-live-p grid))
      (message "The rows of this chart are gone")
    (let ((window (display-buffer grid)))
      (with-selected-window window
        (if (>= row (length cmacs-lql-results--rows))
            (message "Row %d is past the %d rows shown (`cmacs-lql-max-rows')"
                     (1+ row) (length cmacs-lql-results--rows))
          (goto-char (point-min))
          (while (and (not (eobp)) (not (eql (tabulated-list-get-id) row)))
            (forward-line 1))
          (recenter)
          (when (fboundp 'pulse-momentary-highlight-one-line)
            (pulse-momentary-highlight-one-line (point))))))))
(declare-function pulse-momentary-highlight-one-line "pulse" (&optional point face))

(defun cmacs-lql-chart-grid-show (chart &optional select)
  "Show CHART above the current results grid; SELECT its window too."
  (let ((grid (current-buffer))
        (name (replace-regexp-in-string "\\`\\*LQL" "*LQL chart" (buffer-name) t)))
    (setf (cmacs-lql-chart-query chart) cmacs-lql-results--query)
    (unless (buffer-live-p cmacs-lql-chart-grid--buffer)
      (setq cmacs-lql-chart-grid--buffer (get-buffer-create name)))
    (let ((buf (cmacs-lql-chart-show
                chart cmacs-lql-chart-grid--buffer
                `((display-buffer-reuse-window display-buffer-in-direction)
                  (window . ,(or (get-buffer-window grid) 'main))
                  (direction . above)
                  (window-height . cmacs-lql-chart-grid--fit)
                  (inhibit-same-window . t))
                select)))
      (with-current-buffer buf
        (setq cmacs-lql-chart-row-function
              (lambda (row) (cmacs-lql-chart-grid-goto grid row))
              cmacs-lql-chart-rerun-function
              (lambda ()
                (if (buffer-live-p grid)
                    (with-current-buffer grid (cmacs-lql-results-rerun))
                  (message "The query of this chart is gone")))))
      (add-hook 'kill-buffer-hook #'cmacs-lql-chart-grid--killed nil t)
      buf)))

(defun cmacs-lql-chart-grid--killed ()
  "Kill the chart of the grid being killed."
  (when (buffer-live-p cmacs-lql-chart-grid--buffer)
    (kill-buffer cmacs-lql-chart-grid--buffer)))

(defun cmacs-lql-chart-grid--split (chart columns rows)
  "CHART of ROWS under COLUMNS, one series per thing when there are several.
Where an x is drawn twice there is more than one series in the rows, and
one line through all of them is a picture of nothing.  The first text
column with a handful of values that tells them apart does."
  (let* ((what (cmacs-lql-chart-describe chart))
         (x (cl-position (plist-get what :x) columns :key #'car :test #'equal)))
    (or (and x (null (plist-get what :by))
             (member (plist-get what :kind) '("line" "area" "bar" "stacked_bar"))
             (cdr rows)
             (< (length (delete-dups (mapcar (lambda (r) (aref r x)) rows)))
                (length rows))
             (cl-loop for c in columns for i from 0
                      when (and (/= i x) (equal (cdr c) "String")
                                (<= 2 (length (delete-dups (mapcar (lambda (r) (aref r i)) rows)))
                                    12)
                                (= (length rows)
                                   (length (delete-dups
                                            (mapcar (lambda (r) (cons (aref r x) (aref r i)))
                                                    rows)))))
                      return (cmacs-lql-chart-with chart (list :by (car c)))))
        chart)))

(defun cmacs-lql-results-chart ()
  "Chart the rows of this grid.
The kind, the axes and the series are inferred; ? in the chart changes
them.  Columns hidden in the grid are left out."
  (interactive)
  (unless cmacs-lql-results--rows (user-error "No rows to chart"))
  (let* ((visible (cmacs-lql-results--visible-indices))
         (columns (mapcar (lambda (i) (nth i cmacs-lql-results--columns)) visible))
         (rows (mapcar (lambda (row)
                         (vconcat (mapcar (lambda (i) (aref row i)) visible)))
                       cmacs-lql-results--rows))
         (chart (condition-case err
                    (cmacs-lql-chart-grid--split
                     (cmacs-lql-chart-from-rows columns rows) columns rows)
                  (cmacs-lql-error (user-error "%s" (cadr err))))))
    (cmacs-lql-chart-grid--truncated)
    (cmacs-lql-chart-grid-show chart t)))

(defun cmacs-lql-chart-grid--truncated ()
  "Say so when the grid holds only some of the rows."
  (when (and cmacs-lql-results--total
             (> cmacs-lql-results--total (length cmacs-lql-results--rows)))
    (message "Over the %d rows shown of %d: raise `cmacs-lql-max-rows' or put this in the query"
             (length cmacs-lql-results--rows) cmacs-lql-results--total)))

;;;; Analysis

(defun cmacs-lql-chart-define-results (columns rows)
  "Make ROWS, under COLUMNS, what a query reads as `results'."
  (cmacs-lql-define-source
   "results"
   (mapcar (lambda (c) (list (car c) (cmacs-lql--type-symbol (cdr c)))) columns)
   (lambda () (cmacs-lql--result-rows columns rows))
   "The rows of the results buffer being refined."))

(defun cmacs-lql-chart-grid--columns (&rest types)
  "Names of the grid's columns whose type is one of TYPES."
  (cl-loop for c in cmacs-lql-results--columns
           when (member (cdr c) types) collect (car c)))

(defun cmacs-lql-chart-grid--looks-numeric (name)
  "Non-nil when column NAME holds numbers in the rows shown."
  (let ((i (cl-position name cmacs-lql-results--columns :key #'car :test #'equal)))
    (and i (cl-some (lambda (row) (numberp (aref row i)))
                    (seq-take cmacs-lql-results--rows 50)))))

(defun cmacs-lql-chart-grid--looks-like-time (name)
  "Non-nil when column NAME holds ISO 8601 times in the rows shown."
  (let ((i (cl-position name cmacs-lql-results--columns :key #'car :test #'equal)))
    (and i (cl-some (lambda (row)
                      (and (stringp (aref row i))
                           (string-match-p
                            "\\`[0-9]\\{4\\}-[0-9][0-9]-[0-9][0-9]T" (aref row i))))
                    (seq-take cmacs-lql-results--rows 50)))))

(defun cmacs-lql-chart-grid--series ()
  "Ask which series of this grid to analyse: (VALUE TIME BY).
Each is offered with the likeliest answer, and not asked when there is
only one."
  (unless cmacs-lql-results--rows (user-error "No rows here"))
  (let* ((names (mapcar #'car cmacs-lql-results--columns))
         (times (or (cmacs-lql-chart-grid--columns "Timestamp")
                    (cl-remove-if-not #'cmacs-lql-chart-grid--looks-like-time names)
                    (cmacs-lql-chart-grid--columns "Int" "Duration")))
         (time (cond ((null times)
                      (user-error "No column here says when: a series needs one"))
                     ((cdr times) (completing-read "Time: " times nil t nil nil
                                                   (car times)))
                     (t (car times))))
         (values (cl-remove time
                            (cl-union (cmacs-lql-chart-grid--columns "Int" "Double")
                                      (cl-remove-if-not
                                       #'cmacs-lql-chart-grid--looks-numeric names)
                                      :test #'equal)
                            :test #'equal))
         (here (cmacs-lql-results--column-at-point))
         (value (cond ((null values) (user-error "No column of numbers here"))
                      ((member here values) here)
                      ((cdr values) (completing-read "Value: " values nil t nil nil
                                                     (car values)))
                      (t (car values))))
         (keys (cmacs-lql-chart-grid--columns "String" "Boolean"))
         (keys (cl-remove time keys :test #'equal))
         (by (cond ((null keys) "")
                   (t (completing-read "One series per (empty: one in all): "
                                       keys nil t nil nil
                                       (and (cmacs-lql-chart-grid--repeats-p time)
                                            (car keys)))))))
    (list value time (and (not (string-empty-p by)) by))))

(defun cmacs-lql-chart-grid--repeats-p (column)
  "Non-nil when COLUMN has the same value in two of the rows shown.
A time that repeats means there is more than one series here."
  (let ((i (cl-position column cmacs-lql-results--columns :key #'car :test #'equal))
        (seen (make-hash-table :test #'equal)))
    (cl-some (lambda (row) (or (gethash (aref row i) seen)
                               (ignore (puthash (aref row i) t seen))))
             cmacs-lql-results--rows)))

(defun cmacs-lql-chart-grid--by (by)
  "The `by:' clause for column BY, or nothing."
  (if by (format ", by: %s" (cmacs-lql-quote-field by)) ""))

(defun cmacs-lql-chart-grid--times (time)
  "How many distinct values of column TIME the rows shown have."
  (let ((i (cl-position time cmacs-lql-results--columns :key #'car :test #'equal)))
    (length (delete-dups (mapcar (lambda (row) (aref row i))
                                 cmacs-lql-results--rows)))))

(defun cmacs-lql-chart-grid--refine (pipeline)
  "Run PIPELINE over the rows shown, in this grid's window."
  (cmacs-lql-chart-grid--truncated)
  (let ((display-buffer-overriding-action '(display-buffer-same-window)))
    (cmacs-lql-results-refine pipeline)))

(defun cmacs-lql-results-forecast (value time by horizon)
  "Forecast column VALUE over column TIME, HORIZON ahead, per BY.
HORIZON is a number of steps or a duration such as \"6h\"."
  (interactive
   (pcase-let* ((`(,value ,time ,by) (cmacs-lql-chart-grid--series)))
     (list value time by
           (read-string "Horizon (steps, or a duration like 6h): "
                        (number-to-string
                         (max 1 (/ (cmacs-lql-chart-grid--times time) 5)))))))
  (cmacs-lql-chart-grid--refine
   (format "forecast %s, time: %s, horizon: %s%s | chart line"
           (cmacs-lql-quote-field value) (cmacs-lql-quote-field time)
           horizon (cmacs-lql-chart-grid--by by))))

(defun cmacs-lql-results-anomalies (value time by)
  "Mark the anomalies of column VALUE over column TIME, per BY."
  (interactive (cmacs-lql-chart-grid--series))
  (cmacs-lql-chart-grid--refine
   (format "anomalies %s, time: %s%s | chart line"
           (cmacs-lql-quote-field value) (cmacs-lql-quote-field time)
           (cmacs-lql-chart-grid--by by))))

(defun cmacs-lql-results-changepoints (value time by)
  "Find where column VALUE changed over column TIME, per BY."
  (interactive (cmacs-lql-chart-grid--series))
  (cmacs-lql-chart-grid--refine
   (format "changepoints %s, time: %s%s | chart line"
           (cmacs-lql-quote-field value) (cmacs-lql-quote-field time)
           (cmacs-lql-chart-grid--by by))))

(provide 'cmacs-lql-chart-grid)

;;; cmacs-lql-chart-grid.el ends here
