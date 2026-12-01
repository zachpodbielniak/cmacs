;;; cmacs-lql-babel.el --- LQL source blocks run inside cmacs  -*- lexical-binding: t; -*-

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

;; ob-lql, which comes with LQL, runs the `lql' program.  That program
;; knows nothing of this Emacs, so a block could not read the editor's
;; own sources (buffers, notes, org_headings, activity, what you define),
;; and its charts could not have the Emacs theme's colours.
;;
;; This runs a block in cmacs instead when that is what the block needs:
;; `cmacs-lql-babel-engine' says when, and a block's own :engine header
;; (cmacs or program) wins.  What only the program does -- :var, :files,
;; :stdin, :source, :explain, another :format -- still goes to it.
;;
;;   #+begin_src lql :file sizes.svg :results file graphics
;;   fetch buffers | summarize bytes = sum(size), by: mode
;;   | sort bytes DESC | limit 8 | chart hbar
;;   #+end_src

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-lql)

(declare-function cmacs-lql-chart-svg "cmacs-lql-chart" (chart &optional width height theme))
(declare-function cmacs-lql-chart-png "cmacs-lql-chart" (chart file &optional width height theme))
(declare-function cmacs-lql-chart-text "cmacs-lql-chart" (chart &optional width height plain))
(declare-function cmacs-lql-chart-themes "cmacs-lql-chart" ())
(declare-function cmacs-lql-results--cell-string "cmacs-lql-results" (value))
(declare-function ob-lql--query "ob-lql" (body params))
(declare-function ob-lql--scalar-p "ob-lql" (params))
(declare-function ob-lql--graphics-file "ob-lql" (params))
(declare-function ob-lql--apply-colnames "ob-lql" (table params))
(defvar org-babel-header-args:lql)

(defcustom cmacs-lql-babel-engine 'auto
  "Where an Org LQL block runs.
`cmacs': in this Emacs, so it reads the editor's sources and its charts
have the Emacs theme's colours.  `program': the `lql' program, as ob-lql
does by itself.  `auto': in cmacs when the block names one of the
editor's sources or draws a chart into a file, else the program."
  :type '(choice (const auto) (const cmacs) (const program))
  :group 'cmacs-lql)

(defconst cmacs-lql-babel--program-only
  '(:var :files :input :stdin :source :from :timezone :now :flatten :args
         :explain :format)
  "Headers only the program understands.")

(defun cmacs-lql-babel--chart-file (params)
  "The picture file PARAMS asks for, or nil."
  (let ((file (cdr (assq :file params))))
    (and (stringp file) (string-match-p "\\.\\(svg\\|png\\)\\'" file)
         (expand-file-name file))))

(defun cmacs-lql-babel--here-p (query params)
  "Non-nil when the block QUERY with PARAMS is to run in this Emacs."
  (let ((engine (cdr (assq :engine params)))
        (needs (cl-find-if (lambda (h)
                             (let ((v (cdr (assq h params))))
                               (and v (not (equal v "no")))))
                           cmacs-lql-babel--program-only)))
    (when (stringp engine) (setq engine (intern engine)))
    (pcase (or engine cmacs-lql-babel-engine)
      ('program nil)
      (_ (when (and needs (eq engine 'cmacs))
           (user-error "%s needs :engine program" needs))
         (and (not needs)
              (cmacs-lql-available-p)
              (or (memq (or engine cmacs-lql-babel-engine) '(cmacs))
                  (cmacs-lql--referenced-sources query)
                  (cmacs-lql-babel--chart-file params)))))))

(defun cmacs-lql-babel--size (params)
  "The (COLUMNS . ROWS) of PARAMS' :chart-size, or (80 . 20)."
  (let ((size (cdr (assq :chart-size params))))
    (if (and size (string-match "\\`\\([0-9]+\\)x\\([0-9]+\\)\\'"
                                (format "%s" size)))
        (cons (string-to-number (match-string 1 (format "%s" size)))
              (string-to-number (match-string 2 (format "%s" size))))
      (cons 80 20))))

(defun cmacs-lql-babel--theme (params)
  "The chart theme of PARAMS, or nil for the user's."
  (let ((theme (cdr (assq :chart-theme params))))
    (when theme
      (setq theme (format "%s" theme))
      (cond ((equal theme "emacs") 'emacs)
            ((member theme (cmacs-lql-chart-themes)) theme)
            (t (user-error "No chart theme %s" theme))))))

(defun cmacs-lql-babel--execute (body params)
  "Run the LQL block BODY with PARAMS in this Emacs."
  (require 'cmacs-lql-chart)
  (require 'cmacs-lql-results)
  (let* ((query (ob-lql--query body params))
         (file (cmacs-lql-babel--chart-file params))
         (scalar (ob-lql--scalar-p params))
         (size (cmacs-lql-babel--size params))
         (payload (cmacs-lql-run-sync query :chart (if file 'always t)
                                      :text-width 120))
         (table (cmacs-lql-payload-table payload))
         (chart (plist-get table :chart)))
    (pcase (car payload)
      (:error (if (assq :error params)
                  (cadr payload)
                (user-error "LQL query failed: %s" (cadr payload))))
      (:cancelled (user-error "LQL query cancelled"))
      (_
       (cond
        (file
         (let ((w (* 10 (car size))) (h (* 20 (cdr size)))
               (theme (cmacs-lql-babel--theme params)))
           (if (string-suffix-p ".png" file t)
               (progn (cmacs-lql-chart-png chart file w h theme) nil)
             (let ((svg (car (cmacs-lql-chart-svg chart w h theme))))
               ;; With :results file graphics Org leaves the file to the
               ;; block; without it, it writes what the block returns.
               (if (not (ob-lql--graphics-file params))
                   svg
                 (with-temp-file file
                   (setq buffer-file-coding-system 'utf-8-unix)
                   (insert svg))
                 nil)))))
        (scalar
         (if chart
             (cmacs-lql-chart-text chart (car size) (cdr size) t)
           (or (plist-get (cdr payload) :text) "")))
        (t
         (ob-lql--apply-colnames
          (append (list (mapcar #'car (plist-get table :columns)))
                  (mapcar (lambda (row)
                            (mapcar (lambda (v)
                                      (cond ((null v) "")
                                            ((or (stringp v) (numberp v)) v)
                                            (t (substring-no-properties
                                                (cmacs-lql-results--cell-string v)))))
                                    row))
                          (plist-get table :rows)))
          params)))))))

(defun cmacs-lql-babel--around (program body params)
  "Run block BODY with PARAMS in cmacs when it belongs here, else by PROGRAM."
  (if (cmacs-lql-babel--here-p body params)
      (cmacs-lql-babel--execute body params)
    (funcall program body params)))

(with-eval-after-load 'ob-lql
  (add-to-list 'org-babel-header-args:lql '(engine . ((cmacs program))))
  (advice-add 'org-babel-execute:lql :around #'cmacs-lql-babel--around))

(provide 'cmacs-lql-babel)

;;; cmacs-lql-babel.el ends here
