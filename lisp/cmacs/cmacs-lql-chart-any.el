;;; cmacs-lql-chart-any.el --- Chart whatever table is at hand  -*- lexical-binding: t; -*-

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

;; `M-x cmacs-lql-chart-this' charts the table you are looking at: an Org
;; table, a CSV or TSV buffer, a dbexplorer result, an LQL grid, or any
;; `tabulated-list-mode' buffer -- the process list, the package list,
;; whatever a package draws with it.
;;
;; The rows become an LQL results grid with its chart above, so everything
;; a grid does (f forecast, A anomalies, P changepoints, R refine) works
;; on a table no query made.  A table's cells are text; what a column
;; holds is found by looking: numbers, times, true and false, else text.
;;
;; `M-x cmacs-lql-chart-ask' has a model propose the query for what you
;; say you want to see.  It is told the names and types of the columns
;; and nothing of what is in them, the proposal is put in front of you to
;; edit, and nothing runs until you press RET.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-lql-results)
(require 'cmacs-lql-chart-grid)

(declare-function org-at-table-p "org-table" (&optional table-type))
(declare-function org-table-to-lisp "org-table" (&optional txt))
(declare-function org-table-align "org-table" ())
(declare-function tabulated-list-get-entry "tabulated-list" (&optional pos))
(declare-function cmacs-dbexplorer-grid-result "cmacs-dbexplorer-grid" ())
(declare-function cmacs-dbexplorer-result-columns "cmacs-dbexplorer-model" (cl-x) t)
(declare-function cmacs-dbexplorer-result-rows "cmacs-dbexplorer-model" (cl-x) t)
(declare-function cmacs-dbexplorer-result-sql "cmacs-dbexplorer-model" (cl-x) t)
(declare-function cmacs-dbexplorer-register-result-action "cmacs-dbexplorer-model" (name &rest plist))
(declare-function cmacs-ai-make-session "cmacs-ai" (&optional provider model system-prompt))
(declare-function cmacs-ai-free-session "cmacs-ai" (pair))
(declare-function cmacs-ai-chat-stream "cmacs-ai-stream.c" (session prompt callback &optional a b))
(declare-function cmacs-redact-buffer-p "cmacs-redact" (buffer))
(declare-function cmacs-redact-text "cmacs-redact" (string))
(defvar cmacs-redact--as-model)

;;;; What a cell of text is

(defconst cmacs-lql-chart-any--number
  "\\`[-+]?\\(?:[0-9]\\{1,3\\}\\(?:,[0-9]\\{3\\}\\)+\\|[0-9]+\\)?\\(?:\\.[0-9]+\\)?\\(?:[eE][-+]?[0-9]+\\)?\\'")

