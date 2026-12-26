;;; cmacs-lql.el --- LQL, the libre query language, in cmacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; Author: Zach Podbielniak
;; Keywords: data, tools, languages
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

;; LQL (deps/libre-query-language) is linked into this Emacs: the
;; language and every source the `lql' program has -- files of any
;; format, git, exec, the journal, coredumps, Kubernetes, SQL.  This file
;; is the Lisp side of it:
;;
;;  - Editor-state sources.  `cmacs-lql-define-source' makes any Lisp
;;    function a source: buffers, windows, processes, org headings, the
;;    kill ring, ... ship with cmacs, and a user adds their own the same
;;    way.  A source's rows are snapshotted on this thread just before a
;;    query that names it runs, because the query itself runs on a
;;    worker thread that must never touch Lisp.
;;
;;  - Running queries: `cmacs-lql-run' (async, callback) and
;;    `cmacs-lql-run-sync' (for MCP/D-Bus/brigade callers that wait).
;;    Results land in a grid buffer (cmacs-lql-results.el) or a REPL
;;    (cmacs-lql-repl.el).
;;
;;  - Out-of-the-box editing of .lql files: the upstream `lql-mode' is
;;    found (in-tree or installed), eglot runs `lql-language-server'
;;    against an environment file describing THIS cmacs's environment
;;    (so completion knows `buffers' and friends), and C-c C-c runs the
;;    query at point.
;;
;; Everything here is read-only: no source writes to the editor.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)

(declare-function cmacs-lql--run "cmacs-lql-defuns.c" (query &optional options callback))
(declare-function cmacs-lql--poll "cmacs-lql-defuns.c" (id))
(declare-function cmacs-lql--cancel "cmacs-lql-defuns.c" (id))
(declare-function cmacs-lql--define-source "cmacs-lql-defuns.c" (name columns &optional description))
(declare-function cmacs-lql--describe "cmacs-lql-defuns.c" ())
(declare-function cmacs-lql--complete "cmacs-lql-defuns.c" (text pos))
(declare-function cmacs-lql--hover "cmacs-lql-defuns.c" (text pos))
(declare-function cmacs-lql--signature "cmacs-lql-defuns.c" (text pos))
(declare-function cmacs-lql--diagnose "cmacs-lql-defuns.c" (text))
(declare-function cmacs-lql--explain "cmacs-lql-defuns.c" (text))
(declare-function cmacs-lql--format "cmacs-lql-defuns.c" (text &optional width))
(declare-function cmacs-lql--sources "cmacs-lql-defuns.c" ())
(declare-function cmacs-lql--version "cmacs-lql-defuns.c" ())
(declare-function cmacs-lql-results-show "cmacs-lql-results" (query payload &rest props))
(declare-function cmacs-lql-results--loading "cmacs-lql-results" (query &rest props))
(declare-function cmacs-lql-chart-adopt "cmacs-lql-chart" (id))
(declare-function cmacs-lsp-ensure "cmacs-lsp" ())
(declare-function lql-mode "lql-mode" ())
(declare-function eglot-current-server "eglot" ())
(declare-function eglot-shutdown "eglot" (server &optional interactive timeout preserve-buffers))
(declare-function org-agenda-files "org" (&optional unrestricted archives))
(declare-function gowl-list-clients "cmacs-gowl.c" ())
(declare-function bookmark-get-filename "bookmark" (bookmark-name-or-record))
(declare-function bookmark-get-position "bookmark" (bookmark-name-or-record))
(defvar bookmark-alist)
(defvar cmacs-redact-resolve-projects)
(declare-function cmacs-redact-active-p "cmacs-redact" ())
(declare-function cmacs-redact-ready-p "cmacs-redact" ())
(declare-function cmacs-redact-generation "cmacs-redact" ())
(declare-function cmacs-redact-text "cmacs-redact" (string))
(declare-function cmacs-redact-url "cmacs-redact" (url))
(declare-function cmacs-redact-file "cmacs-redact" (file))
(declare-function cmacs-redact-buffer-name "cmacs-redact" (name))
(declare-function cmacs-redact-window "cmacs-redact" (app title &optional pid))
(declare-function gowl-client-info "cmacs-gowl.c" (client))
(declare-function gowl-client-pid "cmacs-gowl.c" (client))
(defvar recentf-list)
(defvar eglot-server-programs)
(defvar lql-register-with-eglot)
(defvar lql-language-server-program)
(defvar lql-environment-commands)
(defvar lql-mode-map)

(defgroup cmacs-lql nil
  "LQL, the libre query language, linked into cmacs."
  :group 'cmacs
  :prefix "cmacs-lql-")

(define-error 'cmacs-lql-unavailable "LQL is not built into this cmacs")

;;;; Customization

(defcustom cmacs-lql-max-rows 5000
  "Most rows a query hands back to a results buffer or the REPL.
The query still runs in full -- `total' counts every row -- but a
million-row grid helps nobody.  Nil means no limit."
  :type '(choice (const :tag "No limit" nil) natnum))

(defcustom cmacs-lql-timeout 120
  "Seconds before a query run from cmacs gives up.  Nil: liblql's own."
  :type '(choice (const :tag "liblql's default" nil) natnum))

(defcustom cmacs-lql-max-bytes nil
  "Bytes of strings and arrays a query run from cmacs may make.
Nil means liblql's own budget, 256 MiB.  A query that makes more fails
with an error instead of taking the editor's memory with it.  Rows that
are only passed through are not counted; `cmacs-lql-max-rows' is the
bound on what comes back."
  :type '(choice (const :tag "liblql's default" nil) natnum))

(defcustom cmacs-lql-org-max-files 200
  "Most org files the `org_headings' source reads per query.
The source reads `org-agenda-files'; a query that names it pays for
every file, so the bound keeps a stray `from org_headings' cheap."
  :type 'natnum)

(defcustom cmacs-lql-kill-ring-max-chars 500
  "Characters of each kill kept by the `kill_ring' source's text column."
  :type 'natnum)

(defcustom cmacs-lql-environment-file
  (expand-file-name "cmacs/lql-environment.json"
                    (or (getenv "XDG_CACHE_HOME") "~/.cache"))
  "Where cmacs writes its LQL environment for the language server.
`lql-language-server --environment' reads it, so completion, hover and
diagnostics in .lql buffers know cmacs's own sources."
  :type 'file)

(defcustom cmacs-lql-auto-eglot t
  "Non-nil means .lql buffers start eglot with cmacs's environment."
  :type 'boolean)

;;;; Availability and locating the dep

(defun cmacs-lql-available-p ()
  "Non-nil when this cmacs was built --with-cmacs-lql."
  (fboundp 'cmacs-lql--run))

(defun cmacs-lql--ensure ()
  "Signal `cmacs-lql-unavailable' unless LQL is built in."
  (unless (cmacs-lql-available-p)
    (signal 'cmacs-lql-unavailable
            (list "rebuild cmacs --with-cmacs-lql"))))

(defun cmacs-lql--dep-dir ()
  "The deps/libre-query-language checkout this cmacs was built from, or nil."
  (let ((dir (and (bound-and-true-p source-directory)
                  (expand-file-name "deps/libre-query-language"
                                    source-directory))))
    (and dir (file-directory-p dir) dir)))

(defun cmacs-lql--build-dir ()
  "The dep's build directory holding the lql programs, or nil."
  (when-let* ((dep (cmacs-lql--dep-dir)))
    (or (and (getenv "CMACS_LQL_DIR")
             (file-directory-p (getenv "CMACS_LQL_DIR"))
             (getenv "CMACS_LQL_DIR"))
        (cl-find-if (lambda (d)
                      (file-executable-p
                       (expand-file-name "lql-language-server" d)))
                    (list (expand-file-name "build/debug" dep)
                          (expand-file-name "build/release" dep))))))

(defun cmacs-lql-program (name)
  "Absolute file name of the lql program NAME, or nil.
The tree's own build wins over an installed copy, so a dev build
always talks to the server it was built with."
  (or (when-let* ((dir (cmacs-lql--build-dir))
                  (file (expand-file-name name dir)))
        (and (file-executable-p file) file))
      (executable-find name)))

(defun cmacs-lql--load-lql-mode ()
  "Load the upstream `lql-mode', from site-lisp or the dep checkout."
  (or (featurep 'lql-mode)
      (progn
        ;; cmacs registers its own eglot contact (with cmacs's
        ;; environment); the upstream one would race it.
        (setq lql-register-with-eglot nil)
        (or (require 'lql-mode nil t)
            (when-let* ((dep (cmacs-lql--dep-dir))
                        (dir (expand-file-name "editors/emacs" dep)))
              (when (file-readable-p (expand-file-name "lql-mode.el" dir))
                (add-to-list 'load-path dir)
                (require 'lql-mode nil t)))))))

;;;; Value conversion: Lisp rows -> JSON for a snapshot

(defconst cmacs-lql--types
  '((string . "String") (int . "Int") (integer . "Int") (double . "Double")
    (float . "Double") (number . "Double") (boolean . "Boolean")
    (bool . "Boolean") (timestamp . "Timestamp") (duration . "Duration")
    (array . "Array") (list . "Array") (record . "Record") (any . "Any"))
  "Column type symbols `cmacs-lql-define-source' accepts, and LQL's names.")

(defun cmacs-lql--type-name (type)
  "LQL's name for the column TYPE symbol."
  (or (cdr (assq type cmacs-lql--types))
      (error "cmacs-lql: unknown column type %S (one of %s)" type
             (mapconcat (lambda (c) (symbol-name (car c))) cmacs-lql--types " "))))

(defun cmacs-lql--json-string (string)
  "STRING as `json-serialize' takes it: without properties, and valid UTF-8.
A kill or a file name may hold bytes that are no character at all, and
one of them would refuse the whole source; each is shown as U+FFFD."
  (let ((string (substring-no-properties string)))
    (unless (multibyte-string-p string)
      (setq string (decode-coding-string string 'utf-8)))
    (replace-regexp-in-string (rx (not (any (0 . #xd7ff) (#xe000 . #x10ffff))))
                              "\uFFFD" string t t)))

(defun cmacs-lql--json-value (value type)
  "VALUE as something `json-serialize' takes, for a column of TYPE."
  (cond
   ((and (null value) (eq type 'boolean)) :false)
   ((eq value t) t)
   ;; A row that came out of a query and goes back in (a refinement, a
   ;; chart of the rows shown) says false and null as the parser did.
   ((memq value '(:false :null)) value)
   ((null value) :null)
   ((stringp value) (cmacs-lql--json-string value))
   ((numberp value) value)
   ((symbolp value) (cmacs-lql--json-string (symbol-name value)))
   ((bufferp value) (cmacs-lql--json-string (or (buffer-name value) "")))
   ((markerp value) (or (marker-position value) :null))
   ((and (consp value) (eq type 'timestamp)) (float-time value))
   ((and (consp value) (keywordp (car value)))   ; a plist: a record
    (cmacs-lql--plist-object value))
   ((listp value) (vconcat (mapcar (lambda (v) (cmacs-lql--json-value v 'any))
                                   value)))
   ((vectorp value) (vconcat (mapcar (lambda (v) (cmacs-lql--json-value v 'any))
                                     value)))
   (t (cmacs-lql--json-string (format "%S" value)))))

(defun cmacs-lql--plist-object (plist)
  "PLIST (keyword keys) as an alist object for `json-serialize'."
  (let (out)
    (while plist
      (push (cons (intern (substring (symbol-name (car plist)) 1))
                  (cmacs-lql--json-value (cadr plist) 'any))
            out)
      (setq plist (cddr plist)))
    (nreverse out)))

(defun cmacs-lql--row-object (row columns)
  "ROW (a plist or alist) as a JSON object, typed by COLUMNS."
  (let ((pairs (if (and (consp row) (keywordp (car row)))
                   (cl-loop for (k v) on row by #'cddr
                            collect (cons (substring (symbol-name k) 1) v))
                 (mapcar (lambda (p) (cons (format "%s" (car p)) (cdr p))) row))))
    (mapcar (lambda (p)
              (let ((type (or (cdr (assoc (car p) columns)) 'any)))
                (cons (intern (car p)) (cmacs-lql--json-value (cdr p) type))))
            pairs)))

(defun cmacs-lql--type-symbol (name)
  "The column type symbol for LQL's type NAME."
  (or (car (rassoc name cmacs-lql--types)) 'any))

(defun cmacs-lql--result-rows (columns rows)
  "ROWS of a result (vectors, under COLUMNS) as rows of an Elisp source.
Returns a list of alists.  A duration is microseconds in a result's JSON
and seconds in a source's rows, so those columns are divided."
  (let ((cols (mapcar (lambda (c) (cons (car c) (equal (cdr c) "Duration")))
                      columns)))
    (mapcar (lambda (row)
              (cl-loop for c in cols for i from 0
                       for v = (aref row i)
                       collect (cons (car c)
                                     (if (and (cdr c) (numberp v))
                                         (/ v 1e6)
                                       v))))
            rows)))

(defun cmacs-lql-quote-field (name)
  "NAME as it is written in a query: in backquotes when it needs them."
  (if (string-match-p "\\`[A-Za-z_][A-Za-z0-9_]*\\'" name)
      name
    (concat "`" (string-replace "`" "``" name) "`")))

;;;; The source registry

(defvar cmacs-lql--sources (make-hash-table :test #'equal)
  "Source name -> plist of Elisp sources.
Keys: :columns :function :description, and optionally :generation
\(`cmacs-lql-set-source-generation') and :redaction
\(`cmacs-lql-set-source-redaction').")

(defun cmacs-lql-define-source (name columns function
                                     &optional description redaction)
  "Define the LQL source NAME, whose rows FUNCTION returns.

COLUMNS is a list of (COLUMN TYPE) pairs, COLUMN a string and TYPE one
of `string', `int', `double', `boolean', `timestamp', `duration',
`array', `record' or `any'.  FUNCTION takes no arguments and returns a
list of rows, each a plist (:column VALUE ...) or an alist.  A
timestamp may be a Lisp time value or `float-time' seconds; a boolean
column reads nil as false.  Columns a row leaves out are NULL, and
fields it has beyond COLUMNS come along untyped.

FUNCTION runs on the editor thread just before every query that names
NAME, so keep it cheap or bounded.  DESCRIPTION is a one-line summary
shown by completion and hover.  Redefining NAME replaces it.

REDACTION says what the columns ARE, so that a query made for a model
shows them the way the user's privacy rules allow; see
`cmacs-lql-set-source-redaction', which is the same thing after the
fact.  Left out, every string a model is shown from this source goes
through the free-text rules.

  (cmacs-lql-define-source \"features\" \\='((\"name\" string))
    (lambda () (mapcar (lambda (f) (list :name f)) features))
    \"Loaded Lisp features.\")"
  (cl-check-type name string)
  (unless (string-match-p "\\`[A-Za-z_][A-Za-z0-9_]*\\'" name)
    (error "cmacs-lql: %S is not a valid source name" name))
  (let ((cols (mapcar (lambda (c) (cons (car c) (cadr c))) columns)))
    (dolist (c cols) (cmacs-lql--type-name (cdr c)))
    (cmacs-lql--check-redaction redaction)
    (puthash name (list :columns cols :function function
                        :description description
                        :redaction redaction)
             cmacs-lql--sources)
    (cmacs-lql--forget-snapshots name)
    (when (cmacs-lql-available-p)
      (cmacs-lql--define-source
       name
       (json-serialize
        (vconcat (mapcar (lambda (c)
                           `((name . ,(car c))
                             (type . ,(cmacs-lql--type-name (cdr c)))))
                         cols)))
       description)
      (cmacs-lql--environment-changed))
    name))

(defun cmacs-lql-source-names ()
  "Names of the Elisp-defined sources, sorted."
  (sort (hash-table-keys cmacs-lql--sources) #'string<))

(defun cmacs-lql--names-p (name query)
  "Non-nil when the LQL QUERY may read the source NAME.

NAME counts wherever it stands with no letter, digit or underscore
against it: those are LQL's identifier characters, spelled out rather
than left to `\\_<', which asks a syntax table -- and takes
`buffers|limit' for one symbol in most of them, the standard one
included.  `fetch' also takes its source as a string, where a \\uXXXX
escape can stand for any letter, so those are read first.  A name in a
comment or a field counts too: what hangs on this is whether private rows
are redacted or withheld, so it errs towards yes."
  (let ((case-fold-search nil))
    (and (string-match-p
          (concat "\\(?:\\`\\|[^A-Za-z_]\\)" (regexp-quote name)
                  "\\(?:[^A-Za-z0-9_]\\|\\'\\)")
          (replace-regexp-in-string
           "\\\\u\\([[:xdigit:]]\\{4\\}\\)"
           (lambda (escape) (string (string-to-number (substring escape 2) 16)))
           query t t))
         t)))

(defun cmacs-lql--referenced-sources (query)
  "The Elisp source names QUERY may read, see `cmacs-lql--names-p'."
  (cl-loop for name being the hash-keys of cmacs-lql--sources
           when (cmacs-lql--names-p name query)
           collect name))

(defvar cmacs-lql--snapshot-cache (make-hash-table :test #'equal)
  "(SOURCE-NAME . REDACTED) -> (KEY . JSON), for sources with a generation.

REDACTED is t for a snapshot made for a model and nil for one made for
the user.  The two are different entries on purpose, not one entry with
a longer key: a snapshot made for the user holds exactly the rows the
rules exist to keep from a model, and the only way to be sure one is
never handed out as the other is for them never to be in the same
place.")

(defun cmacs-lql--forget-snapshots (name)
  "Drop every cached snapshot of source NAME, redacted or not."
  (remhash (cons name nil) cmacs-lql--snapshot-cache)
  (remhash (cons name t) cmacs-lql--snapshot-cache))

(defun cmacs-lql-set-source-generation (name function)
  "Give Elisp source NAME a generation FUNCTION, to reuse its snapshot.
FUNCTION takes no arguments and returns a value that changes (under
`equal') whenever the source's rows would.  While it returns the same
value, a query reuses the last snapshot's JSON instead of calling the
source function and serialising every row again -- worth it for a
source with thousands of rows, like `notes'."
  (let ((spec (or (gethash name cmacs-lql--sources)
                  (error "cmacs-lql: no source %s" name))))
    (puthash name (plist-put spec :generation function) cmacs-lql--sources)
    (cmacs-lql--forget-snapshots name)))

;;;; Redaction: what a model is shown of a source
;;
;; A query an agent submits reads these sources like any other, so the
;; rows are put through the user's privacy rules (cmacs-redact.el) HERE,
;; at the snapshot -- once, for every tool, watch and RPC surface that
;; can run a query -- and not in each tool.  The snapshot is taken on the
;; editor thread inside the dynamic extent of whoever asked, which is the
;; one moment "is a model asking?" has an answer.

(defconst cmacs-lql-redaction-roles
  '(buffer file url app title pid text derived plain)
  "What a column of a source may be declared to be.

  `buffer'   a buffer name.  The row goes when the buffer is excluded;
             else the name is shown as the rules rewrite it.
  `file'     a file name.  The row goes when the file is excluded (by
             name: nothing is opened or looked up); else it is shown as
             the rules rewrite it.
  `url'      a URL: likewise.
  `app'      a window's app id, `title' its title, `pid' its process.
             Together they are one window: the row goes when the window
             is excluded, else app and title are shown rewritten.
  `text'     free text, through the free-text rules.  A list of strings
             is redacted element by element.
  `derived'  something computed from this row's buffer, file, URL or
             window -- a directory, a relative path, a base name.  Kept
             when the rules left those alone, blanked when they rewrote
             one: a hashed file name beside its untouched directory and
             base name hides nothing.
  `plain'    not sensitive: a mode, a state, an id.  Shown as it is.

A column that is not declared is `text' when it holds a string and
`plain' otherwise.")

(defun cmacs-lql--check-redaction (redaction)
  "Signal unless REDACTION is something `cmacs-lql-set-source-redaction' takes."
  (cond
   ((or (null redaction) (eq redaction 'none) (functionp redaction)))
   ((and (listp redaction)
         (cl-every (lambda (cell)
                     (and (consp cell) (stringp (car cell))
                          (memq (cdr cell) cmacs-lql-redaction-roles)))
                   redaction)))
   (t (error "cmacs-lql: a redaction is nil, `none', a function, or an alist of (COLUMN . ROLE) with ROLE one of %s"
             cmacs-lql-redaction-roles))))

(defun cmacs-lql-set-source-redaction (name redaction)
  "Say how Elisp source NAME is shown to a model.

When a query is made for a model -- by an agent's tool call, over MCP,
D-Bus or emacsctl, by an agent's watch; see `cmacs-redact-active-p' --
the source's rows pass through the user's privacy rules before the query
sees them.  Your own queries never do.  REDACTION is one of:

  an alist of (COLUMN . ROLE), COLUMN a string and ROLE one of
      `cmacs-lql-redaction-roles', saying what the columns are;
  a function of one argument, the rows as alists keyed by column name
      (strings), returning the rows a model may see -- for a source
      whose rule is not a matter of column roles.  It may call
      `cmacs-lql-redact-rows' for the part that is;
  the symbol `none': the rows are already what a model may see (the
      journal's `activity', filtered when it was recorded);
  nil, the default: nothing is known about the columns, so every string
      in every row goes through the free-text rules.

Whatever it is, when the rules are not usable, or redacting a source
signals, a model's query sees that source with no rows."
  (let ((spec (or (gethash name cmacs-lql--sources)
                  (error "cmacs-lql: no source %s" name))))
    (cmacs-lql--check-redaction redaction)
    (puthash name (plist-put spec :redaction redaction) cmacs-lql--sources)
    (cmacs-lql--forget-snapshots name)))

(defun cmacs-lql--row-alist (row)
  "ROW (a plist or an alist) as an alist keyed by column-name strings."
  (if (and (consp row) (keywordp (car row)))
      (cl-loop for (k v) on row by #'cddr
               collect (cons (substring (symbol-name k) 1) v))
    (mapcar (lambda (p) (cons (format "%s" (car p)) (cdr p))) row)))

(defun cmacs-lql--redact-text-value (value memo)
  "VALUE with every string in it through the free-text rules.
MEMO caches strings already done: a column repeats itself down a table."
  (cond
   ((stringp value)
    (let ((hit (gethash value memo 'miss)))
      (if (eq hit 'miss)
          (puthash value (cmacs-redact-text value) memo)
        hit)))
   ((and (consp value) (not (keywordp (car value))) (proper-list-p value))
    (mapcar (lambda (v) (cmacs-lql--redact-text-value v memo)) value))
   ((vectorp value)
    (vconcat (mapcar (lambda (v) (cmacs-lql--redact-text-value v memo))
                     value)))
   (t value)))

(defun cmacs-lql-redact-rows (rows roles)
  "Return ROWS as a model may be shown them, with columns as ROLES says.

ROWS are plists or alists; ROLES is an alist of (COLUMN . ROLE) as for
`cmacs-lql-set-source-redaction'.  The result is a list of alists keyed
by column-name strings, without the rows the rules exclude.

This applies the rules whoever is asking -- a source's redaction
function is only called for a model -- except that outside a
model-facing context the functions of cmacs-redact.el are themselves the
identity.  Nothing here touches the disk."
  (require 'cmacs-redact)
  (let ((names (make-hash-table :test #'equal))
        (texts (make-hash-table :test #'equal))
        ;; A project is looked up on disk the first time a buffer is
        ;; seen.  Not from here: this is one pass over every buffer, on
        ;; the editor thread.  What is already known is still used.
        (cmacs-redact-resolve-projects nil)
        out)
    (cl-flet ((entity (kind value)
                ;; (SHOWN) for a value that may be shown, nil to drop
                ;; the row.  Memoised per kind and value.
                (let* ((key (cons kind value))
                       (hit (gethash key names 'miss)))
                  (if (not (eq hit 'miss))
                      hit
                    (puthash key
                             (let ((shown (pcase kind
                                            ('buffer (cmacs-redact-buffer-name value))
                                            ('file (cmacs-redact-file value))
                                            ('url (cmacs-redact-url value)))))
                               (and shown (list shown)))
                             names)))))
      (dolist (row rows)
        (let* ((row (cmacs-lql--row-alist row))
               (keep t) (rewritten nil)
               (app (cl-find 'app roles :key #'cdr))
               (title (cl-find 'title roles :key #'cdr))
               (pid (cl-find 'pid roles :key #'cdr)))
          ;; The things a row is about first: they decide whether there
          ;; is a row at all.
          (dolist (cell row)
            (let ((role (cdr (assoc (car cell) roles))))
              (when (and keep (memq role '(buffer file url))
                         (stringp (cdr cell)))
                (let ((shown (entity role (cdr cell))))
                  (cond ((null shown) (setq keep nil))
                        ((not (equal (car shown) (cdr cell)))
                         (setq rewritten t)
                         (setcdr cell (car shown))))))))
          (when (and keep (or app title))
            (let* ((app-cell (and app (assoc (car app) row)))
                   (title-cell (and title (assoc (car title) row)))
                   (pid-cell (and pid (assoc (car pid) row))))
              (when (or (stringp (cdr app-cell)) (stringp (cdr title-cell)))
                (let ((shown (cmacs-redact-window (cdr app-cell)
                                                  (cdr title-cell)
                                                  (cdr pid-cell))))
                  (if (null shown)
                      (setq keep nil)
                    (unless (and (equal (car shown) (cdr app-cell))
                                 (equal (cdr shown) (cdr title-cell)))
                      (setq rewritten t))
                    (when app-cell (setcdr app-cell (car shown)))
                    (when title-cell (setcdr title-cell (cdr shown))))))))
          (when keep
            (dolist (cell row)
              (let ((role (if (assoc (car cell) roles)
                              (cdr (assoc (car cell) roles))
                            'text)))
                (pcase role
                  ('text (setcdr cell (cmacs-lql--redact-text-value
                                       (cdr cell) texts)))
                  ('derived (when rewritten (setcdr cell nil))))))
            (push row out)))))
    (nreverse out)))

(defun cmacs-lql--redacted-rows (name spec rows)
  "ROWS of source NAME (its SPEC) as a model may be shown them.
No rows when the rules are not usable or anything here signals: a source
that cannot be redacted is, to a model, an empty one."
  (condition-case nil
      (let ((redaction (plist-get spec :redaction)))
        (cond
         ((not (cmacs-redact-ready-p)) nil)
         ((eq redaction 'none) rows)
         ((functionp redaction)
          (funcall redaction (mapcar #'cmacs-lql--row-alist rows)))
         (t (cmacs-lql-redact-rows rows redaction))))
    (error
     ;; Not the error itself: it could quote a row.
     (message "cmacs-lql: source %s could not be redacted; a model sees no rows"
              name)
     nil)))

(defun cmacs-lql--model-facing-p ()
  "Non-nil when the query being submitted is for a model.
Asked on the editor thread while the snapshots are taken, inside the
dynamic extent of whoever submitted the query."
  (require 'cmacs-redact)
  (cmacs-redact-active-p))

(defun cmacs-lql--snapshot (name)
  "Rows of Elisp source NAME as a JSON array string.

A snapshot made for a model is the redacted one.  It is cached apart
from the one made for the user (see `cmacs-lql--snapshot-cache'), and
its key also carries `cmacs-redact-generation', so a change of rules is
a change of snapshot."
  (let* ((spec (gethash name cmacs-lql--sources))
         (redacted (and (cmacs-lql--model-facing-p) t))
         (gen-fn (plist-get spec :generation))
         (key (and gen-fn
                   (list (funcall gen-fn)
                         (and redacted (cmacs-redact-generation)))))
         (slot (cons name redacted))
         (hit (and gen-fn (gethash slot cmacs-lql--snapshot-cache))))
    (if (and hit (equal (car hit) key))
        (cdr hit)
      (let ((json (cmacs-lql--snapshot-1 name spec redacted)))
        (when gen-fn (puthash slot (cons key json) cmacs-lql--snapshot-cache))
        json))))

(defun cmacs-lql--snapshot-1 (name spec &optional redacted)
  "Serialise the rows of Elisp source NAME (its SPEC) to a JSON array.
REDACTED non-nil means the rows are for a model."
  (let* ((columns (plist-get spec :columns))
         (rows (condition-case err
                   (funcall (plist-get spec :function))
                 (error
                  (message "cmacs-lql: source %s failed: %s" name
                           (error-message-string err))
                  nil)))
         (rows (if redacted
                   (cmacs-lql--redacted-rows name spec rows)
                 rows)))
    (json-serialize
     (vconcat (mapcar (lambda (row) (cmacs-lql--row-object row columns))
                      rows))
     :null-object :null :false-object :false)))

(defun cmacs-lql--snapshots (query)
  "The :snapshots alist for QUERY."
  (mapcar (lambda (name) (cons name (cmacs-lql--snapshot name)))
          (cmacs-lql--referenced-sources query)))

;;;; Running queries

(defun cmacs-lql-run (query callback &rest options)
  "Run the LQL QUERY; call CALLBACK with its payload.  Return the id.

The payload is (:ok :json JSON :text TEXT :rows N :elapsed SECS :chart ID),
\(:error MESSAGE) or (:cancelled).  CALLBACK nil means collect it with
`cmacs-lql-wait'.  OPTIONS: :max-rows (default `cmacs-lql-max-rows'),
:text-width (also render the table as text), :timeout in seconds
\(default `cmacs-lql-timeout'), :max-bytes (default
`cmacs-lql-max-bytes'), and :chart, t to be given the result's chart
when it has one and `always' to be given one whatever the query did.  A
caller that asks for the chart takes it with `cmacs-lql-chart-adopt',
which is what frees it."
  (cmacs-lql--ensure)
  (let ((max-rows (if (plist-member options :max-rows)
                      (plist-get options :max-rows)
                    cmacs-lql-max-rows))
        (timeout (if (plist-member options :timeout)
                     (plist-get options :timeout)
                   cmacs-lql-timeout)))
    (cmacs-lql--run query
                    (append (list :snapshots (cmacs-lql--snapshots query))
                            (and max-rows (list :max-rows max-rows))
                            (and (plist-get options :text-width)
                                 (list :text-width (plist-get options :text-width)))
                            (and (plist-get options :chart)
                                 (list :chart (plist-get options :chart)))
                            (when-let* ((bytes (if (plist-member options :max-bytes)
                                                   (plist-get options :max-bytes)
                                                 cmacs-lql-max-bytes)))
                              (list :max-bytes bytes))
                            (and timeout (list :timeout (* 1000 timeout))))
                    callback)))

(defun cmacs-lql-wait (id &optional timeout)
  "Wait for LQL request ID and return its payload.
Polls with `accept-process-output', never `sit-for', so it is safe
inside MCP and D-Bus dispatch.  Gives up after TIMEOUT seconds
\(default `cmacs-lql-timeout' plus a margin), cancelling the request."
  (let ((deadline (+ (float-time) (or timeout (+ (or cmacs-lql-timeout 3600) 15))))
        payload)
    (unwind-protect
        (progn
          (while (and (not (setq payload (cmacs-lql--poll id)))
                      (< (float-time) deadline))
            (accept-process-output nil 0.02))
          (or payload (list :error (format "LQL request %s timed out" id))))
      (unless payload
        (cmacs-lql--cancel id)
        ;; It still finishes once; collect it so the C side forgets it.
        (run-with-timer 1 nil (lambda ()
                                (cmacs-lql--discard id)))))))

(defun cmacs-lql--discard (id &optional tries)
  "Collect request ID and drop what it made; look again while it runs."
  (let ((payload (ignore-errors (cmacs-lql--poll id))))
    (cond (payload
           (when-let* ((chart (plist-get (cdr payload) :chart)))
             (cmacs-lql--chart-free chart)))
          ((< (or tries 0) 60)
           (run-with-timer 5 nil #'cmacs-lql--discard id (1+ (or tries 0)))))))
(declare-function cmacs-lql--chart-free "cmacs-lql-defuns.c" (id))

(defun cmacs-lql-run-sync (query &rest options)
  "Run the LQL QUERY and return its payload (see `cmacs-lql-run').
Blocks the caller, not the query: that runs on the LQL worker thread."
  (cmacs-lql-wait (apply #'cmacs-lql-run query nil options)))

(defun cmacs-lql-parse (json)
  "Parse a result JSON into a table plist.
That is (:columns ((NAME . TYPE)...) :rows (VECTOR...) :total N)."
  (let* ((doc (json-parse-string json :object-type 'alist :array-type 'array
                                 :null-object nil :false-object :false))
         (columns (mapcar (lambda (c) (cons (alist-get 'name c) (alist-get 'type c)))
                          (alist-get 'columns doc)))
         (rows (append (alist-get 'rows doc) nil)))
    (list :columns columns :rows rows :total (alist-get 'total doc))))

(defun cmacs-lql-payload-table (payload)
  "The parsed table of an :ok PAYLOAD, or nil.
Its :chart, when the run was asked for one and there is one, is a
`cmacs-lql-chart', freed when nothing refers to it."
  (when (eq (car payload) :ok)
    (append (cmacs-lql-parse (plist-get (cdr payload) :json))
            (when-let* ((id (plist-get (cdr payload) :chart)))
              (require 'cmacs-lql-chart)
              (list :chart (cmacs-lql-chart-adopt id))))))

;;;; Editor helpers that must never wait

(defmacro cmacs-lql--unless-busy (&rest body)
  "Run BODY; nil when a running query holds the LQL environment."
  (declare (indent 0) (debug t))
  `(condition-case nil (progn ,@body) (cmacs-lql-busy nil)))

(defun cmacs-lql--byte-to-char (text byte)
  "The character index in TEXT of BYTE, a UTF-8 byte offset."
  (if (multibyte-string-p text)
      (length (decode-coding-string
               (substring (encode-coding-string text 'utf-8 t) 0
                          (min byte (string-bytes text)))
               'utf-8 t))
    byte))

(defun cmacs-lql-completions (text pos)
  "Completion candidates for LQL TEXT at character index POS.
A list of (LABEL KIND DETAIL DOC START END), START and END character
indices of the text a candidate replaces.  Nil while a query runs."
  (cmacs-lql--unless-busy
    (when-let* ((json (cmacs-lql--complete text pos)))
      (mapcar (lambda (c)
                (let* ((start (cmacs-lql--byte-to-char text (alist-get 'offset c)))
                       (end (cmacs-lql--byte-to-char
                             text (+ (alist-get 'offset c) (alist-get 'length c)))))
                  (list (alist-get 'insert c) (alist-get 'kind c)
                        (alist-get 'detail c) (alist-get 'doc c) start end)))
              (json-parse-string json :object-type 'alist :array-type 'list
                                 :null-object nil)))))

(defun cmacs-lql-hover-text (text pos)
  "Hover documentation for LQL TEXT at character index POS, or nil."
  (cmacs-lql--unless-busy
    (when-let* ((json (cmacs-lql--hover text pos)))
      (alist-get 'text (json-parse-string json :object-type 'alist)))))

(defun cmacs-lql-signature-text (text pos)
  "One-line signature of the call around POS in LQL TEXT, or nil."
  (cmacs-lql--unless-busy
    (when-let* ((json (cmacs-lql--signature text pos)))
      (let ((sig (json-parse-string json :object-type 'alist :null-object nil)))
        (alist-get 'signature sig)))))

;;;; Environment file for the language server

(defvar cmacs-lql--environment-timer nil
  "Pending rewrite of `cmacs-lql-environment-file'.")

(defun cmacs-lql-write-environment ()
  "Write cmacs's LQL environment to `cmacs-lql-environment-file'.
Returns the file name, or nil when a running query held the
environment (a retry is scheduled)."
  (cmacs-lql--ensure)
  (let ((json (cmacs-lql--unless-busy (cmacs-lql--describe))))
    (if (not json)
        (progn (cmacs-lql--environment-changed) nil)
      (make-directory (file-name-directory cmacs-lql-environment-file) t)
      ;; Write then rename: the server watches the file and must never
      ;; read half of it.
      (let ((tmp (make-temp-file (expand-file-name
                                  ".lql-env" (file-name-directory
                                              cmacs-lql-environment-file)))))
        (with-temp-file tmp
          (set-buffer-file-coding-system 'utf-8-unix)
          (insert json))
        (rename-file tmp cmacs-lql-environment-file t))
      cmacs-lql-environment-file)))

(defun cmacs-lql--environment-changed ()
  "Rewrite the environment file soon (debounced)."
  (when (timerp cmacs-lql--environment-timer)
    (cancel-timer cmacs-lql--environment-timer))
  (setq cmacs-lql--environment-timer
        (run-with-idle-timer 0.5 nil
                             (lambda ()
                               (setq cmacs-lql--environment-timer nil)
                               (ignore-errors (cmacs-lql-write-environment))))))

(defun cmacs-lql-server-contact (&optional _interactive)
  "Command line of the LQL language server for cmacs.
The server runs against cmacs's own environment file, so it knows the
editor-state sources, plus any `lql-environment-commands'."
  (let ((program (or (cmacs-lql-program "lql-language-server")
                     (bound-and-true-p lql-language-server-program)
                     "lql-language-server"))
        (env (and (cmacs-lql-available-p)
                  (or (file-exists-p cmacs-lql-environment-file)
                      (cmacs-lql-write-environment))
                  cmacs-lql-environment-file)))
    (append (list program)
            (and env (list "--environment" env))
            (mapcan (lambda (c) (list "--environment-command" c))
                    (bound-and-true-p lql-environment-commands)))))

(defun cmacs-lql--register-eglot ()
  "Point eglot's `lql-mode' entry at `cmacs-lql-server-contact'."
  (setq eglot-server-programs
        (cons '(lql-mode . cmacs-lql-server-contact)
              (cl-remove-if (lambda (e) (eq (car-safe e) 'lql-mode))
                            eglot-server-programs))))

(with-eval-after-load 'eglot
  (cmacs-lql--register-eglot))

;;;; lql-mode commands

(defvar-local cmacs-lql-target 'local
  "Where `cmacs-lql-run-at-point' runs a query: `local' or `libresearch'.")
(put 'cmacs-lql-target 'safe-local-variable
     (lambda (v) (memq v '(local libresearch))))

(defun cmacs-lql-query-at-point ()
  "The LQL query at point: the region, else the blank-line-delimited block."
  (string-trim
   (if (use-region-p)
       (buffer-substring-no-properties (region-beginning) (region-end))
     (save-excursion
       (let ((start (progn (if (re-search-backward "^[ \t]*$" nil t)
                               (forward-line 1)
                             (goto-char (point-min)))
                           (point)))
             (end (progn (if (re-search-forward "^[ \t]*$" nil t)
                             (match-beginning 0)
                           (point-max)))))
         (buffer-substring-no-properties start end))))))

;;;###autoload
(defun cmacs-lql-query (query)
  "Run the LQL QUERY and show its rows in a results buffer."
  (interactive (list (read-string "LQL: " nil 'cmacs-lql-history)))
  (cmacs-lql--ensure)
  (require 'cmacs-lql-results)
  (cmacs-lql-results--loading query :target 'local))

(defvar cmacs-lql-history nil "Minibuffer history of LQL queries.")

(defun cmacs-lql-run-at-point ()
  "Run the LQL query at point (region or block); show it in a grid.
In a buffer whose `cmacs-lql-target' is `libresearch', the query runs
on the libresearch server instead."
  (interactive)
  (let ((query (cmacs-lql-query-at-point)))
    (when (string-empty-p query)
      (user-error "No LQL query at point"))
    (require 'cmacs-lql-results)
    (cmacs-lql-results--loading query :target cmacs-lql-target)))

(defun cmacs-lql-toggle-target ()
  "Switch this buffer's query target between local and libresearch."
  (interactive)
  (setq cmacs-lql-target (if (eq cmacs-lql-target 'local) 'libresearch 'local))
  (message "LQL target: %s" cmacs-lql-target))

(defun cmacs-lql-explain-at-point ()
  "Show the plan liblql would run for the query at point."
  (interactive)
  (cmacs-lql--ensure)
  (let* ((query (cmacs-lql-query-at-point))
         (plan (condition-case err (cmacs-lql--explain query)
                 (cmacs-lql-busy (user-error "A query is running; try again"))
                 (cmacs-lql-error (user-error "%s" (cadr err))))))
    (with-help-window "*LQL plan*"
      (princ query) (princ "\n\n") (princ plan))))

(defun cmacs-lql-format-at-point ()
  "Reformat the query at point (region or block) with liblql's formatter."
  (interactive)
  (cmacs-lql--ensure)
  (let* ((bounds (if (use-region-p)
                     (cons (region-beginning) (region-end))
                   (save-excursion
                     (cons (progn (if (re-search-backward "^[ \t]*$" nil t)
                                      (forward-line 1)
                                    (goto-char (point-min)))
                                  (point))
                           (progn (if (re-search-forward "^[ \t]*$" nil t)
                                      (match-beginning 0)
                                    (point-max)))))))
         (text (buffer-substring-no-properties (car bounds) (cdr bounds)))
         (out (condition-case err (cmacs-lql--format text fill-column)
                (cmacs-lql-busy (user-error "A query is running; try again"))
                (cmacs-lql-error (user-error "%s" (cadr err))))))
    (unless (equal (string-trim-right out) (string-trim-right text))
      (save-excursion
        (goto-char (car bounds))
        (delete-region (car bounds) (cdr bounds))
        (insert (string-trim-right out))))))

(defun cmacs-lql--lql-mode-setup ()
  "Make an `lql-mode' buffer work out of the box in cmacs."
  (when (cmacs-lql-available-p)
    (when (and cmacs-lql-auto-eglot buffer-file-name
               (cmacs-lql-program "lql-language-server")
               (require 'cmacs-lsp nil t))
      (cmacs-lsp-ensure))))

(defun cmacs-lql--install-lql-mode ()
  "Load `lql-mode' and bind cmacs's commands in it."
  (when (cmacs-lql--load-lql-mode)
    (define-key lql-mode-map (kbd "C-c C-c") #'cmacs-lql-run-at-point)
    (define-key lql-mode-map (kbd "C-c C-e") #'cmacs-lql-explain-at-point)
    (define-key lql-mode-map (kbd "C-c C-f") #'cmacs-lql-format-at-point)
    (define-key lql-mode-map (kbd "C-c C-t") #'cmacs-lql-toggle-target)
    (define-key lql-mode-map (kbd "C-c C-z") #'cmacs-lql-repl)
    (add-hook 'lql-mode-hook #'cmacs-lql--lql-mode-setup)
    t))

;;;###autoload
(defun cmacs-lql-mode-autoload ()
  "Enter `lql-mode' with cmacs's setup (the .lql `auto-mode-alist' entry)."
  (if (cmacs-lql--install-lql-mode)
      (lql-mode)
    (prog-mode)
    (message "cmacs-lql: lql-mode not found (deps/libre-query-language/editors/emacs)")))

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.lql\\'" . cmacs-lql-mode-autoload))

(declare-function cmacs-lql-repl "cmacs-lql-repl" ())

;;;; Shipped editor-state sources

(defun cmacs-lql--buffer-rows ()
  "Rows of the `buffers' source."
  (mapcar (lambda (b)
            (with-current-buffer b
              (list :name (buffer-name)
                    :file buffer-file-name
                    :directory (and default-directory
                                    (expand-file-name default-directory))
                    :mode (symbol-name major-mode)
                    :size (buffer-size)
                    :modified (buffer-modified-p)
                    :read_only buffer-read-only
                    :visible (and (get-buffer-window b t) t)
                    :process (let ((p (get-buffer-process b)))
                               (and p (process-name p)))
                    :hidden (string-prefix-p " " (buffer-name)))))
          (buffer-list)))

(defun cmacs-lql--window-rows ()
  "Rows of the `windows' source."
  (let (rows)
    (dolist (f (frame-list))
      (dolist (w (window-list f 'no-minibuf))
        (push (list :frame (frame-parameter f 'name)
                    :buffer (buffer-name (window-buffer w))
                    :width (window-width w) :height (window-height w)
                    :selected (eq w (selected-window))
                    :dedicated (and (window-dedicated-p w) t)
                    :point (window-point w))
              rows)))
    (nreverse rows)))

(defun cmacs-lql--process-rows ()
  "Rows of the `processes' source (Emacs subprocesses)."
  (mapcar (lambda (p)
            (list :name (process-name p)
                  :pid (process-id p)
                  :status (symbol-name (process-status p))
                  :type (symbol-name (process-type p))
                  :command (and (process-command p)
                                (mapconcat #'identity (process-command p) " "))
                  :buffer (and (process-buffer p)
                               (buffer-name (process-buffer p)))))
          (process-list)))

(defun cmacs-lql--recentf-rows ()
  "Rows of the `recentf' source."
  (when (bound-and-true-p recentf-list)
    (cl-loop for f in recentf-list for i from 0
             collect (list :rank i :file f
                           :directory (file-name-directory f)
                           :extension (file-name-extension f)
                           :remote (and (file-remote-p f) t)
                           :exists (and (not (file-remote-p f))
                                        (file-exists-p f))))))

(defun cmacs-lql--kill-ring-rows ()
  "Rows of the `kill_ring' source."
  (cl-loop for k in kill-ring for i from 0
           collect (list :index i :length (length k)
                         :text (truncate-string-to-width
                                (substring-no-properties k) cmacs-lql-kill-ring-max-chars))))

(defun cmacs-lql--bookmark-rows ()
  "Rows of the `bookmarks' source."
  (when (require 'bookmark nil t)
    (ignore-errors (bookmark-maybe-load-default-file))
    (mapcar (lambda (b)
              (list :name (car b)
                    :file (bookmark-get-filename b)
                    :position (bookmark-get-position b)))
            bookmark-alist)))
(declare-function bookmark-maybe-load-default-file "bookmark" ())

(defvar org-heading-regexp)
(defvar org-inhibit-startup)
(declare-function org-element-at-point "org-element" (&optional pom cached-only))
(declare-function org-element-property "org-element-ast" (property node &optional dflt force-undefer))
(declare-function org-mode "org" ())

(defun cmacs-lql--org-heading-rows ()
  "Rows of the `org_headings' source, from `org-agenda-files' (bounded)."
  (when (require 'org nil t)
    (let ((files (seq-take (org-agenda-files) cmacs-lql-org-max-files))
          rows)
      (dolist (file files)
        (when (file-readable-p file)
          (with-temp-buffer
            (insert-file-contents file)
            (let ((org-inhibit-startup t)
                  (delay-mode-hooks t))
              (delay-mode-hooks (org-mode)))
            (goto-char (point-min))
            (while (re-search-forward org-heading-regexp nil t)
              (let ((el (org-element-at-point)))
                (push (list :file file
                            :line (line-number-at-pos (match-beginning 0))
                            :level (org-element-property :level el)
                            :heading (org-element-property :raw-value el)
                            :todo (org-element-property :todo-keyword el)
                            :priority (let ((p (org-element-property :priority el)))
                                        (and p (char-to-string p)))
                            :tags (org-element-property :tags el)
                            :scheduled (let ((s (org-element-property :scheduled el)))
                                         (and s (org-element-property :raw-value s)))
                            :deadline (let ((d (org-element-property :deadline el)))
                                        (and d (org-element-property :raw-value d)))
                            :id (org-element-property :ID el))
                      rows))))))
      (nreverse rows))))

(defun cmacs-lql--gowl-client-rows ()
  "Rows of the `gowl_clients' source (windows of the gowl compositor).
Each row names its window -- app id, title, process -- beside the client
object: that is what a query filters on, and it is what the privacy
rules need in order to say whether a model may see the row at all."
  (when (fboundp 'gowl-list-clients)
    (mapcar (lambda (c)
              (if (and (consp c) (keywordp (car c)))
                  c
                (let ((info (and (fboundp 'gowl-client-info)
                                 (ignore-errors (gowl-client-info c))))
                      (pid (and (fboundp 'gowl-client-pid)
                                (ignore-errors (gowl-client-pid c)))))
                  (list :client (format "%S" c)
                        :app_id (alist-get 'app-id info)
                        :title (alist-get 'title info)
                        :pid (and (integerp pid) (> pid 0) pid)
                        :tags (alist-get 'tags info)
                        :floating (and (alist-get 'floating info) t)))))
            (condition-case nil (gowl-list-clients) (error nil)))))

(defun cmacs-lql--redact-window-rows (rows)
  "The `windows' rows a model may see.
A column-role source but for one thing: `frame' is the title of one of
this Emacs's own frames, which is usually the name of a buffer on it.
So it is judged as that window is (`cmacs-redact-window' with our own
pid, which also looks at the buffers on the frame) and blanked, not
shown, when the window may not be -- the row stays, for the buffer in it
may be perfectly showable."
  (cmacs-lql-redact-rows
   (mapcar (lambda (row)
             (let ((cell (assoc "frame" row)))
               (when (stringp (cdr cell))
                 (setcdr cell (cdr (cmacs-redact-window "emacs" (cdr cell)
                                                        (emacs-pid))))))
             row)
           rows)
   '(("buffer" . buffer) ("frame" . plain))))

(defun cmacs-lql--define-shipped-sources ()
  "Define the editor-state sources cmacs ships."
  (cmacs-lql-define-source
   "buffers"
   '(("name" string) ("file" string) ("directory" string) ("mode" string)
     ("size" int) ("modified" boolean) ("read_only" boolean)
     ("visible" boolean) ("process" string) ("hidden" boolean))
   #'cmacs-lql--buffer-rows "Every live buffer."
   '(("name" . buffer) ("file" . file) ("directory" . derived)
     ("mode" . plain) ("process" . text)))
  (cmacs-lql-define-source
   "windows"
   '(("frame" string) ("buffer" string) ("width" int) ("height" int)
     ("selected" boolean) ("dedicated" boolean) ("point" int))
   #'cmacs-lql--window-rows "Every window of every frame."
   #'cmacs-lql--redact-window-rows)
  (cmacs-lql-define-source
   "processes"
   '(("name" string) ("pid" int) ("status" string) ("type" string)
     ("command" string) ("buffer" string))
   #'cmacs-lql--process-rows "Emacs subprocesses and network processes."
   ;; A process is named after its command or its buffer, so the name
   ;; is text too.
   '(("name" . text) ("status" . plain) ("type" . plain)
     ("command" . text) ("buffer" . buffer)))
  (cmacs-lql-define-source
   "recentf"
   '(("rank" int) ("file" string) ("directory" string) ("extension" string)
     ("remote" boolean) ("exists" boolean))
   #'cmacs-lql--recentf-rows "Recently visited files (recentf)."
   '(("file" . file) ("directory" . derived) ("extension" . derived)))
  (cmacs-lql-define-source
   "kill_ring"
   '(("index" int) ("length" int) ("text" string))
   #'cmacs-lql--kill-ring-rows "The kill ring, newest first."
   '(("text" . text)))
  (cmacs-lql-define-source
   "bookmarks"
   '(("name" string) ("file" string) ("position" int))
   #'cmacs-lql--bookmark-rows "Emacs bookmarks."
   '(("name" . text) ("file" . file)))
  (cmacs-lql-define-source
   "org_headings"
   '(("file" string) ("line" int) ("level" int) ("heading" string)
     ("todo" string) ("priority" string) ("tags" array) ("scheduled" string)
     ("deadline" string) ("id" string))
   #'cmacs-lql--org-heading-rows
   "Headings of `org-agenda-files' (at most `cmacs-lql-org-max-files')."
   '(("file" . file) ("heading" . text) ("todo" . plain)
     ("priority" . plain) ("tags" . text) ("scheduled" . plain)
     ("deadline" . plain) ("id" . plain)))
  (when (bound-and-true-p is-cmacs-gowl)
    (cmacs-lql-define-source
     "gowl_clients"
     '(("client" any) ("app_id" string) ("title" string) ("pid" int)
       ("tags" int) ("floating" boolean))
     #'cmacs-lql--gowl-client-rows "Windows managed by the gowl compositor."
     '(("app_id" . app) ("title" . title) ("pid" . pid) ("client" . text)))))

(when (cmacs-lql-available-p)
  (cmacs-lql--define-shipped-sources))

(provide 'cmacs-lql)

;; ob-lql runs the `lql' program; point it at the tree's build when
;; there is one, so a dev build needs no PATH setup.  After `provide':
;; cmacs-lql-babel requires this file, and org may be loaded already.
(defvar ob-lql-program)
(with-eval-after-load 'org
  (when (cmacs-lql--load-lql-mode)
    (when (require 'ob-lql nil t)
      (when-let* ((lql (cmacs-lql-program "lql")))
        (setq ob-lql-program lql))
      (require 'cmacs-lql-babel nil t))))

;; The notes sources (your PARA repo).  After `provide': cmacs-lql-notes
;; requires this file.
(when (cmacs-lql-available-p)
  (require 'cmacs-lql-notes nil t))

;;; cmacs-lql.el ends here
