;;; cmacs-lql-chart-tools.el --- LQL charts for agents and RPC  -*- lexical-binding: t; -*-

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

;; What the MCP tool `lql_chart', the D-Bus method Lql.Chart and
;; `emacsctl lql chart' call.  Each runs its own query, made for a model
;; by whoever dispatched it, so the sources it reads are redacted where
;; every query's are: at the snapshot (cmacs-redact.el).  None of them
;; draws a chart that is already on screen: those rows were read for the
;; user.

;;; Code:

(require 'subr-x)
(require 'cmacs-lql-chart)

(defun cmacs-lql-chart-tools--run (query)
  "Run QUERY; return a chart of its rows, or signal its error."
  (let ((p (cmacs-lql-run-sync query :max-rows 1 :chart 'always)))
    (pcase (car p)
      (:ok (cmacs-lql-chart-adopt (or (plist-get (cdr p) :chart)
                                      (error "the query has nothing to draw"))))
      (:error (error "%s" (cadr p)))
      (_ (error "cancelled")))))

(defun cmacs-lql-chart-tools--text-above (id)
  "Chart ID drawn as text to put above a table; \"\" when ID is nil."
  (if (null id)
      ""
    (let ((chart (cmacs-lql-chart-adopt id)))
      (unwind-protect
          (condition-case err
              (concat (cmacs-lql-chart-text chart 100 18 t) "\n")
            (cmacs-lql-error (format "(no chart: %s)\n\n" (cadr err))))
        (cmacs-lql-chart-release chart)))))

(defun cmacs-lql-query-text-async (done query &optional chart max-rows)
  "Run QUERY and call DONE once with its rows as a text table.
The body of the agent tool `lql_query'.  CHART t draws the rows above the
table whatever the query ends in; MAX-ROWS defaults to 100 and is at most
2000.  An error is the answer, as text starting \"Error: \".

Nothing waits: a tool runs on the main thread, which under `--gowl' is
the compositor's, and a query may take `cmacs-lql-timeout'.  The sources
are still snapshotted before this returns, inside the caller's dynamic
extent, so whether a model is asking is decided there."
  (cmacs-lql-run
   query
   (lambda (payload)
     (funcall
      done
      (condition-case err
          (pcase (car payload)
            (:ok (let ((p (cdr payload)))
                   (format "%s%s\n(%d rows, %.3fs)"
                           (cmacs-lql-chart-tools--text-above
                            (plist-get p :chart))
                           (or (plist-get p :text) "")
                           (plist-get p :rows) (plist-get p :elapsed))))
            (:error (concat "Error: " (cadr payload)))
            (_ "Error: cancelled"))
        (error (concat "Error: " (error-message-string err))))))
   :max-rows (if (and (integerp max-rows) (> max-rows 0))
                 (min max-rows 2000)
               100)
   :text-width 160
   :chart (if (eq chart t) 'always t)))

(defun cmacs-lql-chart-tools--theme (theme)
  "THEME, a caller's string, as `cmacs-lql-chart-svg' takes it."
  (cond ((or (null theme) (string-empty-p theme)) nil)
        ((equal theme "emacs") 'emacs)
        ((member theme (cmacs-lql-chart-themes)) theme)
        (t (error "no chart theme %S; there are: emacs, %s" theme
                  (string-join (cmacs-lql-chart-themes) ", ")))))

(defun cmacs-lql-chart-rpc (query format theme width height)
  "QUERY's chart as a string: FORMAT is \"svg\", or text.
THEME is a chart theme's name or empty; WIDTH and HEIGHT are pixels for
SVG and characters for text, 0 for the default.  An error is the answer,
as text starting \"error: \"."
  (condition-case err
      (let ((chart (cmacs-lql-chart-tools--run query))
            (theme (cmacs-lql-chart-tools--theme theme)))
       (unwind-protect
        (if (equal format "svg")
            (car (cmacs-lql-chart-svg chart (if (> width 0) width 800)
                                      (if (> height 0) height 400) theme))
          (unless (member format '("" "text"))
            (error "a chart's format is text or svg"))
          (cmacs-lql-chart-text chart (if (> width 0) (min width 400) 80)
                                (if (> height 0) (min height 200) nil) t))
         (cmacs-lql-chart-release chart)))
    (error (concat "error: " (error-message-string err)))))

(defun cmacs-lql-chart-mcp (query theme width height file)
  "Draw QUERY's chart into the PNG FILE for the MCP tool `lql_chart'.
Return \"ok: \" and what was drawn, or a string starting \"error: \"."
  (condition-case err
      (let* ((chart (cmacs-lql-chart-tools--run query))
             (what (cmacs-lql-chart-describe chart)))
        (unwind-protect
            (cmacs-lql-chart-png chart file
                                 (min (if (> width 0) width 900) 2000)
                                 (min (if (> height 0) height 450) 2000)
                                 (cmacs-lql-chart-tools--theme theme))
          (cmacs-lql-chart-release chart))
        (format "ok: %s chart of %d rows: x %s, y %s%s"
                (plist-get what :kind) (plist-get what :rows)
                (or (plist-get what :x) "the row")
                (string-join (plist-get what :y) ", ")
                (if-let* ((by (plist-get what :by))) (format ", by %s" by) "")))
    (error (concat "error: " (error-message-string err)))))

(provide 'cmacs-lql-chart-tools)

;;; cmacs-lql-chart-tools.el ends here