(defun cmacs-lql-chart-any--cell-type (s)
  "What the text S, a cell that is not empty, holds."
  (cond ((and (string-match-p cmacs-lql-chart-any--number s)
              (string-match-p "[0-9]" s))
         (if (string-match-p "[.eE]" s) 'double 'int))
        ;; 12.5%, $40, 1.2 GB: a number and what it is of.
        ((string-match-p "\\`[$€£]?[-+]?[0-9][0-9,]*\\(?:\\.[0-9]+\\)?%?\\'" s) 'double)
        ((string-match-p "\\`[<[]?[0-9]\\{4\\}-[0-9][0-9]-[0-9][0-9]\\(?:[ T].*\\)?[]>]?\\'" s)
         'timestamp)
        ((member (downcase s) '("true" "false" "t" "f" "yes" "no")) 'boolean)
        (t 'string)))

(defun cmacs-lql-chart-any--time (s)
  "The ISO 8601 time the text S says, or nil."
  (when (string-match
         "\\`[<[]?\\([0-9]\\{4\\}-[0-9][0-9]-[0-9][0-9]\\)\\(?:[ T]+\\(?:[[:alpha:].]+ *\\)?\\([0-9][0-9]?:[0-9][0-9]\\(?::[0-9][0-9]\\(?:\\.[0-9]+\\)?\\)?\\) *\\(Z\\|[-+][0-9][0-9]:?[0-9][0-9]\\)?\\)?"
         s)
    (let* ((day (match-string 1 s)) (clock (match-string 2 s)) (zone (match-string 3 s))
           ;; A day on its own is that day wherever it is read; in local
           ;; time it would be drawn some hours into it, or the day before.
           (zone (or zone (and (not clock) "Z")))
           (clock (if (and clock (= (length clock) 5)) (concat clock ":00") clock)))
      (ignore-errors
        (format-time-string
         "%FT%TZ"
         (encode-time (parse-time-string
                       (concat day " " (or clock "00:00:00") " " (or zone ""))))
         t)))))

(defun cmacs-lql-chart-any--cell (s type)
  "The text S as a value of TYPE; nil when it is empty or is not one."
  (let ((s (and (stringp s) (string-trim (substring-no-properties s)))))
    (cond ((or (null s) (string-empty-p s)) nil)
          (t (pcase type
               ((or 'int 'double)
                (let ((n (replace-regexp-in-string "[,$€£%+]" "" s)))
                  (and (string-match-p "[0-9]" n) (string-to-number n))))
               ('timestamp (cmacs-lql-chart-any--time s))
               ('boolean (if (member (downcase s) '("true" "t" "yes")) t :false))
               (_ s))))))

(defun cmacs-lql-chart-any--type (cells)
  "The type of a column whose cells are the texts CELLS.
Text unless every cell that is not empty says otherwise."
  (let* ((full (cl-remove-if (lambda (s) (or (null s) (string-blank-p s))) cells))
         (types (delete-dups
                 (mapcar (lambda (s) (cmacs-lql-chart-any--cell-type (string-trim s)))
                         full))))
    (cond ((null types) 'string)
          ((equal types '(int)) 'int)
          ((null (cl-set-difference types '(int double))) 'double)
          ((null (cdr types)) (car types))
          (t 'string))))

(defun cmacs-lql-chart-any-table (header rows)
  "HEADER, names, and ROWS, lists of texts, as a table plist.
The types are found by looking at every cell.  A column with no name is
named after its place, and one that repeats a name says which it is."
  (let* ((n (apply #'max (length header) (mapcar #'length rows)))
         (names nil)
         (types (cl-loop for i below n
                         collect (cmacs-lql-chart-any--type
                                  (mapcar (lambda (r) (nth i r)) rows)))))
    (dotimes (i n)
      (let* ((name (string-trim (substring-no-properties (or (nth i header) ""))))
             (name (if (string-empty-p name) (format "column_%d" (1+ i)) name))
             (base name) (k 2))
        (while (member name names)
          (setq name (format "%s_%d" base k) k (1+ k)))
        (setq names (append names (list name)))))
    (list :columns (cl-mapcar (lambda (name type)
                                (cons name (cmacs-lql--type-name type)))
                              names types)
          :rows (mapcar (lambda (r)
                          (vconcat (cl-loop for type in types for i from 0
                                            collect (cmacs-lql-chart-any--cell
                                                     (nth i r) type))))
                        rows)
          :total (length rows))))

;;;; Where tables are

(defvar cmacs-lql-chart-any-functions
  '(cmacs-lql-chart-any-org cmacs-lql-chart-any-dbexplorer
    cmacs-lql-chart-any-tabulated cmacs-lql-chart-any-delimited)
  "Functions that find the table at point.
Each is called with no arguments in the buffer and returns nil, or
\(NAME . TABLE): what to call it, and a plist (:columns ((NAME . TYPE)
...) :rows (VECTOR ...) :total N).  The first that returns one wins.
`cmacs-lql-chart-any-table' makes a table from texts.")

(defun cmacs-lql-chart-any-org ()
  "The Org table at point."
  (when (and (derived-mode-p 'org-mode) (require 'org-table nil t)
             (org-at-table-p))
    (let* ((all (org-table-to-lisp))
           (rule (cl-position 'hline all))
           (body (cl-remove 'hline all)))
      (while (eq (car all) 'hline) (setq all (cdr all) rule (cl-position 'hline all)))
      (when body
        (cons "Org table"
              (if rule
                  (cmacs-lql-chart-any-table
                   (mapcar (lambda (s) (substring-no-properties s)) (car all))
                   (cl-remove 'hline (nthcdr (1+ rule) all)))
                (cmacs-lql-chart-any-table nil body)))))))

(defun cmacs-lql-chart-any--split (line separator)
  "LINE of delimited text, split at SEPARATOR, quotes undone."
  (let ((i 0) (n (length line)) (cell "") fields quoted)
    (while (< i n)
      (let ((c (aref line i)))
        (cond (quoted
               (cond ((and (eq c ?\") (< (1+ i) n) (eq (aref line (1+ i)) ?\"))
                      (setq cell (concat cell "\"") i (1+ i)))
                     ((eq c ?\") (setq quoted nil))
                     (t (setq cell (concat cell (string c))))))
              ((eq c ?\") (setq quoted t))
              ((eq c separator) (push cell fields) (setq cell ""))
              (t (setq cell (concat cell (string c))))))
      (setq i (1+ i)))
    (nreverse (cons cell fields))))

(defcustom cmacs-lql-chart-any-max-lines 20000
  "Most lines of a CSV or TSV buffer read into a table.
A bigger file is LQL's: read \"FILE\" reads it off the editor's thread."
  :type 'natnum
  :group 'cmacs-lql-chart)

(defun cmacs-lql-chart-any-delimited ()
  "The CSV or TSV text of this buffer, or of the region."
  (let* ((ext (and buffer-file-name
                   (downcase (or (file-name-extension buffer-file-name) ""))))
         (region (use-region-p))
         (beg (if region (region-beginning) (point-min)))
         (end (if region (region-end) (point-max)))
         (first (save-excursion (goto-char beg)
                                (buffer-substring-no-properties
                                 (point) (line-end-position))))
         (separator (cond ((member ext '("tsv" "tab")) ?\t)
                          ((or (equal ext "csv")
                               (memq major-mode '(csv-mode csv-ts-mode)))
                           (if (and (string-search ";" first)
                                    (not (string-search "," first)))
                               ?\; ?,))
                          ((not region) nil)
                          ((string-search "\t" first) ?\t)
                          ((string-search "," first) ?,))))
    (when separator
      (when (> (count-lines beg end) cmacs-lql-chart-any-max-lines)
        (user-error "More than %d lines: query the file instead, read %S | chart"
                    cmacs-lql-chart-any-max-lines (or buffer-file-name "FILE")))
      (let ((lines (split-string (buffer-substring-no-properties beg end)
                                 "\r?\n" t)))
        (setq lines (mapcar (lambda (l) (cmacs-lql-chart-any--split l separator))
                            lines))
        (when (cdr lines)
          (cons (buffer-name)
                ;; A first line with a number or a date in it is data: not
                ;; every file has a header, and a header is sent to a model
                ;; by `cmacs-lql-chart-ask'.
                (if (cl-some (lambda (s)
                               (memq (cmacs-lql-chart-any--cell-type (string-trim s))
                                     '(int double timestamp)))
                             (car lines))
                    (cmacs-lql-chart-any-table nil lines)
                  (cmacs-lql-chart-any-table (car lines) (cdr lines)))))))))

(defun cmacs-lql-chart-any-tabulated ()
  "The rows of this `tabulated-list-mode' buffer."
  (when (derived-mode-p 'tabulated-list-mode)
    (let* ((entries (if (functionp tabulated-list-entries)
                        (funcall tabulated-list-entries)
                      tabulated-list-entries))
           (header (mapcar #'car (append tabulated-list-format nil)))
           (text (lambda (cell)
                   (string-trim
                    (substring-no-properties
                     (cond ((stringp cell) cell)
                           ((and (consp cell) (stringp (car cell))) (car cell))
                           (t ""))))))
           (rows (mapcar (lambda (e) (mapcar text (append (cadr e) nil))) entries)))
      (when rows
        (cons (buffer-name) (cmacs-lql-chart-any-table header rows))))))

(defun cmacs-lql-chart-any-dbexplorer ()
  "The result of this dbexplorer grid."
  (when-let* (((derived-mode-p 'cmacs-dbexplorer-grid-mode))
              (result (cmacs-dbexplorer-grid-result)))
    (cmacs-lql-chart-any--dbexplorer-table result)))

(defun cmacs-lql-chart-any--dbexplorer-table (result)
  "RESULT, a dbexplorer result, as (NAME . TABLE).
A cell is text whatever the database says the column is, so the text
decides: a driver's name for a type is the driver's own."
  (cons (truncate-string-to-width
         (replace-regexp-in-string
          "[ \t\n]+" " " (or (cmacs-dbexplorer-result-sql result) "SQL"))
         40 nil nil "…")
        (cmacs-lql-chart-any-table
         (mapcar (lambda (c) (format "%s" (plist-get c :name)))
                 (append (cmacs-dbexplorer-result-columns result) nil))
         (mapcar (lambda (row)
                   (mapcar (lambda (c) (and (stringp c) c)) (append row nil)))
                 (append (cmacs-dbexplorer-result-rows result) nil)))))

(defun cmacs-lql-chart-any--find ()
  "The table at point, (NAME . TABLE), or a `user-error'."
  (cmacs-lql--ensure)
  (or (run-hook-with-args-until-success 'cmacs-lql-chart-any-functions)
      (user-error "No table here: an Org table, a CSV or TSV buffer, a database result or a list")))

(defun cmacs-lql-chart-any--grid (name table buffer)
  "Show TABLE, called NAME, from BUFFER, in a results grid; return it.
Running the grid's query again reads the table from BUFFER again."
  (let ((grid (get-buffer-create (format "*LQL: %s*" name)))
        (here (copy-marker (point))))
    (with-current-buffer grid
      (unless (derived-mode-p 'cmacs-lql-results-mode) (cmacs-lql-results-mode))
      (setq cmacs-lql-results--query (format "the rows of %s" name)
            cmacs-lql-results--parent nil
            cmacs-lql-results--target
            (lambda (_query callback)
              (funcall callback
                       (if (not (buffer-live-p buffer))
                           (list :error "the buffer these rows came from is gone")
                         (with-current-buffer buffer
                           (save-excursion
                             (goto-char here)
                             (condition-case err
                                 (cdr (cmacs-lql-chart-any--find))
                               (error (list :error (error-message-string err))))))))))
      (cmacs-lql-results--fill table))
    grid))

;;;###autoload
(defun cmacs-lql-chart-this (&optional only-grid)
  "Chart the table at point.
An Org table, a CSV or TSV buffer (or region), a dbexplorer result, an
LQL grid, or any list drawn with `tabulated-list-mode'.  Its rows open in
a results grid with the chart above.  ONLY-GRID, the prefix argument,
opens the grid alone."
  (interactive "P")
  (if (derived-mode-p 'cmacs-lql-results-mode)
      (cmacs-lql-results-chart)
    (pcase-let* ((`(,name . ,table) (cmacs-lql-chart-any--find))
                 (grid (cmacs-lql-chart-any--grid name table (current-buffer))))
      (pop-to-buffer grid)
      (unless only-grid
        (cmacs-lql-results-chart)))))

;;;###autoload
(defun cmacs-lql-chart-any-run-dbexplorer (result &rest _)
  "Chart RESULT, what a dbexplorer grid shows."
  (pcase-let* ((`(,name . ,table) (cmacs-lql-chart-any--dbexplorer-table result))
               (grid (cmacs-lql-chart-any--grid name table (current-buffer))))
    (pop-to-buffer grid)
    (cmacs-lql-results-chart)))

;; Registered from the autoloads, so the key is there before this file
;; is.  Only named here: loading this file from inside the explorer's own
;; loading would be a recursive load.
;;;###autoload
(with-eval-after-load 'cmacs-dbexplorer-model
  (when (bound-and-true-p IS-CMACS-LQL)
    (cmacs-dbexplorer-register-result-action
     'chart :key "C" :label "chart" :run #'cmacs-lql-chart-any-run-dbexplorer)))

;;;; A model proposes the query

(defcustom cmacs-lql-chart-ask-provider nil
  "The provider `cmacs-lql-chart-ask' asks; nil is cmacs-ai's default."
  :type '(choice (const nil) symbol)
  :group 'cmacs-lql-chart)

(defcustom cmacs-lql-chart-ask-model nil
  "The model `cmacs-lql-chart-ask' asks; nil is the provider's default."
  :type '(choice (const nil) string)
  :group 'cmacs-lql-chart)

(defconst cmacs-lql-chart-ask--system
  "You write LQL, a pipeline query language.  Answer with ONE pipeline and
nothing else: no prose, no code fence, no leading `fetch'.  It is run over
rows that are already there.  Stages are separated by |.  Useful stages:
filter EXPR | fields a, b = EXPR | sort a DESC | limit N
summarize n = count(), m = avg(x), s = sum(x), p = percentile(x, 95), by: {k, t = bin(time, 1h)}
forecast F, time: T, horizon: 24 | anomalies F, time: T, by: K | changepoints F, time: T
chart KIND, x: A, y: B, by: C, title: \"...\"
KIND is line, area, bar, stacked_bar, hbar, scatter, histogram, heatmap, sparkline or box.
The last stage must be chart.  A name with characters other than letters,
digits and _ goes in backquotes.  Test for absence with is_null(x).")

(defun cmacs-lql-chart-ask--prompt (columns wish)
  "What the model is sent: COLUMNS by name and type, and WISH.
Nothing of what is in the rows."
  (require 'cmacs-redact)
  (let ((cmacs-redact--as-model t))
    (format "Columns:\n%s\n\nShow: %s"
            (mapconcat (lambda (c)
                         (format "- %s (%s)"
                                 (or (cmacs-redact-text (car c)) "withheld")
                                 (cdr c)))
                       columns "\n")
            wish)))

(defun cmacs-lql-chart-ask--clean (answer)
  "The pipeline in a model's ANSWER, as one line."
  (let ((s (string-trim (or answer ""))))
    (when (string-match "```[a-z]*\n\\(\\(?:.\\|\n\\)*?\\)```" s)
      (setq s (string-trim (match-string 1 s))))
    (setq s (replace-regexp-in-string "[ \t]*\n[ \t]*" " " s))
    (replace-regexp-in-string "\\`\\(?:fetch [^|]*\\)?|? *" "" s)))

;;;###autoload
(defun cmacs-lql-chart-ask (wish)
  "Chart the table at point the way WISH, in your words, says.
A model is told WISH and the columns' names and types -- never a value --
and proposes an LQL query.  You see it and may edit it; it runs when you
press RET, over the rows already here."
  (interactive
   (progn (when (or inhibit-interaction noninteractive)
            (user-error "This asks you before it runs anything"))
          (list (read-string "Show me: "))))
  (require 'cmacs-redact)
  (require 'cmacs-ai)
  (when (string-blank-p wish) (user-error "Say what you want to see"))
  (when (let ((cmacs-redact--as-model t))
          (cmacs-redact-buffer-p (current-buffer)))
    (user-error "Your privacy rules keep this buffer from a model"))
  (let ((grid (if (derived-mode-p 'cmacs-lql-results-mode)
                  (current-buffer)
                (pcase-let ((`(,name . ,table) (cmacs-lql-chart-any--find)))
                  (cmacs-lql-chart-any--grid name table (current-buffer)))))
        (answer "") pair)
    (pop-to-buffer grid)
    (setq pair (cmacs-ai-make-session cmacs-lql-chart-ask-provider
                                      cmacs-lql-chart-ask-model
                                      cmacs-lql-chart-ask--system))
    (message "Asking for a query…")
    (cmacs-ai-chat-stream
     (cdr pair)
     (cmacs-lql-chart-ask--prompt
      (buffer-local-value 'cmacs-lql-results--columns grid) wish)
     (lambda (payload)
       (pcase (car-safe payload)
         (:delta (setq answer (concat answer (or (cadr payload) ""))))
         (:error (cmacs-ai-free-session pair)
                 (message "No proposal: %s" (cadr payload)))
         (:end
          (when (string-empty-p answer)
            (setq answer (or (plist-get (cdr payload) :text) "")))
          (cmacs-ai-free-session pair)
          ;; Not in here: this is the GLib dispatch, and a minibuffer read
          ;; from it nests a command loop inside it.
          (run-at-time 0 nil #'cmacs-lql-chart-ask--offer grid answer)))))))

(defvar-local cmacs-lql-chart-ask--grid nil "The grid a proposal is for.")

(defvar-keymap cmacs-lql-chart-ask-mode-map
  :doc "Keymap of a proposed query."
  "C-c C-c" #'cmacs-lql-chart-ask-run
  "C-c C-k" #'quit-window)

(define-derived-mode cmacs-lql-chart-ask-mode text-mode "LQL-Proposal"
  "Major mode of a query a model proposed.  Read it, edit it, run it.")

(defun cmacs-lql-chart-ask--offer (grid answer)
  "Show a model's ANSWER, a query for GRID, to be read and run or not.
In a window that is not selected: it comes when it comes, and what is
being typed at that moment must not run it."
  (let ((pipeline (cmacs-lql-chart-ask--clean answer)))
    (cond ((string-empty-p pipeline) (message "The model proposed nothing"))
          ((buffer-live-p grid)
           (with-current-buffer (get-buffer-create "*LQL proposal*")
             (cmacs-lql-chart-ask-mode)
             (erase-buffer)
             (insert pipeline "\n")
             (goto-char (point-min))
             (setq cmacs-lql-chart-ask--grid grid)
             (setq header-line-format
                   "Read it.  C-c C-c runs it over the rows; C-c C-k drops it.")
             (display-buffer (current-buffer)
                             '((display-buffer-below-selected)
                               (window-height . 6))))
           (message "The model proposed a query; it is in *LQL proposal*")))))

(defun cmacs-lql-chart-ask-run ()
  "Run the query in this buffer over the rows it was proposed for."
  (interactive)
  (let ((grid cmacs-lql-chart-ask--grid)
        (text (string-trim (buffer-string))))
    (unless (buffer-live-p grid) (user-error "The rows are gone"))
    (when (string-empty-p text) (user-error "There is no query here"))
    (quit-window)
    (pop-to-buffer grid)
    (let ((display-buffer-overriding-action '(display-buffer-same-window)))
      (cmacs-lql-results-refine text))))

(provide 'cmacs-lql-chart-any)

;;; cmacs-lql-chart-any.el ends here
